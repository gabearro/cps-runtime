## Entering a runtime changes the binding, never the scheduler that joins
## the calling worker. Both pools deliberately have a worker numbered zero.
import std/[atomics, importutils]
import cps/mt
from cps/runtime {.all.} as gate import beginDispatcherBorrow,
  dispatcherBorrowAccepted, dispatcherBorrowActive, endDispatcherBorrow,
  closeSchedulerBorrows

type
  Request = object
    target: pointer
    expectDelivery, checkLoop: bool
  Observation = object
    admitted, tracked, inlineStep, shardAccess: bool
    workerAccepted, mainAccepted: bool

var
  reports: Channel[Observation]
  delivered, redirected, unexpected: Atomic[int]

proc accepted() = discard delivered.fetchAdd(1, moRelease)
proc rejected() = discard unexpected.fetchAdd(1, moRelease)

proc destinationObserver() =
  doAssert currentWorkerId == 0
  discard redirected.fetchAdd(1, moRelease)

proc checkForeignTarget(target: CpsRuntime) =
  # Pool A's worker 1 has no corresponding worker in pool B. Check both
  # inline slots, overflow storage and a post-completion registration.
  doAssert currentWorkerId == 1
  let pending = newCpsVoidFuture()
  let wasLocal = pending.isLocalFast
  for i in 0 ..< 3:
    pending.addCallbackOn(target.toHandle(), destinationObserver)
  pending.complete()
  pending.addCallbackOn(target.toHandle(), destinationObserver)
  doAssert pending.isLocalFast == wasLocal

  # A wake index survives a same-runtime bind, but cannot follow a future
  # to another pool through either bindFutureRuntime or tryMigrateTo.
  template checkWakeIndex(makeFuture: untyped) =
    block:
      let bound = makeFuture
      let migrated = makeFuture
      privateAccess(typeof(bound[]))
      bound.bindFutureRuntime(currentRuntime())
      migrated.bindFutureRuntime(currentRuntime())
      bound.pinFutureWaitWorker()
      migrated.pinFutureWaitWorker()
      bound.bindFutureRuntime(currentRuntime())
      doAssert bound.localOwnerWorkerId == 1 and migrated.localOwnerWorkerId == 1
      bound.bindFutureRuntime(target.toHandle())
      doAssert migrated.tryMigrateTo(target.toHandle())
      doAssert bound.localOwnerWorkerId == -1 and migrated.localOwnerWorkerId == -1
  checkWakeIndex(newCpsFuture[int]())
  checkWakeIndex(newCpsVoidFuture())

proc inspect(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    let request = cast[ptr Request](ctx)
    let target {.cursor.} = cast[CpsRuntime](request.target)
    let home = currentEventLoopRuntimePtr
    doAssert currentRuntimePointer() == home
    if worker == 1:
      checkForeignTarget(target)
    var report: Observation
    withRuntime(target.toHandle()):
      doAssert currentRuntimePointer() == request.target
      doAssert currentEventLoopRuntimePtr == home and currentWorkerId == worker
      let borrow = target.beginDispatcherBorrow()
      report.admitted = borrow.dispatcherBorrowAccepted()
      report.tracked = target.dispatcherBorrowActive()
      target.endDispatcherBorrow(borrow)
      doAssert not target.dispatcherBorrowActive()

      let frame = Continuation(runtimeOwner: target)
      runInlineIfLocal(frame):
        report.inlineStep = true
      let ready = completedFuture(17)
      doAssert ready.finished and ready.read() == 17
      if home != request.target:
        doAssert not deferCurrentWorker(rejected)
        doAssert ready.isSharedSafe and completedVoidFuture().isSharedSafe
        doAssert newLocalCpsFuture[int]().isSharedSafe
        doAssert newLocalCpsVoidFuture().isSharedSafe
        let value = newCpsFuture[int]()
        let signal = newCpsVoidFuture()
        privateAccess(typeof(value[]))
        privateAccess(typeof(signal[]))
        value.pinFutureRuntime()
        signal.pinFutureWaitWorker()
        doAssert value.localOwnerWorkerId == -1 and signal.localOwnerWorkerId == -1
        if request.expectDelivery:
          # A blocking capture has to return to the submitting worker,
          # even when another pool happens to have the same worker number.
          try:
            discard spawnBlockingOn(target.toHandle(), proc(): int {.gcsafe.} = 1)
            doAssert false, "cross-pool typed job accepted"
          except ValueError: discard
          try:
            discard spawnBlockingOn(target.toHandle(), proc() {.gcsafe.} = discard)
            doAssert false, "cross-pool void job accepted"
          except ValueError: discard
      if request.checkLoop:
        try:
          discard target.ioShardLoop(0)
          report.shardAccess = true
        except ValueError:
          discard

      # Each direct submission must independently check the lifetime gate.
      template submit(cb: untyped) =
        report.workerAccepted = target.pinnedCallbackDispatcher(0, cb)
        report.mainAccepted = target.pinnedCallbackDispatcher(
          MainReactorCallbackWorker, cb)
        target.callbackDispatcher(cb)
        ready.addCallback(cb)
      if request.expectDelivery: submit(accepted)
      else: submit(rejected)
    doAssert currentRuntimePointer() == home
    when not defined(cpsSharedFuturesOnly):
      doAssert newCpsVoidFuture().isLocalFast
    reports.send(report)

proc probe(source, target: CpsRuntime, expectDelivery: bool,
           checkLoop = true, worker = 0): Observation =
  let scheduler {.cursor.} = cast[Scheduler](cast[pointer](source.schedulerPtr))
  var request = Request(target: cast[pointer](target),
                        expectDelivery: expectDelivery, checkLoop: checkLoop)
  doAssert scheduler.schedulePinnedCall(worker, inspect, addr request)
  reports.recv()

reports.open()
let a = newMultiThreadRuntime(numWorkers = 2)
let b = newMultiThreadRuntime(numWorkers = 1)
let foreign = probe(a, b, true)
# A's second worker has no matching numeric index in B. Generic and
# shared-future dispatch still have to select a valid worker there.
let unmatched = probe(a, b, true, worker = 1)
# Keep the scheduler and both loops live when closing external admission.
# Otherwise a missing scheduler could mask an erroneous local bypass.
b.closeSchedulerBorrows()
let blocked = probe(a, b, false)
let local = probe(b, b, true)
b.shutdownMtRuntime()
let retired = probe(a, b, false, checkLoop = false)
a.shutdownMtRuntime()
reports.close()

doAssert foreign == Observation(admitted: true, tracked: true,
  workerAccepted: true, mainAccepted: true)
doAssert unmatched == foreign
doAssert blocked == default(Observation)
doAssert local == Observation(admitted: true, inlineStep: true,
  shardAccess: true, workerAccepted: true, mainAccepted: true)
doAssert retired == default(Observation)
doAssert delivered.load(moAcquire) == 12 and unexpected.load(moAcquire) == 0
doAssert redirected.load(moAcquire) == 4
echo "PASS: temporary runtime bindings do not confer dispatcher or shard ownership"

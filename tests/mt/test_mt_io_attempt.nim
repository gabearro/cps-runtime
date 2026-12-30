## Cancellation may return during a shared I/O attempt. A committed
## transfer wins. A retry preserves each independent live request.
import std/[atomics, os]
import cps/[runtime, eventloop]
import cps/io/timeouts

type
  Mode = enum direct, nested, settled
  Gate = object
    active, returned: Atomic[bool]
    source, requested: pointer
    mode: Mode

proc request(g: ptr Gate) {.thread.} =
  while not g.active.load(moAcquire): cpuRelax()
  {.cast(gcsafe).}:
    # The owner holds both roots and does not touch them until the join.
    let source {.cursor.} = cast[CpsFuture[int]](g.source)
    let requested {.cursor.} = cast[CpsFuture[int]](g.requested)
    requested.cancel()
    # Independently settling the linked wrapper must not suppress a
    # *subsequent*, direct cancellation of the unfinished source.
    if g.mode == settled: requested.complete(41)
    source.cancel()
    source.complete(-1)   # Must lose to the reserved attempt.
  g.returned.store(true, moRelease)

proc check(mode: Mode, committed: bool) =
  let source = newCpsFuture[int]()
  source.ensureShared()
  let requested = case mode
    of direct: source
    of nested: withTimeout(withTimeout(source, 60000), 60000)
    of settled: withTimeout(source, 60000)
  requested.ensureShared()
  var calls = 0
  source.addCallback(proc() = inc calls)
  # A previous attempt without a cancellation must reopen the operation.
  doAssert source.beginIoAttempt()
  source.endIoAttempt(false)
  doAssert not source.finished and calls == 0

  var gate: Gate
  gate.mode = mode
  gate.source = cast[pointer](source)
  gate.requested = cast[pointer](requested)
  var sender: Thread[ptr Gate]
  createThread(sender, request, addr gate)
  doAssert source.beginIoAttempt()
  gate.active.store(true, moRelease)
  # Watchdog only. A cancelling worker must return before the attempt ends.
  for i in 0 ..< 5000:
    if gate.returned.load(moAcquire): break
    sleep(1)
  doAssert gate.returned.load(moAcquire), "cancel blocked on active I/O"
  joinThread(sender)
  doAssert not source.finished and calls == 0
  doAssert not source.beginIoAttempt()
  if mode == settled: doAssert requested.read() == 41
  else: doAssert not requested.finished
  source.endIoAttempt(committed)
  if committed:
    doAssert not source.finished and calls == 0
    source.cancel()       # Handoff is reserved, publication still pending.
    source.completeHandoff(73)
    doAssert source.read() == 73
    if mode != settled: doAssert requested.read() == 73
  else:
    let cancelled = source.isCancelled
    if not source.finished: source.cancel()  # Clean up the outstanding timer.
    doAssert cancelled, "direct source cancellation lost on retry in " & $mode
    if mode != settled: doAssert requested.isCancelled
  source.cancel()
  source.complete(-2)
  doAssert source.finished and calls == 1
  if mode == settled: doAssert requested.read() == 41
  discard getEventLoop().poll()
  doAssert getEventLoop().pendingTimerCount() == 0
  echo "PASS ", mode, " committed=", committed

let rt = newCurrentThreadRuntime()
setMainRuntime(rt)
setCurrentRuntime(rt)
for mode in [direct, nested]:
  for committed in [false, true]: check(mode, committed)
check(settled, true)
check(settled, false)

## Exercise cancellation order through immutable links without timers or
## result forwarding. This isolates ownership of the winning cancellation.

type
  Order = enum firstLive, firstSettled, ancestorSettled, bothSettled
  Batch = object
    first, ancestor, second: pointer
    order: Order
    done: Atomic[bool]

proc compete(b: ptr Batch) {.thread.} =
  {.cast(gcsafe).}:
    let first {.cursor.} = cast[CpsVoidFuture](b.first)
    let ancestor {.cursor.} = cast[CpsVoidFuture](b.ancestor)
    let second {.cursor.} = cast[CpsVoidFuture](b.second)
    first.cancel()
    case b.order
    of firstLive: discard
    of firstSettled, bothSettled: first.complete()
    of ancestorSettled: ancestor.complete()
    second.cancel()
    if b.order == bothSettled: second.complete()
  b.done.store(true, moRelease)

proc newSharedWait(): CpsVoidFuture =
  result = newCpsVoidFuture()
  result.ensureShared()

proc check(order: Order, committed: bool) =
  let source = newSharedWait()
  let ancestor = newSharedWait()
  let first = newSharedWait()
  let second = newSharedWait()
  ancestor.linkCancellationSource(source)
  first.linkCancellationSource(ancestor)
  second.linkCancellationSource(source)
  var batch: Batch
  batch.first = cast[pointer](first)
  batch.ancestor = cast[pointer](ancestor)
  batch.second = cast[pointer](second)
  batch.order = order
  var worker: Thread[ptr Batch]
  doAssert source.beginIoAttempt()
  createThread(worker, compete, addr batch)
  for i in 0 ..< 5000:
    if batch.done.load(moAcquire): break
    sleep(1)
  doAssert batch.done.load(moAcquire)
  joinThread(worker)
  doAssert not source.finished
  source.endIoAttempt(committed)
  if committed:
    source.completeHandoff()
    doAssert source.finished and not source.hasError
    doAssert not first.isCancelled and not second.isCancelled
  elif order == bothSettled:
    doAssert not source.finished
    doAssert source.beginIoAttempt()
    source.endIoAttempt(true)
    source.completeHandoff()
  elif order == firstLive:
    doAssert source.isCancelled and ancestor.isCancelled and first.isCancelled
    doAssert not second.finished
  else:
    doAssert source.isCancelled and second.isCancelled, "sibling demand lost: " & $order
    doAssert not ancestor.isCancelled and not first.isCancelled
  echo "PASS ", order, " committed=", committed

for committed in [true, false]:
  for order in Order: check(order, committed)

## Drive two logical worker roles serially, holding their dispatch boundary
## open explicitly. The source and wrapper use the actual CPS operations.

when not defined(cpsSharedFuturesOnly):
  type Job = proc() {.closure.}

  proc checkOwnerDelivery(committed: bool) =
    let previous {.cursor.} = tryCurrentRuntime().runtime
    let worker = isSchedulerWorker
    let id = currentWorkerId
    let scheduler = currentSchedulerPtr
    let local = localFutureDefaultEnabled()
    let rt = newCurrentThreadRuntime()
    var pending: Job
    var posts = 0
    rt.pinnedCallbackDispatcher = proc(owner: int, job: sink Job): bool {.gcsafe.} =
      {.cast(gcsafe).}:
        doAssert owner == 0 and currentWorkerId == 1 and pending == nil
        pending = move(job)
        inc posts
        return true
    defer:
      rt.pinnedCallbackDispatcher = nil
      pending = nil
      setLocalFutureDefault(local)
      currentSchedulerPtr = scheduler
      isSchedulerWorker = worker
      setCurrentRuntime(previous)
      currentWorkerId = id
    isSchedulerWorker = true
    currentSchedulerPtr = cast[pointer](rt)
    setCurrentRuntime(rt)
    currentWorkerId = 1
    setLocalFutureDefault(false)
    let source = newCpsVoidFuture()
    currentWorkerId = 0
    setLocalFutureDefault(true)
    let wrapper = newCpsVoidFuture()
    wrapper.linkCancellationSource(source)
    doAssert wrapper.isLocalFast and source.isSharedSafe

    currentWorkerId = 1
    doAssert source.beginIoAttempt()
    currentWorkerId = 0
    wrapper.cancel()
    doAssert pending == nil and not wrapper.finished
    currentWorkerId = 1
    source.endIoAttempt(false)
    doAssert posts == 1 and pending != nil and not source.finished
    # Another readiness event begins before the owner processes its job.
    doAssert source.beginIoAttempt()
    currentWorkerId = 0
    let first = move(pending)
    first()
    doAssert not wrapper.finished and not source.finished and pending == nil
    currentWorkerId = 1
    source.endIoAttempt(committed)
    if committed:
      source.completeHandoff()
      doAssert posts == 1 and pending == nil and not source.hasError
    else:
      doAssert posts == 2 and pending != nil, "second cancellation was suppressed"
      currentWorkerId = 0
      let replay = move(pending)
      replay()
      doAssert source.isCancelled and wrapper.isCancelled
    echo "PASS owner hop committed=", committed

  checkOwnerDelivery(true)
  checkOwnerDelivery(false)

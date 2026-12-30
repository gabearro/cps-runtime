## A worker can leave the shutdown barrier to serve one observer, then
## return while the publisher still owes a second observer to the same
## worker. An idle count alone cannot release either owner at that point.
import std/[atomics, importutils, locks, monotimes, os, times]
import cps/mt
from cps/runtime {.all.} as schedulerGate import
  beginSchedulerBorrow, endSchedulerBorrow, dispatcherBorrowActive

var
  rawScheduler, rawRuntime, rawSource: pointer
  registeredThread: int
  publisherReady, closerReady: Atomic[bool]
  received: Atomic[int]

template awaitState(condition: untyped) =
  block:
    # Only a watchdog. Queue state and callback handshakes fix the order.
    let deadline = getMonoTime() + initDuration(seconds = 15)
    while not (condition):
      doAssert getMonoTime() < deadline, "stalled shutdown interleaving"
      sleep(0)

proc reachedBarrier(count: int): bool =
  let scheduler {.cursor.} = cast[Scheduler](rawScheduler)
  privateAccess(typeof(scheduler[]))
  privateAccess(typeof(scheduler.obj[]))
  withLock scheduler.obj.drainLock:
    result = scheduler.obj.drainIdle == count or scheduler.obj.drainDone

proc closeLast(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  # Worker 0 must be asleep on the barrier when worker 1 closes admission.
  doAssert worker == 1
  closerReady.store(true, moRelease)
  awaitState reachedBarrier(1)

proc admitted() =
  # The detached callback stack already holds a dispatcher borrow. A
  # publisher cannot acquire another scheduler borrow once closure starts.
  let rt {.cursor.} = cast[CpsRuntime](rawRuntime)
  doAssert rt.dispatcherBorrowActive()
  publisherReady.store(true, moRelease)
  let deadline = getMonoTime() + initDuration(seconds = 15)
  while rt.beginSchedulerBorrow():
    rt.endSchedulerBorrow()
    doAssert getMonoTime() < deadline
    sleep(0)

proc first() =
  doAssert currentWorkerId == 0 and getThreadId() == registeredThread
  doAssert received.fetchAdd(1, moAcquireRelease) == 0

proc between() =
  # Worker 0 has to leave the barrier to run first(). Force it to arrive
  # again before handing over the remaining observer in this very stack.
  awaitState received.load(moAcquire) == 1
  awaitState reachedBarrier(2)

proc second() =
  doAssert currentWorkerId == 0 and getThreadId() == registeredThread
  doAssert received.fetchAdd(1, moAcquireRelease) == 1

proc register(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 0
    registeredThread = getThreadId()
    let source {.cursor.} = cast[CpsVoidFuture](rawSource)
    # The shared stack fires in reverse order. Unbound callbacks run on
    # the publisher and let the workers run between its two submissions.
    source.addCallback(second)
    source.addCallbackOn(default(RuntimeHandle), between)
    source.addCallback(first)
    source.addCallbackOn(default(RuntimeHandle), admitted)

proc publish(raw: pointer) {.thread.} =
  {.cast(gcsafe).}:
    let source {.cursor.} = cast[CpsVoidFuture](raw)
    source.complete()

let source = newCpsVoidFuture()
source.ensureShared()
let rt = newMultiThreadRuntime(numWorkers = 2)
let scheduler {.cursor.} = cast[Scheduler](cast[pointer](rt.schedulerPtr))
rawSource = cast[pointer](source)
rawRuntime = cast[pointer](rt)
rawScheduler = cast[pointer](scheduler)
rt.startMtIoShards(register, 1)
doAssert scheduler.schedulePinnedCall(1, closeLast, nil)
var sender: Thread[pointer]
createThread(sender, publish, rawSource)
awaitState publisherReady.load(moAcquire) and closerReady.load(moAcquire)
shutdownMtRuntime(rt)
joinThread(sender)
doAssert source.finished
doAssert received.load(moAcquire) == 2,
  "owner retired between two callbacks of one admitted completion"
echo "PASS: both observers reached their owner across a second idle barrier"

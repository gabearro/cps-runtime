## A terminal result published during scheduler shutdown still owes each
## callback admitted earlier one delivery on its registered owner.
## Channels and the scheduler's admission flag fix the interleaving; there
## is no elapsed-time acceptance criterion or polling watchdog.
import std/[atomics, importutils]
import cps/mt

var
  offered: Channel[pointer]
  closeNow, publishNow, published: Channel[bool]
  observed, observedSecond: Atomic[int]

proc observer() =
  doAssert isSchedulerWorker and currentWorkerId == 0
  discard observed.fetchAdd(1, moAcquireRelease)

proc observerSecond() =
  doAssert isSchedulerWorker and currentWorkerId == 0
  discard observedSecond.fetchAdd(1, moAcquireRelease)

proc produce(_: pointer) {.thread.} =
  let raw = offered.recv()
  doAssert publishNow.recv()
  {.cast(gcsafe).}:
    let source {.cursor.} = cast[CpsVoidFuture](raw)
    when defined(cpsCancelCase): source.cancel()
    else: source.complete()
  published.send(true)

proc owner() =
  let scheduler {.cursor.} =
    cast[Scheduler](cast[pointer](currentRuntime().runtime.schedulerPtr))
  privateAccess(typeof(scheduler[]))
  privateAccess(typeof(scheduler.obj[]))
  let source = newCpsVoidFuture()
  source.ensureShared()
  source.addCallback(observer)
  when defined(cpsTwoObservers): source.addCallback(observerSecond)
  offered.send(cast[pointer](source))
  closeNow.send(true)
  # The worker is an active drain-barrier participant until this callback
  # returns. Publication therefore happens after admission closes, before
  # the owner exits and before the runtime is released.
  while not scheduler.obj.shutdown.load(moAcquire):
    cpuRelax()
  publishNow.send(true)
  doAssert published.recv()
  doAssert source.finished

proc setup(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 0
    getEventLoop().scheduleCallback(owner)

offered.open()
closeNow.open()
publishNow.open()
published.open()
observed.store(0, moRelaxed)
observedSecond.store(0, moRelaxed)
var producer: Thread[pointer]
createThread(producer, produce, nil)
let rt = newMultiThreadRuntime(numWorkers = 1)
setMainRuntime(rt)
setCurrentRuntime(rt)
rt.startMtIoShards(setup)
doAssert closeNow.recv()
shutdownMtRuntime(rt)
joinThread(producer)
doAssert observed.load(moAcquire) == 1,
  "an admitted owner observer was lost when publication followed admission closure"
when defined(cpsTwoObservers):
  doAssert observedSecond.load(moAcquire) == 1,
    "the second admitted owner observer was lost or replayed"
published.close()
publishNow.close()
closeNow.close()
offered.close()
echo "PASS: admitted owner observer survives shutdown publication"

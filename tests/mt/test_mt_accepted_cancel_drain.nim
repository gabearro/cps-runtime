## A cancellation requested before shutdown must survive the end of a
## reserved I/O attempt, even if new scheduler submissions have closed.
## The source is shared on worker 1; its linked wrapper is local to worker 0.
## There are no sleeps or timing-based ordering assumptions.
import std/atomics
import cps/mt

var
  sourceOffer: Channel[pointer]
  wrapperReady, attemptReady, cancellationReady: Channel[bool]
  closeNow, attemptDone: Channel[bool]
  callbackHits: Atomic[int]
  rejectedHop: Atomic[int]

proc observed() =
  doAssert isSchedulerWorker and currentWorkerId == 0
  discard callbackHits.fetchAdd(1, moAcquireRelease)

proc unused(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  doAssert false, "scheduler was still accepting new submissions"

proc wrapperOwner() =
  let source {.cursor.} = cast[CpsVoidFuture](sourceOffer.recv())
  let wrapper = newCpsVoidFuture()
  doAssert wrapper.isLocalFast
  wrapper.linkCancellationSource(source)
  wrapper.addCallback(observed)
  wrapperReady.send(true)
  doAssert attemptReady.recv()
  wrapper.cancel()
  doAssert not wrapper.finished
  cancellationReady.send(true)
  # Keep the owner active in the shutdown drain while worker 1 commits
  # the deferred request. Any completion queued to this owner runs after
  # this callback returns, before the drain barrier releases it.
  doAssert attemptDone.recv()

proc sourceOwner() =
  let source = newCpsVoidFuture()
  source.ensureShared()
  sourceOffer.send(cast[pointer](source))
  doAssert wrapperReady.recv()
  doAssert source.beginIoAttempt()
  attemptReady.send(true)
  doAssert cancellationReady.recv()
  let loop = getEventLoop()
  let scheduler {.cursor.} = cast[Scheduler](cast[pointer](currentRuntime().runtime.schedulerPtr))
  closeNow.send(true)
  loop.tick()
  doAssert not scheduler.schedulePinnedCall(1, unused, nil),
    "nested poll returned before admission closed"
  try:
    source.endIoAttempt(false)
  except RuntimeAffinityError:
    rejectedHop.store(1, moRelease)
  except Defect:
    # Debug builds report the same rejected owner route as a defect.
    rejectedHop.store(1, moRelease)
  attemptDone.send(true)

proc setup(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    if worker == 0: getEventLoop().scheduleCallback(wrapperOwner)
    else:
      doAssert worker == 1
      getEventLoop().scheduleCallback(sourceOwner)

sourceOffer.open()
wrapperReady.open()
attemptReady.open()
cancellationReady.open()
closeNow.open()
attemptDone.open()
let rt = newMultiThreadRuntime(numWorkers = 2)
setMainRuntime(rt)
setCurrentRuntime(rt)
rt.startMtIoShards(setup)
doAssert closeNow.recv()
shutdownMtRuntime(rt)
let delivered = callbackHits.load(moAcquire)
let rejected = rejectedHop.load(moAcquire)
attemptDone.close()
closeNow.close()
cancellationReady.close()
attemptReady.close()
wrapperReady.close()
sourceOffer.close()
echo "accepted cancellation: owner callbacks=", delivered,
  " rejected owner hops=", rejected
doAssert delivered == 1 and rejected == 0,
  "an accepted cancellation did not reach its wrapper owner"

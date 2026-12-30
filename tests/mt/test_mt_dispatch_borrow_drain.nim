## An external publisher admitted before final drain must keep its dispatcher
## field alive and remain visible to the owner drain. Build with
## -d:cpsDispatchBorrowProbe.
import std/[atomics, os]
import cps/mt
from cps/runtime import dispatchBorrowProbeTarget,
  dispatchBorrowProbeEntered, dispatchBorrowProbeClosing,
  dispatchBorrowProbeRelease

var sourcePtr: pointer
var ready, callbacks, wrongOwner: Atomic[int]
var ownerThread: int

proc observer() =
  discard callbacks.fetchAdd(1, moAcquireRelease)
  if getThreadId() != ownerThread:
    discard wrongOwner.fetchAdd(1, moAcquireRelease)

proc setup(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 0
    ownerThread = getThreadId()
    let source = newCpsVoidFuture()
    source.ensureShared()
    source.addCallback(observer)
    source.addCallback(observer)
    GC_ref(source)
    sourcePtr = cast[pointer](source)
    ready.store(1, moRelease)

proc publish(raw: pointer) {.thread.} =
  {.cast(gcsafe).}:
    cast[CpsVoidFuture](raw).complete()

proc releaseAtClose(_: pointer) {.thread.} =
  while dispatchBorrowProbeEntered.load(moAcquire) == 0:
    sleep(0)
  while dispatchBorrowProbeClosing.load(moAcquire) == 0:
    sleep(0)
  dispatchBorrowProbeRelease.store(1, moRelease)

let rt = newMultiThreadRuntime(numWorkers = 1)
setMainRuntime(rt)
setCurrentRuntime(rt)
rt.startMtIoShards(setup, 1)
while ready.load(moAcquire) == 0:
  sleep(0)

dispatchBorrowProbeTarget.store(cast[pointer](rt), moRelease)
dispatchBorrowProbeEntered.store(0, moRelease)
dispatchBorrowProbeClosing.store(0, moRelease)
dispatchBorrowProbeRelease.store(0, moRelease)
var producer: Thread[pointer]
var releaser: Thread[pointer]
createThread(producer, publish, sourcePtr)
while dispatchBorrowProbeEntered.load(moAcquire) == 0:
  sleep(0)
createThread(releaser, releaseAtClose, nil)
shutdownMtRuntime(rt)
joinThread(producer)
joinThread(releaser)

doAssert dispatchBorrowProbeClosing.load(moAcquire) == 1
doAssert callbacks.load(moAcquire) == 2,
  "callbacks admitted before drain closure were not delivered"
doAssert wrongOwner.load(moAcquire) == 0,
  "callback did not run on its recorded owner"
# The diagnostic root is deliberately retained. Its allocation owner has
# exited, and this fixture is checking delivery rather than late reclamation.
echo "PASS: dispatcher borrow joined the owner drain"

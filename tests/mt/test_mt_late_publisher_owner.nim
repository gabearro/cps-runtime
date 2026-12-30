## Work first published after its recorded owner has stopped must remain inert
## on the publishing thread under ARC, ORC, and Atomic ARC.
import std/[atomics, os]
import cps/mt

type
  Probe = object
    ownerThread: int
  LateFrame = ref object of Continuation
    probe: Probe

var
  offered, frameOffered: Channel[pointer]
  registered, publishNow, published: Channel[bool]
  rightInvokes, wrongInvokes, rightReleases, wrongReleases: Atomic[int]
  lateFrameInvokes: Atomic[int]

proc `=destroy`(p: var Probe) =
  if p.ownerThread == 0: return
  if getThreadId() == p.ownerThread:
    discard rightReleases.fetchAdd(1, moAcquireRelease)
  else:
    discard wrongReleases.fetchAdd(1, moAcquireRelease)

proc lateFrameStep(c: sink Continuation): Continuation =
  discard lateFrameInvokes.fetchAdd(1, moAcquireRelease)
  result = nil

proc owner() =
  let ownerThread = getThreadId()
  let source = newCpsVoidFuture()
  source.ensureShared()
  GC_ref(source)
  let probe = Probe(ownerThread: ownerThread)
  source.addCallback(proc() =
    if getThreadId() == probe.ownerThread:
      discard rightInvokes.fetchAdd(1, moAcquireRelease)
    else:
      discard wrongInvokes.fetchAdd(1, moAcquireRelease))
  # A second observer forces the detached callback-node cohort path in
  # addition to the inline observer.
  let probe2 = Probe(ownerThread: ownerThread)
  source.addCallback(proc() =
    if getThreadId() == probe2.ownerThread:
      discard rightInvokes.fetchAdd(1, moAcquireRelease)
    else:
      discard wrongInvokes.fetchAdd(1, moAcquireRelease))
  offered.send(cast[pointer](source))

  var frame: Continuation = LateFrame(
    fn: lateFrameStep,
    state: csSuspended,
    runtimeOwner: currentRuntime().runtime,
    probe: Probe(ownerThread: ownerThread))
  let rawFrame = cast[pointer](frame)
  zeroMem(addr frame, sizeof(frame))
  frameOffered.send(rawFrame)
  registered.send(true)

proc producer() =
  let raw = offered.recv()
  doAssert publishNow.recv()
  let source {.cursor.} = cast[CpsVoidFuture](raw)
  source.complete()
  published.send(true)

proc setupA(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 0
    getEventLoop().scheduleCallback(owner)

proc setupB(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 0
    getEventLoop().scheduleCallback(producer)

offered.open()
frameOffered.open()
registered.open()
publishNow.open()
published.open()
let a = newMultiThreadRuntime(numWorkers = 1)
setMainRuntime(a)
setCurrentRuntime(a)
a.startMtIoShards(setupA)
let b = newMultiThreadRuntime(numWorkers = 1)
setMainRuntime(b)
setCurrentRuntime(b)
b.startMtIoShards(setupB)
doAssert registered.recv()
let rawFrame = frameOffered.recv()
shutdownMtRuntime(a)

publishNow.send(true)
doAssert published.recv()

var lateFrame: Continuation
copyMem(addr lateFrame, unsafeAddr rawFrame, sizeof(lateFrame))
discard run(move(lateFrame))

shutdownMtRuntime(b)
echo "rightInvokes=", rightInvokes.load(moAcquire),
     " wrongInvokes=", wrongInvokes.load(moAcquire),
     " rightReleases=", rightReleases.load(moAcquire),
     " wrongReleases=", wrongReleases.load(moAcquire),
     " lateFrameInvokes=", lateFrameInvokes.load(moAcquire)
doAssert rightInvokes.load(moAcquire) == 0
doAssert wrongInvokes.load(moAcquire) == 0
doAssert wrongReleases.load(moAcquire) == 0
doAssert lateFrameInvokes.load(moAcquire) == 0
published.close()
publishNow.close()
registered.close()
frameOffered.close()
offered.close()

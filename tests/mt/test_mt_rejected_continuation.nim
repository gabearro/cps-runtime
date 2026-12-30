## Direct continuation submission after scheduler retirement must not destroy
## the owner-affine frame on the rejecting external thread.
import std/[atomics, os]
import cps/mt
from cps/mt/scheduler {.all.} as schedulerParts import tryScheduleContinuation

type
  Probe = object
    ownerThread: int
  LateFrame = ref object of Continuation
    probe: Probe

var
  offered: Channel[pointer]
  wrongReleases: Atomic[int]

proc `=destroy`(p: var Probe) =
  if p.ownerThread != 0 and getThreadId() != p.ownerThread:
    discard wrongReleases.fetchAdd(1, moAcquireRelease)

proc frameStep(c: sink Continuation): Continuation =
  result = nil

proc makeFrame(_: pointer, _: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    var frame: Continuation = LateFrame(
      fn: frameStep,
      state: csSuspended,
      runtimeOwner: cast[CpsRuntime](currentRuntimePointer()),
      probe: Probe(ownerThread: getThreadId()))
    let raw = cast[pointer](frame)
    zeroMem(addr frame, sizeof(frame))
    offered.send(raw)

offered.open()
let rt = newCurrentThreadRuntime()
let scheduler = newScheduler(rt, numWorkers = 1, pinWorkers = false)
doAssert scheduler.schedulePinnedCall(0, makeFrame, nil)
let rawFrame = offered.recv()
scheduler.shutdownScheduler()

var frame: Continuation
copyMem(addr frame, unsafeAddr rawFrame, sizeof(frame))
doAssert not scheduler.tryScheduleContinuation(move(frame))
doAssert wrongReleases.load(moAcquire) == 0
echo "wrongReleases=", wrongReleases.load(moAcquire)
offered.close()

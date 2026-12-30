## An admitted raw callback whose owner dispatcher declines the handoff must
## remain inert on the publishing thread under every memory mode.
import std/[atomics, os]
import cps/runtime
import cps/private/cross_thread_closure
from cps/runtime {.all.} as runtimeParts import
  CallbackNode, allocCallbackNode, fireCallbackNode, freeCallbackNode

type Probe = object
  ownerThread: int

var
  offered: Channel[pointer]
  invokes, rightReleases, wrongReleases: Atomic[int]

proc `=destroy`(p: var Probe) =
  if p.ownerThread == 0: return
  if getThreadId() == p.ownerThread:
    discard rightReleases.fetchAdd(1, moAcquireRelease)
  else:
    discard wrongReleases.fetchAdd(1, moAcquireRelease)

proc makeNode(rawRuntime: pointer) {.thread.} =
  let targetRuntime {.cursor.} = cast[CpsRuntime](rawRuntime)
  let probe = Probe(ownerThread: getThreadId())
  var cb: proc() {.closure.} = proc() =
    discard probe.ownerThread
    discard invokes.fetchAdd(1, moAcquireRelease)
  let node = allocCallbackNode(move(cb), targetRuntime, 0)
  offered.send(cast[pointer](node))

offered.open()
let targetRuntime = newCurrentThreadRuntime()
targetRuntime.ownedClosureDispatcher =
  proc(_: int, _: OwnedClosureTask): bool {.closure, gcsafe.} =
    false
var ownerThread: Thread[pointer]
createThread(ownerThread, makeNode, cast[pointer](targetRuntime))
let node = cast[ptr CallbackNode](offered.recv())
joinThread(ownerThread)

fireCallbackNode(node, admitted = true)
freeCallbackNode(node)
doAssert invokes.load(moAcquire) == 0
doAssert wrongReleases.load(moAcquire) == 0
echo "rightReleases=", rightReleases.load(moAcquire),
     " wrongReleases=", wrongReleases.load(moAcquire)
offered.close()

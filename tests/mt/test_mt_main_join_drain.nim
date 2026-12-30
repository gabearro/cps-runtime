## A main-reactor callback admitted while workers join must run on the main
## owner before the loop's cross-thread queue is retired. Its one nested post
## must also run in the final drain.
import std/[atomics, os, importutils]
import cps/mt

var started, shutdownSeen, published, observed, nested: Atomic[int]
var mainThread: int

proc mainCallback() =
  doAssert getThreadId() == mainThread
  discard observed.fetchAdd(1, moAcquireRelease)
  getEventLoop().postToEventLoop(proc() =
    doAssert getThreadId() == mainThread
    discard nested.fetchAdd(1, moAcquireRelease))

proc owner() =
  let scheduler {.cursor.} =
    cast[Scheduler](cast[pointer](currentRuntime().runtime.schedulerPtr))
  privateAccess(typeof(scheduler[]))
  privateAccess(typeof(scheduler.obj[]))
  started.store(1, moRelease)
  while not scheduler.obj.shutdown.load(moAcquire):
    cpuRelax()
  shutdownSeen.store(1, moRelease)
  while published.load(moAcquire) == 0:
    cpuRelax()

proc setup(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 0
    getEventLoop().scheduleCallback(owner)

proc producer(raw: pointer) {.thread.} =
  while shutdownSeen.load(moAcquire) == 0:
    sleep(0)
  {.cast(gcsafe).}:
    let rt {.cursor.} = cast[CpsRuntime](raw)
    var cb: proc() {.closure.} = mainCallback
    doAssert rt.pinnedCallbackDispatcher(MainReactorCallbackWorker,
                                         move(cb))
  published.store(1, moRelease)

mainThread = getThreadId()
let rt = newMultiThreadRuntime(numWorkers = 1)
setMainRuntime(rt)
setCurrentRuntime(rt)
rt.startMtIoShards(setup)
while started.load(moAcquire) == 0:
  sleep(0)
var sender: Thread[pointer]
createThread(sender, producer, cast[pointer](rt))
shutdownMtRuntime(rt)
joinThread(sender)
doAssert observed.load(moAcquire) == 1,
  "main callback posted during worker join was dropped"
doAssert nested.load(moAcquire) == 1,
  "finite nested main callback post was dropped"
echo "PASS: post-join main-reactor drain delivered both callbacks"

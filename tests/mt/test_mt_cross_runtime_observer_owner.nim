## A callback registered on runtime A belongs to A's owner even if runtime
## B publishes its shared future while A is draining. The second observer
## form takes the callback-node path; both must retain the same owner.
import std/[atomics, importutils, os]
import cps/mt

type Probe = object
  ownerThread: int

var
  offered: Channel[pointer]
  closeNow, publishNow, published: Channel[bool]
  receipts, ownerReleases, wrongReleases: Atomic[int]

proc `=destroy`(p: var Probe) =
  if p.ownerThread != 0:
    if getThreadId() == p.ownerThread:
      discard ownerReleases.fetchAdd(1, moAcquireRelease)
    else:
      discard wrongReleases.fetchAdd(1, moAcquireRelease)

proc owner() =
  let scheduler {.cursor.} =
    cast[Scheduler](cast[pointer](currentRuntime().runtime.schedulerPtr))
  privateAccess(typeof(scheduler[]))
  privateAccess(typeof(scheduler.obj[]))
  let source = newCpsVoidFuture()
  source.ensureShared()
  let probe = Probe(ownerThread: getThreadId())
  source.addCallback(proc() =
    doAssert isSchedulerWorker and currentWorkerId == 0
    doAssert probe.ownerThread == getThreadId()
    discard receipts.fetchAdd(1, moAcquireRelease))
  when defined(cpsTwoObservers):
    source.addCallback(proc() =
      doAssert isSchedulerWorker and currentWorkerId == 0
      discard receipts.fetchAdd(1, moAcquireRelease))
  offered.send(cast[pointer](source))
  closeNow.send(true)
  while not scheduler.obj.shutdown.load(moAcquire): cpuRelax()
  publishNow.send(true)
  doAssert published.recv()
  doAssert source.finished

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
closeNow.open()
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
doAssert closeNow.recv()
shutdownMtRuntime(a)
shutdownMtRuntime(b)
let expected = when defined(cpsTwoObservers): 2 else: 1
doAssert receipts.load(moAcquire) == expected,
  "an admitted callback did not run on its registered owner"
doAssert wrongReleases.load(moAcquire) == 0,
  "a registered callback capture was retired on the publisher runtime"
doAssert ownerReleases.load(moAcquire) > 0,
  "the callback capture was not retired on its registered owner"
published.close()
publishNow.close()
closeNow.close()
offered.close()
echo "PASS: cross-runtime publication retains callback ownership"

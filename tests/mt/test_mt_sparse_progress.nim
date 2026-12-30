## Count worker opportunities while an external producer is paused between
## reservation and publication. Use the actual MT worker and drain policy.
## Only the producer split and a transparent predicate counter are private.
import std/[atomics, importutils]
import cps/mt
import cps/mt/scheduler {.all.}
import cps/private/[cross_thread_closure, mpsc_queue]
from std/nativesockets import SocketHandle
from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, close

const ScanLimit {.intdefine.} = 64
const Dense = 16
static: doAssert ScanLimit > 1
type
  Sample = object
    checks, admitted, posts, ready, timers, reads, raw: int
  Pair = array[2, cint]
  Link = ptr Atomic[pointer]

var
  widths: Channel[int]
  staged, proceed: Channel[bool]
  snapshots, finished: Channel[Sample]
  original {.threadvar.}: SchedulerReactorPredicateHook
  sockets {.threadvar.}: array[Dense, Pair]
  width {.threadvar.}: int
  sampled, retired {.threadvar.}: bool
  counts {.threadvar.}: Sample

proc served(s: Sample): bool =
  s.posts > 0 and s.ready > 0 and s.timers > 0 and s.reads > 0

proc observe() =
  privateAccess(Scheduler)
  privateAccess(SchedulerObj)
  if not sampled and (counts.checks >= ScanLimit or counts.served):
    sampled = true
    let scheduler {.cursor.} = cast[Scheduler](cast[pointer](currentRuntime().runtime.schedulerPtr))
    # Restore the original hook on its only worker before resuming the producer.
    scheduler.obj.reactorShouldDrain = original
    snapshots.send(counts)
    doAssert proceed.recv()
  if not retired and counts.raw == 1 and counts.served:
    retired = true
    for i in 0 ..< width:
      getEventLoop().unregister(sockets[i][0].int)
      for fd in sockets[i]: discard posix.close(fd)
    finished.send(counts)

proc counted(ctx: pointer, worker: int): bool {.nimcall, gcsafe.} =
  result = original(ctx, worker)
  inc counts.checks
  if result: inc counts.admitted
  {.cast(gcsafe).}: observe()

proc published(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  inc counts.raw
  {.cast(gcsafe).}: observe()

proc posted(ctx: pointer) {.nimcall, gcsafe.} =
  inc counts.posts
  {.cast(gcsafe).}: observe()

proc due() =
  inc counts.timers
  observe()

proc ready() =
  inc counts.ready
  observe()

proc readable() =
  inc counts.reads
  observe()

proc prepare() =
  privateAccess(Scheduler)
  privateAccess(SchedulerObj)
  let scheduler {.cursor.} = cast[Scheduler](cast[pointer](currentRuntime().runtime.schedulerPtr))
  let loop = getEventLoop()
  discard loop.poll()
  counts = default(Sample)
  sampled = false
  retired = false
  width = widths.recv()
  for i in 0 ..< width:
    doAssert posix.socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, sockets[i]) == 0
    loop.armReadWatch(SocketHandle(sockets[i][0]), readable)
  var ch = 'x'
  doAssert posix.write(sockets[0][1], addr ch, 1) == 1
  loop.scheduleCallback(ready)
  loop.registerTimer(0, due)
  loop.postRawToEventLoop(posted, nil)
  doAssert loop.userIoHandleCount() == width
  original = scheduler.obj.reactorShouldDrain
  doAssert original != nil
  scheduler.obj.reactorShouldDrain = counted
  staged.send(true)
  doAssert proceed.recv()

proc setup(worker: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 0 and deferCurrentWorker(prepare)

proc exercise(n: int): bool =
  privateAccess(Scheduler)
  privateAccess(SchedulerObj)
  privateAccess(WorkerState)
  privateAccess(PinnedItem)
  privateAccess(MpscQueue)
  privateAccess(MpscNode)
  let rt = newMultiThreadRuntime(numWorkers = 1)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  let scheduler {.cursor.} = cast[Scheduler](cast[pointer](rt.schedulerPtr))
  widths.send(n)
  rt.startMtIoShards(setup)
  doAssert staged.recv()
  # Same single reservation and matching link as enqueue. The worker runs
  # between them and the publisher remains alive until the link is visible.
  var payload = PinnedItem(raw: true, task: OwnedClosureTask(fn: cast[pointer](published)))
  let node = allocNode(payload)
  let ws = scheduler.obj.workers[0]
  let prev = cast[Link](ws.pinnedQueue.tail.exchange(cast[pointer](addr node.next), moAcquireRelease))
  proceed.send(true)
  let before = snapshots.recv()
  prev[].store(cast[pointer](node), moRelease)
  scheduler.obj.wakeWorkerIfParked(0)
  proceed.send(true)
  let after = finished.recv()
  shutdownMtRuntime(rt)
  doAssert before.raw == 0 and after.raw == 1 and after.served
  doAssert after.posts == 1 and after.ready == 1 and after.timers == 1
  echo "registrations=", n, " only_one_readable=true before_link=", before,
    " after_link=", after
  result = before.served

widths.open()
staged.open()
proceed.open()
snapshots.open()
finished.open()
let sparseProgress = exercise(1)
let denseProgress = exercise(Dense)
finished.close()
snapshots.close()
proceed.close()
staged.close()
widths.close()
doAssert sparseProgress and denseProgress

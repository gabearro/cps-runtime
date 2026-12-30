## An over-aligned worker must be properly placed with either allocator.
## Run with -d:useMalloc as well as Nim's default memory manager.
import std/importutils
import cps/[runtime, eventloop]
import cps/mt/scheduler {.all.}
import cps/private/[cache_layout, chase_lev, mpsc_queue, mpsc_ring]

proc exercise(count: int) =
  privateAccess(Scheduler)
  privateAccess(SchedulerObj)
  privateAccess(WorkerSet)
  privateAccess(WorkerState)
  let rt = newCurrentThreadRuntime()
  let sched = newScheduler(rt, count, maxGlobalQueue = 64,
                           pinWorkers = false, waitForSetup = true)
  defer: sched.shutdownScheduler()
  let workers = sched.obj.workers
  doAssert workers.count == count
  let base = cast[uint](workers.storage)
  let start = cast[uint](workers.first)
  let width = uint(alignof(WorkerState))
  doAssert start >= base and start - base < width
  for i in 0 ..< count:
    let state = workers[i]
    let p = cast[uint](state)
    doAssert p == start + uint(i * sizeof(WorkerState))
    doAssert p mod width == 0
    doAssert p + uint(sizeof(WorkerState)) <= base + uint(workerStorageSize(count))
    # These addresses are stable while the scheduler owns the block.
    privateAccess(typeof(state.deque))
    privateAccess(typeof(state.injectQueue))
    privateAccess(typeof(state.pinnedQueue))
    template line(field: untyped): uint =
      cast[uint](addr field) div uint(CpsCacheLineBytes)
    doAssert line(state.deque.top) != line(state.deque.bottom)
    doAssert line(state.injectQueue.enqueuePos) != line(state.injectQueue.dequeuePos)
    doAssert line(state.pinnedQueue.stub) != line(state.pinnedQueue.tail)
    doAssert line(state.nextTicket) != line(state.parked)
    if i > 0:
      doAssert line(workers[i-1].parked) != line(state.deque.top)

proc exerciseReactor() =
  # The same queue type is embedded in a managed EventLoop. Hold several
  # loops at once so the allocator cannot recycle a single lucky address.
  var loops: array[16, EventLoop]
  for loop in loops.mitems:
    loop = newEventLoop()
    privateAccess(typeof(loop.crossThreadQueue))
    let owner = cast[uint](addr loop.crossThreadQueue.stub)
    let producers = cast[uint](addr loop.crossThreadQueue.tail)
    let spacing = uint(CpsCacheLineBytes)
    doAssert cast[uint](loop) mod uint(alignof(typeof(loop[]))) == 0
    doAssert producers mod spacing == 0
    doAssert owner div spacing != producers div spacing
    doAssert loop.crossThreadQueue.isInitialized()
    doAssert loop.crossThreadQueue.isEmpty()
  for loop in loops:
    doAssert loop.userIoHandleCount() == 0

exerciseReactor()
for n in [1, 3, 4, 7]: exercise(n)
for n in [0, -1, high(int)]:
  var rejected = false
  try: discard workerStorageSize(n)
  except ValueError: rejected = true
  doAssert rejected
echo "PASS aligned worker storage"

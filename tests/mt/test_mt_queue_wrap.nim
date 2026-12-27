## Reach wrap boundaries deterministically on each native word size.
import std/[atomics, importutils]
import cps/mt/scheduler {.all.}
import cps/private/[cross_thread_closure, mpsc_ring]

# Seed one already-empty FIFO near native unsigned wrap. No calls are
# issued through the label pointers. Every pair must come back intact.

proc marker() {.nimcall.} = discard

proc ownerQueue(capacity: int, grow: bool) =
  privateAccess(WorkerState)
  var state: WorkerState
  let ws = addr state
  if capacity > LocalPinnedCapacity:
    state.localStorage = newSeq[OwnedClosureTask](capacity)
  state.localPinnedHead = high(uint) - uint(capacity div 2)
  state.localPinnedTail = state.localPinnedHead
  var put, got: int
  template pushOne() =
    inc put
    var task = OwnedClosureTask(fn: cast[pointer](marker), env: cast[pointer](put))
    ws.pushLocalPinned(task)
    doAssert ws.localPinnedLen == uint(put - got)
  template popOne() =
    inc got
    let item = ws.popLocalPinned()
    doAssert item.fn == cast[pointer](marker) and cast[int](item.env) == got
    doAssert ws.localPinnedLen == uint(put - got)
  for _ in 1 .. capacity: pushOne()
  doAssert state.localPinnedTail < state.localPinnedHead
  for _ in 1 .. capacity div 4: popOne()
  for _ in 1 .. capacity div 4: pushOne()
  if grow:
    pushOne()
    doAssert state.localStorage.len == 2 * capacity
  while got < put: popOne()
  doAssert state.localPinnedTail == state.localPinnedHead
  doAssert ws.popLocalPinned().fn == nil
  pushOne()
  popOne()

for size in [LocalPinnedCapacity, 32, 64, 1024]:
  for grow in [false, true]:
    ownerQueue(size, grow)
echo "PASS: unsigned cursor rollover, refill and wrapped growth preserve order"

# Producer routing is a thread-local hint. It must remain a valid index
# when either the scheduler seed or the local cursor crosses a word edge.

proc injectRoute() =
  privateAccess(SchedulerObj)
  var state: SchedulerObj
  let owner = addr state
  state.numWorkers = 3
  injectScheduler = cast[pointer](owner)
  injectCursor = high(typeof(injectCursor)) - 1
  for i in 1 .. 8:
    let at = owner.nextInjectStart()
    doAssert at >= 0 and at < state.numWorkers
  injectScheduler = nil
  state.routeSeed.store(-2, moRelease)
  for i in 1 .. 8:
    let at = owner.nextInjectStart()
    doAssert at >= 0 and at < state.numWorkers
  injectScheduler = nil

injectRoute()
echo "PASS: injection shard selection stays in range at producer cursor wrap"

# Scalar model of a quiescent empty ring after many prior round trips.
# Exercise the signed boundary in checked builds on any word size.

proc injectRing(start: int) =
  privateAccess(MpscRingQueue)
  var q: MpscRingQueue[int]
  q.initMpscRingQueue(4)
  defer: q.deinitMpscRingQueue()
  privateAccess(typeof(q.slots[0]))
  q.dequeuePos = start
  q.enqueuePos.store(start, moRelaxed)
  for i in 0 ..< q.capacity:
    let at = start +% i
    q.slots[at and q.mask].sequence.store(at, moRelaxed)
  var sent, got: int
  for round in 1 .. 4:
    doAssert q.canPark() and q.isEmpty()
    for i in 1 .. q.capacity:
      inc sent
      var label = sent
      doAssert q.tryEnqueue(label)
      doAssert not q.canPark() and not q.isEmpty()
    var extra = -1
    doAssert not q.tryEnqueue(extra)
    for i in 1 .. q.capacity:
      inc got
      var label: int
      doAssert q.tryDequeue(label) and label == got
    doAssert q.canPark() and q.isEmpty()

for start in [high(int) - 6, high(int) - 1, high(int), -3]:
  injectRing(start)
echo "PASS: MPSC positions, slot generations and park checks survive wrap"

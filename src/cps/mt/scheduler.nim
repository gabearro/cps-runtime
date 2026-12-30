## Work-Stealing Scheduler for CPS MT Runtime
##
## Each worker rotates through its pinned inbox, local callbacks,
## public CPU deque and injection shard. After eight productive I/O
## polls without published local work, it tries one peer's public deque.
## An idle worker checks all peers before announcing that it will park.
## A pinned callback or continuation remains on its owning worker.

import std/[cpuinfo, atomics, sysatomics, os, locks, monotimes]
import ../runtime
from ../runtime {.all.} as schedulerGate import
  beginSchedulerBorrow, endSchedulerBorrow, dispatcherBorrowActive
import ../private/cache_layout
import ../private/chase_lev
import ../private/mpsc_queue
import ../private/mpsc_ring
import ../private/xorshift
import ../private/turn_budget
import ../private/atomic_parker
import ../private/worker_caches
import ../private/cross_thread_closure
when defined(linux):
  import ../private/platform

const
  DefaultGlobalQueueCapacity = 65536
  LocalPinnedCapacity = 16
  # Only an owner with no published CPU task reaches this many
  # productive I/O turns. Try one peer, never a full scan under load.
  PeerProbeInterval = 8
  # Bound uninterrupted continuation batches before servicing the worker's
  # reactor. Sixty-four avoids excessive non-blocking selector polls while
  # keeping I/O latency bounded; builds can override it for unusual workloads.
  CpsMtIoPollQuantum {.intdefine.} = 64

static:
  doAssert CpsMtIoPollQuantum > 0
  doAssert LocalPinnedCapacity > 0 and
    (LocalPinnedCapacity and (LocalPinnedCapacity - 1)) == 0

type
  SchedulerTask* = proc() {.closure, gcsafe.}
  SchedulerPinnedCall* = proc(ctx: pointer, workerId: int) {.nimcall, gcsafe.}
  OwnedSchedulerTask = OwnedClosureTask
  SchedulerReactorHook* = proc(ctx: pointer, workerId: int) {.nimcall, gcsafe.}
  SchedulerReactorPollHook* = proc(ctx: pointer, workerId: int): bool {.nimcall, gcsafe.}
  SchedulerReactorPredicateHook* = proc(ctx: pointer, workerId: int): bool {.nimcall, gcsafe.}
  SchedulerRetireHook = proc(ctx: pointer) {.nimcall, gcsafe.}

  PinnedItem = object
    # Raw calls and closures both fit in two words. Keep the distinction
    # in the queue, without allocating a separate call on the sender.
    task: OwnedSchedulerTask
    raw: bool

  WorkerState = object
    deque: ChaseLevDeque[OwnedSchedulerTask]  ## Lock-free work-stealing deque
    injectQueue: MpscRingQueue[OwnedSchedulerTask]  ## Bounded external submissions
    pinnedQueue: MpscQueue[PinnedItem]  ## Worker-pinned tasks
    localPinned: array[LocalPinnedCapacity, OwnedSchedulerTask]
    localPinnedHead: uint
    localPinnedTail: uint
    nextTicket: uint  # Owner only, shared with nested synchronous waits.
    localStorage: seq[OwnedSchedulerTask]  ## Expanded FIFO, allocated only on overflow.
    # Other producers read parked and wake the parker. Keep those
    # accesses off the line updated by every owner queue rotation.
    parker {.align(CpsCacheLineBytes).}: AtomicParker
    parked: Atomic[bool]

  WorkerSet = object
    first: ptr UncheckedArray[WorkerState]
    count: int
    storage: pointer

  WorkerArg = object
    scheduler: ptr SchedulerObj
    idx: int
    cpuId: int
    runtime: pointer

  WorkerStartup = object
    waitForSetup: bool
    failed, released: Atomic[bool]
    ready: Atomic[int]
    parent, workers: AtomicParker

  # Protected by drainLock. An all-idle observation can start retirement,
  # but it cannot finish the drain until every publisher has returned.
  RetirementPhase = enum
    publishersOpen, publishersClosing, publishersClosed

  SchedulerObj = object
    startup: WorkerStartup
    workers: WorkerSet
    threads: seq[Thread[WorkerArg]]
    numWorkers: int
    shutdown: Atomic[bool]
    drainLock: Lock
    drainIdle: int
    drainDone: bool
    retirement: RetirementPhase
    retireCtx: pointer
    retireHook: SchedulerRetireHook
    parkedCount: Atomic[int]
    wakeCursor: Atomic[int]
    routeSeed: Atomic[int]
    reactorCtx: pointer
    reactorSetup: SchedulerReactorHook
    reactorPoll: SchedulerReactorHook
    reactorPollNow: SchedulerReactorPollHook
    reactorShouldDrain: SchedulerReactorPredicateHook
    reactorWake: SchedulerReactorHook
    reactorTeardown: SchedulerReactorHook

  RemoteClosure = object
    task: OwnedSchedulerTask
    sourceWorker: int

  ReturnedClosure = object
    task: OwnedSchedulerTask
    route: ClosureReturnRoute

  Scheduler* {.acyclic.} = ref object
    obj: ptr SchedulerObj

# allocShared0 need not meet an over-aligned type's alignment, in
# particular when the application uses the system allocator. Allocate
# once, align the first worker, and retain the original base for release
# after all threads, including a partial startup, have joined.
const WorkerAlignment = alignof(WorkerState)
static:
  doAssert WorkerAlignment > 0
  doAssert sizeof(WorkerState) mod WorkerAlignment == 0

proc workerStorageSize(n: int): int =
  const extra = WorkerAlignment - 1
  if n <= 0 or n > (high(int) - extra) div sizeof(WorkerState):
    raise newException(ValueError, "Invalid scheduler worker count")
  n * sizeof(WorkerState) + extra

proc initWorkers(group: var WorkerSet, n, bytes: int) =
  group.storage = allocShared0(bytes)
  let base = cast[uint](group.storage)
  let remainder = base mod uint(WorkerAlignment)
  let offset = if remainder == 0: 0'u else: uint(WorkerAlignment) - remainder
  group.first = cast[ptr UncheckedArray[WorkerState]](base + offset)
  group.count = n

proc `[]`(group: WorkerSet, i: int): ptr WorkerState {.inline.} =
  assert i >= 0 and i < group.count
  addr group.first[i]

iterator items(group: WorkerSet): ptr WorkerState =
  for i in 0 ..< group.count: yield group[i]

# Thread-local worker index within the scheduler (for deque access).
# Only meaningful when isSchedulerWorker is true.
var workerIdx {.threadvar.}: int
var injectScheduler {.threadvar.}: pointer
var injectCursor {.threadvar.}: uint

proc continuationTaskMarker() {.nimcall, gcsafe.} = discard
proc remoteInvokeMarker() {.nimcall, gcsafe.} = discard
proc remoteReleaseMarker() {.nimcall, gcsafe.} = discard
proc returnedInvokeMarker() {.nimcall, gcsafe.} = discard
proc wakeWorkerIfParked(s: ptr SchedulerObj, workerId: int) {.inline, gcsafe.}

proc takeTask(task: var SchedulerTask): OwnedSchedulerTask {.inline.} =
  ## SchedulerTask is Nim's two-word closure pair. Transfer it without an RC
  ## edge so ORC never records a cycle root on the producer thread.
  result = takeClosureTask(task)

proc takeContinuation(c: var Continuation): OwnedSchedulerTask {.inline.} =
  result.fn = cast[pointer](continuationTaskMarker)
  result.env = cast[pointer](c)
  zeroMem(addr c, sizeof(c))

proc releaseContinuation(task: var OwnedSchedulerTask) {.inline.} =
  var c: Continuation
  copyMem(addr c, addr task.env, sizeof(c))
  task.fn = nil
  task.env = nil

proc pushPinned(ws: ptr WorkerState, task: sink OwnedSchedulerTask,
                raw = false) {.inline.} =
  var item = PinnedItem(task: task, raw: raw)
  enqueue(ws.pinnedQueue, allocNode(item))

when not compileOption("gc", "atomicArc"):
  proc prepareCpuReturn(task: var OwnedSchedulerTask, source: int) {.inline.} =
    let remote = allocMessage(RemoteClosure)
    remote.task = task
    remote.sourceWorker = source
    task = OwnedSchedulerTask(
      fn: cast[pointer](remoteInvokeMarker), env: cast[pointer](remote))

proc forRelease(task: OwnedSchedulerTask): OwnedSchedulerTask {.inline.} =
  # A closure's code pointer owns nothing. Its environment carries the
  # release obligation, so the code word is free to hold the dispatch tag.
  # This pair must only be destroyed, never invoked.
  OwnedSchedulerTask(fn: cast[pointer](remoteReleaseMarker), env: task.env)

proc runBorrowed(s: ptr SchedulerObj, source: int,
                 task: var OwnedSchedulerTask) =
  var scope = RemoteBorrow(source: source)
  withRemoteBorrow(scope):
    try:
      callBorrowedClosure(task)
    except CatchableError:
      discard
  # A static callback may still post borrowed replies. It has no
  # captured graph to retire after the borrow scope has finished.
  var releaseTask = forRelease(task)
  task = default(OwnedSchedulerTask)
  if releaseTask.env == nil: return
  let ws = s.workers[source]
  # Replies that borrow this closure must precede its release in the
  # same FIFO. Keep the bounded return path nonblocking on saturation.
  if scope.orderedRelease or not ws.injectQueue.tryEnqueue(releaseTask):
    ws.pushPinned(releaseTask)
  s.wakeWorkerIfParked(source)

proc runTask(s: ptr SchedulerObj,
             task: var OwnedSchedulerTask) {.inline.} =
  if task.fn == cast[pointer](continuationTaskMarker):
    var c: Continuation
    copyMem(addr c, addr task.env, sizeof(c))
    task.fn = nil
    task.env = nil
    discard runUntilSuspend(move(c))
  elif task.fn == cast[pointer](remoteInvokeMarker):
    let remote = cast[ptr RemoteClosure](task.env)
    let source = remote.sourceWorker
    task = remote.task
    freeMessage(remote)
    if source == currentWorkerId:
      try:
        runClosureTask(task, SchedulerTask)
      except CatchableError:
        discard
    else:
      runBorrowed(s, source, task)
  elif task.fn == cast[pointer](remoteReleaseMarker):
    releaseClosureTask(task, SchedulerTask)
  elif task.fn == cast[pointer](returnedInvokeMarker):
    let returned = cast[ptr ReturnedClosure](task.env)
    task.fn = nil
    task.env = nil
    try:
      callBorrowedClosure(returned.task)
    except CatchableError:
      discard
    returned.route.release(returned.route.ctx, returned.route.owner,
                           returned.task)
    freeMessage(returned)
  else:
    try:
      runClosureTask(task, SchedulerTask)
    except CatchableError:
      discard

proc floorPowerOfTwo(value: int): int {.inline.} =
  ## Largest power of two not greater than a positive value.
  result = 1
  while result <= value shr 1:
    result = result shl 1

proc popLocal(ws: ptr WorkerState): OwnedSchedulerTask {.inline.} =
  ## Claim the oldest job, using the same arbitration as a peer. New
  ## submissions cannot displace an older job on a saturated worker.
  ws.deque.claimOldest()

proc popInjected(ws: ptr WorkerState): OwnedSchedulerTask {.inline.} =
  ## Pop from this worker's lock-free MPSC injection shard.
  var task: OwnedSchedulerTask
  if ws.injectQueue.tryDequeue(task):
    result = task
  else:
    result = default(OwnedSchedulerTask)

proc popPinned(ws: ptr WorkerState, raw: var bool): OwnedSchedulerTask {.inline.} =
  var item: PinnedItem
  if not ws.pinnedQueue.tryTake(item): return
  raw = item.raw
  result = item.task

proc localPinnedLen(ws: ptr WorkerState): uint {.inline.} =
  # Each cursor may wrap. The outstanding count always fits in uint,
  # and power-of-two storage keeps the slot masks valid across wrap.
  ws.localPinnedTail - ws.localPinnedHead

proc ownerHasLocalWork(): bool {.nimcall, gcsafe.} =
  # Called on the worker itself at the last possible point before a
  # blocking I/O wait. Only this owner may inspect its local FIFO.
  if currentSchedulerPtr == nil or workerIdx < 0: return false
  let ws = cast[ptr SchedulerObj](currentSchedulerPtr).workers[workerIdx]
  ws.localPinnedLen != 0 or not ws.deque.isEmpty()

proc growLocalPinned(ws: ptr WorkerState, task: var OwnedSchedulerTask) {.noinline.} =
  # Full storage is a wrapped FIFO. Move into the new array in service
  # order once per growth. The first spill moves the inline entries.
  let capacity = int(ws.localPinnedLen)
  var larger = newSeq[OwnedSchedulerTask](capacity * 2)
  for i in 0 ..< capacity:
    let at = (ws.localPinnedHead + uint(i)) and uint(capacity - 1)
    if ws.localStorage.len == 0:
      larger[i] = move(ws.localPinned[at])
    else:
      larger[i] = move(ws.localStorage[at])
  # Install the triggering item before publishing the expanded ring.
  larger[capacity] = move(task)
  ws.localStorage = move(larger)
  ws.localPinnedHead = 0
  ws.localPinnedTail = uint(capacity) + 1

proc pushLocalPinned(ws: ptr WorkerState,
                     task: var OwnedSchedulerTask) {.inline.} =
  let n = ws.localPinnedLen
  if ws.localStorage.len == 0 and n < uint(LocalPinnedCapacity):
    let slot = ws.localPinnedTail and uint(LocalPinnedCapacity - 1)
    ws.localPinned[slot] = move(task)
  else:
    if unlikely(n >= uint(ws.localStorage.len)):
      ws.growLocalPinned(task)
      return
    let slot = ws.localPinnedTail and (uint(ws.localStorage.len) - 1)
    ws.localStorage[slot] = move(task)
  inc ws.localPinnedTail

proc activeOwnerQueue(rt: CpsRuntime, target: int): ptr SchedulerObj {.inline.} =
  # Only an active participant in this scheduler's drain barrier may
  # publish a completion after new submissions close. During teardown
  # workerIdx has been cleared and there are no remaining turns.
  if rt == nil or not isSchedulerWorker or workerIdx < 0 or target < 0 or
      currentRuntimePointer() != cast[pointer](rt) or
      rt.schedulerPtr == nil: return nil
  let sched {.cursor.} = cast[Scheduler](cast[pointer](rt.schedulerPtr))
  let obj = sched.obj
  if obj != nil and currentSchedulerPtr == cast[pointer](obj) and
      target < obj.numWorkers:
    return obj

proc enqueueCompletion(s: ptr SchedulerObj, target: int,
                       task: sink OwnedSchedulerTask) {.inline.} =
  # The registration already belongs to the target, independent of how
  # many callbacks were registered. The publisher does not own it.
  let ws = s.workers[target]
  if workerIdx == target:
    ws.pushLocalPinned(task)
  else:
    ws.pushPinned(move(task))
    s.wakeWorkerIfParked(target)

proc scheduleAdmittedCallback(s: Scheduler, target: int,
                              cb: var proc() {.closure.}): bool
proc scheduleAdmittedOwned(s: Scheduler, target: int,
                           task: OwnedClosureTask): bool

proc queueOwnerCompletion(rt: CpsRuntime, target: int,
                          cb: var proc() {.closure.}): bool {.nimcall, gcsafe.} =
  let s = rt.activeOwnerQueue(target)
  if s != nil:
    s.enqueueCompletion(target, takeClosureTask(cb))
    return true
  # A registration predating shutdown retains its owner while the drain
  # barrier is open. An external publisher is not a scheduler participant,
  # so serialize its delivery with the barrier's final empty check.
  if rt.dispatcherBorrowActive():
    let sched {.cursor.} = cast[Scheduler](cast[pointer](rt.schedulerPtr))
    if sched == nil: return false
    {.cast(gcsafe).}:
      return sched.scheduleAdmittedCallback(target, cb)
  if not rt.beginSchedulerBorrow(): return false
  try:
    let sched {.cursor.} = cast[Scheduler](cast[pointer](rt.schedulerPtr))
    if sched == nil: return false
    {.cast(gcsafe).}:
      result = sched.scheduleAdmittedCallback(target, cb)
  finally:
    rt.endSchedulerBorrow()

proc queueRegisteredCompletion(rt: CpsRuntime, target: int,
                               task: OwnedClosureTask): bool {.inline.} =
  let s = rt.activeOwnerQueue(target)
  if task.fn == nil: return false
  if s != nil:
    s.enqueueCompletion(target, task)
    return true
  if rt.dispatcherBorrowActive():
    let sched {.cursor.} = cast[Scheduler](cast[pointer](rt.schedulerPtr))
    if sched == nil: return false
    return sched.scheduleAdmittedOwned(target, task)
  if not rt.beginSchedulerBorrow(): return false
  try:
    let sched {.cursor.} = cast[Scheduler](cast[pointer](rt.schedulerPtr))
    if sched == nil: return false
    result = sched.scheduleAdmittedOwned(target, task)
  finally:
    rt.endSchedulerBorrow()

proc popLocalPinned(ws: ptr WorkerState): OwnedSchedulerTask {.inline.} =
  let pos = ws.localPinnedHead
  if pos == ws.localPinnedTail: return
  if ws.localStorage.len == 0:
    result = move(ws.localPinned[pos and uint(LocalPinnedCapacity - 1)])
  else:
    result = move(ws.localStorage[pos and (uint(ws.localStorage.len) - 1)])
  ws.localPinnedHead = pos + 1

proc wakeParkedWorker(s: ptr SchedulerObj, workerId: int) {.inline.} =
  # With no poll hook the worker always sleeps on its parker. During the
  # shutdown barrier even reactor workers switch to that wait mechanism.
  if s.reactorWake != nil:
    s.reactorWake(s.reactorCtx, workerId)
  if s.reactorPoll == nil or s.reactorWake == nil or s.shutdown.load(moAcquire):
    s.workers[workerId].parker.notifyOne()

proc wakeWorkerIfParked(s: ptr SchedulerObj, workerId: int) {.inline, gcsafe.} =
  ## Wake one exact worker. The epoch prevents lost notifications if the
  ## worker is between publishing ``parked`` and entering the kernel wait.
  let ws = s.workers[workerId]
  if ws.parked.load(moAcquire):
    s.wakeParkedWorker(workerId)

proc wakeOneWorkerIfParked(s: ptr SchedulerObj, owner: int) {.inline.} =
  # The poll hook can submit work while its own parked flag is still
  # set. Rotate over the other workers first so a peer can steal it.
  let peers = s.numWorkers - 1
  if peers > 0:
    var rank = int(cast[uint](s.wakeCursor.fetchAdd(1, moRelaxed)) mod uint(peers))
    for _ in 0 ..< peers:
      let workerId = rank + ord(rank >= owner)
      if s.workers[workerId].parked.load(moAcquire):
        s.wakeParkedWorker(workerId)
        return
      inc rank
      if rank == peers: rank = 0
  # A custom poll hook may need its own signal before it returns.
  s.wakeWorkerIfParked(owner)

proc wakeAllWorkersIfParked(s: ptr SchedulerObj) {.inline.} =
  ## Wake every parked worker during shutdown.
  # Join the same atomic modification order as the worker's park increment.
  # If we come first, its acquire sees shutdown before it can enter poll.
  # If it comes first, we see its published parked flag and wake the reactor.
  # A load alone permits both sides to miss the other's release store.
  if s.parkedCount.fetchAdd(0, moAcquireRelease) <= 0:
    return
  for workerId in 0 ..< s.numWorkers:
    if s.workers[workerId].parked.load(moAcquire):
      s.wakeParkedWorker(workerId)

proc nextInjectStart(s: ptr SchedulerObj): int {.inline.} =
  ## Seed each producer once, then route without a shared atomic hot spot.
  if injectScheduler != cast[pointer](s):
    injectScheduler = cast[pointer](s)
    injectCursor = cast[uint](s.routeSeed.fetchAdd(1, moRelaxed))
  result = int(injectCursor mod uint(s.numWorkers))
  inc injectCursor

proc tryEnqueueInjectTask(s: ptr SchedulerObj, task: var OwnedSchedulerTask,
                          start: int): bool {.inline.} =
  ## Probe every bounded shard once, starting at the producer's preferred worker.
  for offset in 0 ..< s.numWorkers:
    let ws = s.workers[(start + offset) mod s.numWorkers]
    if ws.injectQueue.tryEnqueue(task):
      s.wakeWorkerIfParked((start + offset) mod s.numWorkers)
      return true

proc enqueueInjectTaskBlocking(s: ptr SchedulerObj,
                               task: var OwnedSchedulerTask): bool =
  var spins = 256
  var start = s.nextInjectStart()
  while not s.shutdown.load(moAcquire):
    if s.tryEnqueueInjectTask(task, start):
      return true
    start = (start + 1) mod s.numWorkers
    # Full shards already guarantee runnable work. Workers recheck their rings
    # after publishing the parked state, so no extra wake probe is needed here.
    if spins > 0:
      cpuRelax()
      dec spins
    else:
      sleep(0)
      spins = 256
  result = false

proc stealFrom(ws: ptr WorkerState): OwnedSchedulerTask {.inline.} =
  ## Thief: steal from peer's deque (FIFO, lock-free CAS).
  ws.deque.claimOldest()

proc hasInboxWork(ws: ptr WorkerState): bool {.inline.} =
  not ws.pinnedQueue.canPark() or not ws.injectQueue.canPark()

proc drainedForShutdown(s: ptr SchedulerObj, ws: ptr WorkerState): bool =
  ## A callback executed on another worker can return its closure to this
  ## worker. Keep all owners running until every worker is idle at once.
  let epoch = ws.parker.prepareWait()
  acquire(s.drainLock)
  ws.parked.store(true, moRelease)
  if ws.hasInboxWork():
    ws.parked.store(false, moRelease)
    release(s.drainLock)
    return false
  inc s.drainIdle
  if s.drainIdle == s.numWorkers:
    # Close external admission only after every worker reaches the drain
    # barrier. Release the barrier lock while existing publishers finish,
    # because they may need it to enqueue their already admitted work.
    if s.retirement == publishersOpen:
      s.retirement = publishersClosing
      let retireHook = s.retireHook
      let retireCtx = s.retireCtx
      release(s.drainLock)
      if retireHook != nil: retireHook(retireCtx)
      acquire(s.drainLock)
      s.retirement = publishersClosed
    # An owner can leave, run a callback and return here while a publisher
    # still owes it another callback. Only the worker running the retirement
    # hook knows that all admitted publishers have returned.
    if s.retirement == publishersClosed and s.drainIdle == s.numWorkers:
      s.drainDone = true
      for peer in s.workers:
        if peer.hasInboxWork(): s.drainDone = false
      if s.drainDone:
        for peer in s.workers: peer.parker.notifyOne()
      else:
        for peer in s.workers:
          if peer.hasInboxWork(): peer.parker.notifyOne()
  if not s.drainDone:
    release(s.drainLock)
    ws.parker.wait(epoch)
    acquire(s.drainLock)
  dec s.drainIdle
  ws.parked.store(false, moRelease)
  result = s.drainDone
  release(s.drainLock)

proc freeWorkers(obj: ptr SchedulerObj) =
  for i in 0 ..< obj.numWorkers:
    # Drain remaining items so their ref counts are properly released
    # before the buffer is freed. All workers have stopped at this point.
    drainAll(obj.workers[i].deque)
    destroyChaseLevDeque(obj.workers[i].deque)
    deinitMpscRingQueue(obj.workers[i].injectQueue)
    discardAll(obj.workers[i].pinnedQueue)

  deallocShared(obj.workers.storage)
  deinitLock(obj.drainLock)
  reset(obj.threads)
  deallocShared(obj)

proc startWorker(s: ptr SchedulerObj, idx: int): bool =
  # A partially created pool cannot drain a barrier sized for all workers.
  # Keep every worker out of that barrier until launch has succeeded.
  # The MT runtime also requires every reactor to have a working wake fd.
  var prepared = false
  if s.startup.waitForSetup:
    try:
      if s.reactorSetup != nil: s.reactorSetup(s.reactorCtx, idx)
      prepared = true
    except CatchableError:
      s.startup.failed.store(true, moRelease)
    if s.startup.ready.fetchAdd(1, moAcquireRelease) + 1 == s.numWorkers:
      s.startup.parent.notifyOne()

  while true:
    let epoch = s.startup.workers.prepareWait()
    if s.startup.released.load(moAcquire): break
    s.startup.workers.wait(epoch)
  if s.startup.failed.load(moAcquire):
    workerIdx = -1
    if prepared and s.reactorTeardown != nil: s.reactorTeardown(s.reactorCtx, idx)
    return false
  # Custom scheduler setup remains asynchronous. It may depend on work
  # submitted by the caller immediately after newScheduler returns.
  if not s.startup.waitForSetup and s.reactorSetup != nil:
    s.reactorSetup(s.reactorCtx, idx)
  true

proc releaseStartup(s: ptr SchedulerObj) =
  s.startup.released.store(true, moRelease)
  s.startup.workers.notifyAll()

proc takeWorkerTask(myState: ptr WorkerState, raw: var bool): OwnedSchedulerTask {.inline.} =
  # Four consecutive tickets per source. Start at the current ticket,
  # skip a miss to the next range and wrap once to check a skipped prefix.
  block selected:
    var slot = myState.nextTicket
    var prefixEnd = 0'u
    while true:
      template visit(boundary, dequeue: untyped) =
        if slot < boundary:
          result = dequeue
          if result.fn != nil:
            myState.nextTicket = slot + 1'u
            break selected
          if prefixEnd == boundary: break
          slot = boundary

      visit(4'u, popPinned(myState, raw))
      visit(8'u, popLocalPinned(myState))
      visit(12'u, popLocal(myState))
      result = popInjected(myState)
      if result.fn != nil:
        myState.nextTicket = (slot + 1'u) and 15'u
        break selected
      if myState.nextTicket < 4'u: break
      prefixEnd = myState.nextTicket and 12'u
      slot = 0
    # An idle selector returns directly to the pinned-first scan.
    myState.nextTicket = 0

proc runWorkerTask(s: ptr SchedulerObj, id: int, task: var OwnedSchedulerTask,
                   raw: bool, borrowed = -1) {.inline.} =
  if raw:
    try:
      cast[SchedulerPinnedCall](task.fn)(task.env, id)
    except CatchableError:
      discard
  elif borrowed >= 0:
    runBorrowed(s, borrowed, task)
  else:
    {.cast(gcsafe).}:
      runTask(s, task)

proc enterPark(s: ptr SchedulerObj, ws: ptr WorkerState) {.inline.} =
  ws.parked.store(true, moRelease)
  discard s.parkedCount.fetchAdd(1, moAcquireRelease)

proc leavePark(s: ptr SchedulerObj, ws: ptr WorkerState) {.inline.} =
  ws.parked.store(false, moRelease)
  discard s.parkedCount.fetchSub(1, moAcquireRelease)

proc serviceOwnerWait(mayBlock: bool) {.nimcall, gcsafe.} =
  # A synchronous wait can itself depend on one of our pending jobs.
  # Use normal arbitration, then return to recheck the awaited future.
  # Do not steal work while a synchronous caller is waiting.
  let s = cast[ptr SchedulerObj](currentSchedulerPtr)
  if s == nil or workerIdx < 0: return
  let ws = s.workers[workerIdx]
  var raw = false
  var task = ws.takeWorkerTask(raw)
  if task.fn != nil:
    s.runWorkerTask(workerIdx, task, raw)
  elif mayBlock and s.reactorPoll != nil:
    # A callback entered from the blocking selector may already have
    # published this worker as parked. Its caller owns that publication.
    let outer = ws.parked.load(moAcquire)
    if not outer: s.enterPark(ws)
    try:
      if not ws.hasInboxWork() and not ownerHasLocalWork() and
          not s.shutdown.load(moAcquire):
        s.reactorPoll(s.reactorCtx, workerIdx)
    finally:
      if not outer: s.leavePark(ws)

proc publishedWork(ws: ptr WorkerState): bool {.inline.} =
  # This is an owner-side hint while running, never a permit to sleep.
  # Each shared queue is checked for a *published* head. A producer
  # paused after reserving a position cannot hold up the reactor.
  ws.localPinnedLen != 0 or not ws.deque.isEmpty() or
    not ws.pinnedQueue.isEmpty() or not ws.injectQueue.isEmpty()

type ReactorDecision = enum
  seekPeer, retryLocal, polledLocal, probePeer

proc drainReactor(s: ptr SchedulerObj, ws: ptr WorkerState, id: int,
                  beforePeer: var int): ReactorDecision =
  # Stay on this worker's reactor while it is making progress. Empty
  # task dequeues, full steal scans and parking stay off the active path.
  # Every completed reactor turn still gives all four CPU queues a chance.
  # The poll hook can publish work even if it reports an empty selector.
  if s.reactorPollNow == nil: return seekPeer
  var polled = false
  while not s.shutdown.load(moAcquire):
    if s.reactorShouldDrain != nil and not s.reactorShouldDrain(s.reactorCtx, id):
      # A user-supplied policy may publish owner work before declining.
      # Do not let a policy alone reset the CPU budget or permit a park.
      if not ws.publishedWork(): return seekPeer
      return if polled: polledLocal else: retryLocal
    let ran = s.reactorPollNow(s.reactorCtx, id)
    if ws.publishedWork(): return polledLocal
    if not ran: return seekPeer
    if s.numWorkers > 1:
      dec beforePeer
      if beforePeer == 0:
        beforePeer = PeerProbeInterval
        return probePeer
    polled = true
  seekPeer

proc workerMain(arg: WorkerArg) {.thread.} =
  beginWorkerCaches()
  defer: endWorkerCaches()
  let s = arg.scheduler
  let myIdx = arg.idx
  workerIdx = myIdx
  isSchedulerWorker = true
  currentWorkerId = myIdx
  currentSchedulerPtr = cast[pointer](s)
  {.cast(gcsafe).}:
    setCurrentRuntime(cast[CpsRuntime](arg.runtime))
  when defined(linux):
    if arg.cpuId >= 0:
      discard platform.pinCurrentThreadToCpu(arg.cpuId)
  if not s.startWorker(myIdx):
    {.cast(gcsafe).}:
      setCurrentRuntime(nil)
    currentSchedulerPtr = nil
    isSchedulerWorker = false
    currentWorkerId = -1
    return

  let myState = s.workers[myIdx]
  var rng = initXorShift32(myIdx * 31 + 17)
  var beforePeer = PeerProbeInterval
  let peers = s.numWorkers - 1
  var peerRank = if myIdx < peers: myIdx else: 0
  var tasksUntilIoPoll = CpsMtIoPollQuantum
  # Limit uninterrupted work on this worker. The configured callback
  # count remains a hard upper bound for very short tasks.
  var started = 0'i64

  while true:
    var raw = false
    var task = myState.takeWorkerTask(raw)

    var stolenFrom = -1
    if task.fn == nil:
      case s.drainReactor(myState, myIdx, beforePeer)
      of polledLocal:
        # A completed I/O turn already met the previous CPU budget.
        tasksUntilIoPoll = CpsMtIoPollQuantum
        started = 0
        continue
      of probePeer:
        # A continuously ready reactor cannot prevent a peer's runnable
        # CPU work from being considered forever. Preserve the cursor
        # across successes and misses. Pinned queues stay owner-only.
        tasksUntilIoPoll = CpsMtIoPollQuantum
        started = 0
        let nextPeer = peerRank + ord(peerRank >= myIdx)
        inc peerRank
        if peerRank == peers: peerRank = 0
        task = stealFrom(s.workers[nextPeer])
        if task.fn == nil: continue
        when not compileOption("gc", "atomicArc"):
          stolenFrom = nextPeer
      of retryLocal: continue
      of seekPeer: discard

    # 3. Steal from peers: random-start round-robin ensures every peer
    #    is checked exactly once (vs pure random which can revisit peers).
    if task.fn == nil and s.numWorkers > 1:
      let start = rng.rand(s.numWorkers)
      for i in 0 ..< s.numWorkers:
        let victimIdx = (start + i) mod s.numWorkers
        if victimIdx != myIdx:
          task = stealFrom(s.workers[victimIdx])
          if task.fn != nil:
            when not compileOption("gc", "atomicArc"):
              # Only a successful thief owns this pair. Its source is
              # still known here, no message between workers is needed.
              stolenFrom = victimIdx
            break

    if task.fn != nil:
      if s.reactorPollNow != nil and started == 0:
        started = getMonoTime().ticks
      s.runWorkerTask(myIdx, task, raw, stolenFrom)
      dec tasksUntilIoPoll
      if started != 0 and (tasksUntilIoPoll mod 8) == 0 and
          (tasksUntilIoPoll == 0 or getMonoTime().ticks - started >= ReactorSliceNs):
        tasksUntilIoPoll = 0
        started = 0
      if tasksUntilIoPoll == 0:
        if s.reactorPollNow != nil and not s.shutdown.load(moAcquire):
          discard s.reactorPollNow(s.reactorCtx, myIdx)
        tasksUntilIoPoll = CpsMtIoPollQuantum
      continue

    # Charge peer work to the same time budget as local tasks.
    # A worker with few registrations may skip the opportunistic
    # poll for an entire sequence of successful steals.
    started = 0

    # No work found — check shutdown before parking
    if s.shutdown.load(moAcquire):
      if s.drainedForShutdown(myState): break
      continue

    # Announce sleep before checking each producer cursor. If a
    # reservation comes first the cursor has moved. Otherwise its
    # acquire sees parked before deciding whether to wake this worker.
    # Ordinary probes and submissions need no extra synchronization.
    let observedEpoch = myState.parker.prepareWait()
    s.enterPark(myState)
    if not myState.injectQueue.canPark() or not myState.pinnedQueue.canPark():
      s.leavePark(myState)
      # Reservation and publication are distinct. A paused producer can
      # rule out parking without supplying a task to advance the polling
      # budget. Give a sparse local selector a service opportunity too.
      if s.reactorPollNow != nil and s.reactorShouldDrain != nil and
          not s.shutdown.load(moAcquire) and not s.reactorShouldDrain(s.reactorCtx, myIdx):
        discard s.reactorPollNow(s.reactorCtx, myIdx)
      continue
    if s.shutdown.load(moAcquire):
      s.leavePark(myState)
      continue
    if myState.localStorage.len > (16 * 1024) div sizeof(OwnedSchedulerTask):
      # No queued owner work remains. The park epoch is already published,
      # so a concurrent submission still wakes this worker during cleanup.
      doAssert myState.localPinnedLen == 0
      reset(myState.localStorage)
      myState.localPinnedHead = 0
      myState.localPinnedTail = 0
    if s.reactorPoll != nil:
      s.reactorPoll(s.reactorCtx, myIdx)
    else:
      myState.parker.wait(observedEpoch)
    s.leavePark(myState)
  # No scheduler turn follows teardown. Keep the public worker identity
  # available for owner cleanup, but close admission to this worker.
  workerIdx = -1
  # The worker owns both allocation and release of its spill buffer.
  reset(myState.localStorage)
  if s.reactorTeardown != nil:
    s.reactorTeardown(s.reactorCtx, myIdx)
  {.cast(gcsafe).}:
    setCurrentRuntime(nil)
  currentSchedulerPtr = nil
  isSchedulerWorker = false
  currentWorkerId = -1

proc newScheduler*(runtime: CpsRuntime, numWorkers: int = 0,
                   maxGlobalQueue: int = DefaultGlobalQueueCapacity,
                   reactorCtx: pointer = nil,
                   reactorSetup: SchedulerReactorHook = nil,
                   reactorPoll: SchedulerReactorHook = nil,
                   reactorPollNow: SchedulerReactorPollHook = nil,
                   reactorShouldDrain: SchedulerReactorPredicateHook = nil,
                   reactorWake: SchedulerReactorHook = nil,
                   reactorTeardown: SchedulerReactorHook = nil,
                   pinWorkers: bool = false,
                   waitForSetup: bool = false): Scheduler =
  ## Create a new scheduler. Set `waitForSetup` for independent reactor
  ## setup hooks that must all succeed before accepting work.
  ## Non-positive queue capacities use the bounded default.
  ## Worker-owned tasks retain the same owner regardless of CPU placement.
  when defined(linux):
    let allowedCpus = platform.allowedCpuIds()
  let detectedProcessors =
    when defined(linux):
      if allowedCpus.len > 0: allowedCpus.len else: countProcessors()
    else:
      countProcessors()
  let n = max(1, if numWorkers <= 0: detectedProcessors else: numWorkers)
  let maxQ =
    if maxGlobalQueue <= 0: DefaultGlobalQueueCapacity
    else: maxGlobalQueue
  let bytes = workerStorageSize(n)
  let obj = cast[ptr SchedulerObj](allocShared0(sizeof(SchedulerObj)))
  obj.numWorkers = n
  obj.startup.waitForSetup = waitForSetup
  initAtomicParker(obj.startup.parent)
  initAtomicParker(obj.startup.workers)
  initLock(obj.drainLock)
  obj.shutdown.store(false, moRelaxed)
  obj.parkedCount.store(0, moRelaxed)
  obj.wakeCursor.store(0, moRelaxed)
  obj.routeSeed.store(0, moRelaxed)
  obj.reactorCtx = reactorCtx
  obj.reactorSetup = reactorSetup
  obj.reactorPoll = reactorPoll
  obj.reactorPollNow = reactorPollNow
  obj.reactorShouldDrain = reactorShouldDrain
  obj.reactorWake = reactorWake
  obj.reactorTeardown = reactorTeardown
  # Use power-of-two shards without independently rounding every shard up.
  # A few shards are doubled to consume the remainder, keeping aggregate ring
  # storage bounded by the configured queue budget (except the two-slot minimum).
  let queueBudget = max(maxQ, n * 2)
  let baseShardCapacity = floorPowerOfTwo(max(2, queueBudget div n))
  let largerShardCount = min(n,
    (queueBudget - baseShardCapacity * n) div baseShardCapacity)
  obj.workers.initWorkers(n, bytes)
  for i in 0 ..< n:
    let ws = obj.workers[i]
    initChaseLevDeque(ws.deque)
    let shardCapacity =
      if i < largerShardCount: baseShardCapacity * 2
      else: baseShardCapacity
    initMpscRingQueue(ws.injectQueue, shardCapacity)
    initMpscQueue(ws.pinnedQueue)
    initAtomicParker(ws.parker)
    ws.parked.store(false, moRelaxed)
  obj.threads = newSeq[Thread[WorkerArg]](n)
  for i in 0 ..< n:
    let cpuId =
      when defined(linux):
        if pinWorkers and allowedCpus.len > 0:
          # Preserve the established order for explicitly bound workers.
          allowedCpus[allowedCpus.len - 1 - (i mod allowedCpus.len)]
        else:
          -1
      else:
        -1
    let arg = WorkerArg(scheduler: obj, idx: i,
                        cpuId: cpuId,
                        runtime: cast[pointer](runtime))
    try:
      createThread(obj.threads[i], workerMain, arg)
    except ResourceExhaustedError:
      obj.startup.failed.store(true, moRelease)
      obj.releaseStartup()
      for j in 0 ..< i: joinThread(obj.threads[j])
      freeWorkers(obj)
      raise
  if waitForSetup:
    while true:
      let epoch = obj.startup.parent.prepareWait()
      if obj.startup.ready.load(moAcquire) == n: break
      obj.startup.parent.wait(epoch)
  obj.releaseStartup()
  if obj.startup.failed.load(moAcquire):
    for i in 0 ..< n: joinThread(obj.threads[i])
    freeWorkers(obj)
    raise newException(ResourceExhaustedError, "Cannot start scheduler reactor")
  result = Scheduler(obj: obj)

proc retiredHere(obj: ptr SchedulerObj): bool {.inline.} =
  # A teardown hook may still submit work to another active scheduler.
  workerIdx < 0 and currentSchedulerPtr == cast[pointer](obj)

proc schedule*(s: Scheduler, taskArg: sink SchedulerTask) =
  ## Schedule a task for execution.
  ## If called from a worker thread, pushes to the local deque (lock-free).
  ## Otherwise, routes to a per-worker injection shard and wakes its owner.
  ## Managed captures supplied by an external thread must stay valid through
  ## task retirement. With a thread-local allocator, the producer must also
  ## stay alive through retirement. The callback body can finish before its
  ## worker has released the closure. Empty tasks and submissions from
  ## this scheduler's teardown hook are discarded on the submitting thread.
  if taskArg == nil: return
  let obj = s.obj
  # shutdownScheduler invalidates the scheduler handle after all workers join.
  # Leave the rejected sink argument with the caller's thread for destruction.
  if obj == nil or obj.retiredHere(): return
  var ownedArg = move(taskArg)
  prepareCrossThreadClosure(ownedArg)
  var task = takeTask(ownedArg)
  if isSchedulerWorker and currentSchedulerPtr == cast[pointer](obj):
    # The deque owns the raw pair. While local it can be invoked and
    # released directly. A successful thief knows the owner from its victim.
    # Append at the owner's end of the stealable deque.
    let ws = obj.workers[workerIdx]
    if ws.deque.push(task):
      # Local fan-out can create stealable work on one worker. Wake one parked
      # peer if there is backlog and at least one worker is parked.
      # Check parkedCount first (likely cached) to avoid the deque.len() atomic
      # loads on the thief-contended top cache line in the common case.
      if obj.parkedCount.load(moAcquire) > 0 and ws.deque.len() > 1:
        obj.wakeOneWorkerIfParked(workerIdx)
    else:
      # Local deque overflow: prefer another worker's injection shard; if all
      # saturated, execute inline to preserve progress without unbounded growth.
      when not compileOption("gc", "atomicArc"):
        # A shard does not retain the origin of its producer.
        if obj.numWorkers > 1:
          prepareCpuReturn(task, workerIdx)
      let start = (workerIdx + 1) mod obj.numWorkers
      if obj.tryEnqueueInjectTask(task, start):
        discard
      else:
        {.cast(gcsafe).}:
          runTask(obj, task)
  else:
    # External thread - lock-free sharded push + exact-worker wake.
    # enqueueInjectTaskBlocking already wakes a worker on success.
    when not compileOption("gc", "atomicArc"):
      let route = currentClosureReturnRoute()
      if route.release != nil:
        route.retain(route.ctx)
        let returned = allocMessage(ReturnedClosure)
        returned.task = task
        returned.route = route
        task = OwnedSchedulerTask(
          fn: cast[pointer](returnedInvokeMarker),
          env: cast[pointer](returned))
    if not obj.enqueueInjectTaskBlocking(task):
      if task.fn == cast[pointer](returnedInvokeMarker):
        let returned = cast[ptr ReturnedClosure](task.env)
        returned.route.release(returned.route.ctx, returned.route.owner,
                               returned.task)
        freeMessage(returned)
      else:
        releaseClosureTask(task, SchedulerTask)

proc tryScheduleContinuation(s: Scheduler,
                             continuation: sink Continuation): bool =
  var ownedContinuation = move(continuation)
  if ownedContinuation == nil: return false
  var task = takeContinuation(ownedContinuation)
  let obj = s.obj
  if obj == nil:
    # The scheduler owner is gone. Keep this owner-affine graph inert on an
    # external rejection path under every memory mode.
    return false
  if obj.retiredHere():
    # This scheduler worker is still the continuation's allocation owner.
    releaseContinuation(task)
    return false
  if isSchedulerWorker and currentSchedulerPtr == cast[pointer](obj):
    let ws = obj.workers[workerIdx]
    # Keep owner resumes deferred in the same FIFO as local callbacks.
    # No external producer writes this queue. Crossing a shard capacity
    # must not let a later resume take a higher-priority path.
    ws.pushLocalPinned(task)
    return true
  else:
    if obj.enqueueInjectTaskBlocking(task):
      return true
    # Admission closed before publication. The external caller is not the
    # continuation's destruction owner.
    return false

proc scheduleContinuation*(s: Scheduler, continuation: sink Continuation) =
  ## Schedule a continuation without allocating a closure envelope.
  ##
  ## A resumed CPS graph can still be aliased by its pending future. ARC/ORC
  ## reference counts and ORC's cycle-root list are thread-local, so it must
  ## return to its owning worker rather than enter the stealable CPU deque.
  ## Fresh, isolated CPU jobs submitted through ``schedule`` remain stealable.
  ## An active worker can submit while draining. Its teardown hook runs
  ## after the final drain and cannot schedule another turn on this scheduler.
  discard s.tryScheduleContinuation(move(continuation))

proc schedulePinnedImpl(s: Scheduler, workerId: int,
                        taskArg: sink SchedulerTask, admitted: static bool): bool =
  ## Schedule a task on one worker. Empty tasks are rejected. Calls by
  ## the target worker retain FIFO order across queue growth. Other sources
  ## of work may run between them.
  let obj = s.obj
  if obj == nil or taskArg == nil:
    return false
  # A cancellation request can be accepted before admission closes, then
  # become actionable only after an in-flight I/O attempt ends. Its source
  # worker participates in the drain barrier and may still return that work
  # to the wrapper owner. Never grant this exception to an external caller
  # or a worker that has already left the barrier.
  when admitted:
    let canDrain = isSchedulerWorker and workerIdx >= 0 and
      currentSchedulerPtr == cast[pointer](obj)
    if obj.shutdown.load(moAcquire) and not canDrain:
      return false
  else:
    if obj.shutdown.load(moAcquire):
      return false
  if workerId < 0 or workerId >= obj.numWorkers:
    return false
  let ws = obj.workers[workerId]
  if ws == nil:
    return false
  var task = move(taskArg)
  prepareCrossThreadClosure(task)
  var ownedTask = takeTask(task)
  if isSchedulerWorker and currentSchedulerPtr == cast[pointer](obj):
    if workerIdx == workerId:
      # Owner callbacks must not change queues on overflow. A later
      # callback could otherwise run before an older deferred callback.
      ws.pushLocalPinned(ownedTask)
      return true
    let remote = allocMessage(RemoteClosure)
    remote.task = ownedTask
    remote.sourceWorker = currentWorkerId
    ownedTask = OwnedSchedulerTask(
      fn: cast[pointer](remoteInvokeMarker), env: cast[pointer](remote))
  elif not isSchedulerWorker or currentSchedulerPtr != cast[pointer](obj):
    when not compileOption("gc", "atomicArc"):
      let route = currentClosureReturnRoute()
      if route.release != nil:
        route.retain(route.ctx)
        let returned = allocMessage(ReturnedClosure)
        returned.task = ownedTask
        returned.route = route
        ownedTask = OwnedSchedulerTask(
          fn: cast[pointer](returnedInvokeMarker),
          env: cast[pointer](returned))
  ws.pushPinned(ownedTask)
  obj.wakeWorkerIfParked(workerId)
  result = true

proc schedulePinned*(s: Scheduler, workerId: int,
                     taskArg: sink SchedulerTask): bool =
  ## Queue a task for one worker. Return false for a missing task,
  ## an invalid worker or a scheduler that has stopped accepting tasks.
  ## Tasks pinned by their own worker retain FIFO order across queue
  ## growth. Other sources of work may run between them.
  s.schedulePinnedImpl(workerId, move(taskArg), false)

proc scheduleAcceptedPinned(s: Scheduler, workerId: int,
                            taskArg: sink SchedulerTask): bool =
  ## Return an already accepted I/O cancellation during scheduler drain.
  ## Preserve schedulePinned's closure wrapping, owner FIFO, and release
  ## route; only an active participant may enqueue after admissions close.
  s.schedulePinnedImpl(workerId, move(taskArg), true)

proc scheduleAdmittedCallback(s: Scheduler, target: int,
                              cb: var proc() {.closure.}): bool =
  ## Submit an already registered future callback during the drain phase.
  ## New tasks still use schedulePinned and remain closed at shutdown.
  let obj = s.obj
  if obj == nil or cb == nil or target < 0 or target >= obj.numWorkers:
    return false
  acquire(obj.drainLock)
  try:
    # All owners leave only after this check becomes true under the same
    # lock. An accepted callback is visible to the barrier's inbox scan.
    if obj.drainDone: return false
    let ws = obj.workers[target]
    if ws == nil: return false
    # This closure was admitted on the recorded target, which owns its
    # captured graph. The publisher may belong to another runtime, whose
    # thread-local return route is not the registration's owner.
    let task = takeClosureTask(cb)
    ws.pushPinned(task)
    result = true
  finally:
    release(obj.drainLock)
  if result: obj.wakeWorkerIfParked(target)

proc scheduleAdmittedOwned(s: Scheduler, target: int,
                           task: OwnedClosureTask): bool =
  ## A registered shared-future observer already belongs to its target
  ## worker. Transfer its raw pair without creating another closure.
  let obj = s.obj
  if obj == nil or task.fn == nil or target < 0 or target >= obj.numWorkers:
    return false
  acquire(obj.drainLock)
  try:
    if obj.drainDone: return false
    let ws = obj.workers[target]
    if ws == nil: return false
    ws.pushPinned(task)
    result = true
  finally:
    release(obj.drainLock)
  if result: obj.wakeWorkerIfParked(target)

proc schedulePinnedCall*(s: Scheduler, workerId: int,
                         fn: SchedulerPinnedCall,
                         ctx: pointer): bool =
  ## Schedule an unmanaged function/context pair on one exact worker.
  ## This is the safe bootstrap path for ARC/ORC callers: no Nim closure
  ## environment is shared between the submitting and receiving threads.
  let obj = s.obj
  if obj == nil or fn == nil or obj.shutdown.load(moAcquire) or
      workerId < 0 or workerId >= obj.numWorkers:
    return false
  let task = OwnedSchedulerTask(fn: cast[pointer](fn), env: ctx)
  obj.workers[workerId].pushPinned(task, raw = true)
  obj.wakeWorkerIfParked(workerId)
  true

proc scheduleClosureRelease*(s: Scheduler, workerId: int,
                             closure: OwnedClosureTask): bool =
  ## Return a previously invoked closure environment to its ARC/ORC owner.
  ## The release marker contains only raw words, so enqueueing it does not
  ## create another managed cross-thread ownership edge.
  let obj = s.obj
  if obj == nil or obj.shutdown.load(moAcquire) or
     workerId < 0 or workerId >= obj.numWorkers:
    return false
  let releaseTask = forRelease(closure)
  obj.workers[workerId].pushPinned(releaseTask)
  obj.wakeWorkerIfParked(workerId)
  result = true

proc scheduleOwnedClosure*(s: Scheduler, workerId: int,
                           closure: OwnedClosureTask): bool =
  ## Enqueue a refcount-neutral closure on its designated ARC/ORC owner.
  let obj = s.obj
  if obj == nil or closure.fn == nil or obj.shutdown.load(moAcquire) or
     workerId < 0 or workerId >= obj.numWorkers:
    return false
  var task = closure
  obj.workers[workerId].pushPinned(task)
  obj.wakeWorkerIfParked(workerId)
  result = true

proc shutdownWithRetirement(s: Scheduler, retireCtx: pointer,
                            retireHook: SchedulerRetireHook) =
  let obj = s.obj
  if obj == nil: return
  # Wake hooks borrow reactor state that each worker releases on teardown.
  # Do not let the last worker leave the drain barrier during a wake.
  withLock obj.drainLock:
    obj.retireCtx = retireCtx
    obj.retireHook = retireHook
    obj.shutdown.store(true, moRelease)
    obj.wakeAllWorkersIfParked()

  for i in 0 ..< obj.numWorkers:
    joinThread(obj.threads[i])

  s.obj = nil
  freeWorkers(obj)

proc shutdownScheduler*(s: Scheduler) =
  ## Shut down the scheduler and release its runtime resources.
  s.shutdownWithRetirement(nil, nil)

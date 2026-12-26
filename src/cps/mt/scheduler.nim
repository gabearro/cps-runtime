## Work-Stealing Scheduler for CPS MT Runtime
##
## N worker threads execute CPS continuations with work-stealing
## load balancing. Each worker has a local deque; when empty, it
## tries its sharded injection queue, then steals from a random peer.
##
## Workers park on cache-local atomic epochs when no work is available.

import std/[cpuinfo, atomics, sysatomics, os, locks, monotimes]
import ../runtime
import ../private/chase_lev
import ../private/mpsc_queue
import ../private/mpsc_ring
import ../private/xorshift
import ../private/turn_budget
import ../private/atomic_parker
import ../private/cross_thread_closure
when defined(linux):
  import ../private/platform

const
  DefaultGlobalQueueCapacity = 65536
  LocalPinnedCapacity = 16
  # Bound uninterrupted continuation batches before servicing the worker's
  # reactor. Sixty-four avoids excessive non-blocking selector polls while
  # keeping I/O latency bounded; builds can override it for unusual workloads.
  CpsMtIoPollQuantum {.intdefine.} = 64

static:
  doAssert CpsMtIoPollQuantum > 0

type
  SchedulerTask* = proc() {.closure, gcsafe.}
  SchedulerPinnedCall* = proc(ctx: pointer, workerId: int) {.nimcall, gcsafe.}
  OwnedSchedulerTask = OwnedClosureTask
  SchedulerReactorHook* = proc(ctx: pointer, workerId: int) {.nimcall, gcsafe.}
  SchedulerReactorPollHook* = proc(ctx: pointer, workerId: int): bool {.nimcall, gcsafe.}
  SchedulerReactorPredicateHook* = proc(ctx: pointer, workerId: int): bool {.nimcall, gcsafe.}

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
    localPinnedHead: int
    localPinnedLen: int
    parker: AtomicParker
    parked: Atomic[bool]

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

  SchedulerObj = object
    startup: WorkerStartup
    workers: seq[ptr WorkerState]
    threads: seq[Thread[WorkerArg]]
    numWorkers: int
    shutdown: Atomic[bool]
    drainLock: Lock
    drainIdle: int
    drainDone: bool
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

# Thread-local worker index within the scheduler (for deque access).
# Only meaningful when isSchedulerWorker is true.
var workerIdx {.threadvar.}: int
var injectScheduler {.threadvar.}: pointer
var injectCursor {.threadvar.}: int

proc continuationTaskMarker() {.nimcall, gcsafe.} = discard
proc remoteInvokeMarker() {.nimcall, gcsafe.} = discard
proc remoteReleaseMarker() {.nimcall, gcsafe.} = discard
proc returnedInvokeMarker() {.nimcall, gcsafe.} = discard
proc wakeWorkerIfParked(s: ptr SchedulerObj, workerId: int) {.inline.}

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
    task.fn = nil
    task.env = nil
    if remote.sourceWorker == currentWorkerId:
      var localTask = remote.task
      remote.task = default(OwnedSchedulerTask)
      freeMessage(remote)
      try:
        runClosureTask(localTask, SchedulerTask)
      except CatchableError:
        discard
      return
    type RawClosureCall = proc(env: pointer) {.nimcall, gcsafe.}
    var scope = RemoteBorrow(source: remote.sourceWorker)
    withRemoteBorrow(scope):
      try:
        cast[RawClosureCall](remote.task.fn)(remote.task.env)
      except CatchableError:
        discard
    var releaseTask = OwnedSchedulerTask(
      fn: cast[pointer](remoteReleaseMarker), env: cast[pointer](remote))
    let ws = s.workers[remote.sourceWorker]
    # Replies that borrow this closure must precede its release in the
    # same FIFO. Otherwise try the bounded ring, but never block if both
    # workers are returning tasks to a full ring at the same time.
    if scope.orderedRelease or not ws.injectQueue.tryEnqueue(releaseTask):
      ws.pushPinned(releaseTask)
    s.wakeWorkerIfParked(remote.sourceWorker)
  elif task.fn == cast[pointer](remoteReleaseMarker):
    let remote = cast[ptr RemoteClosure](task.env)
    task.fn = nil
    task.env = nil
    releaseClosureTask(remote.task, SchedulerTask)
    freeMessage(remote)
  elif task.fn == cast[pointer](returnedInvokeMarker):
    let returned = cast[ptr ReturnedClosure](task.env)
    task.fn = nil
    task.env = nil
    type RawClosureCall = proc(env: pointer) {.nimcall, gcsafe.}
    try:
      cast[RawClosureCall](returned.task.fn)(returned.task.env)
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
  ## Owner: pop from local deque (LIFO, lock-free).
  ws.deque.pop()

proc popInjected(ws: ptr WorkerState): OwnedSchedulerTask {.inline.} =
  ## Pop from this worker's lock-free MPSC injection shard.
  var task: OwnedSchedulerTask
  if ws.injectQueue.tryDequeue(task):
    result = task
  else:
    result = default(OwnedSchedulerTask)

proc popPinned(ws: ptr WorkerState, raw: var bool): OwnedSchedulerTask {.inline.} =
  let node = dequeue(ws.pinnedQueue)
  if node == nil: return
  let item = takePayload(node)
  freeNode(node)
  raw = item.raw
  result = item.task

proc pushLocalPinned(ws: ptr WorkerState,
                     task: var OwnedSchedulerTask): bool {.inline.} =
  # Older callbacks can spill into the injection ring during an I/O batch.
  # Give them available slots before a new callback can jump the queue.
  # Only refill on push so an unrelated stream of external submissions
  # cannot keep the local queue full and starve the worker's CPU deque.
  while ws.localPinnedLen < LocalPinnedCapacity:
    let tail = (ws.localPinnedHead + ws.localPinnedLen) and
               (LocalPinnedCapacity - 1)
    inc ws.localPinnedLen
    if not ws.injectQueue.tryDequeue(ws.localPinned[tail]):
      ws.localPinned[tail] = move(task)
      return true
  false

proc popLocalPinned(ws: ptr WorkerState): OwnedSchedulerTask {.inline.} =
  if ws.localPinnedLen == 0:
    return default(OwnedSchedulerTask)
  result = move(ws.localPinned[ws.localPinnedHead])
  ws.localPinnedHead = (ws.localPinnedHead + 1) and
                       (LocalPinnedCapacity - 1)
  dec ws.localPinnedLen

proc wakeParkedWorker(s: ptr SchedulerObj, workerId: int) {.inline.} =
  # With no poll hook the worker always sleeps on its parker. During the
  # shutdown barrier even reactor workers switch to that wait mechanism.
  if s.reactorWake != nil:
    s.reactorWake(s.reactorCtx, workerId)
  if s.reactorPoll == nil or s.reactorWake == nil or s.shutdown.load(moAcquire):
    s.workers[workerId].parker.notifyOne()

proc wakeWorkerIfParked(s: ptr SchedulerObj, workerId: int) {.inline.} =
  ## Wake one exact worker. The epoch prevents lost notifications if the
  ## worker is between publishing ``parked`` and entering the kernel wait.
  let ws = s.workers[workerId]
  if ws.parked.load(moAcquire):
    s.wakeParkedWorker(workerId)

proc wakeOneWorkerIfParked(s: ptr SchedulerObj) {.inline.} =
  ## Wake a parked worker without contending on a global mutex.
  if s.parkedCount.load(moAcquire) <= 0:
    return

  let start = s.wakeCursor.fetchAdd(1, moRelaxed)
  for offset in 0 ..< s.numWorkers:
    let ws = s.workers[(start + offset) mod s.numWorkers]
    if ws.parked.load(moAcquire):
      let workerId = (start + offset) mod s.numWorkers
      s.wakeParkedWorker(workerId)
      return

proc wakeAllWorkersIfParked(s: ptr SchedulerObj) {.inline.} =
  ## Wake every parked worker during shutdown.
  # Join the same atomic modification order as the worker's park increment.
  # If we come first, its acquire sees shutdown before it can enter poll.
  # If it comes first, we see its published parked flag and wake the reactor.
  # A load alone permits both sides to miss the other's release store.
  if s.parkedCount.fetchAdd(0, moAcquireRelease) <= 0:
    return
  for workerId, ws in s.workers:
    if ws.parked.load(moAcquire):
      s.wakeParkedWorker(workerId)

proc nextInjectStart(s: ptr SchedulerObj): int {.inline.} =
  ## Seed each producer once, then route without a shared atomic hot spot.
  if injectScheduler != cast[pointer](s):
    injectScheduler = cast[pointer](s)
    injectCursor = s.routeSeed.fetchAdd(1, moRelaxed)
  result = injectCursor mod s.numWorkers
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
  ws.deque.steal()

proc hasInboxWork(ws: ptr WorkerState): bool {.inline.} =
  hasPending(ws.pinnedQueue) or not ws.injectQueue.isEmpty()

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
    deallocShared(obj.workers[i])

  deinitLock(obj.drainLock)
  reset(obj.workers)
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

proc workerMain(arg: WorkerArg) {.thread.} =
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
  var tasksUntilIoPoll = CpsMtIoPollQuantum
  var nextPriority = 0
  # Limit uninterrupted work on this worker. The configured callback
  # count remains a hard upper bound for very short tasks.
  var started = 0'i64

  template unpark() =
    myState.parked.store(false, moRelease)
    discard s.parkedCount.fetchSub(1, moAcquireRelease)

  while true:
    var task: OwnedSchedulerTask

    # A callback can keep its own queue nonempty indefinitely. Once per
    # quantum give one lower-priority source first choice, rotating so each
    # runnable queue gets a turn even under sustained pinned or CPU load.
    if tasksUntilIoPoll == 0:
      if s.reactorPollNow != nil and not s.shutdown.load(moAcquire):
        discard s.reactorPollNow(s.reactorCtx, myIdx)
      tasksUntilIoPoll = CpsMtIoPollQuantum
      case nextPriority
      of 0: task = popLocal(myState)
      of 1: task = popInjected(myState)
      of 2: task = popLocalPinned(myState)
      else: discard  # normal pinned-first turn, even with a quantum of one
      nextPriority = (nextPriority + 1) mod 4

    # 0. Try worker-pinned inbox first.
    var raw = false
    if task.fn == nil:
      task = popPinned(myState, raw)

    # Same-worker callbacks never cross an ownership boundary and use a tiny
    # owner-only queue to avoid node allocation and atomic producer traffic.
    if task.fn == nil:
      task = popLocalPinned(myState)

    # 1. Try local deque (LIFO, cache-friendly)
    if task.fn == nil:
      task = popLocal(myState)

    # 2. Try this worker's external injection shard (FIFO, single-consumer)
    if task.fn == nil:
      task = popInjected(myState)

    # Prefer ready work on this worker's selector before touching remote deque
    # cache lines. Under network load this keeps the I/O path thread-affine and
    # avoids an O(workers) steal scan between every readiness batch. When the
    # selector has nothing ready, CPU work stealing proceeds as before.
    if task.fn == nil and s.reactorPollNow != nil and
       not s.shutdown.load(moAcquire) and
       (s.reactorShouldDrain == nil or
        s.reactorShouldDrain(s.reactorCtx, myIdx)):
      if s.reactorPollNow(s.reactorCtx, myIdx):
        started = 0
        continue

    # 3. Steal from peers: random-start round-robin ensures every peer
    #    is checked exactly once (vs pure random which can revisit peers).
    if task.fn == nil and s.numWorkers > 1:
      let start = rng.rand(s.numWorkers)
      for i in 0 ..< s.numWorkers:
        let victimIdx = (start + i) mod s.numWorkers
        if victimIdx != myIdx:
          task = stealFrom(s.workers[victimIdx])
          if task.fn != nil:
            break

    if task.fn != nil:
      if s.reactorPollNow != nil and started == 0:
        started = getMonoTime().ticks
      if raw:
        try:
          cast[SchedulerPinnedCall](task.fn)(task.env, myIdx)
        except CatchableError:
          discard
      else:
        {.cast(gcsafe).}:
          runTask(s, task)
      dec tasksUntilIoPoll
      if started != 0 and (tasksUntilIoPoll mod 8) == 0 and
          (tasksUntilIoPoll == 0 or getMonoTime().ticks - started >= ReactorSliceNs):
        tasksUntilIoPoll = 0
        started = 0
      continue

    # Charge peer work to the same time budget as local tasks.
    # A worker with few registrations may skip the opportunistic
    # poll for an entire sequence of successful steals.
    started = 0

    # No work found — check shutdown before parking
    if s.shutdown.load(moAcquire):
      if s.drainedForShutdown(myState): break
      continue

    # Snapshot the wake epoch before publishing the parked state. Rechecking
    # both inboxes afterwards closes the enqueue-before-sleep race.
    let observedEpoch = myState.parker.prepareWait()
    myState.parked.store(true, moRelease)
    discard s.parkedCount.fetchAdd(1, moAcquireRelease)
    if not myState.injectQueue.isEmpty():
      unpark()
      continue
    if hasPending(myState.pinnedQueue):
      unpark()
      continue
    if s.shutdown.load(moAcquire):
      unpark()
      continue
    if s.reactorPoll != nil:
      s.reactorPoll(s.reactorCtx, myIdx)
    else:
      myState.parker.wait(observedEpoch)
    unpark()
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
                   pinWorkers: bool = true,
                   waitForSetup: bool = false): Scheduler =
  ## Create a new scheduler. Set `waitForSetup` for independent reactor
  ## setup hooks that must all succeed before accepting work.
  ## Non-positive queue capacities use the bounded default.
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
  obj.workers = newSeq[ptr WorkerState](n)
  for i in 0 ..< n:
    let ws = cast[ptr WorkerState](allocShared0(sizeof(WorkerState)))
    initChaseLevDeque(ws.deque)
    let shardCapacity =
      if i < largerShardCount: baseShardCapacity * 2
      else: baseShardCapacity
    initMpscRingQueue(ws.injectQueue, shardCapacity)
    initMpscQueue(ws.pinnedQueue)
    initAtomicParker(ws.parker)
    ws.parked.store(false, moRelaxed)
    obj.workers[i] = ws
  obj.threads = newSeq[Thread[WorkerArg]](n)
  for i in 0 ..< n:
    let cpuId =
      when defined(linux):
        if pinWorkers and allowedCpus.len > 0:
          # Leave low-numbered housekeeping/interrupt CPUs to the kernel and
          # place the first (usually ingress-heavy) reactor on a high CPU.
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

proc schedule*(s: Scheduler, taskArg: sink SchedulerTask) =
  ## Schedule a task for execution.
  ## If called from a worker thread, pushes to the local deque (lock-free).
  ## Otherwise, routes to a per-worker injection shard and wakes its owner.
  ## Managed captures supplied by an external thread must stay valid through
  ## task retirement. With a thread-local allocator, the producer must also
  ## stay alive through retirement. The callback body can finish before its
  ## worker has released the closure.
  let obj = s.obj
  # shutdownScheduler invalidates the scheduler handle after all workers join.
  # Leave the rejected sink argument with the caller's thread for destruction.
  if obj == nil: return
  var ownedArg = move(taskArg)
  prepareCrossThreadClosure(ownedArg)
  var task = takeTask(ownedArg)
  if isSchedulerWorker and currentSchedulerPtr == cast[pointer](obj):
    # A closure created by this worker may be stolen, but its captured graph
    # must still be destroyed by this worker under regular ARC/ORC. The thief
    # invokes it through the raw pair and returns a release marker to source.
    when not compileOption("gc", "atomicArc"):
      let remote = allocMessage(RemoteClosure)
      remote.task = task
      remote.sourceWorker = workerIdx
      task = OwnedSchedulerTask(
        fn: cast[pointer](remoteInvokeMarker), env: cast[pointer](remote))
    # On a worker - push to local deque (lock-free LIFO)
    let ws = obj.workers[workerIdx]
    if ws.deque.push(task):
      # Local fan-out can create stealable work on one worker. Wake one parked
      # peer if there is backlog and at least one worker is parked.
      # Check parkedCount first (likely cached) to avoid the deque.len() atomic
      # loads on the thief-contended top cache line in the common case.
      if obj.parkedCount.load(moAcquire) > 0 and ws.deque.len() > 1:
        obj.wakeOneWorkerIfParked()
    else:
      # Local deque overflow: prefer another worker's injection shard; if all
      # saturated, execute inline to preserve progress without unbounded growth.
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

proc scheduleContinuation*(s: Scheduler, continuation: sink Continuation) =
  ## Schedule a continuation without allocating a closure envelope.
  ##
  ## A resumed CPS graph can still be aliased by its pending future. ARC/ORC
  ## reference counts and ORC's cycle-root list are thread-local, so it must
  ## return to its owning worker rather than enter the stealable CPU deque.
  ## Fresh, isolated CPU jobs submitted through ``schedule`` remain stealable.
  let obj = s.obj
  if obj == nil: return
  var ownedContinuation = move(continuation)
  var task = takeContinuation(ownedContinuation)
  if isSchedulerWorker and currentSchedulerPtr == cast[pointer](obj):
    let ws = obj.workers[workerIdx]
    # This worker is both producer and sole consumer of its injection shard;
    # using the bounded ring retains the 16-byte task footprint and avoids a
    # pinned-queue node allocation on every await/resume transition.
    if not ws.injectQueue.tryEnqueue(task):
      # The current frame can still own the future whose callback queued this
      # resume. Running it inline would reenter that frame and let a long chain
      # of saturated resumes bypass the trampoline and grow the native stack.
      ws.pushPinned(task)
  else:
    if not obj.enqueueInjectTaskBlocking(task):
      releaseContinuation(task)

proc schedulePinned*(s: Scheduler, workerId: int,
                     taskArg: sink SchedulerTask): bool =
  ## Schedule a task to run on a specific worker's pinned inbox.
  let obj = s.obj
  if obj == nil:
    return false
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
    if currentWorkerId == workerId:
      # The owner is both producer and consumer. Keep the callback deferred,
      # but avoid a linked-list node and atomic producer cursor for every local
      # future completion. This queue is never stolen, so the closure remains
      # on its ARC/ORC owner.
      if ws.pushLocalPinned(ownedTask):
        return true
      # A single task can fan out beyond the tiny owner queue. The existing
      # bounded MPSC shard is the allocation-free overflow path.
      if ws.injectQueue.tryEnqueue(ownedTask):
        return true
      # Never invoke an await callback inline while its completed future is
      # still draining callbacks. That can release the last future reference
      # and recursively destroy the callback storage being iterated. Queueing
      # the rare double-overflow preserves deferred callback semantics; the
      # common owner-local and bounded-ring paths remain allocation-free.
      ws.pushPinned(ownedTask)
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
  let remote = allocMessage(RemoteClosure)
  remote.task = closure
  remote.sourceWorker = workerId
  var releaseTask = OwnedSchedulerTask(
    fn: cast[pointer](remoteReleaseMarker), env: cast[pointer](remote))
  obj.workers[workerId].pushPinned(releaseTask)
  obj.wakeWorkerIfParked(workerId)
  result = true

proc scheduleOwnedClosure*(s: Scheduler, workerId: int,
                           closure: OwnedClosureTask): bool =
  ## Enqueue a refcount-neutral closure on its designated ARC/ORC owner.
  let obj = s.obj
  if obj == nil or obj.shutdown.load(moAcquire) or
     workerId < 0 or workerId >= obj.numWorkers:
    return false
  var task = closure
  obj.workers[workerId].pushPinned(task)
  obj.wakeWorkerIfParked(workerId)
  result = true

proc shutdownScheduler*(s: Scheduler) =
  ## Shut down scheduler and release its runtime resources.
  let obj = s.obj
  if obj == nil: return
  # Wake hooks borrow reactor state that each worker releases on teardown.
  # Do not let the last worker leave the drain barrier during a wake.
  withLock obj.drainLock:
    obj.shutdown.store(true, moRelease)
    obj.wakeAllWorkersIfParked()

  for i in 0 ..< obj.numWorkers:
    joinThread(obj.threads[i])

  freeWorkers(obj)
  s.obj = nil

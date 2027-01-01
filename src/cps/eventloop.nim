## CPS Event Loop
##
## Provides an event loop that drives CPS continuations. Integrates with
## the OS selector for async I/O (sockets, timers).
##
## The event loop manages:
## - Timers (for sleep / timeouts)
## - Socket readiness (readable / writable)
## - Pending continuations (ready to run immediately)

import std/[deques, selectors, nativesockets, monotimes, times, os, atomics, sysatomics, locks]
when not defined(windows):
  import std/posix
import ./runtime
from ./runtime {.all.} as waitRuntime import
  withRunCpsWait, watchSignal, withdrawSignal, fireLocalCallback, deliverWorkerCompletion,
  beginDispatcherBorrow, endDispatcherBorrow, dispatcherBorrowAccepted
import ./private/mpsc_queue
from ./private/cross_thread_closure import withoutRemoteBorrow
when not compileOption("gc", "atomicArc"):
  from ./private/cross_thread_closure import callBorrowedClosure
import ./private/frame_wait
import ./private/turn_budget
import ./private/platform

when compileOption("gc", "orc"):
  {.pragma: cpsMtLoopAcyclic, acyclic.}
else:
  {.pragma: cpsMtLoopAcyclic.}

export runtime

# Only owner-managed descriptors can stay registered across a disarm.
# Allow a short continuation chain to rearm them without a kernel call.
const KeepOwnedInterest = defined(linux) or defined(macosx)
const WorkerIoBatch = 32
const MaxIoBatch = 64
static: doAssert MaxIoBatch <= 127 and WorkerIoBatch <= MaxIoBatch
# Use the platform's socket readiness API. Honor alternative selectors.
const nimIoselector {.strdefine.} = ""
const NativeSockets =
  (defined(linux) and not defined(android) and nimIoselector in ["", "epoll"]) or
  (defined(macosx) and nimIoselector in ["", "kqueue"])
when NativeSockets:
  import ./private/socket_selector
  from ./private/socket_selector {.all.} as socketOrder import
    refreshHandle, claimGrant, noteRearm, registerPending
  when defined(linux):
    import ./private/idle_wait
    from ./private/socket_selector {.all.} as socketWait import borrowSelector
  type IoSelector[T] = SocketSelector[T]
  type IoEvent = SocketEvent
  template newIoSelector(T: typedesc): untyped = newSocketSelector[T]()
else:
  type IoSelector[T] = Selector[T]
  type IoEvent = ReadyKey
  template newIoSelector(T: typedesc): untyped = newSelector[T]()

when KeepOwnedInterest:
  const DeferredBatchLimit = 16'u64

type LoopStats* = object
  ## Event loop performance counters.
  tickCount*: int64           ## Total number of tick() calls
  totalCallbacksRun*: int64   ## Total ready-queue callbacks executed
  totalTimersFired*: int64    ## Total timers that fired
  totalIoEvents*: int64       ## Total I/O events processed
  callbackErrors*: int64      ## Callback exceptions isolated by the loop
  wakeSignalsSent*: int64     ## Wake callbacks processed on the reactor thread
  wakeSignalErrors*: int64    ## Wake-pipe write failures (best-effort, optional)
  maxTickDurationUs*: int64   ## Maximum tick duration in microseconds
  lastTickDurationUs*: int64  ## Last tick duration in microseconds

type
  EventLoopRawProc* = proc(ctx: pointer) {.nimcall, gcsafe.}
    ## Unmanaged callback accepted by ``postRawToEventLoop``.

  TimerState = object
    owners: Atomic[int]
    cancelled: Atomic[bool]
    deferred: uint8  # Only the reactor accesses this field.

  TimerHandle* = object
    ## Handle for a scheduled timer. Call cancel() to suppress callback.
    state: ptr TimerState

  # Heap entries move within this reactor. Only the cancellation state
  # needs a stable address shared with the holder of a TimerHandle.
  TimerEntry = object
    deadline: MonoTime
    callback: proc() {.closure.}
    handle: TimerHandle

  IoCallback = proc() {.closure.}
  IoRegistrationErrorHandler* = proc(message: string) {.closure.}
    ## Runs on the reactor if installing a readiness callback failed.
  IoRegistration = object
    callback: IoCallback
    registeredAt: uint64  # most recent arm or owner disarm
    when KeepOwnedInterest:
      deferredSlot: int  # -1 for a frame, 0 for ordinary interest, else a 1-based deferred slot

  OwnedSelector = object
    value: IoSelector[IoRegistration]
    wakeRead, wakeWrite: SocketHandle
    ownsWake: bool

  TurnSlot = proc(loop: EventLoop, frame: Continuation, resume: FrameResume,
                  workerQueue: bool) {.closure.}

  PostedCallback = object
    task: OwnedClosureTask
    sourceWorker: int
    returnRoute: ClosureReturnRoute

  # CpsRuntime holds its loop as a RootRef and can release the last
  # reference through that field. Keep the dynamic destructor available.
  EventLoop* {.cpsMtLoopAcyclic.} = ref object of RootObj
    selectorOwner: OwnedSelector
    timers: seq[TimerEntry]
    spareTimerCallbacks: seq[IoCallback]
    timerHorizon: MonoTime
    timerRound: uint64
    servingDue, timersSplit: bool
    timerCompactAt: int
    timerRemovalsBeforeScan: int
    readyQueue: Deque[proc() {.closure.}]
    freeTurn: TurnSlot
    running: bool
    ownerRuntime* {.cursor.}: CpsRuntime
    ownerThreadToken: pointer
    # MT extensions (nil/default when single-threaded)
    crossThreadQueue*: MpscQueue[PostedCallback]   ## Lock-free MPSC queue for cross-thread callbacks
    wakePipeRead*: SocketHandle   ## Read end of wake pipe (SocketHandle(-1) = not initialized)
    wakePipeWrite*: SocketHandle  ## Write end of wake pipe (SocketHandle(-1) = not initialized)
    missingWake: bool
    wakePending: Atomic[bool]  ## Coalesce wake-pipe writes
    mtActive*: bool       ## Whether MT extensions are active
    when KeepOwnedInterest:
      # One-shot I/O callbacks commonly rearm the same descriptor from the
      # continuation they wake. A quick rearm replaces the selector data
      # without a remove and add. Drop stale readiness while busy and
      # flush the remaining interests before the next blocking wait.
      # A consumed frame may renew the same read before returning.
      # Never retain a selector pointer across a user callback.
      readRenewed: bool
      servicingRead: SocketHandle
      deferredDisarms: seq[SocketHandle]
      retainedRead: IoCallback
    ioBatch: uint64
    rearmStamp: int64
    # Each poll takes a token before entering user code. A nested poll
    # sees the same suffix and a yield leaves it in place. The array
    # contains no managed registrations, pointers or callback owners.
    readyEvents: ref array[MaxIoBatch, IoEvent]
    nextReady, pendingEvents: int
    inDispatch: bool
    workerStep: proc(mayBlock: bool) {.nimcall, gcsafe.}
    stats*: LoopStats
    when NativeSockets and defined(linux):
      peerWait: PeerWait
      ownerWaiting: bool

proc retainTimer(state: ptr TimerState) {.inline.} =
  if state != nil: discard state.owners.fetchAdd(1, moRelaxed)

proc `=deepCopy`(state: ptr TimerState): ptr TimerState =
  # Deep copying an aggregate visits pointer fields directly, bypassing
  # TimerHandle's ordinary copy hook. A handle always names one live timer.
  retainTimer(state)
  result = state

proc releaseTimer(state: ptr TimerState) {.inline.} =
  if state != nil and state.owners.fetchSub(1, moAcquireRelease) == 1:
    deallocShared(state)

proc `=destroy`(timer: TimerHandle) =
  releaseTimer(timer.state)

proc `=copy`(dest: var TimerHandle, src: TimerHandle) =
  if dest.state == src.state: return
  retainTimer(src.state)
  releaseTimer(dest.state)
  dest.state = src.state

proc deepCopy*(dest: var TimerHandle, src: TimerHandle) =
  ## Preserve the old owner's release when replacing a populated handle.
  dest = src

proc `=copy`(dest: var OwnedSelector, source: OwnedSelector) {.error.}

proc `=destroy`(owner: var OwnedSelector) {.raises: [].} =
  # The selector requires an explicit close, including when the loop is
  # replaced after an I/O error. Its managed callback storage still needs
  # normal destruction after the kernel handles are closed.
  if owner.ownsWake:
    platform.closePipeFd(owner.wakeRead)
    platform.closePipeFd(owner.wakeWrite)
  if owner.value != nil:
    try:
      owner.value.close()
    except IOSelectorsException:
      discard
    `=destroy`(owner.value)

template selector(loop: EventLoop): untyped = loop.selectorOwner.value

const RawPostedCallback = -2
const MinTimerCompactAt = 256

proc deferredTag(loop: EventLoop): uint8 {.inline.} =
  # A deferred timer is already due. It cannot survive the following
  # round, so two alternating tags suffice. Zero denotes normal admission.
  1'u8 + uint8(loop.timerRound and 1'u64)

proc timerLess(loop: EventLoop, a, b: TimerEntry): bool {.inline.} =
  # Existing due work precedes newly backdated arrivals. Within either
  # group preserve the exact deadlines. A future timer follows both.
  if unlikely(loop.timersSplit) and a.deadline <= loop.timerHorizon and
      b.deadline <= loop.timerHorizon:
    let later = loop.deferredTag()
    let aLater = a.handle.state.deferred == later
    if aLater != (b.handle.state.deferred == later): return not aLater
  a.deadline < b.deadline

# Runtime loop creation lock
var gLoopInitLock: Lock
var gLoopInitLockInit: Atomic[int]  ## 0=uninit, 1=initializing, 2=ready

proc ensureLoopInitLockReady() {.inline.} =
  if gLoopInitLockInit.load(moAcquire) == 2:
    return
  var expected = 0
  if gLoopInitLockInit.compareExchange(expected, 1, moAcquireRelease, moAcquire):
    initLock(gLoopInitLock)
    gLoopInitLockInit.store(2, moRelease)
  else:
    while gLoopInitLockInit.load(moAcquire) != 2:
      cpuRelax()

proc cancel*(h: TimerHandle) {.inline.} =
  ## Cancel a timer callback if it has not fired yet.
  ## Marks the timer as cancelled. Callback release is performed on the
  ## event-loop thread when the entry is pruned from the timer heap.
  if h.state != nil:
    h.state.cancelled.store(true, moRelease)

proc hasTimerState(h: TimerHandle): bool {.inline.} =
  ## A cancelled handle still owns state until it is cleared.
  h.state != nil

proc isCancelled*(h: TimerHandle): bool {.inline.} =
  ## Return whether the operation was cancelled.
  h.state == nil or h.state.cancelled.load(moAcquire)

proc newEventLoop*(): EventLoop =
  ## Create a new EventLoop with default (single-threaded) configuration.
  new(result)
  result.selectorOwner = OwnedSelector(value: newIoSelector(IoRegistration))
  result.timers = @[]
  result.timerCompactAt = MinTimerCompactAt
  result.running = false
  result.ownerRuntime = nil
  result.ownerThreadToken = currentThreadIdentity()
  when KeepOwnedInterest: result.servicingRead = SocketHandle(-1)
  result.wakePipeRead = SocketHandle(-1)
  result.wakePipeWrite = SocketHandle(-1)
  result.mtActive = false
  # A shared task can be cancelled from another thread even on a
  # manually driven loop. Keep the inbox usable before a wake pipe exists.
  initMpscQueue(result.crossThreadQueue)
  # Select directly into owner storage, including on the first turn.
  new(result.readyEvents)

proc siftTimerDown(loop: EventLoop, start: int) {.inline.} =
  var i = start
  while true:
    let left = (i shl 1) + 1
    if left >= loop.timers.len:
      break
    let right = left + 1
    var smallest = left
    if right < loop.timers.len and loop.timerLess(loop.timers[right], loop.timers[left]):
      smallest = right
    if loop.timerLess(loop.timers[smallest], loop.timers[i]):
      swap(loop.timers[i], loop.timers[smallest])
      i = smallest
    else:
      break

proc compactTimers(loop: EventLoop) =
  loop.timerRemovalsBeforeScan = 0
  # Capture destructors may register timers or recursively poll. Detach
  # them during filtering and keep the scratch buffer local across release.
  var retired = move(loop.spareTimerCallbacks)
  var write = 0
  for read in 0 ..< loop.timers.len:
    let state = loop.timers[read].handle.state
    if state != nil and state.cancelled.load(moAcquire):
      retired.add(move(loop.timers[read].callback))
      reset(loop.timers[read].handle)
    else:
      if write != read:
        loop.timers[write] = move(loop.timers[read])
      inc write
  loop.timers.setLen(write)

  # Filtering slots can move a child before its parent. Restore heap
  # order bottom-up, including the case where the last entries are gone.
  for parent in countdown((write shr 1) - 1, 0):
    loop.siftTimerDown(parent)
  loop.timerCompactAt = max(MinTimerCompactAt, write * 2)
  retired.setLen(0)
  loop.spareTimerCallbacks = move(retired)

proc timerHeapPush(loop: EventLoop, entry: sink TimerEntry) {.inline.} =
  if unlikely(loop.servingDue) and entry.deadline <= loop.timerHorizon:
    entry.handle.state.deferred = loop.deferredTag()
    loop.timersSplit = true
  else:
    # A replaced timer may reuse a retired cancellation handle.
    entry.handle.state.deferred = 0
  loop.timers.add(move(entry))
  var i = loop.timers.len - 1
  while i > 0:
    let p = (i - 1) shr 1
    if loop.timerLess(loop.timers[i], loop.timers[p]):
      swap(loop.timers[i], loop.timers[p])
      i = p
    else:
      break

  if loop.timers.len >= loop.timerCompactAt:
    loop.compactTimers()

proc timerHeapPop(loop: EventLoop): TimerEntry =
  if loop.timerRemovalsBeforeScan > 0:
    dec loop.timerRemovalsBeforeScan
  let last = loop.timers.len - 1
  result = move(loop.timers[0])
  if last == 0:
    loop.timers.setLen(0)
    return

  loop.timers[0] = move(loop.timers[last])
  loop.timers.setLen(last)

  loop.siftTimerDown(0)

proc trimCancelledTimerTail(loop: EventLoop) {.inline.} =
  # A cancelled suffix can be discarded in one pass. Every last slot
  # is a leaf, so the remaining heap needs no repair. This also reaches
  # timers that are later than an active root.
  var keep = loop.timers.len
  while keep > 0:
    let state = loop.timers[keep - 1].handle.state
    if state == nil or not state.cancelled.load(moAcquire): break
    dec keep
  if keep < loop.timers.len:
    let removed = loop.timers.len - keep
    loop.timerRemovalsBeforeScan = max(0, loop.timerRemovalsBeforeScan - removed)
    # setLen destroys elements before publishing the shorter length.
    # Reentrant cleanup must see the shortened heap, even for one timer.
    if removed == 1:
      var callback = move(loop.timers[keep].callback)
      loop.timers.setLen(keep)
      reset(callback)
    else:
      var retired = move(loop.spareTimerCallbacks)
      for i in keep ..< loop.timers.len:
        retired.add(move(loop.timers[i].callback))
      loop.timers.setLen(keep)
      retired.setLen(0)
      loop.spareTimerCallbacks = move(retired)

proc removeCancelledRoot(loop: EventLoop) {.noinline.} =
  # The owner has just observed a cancelled root. Keep heap repair and
  # its callback destructors out of a poll that only checks the deadline.
  # Replacing a group of deadlines can cancel the first several levels
  # of the heap. Only rebuild if roughly one entry in eight can go.
  let limit = loop.timers.len div 8
  if limit >= 4 and loop.timerRemovalsBeforeScan == 0:
    var offset = 1
    while offset < limit:
      let next = loop.timers[offset].handle.state
      if next == nil or not next.cancelled.load(moAcquire): break
      inc offset
    if offset == limit:
      loop.compactTimers()
      return
    # Don't recheck the same prefix until at least as many entries
    # have been removed. Skip a few checks for isolated cancellations.
    loop.timerRemovalsBeforeScan = max(4, offset)

  # Dropping the removed entry releases the state and callback on
  # this reactor, after the remaining entries are back in heap order.
  discard loop.timerHeapPop()

proc pruneCancelledTimerRoots(loop: EventLoop) {.inline.} =
  while loop.timers.len > 0:
    let state = loop.timers[0].handle.state
    if state == nil or not state.cancelled.load(moAcquire): break
    loop.removeCancelledRoot()

proc recordCallbackError(loop: EventLoop) {.inline.} =
  loop.stats.callbackErrors += 1

proc runLoopCallback(loop: EventLoop, cb: proc() {.closure.}): bool {.inline.} =
  ## Isolate recoverable callback errors, as in the cross-thread queue.
  ## Defects must escape since a task's future can only carry CatchableError.
  if cb == nil:
    return false
  try:
    cb()
  except CatchableError:
    loop.recordCallbackError()
  true

proc endTimerRound(loop: EventLoop) {.inline.} =
  if loop.servingDue and (loop.timers.len == 0 or
      loop.timers[0].deadline > loop.timerHorizon or
      (loop.timersSplit and loop.timers[0].handle.state.deferred == loop.deferredTag())):
    # No member of the initial cohort remains. Deferred timers have
    # earlier deadlines than all future work, so the existing heap is
    # already ordered by deadline alone. No merge or rescan is needed.
    loop.servingDue = false
    loop.timersSplit = false

proc fireDueTimers(loop: EventLoop, now: MonoTime, limited: bool): int {.noinline.} =
  var started = now.ticks
  if not loop.servingDue and loop.timers.len > 0 and loop.timers[0].deadline <= now:
    loop.timerHorizon = now
    inc loop.timerRound
    loop.servingDue = true
  # Keep this snapshot across worker yields. A recursive poll may
  # finish the cohort and start the next one before returning.
  let round = loop.timerRound
  while loop.servingDue and loop.timerRound == round:
    if limited and result > 0 and endBatch(result, started): break
    let fired = loop.timerHeapPop()
    # Cancellation may have arrived after pruning, before the pop.
    if not fired.handle.isCancelled():
      if loop.runLoopCallback(fired.callback):
        inc result
    loop.pruneCancelledTimerRoots()
    loop.endTimerRound()

proc processTimersCount(loop: EventLoop, limited = false): int {.inline.} =
  ## Process due timers, returning the number of timers that fired.
  when defined(debugTimers):
    echo "[timer] process len=", loop.timers.len
  if loop.timers.len == 0: return
  loop.trimCancelledTimerTail()
  loop.pruneCancelledTimerRoots()
  loop.endTimerRound()
  let now = getMonoTime()
  # Keep the original clock sample for the entire batch. A callback can
  # cancel or schedule another timer, so the loop rechecks its live root.
  if unlikely(loop.timers.len > 0 and loop.timers[0].deadline <= now):
    result = loop.fireDueTimers(now, limited)
  # After a burst, bound the next compaction by the remaining live
  # workload rather than the historical peak number of connections.
  if loop.timerCompactAt > MinTimerCompactAt and
      loop.timers.len < loop.timerCompactAt div 4:
    loop.timerCompactAt = max(MinTimerCompactAt, loop.timers.len * 2)

proc getEventLoopForRuntime*(rt: CpsRuntime): EventLoop =
  ## Resolve or lazily create the runtime's event loop.
  assert rt != nil, "runtime must not be nil"
  if currentEventLoopPtr != nil and
     currentEventLoopRuntimePtr == cast[pointer](rt):
    return cast[EventLoop](currentEventLoopPtr)
  when defined(debugTimers):
    echo "[loop] resolve runtime=", rt.id, " ptr=", cast[int](cast[pointer](rt.eventLoopPtr))
  if rt.eventLoopPtr != nil:
    when defined(debugTimers):
      echo "[loop] reuse existing loop"
    return EventLoop(rt.eventLoopPtr)
  ensureLoopInitLockReady()
  acquire(gLoopInitLock)
  # Selector creation can fail under descriptor pressure. Other shards
  # must still be able to finish starting or report their own failure.
  defer: release(gLoopInitLock)
  if rt.eventLoopPtr == nil:
    let loop = newEventLoop()
    when defined(debugTimers):
      echo "[loop] create new loop"
    loop.ownerRuntime = rt
    if rt.flavor == rfMultiThread:
      loop.mtActive = true
    rt.eventLoopPtr = loop
  result = EventLoop(rt.eventLoopPtr)
  if result.ownerRuntime == nil:
    result.ownerRuntime = rt

proc getEventLoop*(handle: RuntimeHandle): EventLoop =
  ## Return the event loop bound to the current thread.
  let mainHandle = if handle.runtime == nil: mainRuntime() else: default(RuntimeHandle)
  let rt {.cursor.} =
    if handle.runtime != nil: handle.runtime else: mainHandle.runtime
  getEventLoopForRuntime(rt)

proc isCurrentEventLoop*(loop: EventLoop): bool {.inline.} =
  ## Test the same binding as getEventLoop without creating a loop.
  let rt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
  if currentEventLoopPtr != nil and currentEventLoopRuntimePtr == cast[pointer](rt):
    return cast[pointer](loop) == currentEventLoopPtr
  rt != nil and rt.eventLoopPtr == loop

proc getEventLoop*(): EventLoop =
  ## Return the event loop bound to the current thread.
  let rt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
  getEventLoopForRuntime(rt)

proc setEventLoop*(loop: EventLoop) =
  ## Compatibility helper: sets the main runtime's loop.
  let handle = mainRuntime()
  let rt {.cursor.} = handle.runtime
  ensureLoopInitLockReady()
  acquire(gLoopInitLock)
  loop.ownerRuntime = rt
  rt.eventLoopPtr = loop
  release(gLoopInitLock)

proc tryWakeSelector*(loop: EventLoop) =
  ## Coalesced wake for selector waiters. Safe from any thread.
  if loop.wakePipeWrite == SocketHandle(-1):
    return
  if loop.wakePending.exchange(true, moAcquireRelease):
    return  # Wake already in flight
  platform.wakePipeSignal(loop.wakePipeWrite)

proc claimCurrentThread*(loop: EventLoop) {.inline.} =
  ## Transfer selector ownership to the calling runtime worker.
  loop.ownerThreadToken = currentThreadIdentity()

proc isCurrentThreadOwner*(loop: EventLoop): bool {.inline.} =
  ## Return whether the calling thread owns this selector.
  loop.ownerThreadToken == currentThreadIdentity()

when NativeSockets and defined(linux):
  proc setPeerWait(loop: EventLoop, wait: PeerWait) =
    # Only the outer scheduler park can serve peer work. Manual loops,
    # foreign selectors and nested synchronous waits keep normal semantics.
    if wait != nil and (loop.peerWait != nil or not isSchedulerWorker or
        loop.workerStep == nil or not loop.mtActive):
      raise newException(ValueError, "Ready TCP sharing needs a free MT worker reactor")
    loop.peerWait = wait

  proc mayContinuePeerTurn(loop: EventLoop,
                           ownerReady: proc(): bool {.nimcall, gcsafe.}): bool =
    # A callback can have pumped a nested loop, submitted local work,
    # become writable or scheduled a timer since the previous claim.
    if loop.peerWait == nil or loop.ownerWaiting or loop.inDispatch or
        loop.pendingEvents != 0 or loop.readyQueue.len != 0 or
        loop.wakePending.load(moAcquire) or not loop.crossThreadQueue.isEmpty() or
        (ownerReady != nil and ownerReady()) or
        (loop.timers.len > 0 and loop.timers[0].deadline <= getMonoTime()):
      return false
    # A local kernel notification has priority too. Do not consume it.
    var local = TPollfd(fd: loop.selector.borrowSelector(), events: POLLIN)
    posix.poll(addr local, Tnfds(1), 0) == 0

proc markWakeDrained*(loop: EventLoop) {.inline.} =
  ## Mark the wake signal as drained so producers can signal again.
  # Every producer publishes its queue link before exchanging true.
  # Acquire their release sequence before draining a coalesced wake.
  discard loop.wakePending.exchange(false, moAcquireRelease)

proc recordWakeSignal*(loop: EventLoop) {.inline.} =
  ## Record that a wake callback was processed on the reactor thread.
  loop.stats.wakeSignalsSent += 1

proc postToEventLoop*(loop: EventLoop, cbArg: sink CrossThreadCallback) =
  ## Thread-safe: post a callback to the event loop via lock-free MPSC queue.
  ## Writes a byte to the wake pipe to unblock the reactor's select().
  assert loop.mtActive, "postToEventLoop called on non-MT event loop"
  if cbArg == nil: return  # Do not retain a return route for an empty task.
  var cb = move(cbArg)
  var posted = PostedCallback(
    task: takeClosureTask(cb),
    sourceWorker: -1,
    returnRoute: default(ClosureReturnRoute))
  when not compileOption("gc", "atomicArc"):
    if isSchedulerWorker and loop.ownerRuntime != nil and
       currentSchedulerPtr == cast[pointer](loop.ownerRuntime.schedulerPtr):
      posted.sourceWorker = currentWorkerId
    else:
      let route = currentClosureReturnRoute()
      if route.release != nil:
        route.retain(route.ctx)
        posted.returnRoute = route
  let node = allocNode(posted)
  enqueue(loop.crossThreadQueue, node)
  loop.tryWakeSelector()

proc enqueueOwned(loop: EventLoop, task: OwnedClosureTask) =
  var posted = PostedCallback(
    task: task,
    sourceWorker: -1,
    returnRoute: default(ClosureReturnRoute))
  let node = allocNode(posted)
  enqueue(loop.crossThreadQueue, node)
  loop.tryWakeSelector()

proc postOwnedToEventLoop*(loop: EventLoop, task: OwnedClosureTask) =
  ## Post an already-owned callback task without changing its release owner.
  ## The event-loop thread takes ownership of the closure environment.
  assert loop.mtActive, "postOwnedToEventLoop called on non-MT event loop"
  loop.enqueueOwned(task)

proc installWake(loop: EventLoop)

proc newFrameStop(loop: EventLoop): FrameStop =
  # A manually driven loop may block indefinitely in select. Install
  # its wake before publishing the first cancellable frame, even when
  # the output starts local and is promoted after suspension.
  when compileOption("threads"):
    if not loop.mtActive and loop.wakePipeRead == SocketHandle(-1):
      try:
        loop.installWake()
      except CatchableError:
        # Descriptor pressure must not strand an otherwise usable socket.
        loop.missingWake = true
  result = FrameStop(owner: currentThreadIdentity(), reactor: cast[pointer](loop))
  result.post = proc(cb: sink CrossThreadCallback) =
    var owned = move(cb)
    loop.enqueueOwned(takeClosureTask(owned))

proc prepareFrameStop*(loop: EventLoop, slot: var FrameStop) {.inline.} =
  ## Bind cancellation to this selector. A migrated task needs a new
  ## observer, independent of work queued on its previous reactor.
  if slot == nil or slot.reactor != cast[pointer](loop) or slot.owner != currentThreadIdentity():
    slot = newFrameStop(loop)

proc postRawToEventLoop*(loop: EventLoop, cb: EventLoopRawProc,
                         ctx: pointer) =
  ## Post an unmanaged function/context pair to the event-loop owner.
  ## No managed closure environment crosses the thread boundary.
  assert loop.mtActive, "postRawToEventLoop called on non-MT event loop"
  var posted = PostedCallback(
    task: OwnedClosureTask(fn: cast[pointer](cb), env: ctx),
    sourceWorker: RawPostedCallback,
    returnRoute: default(ClosureReturnRoute))
  let node = allocNode(posted)
  enqueue(loop.crossThreadQueue, node)
  loop.tryWakeSelector()

proc shouldProxyToReactor*(loop: EventLoop): bool {.inline.} =
  ## In MT mode, selector/timer/ready-queue mutation must happen on the reactor
  ## thread. During bootstrap (queue/pipe not initialized) run inline.
  loop.mtActive and
    not loop.isCurrentThreadOwner() and
    loop.crossThreadQueue.isInitialized() and
    loop.wakePipeWrite != SocketHandle(-1)

template postToOwner(loop: EventLoop, owner, body: untyped) =
  # Only this loop drains its inbox. Borrow the loop during delivery
  # instead of retaining the reactor's ARC/ORC reference on a producer.
  # A discarded post never dereferences the address.
  let destination = cast[pointer](loop)
  loop.postToEventLoop(proc() {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      let owner {.cursor.} = cast[EventLoop](destination)
      body
  )

proc postTimer(loop: EventLoop, entry: sink TimerEntry) =
  # Local registration needs no closure for posting to another reactor.
  var pending = move(entry)
  loop.postToOwner(owner):
    owner.timerHeapPush(move(pending))
    when defined(debugTimers):
      echo "[timer] queued(mt) len=", owner.timers.len

proc armTimer(loop: EventLoop, state: ptr TimerState, deadline: MonoTime,
              cb: sink proc() {.closure.}) {.inline.} =
  # Reserve both references before publication. The caller and the queue
  # can drop their handles on different threads even under ARC and ORC.
  # A heap swap or a move through the inbox needs no further retain.
  state.owners.store(2, moRelaxed)
  state.cancelled.store(false, moRelaxed)
  var entry = TimerEntry(deadline: deadline, callback: move(cb),
                         handle: TimerHandle(state: state))
  if loop.shouldProxyToReactor():
    loop.postTimer(move(entry))
  else:
    loop.timerHeapPush(move(entry))
    when defined(debugTimers):
      echo "[timer] queued len=", loop.timers.len

proc registerTimerAt*(loop: EventLoop, deadline: MonoTime,
                      cb: sink proc() {.closure.}): TimerHandle {.discardable.} =
  ## Register a one-shot timer at an absolute monotonic deadline.
  result.state = cast[ptr TimerState](allocShared0(sizeof(TimerState)))
  loop.armTimer(result.state, deadline, move(cb))

proc replaceTimerAt*(loop: EventLoop, handle: var TimerHandle, deadline: MonoTime,
                     cb: sink proc() {.closure.}) =
  ## Replace a timer owned by this caller. Any copy of the previous
  ## handle stays cancelled, even if its old deadline is still queued.
  handle.cancel()
  # The heap, any posted registration or a retained handle would keep
  # another reference. Only an unobserved, retired state can be reset.
  if handle.state == nil or not loop.isCurrentThreadOwner() or
      handle.state.owners.load(moAcquire) != 1:
    # Publish to the caller's slot first. Heap compaction can run a
    # destructor that replaces the very same timer during armTimer.
    handle = TimerHandle(state: cast[ptr TimerState](allocShared0(sizeof(TimerState))))
  loop.armTimer(handle.state, deadline, move(cb))

proc registerTimer*(loop: EventLoop, delayMs: int,
                    cb: sink proc() {.closure.}): TimerHandle {.discardable.} =
  ## Register a one-shot timer with the event loop.
  let deadline = getMonoTime() + initDuration(milliseconds = delayMs)
  loop.registerTimerAt(deadline, move(cb))

when KeepOwnedInterest:
  proc rememberDisarm(loop: EventLoop, fd: SocketHandle, item: var IoRegistration) {.inline.} =
    loop.deferredDisarms.add(fd)
    item.deferredSlot = loop.deferredDisarms.len
    item.registeredAt = loop.ioBatch

  proc forgetDisarm(loop: EventLoop, item: var IoRegistration) {.inline.} =
    # Swap the final descriptor into the released slot and repair its index.
    # A burst of N callbacks and rearms requires O(N) total work.
    let slot = item.deferredSlot
    if slot <= 0: return
    item.deferredSlot = 0
    let last = loop.deferredDisarms.pop()
    if slot <= loop.deferredDisarms.len:
      loop.deferredDisarms[slot - 1] = last
      loop.selector.getData(last).deferredSlot = slot

  proc parkRead(loop: EventLoop) {.noinline.} =
    let fd = loop.servicingRead
    loop.servicingRead = SocketHandle(-1)
    # Every selector mutation and nested tick parks the current frame
    # first. Keep its callback alive before the selector can release it.
    if loop.retainedRead == nil:
      loop.retainedRead = loop.selector.getData(fd).callback
    if loop.readRenewed:
      loop.readRenewed = false
    else:
      loop.rememberDisarm(fd, loop.selector.getData(fd))

template parkServicingRead(loop: EventLoop) =
  when KeepOwnedInterest:
    if unlikely(loop.servicingRead != SocketHandle(-1)): loop.parkRead()

proc unregisterLocal(loop: EventLoop, fd: SocketHandle) =
  loop.parkServicingRead()
  if loop.selector.contains(fd):
    when KeepOwnedInterest:
      loop.forgetDisarm(loop.selector.getData(fd))
    when not NativeSockets:
      # Some standard selectors invalidate the key but keep its data
      # until the descriptor number is registered again. The callback
      # can own this loop. Release it after the key becomes invisible.
      var retired = move(loop.selector.getData(fd).callback)
    try:
      loop.selector.unregister(fd)
    except Exception:
      discard
    finally:
      when not NativeSockets: reset(retired)
  else:
    when NativeSockets:
      # An explicit removal during a replacement ends its obligation.
      loop.selector.discardReplacement(fd)

when NativeSockets:
  proc unregisterForReplacement(loop: EventLoop,
                                fd: SocketHandle): ReplacementGrant =
    loop.parkServicingRead()
    when KeepOwnedInterest:
      loop.forgetDisarm(loop.selector.getData(fd))
    loop.selector.unregisterForReplacement(fd)

proc registerHandleSafe(loop: EventLoop, fd: SocketHandle, events: set[Event],
                        cb: sink IoCallback, frame = false): ref CatchableError =
  var pending = IoRegistration(callback: move(cb))
  when KeepOwnedInterest:
    pending.deferredSlot = -ord(frame)
    # Keep a retired callback through a failed MOD and its retry. Its
    # destructor may install a new watch which cleanup must not remove.
    var old: IoCallback
  when NativeSockets:
    var replacement: ReplacementGrant
  template install() =
    # Unregistering the previous callback can enter another poll.
    # Capture the generation at installation, including on retry.
    pending.registeredAt = loop.ioBatch
    when NativeSockets:
      loop.selector.registerPending(fd, events, pending, replacement)
    else:
      # std/selectors takes a value, with no transfer-on-success API.
      loop.selector.registerHandle(fd, events, pending)
  loop.parkServicingRead()
  # A close can remove kernel interest without clearing the selector's
  # data. For an active interest always revalidate in the kernel.
  when defined(debugMtIo):
    debugEcho "[MT-IO] registerHandleSafe fd=", int(fd), " events=", events
  when not NativeSockets and (defined(macosx) or defined(freebsd) or
      defined(netbsd) or defined(openbsd) or defined(dragonfly)):
    # A failed change can poison std/selectors' kqueue change buffer.
    if posix.fcntl(cint(int(fd)), F_GETFD) < 0:
      return newException(IOSelectorsException, osErrorMsg(osLastError()))
  try:
    if loop.selector.contains(fd):
      when KeepOwnedInterest:
        let item = addr loop.selector.getData(fd)
        if item.deferredSlot > 0:
          loop.forgetDisarm(item[])
          when NativeSockets:
            # Several deferred readers can resume in FIFO order. An earlier
            # entry still owns the same native filter and callback.
            if frame and pending.callback != nil and events == {Event.Read} and
                item.callback == pending.callback and loop.selector.readInterest(fd):
              item.deferredSlot = -1
              item.registeredAt = loop.ioBatch
              loop.selector.noteRearm(fd)
              return
          old = move(item.callback)
          if frame and old != nil and old != pending.callback:
            # Releasing another callback can poll this loop. Reserve the
            # existing filter, with no callable target, until cleanup ends.
            # A nested replacement or unregister takes precedence.
            item.registeredAt = high(uint64)
            reset(old)
            if not loop.selector.contains(fd) or
                loop.selector.getData(fd).registeredAt != high(uint64):
              return newException(IOSelectorsException, "Read changed during registration")
          loop.selector.updateHandle(fd, events)
          pending.registeredAt = loop.ioBatch
          loop.selector.getData(fd) = move(pending)
          return
        when NativeSockets:
          # Reissuing an identical watch must not repeatedly move a
          # ready descriptor to the end of the kernel's ready queue.
          if pending.callback != nil and item.callback == pending.callback and
              loop.selector.readInterest(fd) == (events == {Event.Read}):
            loop.selector.refreshHandle(fd)
            item.registeredAt = loop.ioBatch
            item.deferredSlot = -ord(frame)
            return
      when NativeSockets: replacement = loop.unregisterForReplacement(fd)
      else: loop.unregisterLocal(fd)
      if loop.selector.contains(fd):
        return newException(IOSelectorsException, "Read changed during registration")
    install()
  except CatchableError:
    loop.unregisterLocal(fd)
    when NativeSockets: replacement = default(ReplacementGrant)
    try:
      install()
    except CatchableError as err:
      # No callback was installed. A socket operation must resolve now,
      # even when this registration was posted from another thread.
      return err

proc postIoRegistration(loop: EventLoop, fd: SocketHandle,
                        events: set[Event], cb: sink IoCallback,
                        onError: sink IoRegistrationErrorHandler) =
  # Transfer the callback directly to the reactor. The selector
  # is level-triggered, including for bytes that arrived before registration.
  # A separate ready-queue copy could outlive replacement or unregister.
  var pending = move(cb)
  var failure = move(onError)
  loop.postToOwner(owner):
    let err = registerHandleSafe(owner, fd, events, move(pending))
    if err != nil and failure != nil: failure(err.msg)

proc installRead(loop: EventLoop, fd: SocketHandle, cb: sink IoCallback, frame: bool) {.noinline.} =
  let failure = registerHandleSafe(loop, fd, {Event.Read}, move(cb), frame)
  if failure != nil: raise failure

template installWatch(loop: EventLoop, fd: SocketHandle, cb: IoCallback,
                      frame, owned: static bool) =
  # A reusable watch borrows the callback for comparison. Identical
  # rearms need no retain. Owned registrations transfer on installation.
  template takeCallback(): untyped =
    when owned: move(cb)
    else: cb
  assert not loop.shouldProxyToReactor()
  # A resumed continuation may immediately ask for a different watch.
  # Expose its old registration to the ordinary fast path first.
  loop.parkServicingRead()
  block installed:
    when NativeSockets:
      # An inline reader usually rearms the very descriptor it just
      # consumed. The deferred list owns a live, inactive registration
      # until rearm, unregister or a blocking wait removes its entry.
      let i = loop.deferredDisarms.high
      if i >= 0 and loop.deferredDisarms[i] == fd and loop.selector.readInterest(fd):
        let item = addr loop.selector.getData(fd)
        assert item.deferredSlot == i + 1
        let replacing = item.callback != cb
        when frame:
          if unlikely(replacing and item.callback != nil):
            loop.installRead(fd, takeCallback(), true)
            break installed
        loop.deferredDisarms.setLen(i)
        item.deferredSlot = (if frame: -1 else: 0)
        item.registeredAt = loop.ioBatch
        # A retired capture can unregister or replace this slot. Finish
        # the grant update before allowing its destructor to poll.
        loop.selector.noteRearm(fd)
        if replacing:
          var old = move(item.callback)
          item.callback = takeCallback()
          reset(old)
        break installed
    loop.installRead(fd, takeCallback(), frame)

proc armReadWatch*(loop: EventLoop, fd: SocketHandle, cb: proc() {.closure.}) =
  ## Install a read on its reactor. The callback decides when to disarm.
  loop.installWatch(fd, cb, false, false)

proc armFrameRead*(loop: EventLoop, fd: SocketHandle, cb: proc() {.closure.}) {.inline.} =
  ## Pair with enterFrameRead at callback entry, before running user code.
  ## On backends without retained interest it performs the disarm.
  loop.installWatch(fd, cb, true, false)

proc rearmFrameRead*(loop: EventLoop, fd: SocketHandle, cb: proc() {.closure.},
                     started: MonoTime) {.inline.} =
  ## Preserve the exact deadline stamp at the end of the read. The
  ## callback follows the same enterFrameRead contract as armFrameRead.
  loop.installWatch(fd, cb, true, false)
  loop.rearmStamp = started.ticks

proc continueFrameRead*(loop: EventLoop, fd: SocketHandle, started: MonoTime): bool {.inline.} =
  ## Renew only the currently running callback. Selector changes and
  ## recursive polls already moved the watch to ordinary deferred state.
  when KeepOwnedInterest:
    if loop.servicingRead == fd and int(fd) >= 0 and not loop.readRenewed:
      # Already active for the next poll. Keep tracking this invocation
      # until return in case its caller continues to change the selector.
      loop.readRenewed = true
      loop.rearmStamp = started.ticks
      return true

proc rearmReadWatch*(loop: EventLoop, fd: SocketHandle, cb: proc() {.closure.},
                     started: MonoTime) {.inline.} =
  ## The final action of a synchronous read callback has already taken
  ## a clock sample for the new deadline. Charge that turn immediately.
  loop.armReadWatch(fd, cb)
  loop.rearmStamp = started.ticks

proc registerOwnedRead*(loop: EventLoop, fd: SocketHandle,
                        cb: sink proc() {.closure.}) {.inline.} =
  ## Install a one-shot read on the owning reactor.
  loop.installWatch(fd, cb, false, true)

proc registerRead*(loop: EventLoop, fd: SocketHandle, cb: sink proc() {.closure.},
                   onError: sink IoRegistrationErrorHandler) =
  ## Register a read or report an installation failure on the reactor.
  if loop.shouldProxyToReactor():
    postIoRegistration(loop, fd, {Event.Read}, move(cb), move(onError))
  else:
    try:
      loop.registerOwnedRead(fd, move(cb))
    except CatchableError as err:
      if onError != nil: onError(err.msg)

proc registerRead*(loop: EventLoop, fd: SocketHandle, cb: sink proc() {.closure.}) =
  ## Register a one-shot socket-read callback.
  loop.registerRead(fd, move(cb), nil)

proc registerRead*(loop: EventLoop, fd: int, cb: sink proc() {.closure.}) =
  ## Register a one-shot socket-read callback.
  registerRead(loop, SocketHandle(fd), move(cb))

proc registerWrite*(loop: EventLoop, fd: SocketHandle, cb: sink proc() {.closure.},
                    onError: sink IoRegistrationErrorHandler) =
  ## Register a write or report an installation failure on the reactor.
  if loop.shouldProxyToReactor():
    postIoRegistration(loop, fd, {Event.Write}, move(cb), move(onError))
  else:
    let err = registerHandleSafe(loop, fd, {Event.Write}, move(cb))
    if err != nil and onError != nil: onError(err.msg)

proc registerWrite*(loop: EventLoop, fd: SocketHandle, cb: sink proc() {.closure.}) =
  ## Register a one-shot socket-write callback.
  loop.registerWrite(fd, move(cb), nil)

proc registerWrite*(loop: EventLoop, fd: int, cb: sink proc() {.closure.}) =
  ## Register a one-shot socket-write callback.
  registerWrite(loop, SocketHandle(fd), move(cb))

proc postUnregister(loop: EventLoop, fd: SocketHandle) =
  # Keep the posted closure off the owner-thread close and disarm paths.
  loop.postToOwner(owner):
    owner.unregisterLocal(fd)

proc unregister*(loop: EventLoop, fd: SocketHandle) =
  ## Remove the socket registration from the event loop.
  if loop.shouldProxyToReactor():
    loop.postUnregister(fd)
  else:
    loop.unregisterLocal(fd)

proc unregister*(loop: EventLoop, fd: int) =
  ## Remove the socket registration from the event loop.
  unregister(loop, SocketHandle(fd))

proc pauseInterest(loop: EventLoop, fd: SocketHandle, keep: static bool) {.inline.} =
  loop.parkServicingRead()
  when KeepOwnedInterest:
    if loop.selector.contains(fd):
      let item = addr loop.selector.getData(fd)
      if item.deferredSlot <= 0:
        loop.rememberDisarm(fd, item[])
        when not keep: item.callback = nil
  else:
    loop.unregister(fd)

proc disarmReadWatch*(loop: EventLoop, fd: SocketHandle) {.inline.} =
  ## Mark a reusable watch inactive while still owning its callback.
  ## No callback can run again before an explicit rearm.
  loop.pauseInterest(fd, true)

template enterFrameRead*(loop: EventLoop, fd: SocketHandle) =
  ## On reactors with retained interest, processIo consumed the
  ## registration before invoking us, using the validated selector slot.
  when not KeepOwnedInterest:
    loop.disarmReadWatch(fd)

proc disarmOwned*(loop: EventLoop, fd: SocketHandle) {.inline.} =
  ## Consume a readiness notification for a descriptor kept on this reactor.
  ## The owner must use unregister before closing or handing off the fd.
  ## This allows immediate rearm without deleting and adding the interest.
  loop.pauseInterest(fd, false)

proc disarm*(loop: EventLoop, fd: SocketHandle) =
  ## Consume a one-shot callback. Its recipient may close or reuse the
  ## descriptor immediately. Only disarmOwned permits a retained filter.
  loop.unregister(fd)

proc disarm*(loop: EventLoop, fd: int) =
  ## Consume a one-shot readiness callback without closing the descriptor.
  loop.disarm(SocketHandle(fd))

proc flushDeferredDisarms(loop: EventLoop) {.inline.} =
  ## Remove callbacks that were not rearmed before the next kernel wait.
  when KeepOwnedInterest:
    assert loop.servicingRead == SocketHandle(-1)
    while loop.deferredDisarms.len > 0:
      let fd = loop.deferredDisarms.pop()
      if loop.selector.contains(fd):
        loop.selector.getData(fd).deferredSlot = 0
        try:
          loop.selector.unregister(fd)
        except Exception:
          discard

proc postReady(loop: EventLoop, cb: sink proc() {.closure.}) =
  # Only cross-thread scheduling needs a second closure.
  var pending = move(cb)
  loop.postToOwner(owner):
    owner.readyQueue.addLast(move(pending))

proc scheduleCallback*(loop: EventLoop, cb: sink proc() {.closure.}) =
  ## Queue a callback for execution on the event-loop thread.
  if loop.shouldProxyToReactor():
    loop.postReady(move(cb))
  else:
    loop.readyQueue.addLast(move(cb))

proc scheduleCallback*(cb: sink proc() {.closure.}) =
  ## Queue a callback for execution on the event-loop thread.
  getEventLoop().scheduleCallback(move(cb))

when not defined(cpsSharedFuturesOnly):
  # Store only identities for the two native dispatchers installed before
  # worker launch. Never retain their managed environments across threads.
  type YieldBinding = tuple[owner, submit, submitCtx, deliver, deliverCtx: pointer]
  var workerYield {.threadvar.}: YieldBinding

  proc yieldBinding(rt: CpsRuntime): YieldBinding {.inline.} =
    (cast[pointer](rt), rawProc(rt.yieldDispatcher), rawEnv(rt.yieldDispatcher),
     rawProc(rt.pinnedCallbackDispatcher), rawEnv(rt.pinnedCallbackDispatcher))

  proc newTurnSlot(): TurnSlot =
    # A slot is either idle on the reactor or held by exactly one queued
    # callback. The idle slot retains neither a frame nor the reactor.
    var waiter: Continuation
    var continuation: FrameResume
    var yieldOwner: pointer
    proc arm(loop: EventLoop, frame: Continuation, resume: FrameResume, workerQueue: bool)

    proc deliver() =
      let frame = move(waiter)
      let resume = continuation
      continuation = nil
      # Return one slot before resuming so a loop can yield again immediately.
      let loop = getEventLoop()
      if loop.freeTurn == nil: loop.freeTurn = arm
      resume(frame, nil)

    proc dispatch() =
      deliverWorkerCompletion(deliver)

    proc publishYield() =
      # Use the same publication path as an ordinary future. The owner
      # may have replaced or removed a dispatcher during the first turn.
      # An accepted turn can publish its continuation during owner drain.
      let owner {.cursor.} = cast[CpsRuntime](yieldOwner)
      yieldOwner = nil
      fireLocalCallback(currentWorkerId, owner, deliver, fromFuture = false)

    proc arm(loop: EventLoop, frame: Continuation, resume: FrameResume, workerQueue: bool) =
      waiter = frame
      continuation = resume
      if workerQueue:
        # A yield and its waiter occupy two FIFO positions, just like
        # the ordinary future completion followed by its continuation.
        # This worker keeps its reactor runtime alive through publication,
        # even if the output migrates to another runtime in between.
        yieldOwner = cast[pointer](loop.ownerRuntime)
        if not deferCurrentWorker(publishYield):
          # armFrame will restore the caller's entry before propagating
          # rejection. No callback owns the old wait in this case.
          yieldOwner = nil
          continuation = nil
          waiter = nil
          raise newException(CancellationError, "worker stopped accepting yields")
      else:
        loop.scheduleCallback(dispatch)
    arm

  proc queueTurn(loop: EventLoop, frame: Continuation, resume: FrameResume,
                 workerQueue: bool) {.inline.} =
    var turn = move(loop.freeTurn)
    if turn == nil: turn = newTurnSlot()
    turn(loop, frame, resume, workerQueue)

proc scheduleTurnFuture(loop: EventLoop): CpsVoidFuture =
  let ready = newCpsVoidFuture()
  loop.scheduleCallback(proc() = ready.complete())
  ready

proc armReactorTurn(_: tuple[], frame: Continuation,
                    resume: FrameResume): CpsVoidFuture {.nimcall.} =
  let loop = getEventLoop()
  when not defined(cpsSharedFuturesOnly):
    if loop.mtActive and isSchedulerWorker and localFutureDefaultEnabled() and
        loop.isCurrentThreadOwner() and loop.ownerRuntime == frame.runtimeOwner:
      loop.queueTurn(frame, resume, false)
      return
  scheduleTurnFuture(loop)

proc nextReactorTurn*(): auto =
  ## Use `await nextReactorTurn()` in a CPS procedure to resume through
  ## the reactor ready queue. This lets timers and socket events make
  ## progress between batches of synchronous work. The operation binds
  ## to the current reactor when awaited.
  FrameWait[tuple[]](arm: armReactorTurn)

proc postedOnOtherWorker(posted: PostedCallback): bool {.inline.} =
  posted.sourceWorker >= 0 and
    (not isSchedulerWorker or currentWorkerId != posted.sourceWorker)

proc retirePost(loop: EventLoop, posted: var PostedCallback) =
  # A queue node holds two raw words. Freeing the node alone cannot
  # release a managed capture or return it to its ARC/ORC owner.
  if posted.sourceWorker == RawPostedCallback: return
  when not compileOption("gc", "atomicArc"):
    if posted.postedOnOtherWorker:
      let rt {.cursor.} = loop.ownerRuntime
      let dispatchBorrow = rt.beginDispatcherBorrow()
      if dispatchBorrow.dispatcherBorrowAccepted():
        try:
          if rt.closureReleaseDispatcher != nil:
            discard rt.closureReleaseDispatcher(posted.sourceWorker,
              posted.task)
        finally:
          rt.endDispatcherBorrow(dispatchBorrow)
      # A retired worker cannot receive a return. Never destroy its
      # ARC/ORC graph from another thread.
      posted.task = default(OwnedClosureTask)
      return
    if posted.returnRoute.release != nil:
      posted.returnRoute.release(posted.returnRoute.ctx, posted.returnRoute.owner, posted.task)
      posted.task = default(OwnedClosureTask)
      return
  releaseClosureTask(posted.task, CrossThreadCallback)

proc discardQueuedPosts(loop: EventLoop) =
  # Producers have stopped. Never execute arbitrary callbacks during teardown.
  while true:
    let node = dequeue(loop.crossThreadQueue)
    if node == nil: break
    var posted = takePayload(node)
    freeNode(node)
    loop.retirePost(posted)

proc drainQueuedPosts(loop: EventLoop, limited: bool): bool {.noinline.} =
  # Report work even when the last callback emptied the queue. It may
  # have scheduled an owner-local task with no separate wake signal.
  # Explicit drains and shutdown retain their full-drain behavior.
  var drained, consumed: int
  var started: int64
  while true:
    if limited and consumed > 0 and endBatch(consumed, started):
      return true
    var posted: PostedCallback
    if not loop.crossThreadQueue.tryTake(posted):
      if loop.crossThreadQueue.hasPending():
        # A producer may be descheduled between swapping the tail and
        # publishing the next link. Check other sources before retrying.
        if limited: return true
        cpuRelax()
        continue
      break
    if limited and consumed == 0: started = getMonoTime().ticks
    inc consumed
    if posted.task.fn != nil:
      if posted.sourceWorker == RawPostedCallback:
        try:
          cast[EventLoopRawProc](posted.task.fn)(posted.task.env)
          inc drained
        except CatchableError:
          loop.recordCallbackError()
        posted.task = default(OwnedClosureTask)
        continue
      when not compileOption("gc", "atomicArc"):
        if posted.postedOnOtherWorker or posted.returnRoute.release != nil:
          try:
            callBorrowedClosure(posted.task)
            inc drained
          except CatchableError:
            loop.recordCallbackError()
          finally:
            loop.retirePost(posted)
          continue
      try:
        runClosureTask(posted.task, CrossThreadCallback)
        inc drained
      except CatchableError:
        loop.recordCallbackError()
  result = consumed > 0 and (limited or not loop.mtActive)
  when defined(debugMtIo):
    if drained > 0:
      debugEcho "[MT-IO] drainCrossThreadQueue: drained ", drained, " callbacks, selector.count=", loop.selector.count

proc drainPosts(loop: EventLoop, limited: bool): bool {.inline, discardable.} =
  # Avoid entering the ownership and exception paths on idle turns.
  # Include producers between exchanging the tail and linking the node.
  if unlikely(loop.crossThreadQueue.hasPending()):
    result = loop.drainQueuedPosts(limited)

proc drainCrossThreadQueue*(loop: EventLoop) =
  ## Drain all callbacks from the lock-free MPSC queue (event loop thread only).
  loop.drainPosts(false)

proc installWake(loop: EventLoop) =
  let (readEnd, writeEnd) = platform.createWakePipe()
  # Wake readiness is handled directly by processIo. Publish the pipe
  # only after the control descriptor is nonblocking and registered.
  try:
    loop.registerOwnedRead(readEnd, nil)
  except CatchableError:
    platform.closePipeFd(readEnd)
    platform.closePipeFd(writeEnd)
    raise
  loop.selectorOwner.wakeRead = readEnd
  loop.selectorOwner.wakeWrite = writeEnd
  loop.selectorOwner.ownsWake = true
  loop.wakePipeRead = readEnd
  loop.wakePipeWrite = writeEnd
  loop.missingWake = false

proc enableCrossThreadWake*(loop: EventLoop) =
  ## Add a wake descriptor and MPSC inbox to an event loop. Reactor pools use
  ## this for control messages while all normal I/O remains shard-local.
  if loop.wakePipeRead == SocketHandle(-1): loop.installWake()
  loop.mtActive = true

proc disableCrossThreadWake*(loop: EventLoop) =
  ## Remove cross-thread control state and release its descriptors/closures.
  if loop.wakePipeRead == SocketHandle(-1):
    loop.mtActive = false
    loop.discardQueuedPosts()
    return
  try:
    loop.unregister(loop.wakePipeRead)
  except Exception:
    discard
  loop.selectorOwner.ownsWake = false
  platform.closePipeFd(loop.wakePipeRead)
  platform.closePipeFd(loop.wakePipeWrite)
  loop.wakePipeRead = SocketHandle(-1)
  loop.wakePipeWrite = SocketHandle(-1)
  loop.discardQueuedPosts()
  loop.mtActive = false
  loop.markWakeDrained()

proc activeHandleCount(loop: EventLoop): int {.inline.} =
  result = loop.selector.count
  when KeepOwnedInterest:
    # An owner-consumed one-shot may remain registered until a blocking wait.
    # It has no runnable callback and cannot keep the loop alive by itself.
    let consumed = loop.servicingRead != SocketHandle(-1) and not loop.readRenewed
    result -= loop.deferredDisarms.len + ord(consumed)

proc userIoHandleCount*(loop: EventLoop): int {.inline.} =
  ## Return active registrations excluding the runtime's wake descriptor.
  let controlHandles = if loop.wakePipeRead == SocketHandle(-1): 0 else: 1
  max(0, loop.activeHandleCount() - controlHandles)

template callIo(loop: EventLoop, fd: int, batch: uint64, cb: IoCallback) =
  try:
    cb()
  except CatchableError:
    loop.recordCallbackError()
    # A failing callback may already have armed another operation.
    if loop.selector.contains(fd) and loop.selector.getData(fd).registeredAt < batch:
      loop.unregisterLocal(SocketHandle(fd))

proc invokePersistent(loop: EventLoop, fd: int, batch: uint64,
                      cb: sink IoCallback) {.inline.} =
  # A persistent watch stays installed. Keep an independent owner
  # until return in case a nested poll replaces or removes the watch.
  loop.callIo(fd, batch, cb)

when KeepOwnedInterest:
  proc releaseRead(loop: EventLoop) {.noinline.} =
    # If the callback left the read consumed, defer it now. Detach the
    # temporary owner before its destructor can poll this loop again.
    loop.parkServicingRead()
    var retired = move(loop.retainedRead)
    reset(retired)

  proc nestedRead(loop: EventLoop, fd: int, batch: uint64,
                  cb: sink IoCallback) {.noinline.} =
    # The outer call still owns the retention slot. Each nested call
    # keeps an ordinary strong reference until it has left the stack.
    try:
      loop.callIo(fd, batch, cb)
    finally:
      loop.parkServicingRead()

  proc invokeRead(loop: EventLoop, fd: int, batch: uint64,
                  cb: IoCallback) {.inline.} =
    if unlikely(loop.retainedRead != nil):
      loop.nestedRead(fd, batch, cb)
      return
    # The selector owns cb until parkRead preserves it. Keep no selector
    # address here. A callback can resize or replace the selector.
    try:
      loop.callIo(fd, batch, cb)
    finally:
      if likely(loop.readRenewed):
        loop.servicingRead = SocketHandle(-1)
        loop.readRenewed = false
      else:
        loop.releaseRead()

func waitMillis(ns: int64): int {.inline.} =
  if ns <= 0: int(ns)
  else: int(1 + (ns - 1) div 1_000_000)

type IoService = object
  callbacks, wakes: int

func total(work: IoService): int {.inline.} =
  work.callbacks + work.wakes

type IoTurn = object
  limited, canFire, canPost, canRun: bool

proc expiredTurn(loop: EventLoop, turn: IoTurn, started: int64,
                 consumed: int, delivered: bool): bool {.inline.} =
  let stamp = loop.rearmStamp
  loop.rearmStamp = 0
  # A discarded token is not service. A real deadline still bounds a
  # run of invalid tokens. Never hold up posted work behind a full batch.
  if delivered and ((turn.canRun and loop.readyQueue.len > 0) or
      (turn.canPost and not loop.crossThreadQueue.isEmpty())): return true
  let timed = turn.canFire and loop.timers.len > 0
  if stamp == 0 and not timed and consumed mod SampleEvery != 0: return false
  let now = if stamp != 0: stamp else: getMonoTime().ticks
  now - started >= ReactorSliceNs or
    (timed and loop.timers[0].deadline.ticks <= now)

proc dispatchIo(loop: EventLoop, turn: IoTurn, single = false): IoService {.warning[ProveInit]: off.} =
  # The head belongs to the loop, not a particular call stack. Claim
  # before entry. If a nested call refills the buffer, it also changes
  # the epoch, and this invocation cannot consume any of the new batch.
  let batch = loop.ioBatch
  let first = loop.nextReady
  let enclosing = loop.inDispatch
  loop.inDispatch = true
  defer:
    loop.inDispatch = enclosing
    when NativeSockets and defined(linux):
      if unlikely(loop.peerWait != nil):
        loop.peerWait.publishSelected(loop.ioBatch, loop.pendingEvents, false)
  let budgeted = turn.limited and not single and loop.pendingEvents > 1
  let started = if budgeted: getMonoTime().ticks else: 0'i64
  loop.rearmStamp = 0
  when KeepOwnedInterest:
    var removedStale = false
  while loop.pendingEvents != 0 and loop.ioBatch == batch:
    let i = loop.nextReady
    if i != first and (single or (budgeted and
        loop.expiredTurn(turn, started, i - first, result.callbacks != 0))): break
    let token = loop.readyEvents[i]
    when NativeSockets and defined(linux):
      if unlikely(loop.peerWait != nil):
        loop.peerWait.publishSelected(batch, loop.pendingEvents, true)
    inc loop.nextReady
    dec loop.pendingEvents
    let fd = token.fd
    when NativeSockets:
      let item = loop.selector.registration(token)
      if item == nil: continue
    else:
      if not loop.selector.contains(fd): continue
      let item = addr loop.selector.getData(fd)
    if fd == int(loop.wakePipeRead):
      platform.wakePipeDrain(loop.wakePipeRead)
      loop.recordWakeSignal()
      # The readiness event covers every producer that observed the old true
      # state. Publish false before running callbacks so a completion arriving
      # during the drain must emit a fresh byte instead of being stranded when
      # this reactor returns to a blocking select.
      loop.markWakeDrained()
      # Workers drain at most once per turn, before or after selection.
      # Pending work makes the next turn nonblocking without a self-wake.
      if not turn.limited: discard loop.drainPosts(true)
      inc result.wakes
      continue
    if item.registeredAt >= batch: continue
    when KeepOwnedInterest:
      if item.deferredSlot < 0:
        # Mark this read consumed now. Touch the deferred list only
        # if the callback suspends, changes interests or polls recursively.
        assert loop.servicingRead == SocketHandle(-1) and not loop.readRenewed
        loop.servicingRead = SocketHandle(fd)
        item.registeredAt = loop.ioBatch
        if item.callback != nil:
          when NativeSockets: loop.selector.claimGrant(fd)
          loop.invokeRead(fd, batch, item.callback)
          inc result.callbacks
        else:
          loop.parkServicingRead()
        continue
      elif item.deferredSlot > 0:
        # A paused reader can leave bytes in the socket. Level-triggered
        # notifications for it would take a slot from active readers on
        # every pass. Remove at most one stale interest from this batch
        # so a burst of paused readers cannot delay every callback.
        if not removedStale and batch - item.registeredAt >= DeferredBatchLimit:
          loop.unregisterLocal(SocketHandle(fd))
          removedStale = true
        continue
    if item.callback != nil:
      when NativeSockets: loop.selector.claimGrant(fd)
      loop.invokePersistent(fd, batch, item.callback)
      inc result.callbacks

when defined(posix):
  proc firstReady(probes: var openArray[TPollfd]): int {.inline.} =
    # One-based index. Zero means no usable event and -1 an interruption.
    let ready = posix.poll(addr probes[0], Tnfds(probes.len), 0)
    if ready < 0:
      let err = osLastError()
      if err.cint == EINTR: return -1
      raise newException(IOSelectorsException, osErrorMsg(err))
    if ready > 0:
      for i in 0 ..< probes.len:
        let events = probes[i].revents
        if events != 0 and (events and POLLNVAL) == 0: return i + 1

  proc findSibling(loop: EventLoop): int {.noinline.} =
    # A callback may drain a peer without changing its registration.
    # Usually the first peer is still ready. Check it alone, then probe
    # every other eligible peer together if necessary. Neither an empty
    # search nor an interrupted call can change the caller's cursor.
    var probes {.noinit.}: array[MaxIoBatch, TPollfd]
    var indexes {.noinit.}: array[MaxIoBatch, int]
    var checkedFirst = false
    var n = 0
    for i in loop.nextReady ..< loop.nextReady + loop.pendingEvents:
      let token = loop.readyEvents[i]
      let fd = SocketHandle(token.fd)
      when NativeSockets:
        let item = loop.selector.registration(token)
        if item == nil: continue
        let mask = if loop.selector.readInterest(fd): POLLIN else: POLLOUT
      else:
        if not loop.selector.contains(fd): continue
        let item = addr loop.selector.getData(fd)
        # Registration time also rejects a rearm on backends whose
        # readiness keys carry only the descriptor number.
        let mask = if Event.Write in token.events: POLLOUT else: POLLIN
      if item.registeredAt >= loop.ioBatch: continue
      when KeepOwnedInterest:
        if item.deferredSlot > 0: continue
      probes[n] = TPollfd(fd: cint(fd), events: cshort(mask))
      if not checkedFirst:
        checkedFirst = true
        let hit = firstReady(probes.toOpenArray(0, 0))
        if hit < 0: return -1
        if hit > 0:
          loop.pendingEvents -= i - loop.nextReady
          loop.nextReady = i
          return 1
        continue
      indexes[n] = i
      inc n
    if n == 0: return 0
    let hit = firstReady(probes.toOpenArray(0, n - 1))
    if hit <= 0: return hit
    let at = indexes[hit - 1]
    loop.pendingEvents -= at - loop.nextReady
    loop.nextReady = at
    return 1

proc fillReady(loop: EventLoop, timeoutNs: int64, size: int): int {.inline.} =
  # Older tokens must survive both an empty nested poll and EINTR.
  # Ordinary turns select straight into the one worker-owned array.
  template fetch(dest: untyped): int =
    when NativeSockets:
      loop.selector.selectInto(timeoutNs, dest, reportInterrupt = true)
    else:
      loop.selector.selectInto(waitMillis(timeoutNs), dest)
  if unlikely(loop.pendingEvents != 0):
    # Only unmanaged readiness tokens are displaced. Callback ownership
    # stays in the selector until each event is validated for delivery.
    var fresh {.noinit.}: array[MaxIoBatch, IoEvent]
    result = fetch(fresh.toOpenArray(0, size - 1))
    for i in 0 ..< result: loop.readyEvents[i] = fresh[i]
  else:
    # Nim 2.0 cannot lower a sliced ref array as a var openArray.
    # The loop keeps the storage alive through the synchronous wait.
    let storage = addr loop.readyEvents[]
    result = fetch(storage[].toOpenArray(0, size - 1))
  if result > 0:
    inc loop.ioBatch
    loop.pendingEvents = result
    loop.nextReady = 0

proc processIo(loop: EventLoop, timeoutNs: int64, turn: IoTurn): int =
  if loop.pendingEvents == 0 and timeoutNs == 0 and turn.limited and
      loop.userIoHandleCount() == 0 and not loop.wakePending.load(moAcquire):
    return
  if loop.selector.isEmpty and (not NativeSockets or timeoutNs <= 0):
    loop.pendingEvents = 0
    return

  var waitNs = timeoutNs
  if loop.pendingEvents > 0:
    if loop.inDispatch:
      when defined(posix):
        let sibling = loop.findSibling()
        if sibling < 0: return
        if sibling > 0: return loop.dispatchIo(turn, single = true).total
      # No active sibling. Refill only if the selector has new events.
    else:
      let saved = loop.dispatchIo(turn)
      result = saved.total
      if saved.callbacks > 0 or loop.pendingEvents > 0 or
          loop.selector.isEmpty or loop.userIoHandleCount() == 0: return
      # A retired suffix or an internal wake is not productive service.
      # Check once for new work before declaring this turn idle.
      waitNs = 0

  let size = if turn.limited: WorkerIoBatch else: MaxIoBatch
  when NativeSockets:
    let paused = loop.deferredDisarms.len + ord(loop.wakePipeRead != SocketHandle(-1))
    var scanned = 0
    var started: int64
  while true:
    let count = loop.fillReady(waitNs, size)
    if count <= 0: return
    let batch = loop.ioBatch
    let service = loop.dispatchIo(turn)
    result += service.total
    when NativeSockets:
      # An entire fetch can belong to paused readers. Bound additional
      # nonblocking probes by the initial paused count and the turn time.
      if service.callbacks != 0 or loop.pendingEvents > 0 or
          batch != loop.ioBatch or loop.userIoHandleCount() == 0: return
      scanned += count
      if scanned > paused: return
      let now = getMonoTime().ticks
      if started == 0: started = now
      if now - started >= ReactorSliceNs or
          (turn.canFire and loop.timers.len > 0 and loop.timers[0].deadline.ticks <= now): return
      waitNs = 0
    else:
      return

proc processReady(loop: EventLoop, limited = false): int {.noinline.} =
  ## Bound the batch so callbacks that reschedule themselves yield to I/O.
  ## Remove each item before invoking it. A nested runCps can then drain
  ## siblings (including one it is waiting on) without replaying the caller.
  let budget = loop.readyQueue.len
  var started: int64
  for i in 0 ..< budget:
    if loop.readyQueue.len == 0: break
    if limited and budget > SampleEvery and endBatch(i, started): break
    let cb = loop.readyQueue.popFirst()
    if loop.runLoopCallback(cb):
      inc result

proc tickImpl(loop: EventLoop, nonBlocking: static bool,
              ownerReady: proc(): bool {.nimcall, gcsafe.} = nil): bool =
  ## Run one blocking or non-blocking event-loop iteration.
  # The two public entry points know this choice. Keep blocking timeout
  # calculation and external-wait tracking out of the polling worker.
  # A recursive tick must see an ordinary, inactive read registration.
  loop.parkServicingRead()
  let prevRt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
  if loop.ownerRuntime != nil and loop.ownerRuntime != prevRt:
    setCurrentRuntime(loop.ownerRuntime)
  defer:
    # A nested poll can rearm its own read. Its timestamp predates
    # the remaining work of the parent callback.
    loop.rearmStamp = 0
    if loop.ownerRuntime != nil and loop.ownerRuntime != prevRt:
      setCurrentRuntime(prevRt)

  when defined(cpsTrace):
    let tickStart = getMonoTime()

  let worker = loop.mtActive and isSchedulerWorker and loop.isCurrentThreadOwner()
  # Only an explicit drain runs until empty. A manual poll must also
  # reach I/O when a posted callback continually reposts itself.
  var ranPosts = loop.drainPosts(true)

  let hadReady = loop.readyQueue.len > 0
  let readyRan1 = if hadReady: loop.processReady(worker) else: 0
  var firedTimers = loop.processTimersCount(worker)

  var ioEventsThisTick = 0
  var readyRan2 = 0

  # Always poll I/O, even if a callback keeps rescheduling itself.
  # Only an idle tick may block. Both paths finish one ready batch below.
  let busy = ranPosts or hadReady or firedTimers > 0 or loop.readyQueue.len > 0
  var timeoutNs = if nonBlocking or busy: 0'i64 else: -1'i64
  if timeoutNs < 0:
    if loop.pendingEvents == 0: loop.flushDeferredDisarms()
    loop.pruneCancelledTimerRoots()
    if loop.timers.len > 0:
      # Take the clock sample after removing stale registrations. Preserve
      # the remaining fraction of a millisecond all the way to the kernel.
      let remaining = (loop.timers[0].deadline - getMonoTime()).inNanoseconds
      timeoutNs = clamp(remaining, 0'i64, int64(high(int32)) * 1_000_000)

  if not loop.mtActive and timeoutNs != 0:
    if loop.missingWake and (timeoutNs < 0 or timeoutNs > 1_000_000) and
        loop.userIoHandleCount() > 0:
      timeoutNs = 1_000_000
    elif timeoutNs < 0 and loop.wakePipeRead != SocketHandle(-1) and
        loop.userIoHandleCount() == 0:
      # An internal wake alone is not user work on a manual loop.
      timeoutNs = 0

  # Retiring a cancelled timer or interest may release a capture which
  # submits local work. No producer wake accompanies an owner submission.
  if timeoutNs != 0 and (loop.readyQueue.len > 0 or
      (ownerReady != nil and ownerReady())):
    timeoutNs = 0

  if not loop.selector.isEmpty or (NativeSockets and timeoutNs > 0):
    # A non-worker manually driving the primary MT loop is a synchronous
    # selector waiter just like blockOn/runCps. Track only the duration of the
    # blocking poll so cross-thread completions wake it without reintroducing
    # wake-pipe traffic on worker-local HTTP completions.
    let tracksExternalWait = timeoutNs != 0 and loop.ownerRuntime != nil and
      loop.ownerRuntime.flavor == rfMultiThread and not isSchedulerWorker
    if tracksExternalWait:
      runCpsWaitEnter(loop.ownerRuntime)
    when not nonBlocking and NativeSockets and defined(linux):
      var source = -1
      var peers: PeerWait
    try:
      var selectNs = timeoutNs
      when not nonBlocking and NativeSockets and defined(linux):
        if timeoutNs != 0 and loop.peerWait != nil and worker and
            ownerReady != nil and not loop.ownerWaiting and
            not loop.inDispatch and loop.pendingEvents == 0:
          peers = loop.peerWait
          if peers.available() and peers == loop.peerWait:
            source = peers.waitForPeer(loop.selector.borrowSelector(), timeoutNs)
            if source != UseLocalWait: selectNs = 0
      ioEventsThisTick = loop.processIo(selectNs, IoTurn(limited: worker,
        canFire: firedTimers == 0, canPost: not ranPosts, canRun: not hadReady))
    finally:
      if tracksExternalWait:
        runCpsWaitLeave(loop.ownerRuntime)
    if loop.mtActive and (not worker or not ranPosts):
      if loop.drainPosts(true): ranPosts = true
    when not nonBlocking and NativeSockets and defined(linux):
      # A peer wake is a hint. Give the local selector, owner queues and
      # deadlines one final chance before admitting any peer work.
      if source >= 0 and ioEventsThisTick == 0 and not ranPosts and
          loop.pendingEvents == 0 and loop.readyQueue.len == 0 and
          not ownerReady() and peers == loop.peerWait and
          (loop.timers.len == 0 or loop.timers[0].deadline > getMonoTime()):
        try:
          peers.service(source, ownerReady)
        except CatchableError:
          loop.recordCallbackError()
        inc ioEventsThisTick
  else:
    # No remaining interest can use this generation of events.
    loop.pendingEvents = 0
    if timeoutNs > 0: sleep(waitMillis(timeoutNs))

  # A worker takes one batch per queue. Service callbacks queued by I/O
  # here if this queue was empty when the turn began.
  if loop.readyQueue.len > 0 and (not worker or not hadReady):
    readyRan2 = loop.processReady(worker)
  # A pending deadline can expire while sleeping or processing I/O.
  # Fire it before returning to the scheduler.
  # At most one timer batch per turn, even under a timer flood.
  # Socket callbacks may arm an earlier timer, even on an empty heap.
  # Inspect the current root after dispatch, before giving the worker back.
  if firedTimers == 0 and loop.timers.len > 0 and (timeoutNs > 0 or
      (worker and (ioEventsThisTick > 0 or readyRan2 > 0 or ranPosts))) and
      loop.timers[0].deadline <= getMonoTime():
    firedTimers = loop.processTimersCount(worker)
  loop.stats.tickCount += 1
  loop.stats.totalCallbacksRun += int64(readyRan1 + readyRan2)
  loop.stats.totalTimersFired += int64(firedTimers)
  loop.stats.totalIoEvents += int64(ioEventsThisTick)
  result = ranPosts or readyRan1 + readyRan2 + firedTimers + ioEventsThisTick > 0
  when defined(cpsTrace):
    let tickEnd = getMonoTime()
    let durationUs = (tickEnd - tickStart).inMicroseconds
    loop.stats.lastTickDurationUs = durationUs
    if durationUs > loop.stats.maxTickDurationUs:
      loop.stats.maxTickDurationUs = durationUs

proc tick*(loop: EventLoop) {.inline.} =
  ## Run one event-loop iteration, blocking until readiness when idle.
  discard loop.tickImpl(false)

proc poll*(loop: EventLoop): bool {.inline, discardable.} =
  ## Run one non-blocking event-loop iteration and report whether work ran.
  loop.tickImpl(true)

proc hasUserIoWork*(loop: EventLoop): bool {.inline.} =
  ## Return whether a worker loop has work beyond its scheduler wake handle.
  loop.readyQueue.len > 0 or loop.timers.len > 0 or
    loop.userIoHandleCount() > 0 or
    loop.crossThreadQueue.hasPending()

proc pendingTimerCount*(loop: EventLoop): int {.inline.} =
  ## Return the number of timer entries currently retained by the loop.
  loop.timers.len

proc hasWork*(loop: EventLoop): bool =
  ## Return whether the event loop has work ready to run.
  loop.pruneCancelledTimerRoots()
  loop.readyQueue.len > 0 or
  loop.timers.len > 0 or
  (if loop.mtActive: loop.activeHandleCount() else: loop.userIoHandleCount()) > 0 or
  loop.crossThreadQueue.hasPending()

proc runForever*(loop: EventLoop) =
  ## Run forever until it completes or is stopped.
  loop.running = true
  while loop.running and loop.hasWork:
    loop.tick()

proc runForever*() =
  ## Run forever until it completes or is stopped.
  getEventLoop().runForever()

proc stop*(loop: EventLoop) =
  ## Stop eventloop and wake any pending work.
  loop.running = false

proc shutdownGracefully*(loop: EventLoop, drainTimeoutMs: int = 1000) =
  ## Stop accepting new work, drain pending callbacks, then stop.
  ## Processes ready-queue callbacks and fires due timers for up to
  ## drainTimeoutMs, then sets running = false.
  let deadline = getMonoTime() + initDuration(milliseconds = drainTimeoutMs)
  while getMonoTime() < deadline:
    loop.drainCrossThreadQueue()
    let readyRan = loop.processReady()
    let timersFired = loop.processTimersCount()
    if readyRan == 0 and timersFired == 0:
      # Nothing left to drain
      break
  loop.running = false

proc getStats*(loop: EventLoop): LoopStats =
  ## Get the current event loop performance statistics.
  loop.stats

proc resetStats*(loop: EventLoop) =
  ## Reset all event loop performance counters to zero.
  loop.stats = LoopStats()

# ============================================================
# Async primitives for use within CPS procs
# ============================================================

proc currentRuntimeIsMt(): bool {.inline.} =
  let rt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
  rt != nil and rt.flavor == rfMultiThread

proc cpsSleep*(ms: int): CpsVoidFuture =
  ## Sleep for `ms` milliseconds. Returns a void future.
  let fut = newCpsVoidFuture()
  fut.pinFutureRuntime()
  let timerFut = fut
  let loop = getEventLoop()
  let timer = loop.registerTimer(ms, proc() =
    timerFut.complete()
  )
  # A cancelled sleep must not keep runForever alive until its deadline.
  fut.addCallback(proc() = timer.cancel())
  result = fut

type
  WaitTrigger = enum
    wtTimer, wtSignal, wtInputs, wtCancel

  SignalWaitState = ref object
    remaining: Atomic[int]
    registration: Atomic[uint]
    output, signal: CpsVoidFuture
    timer: TimerHandle

# Zero means no listener yet. watchSignal returns zero, the inline
# marker or an aligned node address, never the closed value.
const WaitResolved = 1'u

proc waitCallback(st: SignalWaitState, trigger: WaitTrigger): proc() {.closure.} =
  result = proc() =
    if trigger == wtInputs and st.remaining.fetchSub(1, moAcquireRelease) != 1:
      return
    let handle = st.registration.exchange(WaitResolved, moAcquireRelease)
    if handle == WaitResolved: return
    if trigger != wtTimer: st.timer.cancel()
    if handle != 0:
      let signal = move(st.signal)
      if trigger != wtSignal: signal.withdrawSignal(handle)
    let output = move(st.output)
    if trigger != wtCancel: output.complete()

proc armSignalWait(output: CpsVoidFuture, ms: int, signal: CpsVoidFuture,
                   remaining = 0): SignalWaitState =
  output.pinFutureRuntime()
  # Even a local output may later be promoted and cancelled on another
  # thread. Publish its stop listener on the shared callback stack.
  if signal != nil: signal.ensureShared()
  let st = SignalWaitState(output: output, signal: signal)
  st.remaining.store(remaining, moRelaxed)
  output.addFailureCallback(waitCallback(st, wtCancel))
  st.timer = getEventLoop().registerTimer(ms, waitCallback(st, wtTimer))
  if signal != nil:
    let handle = signal.watchSignal(waitCallback(st, wtSignal))
    # An early resolution leaves ownership with the registering thread.
    var empty = 0'u
    if handle == 0 or not st.registration.compareExchange(
        empty, handle, moAcquireRelease, moAcquire):
      let held = move(st.signal)
      if handle != 0: held.withdrawSignal(handle)
  st

proc sleepOrSignal*(ms: int, signal: CpsVoidFuture): CpsVoidFuture =
  ## Sleep for `ms` unless `signal` completes first.
  if ms <= 0 or (signal != nil and signal.finished):
    return completedVoidFuture()
  if signal == nil: return cpsSleep(ms)
  result = newCpsVoidFuture()
  discard armSignalWait(result, ms, signal)

proc newYieldFuture(): CpsVoidFuture =
  let fut = newCpsVoidFuture()
  let rt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
  let dispatchBorrow = rt.beginDispatcherBorrow()
  if dispatchBorrow.dispatcherBorrowAccepted():
    try:
      if rt.yieldDispatcher != nil:
        fut.pinFutureRuntime()
        let cb = proc() {.closure, gcsafe.} =
          {.cast(gcsafe).}:
            fut.complete()
        rt.yieldDispatcher(cb)
        return fut
    finally:
      rt.endDispatcherBorrow(dispatchBorrow)
  if rt != nil and rt.flavor == rfMultiThread:
    fut.fail(newException(CancellationError,
      "runtime stopped accepting scheduler yields"))
  else:
    let loop = getEventLoop()
    loop.scheduleCallback(proc() =
      fut.complete()
    )
  result = fut

proc bindWorkerStep(loop: EventLoop,
                    step: proc(mayBlock: bool) {.nimcall, gcsafe.}) =
  loop.workerStep = step

proc bindWorkerYield(rt: CpsRuntime) =
  when not defined(cpsSharedFuturesOnly):
    workerYield = if rt == nil: default(YieldBinding) else: yieldBinding(rt)

proc armYield(frame: Continuation, resume: FrameResume): CpsVoidFuture {.nimcall.} =
  when not defined(cpsSharedFuturesOnly):
    let loop {.cursor.} = cast[EventLoop](currentEventLoopPtr)
    if loop != nil and loop.mtActive and loop.isCurrentThreadOwner() and
        loop.ownerRuntime == frame.runtimeOwner:
      loop.queueTurn(frame, resume, true)
      return
  newYieldFuture()

proc awaitYield(): FrameChoice =
  result.arm = armYield
  when not defined(cpsSharedFuturesOnly):
    if isSchedulerWorker and localFutureDefaultEnabled() and currentEventLoopPtr != nil:
      let rt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
      if rt != nil and currentEventLoopRuntimePtr == cast[pointer](rt) and
          workerYield == yieldBinding(rt):
        return
  # Preserve creation time, immediate completion and exceptions from
  # custom dispatchers, including programs with no active worker.
  result.future = newYieldFuture()

proc cpsYield*(): CpsVoidFuture {.frameAwaitVia: awaitYield.} =
  ## Yield to the current scheduler. A direct await on a local worker can
  ## queue its frame. Calling this procedure still returns an ordinary future.
  newYieldFuture()

# ============================================================
# Running CPS procs from sync code
# ============================================================

proc waitShard(loop: EventLoop, rt: CpsRuntime): int {.inline.} =
  # A scheduler worker may be driving the primary loop of another
  # runtime. Only a thread-local binding identifies a shard.
  if isSchedulerWorker and currentEventLoopPtr == cast[pointer](loop) and
      currentEventLoopRuntimePtr == cast[pointer](rt):
    return currentIoShardId
  -1

template driveWait(loop, targetRt, fut, shard: untyped) =
  if shard >= 0 and loop.workerStep != nil and loop.ownerRuntime == targetRt:
    # Only an owner driving its own bound shard can run scheduler jobs.
    # A pending target may require both its reactor and its worker FIFO.
    when NativeSockets and defined(linux):
      let outerWait = loop.ownerWaiting
      loop.ownerWaiting = true
      defer: loop.ownerWaiting = outerWait
    while not fut.finished:
      let busy = loop.poll()
      if not fut.finished:
        loop.workerStep(not busy)
  else:
    const SpinIters = 64
    while not fut.finished:
      loop.tick()
      if not fut.finished and not loop.hasWork:
        var spins = SpinIters
        while spins > 0 and not fut.finished and not loop.hasWork:
          cpuRelax()
          dec spins
        if not fut.finished and not loop.hasWork:
          waitRunCpsSignal(targetRt, fut)

proc blockOn*[T](handle: RuntimeHandle, fut: CpsFuture[T]): T =
  ## Block until the future completes, driving the event loop.
  ## In MT mode, complete()/fail() automatically wakes the reactor
  ## via mtWakeReactor so select() returns promptly.
  let rtHandle =
    if handle.runtime != nil: handle
    else: currentRuntime()
  let targetRt {.cursor.} = rtHandle.runtime
  let futRt {.cursor.} = fut.ownerRuntime
  if futRt == nil:
    fut.bindFutureRuntime(rtHandle)
  elif futRt != targetRt and not fut.tryMigrateTo(rtHandle):
    raise newException(RuntimeAffinityError,
      "future cannot be executed on runtime " & $rtHandle.runtimeId() &
      ": it is pinned to runtime " & $fut.futureRuntime().runtimeId())
  if targetRt != nil and targetRt.flavor == rfMultiThread and
     isSchedulerWorker and fut.isLocalFast():
    fut.ensureShared()
  var guard = enter(rtHandle)
  defer: leave(guard)
  if fut.finished: return fut.read()
  let loop = getEventLoop(rtHandle)
  let shard = waitShard(loop, targetRt)
  withRunCpsWait(targetRt, shard, fut):
    withoutRemoteBorrow:
      driveWait(loop, targetRt, fut, shard)
    result = fut.read()

proc blockOn*(handle: RuntimeHandle, fut: CpsVoidFuture) =
  ## Drive the event loop until the void future finishes. This overload
  ## waits only. Call fut.read() afterwards to propagate errors or cancellation.
  let rtHandle =
    if handle.runtime != nil: handle
    else: currentRuntime()
  let targetRt {.cursor.} = rtHandle.runtime
  let futRt {.cursor.} = fut.ownerRuntime
  if futRt == nil:
    fut.bindFutureRuntime(rtHandle)
  elif futRt != targetRt and not fut.tryMigrateTo(rtHandle):
    raise newException(RuntimeAffinityError,
      "future cannot be executed on runtime " & $rtHandle.runtimeId() &
      ": it is pinned to runtime " & $fut.futureRuntime().runtimeId())
  if targetRt != nil and targetRt.flavor == rfMultiThread and
     isSchedulerWorker and fut.isLocalFast():
    fut.ensureShared()
  var guard = enter(rtHandle)
  defer: leave(guard)
  if fut.finished: return
  let loop = getEventLoop(rtHandle)
  let shard = waitShard(loop, targetRt)
  withRunCpsWait(targetRt, shard, fut):
    withoutRemoteBorrow:
      driveWait(loop, targetRt, fut, shard)

proc runCpsOn*[T](handle: RuntimeHandle, fut: CpsFuture[T]): T {.inline.} =
  ## Run CPS on until it completes or is stopped.
  blockOn(handle, fut)

proc runCpsOn*(handle: RuntimeHandle, fut: CpsVoidFuture) {.inline.} =
  ## Run CPS on until it completes or is stopped.
  blockOn(handle, fut)

template runOn*(handle: RuntimeHandle, expr: untyped): untyped =
  ## Run on until it completes or is stopped.
  block:
    withRuntime(handle):
      runCpsOn(handle, expr)

proc runCps*[T](fut: CpsFuture[T]): T =
  ## Run CPS until it completes or is stopped.
  let h =
    if fut.ownerRuntime != nil: fut.futureRuntime()
    else: currentRuntime()
  blockOn(h, fut)

proc runCps*(fut: CpsVoidFuture) =
  ## Wait for a void future to finish. Use fut.read() afterwards to raise
  ## a terminal error. The typed overload reads the value automatically.
  let h =
    if fut.ownerRuntime != nil: fut.futureRuntime()
    else: currentRuntime()
  blockOn(h, fut)

type
  WaitAllState = ref object
    remaining: Atomic[int]
    result: CpsVoidFuture

type PendingInputs[F] = object
  first: F
  rest: seq[F]

proc pendingInputs[F](futures: openArray[F], first: F = default(F)): PendingInputs[F] =
  # Take a snapshot before registering any callback. Inline delivery
  # can modify the caller's array. The common zero- and one-input cases
  # need no sequence storage, including the varargs overloads.
  if first != nil and not first.finished:
    result.first = first
  for i in 0 ..< futures.len:
    let fut {.cursor.} = futures[i]
    if fut != nil and not fut.finished:
      if result.first == nil:
        result.first = fut
      else:
        if result.rest.len == 0:
          result.rest = newSeqOfCap[F](futures.len - i)
        result.rest.add(fut)

proc onLastInput(resultFut: CpsVoidFuture): proc() {.closure.} =
  result = proc() = resultFut.complete()

proc attachInputs[F](pending: PendingInputs[F], cb: sink IoCallback) =
  # Every outstanding listener needs its own reference. The final
  # registration takes the original, even if delivery happens inline.
  if pending.rest.len == 0:
    pending.first.addCallback(move(cb))
  else:
    pending.first.addCallback(cb)
    for i in 0 ..< pending.rest.high:
      pending.rest[i].addCallback(cb)
    pending.rest[^1].addCallback(move(cb))

proc waitAllImpl[F](pending: sink PendingInputs[F]): CpsVoidFuture =
  ## Shared implementation for typed/void waitAll openArray overloads.
  if pending.first == nil:
    return completedVoidFuture()

  let resultFut = newCpsVoidFuture()
  resultFut.pinFutureRuntime()
  if pending.rest.len == 0:
    pending.first.addCallback(onLastInput(resultFut))
    return resultFut
  let state = WaitAllState(result: resultFut)
  state.remaining.store(pending.rest.len + 1, moRelaxed)

  proc makeCallback(st: WaitAllState): proc() {.closure.} =
    result = proc() =
      let prev = st.remaining.fetchSub(1, moAcquireRelease)
      if prev == 1:
        let rf = move(st.result)
        if rf != nil:
          rf.complete()

  pending.attachInputs(makeCallback(state))
  result = resultFut

proc waitAllOrSignalImpl[F](futures: openArray[F], timeoutMs: int,
                            signal: CpsVoidFuture): CpsVoidFuture =
  ## Complete when all non-nil futures complete, or timeout elapses, or
  ## optional stop signal completes.
  if signal != nil and signal.finished:
    return completedVoidFuture()

  let pending = pendingInputs(futures)
  if pending.first == nil:
    return completedVoidFuture()

  result = newCpsVoidFuture()
  let state = armSignalWait(result, max(timeoutMs, 0), signal, pending.rest.len + 1)
  pending.attachInputs(waitCallback(state, wtInputs))

proc waitAll*[T](futures: openArray[CpsFuture[T]]): CpsVoidFuture =
  ## Returns a void future that completes when all non-nil typed futures complete.
  waitAllImpl(pendingInputs(futures))

proc waitAll*(futures: openArray[CpsVoidFuture]): CpsVoidFuture =
  ## Returns a future that completes when all non-nil void futures complete.
  waitAllImpl(pendingInputs(futures))

proc waitAllOrTimeout*[T](futures: openArray[CpsFuture[T]],
                          timeoutMs: int): CpsVoidFuture {.inline.} =
  ## Complete when all typed futures complete or timeout elapses.
  waitAllOrSignalImpl(futures, timeoutMs, nil)

proc waitAllOrTimeout*(futures: openArray[CpsVoidFuture],
                       timeoutMs: int): CpsVoidFuture {.inline.} =
  ## Complete when all void futures complete or timeout elapses.
  waitAllOrSignalImpl(futures, timeoutMs, nil)

proc waitAllOrSignal*[T](futures: openArray[CpsFuture[T]],
                         timeoutMs: int,
                         signal: CpsVoidFuture): CpsVoidFuture {.inline.} =
  ## Complete when all typed futures complete, timeout elapses, or signal fires.
  waitAllOrSignalImpl(futures, timeoutMs, signal)

proc waitAllOrSignal*(futures: openArray[CpsVoidFuture],
                      timeoutMs: int,
                      signal: CpsVoidFuture): CpsVoidFuture {.inline.} =
  ## Complete when all void futures complete, timeout elapses, or signal fires.
  waitAllOrSignalImpl(futures, timeoutMs, signal)

proc waitAll*(): CpsVoidFuture {.inline.} =
  ## Varargs convenience overload for zero futures.
  completedVoidFuture()

proc waitAll*[T](first: CpsFuture[T], rest: varargs[CpsFuture[T]]): CpsVoidFuture {.inline.} =
  ## Varargs convenience overload for typed futures.
  waitAllImpl(pendingInputs(rest, first))

proc waitAll*(first: CpsVoidFuture, rest: varargs[CpsVoidFuture]): CpsVoidFuture {.inline.} =
  ## Varargs convenience overload for void futures.
  waitAllImpl(pendingInputs(rest, first))

# ============================================================
# Tasks - concurrent units of work
# ============================================================

type
  Task*[T] = ref object
    ## A spawned concurrent task that produces a value of type T.
    ## Can be awaited to retrieve the result, or left to run
    ## on the cooperative scheduler if the result isn't needed.
    future*: CpsFuture[T]
    name*: string  ## Optional human-readable name for debugging/tracing

  VoidTask* = ref object
    ## A spawned concurrent task that produces no value.
    future*: CpsVoidFuture
    name*: string  ## Optional human-readable name for debugging/tracing

# Task[T] - future-compatible interface so `await task` works
## Return whether the task's future has completed.
proc finished*[T](t: Task[T]): bool {.inline.} = t.future.finished
## Return the completed task value or raise its terminal error.
proc read*[T](t: Task[T]): T {.inline.} = t.future.read()
proc addCallback*[T](t: Task[T], cb: proc() {.closure.}) {.inline.} =
  ## Register a callback to run when the task completes.
  t.future.addCallback(cb)
## Return whether the operation completed with an error.
proc hasError*[T](t: Task[T]): bool {.inline.} = t.future.hasError()
## Return the error that failed the task.
proc getError*[T](t: Task[T]): ref CatchableError {.inline.} = t.future.getError()

# VoidTask - future-compatible interface
## Return whether the task's future has completed.
proc finished*(t: VoidTask): bool {.inline.} = t.future.finished
proc addCallback*(t: VoidTask, cb: proc() {.closure.}) {.inline.} =
  ## Register a callback to run when the task completes.
  t.future.addCallback(cb)
## Return whether the operation completed with an error.
proc hasError*(t: VoidTask): bool {.inline.} = t.future.hasError()
## Return the error that failed the task.
proc getError*(t: VoidTask): ref CatchableError {.inline.} = t.future.getError()

# Task/VoidTask cancellation
## Cancel eventloop and notify its waiters.
proc cancel*[T](t: Task[T]) {.inline.} = t.future.cancel()
## Cancel eventloop and notify its waiters.
proc cancel*(t: VoidTask) {.inline.} = t.future.cancel()
## Return whether the operation was cancelled.
proc isCancelled*[T](t: Task[T]): bool {.inline.} = t.future.isCancelled()
## Return whether the operation was cancelled.
proc isCancelled*(t: VoidTask): bool {.inline.} = t.future.isCancelled()
proc tryMigrateTo*[T](t: Task[T], handle: RuntimeHandle): bool {.inline.} =
  ## Attempt to move the future to another runtime without blocking.
  t.future.tryMigrateTo(handle)
proc tryMigrateTo*(t: VoidTask, handle: RuntimeHandle): bool {.inline.} =
  ## Attempt to move the future to another runtime without blocking.
  t.future.tryMigrateTo(handle)
proc migrateTo*[T](t: Task[T], handle: RuntimeHandle) {.inline.} =
  ## Move the future to another runtime.
  t.future.migrateTo(handle)
proc migrateTo*(t: VoidTask, handle: RuntimeHandle) {.inline.} =
  ## Move the future to another runtime.
  t.future.migrateTo(handle)

proc spawnOn*[T](handle: RuntimeHandle, fut: CpsFuture[T], name: string = ""): Task[T] =
  ## Spawn a CPS proc as a concurrent task.
  ## The task runs cooperatively on the event loop.
  ## Can be awaited later to retrieve the result.
  ## Optionally provide a name for debugging/tracing.
  let target =
    if handle.runtime != nil: handle
    else: currentRuntime()
  let futRt {.cursor.} = fut.ownerRuntime
  if futRt == nil:
    fut.bindFutureRuntime(target)
  elif futRt != target.runtime and not fut.tryMigrateTo(target):
    raise newException(RuntimeAffinityError,
      "task cannot move to runtime " & $target.runtimeId() &
      ": future is runtime-pinned")
  result = Task[T](future: fut, name: name)

proc spawnOn*(handle: RuntimeHandle, fut: CpsVoidFuture, name: string = ""): VoidTask =
  ## Spawn a void CPS proc as a concurrent task.
  ## Optionally provide a name for debugging/tracing.
  let target =
    if handle.runtime != nil: handle
    else: currentRuntime()
  let futRt {.cursor.} = fut.ownerRuntime
  if futRt == nil:
    fut.bindFutureRuntime(target)
  elif futRt != target.runtime and not fut.tryMigrateTo(target):
    raise newException(RuntimeAffinityError,
      "task cannot move to runtime " & $target.runtimeId() &
      ": future is runtime-pinned")
  result = VoidTask(future: fut, name: name)

proc spawn*[T](fut: CpsFuture[T], name: string = ""): Task[T] =
  ## Schedule eventloop for asynchronous execution.
  spawnOn(currentRuntime(), fut, name)

proc spawn*(fut: CpsVoidFuture, name: string = ""): VoidTask =
  ## Schedule eventloop for asynchronous execution.
  spawnOn(currentRuntime(), fut, name)

proc allTasks*[T](tasks: openArray[Task[T]]): CpsFuture[seq[T]] =
  ## Returns a future that completes with all task results once every task finishes.
  ## If any task fails, the returned future fails with that error.
  ## Thread-safe: uses atomic counter in MT mode.
  let count = tasks.len
  if count == 0:
    return completedFutureOwned(newSeq[T]())
  let fut = newCpsFuture[seq[T]]()
  var results = newSeq[T](count)
  if currentRuntimeIsMt():
    let counter = newAtomicCounter(count)
    proc makeCallback(taskFut: CpsFuture[T], idx: int): proc() {.closure.} =
      result = proc() =
        if taskFut.hasError():
          if not counter.failed.exchange(true, moAcquireRelease):
            fut.fail(taskFut.getError())
        else:
          results[idx] = taskFut.read()
        let prev = counter.value.fetchSub(1, moAcquireRelease)
        if prev == 1:
          let failedAny = counter.failed.load(moAcquire)
          freeAtomicCounter(counter)
          if not failedAny:
            # Only the last callback can publish. Its acquire observes
            # every slot write, and no earlier callback touches them again.
            fut.completeOwned(move(results))
    for i in 0 ..< count:
      let taskFut = tasks[i].future
      taskFut.addCallback(makeCallback(taskFut, i))
  else:
    var remaining = count
    proc makeCallback(taskFut: CpsFuture[T], idx: int): proc() {.closure.} =
      result = proc() =
        if taskFut.hasError():
          if not fut.finished:
            fut.fail(taskFut.getError())
        else:
          results[idx] = taskFut.read()
          dec remaining
          if remaining == 0:
            fut.completeOwned(move(results))
    for i in 0 ..< count:
      let taskFut = tasks[i].future
      taskFut.addCallback(makeCallback(taskFut, i))
  result = fut

proc allTasks*(tasks: openArray[VoidTask]): CpsVoidFuture =
  ## Returns a future that completes when all void tasks finish.
  ## Thread-safe: uses atomic counter in MT mode.
  let count = tasks.len
  if count == 0:
    return completedVoidFuture()
  let fut = newCpsVoidFuture()
  if currentRuntimeIsMt():
    let counter = newAtomicCounter(count)
    proc makeCallback(taskFut: CpsVoidFuture): proc() {.closure.} =
      result = proc() =
        if taskFut.hasError():
          if not counter.failed.exchange(true, moAcquireRelease):
            fut.fail(taskFut.getError())
        let prev = counter.value.fetchSub(1, moAcquireRelease)
        if prev == 1:
          let failedAny = counter.failed.load(moAcquire)
          freeAtomicCounter(counter)
          if not failedAny:
            fut.complete()
    for i in 0 ..< count:
      let taskFut = tasks[i].future
      taskFut.addCallback(makeCallback(taskFut))
  else:
    var remaining = count
    proc makeCallback(taskFut: CpsVoidFuture): proc() {.closure.} =
      result = proc() =
        if taskFut.hasError():
          if not fut.finished:
            fut.fail(taskFut.getError())
        else:
          dec remaining
          if remaining == 0:
            fut.complete()
    for i in 0 ..< count:
      let taskFut = tasks[i].future
      taskFut.addCallback(makeCallback(taskFut))
  result = fut

proc runCps*[T](t: Task[T]): T =
  ## Block until a task completes, driving the event loop.
  runCps(t.future)

proc runCps*(t: VoidTask) =
  ## Block until a void task completes, driving the event loop.
  runCps(t.future)

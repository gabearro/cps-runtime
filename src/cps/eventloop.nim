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
  withRunCpsWait, watchSignal, withdrawSignal, deliverWorkerCompletion
import ./private/mpsc_queue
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
# Use the platform's socket readiness API. Honor alternative selectors.
const nimIoselector {.strdefine.} = ""
const NativeSockets =
  (defined(linux) and not defined(android) and nimIoselector in ["", "epoll"]) or
  (defined(macosx) and nimIoselector in ["", "kqueue"])
when NativeSockets:
  import ./private/socket_selector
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

  TimerState = ref object
    cancelled: Atomic[bool]

  TimerHandle* = object
    ## Handle for a scheduled timer. Call cancel() to suppress callback.
    state: TimerState

  # Heap entries move within this reactor. Only the cancellation state
  # needs a stable address shared with the holder of a TimerHandle.
  TimerEntry = object
    deadline: MonoTime
    callback: proc() {.closure.}
    state: TimerState

  IoCallback = proc() {.closure.}
  IoRegistrationErrorHandler* = proc(message: string) {.closure.}
    ## Runs on the reactor if installing a readiness callback failed.
  IoRegistration = object
    callback: IoCallback
    registeredAt: uint64  # most recent arm or owner disarm
    when KeepOwnedInterest:
      deferredSlot: int  # 1-based position in deferredDisarms, zero if armed

  OwnedSelector = object
    value: IoSelector[IoRegistration]
    wakeRead, wakeWrite: SocketHandle
    ownsWake: bool

  TurnSlot = proc(loop: EventLoop, frame: Continuation, resume: FrameResume) {.closure.}

  PostedCallback = object
    task: OwnedClosureTask
    sourceWorker: int
    returnRoute: ClosureReturnRoute

  # CpsRuntime holds its loop as a RootRef and can release the last
  # reference through that field. Keep the dynamic destructor available.
  EventLoop* {.cpsMtLoopAcyclic.} = ref object of RootObj
    selectorOwner: OwnedSelector
    timers: seq[TimerEntry]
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
      deferredDisarms: seq[SocketHandle]
    ioBatch: uint64
    rearmStamp: int64
    # The worker may yield to a queued task part way through a batch.
    # This storage belongs to the loop and never retains a callback.
    readyEvents: array[WorkerIoBatch, IoEvent]
    pendingEvents: int
    stats*: LoopStats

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

proc timerLess(a, b: TimerEntry): bool {.inline.} =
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

proc newTimerState(): TimerState {.inline.} =
  new(result)
  result.cancelled.store(false, moRelaxed)

proc cancel*(h: TimerHandle) {.inline.} =
  ## Cancel a timer callback if it has not fired yet.
  ## Marks the timer as cancelled. Callback release is performed on the
  ## event-loop thread when the entry is pruned from the timer heap.
  if h.state != nil:
    h.state.cancelled.store(true, moRelease)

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
  result.wakePipeRead = SocketHandle(-1)
  result.wakePipeWrite = SocketHandle(-1)
  result.mtActive = false
  # A shared task can be cancelled from another thread even on a
  # manually driven loop. Keep the inbox usable before a wake pipe exists.
  initMpscQueue(result.crossThreadQueue)

proc siftTimerDown(loop: EventLoop, start: int) {.inline.} =
  var i = start
  while true:
    let left = (i shl 1) + 1
    if left >= loop.timers.len:
      break
    let right = left + 1
    var smallest = left
    if right < loop.timers.len and timerLess(loop.timers[right], loop.timers[left]):
      smallest = right
    if timerLess(loop.timers[smallest], loop.timers[i]):
      swap(loop.timers[i], loop.timers[smallest])
      i = smallest
    else:
      break

proc compactTimers(loop: EventLoop) =
  loop.timerRemovalsBeforeScan = 0
  var write = 0
  for read in 0 ..< loop.timers.len:
    let state {.cursor.} = loop.timers[read].state
    if state != nil and state.cancelled.load(moAcquire):
      loop.timers[read].callback = nil
      loop.timers[read].state = nil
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

proc timerHeapPush(loop: EventLoop, entry: sink TimerEntry) {.inline.} =
  loop.timers.add(entry)
  var i = loop.timers.len - 1
  while i > 0:
    let p = (i - 1) shr 1
    if timerLess(loop.timers[i], loop.timers[p]):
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
    let state {.cursor.} = loop.timers[keep - 1].state
    if state == nil or not state.cancelled.load(moAcquire): break
    dec keep
  if keep < loop.timers.len:
    let removed = loop.timers.len - keep
    loop.timerRemovalsBeforeScan = max(0, loop.timerRemovalsBeforeScan - removed)
    loop.timers.setLen(keep)

proc pruneCancelledTimerRoots(loop: EventLoop) =
  while loop.timers.len > 0:
    let state {.cursor.} = loop.timers[0].state
    if state == nil or not state.cancelled.load(moAcquire): break

    # Replacing a group of deadlines can cancel the first several levels
    # of the heap. Only rebuild if roughly one entry in eight can go.
    let limit = loop.timers.len div 8
    if limit >= 4 and loop.timerRemovalsBeforeScan == 0:
      var offset = 1
      while offset < limit:
        let next {.cursor.} = loop.timers[offset].state
        if next == nil or not next.cancelled.load(moAcquire): break
        inc offset
      if offset == limit:
        loop.compactTimers()
        continue
      # Don't recheck the same prefix until at least as many entries
      # have been removed. Skip a few checks for isolated cancellations.
      loop.timerRemovalsBeforeScan = max(4, offset)

    # Dropping the removed entry releases the state and callback on
    # this reactor, after the remaining entries are back in heap order.
    discard loop.timerHeapPop()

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

proc processTimersCount(loop: EventLoop, limited = false): int =
  ## Process due timers, returning the number of timers that fired.
  when defined(debugTimers):
    echo "[timer] process len=", loop.timers.len
  if loop.timers.len == 0: return
  loop.trimCancelledTimerTail()
  loop.pruneCancelledTimerRoots()
  let now = getMonoTime()
  var started = now.ticks
  while loop.timers.len > 0:
    # Check deadline directly to avoid copying the entry
    if loop.timers[0].deadline > now:
      break
    if limited and result > 0 and endBatch(result, started): break
    let fired = loop.timerHeapPop()
    # Cancellation may have arrived after pruning, before the pop.
    if fired.state == nil or not fired.state.cancelled.load(moAcquire):
      if loop.runLoopCallback(fired.callback):
        inc result
    loop.pruneCancelledTimerRoots()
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

proc postTimer(loop: EventLoop, deadline: MonoTime, timerState: TimerState,
               cb: sink proc() {.closure.}) =
  # Local registration needs no closure for posting to another reactor.
  var pending = move(cb)
  loop.postToEventLoop(proc() {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      let entry = TimerEntry(deadline: deadline, callback: move(pending), state: timerState)
      loop.timerHeapPush(entry)
      when defined(debugTimers):
        echo "[timer] queued(mt) len=", loop.timers.len
  )

proc registerTimerAt*(loop: EventLoop, deadline: MonoTime,
                      cb: sink proc() {.closure.}): TimerHandle {.discardable.} =
  ## Register a one-shot timer at an absolute monotonic deadline.
  let timerState = newTimerState()
  # Construct the handle before posting. The worker must not retain or
  # access the closure environment after transferring it to the reactor.
  result = TimerHandle(state: timerState)
  if loop.shouldProxyToReactor():
    loop.postTimer(deadline, timerState, move(cb))
  else:
    let entry = TimerEntry(deadline: deadline, callback: move(cb), state: timerState)
    loop.timerHeapPush(entry)
    when defined(debugTimers):
      echo "[timer] queued len=", loop.timers.len

proc replaceTimerAt*(loop: EventLoop, handle: var TimerHandle, deadline: MonoTime,
                     cb: sink proc() {.closure.}) =
  ## Replace a timer owned by this caller. Any copy of the previous
  ## handle stays cancelled, even if its old deadline is still queued.
  handle.cancel()
  when declared(isUniqueRef):
    # The heap, any posted registration or a retained handle would keep
    # another reference. Only an unobserved, retired state can be reset.
    if handle.state != nil and loop.isCurrentThreadOwner() and isUniqueRef(handle.state):
      handle.state.cancelled.store(false, moRelaxed)
      loop.timerHeapPush(TimerEntry(deadline: deadline, callback: move(cb), state: handle.state))
      return
  handle = loop.registerTimerAt(deadline, move(cb))

proc registerTimer*(loop: EventLoop, delayMs: int,
                    cb: sink proc() {.closure.}): TimerHandle {.discardable.} =
  ## Register a one-shot timer with the event loop.
  let deadline = getMonoTime() + initDuration(milliseconds = delayMs)
  loop.registerTimerAt(deadline, move(cb))

when KeepOwnedInterest:
  proc forgetDisarm(loop: EventLoop, item: var IoRegistration) {.inline.} =
    # Swap the final descriptor into the released slot and repair its index.
    # A burst of N callbacks and rearms requires O(N) total work.
    let slot = item.deferredSlot
    if slot == 0: return
    item.deferredSlot = 0
    let last = loop.deferredDisarms.pop()
    if slot <= loop.deferredDisarms.len:
      loop.deferredDisarms[slot - 1] = last
      loop.selector.getData(last).deferredSlot = slot

proc unregisterLocal(loop: EventLoop, fd: SocketHandle) =
  if loop.selector.contains(fd):
    when KeepOwnedInterest:
      loop.forgetDisarm(loop.selector.getData(fd))
    try:
      loop.selector.unregister(fd)
    except Exception:
      discard

proc registerHandleSafe(loop: EventLoop, fd: SocketHandle, events: set[Event],
                        cb: IoCallback): ref CatchableError =
  # A close can remove kernel interest without clearing the selector's
  # data. Only disarmOwned guarantees that the number still denotes the
  # same socket. In every other case issue a fresh registration.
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
        if item.deferredSlot != 0:
          loop.forgetDisarm(item[])
          item.callback = cb
          item.registeredAt = loop.ioBatch
          loop.selector.updateHandle(fd, events)
          return
      loop.unregisterLocal(fd)
    loop.selector.registerHandle(fd, events, IoRegistration(callback: cb, registeredAt: loop.ioBatch))
  except CatchableError:
    loop.unregisterLocal(fd)
    try:
      loop.selector.registerHandle(fd, events, IoRegistration(callback: cb, registeredAt: loop.ioBatch))
    except CatchableError as err:
      # No callback was installed. A socket operation must resolve now,
      # even when this registration was posted from another thread.
      return err

proc postIoRegistration(loop: EventLoop, fd: SocketHandle,
                        events: set[Event], cb: sink IoCallback,
                        onError: sink IoRegistrationErrorHandler) =
  # Transfer the callback to the reactor before copying it. The selector
  # is level-triggered, including for bytes that arrived before registration.
  # A separate ready-queue copy could outlive replacement or unregister.
  var pending = move(cb)
  var failure = move(onError)
  loop.postToEventLoop(proc() {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      let installed = move(pending)
      let err = registerHandleSafe(loop, fd, events, installed)
      if err != nil and failure != nil: failure(err.msg)
  )

proc armReadWatch*(loop: EventLoop, fd: SocketHandle, cb: proc() {.closure.}) =
  ## Install a read on its reactor. Raises on failure. Handle it
  ## before publishing the waiter. Off-reactor callers use registerRead.
  assert not loop.shouldProxyToReactor()
  when NativeSockets:
    # An inline reader usually rearms the very descriptor it just
    # consumed. The deferred list owns a live, inactive registration
    # until rearm, unregister or a blocking wait removes its entry.
    let i = loop.deferredDisarms.high
    if i >= 0 and loop.deferredDisarms[i] == fd and loop.selector.readInterest(fd):
      let item = addr loop.selector.getData(fd)
      assert item.deferredSlot == i + 1
      loop.deferredDisarms.setLen(i)
      item.deferredSlot = 0
      item.registeredAt = loop.ioBatch
      if item.callback != cb: item.callback = cb
      return
  let err = registerHandleSafe(loop, fd, {Event.Read}, cb)
  if err != nil: raise err

proc rearmReadWatch*(loop: EventLoop, fd: SocketHandle, cb: proc() {.closure.},
                     started: MonoTime) {.inline.} =
  ## The final action of a synchronous read callback has already taken
  ## a clock sample for the new deadline. Charge that turn immediately.
  loop.armReadWatch(fd, cb)
  loop.rearmStamp = started.ticks

proc registerOwnedRead*(loop: EventLoop, fd: SocketHandle,
                        cb: sink proc() {.closure.}) {.inline.} =
  ## Install a one-shot read on the owning reactor.
  loop.armReadWatch(fd, cb)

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
    let err = registerHandleSafe(loop, fd, {Event.Write}, cb)
    if err != nil and onError != nil: onError(err.msg)

proc registerWrite*(loop: EventLoop, fd: SocketHandle, cb: sink proc() {.closure.}) =
  ## Register a one-shot socket-write callback.
  loop.registerWrite(fd, move(cb), nil)

proc registerWrite*(loop: EventLoop, fd: int, cb: sink proc() {.closure.}) =
  ## Register a one-shot socket-write callback.
  registerWrite(loop, SocketHandle(fd), move(cb))

proc postUnregister(loop: EventLoop, fd: SocketHandle) =
  # Keep the posted closure off the owner-thread close and disarm paths.
  loop.postToEventLoop(proc() {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      loop.unregisterLocal(fd)
  )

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
  when KeepOwnedInterest:
    if loop.selector.contains(fd):
      let item = addr loop.selector.getData(fd)
      if item.deferredSlot == 0:
        loop.deferredDisarms.add(fd)
        item.deferredSlot = loop.deferredDisarms.len
        item.registeredAt = loop.ioBatch
        when not keep: item.callback = nil
  else:
    loop.unregister(fd)

proc disarmReadWatch*(loop: EventLoop, fd: SocketHandle) {.inline.} =
  ## Mark a reusable watch inactive while still owning its callback.
  ## No callback can run again before an explicit rearm.
  loop.pauseInterest(fd, true)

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
  loop.postToEventLoop(proc() {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      loop.readyQueue.addLast(move(pending))
  )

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
  proc newTurnSlot(): TurnSlot =
    # A slot is either idle on the reactor or held by exactly one queued
    # callback. The idle slot retains neither a frame nor the reactor.
    var waiter: Continuation
    var continuation: FrameResume
    proc arm(loop: EventLoop, frame: Continuation, resume: FrameResume)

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

    proc arm(loop: EventLoop, frame: Continuation, resume: FrameResume) =
      waiter = frame
      continuation = resume
      loop.scheduleCallback(dispatch)
    arm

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
      var turn = move(loop.freeTurn)
      if turn == nil: turn = newTurnSlot()
      turn(loop, frame, resume)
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
      if rt != nil and rt.closureReleaseDispatcher != nil:
        discard rt.closureReleaseDispatcher(posted.sourceWorker, posted.task)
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

proc drainQueuedPosts(loop: EventLoop, limited: bool): bool =
  # Report work even when the last callback emptied the queue. It may
  # have scheduled an owner-local task with no separate wake signal.
  # Explicit drains and shutdown retain their full-drain behavior.
  var drained, consumed: int
  var started: int64
  while true:
    if limited and consumed > 0 and endBatch(consumed, started):
      return true
    let node = dequeue(loop.crossThreadQueue)
    if node == nil:
      if loop.crossThreadQueue.hasPending():
        # A producer may be descheduled between swapping the tail and
        # publishing the next link. Check other sources before retrying.
        if limited: return true
        cpuRelax()
        continue
      break
    if limited and consumed == 0: started = getMonoTime().ticks
    inc consumed
    var posted = takePayload(node)
    freeNode(node)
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
  loop.crossThreadQueue.hasPending() and
    loop.drainQueuedPosts(limited)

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
    result -= loop.deferredDisarms.len

proc userIoHandleCount*(loop: EventLoop): int {.inline.} =
  ## Return active registrations excluding the runtime's wake descriptor.
  let controlHandles = if loop.wakePipeRead == SocketHandle(-1): 0 else: 1
  max(0, loop.activeHandleCount() - controlHandles)

func waitMillis(ns: int64): int {.inline.} =
  if ns <= 0: int(ns)
  else: int(1 + (ns - 1) div 1_000_000)

proc processIo(loop: EventLoop, timeoutNs: int64, limited, canFire, canPost, canRun: bool): int {.warning[ProveInit]: off.} =
  ## Process I/O events, returning the number of events processed.
  ## Suppress a known ioselectors_kqueue `ProveInit` false-positive from
  ## `getData` template instantiation (tracked upstream in Nim stdlib).
  # A non-blocking poll is often interleaved with the continuation that rearms
  # a one-shot descriptor. Allow rearming without a DEL+ADD kernel round
  # trip, but remove every deferred interest before blocking. Otherwise
  # a still-ready descriptor could wake us repeatedly with no callback.
  if loop.pendingEvents == 0 and timeoutNs == 0:
    if limited and loop.userIoHandleCount() == 0 and not loop.wakePending.load(moAcquire):
      # A worker running only ready work and timers has no user descriptor
      # to sample. Posts are drained around this poll and the next blocking
      # wait still observes the wake pipe, including a concurrent signal.
      return 0
  if loop.selector.isEmpty and (not NativeSockets or timeoutNs <= 0):
    when defined(debugMtIo):
      debugEcho "[MT-IO] processIo: selector is empty"
    return 0
  when defined(debugMtIo):
    debugEcho "[MT-IO] processIo: calling select(", timeoutNs, ") count=", loop.selector.count
  # A callback may drive the same reactor recursively. Each select needs
  # its own batch so the inner poll cannot overwrite the outer events.
  # selectInto initializes every returned descriptor. No other slot is read.
  const MaxIoBatch = 64
  var ioEvents {.noinit.}: array[MaxIoBatch, IoEvent]
  var eventCount = loop.pendingEvents
  if eventCount > 0:
    # Continue the previous batch before polling again. Keep the kernel
    # events, never a registration or borrowed callback.
    # Take the whole suffix first so a nested poll owns a separate batch.
    for i in 0 ..< eventCount: ioEvents[i] = loop.readyEvents[i]
    loop.pendingEvents = 0
  else:
    let size = if limited: WorkerIoBatch else: MaxIoBatch
    let wait = when NativeSockets: timeoutNs else: waitMillis(timeoutNs)
    eventCount = loop.selector.selectInto(wait, ioEvents.toOpenArray(0, size - 1))
    when defined(debugMtIo):
      if eventCount > 0:
        for i in 0 ..< eventCount:
          let ev = ioEvents[i]
          debugEcho "[MT-IO] processIo: event fd=", ev.fd
    if eventCount > 0: inc loop.ioBatch
  if eventCount == 0: return
  # The blocking wait itself consumes no callback budget.
  var started: int64
  # A callback may replace a registration, reuse a descriptor or enter
  # another poll. Deliver only to waits that predate this ready batch.
  let batch = loop.ioBatch
  when KeepOwnedInterest:
    var removedStale = false
  for i in 0 ..< eventCount:
    var endTurn = false
    if limited and eventCount > 1:
      let stamp = loop.rearmStamp
      loop.rearmStamp = 0
      if i > 0 and (stamp != 0 or (canFire and loop.timers.len > 0)):
        # Reuse a freshly sampled deadline only in this invocation. Every
        # other callback may also have made a timer due during its turn.
        let now = if stamp != 0: stamp else: getMonoTime().ticks
        endTurn = now - started >= ReactorSliceNs or
          (canFire and loop.timers.len > 0 and loop.timers[0].deadline.ticks <= now)
      else:
        endTurn = endBatch(i, started)
      # A worker grants each queue one batch per tick. Yield promptly
      # only to work that this tick can actually take.
      if not endTurn and i > 0:
        endTurn = (canRun and loop.readyQueue.len > 0) or
          (canPost and loop.crossThreadQueue.canDequeue())
    if endTurn:
      # Preserve an outer suffix only while its generation is current.
      # A nested poll may already own the saved events. Still-ready
      # descriptors reappear on the next level-triggered poll.
      if batch == loop.ioBatch:
        loop.pendingEvents = eventCount - i
        for j in i ..< eventCount: loop.readyEvents[j - i] = ioEvents[j]
      break
    let fd = ioEvents[i].fd
    # A previous callback may have replaced this wait or closed the fd.
    when NativeSockets:
      let item = loop.selector.registration(ioEvents[i])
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
      if not limited: discard loop.drainPosts(false)
      inc result
      continue
    if item.registeredAt >= batch: continue
    when KeepOwnedInterest:
      if item.deferredSlot != 0:
        # A paused reader can leave bytes in the socket. Level-triggered
        # notifications for it would take a slot from active readers on
        # every pass. Remove at most one stale interest from this batch
        # so a burst of paused readers cannot delay every callback.
        if not removedStale and batch - item.registeredAt >= DeferredBatchLimit:
          loop.unregisterLocal(SocketHandle(fd))
          removedStale = true
        continue
    let cb = item.callback
    if cb != nil:
      try:
        cb()
      except CatchableError:
        loop.recordCallbackError()
        # A failing callback may already have armed another operation.
        if loop.selector.contains(fd) and
            loop.selector.getData(fd).registeredAt < batch:
          loop.unregisterLocal(SocketHandle(fd))
      inc result

proc processReady(loop: EventLoop, limited = false): int =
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

proc tickImpl(loop: EventLoop, nonBlocking: bool): bool =
  ## Run one blocking or non-blocking event-loop iteration.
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
  var ranPosts = loop.drainPosts(worker)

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

  if not loop.selector.isEmpty or (NativeSockets and timeoutNs > 0):
    # A non-worker manually driving the primary MT loop is a synchronous
    # selector waiter just like blockOn/runCps. Track only the duration of the
    # blocking poll so cross-thread completions wake it without reintroducing
    # wake-pipe traffic on worker-local HTTP completions.
    let tracksExternalWait = timeoutNs != 0 and loop.ownerRuntime != nil and
      loop.ownerRuntime.flavor == rfMultiThread and not isSchedulerWorker
    if tracksExternalWait:
      runCpsWaitEnter(loop.ownerRuntime)
    try:
      ioEventsThisTick = loop.processIo(timeoutNs, worker, firedTimers == 0,
                                           not ranPosts, not hadReady)
    finally:
      if tracksExternalWait:
        runCpsWaitLeave(loop.ownerRuntime)
    if loop.mtActive and (not worker or not ranPosts):
      if loop.drainPosts(worker): ranPosts = true
  elif timeoutNs > 0:
    sleep(waitMillis(timeoutNs))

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

proc cpsYield*(): CpsVoidFuture =
  ## Yield control back to the event loop for one tick.
  ## In MT mode, dispatches the completion to a worker thread
  ## instead of going through the reactor's ready queue.
  let fut = newCpsVoidFuture()
  let rt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
  if rt != nil and rt.yieldDispatcher != nil:
    fut.pinFutureRuntime()
    let cb = proc() {.closure, gcsafe.} =
      {.cast(gcsafe).}:
        fut.complete()
    rt.yieldDispatcher(cb)
  else:
    let loop = getEventLoop()
    loop.scheduleCallback(proc() =
      fut.complete()
    )
  result = fut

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

proc blockOn*[T](handle: RuntimeHandle, fut: CpsFuture[T]): T =
  ## Block until the future completes, driving the event loop.
  ## In MT mode, complete()/fail() automatically wakes the reactor
  ## via mtWakeReactor so select() returns promptly.
  const SpinIters = 64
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
  withRunCpsWait(targetRt, waitShard(loop, targetRt), fut):
    while not fut.finished:
      loop.tick()
      if not fut.finished and not loop.hasWork:
        var spins = SpinIters
        while spins > 0 and not fut.finished and not loop.hasWork:
          cpuRelax()
          dec spins
        if not fut.finished and not loop.hasWork:
          waitRunCpsSignal(targetRt, fut)
    result = fut.read()

proc blockOn*(handle: RuntimeHandle, fut: CpsVoidFuture) =
  ## Drive the event loop until the void future finishes. This overload
  ## waits only. Call fut.read() afterwards to propagate errors or cancellation.
  const SpinIters = 64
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
  withRunCpsWait(targetRt, waitShard(loop, targetRt), fut):
    while not fut.finished:
      loop.tick()
      if not fut.finished and not loop.hasWork:
        var spins = SpinIters
        while spins > 0 and not fut.finished and not loop.hasWork:
          cpuRelax()
          dec spins
        if not fut.finished and not loop.hasWork:
          waitRunCpsSignal(targetRt, fut)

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

proc pendingInputs[F](futures: openArray[F]): PendingInputs[F] =
  # Take a snapshot before registering any callback. Inline delivery
  # can modify the caller's array. The common zero- and one-input cases
  # need no sequence storage.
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

proc waitAllImpl[F](futures: openArray[F]): CpsVoidFuture =
  ## Shared implementation for typed/void waitAll openArray overloads.
  let pending = pendingInputs(futures)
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
        let rf = st.result
        st.result = nil
        if rf != nil:
          rf.complete()

  let cb = makeCallback(state)
  pending.first.addCallback(cb)
  for fut in pending.rest:
    fut.addCallback(cb)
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
  let onInput = waitCallback(state, wtInputs)
  pending.first.addCallback(onInput)
  for fut in pending.rest:
    fut.addCallback(onInput)

proc waitAll*[T](futures: openArray[CpsFuture[T]]): CpsVoidFuture =
  ## Returns a void future that completes when all non-nil typed futures complete.
  waitAllImpl(futures)

proc waitAll*(futures: openArray[CpsVoidFuture]): CpsVoidFuture =
  ## Returns a future that completes when all non-nil void futures complete.
  waitAllImpl(futures)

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
  var futures = newSeqOfCap[CpsFuture[T]](rest.len + 1)
  futures.add(first)
  for fut in rest:
    futures.add(fut)
  waitAll(futures)

proc waitAll*(first: CpsVoidFuture, rest: varargs[CpsVoidFuture]): CpsVoidFuture {.inline.} =
  ## Varargs convenience overload for void futures.
  var futures = newSeqOfCap[CpsVoidFuture](rest.len + 1)
  futures.add(first)
  for fut in rest:
    futures.add(fut)
  waitAll(futures)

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
    return completedFuture(newSeq[T]())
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
            fut.complete(results)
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
            fut.complete(results)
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

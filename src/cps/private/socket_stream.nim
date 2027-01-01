## Shared nonblocking socket operations for TCP and Unix streams.
## Each direction owns one readiness registration on the stream's event loop.

import std/[nativesockets, os, monotimes, times]
import ./frame_wait
from ../runtime {.all.} as socketDelivery import
  deliverWorkerCompletion, singleDelivery, beginDispatcherBorrow,
  endDispatcherBorrow, dispatcherBorrowAccepted, localDispatcherBorrow,
  retainRejectedCallback
export FrameSignal, stopped
when defined(posix):
  from std/posix import IOVec, writev
  import ./idle_slots
import ../eventloop
from ../eventloop {.all.} as frameInputLoop import hasTimerState
import ../io/[streams, timeouts]
import ../io/private/read_result
import ./platform

type
  # A fallback may temporarily own the socket while a watch is
  # running or waiting for deferred delivery. Only the watch is
  # permitted to consume its own selector registration or deadline.
  # Ordinary reads can have a completed future still linked until
  # its callback runs. Check those links only after starting a future.
  FrameReadState = enum noFrameWait, checkFutures, futureWait, watchWait

  SocketStream* = ref object of AsyncStream
    # A running read can also send a reply. Keep the two exclusion
    # checks, observer and rearm identity by the stream hooks. Only
    # asynchronous reads and blocked writes need the final three fields.
    fd*: SocketHandle
    frameRead: FrameReadState
    frameStop: FrameStop
    writer: CpsVoidFuture
    readWatch: ReadWatch
    reader: CpsFuture[string]
    readable: CpsVoidFuture
    writeFd: SocketHandle
    when defined(posix):
      idleTicket*: IdleTicket

  ReadDriver* = proc(done: proc(): bool {.closure.}): bool {.closure.}
  SignalReadDriver* = proc(signal: FrameSignal): bool {.closure.}
  ScopedReadDriver* = object
    # Private to socket_stream. Only scopedReadDriver can construct a
    # nonempty callback. Keep it separate from ordinary user drivers.
    invoke: SignalReadDriver
  BoundaryReadDriver = object
    invoke: SignalReadDriver

  ReadWatch = object
    withdraw: proc() {.closure.}
    when declared(LeaseRepair):
      resumeLease: proc(repair: LeaseRepair): bool {.closure.}
    arm: proc(s: SocketStream, loop: EventLoop, timeoutMs: int,
              frame: Continuation, resume: FrameResume,
              stop: FrameStop, drive: SignalReadDriver, scoped: bool,
              boundaryTask: CpsVoidFuture): CpsVoidFuture {.closure.}
    close: proc() {.closure.}

template waitingFrame(s: SocketStream): bool = s.frameRead in {futureWait, watchWait}

proc releaseFrame(s: SocketStream) {.inline.} =
  # After an inline delivery the task may already be waiting on another
  # socket. Only the active wait or our own cached link can be released.
  let stop = move(s.frameStop)
  let active = s.waitingFrame
  # A driver can start an ordinary read before its own return.
  s.frameRead = if s.reader != nil or s.readable != nil: checkFutures else: noFrameWait
  if stop != nil and (active or stop.withdraw == s.readWatch.withdraw):
    stop.withdraw = nil

proc checkReader(s: SocketStream): bool {.noinline.} =
  if s.waitingFrame: s.frameStop.retireIfFinished()
  # Withdrawing a cancelled boundary can close the local descriptor
  # when a peer already owns the socket.
  if s.closed: return true
  result = s.waitingFrame or (s.reader != nil and not s.reader.finished) or
    (s.readable != nil and not s.readable.finished)
  if not result:
    s.frameRead = noFrameWait

proc isReading(s: SocketStream): bool {.inline.} =
  # A completed read can remain linked until its callback runs. Recheck
  # those slots and retire a completed frame before refusing a new read.
  if unlikely(s.frameRead >= checkFutures):
    return s.checkReader()

proc isWriting*(s: SocketStream): bool {.inline.} =
  ## A pending write must finish before another write can send any bytes.
  s.writer != nil and not s.writer.finished

proc consumeRead[F: CpsFuture | CpsVoidFuture](s: SocketStream, loop: EventLoop,
                                               fut: F, local: bool) {.inline.} =
  # The stream unregisters before close. On its own reactor, a pending
  # local read can rearm the same descriptor without a kernel round trip.
  # A promoted, cancelled or proxied waiter may already have handed it off.
  if local and fut.isLocalFast and not fut.finished:
    loop.disarmOwned(s.fd)
  else:
    loop.disarm(s.fd)

proc receive(s: SocketStream, buf: pointer, size: int): int {.inline.} =
  let count = min(size, high(cint).int).cint
  for attempt in 1 .. SocketAttemptLimit:
    result = recv(s.fd, buf, count, 0'i32)
    if result >= 0 or not osLastError().isInterrupted: return

proc continueRead(s: SocketStream, buffer: sink string): CpsFuture[string] =
  # A blocked read retains its buffer until completion or cancellation.
  var buf = move(buffer)
  let loop = getEventLoop()
  let local = not loop.shouldProxyToReactor()
  let fut = newCpsFuture[string]()
  fut.pinFutureRuntime()
  s.reader = fut
  s.frameRead = checkFutures

  proc failed(msg: string) =
    if s.reader == fut: s.reader = nil
    fut.fail(newException(AsyncIoError, "Cannot wait for socket input: " & msg))

  proc ready() =
    if s.closed or s.reader != fut: return
    s.consumeRead(loop, fut, local)
    if not fut.beginIoAttempt(): return
    let received = s.receive(addr buf[0], buf.len)
    if received < 0:
      let err = osLastError()
      fut.endIoAttempt(false)
      if fut.finished or s.closed or s.reader != fut: return
      if err.waitForIo():
        loop.registerRead(s.fd, ready, failed)
        return
      s.reader = nil
      fut.fail(newException(AsyncIoError, "Read failed: " & osErrorMsg(err)))
    else:
      # Data removed from the socket belongs to this reader, including EOF.
      fut.endIoAttempt(true)
      s.reader = nil
      fut.completeHandoff(takeReadBuffer(move(buf), received))

  loop.registerRead(s.fd, ready, failed)
  fut.addFailureCallback(proc() =
    if fut.isCancelled and s.reader == fut:
      s.reader = nil
      if not s.closed and s.readable == nil and not s.waitingFrame: loop.unregister(s.fd)
  )
  fut

proc socketRead(stream: AsyncStream, size: int): CpsFuture[string] =
  let s = SocketStream(stream)
  if s.isReading():
    return failedFuture[string](newException(AsyncIoError, "Read already pending"))

  # Only the bytes returned by recv are exposed to the caller.
  var buf = when declared(newStringUninit): newStringUninit(size)
            else: newString(size)
  let n = s.receive(addr buf[0], size)
  if n >= 0:
    return completedFutureOwned(takeReadBuffer(move(buf), n))
  let err = osLastError()
  if not err.waitForIo():
    return failedFuture[string](newException(AsyncIoError, "Read failed: " & osErrorMsg(err)))
  s.continueRead(move(buf))

proc unavailable(s: SocketStream): int {.noinline.} =
  if s.closed: s.readIntoError = newException(ConnectionClosedError, "Socket closed")
  else: s.readIntoError = newException(AsyncIoError, "Read already pending")
  -2

proc readFailure(s: SocketStream, err: OSErrorCode): int {.noinline.} =
  s.readIntoError = newException(AsyncIoError, "Read failed: " & osErrorMsg(err))
  -2

proc readFromSocket(stream: AsyncStream, buf: pointer, size: int): int {.inline.} =
  # This is a synchronous hook. A pending operation keeps its own
  # reference through the separate asynchronous read path.
  let s {.cursor.} = SocketStream(stream)
  if unlikely(s.closed or s.isReading()): return s.unavailable()
  let n = s.receive(buf, size)
  if n >= 0:
    return n
  let err = osLastError()
  if err.waitForIo(): return -1
  s.readFailure(err)

proc socketReadInto(stream: AsyncStream, buf: pointer, size: int): int =
  readFromSocket(stream, buf, size)

# Compare the current hook with one constant closure value. A replacement
# can install a different procedure or environment between any two calls.
let builtInReadIntoProc: typeof(default(AsyncStream).readIntoProc) = socketReadInto

proc readIntoStream*(stream: AsyncStream, buf: pointer, size: int): int {.inline.} =
  ## Fill the provided buffer using the current stream read hook. The
  ## caller checks for a hook before each fill, since it can be replaced.
  if stream.readIntoProc == builtInReadIntoProc:
    readFromSocket(stream, buf, size)
  else:
    stream.readIntoProc(stream, buf, size)

proc waitReadableImpl(s: SocketStream, timeoutMs: int,
                      stop: FrameStop = nil): CpsVoidFuture =
  if s.closed:
    return failedVoidFuture(newException(ConnectionClosedError, "Socket closed"))
  if s.isReading():
    return failedVoidFuture(newException(AsyncIoError, "Read already pending"))
  let fut = newCpsVoidFuture()
  fut.pinFutureRuntime()
  let loop = getEventLoop()
  let local = not loop.shouldProxyToReactor()
  s.readable = fut
  s.frameRead = checkFutures
  var deadline: TimerHandle
  # The stop token owns withdraw. Capture only the kind of read in its
  # cleanup path, so the closure does not retain its own token under ARC.
  let frameRead = stop != nil

  proc detach() =
    if s.readable == fut:
      s.readable = nil
      if frameRead: s.releaseFrame()

  if stop != nil:
    s.releaseFrame()
    s.frameStop = stop
    s.frameRead = futureWait
    stop.withdraw = proc() =
      if s.readable == fut:
        detach()
        deadline.cancel()
        if not s.closed: loop.unregister(s.fd)
        fut.cancel()

  proc failed(msg: string) =
    deadline.cancel()
    detach()
    fut.fail(newException(AsyncIoError, "Cannot wait for socket input: " & msg))

  if timeoutMs > 0:
    # Both callbacks belong to this reactor. A previous deadline must never
    # consume a replacement wait, even if cancellation cleanup is deferred.
    deadline = loop.registerTimer(timeoutMs, proc() =
      if fut.finished or s.closed or s.readable != fut: return
      loop.unregister(s.fd)
      detach()
      fut.fail(newException(TimeoutError, "Operation timed out"))
    )
  loop.registerRead(s.fd, proc() =
    if s.closed or s.readable != fut: return
    deadline.cancel()
    s.consumeRead(loop, fut, local)
    detach()
    if not fut.finished: fut.complete()
  , failed)
  fut.addFailureCallback(proc() =
    deadline.cancel()
    if fut.isCancelled and s.readable == fut:
      detach()
      if not s.closed and s.reader == nil and not s.waitingFrame: loop.unregister(s.fd)
  )
  fut

proc waitReadable(stream: AsyncStream): CpsVoidFuture =
  waitReadableImpl(SocketStream(stream), 0)

let builtInWaitReadableProc: typeof(default(AsyncStream).waitReadableProc) = waitReadable

proc waitSocketReadable*(s: SocketStream, timeoutMs: int): CpsVoidFuture =
  ## Preserve custom stream hooks and registrations proxied to another loop.
  if s == nil or s.closed or s.waitReadableProc == nil:
    return failedVoidFuture(newException(ConnectionClosedError, "Socket closed"))
  if timeoutMs <= 0:
    return s.waitReadableProc(s)
  if s.waitReadableProc != builtInWaitReadableProc or getEventLoop().shouldProxyToReactor():
    return withTimeout(s.waitReadableProc(s), timeoutMs)
  waitReadableImpl(s, timeoutMs)

type
  ReadInterest[D] = tuple[stream: SocketStream, timeoutMs: int, drive: D]

proc newReadWatch(): ReadWatch =
  # All callbacks share one environment for the lifetime of the socket.
  # Only an outstanding registration owns the stream or the reactor.
  type Delivery = object
    stream: SocketStream
    reactor: EventLoop
    observer: FrameStop
    waiter: Continuation
    driver: SignalReadDriver
    timed, scoped, boundary: bool
    lastWait: MonoTime
    alarm: TimerHandle
  var watch: Delivery
  var continuation: FrameResume
  var outcome: ref CatchableError
  var retired: TimerHandle
  var scheduled: MonoTime
  var alarmLoop: pointer
  var interval: Duration

  # The waiter owns this delivery until resumeNow moves it out.
  # Keep a single source of truth for the socket. During service its
  # read slot is available, even though no other task can take this watch.
  template armed(): bool = watch.stream != nil and watch.stream.frameRead == watchWait

  template offerBoundary() =
    when defined(posix):
      if watch.boundary and watch.stream.idleTicket != nil and
          not watch.stream.isWriting():
        let due = if watch.timed: (watch.lastWait + interval).ticks else: 0'i64
        watch.stream.idleTicket.offer(due, if watch.timed: interval.inNanoseconds else: 0'i64)

  template keepBoundary(): bool =
    when defined(posix):
      not watch.boundary or watch.stream.idleTicket == nil or
        watch.stream.idleTicket.retainHere()
    else:
      true

  proc resumeNow(status: ref CatchableError) =
    # Release the slot before resuming. The same connection can rearm
    # inside resume, including when a current-thread loop runs it inline.
    assert not armed()
    assert watch.waiter != nil and continuation != nil
    watch.observer = nil
    watch.driver = nil
    let frame = move(watch.waiter)
    let resume = move(continuation)
    try:
      resume(frame, status)
    finally:
      # Only a synchronous rearm can reuse this deadline. A completed
      # frame, a pending write or a suspended handler must not leave the
      # reactor with an idle timer after the readiness was consumed.
      if not armed():
        if watch.stream != nil and not watch.stream.waitingFrame: watch.stream.releaseFrame()
        watch.stream = nil
        watch.reactor = nil
        watch.alarm.cancel()

  proc deliver() =
    resumeNow(move(outcome))

  proc withdraw() =
    if not armed(): return
    let departed = if keepBoundary(): nil else: watch.stream
    # Block reentrant use from destructors while dropping the frame.
    if departed != nil: departed.closed = true
    watch.observer = nil
    watch.stream.releaseFrame()
    watch.driver = nil
    watch.alarm.cancel()
    watch.reactor.unregister(watch.stream.fd)
    continuation = nil
    watch.stream = nil
    watch.reactor = nil
    watch.waiter = nil
    if departed != nil: departed.closeProc(departed)

  proc hasDispatcher(rt: CpsRuntime, workerReactor: bool): bool {.inline.} =
    # Active worker reactors never use the runtime callback dispatcher. Keep
    # their read-ready path to this predicted branch. An inactive reactor can
    # overlap final teardown, so protect the managed field before reading it.
    if workerReactor or rt == nil:
      return false
    let dispatchBorrow = rt.beginDispatcherBorrow()
    if not dispatchBorrow.dispatcherBorrowAccepted():
      return false
    try:
      result = rt.callbackDispatcher != nil
    finally:
      rt.endDispatcherBorrow(dispatchBorrow)

  proc finish(status: sink ref CatchableError) =
    let rt {.cursor.} = watch.reactor.ownerRuntime
    # A worker reactor owns this callback and cannot outlive its scheduler
    # join. Only an inactive reactor needs external dispatcher admission.
    # Keep that distinction after watch.reactor is cleared below.
    let workerReactor = watch.reactor.mtActive
    let dispatchBorrow =
      if workerReactor: localDispatcherBorrow()
      else: rt.beginDispatcherBorrow()
    try:
      let dispatched = not workerReactor and
        dispatchBorrow.dispatcherBorrowAccepted() and
        rt.callbackDispatcher != nil
      watch.observer = nil
      watch.stream.releaseFrame()
      watch.stream = nil
      watch.reactor = nil
      outcome = move(status)
      # The read slot and interest have already been released. By default
      # handle readiness before the next poll sees the level-triggered fd.
      # Workers still defer timer and close callbacks until cleanup finishes.
      if dispatched:
        # A current-thread runtime can install a dispatcher after arming.
        # Keep the waiter alive and retire the deadline before handing off.
        watch.alarm.cancel()
        rt.callbackDispatcher(singleDelivery(deliver))
      elif not workerReactor and rt != nil and rt.flavor == rfMultiThread and
          not dispatchBorrow.dispatcherBorrowAccepted():
        # The recorded owner has completed its final drain. Keep the closure
        # inert instead of routing or destroying it through this thread's
        # unrelated current runtime.
        var rejected: proc() {.closure.} = deliver
        retainRejectedCallback(rejected)
      else:
        deliverWorkerCompletion(deliver)
    finally:
      rt.endDispatcherBorrow(dispatchBorrow)

  proc expired() =
    watch.alarm = default(TimerHandle)
    if not armed(): return
    let due = watch.lastWait + interval
    if due > getMonoTime():
      # The next wait started later. Move the deadline only when the
      # previous alarm actually fires instead of churning the timer heap.
      scheduled = due
      watch.alarm = watch.reactor.registerTimerAt(scheduled, expired)
      return
    when declared(LeaseRepair):
      if watch.boundary and watch.stream.idleTicket.leasing():
        let now = getMonoTime()
        let deadline = watch.stream.idleTicket.leaseTimeout(now.ticks)
        if deadline == -1: return
        if deadline == -2:
          watch.stream.close()
          return
        if deadline > 0:
          scheduled = now + initDuration(nanoseconds = deadline - now.ticks)
          watch.alarm = watch.reactor.registerTimerAt(scheduled, expired)
          return
    if not keepBoundary():
      watch.stream.close()
      return
    watch.reactor.unregister(watch.stream.fd)
    finish(newException(TimeoutError, "Operation timed out"))

  proc setDeadline(loop: EventLoop, start: MonoTime) =
    # Only an initial arm or a nested expiration needs to inspect the heap.
    watch.lastWait = start
    let due = watch.lastWait + interval
    if watch.alarm.isCancelled or due < scheduled or alarmLoop != cast[pointer](loop):
      scheduled = due
      alarmLoop = cast[pointer](loop)
      # A handler that yields and resumes in the same loop turn can
      # rearm before the heap has dropped the previous cancelled timer.
      watch.alarm.cancel()
      swap(watch.alarm, retired)
      loop.replaceTimerAt(watch.alarm, scheduled, expired)

  template restoreDeadline(loop: EventLoop) =
    # Replacing a different callback can run a nested timer drain while
    # the new frame is still inactive. Keep the original absolute deadline.
    if unlikely(watch.timed and not watch.alarm.hasTimerState()):
      let originalStart = watch.lastWait
      setDeadline(loop, originalStart)

  proc ready()

  proc armFailure(err: ref CatchableError): ref AsyncIoError {.noinline.} =
    newException(AsyncIoError, "Cannot wait for socket input: " & err.msg)

  proc ready() =
    if not armed(): return
    watch.reactor.enterFrameRead(watch.stream.fd)
    when declared(LeaseRepair):
      if watch.boundary and watch.stream.idleTicket.leasing():
        case watch.stream.idleTicket.leaseRead()
        of deferToPeer: return
        of peerClosed:
          watch.stream.close()
          return
        of staleGrant:
          # Reuse the primary watch. The peer has already published the
          # next offer and its deadline, so neither should change here.
          let start = default(MonoTime)
          try:
            if not watch.reactor.continueFrameRead(watch.stream.fd, start):
              watch.reactor.rearmFrameRead(watch.stream.fd, ready, start)
          except CatchableError:
            watch.stream.close()
          return
        of serveLocal: discard
      elif not keepBoundary():
        watch.stream.close()
        return
    else:
      if not keepBoundary():
        watch.stream.close()
        return
    if hasDispatcher(watch.reactor.ownerRuntime, watch.reactor.mtActive):
      finish(nil)
      return

    # Release the slot before calling a driver. It may read or poll
    # recursively. Only a complete synchronous turn can keep this frame
    # parked. Otherwise deliver to the ordinary continuation below.
    watch.stream.frameRead = noFrameWait
    block service:
      assert watch.waiter != nil and watch.stream != nil and not watch.stream.waitingFrame
      # The observer belongs to this delivery, even if a nested
      # operation takes the socket. Recheck the link before rearm.
      let stop {.cursor.} = watch.observer
      if unlikely(watch.driver == nil or stop == nil): break service
      # A queued completion cannot share the slot with a running driver.
      assert outcome == nil
      runInlineIfLocal(watch.waiter):
        try:
          # Check on the selected owner. If dispatch changed, the
          # continuation performs its ordinary entry check instead.
          # Delivery owns the frame and stop for the entire call.
          # The private wrapper performs both boundary checks itself.
          if watch.scoped:
            if unlikely(not watch.driver(stop.signal)): break service
          else:
            defineStopCheck(done, stop.signal)
            if done(): break service
            if unlikely(not watch.driver(stop.signal)) or done(): break service
          if watch.stream.closed or watch.stream.waitReadableProc != builtInWaitReadableProc or
              watch.stream.isReading() or watch.stream.frameStop != stop or
              stop.withdraw != watch.stream.readWatch.withdraw or
              not watch.reactor.isCurrentEventLoop() or
              not watch.reactor.isCurrentThreadOwner() or
              hasDispatcher(watch.reactor.ownerRuntime, watch.reactor.mtActive) or
              (watch.reactor.mtActive and not localFutureDefaultEnabled()):
            break service
          # No deadline produces a zero stamp for the reactor.
          var start {.noinit.}: MonoTime
          if watch.timed:
            start = getMonoTime()
            # This watch alone owns the handle. Closing or withdrawing
            # ends the read. A nested timer drain can run expired() without
            # polling the selector, in which case the handle is now empty.
            if likely(watch.alarm.hasTimerState()): watch.lastWait = start
            else: setDeadline(watch.reactor, start)
          else:
            start = default(MonoTime)
          try:
            if not watch.reactor.continueFrameRead(watch.stream.fd, start):
              watch.reactor.rearmFrameRead(watch.stream.fd, ready, start)
              restoreDeadline(watch.reactor)
            watch.stream.frameRead = watchWait
            offerBoundary()
            return
          except CatchableError as err:
            outcome = armFailure(err)
        except CatchableError as err:
          outcome = err
      if outcome != nil:
        watch.alarm.cancel()
        resumeNow(move(outcome))
        return
    resumeNow(nil)

  proc endWatch() =
    watch.alarm.cancel()
    if armed():
      finish(newException(ConnectionClosedError, "Socket closed"))

  proc arm(s: SocketStream, loop: EventLoop, timeoutMs: int,
           frame: Continuation, resume: FrameResume,
           stop: FrameStop, drive: SignalReadDriver, scoped: bool,
           boundaryTask: CpsVoidFuture): CpsVoidFuture =
    # A pinned callback or active driver owns this delivery. A nested
    # reader gets its own future and cannot overwrite the parked frame.
    if watch.waiter != nil: return waitReadableImpl(s, timeoutMs, stop)
    assert not s.waitingFrame
    when defined(posix):
      if boundaryTask != nil and s.idleTicket != nil:
        s.idleTicket.bindTask(boundaryTask)
    watch.timed = timeoutMs > 0
    if watch.timed:
      interval = initDuration(milliseconds = timeoutMs)
      setDeadline(loop, getMonoTime())
    else:
      watch.alarm.cancel()
    try:
      loop.armFrameRead(s.fd, ready)
      restoreDeadline(loop)
    except CatchableError as err:
      # Nested cleanup may already have armed a different frame here.
      if watch.waiter == nil: watch.alarm.cancel()
      return failedVoidFuture(armFailure(err))
    watch.waiter = frame
    watch.observer = stop
    continuation = resume
    watch.driver = drive
    watch.scoped = scoped
    watch.boundary = boundaryTask != nil
    if watch.stream != s: watch.stream = s
    if watch.reactor != loop: watch.reactor = loop
    if s.frameStop != stop or stop.withdraw != s.readWatch.withdraw:
      s.releaseFrame()
      s.frameStop = stop
      stop.withdraw = s.readWatch.withdraw
    s.frameRead = watchWait
    offerBoundary()

  result = ReadWatch(arm: arm, close: endWatch, withdraw: withdraw)
  when declared(LeaseRepair):
    proc resumeLease(repair: LeaseRepair): bool =
      if not armed() or not watch.boundary or watch.stream.closed or
          not watch.reactor.isCurrentEventLoop() or not watch.reactor.isCurrentThreadOwner():
        return false
      try:
        if repair.read:
          watch.reactor.rearmFrameRead(watch.stream.fd, ready, default(MonoTime))
        if watch.timed and repair.deadline != 0:
          # A clean peer return renews the idle interval. On detach the
          # ticket disappears, so even an existing alarm must be able to
          # recover the new deadline from the local watch alone.
          let due = watch.lastWait + initDuration(
            nanoseconds = repair.deadline - watch.lastWait.ticks)
          watch.lastWait = due - interval
          if repair.alarm and not watch.alarm.hasTimerState():
            scheduled = due
            watch.alarm = watch.reactor.registerTimerAt(scheduled, expired)
        return true
      except CatchableError:
        return false
    result.resumeLease = resumeLease

when declared(LeaseRepair):
  proc resumeLeasedBoundary*(s: SocketStream, repair: LeaseRepair): bool =
    ## Only the original reactor may restore its consumed read or alarm.
    s != nil and s.readWatch.resumeLease != nil and s.readWatch.resumeLease(repair)

  proc canReturnLease*(s: SocketStream): bool =
    ## A pending read or write retains exclusive access to this view.
    not s.closed and not s.isWriting() and not s.isReading() and not s.closed

proc completionCheck(signal: FrameSignal): proc(): bool {.closure.} =
  result = proc(): bool = signal.stopped

proc adaptDriver(drive: ReadDriver): SignalReadDriver =
  # Older drivers accept a callable completion check. Make it once per
  # armed wait, so a saved check keeps observing that particular task
  # even if another task awaits a copy of the same operation.
  var done: proc(): bool {.closure.}
  result = proc(signal: FrameSignal): bool =
    if done == nil: done = completionCheck(signal)
    drive(done)

proc armRead[D](ctx: ReadInterest[D], frame: Continuation,
             resume: FrameResume, slot: var FrameStop,
             task: CpsVoidFuture): CpsVoidFuture {.nimcall.} =
  let s {.cursor.} = ctx.stream
  # A custom stream may return a future shared by other readers.
  if s == nil or s.closed or s.waitReadableProc != builtInWaitReadableProc:
    return waitSocketReadable(s, ctx.timeoutMs)
  let loop = getEventLoop()
  if not loop.isCurrentThreadOwner():
    return waitSocketReadable(s, ctx.timeoutMs)
  loop.prepareFrameStop(slot)
  when not defined(cpsSharedFuturesOnly):
    let rt {.cursor.} = loop.ownerRuntime
    let direct = if loop.mtActive: localFutureDefaultEnabled()
                 else: rt != nil and rt.flavor == rfCurrentThread and rt.callbackDispatcher == nil
    if direct and not s.isReading() and
        (frame.runtimeOwner == nil or frame.runtimeOwner == loop.ownerRuntime):
      if s.readWatch.arm == nil: s.readWatch = newReadWatch()
      when D is ReadDriver:
        let driver = if ctx.drive == nil: nil else: adaptDriver(ctx.drive)
      elif D is ScopedReadDriver or D is BoundaryReadDriver:
        let driver {.cursor.} = ctx.drive.invoke
      else:
        let driver {.cursor.} = ctx.drive
      when defined(posix) and D is BoundaryReadDriver:
        let boundary {.cursor.} = if s.idleTicket != nil: task else: nil
      else:
        const boundary = nil
      return s.readWatch.arm(s, loop, ctx.timeoutMs, frame, resume, slot, driver,
                             D is ScopedReadDriver or D is BoundaryReadDriver,
                             boundary)
  waitReadableImpl(s, ctx.timeoutMs, slot)

proc socketReadableFrame*(s: SocketStream, timeoutMs: int,
                          drive: ReadDriver = nil): OwnedFrameWait[ReadInterest[ReadDriver]] =
  ## Arm on await. Nothing is registered until the frame is available.
  result.context = (s, timeoutMs, drive)
  result.arm = armRead[ReadDriver]

proc socketReadableSignal*(s: SocketStream, timeoutMs: int,
                           drive: SignalReadDriver): OwnedFrameWait[ReadInterest[SignalReadDriver]] =
  ## Wait for input and pass the completion signal of the suspended frame to
  ## the driver on each delivery. A false result resumes the frame.
  result.context = (s, timeoutMs, drive)
  result.arm = armRead[SignalReadDriver]

proc wrapScoped(step: sink SignalReadDriver): ScopedReadDriver {.inline.} =
  ScopedReadDriver(invoke: move(step))

template scopedReadDriver*(step: untyped): ScopedReadDriver =
  ## The synchronous step receives the ordinary signal and a local
  ## completion check. The latter must stay inside this invocation.
  ## The task remains owned by the suspended frame. A promoted task
  ## uses the same full completion check as an ordinary driver.
  block:
    let guarded: SignalReadDriver = proc(signal: FrameSignal): bool =
      defineStopCheck(interrupted, signal)
      if interrupted(): return false
      let again = step(signal, interrupted)
      again and not interrupted()
    wrapScoped(guarded)

proc socketReadableScoped*(s: SocketStream, timeoutMs: int, drive: ScopedReadDriver):
    OwnedFrameWait[ReadInterest[ScopedReadDriver]] =
  ## Arm a read with the driver produced by scopedReadDriver. Each
  ## successful synchronous turn requests a new wait with its own deadline.
  result.context = (s, timeoutMs, drive)
  result.arm = armRead[ScopedReadDriver]

proc socketReadableBoundary*(s: SocketStream, timeoutMs: int, drive: ScopedReadDriver):
    OwnedFrameWait[ReadInterest[BoundaryReadDriver]] =
  ## Like socketReadableScoped, but a separately enrolled TCP socket can
  ## move to an equivalent handler while this frame is parked. Both the
  ## initial wait and every successful renewal must be message boundaries.
  result.context = (s, timeoutMs, BoundaryReadDriver(invoke: drive.invoke))
  result.arm = armRead[BoundaryReadDriver]

proc finishConnect*(fd: SocketHandle, interrupted: bool): OSErrorCode =
  ## A writable socket can signal success or failure. SO_ERROR is consumed
  ## once. Preserve errno if the query itself failed.
  var status: cint
  var length = sizeof(status).SockLen
  if retryInterrupted(getsockopt(fd, SOL_SOCKET.cint, SO_ERROR.cint,
                                  addr status, addr length)) != 0:
    return osLastError()
  if status != 0: return OSErrorCode(status)
  if interrupted:
    # An interruption before the connection started can also leave a
    # writable descriptor with no pending error. Do not hand it off.
    var peer: Sockaddr_storage
    var size = sizeof(peer).SockLen
    if retryInterrupted(getpeername(fd, cast[ptr SockAddr](addr peer), addr size)) != 0:
      return osLastError()

proc retryAccept*(err: OSErrorCode): bool {.inline.} =
  ## An aborted backlog entry belongs to a different peer. Skip it.
  when defined(posix):
    err.isInterrupted() or err.int == ECONNABORTED
  else:
    err.isInterrupted()

proc acceptSocket*(fd: SocketHandle): SocketHandle {.inline.} =
  ## Returning EINTR or ECONNABORTED after this bounded loop means the
  ## caller must wait for the next turn. No peer has been handed off yet.
  for attempt in 1 .. SocketAttemptLimit:
    when defined(linux):
      result = accept4(fd, cast[ptr SockAddr](nil), cast[ptr SockLen](nil),
                       SOCK_CLOEXEC or O_NONBLOCK)
    else:
      result = accept(fd, cast[ptr SockAddr](nil), cast[ptr SockLen](nil))
    if result != osInvalidSocket or not osLastError().retryAccept(): return

proc prepareSocket*(fd: SocketHandle) =
  ## Takes ownership of a newly created socket. Close it on setup failure.
  try:
    fd.configureNonBlocking()
  except OSError as err:
    fd.close()
    raise newException(AsyncIoError, "Cannot set nonblocking mode: " & err.msg)

proc ownsWrite(s: SocketStream): bool {.inline.} =
  # A writer arriving after a boundary was armed must win the same
  # generation as a local reader before using either descriptor. Keep
  # the wait local even if the first write completes immediately.
  when defined(posix):
    if unlikely(s.frameRead == watchWait) and s.idleTicket != nil:
      return s.idleTicket.retainHere()
  true

proc socketWriteHandle*(s: SocketStream): SocketHandle =
  ## The selector has one callback per descriptor. Give writes their own
  ## descriptor only after hitting backpressure, preserving the read wait.
  if s.closed or not s.ownsWrite():
    raise newException(ConnectionClosedError, "Socket closed")
  when defined(posix):
    if s.writeFd == osInvalidSocket:
      let fd = duplicateSocket(s.fd, 0)
      if fd < 0:
        raise newException(AsyncIoError, "Cannot register socket writer: " &
          osErrorMsg(osLastError()))
      s.writeFd = SocketHandle(fd)
    s.writeFd
  else:
    s.fd

template installWriter(s, fut, loop, fd: untyped) =
  # The writer and its cancellation observer share one environment for the
  # whole operation. Retire only the registration owned by this write.
  try:
    fd = s.socketWriteHandle()
  except AsyncIoError as err:
    fut.fail(err)
  if fd != osInvalidSocket and s.writer != fut:
    s.writer = fut
    fut.addCallback(proc() =
      if s.writer == fut:
        s.writer = nil
        if not s.closed and fut.isCancelled: loop.unregister(fd)
    )

proc waitWritable*(s: SocketStream, fut: CpsVoidFuture, resume: proc() {.closure.}) =
  ## Wait for one writable notification on the stream's event loop.
  ## Only the current writer may renew its own interest.
  if fut.finished: return
  if s.writer != nil and s.writer != fut and not s.writer.finished:
    fut.fail(newException(AsyncIoError, "Write already pending"))
    return
  let loop = getEventLoop()
  var fd = osInvalidSocket
  installWriter(s, fut, loop, fd)
  if fd != osInvalidSocket:
    loop.registerWrite(fd, proc() =
      if s.closed or s.writer != fut: return
      loop.unregister(fd)
      if not fut.finished: resume()
    , proc(msg: string) =
      fut.fail(newException(AsyncIoError, "Cannot wait for socket output: " & msg))
    )

type BorrowedSpan = object
  data: pointer
  len: int

proc sendPart(s: SocketStream, data: string, offset: int): int {.inline.} =
  send(s.fd, unsafeAddr data[offset], min(data.len - offset, high(cint).int).cint, 0'i32)

proc at(span: BorrowedSpan, offset: int): pointer {.inline.} =
  cast[pointer](cast[uint](span.data) + uint(offset))

proc sendPart(s: SocketStream, data: BorrowedSpan, offset: int): int {.inline.} =
  send(s.fd, data.at(offset), min(data.len - offset, high(cint).int).cint, 0'i32)

when defined(posix):
  type BorrowedPair = object
    first, second: BorrowedSpan

  proc len(data: BorrowedPair): int {.inline.} =
    data.first.len + data.second.len

  proc sendPart(s: SocketStream, data: BorrowedPair, offset: int): int {.inline.} =
    if offset >= data.first.len:
      return s.sendPart(data.second, offset - data.first.len)
    var spans = [
      IOVec(iov_base: data.first.at(offset), iov_len: csize_t(data.first.len - offset)),
      IOVec(iov_base: data.second.data, iov_len: csize_t(data.second.len))]
    writev(cint(s.fd), addr spans[0], 2.cint)

type
  SendState = enum sendOk, sendClosed, sendFailed
  SendOutcome = object
    state: SendState
    error: OSErrorCode

proc writeError(outcome: SendOutcome): ref AsyncIoError {.noinline.} =
  if outcome.state == sendClosed:
    return newException(ConnectionClosedError, "Connection closed during write")
  newException(AsyncIoError, "Write failed: " & osErrorMsg(outcome.error))

proc sendAvailable[T](s: SocketStream, data: T, sent: var int): SendOutcome {.inline.} =
  ## A short count with no error means the socket needs a write wait.
  ## Retain errno immediately. Only a failed send needs a managed value.
  var attempts = 0
  while sent < data.len:
    let n = s.sendPart(data, sent)
    if n < 0:
      let err = osLastError()
      if err.isWouldBlock(): return
      if err.isInterrupted():
        inc attempts
        if attempts < SocketAttemptLimit: continue
        return
      return SendOutcome(state: sendFailed, error: err)
    if n == 0:
      return SendOutcome(state: sendClosed)
    sent += n
    when defined(posix):
      # A partial nonblocking write already made progress. Wait for the
      # next writable notification instead of probing a full send buffer.
      return

proc continueWrite[T](s: SocketStream, storage: sink T, offset: int): CpsVoidFuture =
  ## Only a blocked write needs to retain state and a resume closure.
  ## Owned strings are captured here. Borrowed spans keep their original
  ## contract: the caller holds the bytes until the write completes.
  # Capture the owned allocation in the same environment as the retry.
  # A vector only carries the caller's span descriptors.
  when T is string:
    let data = move(storage)
  else:
    let data = storage
  var sent = offset
  let fut = newCpsVoidFuture()
  fut.pinFutureRuntime()
  let loop = getEventLoop()
  var fd = osInvalidSocket
  installWriter(s, fut, loop, fd)
  proc failed(msg: string) =
    fut.fail(newException(AsyncIoError, "Cannot wait for socket output: " & msg))
  proc resumeWrite() =
    if s.closed or s.writer != fut: return
    if not fut.beginIoAttempt():
      if fut.finished: loop.unregister(fd)
      return
    let attempt = s.sendAvailable(data, sent)
    let complete = attempt.state == sendOk and sent == data.len
    fut.endIoAttempt(complete)
    # A deferred cancellation can close the socket or install a new
    # writer before we return. Never unregister the replacement's fd.
    if not complete and (s.closed or s.writer != fut or fut.finished): return
    if attempt.state == sendOk and not complete:
      # epoll and kqueue keep level-triggered write interest active.
      # This operation owns the write descriptor until completion or
      # cancellation. The next notification can reuse this callback.
      when not (defined(linux) or defined(macosx)):
        loop.registerWrite(fd, resumeWrite, failed)
    else:
      # A writable fd remains ready. Remove it before resuming the caller.
      loop.unregister(fd)
      if attempt.state != sendOk: fut.fail(writeError(attempt))
      else: fut.completeHandoff()
  if fd != osInvalidSocket: loop.registerWrite(fd, resumeWrite, failed)
  fut

proc needsWriteWait[T](s: SocketStream, data: T, sent: var int,
                      pending: var CpsVoidFuture): bool {.inline.} =
  # Probe before taking ownership. Immediate success leaves the operation
  # slot empty. A permanent failure never starts a second attempt.
  if unlikely(not s.ownsWrite()):
    pending = failedVoidFuture(newException(ConnectionClosedError, "Socket handed off"))
    return false
  if unlikely(s.writer != nil) and not s.writer.finished:
    pending = failedVoidFuture(newException(AsyncIoError, "Write already pending"))
    return false
  let attempt = s.sendAvailable(data, sent)
  if unlikely(sent != data.len):
    if attempt.state == sendOk: return true
    pending = failedVoidFuture(writeError(attempt))

proc startWrite[T](s: SocketStream, data: T, pending: var CpsVoidFuture) {.inline.} =
  var sent = 0
  if unlikely(s.needsWriteWait(data, sent, pending)):
    when T is string:
      # The ordinary write hook borrows the caller's string. Own only the
      # unsent bytes after returning to a caller free to mutate its copy.
      pending = s.continueWrite(data.substr(sent), 0)
    else:
      pending = s.continueWrite(data, sent)

proc writeAvailable[T](s: SocketStream, data: T): CpsVoidFuture {.inline.} =
  s.startWrite(data, result)
  if result == nil: result = cachedCompletedVoidFuture()

proc socketWrite(stream: AsyncStream, data: string): CpsVoidFuture =
  SocketStream(stream).writeAvailable(data)

let builtInWriteProc: typeof(default(AsyncStream).writeProc) = socketWrite

proc writeStreamOwned*(stream: AsyncStream, data: sink string): CpsVoidFuture =
  ## Flush detached storage. A built-in socket can retain the original
  ## allocation across backpressure. Custom hooks still see ordinary write.
  if stream == nil or stream.closed or stream.writeProc != builtInWriteProc:
    return stream.write(data)
  let s {.cursor.} = SocketStream(stream)
  var sent = 0
  if unlikely(s.needsWriteWait(data, sent, result)):
    return s.continueWrite(move(data), sent)
  if result == nil: result = cachedCompletedVoidFuture()

proc socketWriteBorrowed(stream: AsyncStream, data: pointer, size: int): CpsVoidFuture =
  SocketStream(stream).writeAvailable(BorrowedSpan(data: data, len: size))

when defined(posix):
  proc socketWritevBorrowed(stream: AsyncStream, first: pointer, firstLen: int,
                            second: pointer, secondLen: int): CpsVoidFuture =
    SocketStream(stream).writeAvailable(BorrowedPair(
      first: BorrowedSpan(data: first, len: firstLen),
      second: BorrowedSpan(data: second, len: secondLen)))

let builtInWriteBorrowedProc: typeof(default(AsyncStream).writeBorrowedProc) = socketWriteBorrowed

when defined(posix):
  let builtInWritevBorrowedProc: typeof(default(AsyncStream).writevBorrowedProc) = socketWritevBorrowed

proc startStreamWrite(s: SocketStream, first: string, second: pointer,
                      size: int, pending: var CpsVoidFuture) {.noinline.} =
  # Keep the fallback future and its cleanup here. Overrides can return
  # an existing future or change the next operation's hooks.
  let data = if first.len > 0: unsafeAddr first[0] else: nil
  pending = s.AsyncStream.writevBorrowed(data, first.len, second, size)

proc startSocketWritev*(s: SocketStream, first: string, second: pointer,
                        size: int, pending: var CpsVoidFuture) =
  ## Poll into an empty operation slot. Keep application-supplied overrides
  ## and allocate a write owner only if the socket requires a continuation.
  if pending != nil:
    raise newException(ValueError, "Expected an empty write slot")
  if s != nil and not s.closed and first.len > 0:
    if size <= 0 and s.writeBorrowedProc == builtInWriteBorrowedProc:
      s.startWrite(BorrowedSpan(data: unsafeAddr first[0], len: first.len), pending)
      return
    when defined(posix):
      if size > 0 and second != nil and size <= high(int) - first.len and
          s.writevBorrowedProc == builtInWritevBorrowedProc:
        s.startWrite(BorrowedPair(
          first: BorrowedSpan(data: unsafeAddr first[0], len: first.len),
          second: BorrowedSpan(data: second, len: size)), pending)
        return
  s.startStreamWrite(first, second, size, pending)

proc startPackedOverride(s: SocketStream, data: pointer, size, split: int,
                         pending: var CpsVoidFuture) {.noinline.} =
  # Keep a custom writer's original two ranges, even for adjacent bytes.
  let tail = if split < size: cast[pointer](cast[uint](data) + uint(split)) else: nil
  pending = s.AsyncStream.writevBorrowed(data, split, tail, size - split)

proc startPackedWrite*(s: SocketStream, data: pointer, size, split: int,
                       pending: var CpsVoidFuture) =
  ## A single borrowed range with a known logical boundary for write hooks.
  ## The caller owns the bytes until the pending operation terminates.
  if pending != nil:
    raise newException(ValueError, "Expected an empty write slot")
  if data == nil or split <= 0 or split > size:
    raise newException(ValueError, "Invalid packed write")
  if s != nil and not s.closed and s.writeBorrowedProc == builtInWriteBorrowedProc:
    when defined(posix):
      if split == size or s.writevBorrowedProc == builtInWritevBorrowedProc:
        s.startWrite(BorrowedSpan(data: data, len: size), pending)
        return
    else:
      if split == size:
        s.startWrite(BorrowedSpan(data: data, len: size), pending)
        return
  s.startPackedOverride(data, size, split, pending)

proc initSocketIo*(s: SocketStream, fd: SocketHandle) =
  ## Install shared socket operations on a connected, nonblocking socket.
  s.fd = fd
  s.writeFd = osInvalidSocket
  s.readProc = socketRead
  s.writeProc = socketWrite
  s.writeBorrowedProc = socketWriteBorrowed
  when defined(posix):
    s.writevBorrowedProc = socketWritevBorrowed
  s.readIntoProc = socketReadInto
  s.waitReadableProc = waitReadable

proc closeSocketIo*(s: SocketStream) =
  ## Remove both registrations before the caller closes the underlying socket.
  ## Detach waiters before failing them because their callbacks can run inline.
  let loop = getEventLoop()
  loop.unregister(s.fd)
  if s.writeFd != osInvalidSocket:
    loop.unregister(s.writeFd)
    s.writeFd.close()
    s.writeFd = osInvalidSocket
  let reader = move(s.reader)
  let readable = move(s.readable)
  let writer = move(s.writer)
  if not s.waitingFrame: s.releaseFrame()
  let watch = move(s.readWatch)
  if watch.close != nil: watch.close()
  if s.waitingFrame: s.releaseFrame()
  if reader != nil and not reader.finished:
    reader.fail(newException(ConnectionClosedError, "Socket closed"))
  if readable != nil and not readable.finished:
    readable.fail(newException(ConnectionClosedError, "Socket closed"))
  if writer != nil and not writer.finished:
    writer.fail(newException(ConnectionClosedError, "Socket closed"))

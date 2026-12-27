## Shared nonblocking socket operations for TCP and Unix streams.
## Each direction owns one readiness registration on the stream's event loop.

import std/[nativesockets, os, monotimes, times]
import ./frame_wait
from ../runtime {.all.} as socketDelivery import deliverWorkerCompletion, singleDelivery
when defined(posix):
  from std/posix import IOVec, writev
import ../eventloop
import ../io/[streams, timeouts]
import ./platform

type
  SocketStream* = ref object of AsyncStream
    fd*: SocketHandle
    writeFd: SocketHandle
    reader: CpsFuture[string]
    readable, writer: CpsVoidFuture
    readWatch: ReadWatch
    frameStop: FrameStop
    waitingFrame: bool

  ReadDriver* = proc(done: proc(): bool {.closure.}): bool {.closure.}

  ReadWatch = object
    arm: proc(s: SocketStream, loop: EventLoop, timeoutMs: int,
              frame: Continuation, resume: FrameResume,
              stop: FrameStop, drive: ReadDriver): CpsVoidFuture {.closure.}
    close, withdraw: proc() {.closure.}

proc releaseFrame(s: SocketStream) {.inline.} =
  # After an inline delivery the task may already be waiting on another
  # socket. Only the active wait or our own cached link can be released.
  let stop = move(s.frameStop)
  if stop != nil and (s.waitingFrame or stop.withdraw == s.readWatch.withdraw):
    stop.withdraw = nil
  s.waitingFrame = false

proc isReading(s: SocketStream): bool {.inline.} =
  if s.waitingFrame: s.frameStop.retireIfFinished()
  s.waitingFrame or (s.reader != nil and not s.reader.finished) or
    (s.readable != nil and not s.readable.finished)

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
      if received >= buf.len - received:
        buf.setLen(received)
        fut.completeHandoff(move(buf))
      else:
        fut.completeHandoff(buf[0 ..< received])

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
    # Retain at most twice the size of the result. A tiny reply or
    # EOF should not keep a large receive buffer alive in a future.
    buf.setLen(n)
    if n >= size - n: return completedFutureOwned(move(buf))
    return completedFuture(buf)
  let err = osLastError()
  if not err.waitForIo():
    return failedFuture[string](newException(AsyncIoError, "Read failed: " & osErrorMsg(err)))
  s.continueRead(move(buf))

proc socketReadInto(stream: AsyncStream, buf: pointer, size: int): int =
  let s = SocketStream(stream)
  if s.closed:
    s.readIntoError = newException(ConnectionClosedError, "Socket closed")
    return -2
  if s.isReading():
    s.readIntoError = newException(AsyncIoError, "Read already pending")
    return -2
  let n = s.receive(buf, size)
  if n >= 0: return n
  let err = osLastError()
  if err.waitForIo(): return -1
  s.readIntoError = newException(AsyncIoError, "Read failed: " & osErrorMsg(err))
  -2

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
    s.waitingFrame = true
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

# Convert built-in procedures to their closure types once. Compare both
# the procedure and its environment every time since a hook can change.
let builtInWaitReadable: typeof(default(AsyncStream).waitReadableProc) = waitReadable

proc waitSocketReadable*(s: SocketStream, timeoutMs: int): CpsVoidFuture =
  ## Preserve custom stream hooks and registrations proxied to another loop.
  if s == nil or s.closed or s.waitReadableProc == nil:
    return failedVoidFuture(newException(ConnectionClosedError, "Socket closed"))
  if timeoutMs <= 0:
    return s.waitReadableProc(s)
  if s.waitReadableProc != builtInWaitReadable or getEventLoop().shouldProxyToReactor():
    return withTimeout(s.waitReadableProc(s), timeoutMs)
  waitReadableImpl(s, timeoutMs)

type
  ReadInterest = tuple[stream: SocketStream, timeoutMs: int, drive: ReadDriver]
  ReadPhase = enum
    idleRead       # A callback may rearm before its caller returns.
    armedRead      # The selector and deadline own this one pending wait.
    drivingRead    # A local step temporarily owns the parked frame.
    queuedRead     # Only delivery owns the previous frame and result.

proc newReadWatch(): ReadWatch =
  # All callbacks share one environment for the lifetime of the socket.
  # Only an outstanding registration owns the stream or the reactor.
  var stream: SocketStream
  var reactor: EventLoop
  var waiter: Continuation
  var continuation: FrameResume
  var outcome: ref CatchableError
  var alarm, retired: TimerHandle
  var scheduled, due: MonoTime
  var alarmLoop: pointer
  var phase: ReadPhase
  var driver: ReadDriver
  var periodMs: int

  proc resumeNow(status: ref CatchableError) =
    # Release the slot before resuming. The same connection can rearm
    # inside resume, including when a current-thread loop runs it inline.
    assert phase in {drivingRead, queuedRead}
    assert waiter != nil and continuation != nil
    driver = nil
    let frame = move(waiter)
    let resume = continuation
    continuation = nil
    phase = idleRead
    try:
      resume(frame, status)
    finally:
      # Only a synchronous rearm can reuse this deadline. A completed
      # frame, a pending write or a suspended handler must not leave the
      # reactor with an idle timer after the readiness was consumed.
      if phase != armedRead:
        if stream != nil and not stream.waitingFrame: stream.releaseFrame()
        stream = nil
        reactor = nil
        alarm.cancel()

  proc deliver() =
    resumeNow(move(outcome))

  proc detach(next: ReadPhase, keepLink = false) =
    assert phase == armedRead and stream.waitingFrame and stream.frameStop != nil
    phase = next
    if keepLink: stream.waitingFrame = false
    else: stream.releaseFrame()

  proc withdraw() =
    if phase != armedRead: return
    detach(idleRead)
    driver = nil
    alarm.cancel()
    reactor.unregister(stream.fd)
    continuation = nil
    stream = nil
    reactor = nil
    waiter = nil

  template hasDispatcher(rt: CpsRuntime): bool =
    not reactor.mtActive and rt != nil and rt.callbackDispatcher != nil

  proc finish(status: ref CatchableError) =
    let rt {.cursor.} = reactor.ownerRuntime
    let dispatched = hasDispatcher(rt)
    detach(queuedRead)
    stream = nil
    reactor = nil
    outcome = status
    # The read slot and interest have already been released. By default
    # handle readiness before the next poll sees the level-triggered fd.
    # Workers still defer timer and close callbacks until cleanup finishes.
    if dispatched:
      # A current-thread runtime can install a dispatcher after arming.
      # Keep the waiter alive and retire the deadline before handing off.
      alarm.cancel()
      rt.callbackDispatcher(singleDelivery(deliver))
    else:
      deliverWorkerCompletion(deliver)

  proc expired() =
    alarm = default(TimerHandle)
    if phase != armedRead: return
    if due > getMonoTime():
      # The next wait started later. Move the deadline only when the
      # previous alarm actually fires instead of churning the timer heap.
      scheduled = due
      alarm = reactor.registerTimerAt(scheduled, expired)
      return
    reactor.unregister(stream.fd)
    finish(newException(TimeoutError, "Operation timed out"))

  template setDeadline(loop: EventLoop, timeoutMs: int, start: untyped) =
    if timeoutMs > 0:
      due = start + initDuration(milliseconds = timeoutMs)
      if alarm.isCancelled or due < scheduled or alarmLoop != cast[pointer](loop):
        scheduled = due
        alarmLoop = cast[pointer](loop)
        # A handler that yields and resumes in the same loop turn can
        # rearm before the heap has dropped the previous cancelled timer.
        alarm.cancel()
        swap(alarm, retired)
        loop.replaceTimerAt(alarm, scheduled, expired)
    else:
      alarm.cancel()

  proc ready()

  proc armFailure(err: ref CatchableError): ref AsyncIoError {.noinline.} =
    newException(AsyncIoError, "Cannot wait for socket input: " & err.msg)

  proc tryReadAgain(): bool =
    # Keep the frame parked for exactly one synchronous service turn.
    # During that turn this wait owns no selector interest or read slot.
    # A nested read (including a reentrant poll) uses the fallback path.
    assert phase == drivingRead and stream != nil and not stream.waitingFrame
    let stop {.cursor.} = stream.frameStop
    if stop == nil or stop.done == nil or stop.done(): return
    var failure: ref CatchableError
    runInlineIfLocal(waiter):
      try:
        # Delivery owns waiter throughout the drive. The suspended
        # frame in turn owns its stop, even if the socket closes.
        if not driver(stop.done) or stop.done(): return
        if stream.closed or stream.waitReadableProc != builtInWaitReadable or
            stream.isReading() or stream.frameStop != stop or
            stop.withdraw != stream.readWatch.withdraw or
            not reactor.isCurrentEventLoop() or
            not reactor.isCurrentThreadOwner() or
            hasDispatcher(reactor.ownerRuntime) or
            (reactor.mtActive and not localFutureDefaultEnabled()):
          return
        let start = if periodMs > 0: getMonoTime() else: default(MonoTime)
        setDeadline(reactor, periodMs, start)
        try:
          reactor.rearmReadWatch(stream.fd, ready, start)
          stream.waitingFrame = true
          phase = armedRead
          return true
        except CatchableError as err:
          failure = armFailure(err)
      except CatchableError as err:
        failure = err
    if failure != nil:
      alarm.cancel()
      resumeNow(failure)
      return true

  proc ready() =
    if phase != armedRead: return
    reactor.disarmReadWatch(stream.fd)
    if hasDispatcher(reactor.ownerRuntime):
      finish(nil)
    else:
      # An immediate handoff can reuse both owners on rearm. Publish the
      # empty read slot before resuming the waiter on this stack.
      if driver == nil:
        detach(queuedRead, true)
      else:
        detach(drivingRead, true)
        if tryReadAgain(): return
      resumeNow(nil)

  proc endWatch() =
    alarm.cancel()
    if phase == armedRead:
      finish(newException(ConnectionClosedError, "Socket closed"))

  proc arm(s: SocketStream, loop: EventLoop, timeoutMs: int,
           frame: Continuation, resume: FrameResume,
           stop: FrameStop, drive: ReadDriver): CpsVoidFuture =
    # A pinned callback or active driver owns this delivery. A nested
    # reader gets its own future and cannot overwrite the parked frame.
    if phase in {drivingRead, queuedRead}: return waitReadableImpl(s, timeoutMs, stop)
    assert phase == idleRead and waiter == nil and not s.waitingFrame
    setDeadline(loop, timeoutMs, getMonoTime())
    try:
      loop.armReadWatch(s.fd, ready)
    except CatchableError as err:
      alarm.cancel()
      return failedVoidFuture(armFailure(err))
    waiter = frame
    continuation = resume
    driver = drive
    periodMs = timeoutMs
    if stream != s: stream = s
    if reactor != loop: reactor = loop
    phase = armedRead
    if s.frameStop != stop or stop.withdraw != s.readWatch.withdraw:
      s.releaseFrame()
      s.frameStop = stop
      stop.withdraw = s.readWatch.withdraw
    s.waitingFrame = true

  ReadWatch(arm: arm, close: endWatch, withdraw: withdraw)

proc armRead(ctx: ReadInterest, frame: Continuation,
             resume: FrameResume, slot: var FrameStop): CpsVoidFuture {.nimcall.} =
  let s {.cursor.} = ctx.stream
  # A custom stream may return a future shared by other readers.
  if s == nil or s.closed or s.waitReadableProc != builtInWaitReadable:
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
      return s.readWatch.arm(s, loop, ctx.timeoutMs, frame, resume, slot, ctx.drive)
  waitReadableImpl(s, ctx.timeoutMs, slot)

proc socketReadableFrame*(s: SocketStream, timeoutMs: int,
                          drive: ReadDriver = nil): OwnedFrameWait[ReadInterest] =
  ## Arm on await. Nothing is registered until the frame is available.
  OwnedFrameWait[ReadInterest](context: (s, timeoutMs, drive), arm: armRead)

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

proc socketWriteHandle*(s: SocketStream): SocketHandle =
  ## The selector has one callback per descriptor. Give writes their own
  ## descriptor only after hitting backpressure, preserving the read wait.
  if s.closed:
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

proc continueWrite[T](s: SocketStream, data: T, offset: int): CpsVoidFuture =
  ## Only a blocked write needs to retain state and a resume closure.
  ## Owned strings are captured here. Borrowed spans keep their original
  ## contract: the caller holds the bytes until the write completes.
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

proc startWrite[T](s: SocketStream, data: T, pending: var CpsVoidFuture) {.inline.} =
  if s.isWriting():
    pending = failedVoidFuture(newException(AsyncIoError, "Write already pending"))
    return
  var sent = 0
  let attempt = s.sendAvailable(data, sent)
  if attempt.state != sendOk:
    pending = failedVoidFuture(writeError(attempt))
  elif sent != data.len:
    pending = s.continueWrite(data, sent)

proc writeAvailable[T](s: SocketStream, data: T): CpsVoidFuture {.inline.} =
  s.startWrite(data, result)
  if result == nil: result = cachedCompletedVoidFuture()

proc socketWrite(stream: AsyncStream, data: string): CpsVoidFuture =
  SocketStream(stream).writeAvailable(data)

proc socketWriteBorrowed(stream: AsyncStream, data: pointer, size: int): CpsVoidFuture =
  SocketStream(stream).writeAvailable(BorrowedSpan(data: data, len: size))

when defined(posix):
  proc socketWritevBorrowed(stream: AsyncStream, first: pointer, firstLen: int,
                            second: pointer, secondLen: int): CpsVoidFuture =
    SocketStream(stream).writeAvailable(BorrowedPair(
      first: BorrowedSpan(data: first, len: firstLen),
      second: BorrowedSpan(data: second, len: secondLen)))

let builtInWriteBorrowed: typeof(default(AsyncStream).writeBorrowedProc) =
  socketWriteBorrowed
when defined(posix):
  let builtInWritevBorrowed: typeof(default(AsyncStream).writevBorrowedProc) =
    socketWritevBorrowed

proc startSocketWritev*(s: SocketStream, first: string, second: pointer,
                        size: int, pending: var CpsVoidFuture) =
  ## Poll into an empty operation slot. Keep application-supplied overrides
  ## and allocate a write owner only if the socket requires a continuation.
  if pending != nil:
    raise newException(ValueError, "Expected an empty write slot")
  if s != nil and not s.closed and first.len > 0:
    if size <= 0 and s.writeBorrowedProc == builtInWriteBorrowed:
      s.startWrite(BorrowedSpan(data: unsafeAddr first[0], len: first.len), pending)
      return
    when defined(posix):
      if size > 0 and second != nil and size <= high(int) - first.len and
          s.writevBorrowedProc == builtInWritevBorrowed:
        s.startWrite(BorrowedPair(
          first: BorrowedSpan(data: unsafeAddr first[0], len: first.len),
          second: BorrowedSpan(data: second, len: size)), pending)
        return
  let data = if first.len > 0: unsafeAddr first[0] else: nil
  pending = s.AsyncStream.writevBorrowed(data, first.len, second, size)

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

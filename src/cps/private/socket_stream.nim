## Shared nonblocking socket operations for TCP and Unix streams.
## Each direction owns one readiness registration on the stream's event loop.

import std/[nativesockets, os]
when defined(posix):
  from std/posix import fcntl, F_DUPFD_CLOEXEC, IOVec, writev
import ../eventloop
import ../io/[streams, timeouts]
import ./platform

type
  SocketStream* = ref object of AsyncStream
    fd*: SocketHandle
    writeFd: SocketHandle
    reader: CpsFuture[string]
    readable, writer: CpsVoidFuture

proc isReading(s: SocketStream): bool {.inline.} =
  (s.reader != nil and not s.reader.finished) or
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
  # A signal can interrupt recv before it reads any bytes. Retry immediately
  # without failing the peer or waiting for another readiness notification.
  while true:
    result = recv(s.fd, buf, size.cint, 0'i32)
    if result >= 0 or not osLastError().isInterrupted: return

proc continueRead(s: SocketStream, buffer: sink string): CpsFuture[string] =
  # A blocked read retains its buffer until completion or cancellation.
  var buf = move(buffer)
  let loop = getEventLoop()
  let local = not loop.shouldProxyToReactor()
  let fut = newCpsFuture[string]()
  fut.pinFutureRuntime()
  s.reader = fut

  proc ready() =
    if s.closed or s.reader != fut: return
    s.consumeRead(loop, fut, local)
    if fut.finished: return
    let received = s.receive(addr buf[0], buf.len)
    if received < 0:
      let err = osLastError()
      if err.isWouldBlock():
        loop.registerRead(s.fd, ready)
        return
      s.reader = nil
      fut.fail(newException(AsyncIoError, "Read failed: " & osErrorMsg(err)))
    else:
      s.reader = nil
      buf.setLen(received)
      fut.complete(buf)

  loop.registerRead(s.fd, ready)
  fut.addFailureCallback(proc() =
    if fut.isCancelled and s.reader == fut:
      s.reader = nil
      if not s.closed and s.readable == nil: loop.unregister(s.fd)
  )
  fut

proc socketRead(stream: AsyncStream, size: int): CpsFuture[string] =
  let s = SocketStream(stream)
  if s.isReading():
    return failedFuture[string](newException(AsyncIoError, "Read already pending"))

  var buf = newString(size)
  let n = s.receive(addr buf[0], size)
  if n >= 0:
    buf.setLen(n)
    return completedFuture(buf)
  let err = osLastError()
  if not err.isWouldBlock():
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
  if err.isWouldBlock(): return -1
  s.readIntoError = newException(AsyncIoError, "Read failed: " & osErrorMsg(err))
  -2

proc waitReadableImpl(s: SocketStream, timeoutMs: int): CpsVoidFuture =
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
  if timeoutMs > 0:
    # Both callbacks belong to this reactor. A previous deadline must never
    # consume a replacement wait, even if cancellation cleanup is deferred.
    deadline = loop.registerTimer(timeoutMs, proc() =
      if fut.finished or s.closed or s.readable != fut: return
      loop.unregister(s.fd)
      s.readable = nil
      fut.fail(newException(TimeoutError, "Operation timed out"))
    )
  loop.registerRead(s.fd, proc() =
    if s.closed or s.readable != fut: return
    deadline.cancel()
    s.consumeRead(loop, fut, local)
    s.readable = nil
    if not fut.finished: fut.complete()
  )
  fut.addFailureCallback(proc() =
    deadline.cancel()
    if fut.isCancelled and s.readable == fut:
      s.readable = nil
      if not s.closed and s.reader == nil: loop.unregister(s.fd)
  )
  fut

proc waitReadable(stream: AsyncStream): CpsVoidFuture =
  waitReadableImpl(SocketStream(stream), 0)

proc waitSocketReadable*(s: SocketStream, timeoutMs: int): CpsVoidFuture =
  ## Preserve custom stream hooks and registrations proxied to another loop.
  if s == nil or s.closed or s.waitReadableProc == nil:
    return failedVoidFuture(newException(ConnectionClosedError, "Socket closed"))
  if timeoutMs <= 0:
    return s.waitReadableProc(s)
  if s.waitReadableProc != waitReadable or getEventLoop().shouldProxyToReactor():
    return withTimeout(s.waitReadableProc(s), timeoutMs)
  waitReadableImpl(s, timeoutMs)

proc socketWriteHandle*(s: SocketStream): SocketHandle =
  ## The selector has one callback per descriptor. Give writes their own
  ## descriptor only after hitting backpressure, preserving the read wait.
  if s.closed:
    raise newException(ConnectionClosedError, "Socket closed")
  when defined(posix):
    if s.writeFd == osInvalidSocket:
      let fd = fcntl(s.fd.cint, F_DUPFD_CLOEXEC, 0.cint)
      if fd < 0:
        raise newException(AsyncIoError, "Cannot register socket writer: " &
          osErrorMsg(osLastError()))
      s.writeFd = SocketHandle(fd)
    s.writeFd
  else:
    s.fd

proc waitWritable*(s: SocketStream, fut: CpsVoidFuture, resume: proc() {.closure.}) =
  ## Await the next opportunity to continue the pending write. Cancellation
  ## must never remove a newer write registered by a completion callback.
  let loop = getEventLoop()
  var fd: SocketHandle
  try:
    fd = s.socketWriteHandle()
  except AsyncIoError as err:
    fut.fail(err)
    return
  if s.writer != fut:
    s.writer = fut
    fut.addCallback(proc() =
      if s.writer == fut:
        s.writer = nil
        if not s.closed and fut.isCancelled: loop.unregister(fd)
    )
  loop.registerWrite(fd, proc() =
    if s.closed or s.writer != fut: return
    loop.disarm(fd)
    if not fut.finished: resume()
  )

type BorrowedSpan = object
  data: pointer
  len: int

proc sendPart(s: SocketStream, data: string, offset: int): int {.inline.} =
  send(s.fd, unsafeAddr data[offset], (data.len - offset).cint, 0'i32)

proc at(span: BorrowedSpan, offset: int): pointer {.inline.} =
  cast[pointer](cast[uint](span.data) + uint(offset))

proc sendPart(s: SocketStream, data: BorrowedSpan, offset: int): int {.inline.} =
  send(s.fd, data.at(offset), (data.len - offset).cint, 0'i32)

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

proc sendAvailable[T](s: SocketStream, data: T, sent: var int): ref AsyncIoError {.inline.} =
  ## A short count with no error means the socket needs a write wait.
  while sent < data.len:
    let n = s.sendPart(data, sent)
    if n < 0:
      let err = osLastError()
      if err.isWouldBlock(): return
      return newException(AsyncIoError, "Write failed: " & osErrorMsg(err))
    if n == 0:
      return newException(ConnectionClosedError, "Connection closed during write")
    sent += n

proc continueWrite[T](s: SocketStream, data: T, offset: int): CpsVoidFuture =
  ## Only a blocked write needs to retain state and a resume closure.
  ## Owned strings are captured here. Borrowed spans keep their original
  ## contract: the caller holds the bytes until the write completes.
  var sent = offset
  let fut = newCpsVoidFuture()
  fut.pinFutureRuntime()
  proc resumeWrite() =
    let err = s.sendAvailable(data, sent)
    if err != nil:
      fut.fail(err)
    elif sent == data.len:
      fut.complete()
    else:
      s.waitWritable(fut, resumeWrite)
  s.waitWritable(fut, resumeWrite)
  fut

proc writeAvailable[T](s: SocketStream, data: T): CpsVoidFuture {.inline.} =
  if s.isWriting():
    return failedVoidFuture(newException(AsyncIoError, "Write already pending"))
  var sent = 0
  let err = s.sendAvailable(data, sent)
  if err != nil: return failedVoidFuture(err)
  if sent == data.len: return cachedCompletedVoidFuture()
  s.continueWrite(data, sent)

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
  if reader != nil and not reader.finished:
    reader.fail(newException(ConnectionClosedError, "Socket closed"))
  if readable != nil and not readable.finished:
    readable.fail(newException(ConnectionClosedError, "Socket closed"))
  if writer != nil and not writer.finished:
    writer.fail(newException(ConnectionClosedError, "Socket closed"))

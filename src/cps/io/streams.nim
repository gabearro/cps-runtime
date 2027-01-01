## CPS I/O Streams
##
## Provides the base stream abstraction and error types for the CPS I/O library.
## AsyncStream uses proc-field vtable dispatch (matching the Continuation.fn pattern).
## BufferStream is an in-memory stream for testing and piping.

import std/deques
import ../runtime
import ../eventloop

type
  AsyncIoError* = object of CatchableError
  IoError* {.deprecated: "Use AsyncIoError instead".} = AsyncIoError
  ConnectionClosedError* = object of AsyncIoError
  TimeoutError* = object of AsyncIoError

  AsyncStream* = ref object of RootObj
    ## Base stream with optional borrowed I/O hooks. The caller must keep
    ## both input spans alive until a borrowed write finishes.
    ##
    ## Buffered readers can use `readIntoProc` to fill existing storage.
    ## A positive result is the number of bytes read. Zero indicates EOF,
    ## −1 asks the reader to wait for readiness and smaller values report
    ## an error. The provider can supply its cause in `readIntoError`.
    ## The reader takes the error before rearming. Without these hooks it
    ## uses the allocating `read` path.
    # Keep the allocating and close operations together. A readiness
    # turn uses the borrowed hooks and closed flag next to the socket
    # state in derived streams. The hooks stay independently mutable.
    readProc*: proc(s: AsyncStream, size: int): CpsFuture[string]
    writeProc*: proc(s: AsyncStream, data: string): CpsVoidFuture
    closeProc*: proc(s: AsyncStream)
    readIntoError*: ref AsyncIoError
    writeBorrowedProc*: proc(s: AsyncStream, data: pointer,
                             size: int): CpsVoidFuture
    writevBorrowedProc*: proc(s: AsyncStream, first: pointer, firstLen: int,
                              second: pointer, secondLen: int): CpsVoidFuture
    readIntoProc*: proc(s: AsyncStream, buf: pointer, size: int): int
    waitReadableProc*: proc(s: AsyncStream): CpsVoidFuture
    closed*: bool

# ============================================================
# Stream dispatch procs
# ============================================================

proc read*(s: AsyncStream, size: int): CpsFuture[string] =
  ## Read up to `size` bytes from the stream. Returns "" on EOF.
  if s == nil:
    return failedFuture[string](newException(AsyncIoError, "Cannot read from nil stream"))
  if s.closed:
    return failedFuture[string](newException(AsyncIoError, "Cannot read from closed stream"))
  if s.readProc == nil:
    return failedFuture[string](newException(AsyncIoError, "Stream does not support reading"))
  if size < 0:
    return failedFuture[string](newException(ValueError, "Negative read size"))
  if size == 0: return completedFuture("")
  s.readProc(s, size)

proc write*(s: AsyncStream, data: string): CpsVoidFuture =
  ## Write `data` to the stream.
  if s == nil:
    return failedVoidFuture(newException(AsyncIoError, "Cannot write to nil stream"))
  if s.closed:
    return failedVoidFuture(newException(AsyncIoError, "Cannot write to closed stream"))
  if s.writeProc == nil:
    return failedVoidFuture(newException(AsyncIoError, "Stream does not support writing"))
  s.writeProc(s, data)

proc writeBorrowed*(s: AsyncStream, data: pointer,
                    size: int): CpsVoidFuture =
  ## Write borrowed bytes. `data` must remain valid until the future completes.
  if s == nil:
    return failedVoidFuture(newException(AsyncIoError, "Cannot write to nil stream"))
  if s.closed:
    return failedVoidFuture(newException(AsyncIoError, "Cannot write to closed stream"))
  if size <= 0:
    return cachedCompletedVoidFuture()
  if data == nil:
    return failedVoidFuture(newException(ValueError, "Missing write buffer"))
  if s.writeBorrowedProc != nil:
    return s.writeBorrowedProc(s, data, size)
  var owned = newString(size)
  copyMem(addr owned[0], data, size)
  s.write(owned)

proc writevBorrowed*(s: AsyncStream, first: pointer, firstLen: int,
                     second: pointer, secondLen: int): CpsVoidFuture =
  ## Write two borrowed spans as one logical operation.
  if s == nil:
    return failedVoidFuture(newException(AsyncIoError, "Cannot write to nil stream"))
  if s.closed:
    return failedVoidFuture(newException(AsyncIoError, "Cannot write to closed stream"))
  if secondLen <= 0: return s.writeBorrowed(first, firstLen)
  if firstLen <= 0: return s.writeBorrowed(second, secondLen)
  if first == nil or second == nil or firstLen > high(int) - secondLen:
    return failedVoidFuture(newException(ValueError, "Invalid write buffers"))
  if s.writevBorrowedProc != nil:
    return s.writevBorrowedProc(s, first, firstLen, second, secondLen)
  var owned = newString(firstLen + secondLen)
  copyMem(addr owned[0], first, firstLen)
  copyMem(addr owned[firstLen], second, secondLen)
  s.write(owned)

proc close*(s: AsyncStream) =
  ## Close the stream.
  if s != nil and not s.closed:
    s.closed = true
    if s.closeProc != nil:
      s.closeProc(s)

# ============================================================
# BufferStream - in-memory stream for testing and piping
# ============================================================

type
  BufferWaiter = object
    size: int
    future: CpsFuture[string]

  BufferStream* = ref object of AsyncStream
    buffer: string
    pos: int
    waiters: Deque[BufferWaiter]
    eofSignaled: bool

proc bufferAvail(bs: BufferStream): int {.inline.} =
  bs.buffer.len - bs.pos

proc consumeBuffer(bs: BufferStream, size: int): string =
  ## Consume up to `size` bytes from the buffer. Compacts when half consumed.
  let avail = bs.bufferAvail
  let toRead = min(size, avail)
  # Detach the storage before completing a waiter. Its callback may write
  # to this stream immediately, while the result is still being observed.
  if bs.pos == 0 and toRead == avail:
    return move(bs.buffer)
  result = bs.buffer[bs.pos ..< bs.pos + toRead]
  bs.pos += toRead
  if bs.pos > 0 and bs.pos >= bs.buffer.len div 2:
    bs.buffer = bs.buffer[bs.pos .. ^1]
    bs.pos = 0

proc tryWakeWaiters(bs: BufferStream) =
  ## Try to fulfill pending read waiters from the buffer.
  while bs.waiters.len > 0:
    if bs.bufferAvail == 0 and not bs.eofSignaled and
        not bs.waiters[0].future.finished:
      break
    let waiter = bs.waiters.popFirst()
    # Reserve the waiter before consuming bytes. A concurrent cancellation
    # that wins this race must leave those bytes for the next reader.
    if waiter.future.tryClaimHandoff():
      waiter.future.completeHandoff(bs.consumeBuffer(waiter.size))

proc bufferStreamRead(s: AsyncStream, size: int): CpsFuture[string] =
  let bs = BufferStream(s)
  if bs.bufferAvail > 0:
    return completedFutureOwned(bs.consumeBuffer(size))
  if bs.eofSignaled:
    return completedFuture("")
  let fut = newCpsFuture[string]()
  bs.tryWakeWaiters()  # discard cancelled waiters even when no data arrived
  bs.waiters.addLast(BufferWaiter(size: size, future: fut))
  fut

proc bufferStreamWrite(s: AsyncStream, data: string): CpsVoidFuture =
  let bs = BufferStream(s)
  if bs.closed or bs.eofSignaled:
    return failedVoidFuture(newException(AsyncIoError, "Cannot write to closed/EOF stream"))
  bs.buffer.add(data)
  bs.tryWakeWaiters()
  completedVoidFuture()

proc bufferStreamClose(s: AsyncStream) =
  let bs = BufferStream(s)
  bs.eofSignaled = true
  bs.tryWakeWaiters()

proc newBufferStream*(): BufferStream =
  ## Create an in-memory stream for testing and piping.
  result = BufferStream(
    closed: false,
    buffer: "",
    pos: 0,
    eofSignaled: false
  )
  result.readProc = bufferStreamRead
  result.writeProc = bufferStreamWrite
  result.closeProc = bufferStreamClose

proc signalEof*(bs: BufferStream) =
  ## Signal that no more data will be written.
  ## Completes all waiting readers with "".
  bs.eofSignaled = true
  bs.tryWakeWaiters()

# ============================================================
# PrefixedStream - replays prefix data before inner stream
# ============================================================

type
  PrefixedStream* = ref object of AsyncStream
    inner*: AsyncStream
    prefix: string
    prefixPos: int

proc prefixedStreamRead(s: AsyncStream, size: int): CpsFuture[string] =
  let ps = PrefixedStream(s)
  let remaining = ps.prefix.len - ps.prefixPos
  if remaining > 0:
    let n = min(size, remaining)
    if ps.prefixPos == 0 and n == remaining:
      return completedFutureOwned(move(ps.prefix))
    let data = ps.prefix[ps.prefixPos ..< ps.prefixPos + n]
    ps.prefixPos += n
    if ps.prefixPos == ps.prefix.len:
      reset(ps.prefix)
      ps.prefixPos = 0
    return completedFutureOwned(data)
  ps.inner.read(size)

proc prefixedStreamWrite(s: AsyncStream, data: string): CpsVoidFuture =
  PrefixedStream(s).inner.write(data)

proc prefixedStreamClose(s: AsyncStream) =
  PrefixedStream(s).inner.close()

proc newPrefixedStream*(inner: AsyncStream, prefix: string): PrefixedStream =
  ## Wrap a stream with prefix data that is read first.
  ## After the prefix is consumed, reads pass through to the inner stream.
  result = PrefixedStream(inner: inner, prefix: prefix, prefixPos: 0)
  result.readProc = prefixedStreamRead
  result.writeProc = prefixedStreamWrite
  result.closeProc = prefixedStreamClose

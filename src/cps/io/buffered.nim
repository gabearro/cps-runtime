## CPS I/O Buffered
##
## Provides BufferedReader and BufferedWriter that wrap any AsyncStream
## with application-level buffering for efficient line-oriented and
## chunked I/O.

from std/strutils import find
when not (defined(js) or defined(nimdoc) or defined(nimscript)):
  from system/ansi_c import c_memchr
import ../runtime
import ../eventloop
import ./streams
when not (defined(js) or defined(nimdoc) or defined(nimscript)):
  from ../private/socket_stream import readIntoStream, writeStreamOwned

# ============================================================
# BufferedReader
# ============================================================

type
  BufferFillPoll* = enum
    ## Result of a non-blocking buffered read attempt.
    bfpWouldBlock, bfpData, bfpEof, bfpError, bfpUnsupported

  BufferedReader* = ref object
    stream*: AsyncStream
    buf: string
    pos: int       ## Current read position in buf
    cap: int       ## Valid data end in buf
    bufSize: int   ## Chunk size for reads
    eof: bool
    generation: uint64

proc newBufferedReader*(stream: AsyncStream, bufSize: int = 8192): BufferedReader =
  ## Create a new buffered reader.
  let initialSize = max(1, bufSize)
  BufferedReader(
    stream: stream,
    buf: newString(initialSize),
    pos: 0,
    cap: 0,
    bufSize: initialSize,
    generation: 1,
    eof: false
  )

proc available*(br: BufferedReader): int {.inline.} =
  ## Return the number of unread bytes currently held by the reader.
  br.cap - br.pos

proc bufferData*(br: BufferedReader): ptr UncheckedArray[char] {.inline.} =
  ## Borrow the start of the unread buffer. The pointer remains valid until a
  ## subsequent fill/consume operation. Protocol parsers should retain offsets
  ## while filling and form views only once the complete message is buffered.
  if br.available > 0:
    cast[ptr UncheckedArray[char]](addr br.buf[br.pos])
  else:
    nil

proc startGeneration*(br: BufferedReader): uint64 {.inline.} =
  ## A nonzero value identifies the same start of the storage on this
  ## reader until it grows or is handed off. Never infer contents from
  ## this value. A parser must validate bytes and lengths on every fill.
  ## Unread data starting at a pipeline offset always returns zero.
  if br.pos == 0: br.generation else: 0'u64

proc changeStorage(br: BufferedReader) {.inline.} =
  # Never recycle a generation. Zero disables reuse permanently.
  if br.generation != 0: inc br.generation

proc bufferedChar*(br: BufferedReader, offset: int): char {.inline.} =
  ## Read at an offset relative to the first unread byte.
  br.buf[br.pos + offset]

proc consumeBuffered*(br: BufferedReader, count: int) {.inline.} =
  ## Consume bytes previously inspected through `bufferData`/`bufferedChar`.
  assert count >= 0 and count <= br.available
  let next = br.pos + count
  if next == br.cap:
    br.pos = 0
    br.cap = 0
  else:
    br.pos = next

proc atEof*(br: BufferedReader): bool {.inline.} =
  ## Returns true if the underlying stream has reached EOF and no buffered data remains.
  br.eof and br.available == 0

proc extract(br: BufferedReader, count: int): string {.inline.} =
  ## Extract `count` bytes from the buffer at the current position and advance.
  when declared(newStringUninit):
    result = newStringUninit(count)
  else:
    result = newString(count)
  if count > 0:
    copyMem(addr result[0], addr br.buf[br.pos], count)
  br.pos += count

proc takeBuffer(br: BufferedReader, count: int): string {.inline.} =
  # Transfer a complete chunk starting at zero. The next fill allocates
  # fresh storage, so any parser's cached generation is now invalid.
  assert br.pos == 0 and count >= 0 and count <= br.cap
  br.changeStorage()
  result = move(br.buf)
  result.setLen(count)
  br.cap = 0

proc extractRemaining(br: BufferedReader): string {.inline.} =
  ## Extract all remaining buffered data.
  if br.pos == 0 and br.cap > 0 and br.cap >= br.buf.len - br.cap:
    return br.takeBuffer(br.cap)
  br.extract(br.available)

proc drainBuffer*(br: BufferedReader): string =
  ## Return any unconsumed buffered data and reset the buffer.
  ## Useful when switching from buffered header reading to raw stream processing.
  br.extractRemaining()

proc compact(br: BufferedReader) {.inline.} =
  ## Shift unread data to the front of the buffer.
  if br.pos > 0:
    let avail = br.available
    if avail > 0:
      moveMem(addr br.buf[0], addr br.buf[br.pos], avail)
    br.pos = 0
    br.cap = avail

proc ensureSpace(br: BufferedReader) {.inline.} =
  ## Ensure buffer has room for at least bufSize bytes after cap.
  if br.buf.len - br.cap < br.bufSize:
    br.changeStorage()
    br.buf.setLen(br.cap + br.bufSize)

proc prepareAppend(br: BufferedReader) {.noinline.} =
  br.compact()
  if br.stream.readIntoProc != nil: br.ensureSpace()

proc pollIntoSpace(br: BufferedReader, offset: int): BufferFillPoll {.inline.} =
  # The caller has reserved a complete chunk starting at offset. Look up
  # the live stream and its current hook on every fill. Only a successful
  # read publishes data, including after a custom hook runs recursively.
  if br.stream.readIntoProc == nil: return bfpUnsupported
  when declared(readIntoStream):
    let n = readIntoStream(br.stream, addr br.buf[offset], br.bufSize)
  else:
    let n = br.stream.readIntoProc(br.stream, addr br.buf[offset], br.bufSize)
  if n > 0:
    br.cap += n
    bfpData
  elif n == 0:
    br.eof = true
    bfpEof
  elif n == -1:
    bfpWouldBlock
  else:
    bfpError

proc pollFillBuffer*(br: BufferedReader): BufferFillPoll =
  ## Attempt one non-blocking, zero-copy fill without registering readiness.
  ## Protocol drivers can inspect buffered data between retries and defer all
  ## future/callback allocation until the socket actually needs to wait.
  if br.eof:
    return bfpEof
  # A reader that just transferred a full header block can be
  # empty without any storage. Give it a new chunk before reading.
  if br.cap != 0 or br.buf.len < br.bufSize: br.prepareAppend()
  br.pollIntoSpace(br.cap)

proc tryPollEmpty*(br: BufferedReader, outcome: var BufferFillPoll): bool {.inline.} =
  ## Attempt one fill of an idle reader with existing storage. False means
  ## no attempt was made and outcome is untouched. In particular, leave
  ## buffered input and any storage repair to the ordinary parser.
  if unlikely(br.cap != 0 or br.buf.len < br.bufSize): return false
  assert br.pos == 0
  outcome = if br.eof: bfpEof else: br.pollIntoSpace(0)
  true

proc takeFillError*(br: BufferedReader): ref streams.AsyncIoError =
  ## Consume the transport's explanation for bfpError. Streams that only
  ## return a negative status keep the original generic diagnostic.
  result = move(br.stream.readIntoError)
  if result == nil:
    result = newException(streams.AsyncIoError, "Read failed")

proc fillWhenReadable(br: BufferedReader): CpsFuture[bool] =
  # Capture the pending operation only for a transport with readiness.
  let fut = newCpsFuture[bool]()
  var waitFut: CpsVoidFuture
  proc arm()
  proc ready() =
    if fut.finished: return
    if waitFut.hasError():
      fut.fail(waitFut.getError())
      return
    br.ensureSpace()
    let n = br.stream.readIntoProc(br.stream, addr br.buf[br.cap], br.bufSize)
    if n > 0:
      br.cap += n
      fut.complete(true)
    elif n == 0:
      br.eof = true
      fut.complete(false)
    elif n == -1:
      # Readiness is a hint. A stale event is not EOF, and a stream that
      # completes its readiness future inline must not recurse indefinitely.
      scheduleCallback(arm)
    else:
      fut.fail(br.takeFillError())

  proc arm() =
    if fut.finished: return
    waitFut = br.stream.waitReadableProc(br.stream)
    waitFut.addCallback(ready)

  arm()
  if not fut.finished:
    fut.addFailureCallback(proc() =
      if fut.isCancelled: waitFut.cancel()
    )
  result = fut

template readAfterFill(br, fut, consume: untyped) =
  # Keep a single cancellation link to the current in-flight fill. A timeout
  # must stop the read before the next record arrives, without consuming any
  # bytes already buffered. Synchronous fills iterate instead of recursing.
  var pending: CpsFuture[bool]
  proc advance() =
    if fut.finished: return
    var fill = pending
    while true:
      if fill == nil:
        fill = br.fillBuffer()
        if not fill.finished:
          if pending == nil:
            fut.addFailureCallback(proc() =
              if fut.isCancelled: pending.cancel()
            )
          pending = fill
          fill.addCallback(advance)
          return
      if fill.hasError():
        fut.fail(fill.getError())
        return
      consume
      fill = nil
  advance()

proc appendReadData(br: BufferedReader, data: string) {.inline.} =
  let needed = br.cap + data.len
  if needed > br.buf.len:
    br.changeStorage()
    br.buf.setLen(needed)
  copyMem(addr br.buf[br.cap], unsafeAddr data[0], data.len)
  br.cap += data.len

proc finishPendingFill(br: BufferedReader, source: sink CpsFuture[string]): CpsFuture[bool] =
  # Keep the fallback callback environment off synchronous fills.
  let streamFut = move(source)
  let fut = newCpsFuture[bool]()
  fut.addFailureCallback(proc() =
    if fut.isCancelled: streamFut.cancel()
  )
  streamFut.addCallback(proc() =
    if fut.finished: return
    if streamFut.hasError():
      fut.fail(streamFut.getError())
    else:
      let data {.cursor.} = streamFut.readBorrowed()
      if data.len == 0:
        br.eof = true
        fut.complete(false)
      else:
        br.appendReadData(data)
        fut.complete(true)
  )
  result = fut

proc waitFillBuffer*(br: BufferedReader): CpsFuture[bool] =
  ## Wait for readability, then fill the buffer without a speculative read.
  ##
  ## Call this after ``pollFillBuffer`` returns ``bfpWouldBlock``. Separating
  ## the two operations lets protocol drivers inspect buffered data first and
  ## avoids issuing the same non-blocking read twice before arming readiness.
  if br.eof:
    return cachedCompletedFuture(false)
  if br.stream.readIntoProc == nil or br.stream.waitReadableProc == nil:
    return failedFuture[bool](newException(streams.AsyncIoError,
      "Stream does not support readiness-based buffered reads"))

  br.fillWhenReadable()

proc fillAfterPoll*(br: BufferedReader): CpsFuture[bool] =
  ## Continue a fill after a non-blocking read would block. Avoid repeating
  ## the probe. For a stream without a readiness hook, use its regular
  ## asynchronous read, just as fillBuffer does for that stream.
  if br.eof:
    return cachedCompletedFuture(false)
  if br.stream.readIntoProc != nil and br.stream.waitReadableProc != nil:
    return br.fillWhenReadable()

  # Allocating fallback: use stream.read() (creates temp string + CpsFuture)
  var streamFut = br.stream.read(br.bufSize)

  if streamFut.finished():
    if streamFut.hasError():
      return failedFuture[bool](streamFut.getError())
    let data {.cursor.} = streamFut.readBorrowed()
    if data.len == 0:
      br.eof = true
      return cachedCompletedFuture(false)
    br.appendReadData(data)
    return cachedCompletedFuture(true)

  br.finishPendingFill(move(streamFut))

proc fillBuffer*(br: BufferedReader): CpsFuture[bool] =
  ## Read a chunk from the underlying stream into the buffer.
  ## Returns true if data was read, false on EOF.
  case br.pollFillBuffer()
  of bfpData: cachedCompletedFuture(true)
  of bfpEof: cachedCompletedFuture(false)
  of bfpError: failedFuture[bool](br.takeFillError())
  of bfpWouldBlock, bfpUnsupported: br.fillAfterPoll()

proc findByte(br: BufferedReader, value: char, first, last: int): int {.inline.} =
  # Both callers have already bounded this nonempty slice by the end
  # of the live bytes. The buffer may contain NULs and unused capacity.
  when declared(c_memchr):
    let hit = c_memchr(unsafeAddr br.buf[first], cint(value), csize_t(last - first + 1))
    if hit == nil: return -1
    cast[int](hit) -% cast[int](unsafeAddr br.buf[0])
  else:
    br.buf.find(value, first, last)

proc findDelimiter(br: BufferedReader, delimiter: string, offset = 0): int {.inline.} =
  ## Returns the buffer index where delimiter starts, or -1.
  if delimiter.len == 0 or offset > br.available - delimiter.len:
    return -1
  # No match can end before the last byte of the delimiter. Check
  # the first possible endpoint and let the bounded substring search
  # handle repeated partial matches without rescanning the prefix.
  let last = delimiter.high
  let pos = br.findByte(delimiter[last], br.pos + offset + last, br.cap - 1)
  if pos < 0: return -1
  let first = pos - last
  if last == 0 or equalMem(addr br.buf[first], unsafeAddr delimiter[0], last):
    return first
  br.buf.find(delimiter, first + 1, br.cap - 1)

proc readPendingLine(br: BufferedReader, delimiter: string,
                     maxLen: int): CpsFuture[string] =
  # Only newly read bytes and a delimiter-length overlap need scanning.
  # Use a relative offset because filling may compact the buffer.
  var scanFrom = max(0, br.available - delimiter.len + 1)
  let fut = newCpsFuture[string]()
  readAfterFill(br, fut):
    let found = br.findDelimiter(delimiter, scanFrom)
    if found >= 0:
      let line = br.extract(found - br.pos)
      br.pos += delimiter.len
      fut.completeOwned(line)
      return
    if br.available >= maxLen or br.eof:
      fut.completeOwned(br.extractRemaining())
      return
    scanFrom = max(0, br.available - delimiter.len + 1)
  result = fut

proc readLine*(br: BufferedReader, delimiter: string = "\r\n",
               maxLen: int = 65536): CpsFuture[string] =
  ## Read until `delimiter` is found. Returns the line without the delimiter.
  ## Returns "" on EOF (with no data remaining).

  # Fast path: delimiter already in buffer
  let idx = br.findDelimiter(delimiter)
  if idx >= 0:
    let lineLen = idx - br.pos
    let line = br.extract(lineLen)
    br.pos += delimiter.len  # skip delimiter
    return completedFutureOwned(line)

  let avail = br.available
  if avail >= maxLen:
    return completedFutureOwned(br.extract(avail))
  if br.eof:
    return completedFutureOwned(br.extractRemaining())

  br.readPendingLine(delimiter, maxLen)

proc scanHeaderEnd[N: static int](br: BufferedReader, start: int,
                                  ends: var array[N, int]): int {.inline.} =
  ## Find the next CRLF CRLF at or after a relative offset, or return -1.
  ## To continue after a fill, retain three bytes of overlap for split delimiters.
  when N > 0:
    var recorded = 0
    ends[0] = -1
  let offset = max(0, start)
  if offset > br.available - 4: return -1
  let last = br.cap - 4
  var i = br.pos + offset
  while i <= last:
    i = br.findByte('\r', i, last)
    if i < 0: return -1
    if br.buf[i+1] == '\n':
      when N > 0:
        if recorded < N:
          ends[recorded] = i - br.pos
          inc recorded
      if br.buf[i+2] == '\r' and br.buf[i+3] == '\n':
        return i - br.pos
      inc i, 2
    else:
      inc i
  -1

proc searchHeaderEndOffset*[N: static int](br: BufferedReader,
                                           ends: var array[N, int]): int {.inline.} =
  ## Locate the next complete header and save the first N line endings.
  ## On success each recorded offset points at a CR relative to the first
  ## unread byte. Stop at the returned offset or the end of the array.
  ## Ignore the offsets if the header is incomplete.
  br.scanHeaderEnd(0, ends)

proc searchHeaderEndOffset*(br: BufferedReader, start: int): int {.inline.} =
  ## Find the next CRLF CRLF at or after a relative offset, or return -1.
  ## To continue after a fill, retain three bytes of overlap for split delimiters.
  var unused: array[0, int]
  br.scanHeaderEnd(start, unused)

proc searchHeaderEndOffset*(br: BufferedReader): int {.inline.} =
  ## Search from the first unread byte and return a relative offset or -1.
  br.searchHeaderEndOffset(0)

proc searchHeaderEnd*(br: BufferedReader): int {.inline.} =
  ## Return the absolute buffer index of the first CRLF CRLF, or -1.
  let offset = br.searchHeaderEndOffset()
  if offset >= 0: br.pos + offset else: -1

proc extractHeaderBlock*(br: BufferedReader, endIdx: int): string {.inline.} =
  ## Extract header block from buffer up to endIdx, advance past \r\n\r\n.
  # When the read contains exactly one header block, transfer ownership of the
  # backing string instead of allocating and copying it. The next fill grows a
  # fresh buffer lazily. Pipelined/body bytes still use the preserving path.
  if br.pos == 0 and endIdx + 4 == br.cap:
    return br.takeBuffer(endIdx)
  let blockLen = endIdx - br.pos
  result = br.extract(blockLen)
  br.pos += 4  # skip \r\n\r\n (extract already advanced by blockLen)

proc readPendingHeader(br: BufferedReader, maxLen: int): CpsFuture[string] =
  var scanFrom = max(0, br.available - 3)
  let fut = newCpsFuture[string]()
  readAfterFill(br, fut):
    let foundIdx = br.searchHeaderEndOffset(scanFrom)
    if foundIdx >= 0:
      fut.completeOwned(br.extractHeaderBlock(br.pos + foundIdx))
      return
    if br.available >= maxLen or br.eof:
      fut.completeOwned(br.extractRemaining())
      return
    scanFrom = max(0, br.available - 3)
  result = fut

proc readUntilHeaderEnd*(br: BufferedReader,
                         maxLen: int = 65536): CpsFuture[string] =
  ## Read until \r\n\r\n is found. Returns the complete header block WITHOUT
  ## the trailing \r\n\r\n delimiter. On EOF, returns "" (empty headers).

  let idx = br.searchHeaderEnd()
  if idx >= 0:
    return completedFutureOwned(br.extractHeaderBlock(idx))
  if br.eof or br.available >= maxLen:
    return completedFutureOwned(br.extractRemaining())

  br.readPendingHeader(maxLen)

proc readPendingExact(br: BufferedReader, size: int, boundary: static bool): CpsFuture[string] =
  let fut = newCpsFuture[string]()

  readAfterFill(br, fut):
    if br.available >= size:
      fut.completeOwned(br.extract(size))
      return
    if br.eof:
      when boundary:
        if br.available == 0:
          fut.complete("")
          return
      fut.fail(newException(ConnectionClosedError,
        "Connection closed before receiving all data (got " & $br.available & " of " & $size & " bytes)"))
      return
  result = fut

proc readExactImpl(br: BufferedReader, size: int, boundary: static bool): CpsFuture[string] =
  if size < 0:
    return failedFuture[string](newException(ValueError, "Negative read size"))

  # Fast path: already buffered
  if br.available >= size:
    return completedFutureOwned(br.extract(size))

  br.readPendingExact(size, boundary)

proc readExact*(br: BufferedReader, size: int): CpsFuture[string] {.inline.} =
  ## Read exactly `size` bytes. Fails with ConnectionClosedError on short read.
  br.readExactImpl(size, false)

proc readExactOrEof*(br: BufferedReader, size: int): CpsFuture[string] {.inline.} =
  ## Read a fixed-size record at a frame boundary. For a positive size, an
  ## empty result means clean EOF. A partial record is still an error. Use
  ## readExact for a payload once a length or header has been received.
  br.readExactImpl(size, true)

proc ensurePendingBytes(br: BufferedReader, size: int): CpsFuture[bool] =
  let fut = newCpsFuture[bool]()
  readAfterFill(br, fut):
    if br.available >= size:
      fut.complete(true)
      return
    if br.eof:
      fut.complete(false)
      return
  fut

proc ensureBuffered*(br: BufferedReader, size: int): CpsFuture[bool] =
  ## Ensure at least `size` unread bytes are available without extracting or
  ## copying them. A successful caller may inspect `bufferData` and must call
  ## `consumeBuffered` after it finishes using the borrowed bytes.
  if size < 0:
    return failedFuture[bool](newException(ValueError,
      "buffered byte count cannot be negative"))
  if br.available >= size:
    return cachedCompletedFuture(true)
  if br.eof:
    return cachedCompletedFuture(false)

  br.ensurePendingBytes(size)

proc readPendingData(br: BufferedReader, size: int): CpsFuture[string] =
  let fut = newCpsFuture[string]()

  readAfterFill(br, fut):
    if br.available > 0:
      fut.completeOwned(br.extract(min(size, br.available)))
      return
    if br.eof:
      fut.complete("")
      return
  result = fut

proc read*(br: BufferedReader, size: int): CpsFuture[string] =
  ## Read up to `size` bytes. Returns "" on EOF.
  if size < 0:
    return failedFuture[string](newException(ValueError, "Negative read size"))
  if size == 0: return completedFuture("")

  # Fast path: data already buffered
  if br.available > 0:
    return completedFutureOwned(br.extract(min(size, br.available)))
  if br.eof:
    return completedFuture("")

  br.readPendingData(size)

# ============================================================
# BufferedWriter
# ============================================================

type
  BufferedWriter* = ref object
    stream*: AsyncStream
    buf: string
    bufSize: int

proc newBufferedWriter*(stream: AsyncStream, bufSize: int = 8192): BufferedWriter =
  ## Create a new buffered writer.
  BufferedWriter(
    stream: stream,
    buf: "",
    bufSize: bufSize
  )

proc flush*(bw: BufferedWriter): CpsVoidFuture =
  ## Flush the internal buffer to the underlying stream.
  if bw.buf.len == 0:
    return completedVoidFuture()
  var data = move(bw.buf)
  bw.buf = newStringOfCap(bw.bufSize)
  when declared(writeStreamOwned):
    bw.stream.writeStreamOwned(move(data))
  else:
    bw.stream.write(data)

proc write*(bw: BufferedWriter, data: string): CpsVoidFuture =
  ## Write data to the buffer. Auto-flushes when buffer exceeds bufSize.
  bw.buf.add(data)
  if bw.buf.len >= bw.bufSize:
    return bw.flush()
  return completedVoidFuture()

proc writeLine*(bw: BufferedWriter, line: string,
                delimiter: string = "\r\n"): CpsVoidFuture =
  ## Write a line followed by delimiter, then flush.
  bw.buf.add(line)
  bw.buf.add(delimiter)
  return bw.flush()

proc close*(bw: BufferedWriter): CpsVoidFuture =
  ## Flush remaining data and close the underlying stream.
  let flushFut = bw.flush()
  if flushFut.finished():
    if flushFut.hasError():
      return failedVoidFuture(flushFut.getError())
    bw.stream.close()
    return completedVoidFuture()
  let fut = newCpsVoidFuture()
  flushFut.addCallback(proc() =
    if flushFut.hasError():
      fut.fail(flushFut.getError())
    else:
      bw.stream.close()
      fut.complete()
  )
  result = fut

## CPS I/O Buffered
##
## Provides BufferedReader and BufferedWriter that wrap any AsyncStream
## with application-level buffering for efficient line-oriented and
## chunked I/O.

from std/strutils import find
import ../runtime
import ../eventloop
import ./streams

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

proc newBufferedReader*(stream: AsyncStream, bufSize: int = 8192): BufferedReader =
  ## Create a new buffered reader.
  let initialSize = max(1, bufSize)
  BufferedReader(
    stream: stream,
    buf: newString(initialSize),
    pos: 0,
    cap: 0,
    bufSize: initialSize,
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

proc bufferedChar*(br: BufferedReader, offset: int): char {.inline.} =
  ## Read at an offset relative to the first unread byte.
  br.buf[br.pos + offset]

proc consumeBuffered*(br: BufferedReader, count: int) {.inline.} =
  ## Consume bytes previously inspected through `bufferData`/`bufferedChar`.
  assert count >= 0 and count <= br.available
  br.pos += count
  if br.pos == br.cap:
    br.pos = 0
    br.cap = 0

proc atEof*(br: BufferedReader): bool {.inline.} =
  ## Returns true if the underlying stream has reached EOF and no buffered data remains.
  br.eof and br.available == 0

proc extract(br: BufferedReader, count: int): string {.inline.} =
  ## Extract `count` bytes from the buffer at the current position and advance.
  result = newString(count)
  if count > 0:
    copyMem(addr result[0], addr br.buf[br.pos], count)
  br.pos += count

proc extractRemaining(br: BufferedReader): string {.inline.} =
  ## Extract all remaining buffered data.
  let avail = br.available
  if avail > 0:
    result = newString(avail)
    copyMem(addr result[0], addr br.buf[br.pos], avail)
    br.pos = br.cap
  else:
    result = ""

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

var gFillTrueFut {.threadvar.}: CpsFuture[bool]
var gFillFalseFut {.threadvar.}: CpsFuture[bool]

proc completedBoolTrue(): CpsFuture[bool] {.inline.} =
  if gFillTrueFut.isNil:
    gFillTrueFut = completedFuture(true)
  gFillTrueFut

proc completedBoolFalse(): CpsFuture[bool] {.inline.} =
  if gFillFalseFut.isNil:
    gFillFalseFut = completedFuture(false)
  gFillFalseFut

proc ensureSpace(br: BufferedReader) {.inline.} =
  ## Ensure buffer has room for at least bufSize bytes after cap.
  if br.buf.len - br.cap < br.bufSize:
    br.buf.setLen(br.cap + br.bufSize)

proc pollFillBuffer*(br: BufferedReader): BufferFillPoll =
  ## Attempt one non-blocking, zero-copy fill without registering readiness.
  ## Protocol drivers can inspect buffered data between retries and defer all
  ## future/callback allocation until the socket actually needs to wait.
  if br.eof:
    return bfpEof
  br.compact()
  if br.stream.readIntoProc == nil:
    return bfpUnsupported
  br.ensureSpace()
  let n = br.stream.readIntoProc(br.stream,
    addr br.buf[br.cap], br.bufSize)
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

proc takeFillError*(br: BufferedReader): ref streams.AsyncIoError =
  ## Consume the transport's explanation for bfpError. Streams that only
  ## return a negative status keep the original generic diagnostic.
  result = move(br.stream.readIntoError)
  if result == nil:
    result = newException(streams.AsyncIoError, "Read failed")

proc waitFillBuffer*(br: BufferedReader): CpsFuture[bool] =
  ## Wait for readability, then fill the buffer without a speculative read.
  ##
  ## Call this after ``pollFillBuffer`` returns ``bfpWouldBlock``. Separating
  ## the two operations lets protocol drivers inspect buffered data first and
  ## avoids issuing the same non-blocking read twice before arming readiness.
  if br.eof:
    return completedBoolFalse()
  if br.stream.readIntoProc == nil or br.stream.waitReadableProc == nil:
    return failedFuture[bool](newException(streams.AsyncIoError,
      "Stream does not support readiness-based buffered reads"))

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
    fut.addCallback(proc() =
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
            fut.addCallback(proc() =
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
    br.buf.setLen(needed)
  copyMem(addr br.buf[br.cap], unsafeAddr data[0], data.len)
  br.cap += data.len

proc finishPendingFill(br: BufferedReader, streamFut: CpsFuture[string]): CpsFuture[bool] =
  # Keep the fallback callback environment off synchronous fills.
  let fut = newCpsFuture[bool]()
  fut.addCallback(proc() =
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

proc fillBuffer*(br: BufferedReader): CpsFuture[bool] =
  ## Read a chunk from the underlying stream into the buffer.
  ## Returns true if data was read, false on EOF.
  case br.pollFillBuffer()
  of bfpData:
    return completedBoolTrue()
  of bfpEof:
    return completedBoolFalse()
  of bfpError:
    return failedFuture[bool](br.takeFillError())
  of bfpWouldBlock:
    if br.stream.waitReadableProc != nil:
      return br.waitFillBuffer()
    # No waitReadable — fall through to allocating read() path.
  of bfpUnsupported:
    discard

  # Allocating fallback: use stream.read() (creates temp string + CpsFuture)
  let streamFut = br.stream.read(br.bufSize)

  if streamFut.finished():
    if streamFut.hasError():
      return failedFuture[bool](streamFut.getError())
    let data {.cursor.} = streamFut.readBorrowed()
    if data.len == 0:
      br.eof = true
      return completedBoolFalse()
    br.appendReadData(data)
    return completedBoolTrue()

  br.finishPendingFill(streamFut)

proc readLine*(br: BufferedReader, delimiter: string = "\r\n",
               maxLen: int = 65536): CpsFuture[string] =
  ## Read until `delimiter` is found. Returns the line without the delimiter.
  ## Returns "" on EOF (with no data remaining).

  proc findDelimiter(br: BufferedReader, delimiter: string, offset = 0): int {.inline.} =
    ## Returns the buffer index where delimiter starts, or -1.
    let avail = br.available
    if avail <= 0 or delimiter.len <= 0: return -1
    let searchEnd = br.pos + avail - delimiter.len
    for i in br.pos + offset .. searchEnd:
      var found = true
      for j in 0 ..< delimiter.len:
        if br.buf[i + j] != delimiter[j]:
          found = false
          break
      if found: return i
    return -1

  # Fast path: delimiter already in buffer
  let idx = br.findDelimiter(delimiter)
  if idx >= 0:
    let lineLen = idx - br.pos
    let line = br.extract(lineLen)
    br.pos += delimiter.len  # skip delimiter
    return completedFuture(line)

  let avail = br.available
  if avail >= maxLen:
    return completedFuture(br.extract(avail))
  if br.eof:
    return completedFuture(br.extractRemaining())

  # Only newly read bytes and a delimiter-length overlap need scanning.
  # Use a relative offset because filling may compact the buffer.
  var scanFrom = max(0, avail - delimiter.len + 1)
  let fut = newCpsFuture[string]()
  readAfterFill(br, fut):
    let found = br.findDelimiter(delimiter, scanFrom)
    if found >= 0:
      let line = br.extract(found - br.pos)
      br.pos += delimiter.len
      fut.complete(line)
      return
    if br.available >= maxLen or br.eof:
      fut.complete(br.extractRemaining())
      return
    scanFrom = max(0, br.available - delimiter.len + 1)
  result = fut

proc searchHeaderEndOffset*(br: BufferedReader, start: int): int {.inline.} =
  ## Find the next CRLF CRLF at or after a relative offset, or return -1.
  ## To continue after a fill, retain three bytes of overlap for split delimiters.
  let offset = max(0, start)
  if offset > br.available - 4: return -1
  let last = br.cap - 4
  var i = br.pos + offset
  while i <= last:
    i = br.buf.find('\r', i, last)
    if i < 0: return -1
    if br.buf[i+1] == '\n' and br.buf[i+2] == '\r' and br.buf[i+3] == '\n':
      return i - br.pos
    inc i
  -1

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
    result = move(br.buf)
    result.setLen(endIdx)
    br.pos = 0
    br.cap = 0
    return
  let blockLen = endIdx - br.pos
  result = br.extract(blockLen)
  br.pos += 4  # skip \r\n\r\n (extract already advanced by blockLen)

proc readUntilHeaderEnd*(br: BufferedReader,
                         maxLen: int = 65536): CpsFuture[string] =
  ## Read until \r\n\r\n is found. Returns the complete header block WITHOUT
  ## the trailing \r\n\r\n delimiter. On EOF, returns "" (empty headers).

  let idx = br.searchHeaderEnd()
  if idx >= 0:
    return completedFuture(br.extractHeaderBlock(idx))
  if br.eof or br.available >= maxLen:
    return completedFuture(br.extractRemaining())

  var scanFrom = max(0, br.available - 3)
  let fut = newCpsFuture[string]()
  readAfterFill(br, fut):
    let foundIdx = br.searchHeaderEndOffset(scanFrom)
    if foundIdx >= 0:
      fut.complete(br.extractHeaderBlock(br.pos + foundIdx))
      return
    if br.available >= maxLen or br.eof:
      fut.complete(br.extractRemaining())
      return
    scanFrom = max(0, br.available - 3)
  result = fut

proc readExactImpl(br: BufferedReader, size: int, boundary: static bool): CpsFuture[string] =
  if size < 0:
    return failedFuture[string](newException(ValueError, "Negative read size"))

  # Fast path: already buffered
  if br.available >= size:
    return completedFuture(br.extract(size))

  let fut = newCpsFuture[string]()

  readAfterFill(br, fut):
    if br.available >= size:
      fut.complete(br.extract(size))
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

proc readExact*(br: BufferedReader, size: int): CpsFuture[string] {.inline.} =
  ## Read exactly `size` bytes. Fails with ConnectionClosedError on short read.
  br.readExactImpl(size, false)

proc readExactOrEof*(br: BufferedReader, size: int): CpsFuture[string] {.inline.} =
  ## Read a fixed-size record at a frame boundary. For a positive size, an
  ## empty result means clean EOF. A partial record is still an error. Use
  ## readExact for a payload once a length or header has been received.
  br.readExactImpl(size, true)

proc ensureBuffered*(br: BufferedReader, size: int): CpsFuture[bool] =
  ## Ensure at least `size` unread bytes are available without extracting or
  ## copying them. A successful caller may inspect `bufferData` and must call
  ## `consumeBuffered` after it finishes using the borrowed bytes.
  if size < 0:
    return failedFuture[bool](newException(ValueError,
      "buffered byte count cannot be negative"))
  if br.available >= size:
    return completedBoolTrue()
  if br.eof:
    return completedBoolFalse()

  let fut = newCpsFuture[bool]()
  readAfterFill(br, fut):
    if br.available >= size:
      fut.complete(true)
      return
    if br.eof:
      fut.complete(false)
      return
  fut

proc read*(br: BufferedReader, size: int): CpsFuture[string] =
  ## Read up to `size` bytes. Returns "" on EOF.
  if size < 0:
    return failedFuture[string](newException(ValueError, "Negative read size"))
  if size == 0: return completedFuture("")

  # Fast path: data already buffered
  if br.available > 0:
    return completedFuture(br.extract(min(size, br.available)))
  if br.eof:
    return completedFuture("")

  let fut = newCpsFuture[string]()

  readAfterFill(br, fut):
    if br.available > 0:
      fut.complete(br.extract(min(size, br.available)))
      return
    if br.eof:
      fut.complete("")
      return
  result = fut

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
  let data = move bw.buf
  bw.buf = newStringOfCap(bw.bufSize)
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

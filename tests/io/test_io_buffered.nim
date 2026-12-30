## Tests for CPS I/O BufferedReader/Writer with BufferStream (no real I/O)

import cps/eventloop
import cps/io/streams
import cps/io/buffered

type PollStream = ref object of AsyncStream
  data: string
  calls: int

proc pollReadInto(s: AsyncStream, buf: pointer, size: int): int =
  let stream = PollStream(s)
  inc stream.calls
  if stream.calls == 1:
    return -1
  if stream.data.len == 0:
    return 0
  result = min(size, stream.data.len)
  copyMem(buf, unsafeAddr stream.data[0], result)
  if result == stream.data.len:
    stream.data.setLen(0)
  else:
    stream.data = stream.data[result .. ^1]

proc pollWaitReadable(s: AsyncStream): CpsVoidFuture =
  cachedCompletedVoidFuture()

block testPollExactlyOnce:
  let stream = PollStream(data: "next", readIntoProc: pollReadInto)
  let br = newBufferedReader(stream, 8)
  var state = bfpError
  doAssert br.tryPollEmpty(state) and state == bfpWouldBlock
  doAssert stream.calls == 1 and br.available == 0
  doAssert br.tryPollEmpty(state) and state == bfpData
  doAssert stream.calls == 2 and br.available == 4
  state = bfpUnsupported
  doAssert not br.tryPollEmpty(state) and state == bfpUnsupported
  br.consumeBuffered(1)
  doAssert not br.tryPollEmpty(state) and state == bfpUnsupported
  doAssert stream.calls == 2 and br.available == 3 and br.bufferedChar(0) == 'e'
  br.consumeBuffered(3)
  stream.readIntoProc = nil
  doAssert br.tryPollEmpty(state) and state == bfpUnsupported
  doAssert stream.calls == 2 and br.available == 0
  stream.readIntoProc = pollReadInto
  doAssert br.tryPollEmpty(state) and state == bfpEof
  doAssert br.tryPollEmpty(state) and state == bfpEof
  doAssert stream.calls == 3

block testPollTransferredBuffer:
  let stream = PollStream(data: "one\r\n\r\n", calls: 1, readIntoProc: pollReadInto)
  let br = newBufferedReader(stream, 7)
  var state = bfpWouldBlock
  doAssert br.tryPollEmpty(state) and state == bfpData
  let before = br.startGeneration()
  let header = br.extractHeaderBlock(3)
  stream.data = "two"
  doAssert not br.tryPollEmpty(state)
  doAssert state == bfpData and stream.calls == 2 and br.available == 0
  doAssert br.pollFillBuffer() == bfpData
  doAssert header == "one" and br.available == 3 and br.bufferedChar(0) == 't'
  doAssert br.startGeneration() != before and stream.calls == 3

block testPollErrorAndReplacement:
  proc report(s: AsyncStream, dst: pointer, size: int): int =
    inc PollStream(s).calls
    s.readIntoError = newException(AsyncIoError, "custom")
    -2
  let initial = PollStream(calls: 1, readIntoProc: pollReadInto)
  let actual = PollStream(readIntoProc: report)
  let br = newBufferedReader(initial, 16)
  br.stream = actual
  var state = bfpWouldBlock
  doAssert br.tryPollEmpty(state) and state == bfpError
  doAssert initial.calls == 1 and actual.calls == 1
  doAssert br.takeFillError().msg == "custom"
  doAssert br.available == 0 and actual.readIntoError == nil
  actual.data = "after"
  actual.readIntoProc = pollReadInto
  doAssert br.tryPollEmpty(state) and state == bfpData
  doAssert actual.calls == 2 and br.available == 5

block testRefillTransferredHeader:
  let stream = PollStream(calls: 1, data: "one\r\n\r\n", readIntoProc: pollReadInto)
  let br = newBufferedReader(stream, 7)
  doAssert br.pollFillBuffer() == bfpData
  let first = br.startGeneration()
  doAssert first != 0
  let owned = br.extractHeaderBlock(3)
  doAssert br.available == 0
  stream.data = "second!"
  doAssert br.pollFillBuffer() == bfpData
  let second = br.startGeneration()
  doAssert first != second and second != 0
  br.consumeBuffered(1)
  doAssert br.startGeneration() == 0
  stream.data = "THIRD"
  doAssert br.pollFillBuffer() == bfpData
  doAssert br.startGeneration() != second
  doAssert br.drainBuffer() == "econd!THIRD"
  doAssert owned == "one"
  var calls = 0
  stream.readIntoProc = proc(s: AsyncStream, dst: pointer, size: int): int =
    inc calls
    doAssert size == 7
    cast[ptr char](dst)[] = 'x'
    1
  doAssert br.pollFillBuffer() == bfpData
  let before = br.startGeneration()
  br.consumeBuffered(1)
  doAssert br.pollFillBuffer() == bfpData
  doAssert br.startGeneration() == before and calls == 2
  doAssert br.drainBuffer() == "x"
  doAssert owned == "one"

block testCompletedReads:
  # Synchronous reads can finish on a thread that subsequently runs
  # another reactor. Retaining an earlier result must not transfer its
  # pin or its owner to another read, even at EOF.
  proc readByte(stream: AsyncStream, buf: pointer, size: int): int =
    cast[ptr char](buf)[] = 'x'
    1
  proc readEnd(stream: AsyncStream, buf: pointer, size: int): int = 0

  proc bindOne(owner: CpsRuntime, reader: BufferedReader, expected: bool) =
    withRuntime(owner.toHandle):
      let previous = reader.fillBuffer()
      doAssert previous.read() == expected
      previous.pinFutureRuntime()
      doAssert previous.futureRuntime().runtime == owner

  proc verify(owner: CpsRuntime, reader: BufferedReader, expected: bool) =
    withRuntime(owner.toHandle):
      let held = reader.fillBuffer()
      let control = completedFuture(expected)
      doAssert held.read() == expected and not held.isRuntimePinned()
      doAssert held.isLocalFast() == control.isLocalFast()
      doAssert held.futureRuntime().runtime == control.futureRuntime().runtime
      held.pinFutureRuntime()
      let another = reader.fillBuffer()
      doAssert another != held and not another.isRuntimePinned()
      doAssert held.isRuntimePinned() and held.futureRuntime().runtime == owner
      doAssert held.read() == expected and another.read() == expected

  let initial = localFutureDefaultEnabled()
  for data in [true, false]:
    let stream = AsyncStream()
    if data: stream.readIntoProc = readByte
    else: stream.readIntoProc = readEnd
    let br = newBufferedReader(stream, 64)
    for local in [false, true, false]:
      setLocalFutureDefault(not local)
      bindOne(newCurrentThreadRuntime(), br, data)
      setLocalFutureDefault(local)
      verify(newCurrentThreadRuntime(), br, data)
  setLocalFutureDefault(initial)

when defined(nimAllocStats):
  block testImmediateFillAllocations:
    proc readByte(stream: AsyncStream, buf: pointer, size: int): int =
      cast[ptr char](buf)[] = 'x'
      1

    let stream = AsyncStream(readIntoProc: readByte)
    let reader = newBufferedReader(stream, 64)
    doAssert reader.fillBuffer().read()
    reader.consumeBuffered(1)
    let before = getAllocStats()
    for _ in 1 .. 128:
      doAssert reader.fillBuffer().read()
      doAssert reader.available == 1 and reader.bufferedChar(0) == 'x'
      reader.consumeBuffered(1)
    let cost = getAllocStats() - before
    doAssert cost == default(AllocStats), "synchronous fills allocated " & $cost
    echo "PASS: Immediate buffered reads do not allocate retry state"

# Test 1: BufferedReader readLine with \r\n
block testReadLine:
  let bs = newBufferStream()
  let wf = bs.AsyncStream.write("hello\r\nworld\r\n")
  runCps(wf)
  bs.signalEof()

  let br = newBufferedReader(bs.AsyncStream, bufSize = 64)

  let line1 = runCps(br.readLine())
  assert line1 == "hello", "Expected 'hello', got '" & line1 & "'"

  let line2 = runCps(br.readLine())
  assert line2 == "world", "Expected 'world', got '" & line2 & "'"

  let line3 = runCps(br.readLine())
  assert line3 == "", "Expected empty on EOF, got '" & line3 & "'"
  echo "PASS: BufferedReader readLine"

# Test 2: readLine with custom delimiter
block testReadLineCustomDelim:
  let bs = newBufferStream()
  let wf = bs.AsyncStream.write("a|b|c|")
  runCps(wf)
  bs.signalEof()

  let br = newBufferedReader(bs.AsyncStream, bufSize = 32)

  let l1 = runCps(br.readLine(delimiter = "|"))
  assert l1 == "a", "Expected 'a', got '" & l1 & "'"

  let l2 = runCps(br.readLine(delimiter = "|"))
  assert l2 == "b", "Expected 'b', got '" & l2 & "'"

  let l3 = runCps(br.readLine(delimiter = "|"))
  assert l3 == "c", "Expected 'c', got '" & l3 & "'"
  echo "PASS: BufferedReader readLine custom delimiter"

# Test 3: readExact
block testReadExact:
  let bs = newBufferStream()
  let wf = bs.AsyncStream.write("exactly10!")
  runCps(wf)
  bs.signalEof()

  let br = newBufferedReader(bs.AsyncStream, bufSize = 16)

  let data = runCps(br.readExact(10))
  assert data == "exactly10!", "Expected 'exactly10!', got '" & data & "'"
  echo "PASS: BufferedReader readExact"

# Test 4: readExact short read fails
block testReadExactShort:
  let bs = newBufferStream()
  let wf = bs.AsyncStream.write("short")
  runCps(wf)
  bs.signalEof()

  let br = newBufferedReader(bs.AsyncStream, bufSize = 16)

  let fut = br.readExact(100)
  let loop = getEventLoop()
  while not fut.finished:
    loop.tick()
    if not fut.finished and not loop.hasWork:
      break
  assert fut.hasError(), "readExact should fail on short read"
  assert fut.getError() of ConnectionClosedError, "Should be ConnectionClosedError"
  echo "PASS: BufferedReader readExact short read fails"

block frameBoundary:
  let bs = newBufferStream()
  let br = newBufferedReader(bs.AsyncStream, bufSize = 2)
  let first = br.readExactOrEof(4)
  doAssert not first.finished
  runCps(bs.AsyncStream.write("abcd"))
  doAssert runCps(first) == "abcd"
  let next = br.readExactOrEof(4)
  bs.signalEof()
  doAssert runCps(next) == "" and br.atEof
  doAssert runCps(br.readExactOrEof(4)) == ""
  doAssert br.readExact(4).getError() of ConnectionClosedError
  let truncated = newBufferStream()
  runCps(truncated.AsyncStream.write("ab"))
  truncated.signalEof()
  let short = newBufferedReader(truncated.AsyncStream).readExactOrEof(4)
  while not short.finished: getEventLoop().tick()
  doAssert short.getError() of ConnectionClosedError
  echo "PASS: clean end between records and truncated record headers"

# Test 5: BufferedReader read
block testRead:
  let bs = newBufferStream()
  let wf = bs.AsyncStream.write("some data here")
  runCps(wf)
  bs.signalEof()

  let br = newBufferedReader(bs.AsyncStream, bufSize = 32)

  let d1 = runCps(br.read(4))
  assert d1 == "some", "Expected 'some', got '" & d1 & "'"

  let d2 = runCps(br.read(100))
  assert d2 == " data here", "Expected ' data here', got '" & d2 & "'"

  let d3 = runCps(br.read(10))
  assert d3 == "", "Expected empty on EOF"
  echo "PASS: BufferedReader read"

# Test 6: Partial fills — data arrives in chunks
block testPartialFills:
  let bs = newBufferStream()

  let br = newBufferedReader(bs.AsyncStream, bufSize = 8)

  # Start a readLine before full line is available
  let lineFut = br.readLine()
  assert not lineFut.finished, "Should be waiting for data"

  # Write partial data
  let wf1 = bs.AsyncStream.write("hel")
  runCps(wf1)

  # Still waiting — no delimiter yet
  # (need to drive event loop to process the fill callback)
  let loop = getEventLoop()
  loop.tick()
  # The readLine chains callbacks internally, may need more ticks
  for i in 0 ..< 5:
    loop.tick()

  # Write the rest with delimiter
  let wf2 = bs.AsyncStream.write("lo\r\n")
  runCps(wf2)

  # Now drive until finished
  while not lineFut.finished:
    loop.tick()

  let line = lineFut.read()
  assert line == "hello", "Expected 'hello', got '" & line & "'"
  echo "PASS: BufferedReader partial fills"

block testHeaderDelimiterSplits:
  # Leave a consumed prefix so the next fill has to move the partial header.
  for overlap in 0 .. 3:
    let stream = newBufferStream().AsyncStream
    let br = newBufferedReader(stream, 16)
    let marker = "\r\n\r\n"
    runCps(stream.write("old:head" & marker[0 ..< overlap]))
    doAssert runCps(br.fillBuffer())
    br.consumeBuffered(4)
    doAssert br.searchHeaderEndOffset(0) == -1
    let header = br.readUntilHeaderEnd()
    doAssert not header.finished
    runCps(stream.write(marker[overlap .. ^1] & "next" & marker))
    doAssert runCps(header) == "head"
    doAssert br.searchHeaderEndOffset(-1) == 4
    doAssert br.searchHeaderEndOffset(4) == 4
    doAssert br.searchHeaderEndOffset(5) == -1
    doAssert br.searchHeaderEndOffset(high(int)) == -1
    doAssert runCps(br.readUntilHeaderEnd()) == "next"
    stream.close()
  echo "PASS: Split header terminators survive compaction and retain the next header"

# Test 7: BufferedWriter flush
block testBufferedWriter:
  let bs = newBufferStream()
  let bw = newBufferedWriter(bs.AsyncStream, bufSize = 100)

  runCps(bw.write("hello "))
  runCps(bw.write("world"))
  runCps(bw.flush())

  let data = runCps(bs.AsyncStream.read(100))
  assert data == "hello world", "Expected 'hello world', got '" & data & "'"
  echo "PASS: BufferedWriter flush"

# Test 8: BufferedWriter writeLine
block testBufferedWriterLine:
  let bs = newBufferStream()
  let bw = newBufferedWriter(bs.AsyncStream, bufSize = 100)

  runCps(bw.writeLine("line1"))
  let data = runCps(bs.AsyncStream.read(100))
  assert data == "line1\r\n", "Expected 'line1\\r\\n', got '" & data & "'"
  echo "PASS: BufferedWriter writeLine"

# Test 9: BufferedWriter auto-flush
block testAutoFlush:
  let bs = newBufferStream()
  let bw = newBufferedWriter(bs.AsyncStream, bufSize = 5)

  # Write more than bufSize — should auto-flush
  runCps(bw.write("hello world"))  # 11 bytes > 5

  let data = runCps(bs.AsyncStream.read(100))
  assert data == "hello world", "Expected 'hello world' after auto-flush"
  echo "PASS: BufferedWriter auto-flush"

# Test 10: zero-copy polling does not allocate or register a readiness future
block testPollFillBuffer:
  let stream = PollStream(data: "ready")
  stream.readIntoProc = pollReadInto
  let br = newBufferedReader(stream.AsyncStream, bufSize = 16)

  assert br.pollFillBuffer() == bfpWouldBlock
  assert br.available == 0
  assert br.pollFillBuffer() == bfpData
  assert br.available == 5
  assert runCps(br.read(5)) == "ready"
  assert br.pollFillBuffer() == bfpEof
  echo "PASS: BufferedReader non-blocking fill polling"

# Test 11: a confirmed EAGAIN arms readiness without polling twice
block testWaitFillBuffer:
  let stream = PollStream(data: "ready")
  stream.readIntoProc = pollReadInto
  stream.waitReadableProc = pollWaitReadable
  let br = newBufferedReader(stream.AsyncStream, bufSize = 16)

  assert br.pollFillBuffer() == bfpWouldBlock
  assert stream.calls == 1
  assert runCps(br.waitFillBuffer())
  assert stream.calls == 2
  assert runCps(br.read(5)) == "ready"
  echo "PASS: BufferedReader readiness fill"

block testFillWithoutReadiness:
  # Some transports expose a direct probe and a future-returning read,
  # but no readiness callback. Do not lose the delayed bytes or probe twice.
  for separate in [false, true]:
    for mode in ["inline", "pending", "eof", "failure", "cancel"]:
      let source = newCpsFuture[string]()
      if mode == "inline": source.complete("xy")
      let stream = PollStream(data: "extra", readIntoProc: pollReadInto)
      var reads = 0
      stream.readProc = proc(s: AsyncStream, size: int): CpsFuture[string] =
        inc reads
        source
      let br = newBufferedReader(stream, bufSize = 16)
      if separate:
        doAssert br.pollFillBuffer() == bfpWouldBlock
        let unsupported = br.waitFillBuffer()
        doAssert unsupported.finished and unsupported.getError() of streams.AsyncIoError
        doAssert reads == 0 and stream.calls == 1
      let filling = if separate: br.fillAfterPoll() else: br.fillBuffer()
      doAssert reads == 1 and stream.calls == 1
      doAssert filling.finished == (mode == "inline")
      case mode
      of "cancel":
        filling.cancel()
        doAssert source.isCancelled and br.available == 0 and not br.atEof
      of "failure":
        let problem = newException(streams.AsyncIoError, "stream")
        source.fail(problem)
        doAssert filling.getError() == problem and br.available == 0 and not br.atEof
      of "eof":
        source.complete("")
        doAssert not filling.read() and br.atEof
      else:
        if mode == "pending": source.complete("xy")
        doAssert filling.read() and br.available == 2 and br.read(2).read() == "xy"
      doAssert reads == 1 and stream.calls == 1
  echo "PASS: buffered fills without a readiness callback use one asynchronous read"

block testFillError:
  # Reading immediately and reading after the first EAGAIN must expose
  # the same failure, even if a transport uses the direct buffer API.
  proc failRead(s: AsyncStream, buf: pointer, size: int): int =
    let stream = PollStream(s)
    inc stream.calls
    if stream.calls == 1: return -1
    if stream.calls == 2:
      stream.readIntoError = newException(ConnectionClosedError, "test stream reset")
    -2
  for calls in [0, 1]:
    let stream = PollStream(calls: calls, readIntoProc: failRead, waitReadableProc: pollWaitReadable)
    let br = newBufferedReader(stream)
    let failed = br.readExact(68)
    doAssert failed.finished and failed.getError() of ConnectionClosedError
    doAssert failed.getError().msg == "test stream reset" and stream.readIntoError == nil
    doAssert br.fillBuffer().getError().msg == "Read failed"
    doAssert not br.atEof
  echo "PASS: direct and readiness reads retain the transport error only once"

block testBufferedResultLifetimes:
  for chunk in [1, 2, 5, 16, 64]:
    for sample in [
        ("prefix", "\r\n"),
        ("letters-bbbb", "ab"),
        ("\0a\0b\0", "\xFF\x00a"),
        ("aaaaaaaaa", "aaab"),
        ("abababa", "abac"),
        ("tabs\t", "\0"),
        ("", "end")]:
      let (data, stop) = sample
      let pipe = newBufferStream()
      let reader = newBufferedReader(pipe, chunk)
      pipe.write("x" & data & stop & "suffix").read()
      pipe.signalEof()
      doAssert reader.readExact(1).read() == "x"
      let first = reader.readLine(stop)
      doAssert first.read() == data
      doAssert reader.readExact(6).read() == "suffix"
      doAssert reader.read(1).read().len == 0
      if data.len > 0:
        var changed = first.read()
        changed[0] = char(ord(changed[0]) xor 1)
        doAssert changed != data
      doAssert first.read() == data

  # Cancellation after a partial delimiter must leave the entire line
  # available for a replacement waiter.
  let input = newBufferStream()
  let reader = newBufferedReader(input, 3)
  let abandoned = reader.readLine("~~end~~")
  input.write("one~~e").read()
  doAssert not abandoned.finished
  abandoned.cancel()
  let resumed = reader.readLine("~~end~~")
  input.write("nd~~two").read()
  doAssert abandoned.isCancelled and resumed.read() == "one"
  doAssert reader.readExact(3).read() == "two"
  echo "PASS: buffered reads retain matching boundaries, suffixes and results"

block testIndexedLineBreaks:
  proc check[N: static int](text: string, consumed: int,
                             expected: openArray[int]) =
    let source = newBufferStream()
    runCps(source.AsyncStream.write(text))
    source.signalEof()
    let reader = newBufferedReader(source.AsyncStream, bufSize = text.len + 1)
    doAssert runCps(reader.fillBuffer())
    reader.consumeBuffered(consumed)
    var lines: array[N, int]
    let last = reader.searchHeaderEndOffset(lines)
    doAssert last == reader.searchHeaderEndOffset()
    if expected.len > 0:
      doAssert last == expected[^1]
      for i in 0 ..< min(N, expected.len):
        doAssert lines[i] == expected[i]
    else:
      doAssert last == -1
    doAssert reader.available == text.len - consumed

  template checkLines(n: static int) =
    check[n]("x\r\n\r\n", 0, [1])
    check[n]("\r\n\r\n", 0, [0])
    check[n]("x\r\n\r", 0, [])
    check[n]("01234\r\n7\r\n\r\nmore\r\n\r\n", 3, [2, 5])
    check[n]("\r\n\r\nab\r\r\n\r\n", 4, [3])
    check[n]("a\r\nb\r\nc\r\nd\r\ne\r\nf\r\n\r\nx", 0, [1, 4, 7, 10, 13, 16])
  checkLines(0)
  checkLines(1)
  checkLines(4)
  checkLines(8)
  echo "PASS: bounded CRLF positions use the unread offset and stop at the first header"

echo "All buffered I/O tests passed!"

when defined(nimAllocStats):
  block testCompletedReadFallback:
    # A transport with only readProc returns a string future. There is
    # already one necessary copy from its storage into the reader.
    var bytes = "data"
    bytes.add "23"
    let chunk = completedFuture(bytes)
    let stream = AsyncStream(readProc: proc(s: AsyncStream, size: int): CpsFuture[string] =
      chunk)
    let reader = newBufferedReader(stream, 64)
    doAssert reader.fillBuffer().read()
    reader.consumeBuffered(bytes.len)
    let before = getAllocStats()
    for _ in 1 .. 64:
      doAssert reader.fillBuffer().read()
      doAssert reader.available == bytes.len
      doAssert equalMem(reader.bufferData(), unsafeAddr bytes[0], bytes.len)
      reader.consumeBuffered(bytes.len)
    let cost = getAllocStats() - before
    doAssert cost == default(AllocStats), "the reader copied an intermediate string " & $cost
    doAssert chunk.read() == bytes
    echo "PASS: fallback reads copy directly from the completed result"

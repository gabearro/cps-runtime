## Ownership at stream handoffs, including the first blocked socket send.
import std/strutils
import cps/[runtime, eventloop]
import cps/io/[buffered, streams]

proc checkMemoryStreams() =
  let pipe = newBufferStream()
  let cancelled = pipe.read(8192)
  cancelled.cancel()
  let first = pipe.read(8192)
  var following: CpsFuture[string]
  first.addCallback(proc() =
    pipe.write("next").read()
    following = pipe.read(4)
  )
  let bytes = repeat("a\0bc", 1024)
  pipe.write(bytes).read()
  doAssert cancelled.isCancelled and first.readBorrowed() == bytes
  doAssert following != nil and following.read() == "next"

  for split in [false, true]:
    let input = newPrefixedStream(pipe, bytes)
    if split: doAssert input.read(1).read() == "a"
    let prefix = input.read(8192)
    pipe.write("inner").read()
    doAssert input.read(8192).read() == "inner"
    doAssert prefix.readBorrowed() == bytes[ord(split) .. ^1]

  let reader = newBufferedReader(pipe, bytes.len)
  pipe.write(bytes).read()
  doAssert reader.fillBuffer().read()
  let generation = reader.startGeneration()
  let storage = cast[pointer](reader.bufferData())
  let drained = reader.drainBuffer()
  doAssert reader.available == 0 and reader.startGeneration() != generation
  doAssert cast[pointer](unsafeAddr drained[0]) == storage
  let refill = reader.readExact(6)
  pipe.write("refill").read()
  doAssert refill.read() == "refill" and drained == bytes
  doAssert first.readBorrowed() == bytes
  pipe.close()

let rt = newCurrentThreadRuntime()
setMainRuntime(rt)
setCurrentRuntime(rt)
let defaultLocal = localFutureDefaultEnabled()
for local in [false, true]:
  setLocalFutureDefault(local)
  checkMemoryStreams()
setLocalFutureDefault(defaultLocal)

when defined(posix):
  from std/nativesockets import setBlocking, SocketHandle
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, setsockopt, SOL_SOCKET, SO_SNDBUF
  import cps/io/[tcp, udp, timeouts]

  type
    Pair = tuple[tx, rx: TcpStream]
    Outcome = enum deliverAll, cancelEarly, closeEarly

  proc openPair(): Pair =
    var fds: array[2, cint]
    doAssert posix.socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, fds) == 0
    for fd in fds: setBlocking(SocketHandle(fd), false)
    result = (newTcpStream(SocketHandle(fds[0])), newTcpStream(SocketHandle(fds[1])))
    var limit = 4096.cint
    doAssert posix.setsockopt(result.tx.fd, posix.SOL_SOCKET, posix.SO_SNDBUF,
      addr limit, posix.SockLen(sizeof(limit))) == 0

  proc close(p: Pair) =
    p.tx.closeImmediately()
    p.rx.closeImmediately()

  proc checkShortReads() =
    let p = openPair()
    defer: p.close()
    p.tx.write("now").read()
    let now = p.rx.read(1 shl 20)
    doAssert now.finished and now.readBorrowed() == "now"
    let later = p.rx.read(1 shl 20)
    doAssert not later.finished
    p.tx.write("later").read()
    doAssert runCps(withTimeout(later, 5000)) == "later"
    p.tx.closeImmediately()
    let eof = p.rx.read(1 shl 20)
    doAssert runCps(withTimeout(eof, 5000)) == ""
    when declared(capacity):
      for f in [now, later, eof]:
        doAssert f.readBorrowed().capacity < 1024

  proc checkWrite(bufferedWrite: bool, outcome: Outcome) =
    let p = openPair()
    defer: p.close()
    let expected = repeat("012\0abcd", 65536)
    var source = expected
    let writer = newBufferedWriter(p.tx, 1024)
    let sent = if bufferedWrite: writer.write(source) else: p.tx.write(source)
    doAssert not sent.finished
    # Both the caller's string and the writer's new storage can change
    # while the original operation still owns its unsent bytes.
    for i in 0 ..< source.len: source[i] = 'X'
    writer.write("next\0").read()
    doAssert p.tx.write("conflict").getError() of AsyncIoError
    let reader = newBufferedReader(p.rx)
    case outcome
    of closeEarly:
      p.tx.closeImmediately()
      doAssert sent.finished and sent.getError() of ConnectionClosedError
      doAssert writer.flush().hasError
      return
    of deliverAll:
      doAssert runCps(withTimeout(reader.readExact(expected.len), 5000)) == expected
      doAssert sent.finished and not sent.hasError
    of cancelEarly:
      sent.cancel()
      doAssert sent.isCancelled
      var received = 0
      while reader.pollFillBuffer() == bfpData:
        doAssert reader.available <= expected.len - received
        doAssert equalMem(reader.bufferData(), unsafeAddr expected[received], reader.available)
        received += reader.available
        reader.consumeBuffered(reader.available)
      doAssert received > 0 and received < expected.len
    runCps(withTimeout(writer.flush(), 5000))
    doAssert runCps(withTimeout(reader.readExact(5), 5000)) == "next\0"

  proc checkOverride() =
    let p = openPair()
    defer: p.close()
    let writer = newBufferedWriter(p.tx)
    let original = p.tx.writeProc
    let delayed = newCpsVoidFuture()
    var seen: string
    p.tx.writeProc = proc(s: AsyncStream, data: string): CpsVoidFuture =
      seen = data
      delayed
    writer.write("custom").read()
    doAssert writer.flush() == delayed
    p.tx.writeProc = original
    writer.write("normal").read()
    delayed.complete()
    writer.flush().read()
    doAssert p.rx.read(6).read() == "normal" and seen == "custom"

  proc checkPackets() =
    let tx = newUdpSocket()
    let rx = newUdpSocket()
    defer:
      tx.close()
      rx.close()
    rx.bindAddr("127.0.0.1", 0)
    let port = rx.localPort()
    for bytes in ["", "tiny", repeat("ab\0c", 1024)]:
      let packet = rx.recvFrom(4096)
      doAssert not packet.finished
      runCps(withTimeout(tx.sendToAddr(bytes, "127.0.0.1", port), 5000))
      doAssert runCps(withTimeout(packet, 5000)).data == bytes
      doAssert packet.readBorrowed().address == "127.0.0.1"
      when declared(capacity):
        if bytes.len < 1024: doAssert packet.readBorrowed().data.capacity < 1024

  for local in [false, true]:
    setLocalFutureDefault(local)
    checkShortReads()
    for bufferedWrite in [false, true]:
      for outcome in Outcome:
        checkWrite(bufferedWrite, outcome)
        doAssert getEventLoop().userIoHandleCount() == 0
    checkOverride()
    checkPackets()
    doAssert getEventLoop().userIoHandleCount() == 0
    doAssert getEventLoop().getStats().callbackErrors == 0
  setLocalFutureDefault(defaultLocal)
echo "PASS stream storage transfers and blocked writes"

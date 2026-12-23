## Cancellation and full-duplex regressions for line-oriented clients.
import std/[strutils, nativesockets]
when defined(posix):
  import std/[tempfiles, os]
  from std/posix import setsockopt, SO_SNDBUF, SOL_SOCKET
  import cps/io/unix
import cps/eventloop
import cps/io/[tcp, streams, buffered, timeouts]

let loop = getEventLoop()

proc checkPair(server, peer: AsyncStream) =
  # A timed-out read must preserve a partial line and not steal later bytes.
  peer.write("partial").read()
  let reader = newBufferedReader(server, 4)
  let pending = reader.readLine()
  let timed = withTimeout(pending, 5)
  try:
    discard runCps(timed)
    doAssert false, "Expected timeout"
  except streams.TimeoutError:
    discard
  doAssert pending.isCancelled and reader.available == 7
  doAssert loop.userIoHandleCount == 0
  peer.write(" line\r\n").read()
  discard loop.poll()
  doAssert runCps(withTimeout(reader.readLine(), 1000)) == "partial line"

  let raw = server.read(16)
  doAssert not raw.finished
  let overlapping = server.read(16)
  doAssert overlapping.finished and overlapping.getError() of AsyncIoError
  raw.cancel()
  peer.write("retry").read()
  discard loop.poll()
  doAssert runCps(withTimeout(server.read(16), 1000)) == "retry"

  # Resume each borrowed write across partial sends. The receiver drains the
  # socket only after the send buffer has filled. Both spans stay in scope.
  if server.writevBorrowedProc != nil:
    let first = repeat("a", 512 * 1024 + 3)
    let second = repeat("b", 128 * 1024)
    let receiver = newBufferedReader(peer)
    let two = server.writevBorrowed(unsafeAddr first[0], first.len,
                                    unsafeAddr second[0], second.len)
    doAssert not two.finished
    doAssert runCps(withTimeout(receiver.readExact(first.len + second.len),
                                5000)) == first & second
    two.read()
    let one = server.writeBorrowed(unsafeAddr first[0], first.len)
    doAssert not one.finished
    doAssert runCps(withTimeout(receiver.readExact(first.len), 5000)) == first
    one.read()

  # Both directions can be blocked at the same time. A write retry must
  # not replace a read wait, and cancelling a write must leave reads intact.
  let line = reader.readLine("\n")
  let writing = server.write(repeat("a", 4 * 1024 * 1024))
  doAssert not writing.finished
  let overlappingWrite = server.write("another")
  doAssert overlappingWrite.finished and overlappingWrite.getError of AsyncIoError
  peer.write("command\n").read()
  doAssert runCps(withTimeout(line, 1000)) == "command"
  let next = reader.readLine("\n")
  writing.cancel()
  peer.write("second\n").read()
  doAssert runCps(withTimeout(next, 1000)) == "second"

  let pendingRead = server.read(16)
  let pendingWrite = server.write(repeat("b", 4 * 1024 * 1024))
  doAssert not pendingWrite.finished
  server.close()
  doAssert pendingRead.finished and pendingRead.getError of ConnectionClosedError
  doAssert pendingWrite.finished and pendingWrite.getError of ConnectionClosedError
  peer.close()
  doAssert loop.userIoHandleCount == 0

template checkListener(listener, connect: untyped) =
  let abandoned = listener.accept()
  abandoned.cancel()
  doAssert loop.userIoHandleCount == 0
  let accepting = listener.accept()
  let peer = runCps(connect)
  let server = runCps(withTimeout(accepting, 1000))
  when defined(posix):
    var capacity: cint = 16384
    doAssert setsockopt(server.fd, SOL_SOCKET.cint, SO_SNDBUF.cint,
                        addr capacity, sizeof(capacity).SockLen) == 0
  checkPair(server.AsyncStream, peer.AsyncStream)
  let closing = listener.accept()
  listener.close()
  doAssert closing.finished and closing.getError of ConnectionClosedError
  doAssert listener.accept().getError of ConnectionClosedError
  doAssert loop.userIoHandleCount == 0

when defined(posix):
  block unixDuplex:
    let dir = createTempDir("cps-pending-", "", "/tmp")
    defer: removeDir(dir)
    let path = dir / "socket"
    let listener = unixListen(path)
    checkListener(listener, unixConnect(path))
    echo "PASS: Unix socket cancellation, close and duplex waits"

  block tcpDuplex:
    let listener = tcpListen("127.0.0.1", 0)
    checkListener(listener, tcpConnect("127.0.0.1", listener.localPort()))
    echo "PASS: TCP cancellation, close and duplex waits"

block bufferedClose:
  let listener = tcpListen("127.0.0.1", 0)
  let accepted = listener.accept()
  let peer = runCps(tcpConnect("127.0.0.1", listener.localPort()))
  let server = runCps(accepted)
  let line = newBufferedReader(server).readLine()
  server.closeImmediately()
  doAssert line.finished and line.getError of ConnectionClosedError
  var byte = 'x'
  let closedWrite = server.writevBorrowed(addr byte, 1, addr byte, 1)
  doAssert closedWrite.hasError and closedWrite.getError.msg == "Cannot write to closed stream"
  peer.closeImmediately()
  listener.close()
  doAssert loop.userIoHandleCount == 0
  echo "PASS: immediate close settles pending buffered reads"

block bufferedFallback:
  let stream = newBufferStream()
  let reader = newBufferedReader(stream, 1)
  doAssert stream.read(0).read() == ""
  doAssert reader.read(0).read() == ""
  doAssert stream.read(-1).getError of ValueError
  doAssert reader.read(-1).getError of ValueError
  doAssert reader.readExact(-1).getError of ValueError
  let cancelled = reader.readExact(8)
  stream.write("part").read()
  doAssert not cancelled.finished
  cancelled.cancel()
  let suffix = repeat("x", 16384)
  stream.write(suffix & "\r").read()
  let line = reader.readLine()
  doAssert not line.finished
  stream.write("\nnext\r\n").read()
  doAssert line.read() == "part" & suffix
  doAssert reader.readLine().read() == "next"
  stream.close()
  echo "PASS: cancellation preserves a long line across one-byte fills and split CRLF"

block cancellation:
  let delayed = cpsSleep(60_000)
  let outer = withTimeout(delayed, 120_000)
  outer.cancel()
  doAssert delayed.isCancelled
  let inner = newCpsFuture[int]()
  let typed = withTimeout(inner, 60_000)
  typed.cancel()
  doAssert inner.isCancelled
  doAssert not loop.hasWork
  doAssert runCps(withTimeout(completedFuture(1), 60_000)) == 1
  doAssert loop.pendingTimerCount == 0
  echo "PASS: cancelling timed operations retires owned timers"

doAssert loop.getStats.callbackErrors == 0

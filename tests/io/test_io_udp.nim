## Tests for CPS I/O UDP

import cps/runtime
import cps/transform
import cps/eventloop
import cps/io/streams
import cps/io/udp
import std/[monotimes, nativesockets, times]
from std/posix import Sockaddr_in, Sockaddr_storage, getsockname, getsockopt,
                      SockLen, SOL_SOCKET, SO_REUSEPORT, pipe, read, write, close

# A fast poll may run many times before loopback delivery. Bound the wait
# by time, then assert the exact sequence and number of callbacks below.
template driveUntil(done: untyped) =
  block:
    let deadline = getMonoTime() + initDuration(seconds = 2)
    while not (done):
      doAssert getMonoTime() < deadline, "UDP callback deadline exceeded"
      discard getEventLoop().poll()

when defined(macosx):
  let queueLength {.importc: "SO_NUMRCVPKT", header: "<sys/socket.h>".}: cint

proc waitForBacklog(sock: UdpSocket, count: int) =
  # The drain tests require an existing backlog. Darwin delivers loopback
  # packets asynchronously, even after sendto has returned successfully.
  when defined(macosx):
    let deadline = getMonoTime() + initDuration(seconds = 2)
    var queued: cint
    while queued < count:
      var size = SockLen(sizeof(queued))
      doAssert getsockopt(sock.fd, SOL_SOCKET, queueLength, addr queued, addr size) == 0
      doAssert getMonoTime() < deadline, "UDP backlog did not arrive"

# Helper: get the port assigned to a bound UDP socket
proc getBoundPort(sock: UdpSocket): int =
  var localAddr: Sockaddr_in
  var addrLen: SockLen = sizeof(localAddr).SockLen
  let rc = getsockname(sock.fd, cast[ptr SockAddr](addr localAddr), addr addrLen)
  assert rc == 0, "getsockname failed"
  result = ntohs(localAddr.sin_port).int

# Test 1: UDP loopback send/recv
block testUdpLoopback:
  let receiver = newUdpSocket()
  receiver.bindAddr("127.0.0.1", 0)
  let port = receiver.getBoundPort()

  let sender = newUdpSocket()

  proc recvTask(recv: UdpSocket): CpsFuture[Datagram] {.cps.} =
    let dg = await recv.recvFrom(1024)
    return dg

  proc sendTask(send: UdpSocket, p: int): CpsVoidFuture {.cps.} =
    await cpsYield()  # Let receiver register first
    await send.sendTo("hello udp", "127.0.0.1", p)

  let rf = recvTask(receiver)
  let sf = sendTask(sender, port)
  # Drive both: wait for send to complete, then recv should have data
  let loop = getEventLoop()
  while not rf.finished or not sf.finished:
    loop.tick()
    if not loop.hasWork:
      break

  assert rf.finished, "recv should be finished"
  assert sf.finished, "send should be finished"
  let receivedDatagram = rf.read()
  assert receivedDatagram.data == "hello udp",
    "Expected 'hello udp', got '" & receivedDatagram.data & "'"
  assert receivedDatagram.address == "127.0.0.1",
    "Expected sender address 127.0.0.1, got '" & receivedDatagram.address & "'"
  assert receivedDatagram.port > 0, "Expected valid sender port"

  receiver.close()
  sender.close()
  echo "PASS: UDP loopback send/recv"

# Test 2: Multiple datagrams
block testUdpMultiple:
  let receiver = newUdpSocket()
  receiver.bindAddr("127.0.0.1", 0)
  let port = receiver.getBoundPort()

  let sender = newUdpSocket()

  proc recvTask(recv: UdpSocket): CpsFuture[seq[string]] {.cps.} =
    var received: seq[string]
    for i in 0 ..< 3:
      let dg = await recv.recvFrom(1024)
      received.add(dg.data)
    return received

  proc sendTask(send: UdpSocket, p: int): CpsVoidFuture {.cps.} =
    await cpsYield()
    await send.sendTo("one", "127.0.0.1", p)
    await send.sendTo("two", "127.0.0.1", p)
    await send.sendTo("three", "127.0.0.1", p)

  let rf = recvTask(receiver)
  let sf = sendTask(sender, port)
  let loop = getEventLoop()
  while not rf.finished or not sf.finished:
    loop.tick()
    if not loop.hasWork:
      break

  assert rf.finished, "recv should be finished"
  let received = rf.read()
  assert received.len == 3, "Expected 3 datagrams, got " & $received.len
  assert "one" in received
  assert "two" in received
  assert "three" in received

  receiver.close()
  sender.close()
  echo "PASS: UDP multiple datagrams"

# Test 3: Close UDP socket
block testUdpClose:
  let sock = newUdpSocket()
  assert not sock.closed
  sock.close()
  assert sock.closed
  echo "PASS: UDP close"

# Test 4: trySendToAddr fire-and-forget + recvFrom
block testTrySendToAddr:
  let receiver = newUdpSocket()
  receiver.bindAddr("127.0.0.1", 0)
  let port = receiver.getBoundPort()

  let sender = newUdpSocket()

  proc recvTask(recv: UdpSocket): CpsFuture[Datagram] {.cps.} =
    let dg = await recv.recvFrom(1024)
    return dg

  let rf = recvTask(receiver)

  # Fire-and-forget send
  let ok = sender.trySendToAddr("fire-and-forget", "127.0.0.1", port)
  assert ok, "trySendToAddr should succeed on loopback"

  let loop = getEventLoop()
  while not rf.finished:
    loop.tick()
    if not loop.hasWork:
      break

  assert rf.finished, "recv should be finished"
  let dg = rf.read()
  assert dg.data == "fire-and-forget",
    "Expected 'fire-and-forget', got '" & dg.data & "'"

  receiver.close()
  sender.close()
  echo "PASS: trySendToAddr fire-and-forget"

# Test 5: sendToAddr async with write-readiness
block testSendToAddr:
  let receiver = newUdpSocket()
  receiver.bindAddr("127.0.0.1", 0)
  let port = receiver.getBoundPort()

  let sender = newUdpSocket()

  proc recvTask(recv: UdpSocket): CpsFuture[Datagram] {.cps.} =
    let dg = await recv.recvFrom(1024)
    return dg

  proc sendTask(send: UdpSocket, p: int): CpsVoidFuture {.cps.} =
    await cpsYield()
    await send.sendToAddr("async-addr-send", "127.0.0.1", p)

  let rf = recvTask(receiver)
  let sf = sendTask(sender, port)
  let loop = getEventLoop()
  while not rf.finished or not sf.finished:
    loop.tick()
    if not loop.hasWork:
      break

  assert rf.finished, "recv should be finished"
  assert sf.finished, "send should be finished"
  let dg = rf.read()
  assert dg.data == "async-addr-send",
    "Expected 'async-addr-send', got '" & dg.data & "'"

  receiver.close()
  sender.close()
  echo "PASS: sendToAddr async"

# Test 6: onRecv persistent callback receives multiple datagrams
block testOnRecv:
  let receiver = newUdpSocket()
  receiver.bindAddr("127.0.0.1", 0)
  let port = receiver.getBoundPort()

  let sender = newUdpSocket()

  var received: seq[string]

  receiver.onRecv(1024, proc(data: string, srcAddr: Sockaddr_storage, addrLen: SockLen) =
    received.add(data)
  )

  # Send 3 datagrams with a short delay between each to allow drain+reregister
  proc sendTask(send: UdpSocket, p: int): CpsVoidFuture {.cps.} =
    discard send.trySendToAddr("msg1", "127.0.0.1", p)
    await cpsYield()
    discard send.trySendToAddr("msg2", "127.0.0.1", p)
    await cpsYield()
    discard send.trySendToAddr("msg3", "127.0.0.1", p)

  let sf = sendTask(sender, port)
  let loop = getEventLoop()

  # Run enough ticks to process all 3 messages
  var ticks = 0
  while ticks < 30 and (received.len < 3 or not sf.finished):
    loop.tick()
    ticks += 1

  assert received.len == 3, "Expected 3 datagrams via onRecv, got " & $received.len
  assert "msg1" in received
  assert "msg2" in received
  assert "msg3" in received

  # Now cancelOnRecv and verify no more datagrams are received
  receiver.cancelOnRecv()
  discard sender.trySendToAddr("msg4", "127.0.0.1", port)

  # Run a few ticks
  for i in 0 ..< 5:
    loop.tick()

  assert received.len == 3, "Expected still 3 after cancelOnRecv, got " & $received.len

  receiver.close()
  sender.close()
  echo "PASS: onRecv persistent callback"

proc testReceiveFairness(bounded: bool) =
  # Replenish an initial backlog. The command pipe and a ready task must
  # both get a turn before the first backlog has been processed.
  const Limit = 8
  const Initial = 4 * Limit
  const Total = 257
  let loop = getEventLoop()
  let receiver = newUdpSocket()
  receiver.bindAddr("127.0.0.1", 0)
  let port = receiver.getBoundPort()
  let sender = newUdpSocket()
  var fds: array[2, cint]
  doAssert posix.pipe(fds) == 0
  var received, pipeAt, readyAt: int
  var ok = true
  loop.registerRead(fds[0], proc() =
    var command: char
    let n = posix.read(fds[0], addr command, 1)
    if n != 1 or command != 'q': ok = false
    pipeAt = received
    loop.unregister(fds[0])
  )
  proc receive(data: string, srcAddr: Sockaddr_storage, addrLen: SockLen) =
    if data != $received: ok = false
    inc received
    if received == 1:
      var command = 'q'
      if posix.write(fds[1], addr command, 1) != 1: ok = false
      loop.scheduleCallback(proc() = readyAt = received)
    let next = received + Initial - 1
    if next < Total and not sender.trySendToAddr($next, "127.0.0.1", port):
      ok = false
    if received == 3:
      raise newException(ValueError, "one failed callback still uses one packet of the budget")

  if bounded:
    receiver.onRecvBurst(64, Limit, receive)
  else:
    receiver.onRecv(64, receive)
  for i in 0 ..< Initial:
    doAssert sender.trySendToAddr($i, "127.0.0.1", port)
  receiver.waitForBacklog(Initial)
  driveUntil(received == Total and pipeAt > 0 and readyAt > 0)
  doAssert ok and received == Total
  if bounded:
    doAssert readyAt in 1 .. Limit
    doAssert pipeAt in 1 .. 2 * Limit
  else:
    doAssert readyAt >= Initial and pipeAt >= Initial
  receiver.close()
  sender.close()
  discard posix.close(fds[0])
  discard posix.close(fds[1])

testReceiveFairness(false)
testReceiveFairness(true)
echo "PASS: bounded UDP drains yield to commands while onRecv still drains to empty"

block testBurstEnd:
  let receiver = newUdpSocket()
  receiver.bindAddr("127.0.0.1", 0)
  let sender = newUdpSocket()
  let port = receiver.getBoundPort()
  var received = 0
  var ends: seq[int]
  proc receive(data: string, srcAddr: Sockaddr_storage, addrLen: SockLen) =
    inc received
    if received == 2: raise newException(ValueError, "last callback in batch")
    if received == 4: receiver.close()
  proc finish() =
    ends.add(received)
    if ends.len == 1: raise newException(ValueError, "still rearm the socket")
  receiver.onRecvBurst(64, 2, receive, finish)
  for i in 1 .. 3:
    doAssert sender.trySendToAddr($i, "127.0.0.1", port)
  receiver.waitForBacklog(3)
  driveUntil(received >= 3)
  doAssert ends == @[2, 3] # budget reached, then socket drained
  for i in 4 .. 5:
    doAssert sender.trySendToAddr($i, "127.0.0.1", port)
  receiver.waitForBacklog(2)
  driveUntil(receiver.closed)
  doAssert ends == @[2, 3, 4] and receiver.closed
  sender.close()
  echo "PASS: UDP burst completion runs once at the limit, drain and close"

block testSlowReceive:
  # A single slow packet must not turn a 64-packet allowance into dozens
  # of blocked callbacks. Exercise the exception and ordinary rearm paths.
  let receiver = newUdpSocket()
  receiver.bindAddr("127.0.0.1", 0)
  let sender = newUdpSocket()
  let loop = getEventLoop()
  var ends: seq[int]
  var received, readyAt: int
  proc receive(data: string, srcAddr: Sockaddr_storage, addrLen: SockLen) =
    inc received
    doAssert data == $received
    if received == 1:
      loop.scheduleCallback(proc() = readyAt = received)
      let until = getMonoTime() + initDuration(milliseconds = 2)
      while getMonoTime() < until: discard
      raise newException(ValueError, "slow callback")
  proc finish() = ends.add(received)
  receiver.onRecvBurst(64, 64, receive, finish, maxBurstUs = 1000)
  for i in 1 .. 4: doAssert sender.trySendToAddr($i, "127.0.0.1", receiver.getBoundPort())
  receiver.waitForBacklog(4)
  driveUntil(received == 4 and readyAt > 0)
  doAssert readyAt == 1 and ends[0] == 1 and ends[^1] == 4
  sender.close()
  receiver.close()
  echo "PASS: slow UDP callbacks flush the partial burst and yield without losing datagrams"

block testCloseDuringBurst:
  let receiver = newUdpSocket()
  receiver.bindAddr("127.0.0.1", 0)
  let port = receiver.getBoundPort()
  let sender = newUdpSocket()
  var received = 0
  receiver.onRecvBurst(64, 4, proc(data: string, srcAddr: Sockaddr_storage, addrLen: SockLen) =
    inc received
    receiver.close()
  )
  doAssert sender.trySendToAddr("a", "127.0.0.1", port)
  doAssert sender.trySendToAddr("b", "127.0.0.1", port)
  receiver.waitForBacklog(2)
  driveUntil(receiver.closed)
  doAssert received == 1 and receiver.closed
  sender.close()
  echo "PASS: closing a UDP receiver during a burst stops callbacks and rearming"

# Borrowed receive and byte-sequence send avoid intermediate string copies.
block testBorrowedRecvAndByteSend:
  let receiver = newUdpSocket()
  receiver.bindAddr("127.0.0.1", 0)
  let port = receiver.getBoundPort()
  let sender = newUdpSocket()
  var received = ""

  receiver.onRecvBorrowed(1024,
    proc(data: openArray[byte], srcAddr: Sockaddr_storage, addrLen: SockLen) =
      received = newString(data.len)
      if data.len > 0:
        copyMem(addr received[0], unsafeAddr data[0], data.len)
  )
  let sendFuture = sender.sendToAddrBytes(
    @[byte('b'), byte('o'), byte('r'), byte('r'), byte('o'), byte('w')],
    "127.0.0.1", port)

  let loop = getEventLoop()
  var ticks = 0
  while ticks < 20 and (received.len == 0 or not sendFuture.finished):
    loop.tick()
    ticks += 1

  assert sendFuture.finished and not sendFuture.hasError()
  assert received == "borrow"
  receiver.close()
  sender.close()
  echo "PASS: borrowed recv and byte send"

block testTryByteSend:
  let receiver = newUdpSocket()
  receiver.bindAddr("127.0.0.1", 0)
  let port = receiver.getBoundPort()
  let sender = newUdpSocket()
  var received = ""

  receiver.onRecvBorrowed(1024,
    proc(data: openArray[byte], srcAddr: Sockaddr_storage, addrLen: SockLen) =
      received = newString(data.len)
      if data.len > 0:
        copyMem(addr received[0], unsafeAddr data[0], data.len)
  )
  let sent = sender.trySendToAddrBytes(
    [byte('f'), byte('a'), byte('s'), byte('t')], "127.0.0.1", port)

  let loop = getEventLoop()
  var ticks = 0
  while ticks < 20 and received.len == 0:
    loop.tick()
    inc ticks

  assert sent
  assert received == "fast"
  receiver.close()
  sender.close()
  echo "PASS: synchronous byte send fast path"

block testTryBatchByteSend:
  let receiver = newUdpSocket()
  receiver.bindAddr("127.0.0.1", 0)
  let port = receiver.getBoundPort()
  let sender = newUdpSocket()
  var received: seq[string] = @[]

  receiver.onRecvBorrowed(1024,
    proc(data: openArray[byte], srcAddr: Sockaddr_storage, addrLen: SockLen) =
      var value = newString(data.len)
      if data.len > 0:
        copyMem(addr value[0], unsafeAddr data[0], data.len)
      received.add value
  )
  let payloads = @[
    @[byte('b'), byte('0')],
    @[byte('b'), byte('1')],
    @[byte('b'), byte('2')],
    @[byte('b'), byte('3')]
  ]
  let sent = sender.trySendToAddrBatchBytes(payloads, "127.0.0.1", port)

  let loop = getEventLoop()
  var ticks = 0
  while ticks < 20 and received.len < sent:
    loop.tick()
    inc ticks

  assert sent == payloads.len
  assert received == @["b0", "b1", "b2", "b3"]
  receiver.close()
  sender.close()
  echo "PASS: bounded byte datagram batch send"

block testReusePortBind:
  let first = newUdpSocket()
  first.bindAddr("127.0.0.1", 0, reusePort = true)
  let port = first.getBoundPort()
  var enabled: cint = 0
  var enabledLen = sizeof(enabled).SockLen
  assert getsockopt(first.fd, SOL_SOCKET, SO_REUSEPORT,
                    addr enabled, addr enabledLen) == 0
  assert enabled != 0
  let second = newUdpSocket()
  second.bindAddr("127.0.0.1", port, reusePort = true)
  first.close()
  second.close()
  echo "PASS: UDP SO_REUSEPORT bind"

# Test 7: parseSenderAddress extracts correct IP and port
block testParseSenderAddress:
  let receiver = newUdpSocket()
  receiver.bindAddr("127.0.0.1", 0)
  let port = receiver.getBoundPort()

  let sender = newUdpSocket()
  sender.bindAddr("127.0.0.1", 0)
  let senderPort = sender.getBoundPort()

  var rawDg: RawDatagram
  var gotDatagram = false

  receiver.onRecv(1024, proc(data: string, srcAddr: Sockaddr_storage, addrLen: SockLen) =
    rawDg = RawDatagram(data: data, srcAddr: srcAddr, addrLen: addrLen)
    gotDatagram = true
  )

  discard sender.trySendToAddr("addr-test", "127.0.0.1", port)

  let loop = getEventLoop()
  var ticks = 0
  while not gotDatagram and ticks < 20:
    loop.tick()
    ticks += 1

  assert gotDatagram, "Should have received datagram"
  assert rawDg.data == "addr-test"

  let (ip, srcPort) = parseSenderAddress(rawDg)
  assert ip == "127.0.0.1", "Expected sender IP 127.0.0.1, got '" & ip & "'"
  assert srcPort == senderPort, "Expected sender port " & $senderPort & ", got " & $srcPort

  receiver.cancelOnRecv()
  receiver.close()
  sender.close()
  echo "PASS: parseSenderAddress"

# Test 8: fillSockaddrIp rejects invalid IP
block testFillSockaddrIpInvalid:
  var sa: Sockaddr_storage
  var gotError = false
  try:
    discard fillSockaddrIp("not-an-ip", 53, AF_INET, sa)
  except streams.AsyncIoError:
    gotError = true
  assert gotError, "fillSockaddrIp should raise on invalid IP"
  echo "PASS: fillSockaddrIp rejects invalid IP"

block pendingReadOwnership:
  let sock = newUdpSocket()
  sock.bindAddr("127.0.0.1", 0)
  let original = sock.recvFrom()
  let other = sock.recvFrom()
  doAssert other.finished and other.getError() of AsyncIoError
  sock.cancelOnRecv() # Only persistent registrations can be cancelled this way.
  let sender = newUdpSocket()
  doAssert sender.trySendToAddr("kept", "127.0.0.1", sock.localPort())
  doAssert runCps(original).data == "kept"
  let pending = sock.recvFrom()
  sock.close()
  doAssert pending.finished and pending.getError() of ConnectionClosedError
  doAssert sock.recvFrom().getError() of ConnectionClosedError
  doAssert sock.sendToAddr("a", "127.0.0.1", 1234).getError() of ConnectionClosedError
  sender.close()
  echo "PASS: UDP one-shot read ownership and close"

block replacePersistent:
  let receiver = newUdpSocket()
  receiver.bindAddr("127.0.0.1", 0)
  let sender = newUdpSocket()
  var packets: seq[string]
  proc replacement(data: string, sa: Sockaddr_storage, length: SockLen) =
    packets.add("new-" & data)
    receiver.cancelOnRecv()
  receiver.onRecv(32, proc(data: string, sa: Sockaddr_storage, length: SockLen) =
    packets.add("old-" & data)
    receiver.onRecvBurst(32, 1, replacement)
  )
  doAssert receiver.recvFrom(32).getError() of AsyncIoError
  for s in ["a", "b", "c"]:
    doAssert sender.trySendToAddr(s, "127.0.0.1", receiver.localPort())
  receiver.waitForBacklog(3)
  driveUntil(packets.len >= 2)
  doAssert packets == @["old-a", "new-b"]
  doAssert runCps(receiver.recvFrom(32)).data == "c"
  receiver.close()
  sender.close()
  echo "PASS: UDP callbacks can replace and cancel themselves during a drain"

block emptyPackets:
  let sock = newUdpSocket()
  sock.bindAddr("127.0.0.1", 0)
  let peer = newUdpSocket()
  var sizes: seq[int]
  sock.onRecvBorrowed(32, proc(data: openArray[byte], sa: Sockaddr_storage, n: SockLen) =
    sizes.add(data.len)
    sock.cancelOnRecv()
  )
  doAssert peer.trySendToAddr("", "127.0.0.1", sock.localPort())
  runCps(peer.sendToAddr("", "127.0.0.1", sock.localPort()))
  sock.waitForBacklog(2)
  driveUntil(sizes.len > 0)
  doAssert sizes == @[0]
  doAssert runCps(sock.recvFrom(32)).data.len == 0
  sock.close()
  peer.close()
  echo "PASS: an empty UDP datagram is data, including on borrowed callbacks"

echo "All UDP tests passed!"

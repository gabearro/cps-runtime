## Tests for I/O operations on the MT event loop
##
## Verifies that existing TCP/UDP I/O works correctly when
## the MT runtime is active.
##
## Run with --mm:arc, --mm:orc, or --mm:atomicArc.

import cps/mt
import cps/transform
import cps/io/streams
import cps/io/tcp
import cps/io/udp
import std/[atomics, monotimes, nativesockets, os, strutils, times]
import std/posix as posix
from std/posix import Sockaddr_in, getsockname, SockLen

let loop = initMtRuntime(numWorkers = 2)

var primaryBatch: array[64, CpsVoidFuture]
var primaryBatchDone: Atomic[bool]

block testCompletionBeforeWait:
  # A worker can finish after the caller checks the future but before
  # tick enters select. Drive this window explicitly, without timing a race.
  for fut in primaryBatch.mitems:
    fut = newCpsVoidFuture()
    fut.pinFutureRuntime()
  discard loop.poll()
  loop.resetStats()
  if not primaryBatch[^1].finished:
    currentRuntime().runtime.callbackDispatcher(proc() =
      for i in 0 ..< primaryBatch.len:
        primaryBatch[i].complete()
      primaryBatchDone.store(true, moRelease)
    )
    let deadline = getMonoTime() + initDuration(seconds = 5)
    while not primaryBatchDone.load(moAcquire):
      doAssert getMonoTime() < deadline
      os.sleep(1)
    # A nonblocking poll observes the pending signal without risking
    # an unbounded wait if a regression loses it.
    discard loop.poll()
  doAssert primaryBatch[^1].finished
  doAssert loop.getStats().wakeSignalsSent == 1
  echo "PASS: completions before manual wait leave one coalesced wake"

template driveBoth(a, b: untyped) =
  # A failed peer cannot satisfy the remaining accept/read. Surface the
  # first error while we still know which operation failed.
  while not a.finished or not b.finished:
    if a.finished and a.hasError: raise a.getError()
    if b.finished and b.hasError: raise b.getError()
    loop.tick()

# A worker may already be suspending or finishing the continuation when
# its submitter returns. Exercise that overlap repeatedly under ORC.
const EchoRounds = when compileOption("gc", "orc"): 512 else: 8
for _ in 1 .. EchoRounds:
  let listener = tcpListen("127.0.0.1", 0)
  var localAddr: Sockaddr_in
  var addrLen: SockLen = sizeof(localAddr).SockLen
  let rc = getsockname(listener.fd, cast[ptr SockAddr](addr localAddr), addr addrLen)
  assert rc == 0, "getsockname failed"
  let port = nativesockets.ntohs(localAddr.sin_port).int

  proc serverTask(l: TcpListener): CpsFuture[string] {.cps.} =
    let client = await l.accept()
    let data = await client.AsyncStream.read(1024)
    await client.AsyncStream.write(data)
    client.AsyncStream.close()
    return data

  proc clientTask(p: int): CpsFuture[string] {.cps.} =
    let conn = await tcpConnect("127.0.0.1", p)
    await conn.AsyncStream.write("hello mt-tcp")
    let reply = await conn.AsyncStream.read(1024)
    conn.AsyncStream.close()
    return reply

  let sf = serverTask(listener)
  let cf = clientTask(port)
  driveBoth(sf, cf)
  let serverData = sf.read()
  let clientReply = cf.read()
  assert serverData == "hello mt-tcp", "Server got: " & serverData
  assert clientReply == "hello mt-tcp", "Client got: " & clientReply
  listener.close()
echo "PASS: TCP echo and continuation ownership on MT event loop"

# Test 2: UDP on MT event loop
block testMtUdp:
  let recvSock = newUdpSocket()
  recvSock.bindAddr("127.0.0.1", 0)
  var localAddr: Sockaddr_in
  var addrLen: SockLen = sizeof(localAddr).SockLen
  let rc = getsockname(recvSock.fd, cast[ptr SockAddr](addr localAddr), addr addrLen)
  assert rc == 0, "getsockname failed"
  let port = nativesockets.ntohs(localAddr.sin_port).int

  let sendSock = newUdpSocket()

  proc sender(sock: UdpSocket, p: int): CpsVoidFuture {.cps.} =
    await cpsYield()  # Let receiver register first
    await sock.sendTo("udp mt test", "127.0.0.1", p)

  proc receiver(sock: UdpSocket): CpsFuture[string] {.cps.} =
    let pkt = await sock.recvFrom(1024)
    return pkt.data

  let rf = receiver(recvSock)
  let sf = sender(sendSock, port)
  driveBoth(rf, sf)
  let data = rf.read()
  assert data == "udp mt test", "Expected 'udp mt test', got: " & data
  recvSock.close()
  sendSock.close()
  echo "PASS: UDP on MT event loop"

# Test 3: TCP + spawnBlocking mixed
block testMtTcpBlocking:
  let listener = tcpListen("127.0.0.1", 0)
  var localAddr: Sockaddr_in
  var addrLen: SockLen = sizeof(localAddr).SockLen
  let rc = getsockname(listener.fd, cast[ptr SockAddr](addr localAddr), addr addrLen)
  assert rc == 0, "getsockname failed"
  let port = nativesockets.ntohs(localAddr.sin_port).int

  proc uppercaseBlocking(input: string): CpsFuture[string] =
    ## Non-CPS helper: offloads toUpperAscii to a worker thread.
    let inputCopy = input  # Copy for the gcsafe closure
    spawnBlocking(proc(): string {.gcsafe.} =
      var s = ""
      for c in inputCopy:
        s.add c.toUpperAscii()
      return s
    )

  proc server(l: TcpListener): CpsFuture[string] {.cps.} =
    let client = await l.accept()
    let data = await client.AsyncStream.read(1024)
    let processed = await uppercaseBlocking(data)
    await client.AsyncStream.write(processed)
    client.AsyncStream.close()
    return processed

  proc client(p: int): CpsFuture[string] {.cps.} =
    let conn = await tcpConnect("127.0.0.1", p)
    await conn.AsyncStream.write("hello")
    let reply = await conn.AsyncStream.read(1024)
    conn.AsyncStream.close()
    return reply

  let sf = server(listener)
  let cf = client(port)
  driveBoth(sf, cf)
  let serverResult = sf.read()
  let clientReply = cf.read()
  assert serverResult == "HELLO", "Server processed: " & serverResult
  assert clientReply == "HELLO", "Client got: " & clientReply
  listener.close()
  echo "PASS: TCP + spawnBlocking mixed"

# Test 4: Deferred registerRead from non-reactor thread must fire
# for pre-existing data on kqueue.
block testMtDeferredRegisterReadPreexisting:
  var iter = 0
  while iter < 64:
    var fds: array[0..1, cint]
    doAssert posix.pipe(fds) == 0, "pipe failed"
    let readFd = SocketHandle(fds[0])

    var marker: array[1, byte]
    marker[0] = byte(iter and 0xFF)
    doAssert posix.write(fds[1], addr marker[0], 1) == 1, "write to pipe failed"

    let fired = newCpsFuture[int]()
    fired.pinFutureRuntime()
    let regFut = spawnBlocking(proc(): int {.gcsafe.} =
      {.cast(gcsafe).}:
        let ev = getEventLoop()
        ev.registerRead(readFd, proc() =
          var buf: array[8, byte]
          discard posix.read(cint(int(readFd)), addr buf[0], buf.len)
          ev.disarm(readFd)
          if not fired.finished:
            # The caller may immediately close this pipe on another
            # thread and reuse its descriptor for a new socket.
            fired.complete(ev.userIoHandleCount())
        )
      return 1
    )

    var ticks = 0
    while (not regFut.finished or not fired.finished) and ticks < 5000:
      loop.tick()
      inc ticks

    if not fired.finished:
      try:
        loop.unregister(readFd)
      except Exception:
        discard

    discard posix.close(fds[0])
    discard posix.close(fds[1])

    doAssert regFut.finished, "blocking registration did not complete"
    doAssert not regFut.hasError(), "blocking registration failed"
    doAssert fired.finished,
      "deferred registerRead missed pre-existing data (iter " & $iter & ")"
    doAssert fired.read() == 0, "read registration survived handoff"
    inc iter
  echo "PASS: MT deferred registerRead handles pre-existing readability"

# Test 5: Deferred registerWrite from non-reactor thread must fire
# for pre-existing writability on kqueue.
block testMtDeferredRegisterWritePreexisting:
  var iter = 0
  while iter < 64:
    var fds: array[0..1, cint]
    doAssert posix.pipe(fds) == 0, "pipe failed"
    let writeFd = SocketHandle(fds[1])

    let fired = newCpsFuture[int]()
    fired.pinFutureRuntime()
    let regFut = spawnBlocking(proc(): int {.gcsafe.} =
      {.cast(gcsafe).}:
        let ev = getEventLoop()
        ev.registerWrite(writeFd, proc() =
          ev.disarm(writeFd)
          if not fired.finished:
            fired.complete(ev.userIoHandleCount())
        )
      return 1
    )

    var ticks = 0
    while (not regFut.finished or not fired.finished) and ticks < 5000:
      loop.tick()
      inc ticks

    if not fired.finished:
      try:
        loop.unregister(writeFd)
      except Exception:
        discard

    discard posix.close(fds[0])
    discard posix.close(fds[1])

    doAssert regFut.finished, "blocking registration did not complete"
    doAssert not regFut.hasError(), "blocking registration failed"
    doAssert fired.finished,
      "deferred registerWrite missed pre-existing writability (iter " & $iter & ")"
    doAssert fired.read() == 0, "write registration survived handoff"
    inc iter
  echo "PASS: MT deferred registerWrite handles pre-existing writability"

block testDeferredReplacement:
  # Queue both registrations and the optional removal before polling. A
  # byte is already waiting when the owner processes the first request.
  var oldCalls, newCalls: int
  proc exercise(writing, remove, burst: bool) =
    var ends: array[2, cint]
    doAssert posix.pipe(ends) == 0
    var c = 'r'
    doAssert posix.write(ends[1], addr c, 1) == 1
    let fd = SocketHandle(ends[ord(writing)])
    oldCalls = 0
    newCalls = 0
    let posted = spawnBlocking(proc(): int {.gcsafe.} =
      {.cast(gcsafe).}:
        let ev = getEventLoop()
        doAssert ev.shouldProxyToReactor()
        # Transfer a fresh callback. No closure owned by the submitting
        # thread should be captured by a wait that outlives this job.
        proc create(target: SocketHandle): proc() {.closure.} =
          let owner = getEventLoop()
          result = proc() =
            inc newCalls
            owner.unregister(target)
        proc old() = inc oldCalls
        # Also put the replacement at the end of a full post batch.
        # The optional unregister is a separate command in the next one.
        if burst:
          for i in 1 .. 62:
            ev.postToEventLoop(proc() {.gcsafe.} = discard)
        if writing:
          ev.registerWrite(fd, old)
          ev.registerWrite(fd, create(fd))
        else:
          ev.registerRead(fd, old)
          ev.registerRead(fd, create(fd))
        if remove: ev.unregister(fd)
      return 1
    )
    let deadline = getMonoTime() + initDuration(seconds = 5)
    while not posted.finished:
      doAssert getMonoTime() < deadline
      os.sleep(1)
    doAssert posted.read() == 1
    # A producer finishing means the commands were posted. A bounded
    # poll may interleave I/O before the last command is applied. Test
    # that no retired callback can run *after* replacement or removal.
    loop.drainCrossThreadQueue()
    doAssert oldCalls == 0 and newCalls == 0
    doAssert loop.userIoHandleCount == ord(not remove)
    for i in 0 ..< 4: discard loop.poll()
    doAssert oldCalls == 0 and newCalls == ord(not remove)
    doAssert loop.userIoHandleCount == 0
    for value in ends: doAssert posix.close(value) == 0

  for burst in [false, true]:
    for writing in [false, true]:
      for remove in [false, true]: exercise(writing, remove, burst)
  echo "PASS: Deferred replacement and removal retire the old socket wait"

block testDeferredCallbackOwnership:
  # A fresh closure allocated on a blocking worker is retired on the
  # reactor. A temporary copy on the worker can register that closure in
  # the wrong ORC cycle table, crashing during its final release.
  var timedOut = false
  let watchdog = loop.registerTimer(5000, proc() = timedOut = true)
  defer: watchdog.cancel()
  for useTimer in [false, true]:
    for i in 1 .. 32:
      let fired = newCpsFuture[int]()
      fired.pinFutureRuntime()
      let posted = spawnBlocking(proc(): int {.gcsafe.} =
        {.cast(gcsafe).}:
          let ev = getEventLoop()
          let payload = @[i, i + 1]
          if useTimer:
            discard ev.registerTimer(0, proc() = fired.complete(payload[1]))
          else:
            ev.scheduleCallback(proc() = fired.complete(payload[1]))
        return 1
      )
      while not posted.finished or not fired.finished:
        loop.tick()
        doAssert not timedOut, "deferred callback did not run"
      doAssert posted.read() == 1
      doAssert fired.read() == i + 1
  echo "PASS: MT deferred ready and timer callbacks transfer ownership"

loop.shutdownMtRuntime()

echo ""
echo "All MT I/O tests passed!"

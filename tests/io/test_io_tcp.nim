## Tests for CPS I/O TCP (client + server)

import cps/runtime
import cps/transform
import cps/eventloop
import cps/io/streams
import cps/io/tcp
from cps/private/socket_stream import nil
import cps/io/buffered
when defined(posix):
  from std/posix import TLinger, SO_LINGER, setsockopt, ECONNRESET
  from std/os import osErrorMsg, OSErrorCode
from std/os import sleep
import std/[nativesockets, monotimes, times]
when defined(linux):
  from std/posix import Sockaddr_in, getsockname, SockLen, fcntl, F_GETFL,
    O_NONBLOCK, getsockopt, TCP_NODELAY
else:
  from std/posix import Sockaddr_in, getsockname, SockLen

# Test 1: TCP echo server via loopback
block testTcpEcho:
  let listener = tcpListen("127.0.0.1", 0)  # OS-assigned port

  # Get the port the OS assigned
  var localAddr: Sockaddr_in
  var addrLen: SockLen = sizeof(localAddr).SockLen
  let rc = getsockname(listener.fd, cast[ptr SockAddr](addr localAddr), addr addrLen)
  assert rc == 0, "getsockname failed"
  let port = ntohs(localAddr.sin_port).int

  # Server: accept, read, echo back, close
  proc serverTask(l: TcpListener): CpsFuture[string] {.cps.} =
    let client = await l.accept()
    let data = await client.AsyncStream.read(1024)
    await client.AsyncStream.write(data)
    client.AsyncStream.close()
    return data

  # Client: connect, send, read reply
  proc clientTask(p: int): CpsFuture[string] {.cps.} =
    let conn = await tcpConnect("127.0.0.1", p)
    await conn.AsyncStream.write("hello tcp")
    let reply = await conn.AsyncStream.read(1024)
    conn.AsyncStream.close()
    return reply

  let sf = serverTask(listener)
  let cf = clientTask(port)
  let loop = getEventLoop()
  while not sf.finished or not cf.finished:
    # A failed dial cannot wake the outstanding accept.
    if cf.finished and cf.hasError: raise cf.getError()
    if sf.finished and sf.hasError: raise sf.getError()
    loop.tick()
    if not loop.hasWork:
      break

  let serverGot = sf.read()
  let clientGot = cf.read()
  assert serverGot == "hello tcp", "Server should have received 'hello tcp', got '" & serverGot & "'"
  assert clientGot == "hello tcp", "Client should have received echo, got '" & clientGot & "'"
  listener.close()
  echo "PASS: TCP echo server"

when defined(posix):
  block testBufferedTcpFailure:
    let listener = tcpListen("127.0.0.1", 0)
    let accepting = listener.accept()
    let client = runCps(tcpConnect("127.0.0.1", listener.localPort))
    let server = runCps(accepting)
    let br = newBufferedReader(client)
    let pending = br.readExact(68)
    doAssert not pending.finished
    let concurrent = newBufferedReader(client).fillBuffer()
    doAssert concurrent.finished and concurrent.getError().msg == "Read already pending"
    var linger = TLinger(l_onoff: 1, l_linger: 0)
    doAssert setsockopt(server.fd, SOL_SOCKET, SO_LINGER, addr linger, sizeof(linger).SockLen) == 0
    server.closeImmediately()
    while not pending.finished: getEventLoop().tick()
    doAssert pending.hasError and pending.getError().msg ==
      "Read failed: " & osErrorMsg(OSErrorCode(ECONNRESET))
    client.closeImmediately()
    let closed = br.fillBuffer()
    doAssert closed.finished and closed.getError() of ConnectionClosedError
    listener.close()
    echo "PASS: overlapping reads, TCP resets and local closure are distinguishable"

when defined(linux):
  block testDeferredAcceptOption:
    let listener = tcpListen("127.0.0.1", 0, deferAcceptSeconds = 1)
    var configured: cint
    var configuredLen = sizeof(configured).SockLen
    let rc = getsockopt(listener.fd, cint(toInt(IPPROTO_TCP)), 9.cint,
                        addr configured, addr configuredLen)
    assert rc == 0 and configured > 0,
      "TCP_DEFER_ACCEPT must be active when explicitly requested"
    listener.close()
    echo "PASS: TCP deferred accept option"

  block testAcceptedSocketIsNonBlocking:
    let listener = tcpListen("127.0.0.1", 0)
    let accepted = listener.accept()
    let connected = tcpConnect("127.0.0.1", listener.localPort())
    runCps(waitAll(accepted, connected))
    let serverSide = accepted.read()
    let clientSide = connected.read()
    let flags = fcntl(cint(int(serverSide.fd)), F_GETFL)
    assert flags >= 0 and (flags and O_NONBLOCK) != 0,
      "accept4 must set O_NONBLOCK on every accepted socket"
    serverSide.closeImmediately()
    clientSide.closeImmediately()
    listener.close()
    echo "PASS: accepted TCP socket is non-blocking"

  block testAcceptedSocketInheritsNoDelay:
    let listener = tcpListen("127.0.0.1", 0, noDelay = true)
    let accepted = listener.accept()
    let connected = tcpConnect("127.0.0.1", listener.localPort())
    runCps(waitAll(accepted, connected))
    let serverSide = accepted.read()
    let clientSide = connected.read()
    var configured: cint
    var configuredLen = sizeof(configured).SockLen
    let rc = getsockopt(serverSide.fd, cint(toInt(IPPROTO_TCP)), TCP_NODELAY,
                        addr configured, addr configuredLen)
    assert rc == 0 and configured == 1,
      "accepted sockets must inherit listener TCP_NODELAY"
    serverSide.closeImmediately()
    clientSide.closeImmediately()
    listener.close()
    echo "PASS: accepted TCP socket inherits TCP_NODELAY"

# Test 2: Multiple messages
block testTcpMultiMessage:
  let listener = tcpListen("127.0.0.1", 0)

  var localAddr: Sockaddr_in
  var addrLen: SockLen = sizeof(localAddr).SockLen
  discard getsockname(listener.fd, cast[ptr SockAddr](addr localAddr), addr addrLen)
  let port = ntohs(localAddr.sin_port).int

  proc serverTask(l: TcpListener): CpsFuture[seq[string]] {.cps.} =
    var messages: seq[string]
    let client = await l.accept()
    # Read 3 fixed-size messages
    for i in 0 ..< 3:
      let data = await client.AsyncStream.read(4)
      messages.add(data)
    await client.AsyncStream.write("done")
    client.AsyncStream.close()
    return messages

  proc clientTask(p: int): CpsVoidFuture {.cps.} =
    let conn = await tcpConnect("127.0.0.1", p)
    await conn.AsyncStream.write("msg1")
    await conn.AsyncStream.write("msg2")
    await conn.AsyncStream.write("msg3")
    let reply = await conn.AsyncStream.read(1024)
    assert reply == "done", "Expected 'done'"
    conn.AsyncStream.close()

  let sf = serverTask(listener)
  let cf = clientTask(port)
  let loop = getEventLoop()
  while not sf.finished or not cf.finished:
    loop.tick()
    if not loop.hasWork:
      break

  let serverMessages = sf.read()
  assert serverMessages.len == 3, "Expected 3 messages, got " & $serverMessages.len
  listener.close()
  echo "PASS: TCP multiple messages"

# Test 3: Connect error (connection refused)
block testConnectError:
  # Try to connect to a port that's definitely not listening
  let fut = tcpConnect("127.0.0.1", 1)  # Port 1 — should be refused
  let loop = getEventLoop()
  while not fut.finished:
    loop.tick()
    if not fut.finished and not loop.hasWork:
      break
  assert fut.hasError(), "Connection to port 1 should fail"
  echo "PASS: TCP connect error handling"

block testReusePortListeners:
  let first = tcpListen("127.0.0.1", 0, reusePort = true)
  let port = first.localPort()
  let second = tcpListen("127.0.0.1", port, reusePort = true)
  assert second.localPort() == port
  second.close()
  first.close()
  echo "PASS: TCP SO_REUSEPORT listener sharding"

# Test 5: A large concurrent backlog stays live, including multiple
# request/response rounds on every accepted stream.
block testConcurrentAcceptLiveness:
  const ClientCount = 96
  const Rounds = 3
  let listener = tcpListen("127.0.0.1", 0, backlog = ClientCount)
  let port = listener.localPort()

  proc serveClient(client: TcpStream): CpsVoidFuture {.cps.} =
    for _ in 0 ..< Rounds:
      let data = await client.AsyncStream.read(1)
      assert data == "x"
      await client.AsyncStream.write("y")
    client.closeImmediately()

  proc serveBatch(l: TcpListener): CpsVoidFuture {.cps.} =
    var clients: seq[CpsVoidFuture]
    for _ in 0 ..< ClientCount:
      let client = await l.accept()
      clients.add serveClient(client)
    await waitAll(clients)

  proc runClient(p: int): CpsVoidFuture {.cps.} =
    let client = await tcpConnect("127.0.0.1", p)
    for _ in 0 ..< Rounds:
      await client.AsyncStream.write("x")
      let data = await client.AsyncStream.read(1)
      assert data == "y"
    client.closeImmediately()

  let serverFut = serveBatch(listener)
  var clientFuts: seq[CpsVoidFuture]
  for _ in 0 ..< ClientCount:
    clientFuts.add runClient(port)
  let clientsDone = waitAll(clientFuts)
  let allDone = waitAll(serverFut, clientsDone)
  runCps(allDone)
  assert serverFut.finished and not serverFut.hasError()
  assert clientsDone.finished and not clientsDone.hasError()
  listener.close()
  echo "PASS: TCP concurrent accept liveness"

block testPersistentAcceptCallback:
  const ClientCount = 48
  let listener = tcpListen("127.0.0.1", 0, backlog = ClientCount)
  let port = listener.localPort()
  var accepted = 0
  var serverFutures: seq[CpsVoidFuture]

  proc serveOne(client: TcpStream): CpsVoidFuture {.cps.} =
    let value = await client.AsyncStream.read(1)
    await client.AsyncStream.write(value)
    client.closeImmediately()

  listener.acceptEach(proc(client: TcpStream) =
    inc accepted
    serverFutures.add serveOne(client)
  , maxBatch = 8)

  proc roundTrip(p: int): CpsVoidFuture {.cps.} =
    let client = await tcpConnect("127.0.0.1", p)
    await client.AsyncStream.write("z")
    let echoed = await client.AsyncStream.read(1)
    assert echoed == "z"
    client.closeImmediately()

  var clients: seq[CpsVoidFuture]
  for _ in 0 ..< ClientCount:
    clients.add roundTrip(port)
  runCps(waitAll(clients))
  assert accepted == ClientCount
  for fut in serverFutures:
    assert fut.finished and not fut.hasError()
  listener.close()
  echo "PASS: persistent TCP accept callback"

block testCancelledAcceptToPersistent:
  proc check() =
    let loop = getEventLoop()
    let listener = tcpListen("127.0.0.1", 0)
    defer: listener.close()
    let pending = listener.accept()
    let rt = loop.ownerRuntime
    let dispatcher = rt.callbackDispatcher
    var deferred: seq[proc() {.closure.}]
    proc enqueue(cb: sink proc() {.closure.}) {.gcsafe.} =
      {.cast(gcsafe).}: deferred.add move(cb)

    # Cancel now, but deliver the old waiter's cleanup only after its
    # replacement owns the listener.
    try:
      rt.callbackDispatcher = enqueue
      pending.cancel()
    finally:
      rt.callbackDispatcher = dispatcher
    doAssert pending.isCancelled and deferred.len > 0
    var accepted = 0
    listener.acceptEach(proc(peer: TcpStream) =
      inc accepted
      peer.closeImmediately()
    )
    let jobs = move(deferred)
    for job in jobs: job()
    doAssert loop.userIoHandleCount == 1
    let client = runCps(tcpConnectIp("127.0.0.1", listener.localPort))
    defer: client.closeImmediately()
    let deadline = getMonoTime() + initDuration(seconds = 2)
    while accepted == 0 and getMonoTime() < deadline:
      if not loop.poll(): sleep(1)
    doAssert accepted == 1

  let owner = newCurrentThreadRuntime()
  let previous = localFutureDefaultEnabled()
  withRuntime(owner.toHandle):
    for local in [false, true]:
      setLocalFutureDefault(local)
      check()
      doAssert getEventLoop().userIoHandleCount == 0
  setLocalFutureDefault(previous)
  echo "PASS: cancelled accept cleanup preserves a replacement acceptEach"

block testBusyAccept:
  # Fill the backlog before arming the listener. If one callback spends
  # its entire time slice, return to the timer before draining the batch.
  const Clients = 8
  let listener = tcpListen("127.0.0.1", 0, backlog = Clients)
  var peers: seq[TcpStream]
  for i in 0 ..< Clients:
    peers.add runCps(tcpConnect("127.0.0.1", listener.localPort))
  let loop = getEventLoop()
  var accepted, atTimer: int
  listener.acceptEach(proc(client: TcpStream) =
    inc accepted
    if accepted == 1:
      loop.registerTimer(0, proc() = atTimer = accepted)
      sleep(1)
    client.closeImmediately()
  , maxBatch = Clients)
  let deadline = getMonoTime() + initDuration(seconds = 3)
  while (accepted != Clients or atTimer == 0) and getMonoTime() < deadline:
    discard loop.poll()
  listener.close()
  for peer in peers: peer.closeImmediately()
  doAssert accepted == Clients and atTimer in 1 ..< Clients
  echo "PASS: A slow accept callback yields to timers with a full backlog"

block testTimedReadiness:
  let listener = tcpListen("127.0.0.1", 0)
  let accepting = listener.accept()
  let client = runCps(tcpConnect("127.0.0.1", listener.localPort))
  let server = runCps(accepting)
  let expired = server.waitReadable(30)
  doAssert server.waitReadable(1000).getError() of AsyncIoError
  doAssert server.AsyncStream.read(1).getError() of AsyncIoError
  runCps(expired)
  doAssert expired.hasError and expired.getError() of streams.TimeoutError
  let ready = server.waitReadable(1000)
  runCps(client.AsyncStream.write("after timeout"))
  runCps(ready)
  doAssert not ready.hasError
  doAssert runCps(server.AsyncStream.read(32)) == "after timeout"
  # A cancelled wait must not disarm its successor when its deadline arrives.
  let previous = server.waitReadable(15)
  previous.cancel()
  let next = server.waitReadable(1000)
  runCps(cpsSleep(30))
  doAssert not next.finished
  runCps(client.AsyncStream.write("again"))
  runCps(next)
  doAssert not next.hasError
  doAssert runCps(server.AsyncStream.read(32)) == "again"
  # A later request can specify a shorter interval than the previous one.
  let shorter = server.waitReadable(20)
  runCps(shorter)
  doAssert shorter.hasError and shorter.getError() of streams.TimeoutError
  let eof = server.waitReadable(1000)
  client.AsyncStream.close()
  runCps(eof)
  doAssert not eof.hasError
  doAssert runCps(server.AsyncStream.read(32)).len == 0
  server.AsyncStream.close()
  listener.close()
  doAssert server.waitReadable(50).hasError()
  echo "PASS: TCP readiness deadline, cancellation, rearm and EOF"

block testFrameReadiness:
  proc receiveTwice(peer: TcpStream, nextMs: int, armed: CpsVoidFuture):
      CpsFuture[string] {.cps.} =
    var ch: char
    await peer.waitReadableFrame(1000)
    doAssert peer.readIntoProc(peer, addr ch, 1) == 1 and ch == 'a'
    armed.complete()
    try:
      await peer.waitReadableFrame(nextMs)
      doAssert peer.readIntoProc(peer, addr ch, 1) == 1
      return $ch
    except streams.TimeoutError:
      await cpsYield()
      return "expired"
    except ConnectionClosedError:
      return "closed"

  let previous = localFutureDefaultEnabled()
  for local in [true, false]:
    setLocalFutureDefault(local)
    let listener = tcpListen("127.0.0.1", 0)
    for expected in ["b", "expired", "closed", "cancelled"]:
      let accepting = listener.accept()
      let client = runCps(tcpConnect("127.0.0.1", listener.localPort))
      let peer = runCps(accepting)
      let armed = newCpsVoidFuture()
      let ms = if expected == "expired": 10 else: 0
      let result = receiveTwice(peer, ms, armed)
      doAssert peer.waitReadable().getError() of AsyncIoError
      runCps(client.AsyncStream.write("a"))
      runCps(armed)
      doAssert not result.finished
      case expected
      of "b": runCps(client.AsyncStream.write("b"))
      of "closed": peer.closeImmediately()
      of "cancelled":
        result.cancel()
        peer.closeImmediately()
      else: discard
      if expected == "cancelled": doAssert result.isCancelled
      else: doAssert runCps(result) == expected
      peer.closeImmediately()
      client.closeImmediately()
    listener.close()
    discard getEventLoop().poll()
    doAssert getEventLoop().userIoHandleCount == 0
    doAssert getEventLoop().pendingTimerCount() == 0
  setLocalFutureDefault(previous)
  echo "PASS: frame waits rearm, expire and handle cancellation or close"

when not defined(cpsSharedFuturesOnly):
  block testPredicateDriver:
    # Old callbacks may keep a check and reuse the operation in a
    # second task. Cancellation and completion must remain independent.
    type Check = proc(): bool {.closure.}
    let listener = tcpListen("127.0.0.1", 0)
    let accepting = listener.accept()
    let client = runCps(tcpConnect("127.0.0.1", listener.localPort))
    let peer = runCps(accepting)
    var checks: seq[Check]
    var first = newCpsVoidFuture()
    proc consume(done: Check): bool =
      doAssert not done()
      var c: char
      doAssert peer.readIntoProc(peer, addr c, 1) == 1 and c == 'p'
      checks.add(done)
      if not first.finished:
        first.complete()
        return true
      false
    let op = peer.driveReadableFrame(1000, consume)
    proc receive(wait: typeof(op)): CpsVoidFuture {.cps.} =
      await wait
    let cancelled = receive(op)
    runCps(client.AsyncStream.write("p"))
    runCps(first)
    doAssert checks.len == 1 and not checks[0]()
    cancelled.cancel()
    doAssert cancelled.isCancelled and checks[0]()
    let complete = receive(op)
    runCps(client.AsyncStream.write("p"))
    runCps(complete)
    doAssert checks.len == 2 and checks[0]() and checks[1]()
    peer.closeImmediately()
    client.closeImmediately()
    listener.close()
    discard getEventLoop().poll()
    doAssert getEventLoop().userIoHandleCount == 0
    doAssert getEventLoop().pendingTimerCount() == 0

  block testReadDriver:
    type
      LoopAction = enum readThree, stopDriver, cancelInside, failInside, closeInside,
        clearHook, switchHook,
        nestedRead, nestedBytes, nestedWait, expireAfterRead, stopOutside, pollInside, pollSuccessor,
        cancelWithSuccessor, errorWithSuccessor, promoteRead, promoteCancel,
        expireDuringRead, expireWithSuccessor, expireDuringDrain, drainWithSuccessor
      Trial = ref object
        input: string
        op: CpsVoidFuture
        after: CpsFuture[char]
        bytes: CpsFuture[string]
        ready: CpsVoidFuture
        steps: int
        first, cancelled: CpsVoidFuture
        resumes: int
        reason: string
        restarted: MonoTime
        captured: FrameSignal

    proc readLast(peer: TcpStream): CpsFuture[char] {.cps.} =
      await peer.waitReadableFrame(1000)
      var ch: char
      doAssert peer.readIntoProc(peer, addr ch, 1) == 1
      return ch

    proc install(peer: TcpStream, what: LoopAction, trial: Trial): SignalReadDriver =
      result = proc(signal: FrameSignal): bool =
        doAssert not signal.stopped
        if trial.steps == 0: trial.captured = signal
        doAssert not trial.captured.stopped
        inc trial.steps
        var ch: char
        doAssert peer.readIntoProc(peer, addr ch, 1) == 1
        trial.input.add ch
        if not trial.first.finished: trial.first.complete()
        case what
        of readThree: return trial.steps < 3
        of promoteRead, promoteCancel:
          if trial.steps == 1:
            trial.op.ensureShared()
            doAssert trial.op.isSharedSafe and not signal.stopped
          if trial.steps == 2 and what == promoteCancel:
            trial.op.cancel()
            doAssert signal.stopped
            trial.cancelled.complete()
          return trial.steps < 3
        of stopDriver: return false
        of cancelInside:
          trial.op.cancel()
          doAssert signal.stopped
        of failInside: raise newException(AsyncIoError, "drive failed")
        of closeInside: peer.closeImmediately()
        of clearHook: peer.waitReadableProc = nil
        of switchHook:
          peer.waitReadableProc = proc(s: AsyncStream): CpsVoidFuture =
            doAssert false, "a switched stream must leave the parked driver"
            completedVoidFuture()
        of pollInside:
          # Re-enter the reactor while there are still unread bytes.
          # This drive must not be visible until it explicitly rearms.
          let step = trial.steps
          discard getEventLoop().poll()
          doAssert trial.steps == step
          return trial.steps < 3
        of nestedBytes: trial.bytes = peer.AsyncStream.read(1)
        of nestedWait: trial.ready = peer.waitReadable(1000)
        of nestedRead, pollSuccessor, cancelWithSuccessor, errorWithSuccessor:
          trial.after = readLast(peer)
          if what == pollSuccessor:
            doAssert runCps(trial.after) == 'b'
            doAssert not signal.stopped
          elif what == cancelWithSuccessor:
            trial.op.cancel()
            doAssert signal.stopped
          elif what == errorWithSuccessor:
            raise newException(AsyncIoError, "drive failed")
        of expireDuringRead, expireWithSuccessor:
          # Deliver the old alarm while the frame is serving this read.
          # The successor, if present, now owns its own independent wait.
          if what == expireWithSuccessor: trial.after = readLast(peer)
          runCps(cpsSleep(60))
          doAssert not signal.stopped and not trial.op.finished
          if trial.after != nil: doAssert not trial.after.finished
          trial.restarted = getMonoTime()
        of expireDuringDrain, drainWithSuccessor:
          # Drain timers without entering another socket poll. The old
          # alarm cannot disarm a replacement, and an uninterrupted read
          # must still get its next deadline when the driver returns.
          let loop = getEventLoop()
          if what == drainWithSuccessor:
            loop.registerTimer(0, proc() = trial.after = readLast(peer))
          sleep(60)
          loop.shutdownGracefully(200)
          doAssert not signal.stopped and not trial.op.finished
          if what == drainWithSuccessor:
            doAssert trial.after != nil and not trial.after.finished
          else:
            doAssert loop.pendingTimerCount() == 0
          trial.restarted = getMonoTime()
        of expireAfterRead, stopOutside: discard
        true

    proc checked(drive: SignalReadDriver): socket_stream.ScopedReadDriver =
      template step(input, interrupted: untyped): bool =
        block:
          doAssert not interrupted()
          let wantsMore = drive(input)
          doAssert interrupted() == input.stopped
          wantsMore
      socket_stream.scopedReadDriver(step)

    proc noDriver(peer: TcpStream, scoped: bool): CpsFuture[char] {.cps.} =
      if scoped:
        await socket_stream.socketReadableScoped(peer, 1000, default(socket_stream.ScopedReadDriver))
      else:
        await peer.driveReadableSignal(1000, nil)
      var ch: char
      doAssert peer.readIntoProc(peer, addr ch, 1) == 1
      return ch

    proc readMany(peer: TcpStream, what: LoopAction, trial: Trial,
                  scoped: bool): CpsVoidFuture {.cps.} =
      let drive = install(peer, what, trial)
      try:
        let short = what in {expireAfterRead, expireDuringRead, expireWithSuccessor,
                             expireDuringDrain, drainWithSuccessor}
        if scoped:
          await socket_stream.socketReadableScoped(peer, if short: 30 else: 1000, checked(drive))
        else:
          await peer.driveReadableSignal(if short: 30 else: 1000, drive)
        trial.reason = "ready"
      except streams.TimeoutError:
        trial.reason = "timeout"
      except AsyncIoError as err:
        trial.reason = err.msg
      inc trial.resumes

    proc readValue(peer: TcpStream, consume: SignalReadDriver,
                   scoped: bool): CpsFuture[int] {.cps.} =
      if scoped:
        await socket_stream.socketReadableScoped(peer, 1000, checked(consume))
      else:
        await peer.driveReadableSignal(1000, consume)
      return 42

    let previous = localFutureDefaultEnabled()
    let listener = tcpListen("127.0.0.1", 0)
    for local in [false, true]:
      setLocalFutureDefault(local)
      for scoped in [false, true]:
        for cancel in [false, true]:
          let accepting = listener.accept()
          let client = runCps(tcpConnect("127.0.0.1", listener.localPort))
          let peer = runCps(accepting)
          var captured: FrameSignal
          var seen = 0
          let first = newCpsVoidFuture()
          proc consume(signal: FrameSignal): bool =
            doAssert not signal.stopped
            var ch: char
            doAssert peer.readIntoProc(peer, addr ch, 1) == 1 and ch == 'v'
            captured = signal
            inc seen
            if seen == 1: first.complete()
            seen < 2
          # Reuse a watch between nil, public and checked drivers.
          for emptyScoped in [scoped, not scoped]:
            let empty = noDriver(peer, emptyScoped)
            runCps(client.AsyncStream.write("e"))
            doAssert runCps(empty) == 'e'
          let value = readValue(peer, consume, scoped)
          runCps(client.AsyncStream.write("v"))
          runCps(first)
          doAssert not captured.stopped and not value.finished and seen == 1
          value.ensureShared()
          doAssert not captured.stopped
          if cancel:
            value.cancel()
            doAssert value.isCancelled and seen == 1
          else:
            runCps(client.AsyncStream.write("v"))
            doAssert runCps(value) == 42 and seen == 2
          doAssert captured.stopped
          reset(captured)
          peer.closeImmediately()
          client.closeImmediately()
        for what in LoopAction:
          let accepting = listener.accept()
          let client = runCps(tcpConnect("127.0.0.1", listener.localPort))
          let peer = runCps(accepting)
          let trial = Trial(first: newCpsVoidFuture(), cancelled: newCpsVoidFuture())
          let originalHook = peer.waitReadableProc
          trial.op = readMany(peer, what, trial, scoped)
          let input =
            if what in {readThree, pollInside, promoteRead}: "abc"
            elif what == promoteCancel: "ab"
            else: "a"
          runCps(client.AsyncStream.write(if what == pollSuccessor: "ab" else: input))
          runCps(trial.first)
          if what == expireDuringDrain and not trial.op.finished:
            doAssert getEventLoop().pendingTimerCount() > 0, "missing renewed deadline"
          if what == stopOutside:
            doAssert not trial.op.finished
            trial.op.cancel()
          if what == promoteCancel: runCps(trial.cancelled)
          if what in {cancelInside, stopOutside, cancelWithSuccessor, promoteCancel}:
            doAssert trial.op.isCancelled and trial.resumes == 0
          else:
            runCps(trial.op)
            doAssert trial.resumes == 1
            if what in {expireAfterRead, expireDuringRead, expireDuringDrain}:
              doAssert trial.reason == "timeout"
              if what in {expireDuringRead, expireDuringDrain}:
                doAssert (getMonoTime() - trial.restarted).inMilliseconds >= 30
            elif what in {failInside, errorWithSuccessor}: doAssert trial.reason == "drive failed"
            else: doAssert trial.reason == "ready"
          doAssert trial.captured.stopped
          doAssert trial.input == input and trial.steps == input.len, $what & " got " & trial.input
          if what in {nestedBytes, nestedWait}:
            # Releasing the driver's link must not lose a plain future.
            let refused = peer.waitReadable(1000)
            doAssert refused.finished and refused.getError() of AsyncIoError
            runCps(client.AsyncStream.write("p"))
            if what == nestedBytes:
              doAssert runCps(trial.bytes) == "p"
            else:
              runCps(trial.ready)
              var one: char
              doAssert peer.readIntoProc(peer, addr one, 1) == 1 and one == 'p'
          if what in {clearHook, switchHook}:
            doAssert peer.waitReadableProc != originalHook
            peer.waitReadableProc = originalHook
          if what != closeInside:
            if what in {nestedRead, cancelWithSuccessor, errorWithSuccessor,
                        expireWithSuccessor, drainWithSuccessor}:
              doAssert trial.after != nil and not trial.after.finished
            else:
              trial.after = readLast(peer)
            runCps(client.AsyncStream.write("d"))
            doAssert runCps(trial.after) == 'd'
          peer.closeImmediately()
          client.closeImmediately()
          trial.op = nil
          # The saved observer must still report the original task after
          # cancellation, close, failed rearm or a later reader on this fd.
          doAssert trial.captured.stopped
          reset(trial.captured)
          discard getEventLoop().poll()
          doAssert getEventLoop().pendingTimerCount() == 0
    setLocalFutureDefault(previous)
    listener.close()
    discard getEventLoop().poll()
    doAssert getEventLoop().userIoHandleCount == 0
    echo "PASS: read service retains its deadline and yields to cancellation and nested reads"

block testNestedFrameReader:
  # Resume a different reader inside the first callback. That reader
  # must keep its own new deadline and callback when the first unwinds.
  type Subsequent = ref object
    future: CpsFuture[string]

  proc second(peer: TcpStream, ms: int, inside: CpsVoidFuture): CpsFuture[string] {.cps.} =
    await peer.waitReadableFrame(1000)
    var c: char
    doAssert peer.readIntoProc(peer, addr c, 1) == 1 and c == 'b'
    inside.complete()
    try:
      await peer.waitReadableFrame(ms)
      doAssert peer.readIntoProc(peer, addr c, 1) == 1
      return $c
    except streams.TimeoutError:
      return "expired"
    except ConnectionClosedError:
      return "closed"

  proc first(peer: TcpStream, expected: string, next: Subsequent): CpsVoidFuture {.cps.} =
    await peer.waitReadableFrame(1000)
    var c: char
    doAssert peer.readIntoProc(peer, addr c, 1) == 1 and c == 'a'
    let inside = newCpsVoidFuture()
    let ms = if expected == "expired": 10 else: 1000
    next.future = second(peer, ms, inside)
    runCps(inside)
    if expected == "closed": peer.closeImmediately()

  let listener = tcpListen("127.0.0.1", 0)
  for expected in ["c", "expired", "closed"]:
    let accepting = listener.accept()
    let client = runCps(tcpConnect("127.0.0.1", listener.localPort))
    let peer = runCps(accepting)
    let next = Subsequent()
    let active = first(peer, expected, next)
    runCps(client.AsyncStream.write("ab"))
    runCps(active)
    if expected == "c": runCps(client.AsyncStream.write("c"))
    doAssert runCps(next.future) == expected
    peer.closeImmediately()
    client.closeImmediately()
  listener.close()
  discard getEventLoop().poll()
  doAssert getEventLoop().userIoHandleCount == 0
  doAssert getEventLoop().pendingTimerCount() == 0
  echo "PASS: nested TCP callbacks preserve the successor's read, timeout and close"


block testFrameWithdrawal:
  type Restart = ref object
    result: CpsFuture[char]
    runs: int

  proc byte(peer: TcpStream, ms: int): CpsFuture[char] {.cps.} =
    await peer.waitReadableFrame(ms)
    var c: char
    doAssert peer.readIntoProc(peer, addr c, 1) == 1
    return c

  proc untilCancelled(peer: TcpStream, ms: int, state: Restart): CpsVoidFuture {.cps.} =
    defer: inc state.runs
    await peer.waitReadableFrame(ms)
    doAssert false, "cancelled frame executed"

  proc replace(task: CpsVoidFuture, peer: TcpStream, state: Restart) =
    task.addCallback(proc() =
      state.result = byte(peer, 500)
    )

  proc afterRead(peer: TcpStream, gate: CpsVoidFuture): CpsVoidFuture {.cps.} =
    await peer.waitReadableFrame(500)
    var c: char
    doAssert peer.readIntoProc(peer, addr c, 1) == 1 and c == 'g'
    await gate

  proc switch(first, second: TcpStream, ms: int,
              entered: CpsVoidFuture): CpsVoidFuture {.cps.} =
    await first.waitReadableFrame(500)
    var c: char
    doAssert first.readIntoProc(first, addr c, 1) == 1 and c == 'a'
    entered.complete()
    await second.waitReadableFrame(ms)
    doAssert false, "cancelled second wait resumed"

  proc cancelCustom(peer: TcpStream): CpsVoidFuture {.cps.} =
    await peer.waitReadableFrame()
    doAssert false, "cancelled frame executed"

  when compileOption("gc", "atomicArc") and compileOption("threads"):
    proc onThread(task: pointer) {.thread.} =
      {.cast(gcsafe).}:
        let active {.cursor.} = cast[CpsFuture[char]](task)
        active.cancel()
        doAssert active.hasError and active.getError() of CancellationError

    proc withCleanup(peer: TcpStream, gate: CpsVoidFuture,
                     state: Restart): CpsFuture[char] {.cps.} =
      let owner = currentThreadIdentity()
      defer:
        doAssert currentThreadIdentity() == owner
        inc state.runs
      if gate != nil: await gate
      await peer.waitReadableFrame()
      doAssert false, "cancelled frame executed"
      return 'x'

    proc delayedCancel(task: pointer) {.thread.} =
      sleep(15)
      onThread(task)

    proc cancelRemote(task: CpsFuture[char]) =
      task.ensureShared()
      var worker: Thread[pointer]
      createThread(worker, onThread, cast[pointer](task))
      joinThread(worker)
      doAssert task.isCancelled and task.hasError
      let failure = task.getError()
      doAssert failure of CancellationError
      try:
        discard task.read()
        doAssert false
      except CatchableError as err:
        doAssert err == failure

  proc check(local: bool, ms: int) =
    let loop = getEventLoop()
    let listener = tcpListen("127.0.0.1", 0)
    let accepting = listener.accept()
    let client = runCps(tcpConnectIp("127.0.0.1", listener.localPort))
    let peer = runCps(accepting)
    let previous = localFutureDefaultEnabled()
    setLocalFutureDefault(local)
    defer:
      setLocalFutureDefault(previous)
      client.closeImmediately()
      peer.closeImmediately()
      listener.close()
      discard loop.poll()

    for reentrant in [false, true]:
      for promote in [false, true]:
        let state = Restart()
        let task = untilCancelled(peer, ms, state)
        doAssert not task.finished
        if promote: task.ensureShared()
        if reentrant: replace(task, peer, state)
        task.cancel()
        task.cancel()
        doAssert task.isCancelled and state.runs == 1
        if not reentrant:
          doAssert loop.userIoHandleCount == 0
          discard loop.poll()
          doAssert loop.pendingTimerCount == 0
          state.result = byte(peer, 500)
        doAssert state.result != nil and not state.result.finished
        runCps(client.AsyncStream.write("r"))
        doAssert runCps(state.result) == 'r' and state.runs == 1

    when compileOption("gc", "atomicArc") and compileOption("threads"):
      for earlier in [false, true]:
        let state = Restart()
        let gate = if earlier: newCpsVoidFuture() else: nil
        let waiting = withCleanup(peer, gate, state)
        if earlier: gate.complete()
        doAssert state.runs == 0 and not waiting.finished
        cancelRemote(waiting)
        doAssert state.runs == 0
        discard loop.poll()
        doAssert state.runs == 1 and loop.userIoHandleCount == 0

      # A queued cleanup must wake an owner blocked on an idle socket.
      # Use a watchdog to bound the test if that wake ever goes missing.
      var expired = false
      let limit = loop.registerTimer(1000, proc() = expired = true)
      let active = byte(peer, ms)
      active.ensureShared()
      var other: Thread[pointer]
      createThread(other, delayedCancel, cast[pointer](active))
      try:
        discard runCps(active)
        doAssert false
      except CancellationError:
        discard
      joinThread(other)
      limit.cancel()
      discard loop.poll()
      doAssert not expired and active.isCancelled
      doAssert loop.userIoHandleCount == 0 and loop.pendingTimerCount == 0

      for replaceFirst in [false, true]:
        let task = byte(peer, ms)
        cancelRemote(task)
        if not replaceFirst:
          discard loop.poll()
          doAssert loop.userIoHandleCount == 0 and loop.pendingTimerCount == 0
        let replacement = byte(peer, 500)
        discard loop.poll()
        doAssert not replacement.finished
        runCps(client.AsyncStream.write("t"))
        doAssert runCps(replacement) == 't' and task.isCancelled

    # An observer installed for an earlier wait must leave a successor's
    # registration and any independently shared future untouched.
    let gate = newCpsVoidFuture()
    let old = afterRead(peer, gate)
    runCps(client.AsyncStream.write("g"))
    let deadline = getMonoTime() + initDuration(milliseconds = 500)
    while loop.userIoHandleCount > 0 and getMonoTime() < deadline:
      discard loop.poll()
    doAssert loop.userIoHandleCount == 0 and not old.finished
    let next = byte(peer, 500)
    old.cancel()
    doAssert not gate.finished and not next.finished
    gate.complete()
    runCps(client.AsyncStream.write("n"))
    doAssert runCps(next) == 'n' and old.isCancelled

    # First's resume can arm a different socket with the same task's
    # cancellation observer. Leaving the first callback must preserve it.
    let secondAccept = listener.accept()
    let sender = runCps(tcpConnectIp("127.0.0.1", listener.localPort))
    let second = runCps(secondAccept)
    let entered = newCpsVoidFuture()
    let switching = switch(peer, second, ms, entered)
    runCps(client.AsyncStream.write("a"))
    runCps(entered)
    doAssert not switching.finished and loop.userIoHandleCount == 1
    let independent = byte(peer, 500)
    switching.cancel()
    discard loop.poll()
    doAssert switching.isCancelled and loop.userIoHandleCount == 1
    let replacement = byte(second, 500)
    doAssert not replacement.finished and not independent.finished
    runCps(client.AsyncStream.write("i"))
    runCps(sender.AsyncStream.write("s"))
    doAssert runCps(independent) == 'i' and runCps(replacement) == 's'
    second.closeImmediately()
    sender.closeImmediately()

    let builtin = peer.waitReadableProc
    let custom = newCpsVoidFuture()
    peer.waitReadableProc = proc(s: AsyncStream): CpsVoidFuture = custom
    let hooked = cancelCustom(peer)
    hooked.cancel()
    doAssert hooked.isCancelled and not custom.finished
    custom.complete()
    peer.waitReadableProc = builtin

  for local in [false, true]:
    for ms in [0, 5000]: check(local, ms)
  doAssert getEventLoop().userIoHandleCount == 0
  doAssert getEventLoop().pendingTimerCount == 0
  echo "PASS: cancelled reads release their own interest and permit immediate reuse"

when not defined(cpsSharedFuturesOnly):
  block testLateDriverDispatch:
    # A legacy dispatcher can appear after registration but before
    # delivery. Neither the driver nor the next step may run early.
    var scheduled: Continuation
    proc enqueue(c: sink Continuation) {.nimcall, gcsafe.} =
      {.cast(gcsafe).}:
        doAssert scheduled == nil
        scheduled = move(c)
    proc receive(s: TcpStream, input: SignalReadDriver): CpsFuture[char] {.cps.} =
      await s.driveReadableSignal(1000, input)
      var b: char
      doAssert s.readIntoProc(s, addr b, 1) == 1
      return b
    proc never(signal: FrameSignal): bool =
      doAssert false, "driver bypassed the newly installed dispatcher"
    let previous = mtDispatcher
    let localBefore = localFutureDefaultEnabled()
    let loop = getEventLoop()
    let listener = tcpListen("127.0.0.1", 0)
    try:
      for local in [false, true]:
        setLocalFutureDefault(local)
        for cancel in [false, true]:
          let accepting = listener.accept()
          let client = runCps(tcpConnect("127.0.0.1", listener.localPort))
          let peer = runCps(accepting)
          runCps(client.AsyncStream.write("x"))
          let waiting = receive(peer, never)
          mtDispatcher = enqueue
          let deadline = getMonoTime() + initDuration(milliseconds = 500)
          while scheduled == nil and getMonoTime() < deadline:
            if not loop.poll(): sleep(1)
          mtDispatcher = previous
          doAssert scheduled != nil and not waiting.finished
          if cancel: waiting.cancel()
          discard runUntilSuspend(move(scheduled))
          if cancel:
            doAssert waiting.isCancelled
            var b: char
            doAssert peer.readIntoProc(peer, addr b, 1) == 1 and b == 'x'
          else:
            doAssert waiting.finished and waiting.read() == 'x'
          peer.closeImmediately()
          client.closeImmediately()
          discard loop.poll()
          doAssert loop.pendingTimerCount() == 0
    finally:
      scheduled = nil
      mtDispatcher = previous
      setLocalFutureDefault(localBefore)
      listener.close()
    doAssert loop.userIoHandleCount() == 0

block testFrameDispatch:
  proc check(early, failWait, cancelFirst: bool) =
    let listener = tcpListen("127.0.0.1", 0)
    let accepting = listener.accept()
    let client = runCps(tcpConnect("127.0.0.1", listener.localPort))
    let peer = runCps(accepting)
    let loop = getEventLoop()
    let rt = loop.ownerRuntime
    let dispatcher = rt.callbackDispatcher
    var deferred: seq[proc() {.closure.}]
    let delivered = new int

    proc enqueue(cb: sink proc() {.closure.}) {.gcsafe.} =
      {.cast(gcsafe).}: deferred.add move(cb)

    proc readOnce(socket: TcpStream, count: ref int): CpsFuture[string] {.cps.} =
      try:
        await socket.waitReadableFrame(1000)
        var ch: char
        doAssert socket.readIntoProc(socket, addr ch, 1) == 1
        inc count[]
        return $ch
      except ConnectionClosedError:
        inc count[]
        return "closed"

    if not failWait: runCps(client.AsyncStream.write("m"))
    try:
      if early: rt.callbackDispatcher = enqueue
      let task = readOnce(peer, delivered)
      doAssert not task.finished
      if not early: rt.callbackDispatcher = enqueue
      if failWait: peer.closeImmediately()
      # Socket delivery may take longer than a few nonblocking polls.
      let deadline = getMonoTime() + initDuration(milliseconds = 500)
      while deferred.len == 0 and getMonoTime() < deadline:
        if not loop.poll(): sleep(1)
      doAssert deferred.len > 0 and not task.finished and delivered[] == 0
      if cancelFirst: task.cancel()
      rt.callbackDispatcher = dispatcher
      let jobs = move(deferred)
      for job in jobs: job()
      if cancelFirst:
        doAssert task.isCancelled and delivered[] == 0
      else:
        doAssert delivered[] == 1 and task.finished
        doAssert task.read() == (if failWait: "closed" else: "m")
    finally:
      rt.callbackDispatcher = dispatcher
      peer.closeImmediately()
      client.closeImmediately()
      listener.close()
      discard loop.poll()
    doAssert loop.userIoHandleCount == 0 and loop.pendingTimerCount() == 0

  proc lateTimeout(cancelFirst: bool) =
    let listener = tcpListen("127.0.0.1", 0)
    let accepting = listener.accept()
    let client = runCps(tcpConnectIp("127.0.0.1", listener.localPort))
    let peer = runCps(accepting)
    let loop = getEventLoop()
    let rt = loop.ownerRuntime
    let dispatcher = rt.callbackDispatcher
    var deferred: seq[proc() {.closure.}]
    defer:
      rt.callbackDispatcher = dispatcher
      peer.closeImmediately()
      client.closeImmediately()
      listener.close()
      discard loop.poll()

    proc enqueue(cb: sink proc() {.closure.}) {.gcsafe.} =
      {.cast(gcsafe).}: deferred.add move(cb)

    proc readOnce(socket: TcpStream, ms: int): CpsFuture[char] {.cps.} =
      await socket.waitReadableFrame(ms)
      var ch: char
      doAssert socket.readIntoProc(socket, addr ch, 1) == 1
      return ch

    let task = readOnce(peer, 2)
    rt.callbackDispatcher = enqueue
    let deadline = getMonoTime() + initDuration(milliseconds = 500)
    while deferred.len == 0 and getMonoTime() < deadline:
      if not loop.poll(): sleep(1)
    doAssert deferred.len > 0 and not task.finished
    rt.callbackDispatcher = dispatcher
    # The timeout released interest. A second reader can start while
    # delivery of that timeout is still queued.
    let next = readOnce(peer, 500)
    doAssert not next.finished and loop.userIoHandleCount == 1
    if cancelFirst: task.cancel()
    let jobs = move(deferred)
    for job in jobs: job()
    doAssert task.finished and not next.finished
    if cancelFirst: doAssert task.isCancelled
    else: doAssert task.getError() of streams.TimeoutError
    runCps(client.AsyncStream.write("b"))
    doAssert runCps(next) == 'b'

  let owner = newCurrentThreadRuntime()
  let previous = localFutureDefaultEnabled()
  withRuntime(owner.toHandle):
    for local in [false, true]:
      setLocalFutureDefault(local)
      for cancel in [false, true]:
        lateTimeout(cancel)
        doAssert getEventLoop().userIoHandleCount == 0
        doAssert getEventLoop().pendingTimerCount() == 0
      for early in [true, false]:
        for close in [true, false]:
          for cancel in [false, true]:
            check(early, close, cancel)
  setLocalFutureDefault(previous)
  echo "PASS: current-thread reads honor dispatch before and after registration"


block testReadinessHookAndClose:
  let listener = tcpListen("127.0.0.1", 0)
  let accepting = listener.accept()
  let client = runCps(tcpConnect("127.0.0.1", listener.localPort))
  let server = runCps(accepting)
  # A buffered socket may change read hooks between any two fills.
  let br = newBufferedReader(server, 4)
  let originalRead = server.readIntoProc
  doAssert br.pollFillBuffer() == bfpWouldBlock
  var calls = 0
  server.readIntoProc = proc(s: AsyncStream, dst: pointer, size: int): int =
    doAssert s == server and size == 4
    inc calls
    cast[ptr char](dst)[] = 'v'
    1
  doAssert br.pollFillBuffer() == bfpData and calls == 1
  doAssert br.available == 1 and br.bufferData()[0] == 'v'
  br.consumeBuffered(1)
  server.readIntoProc = nil
  doAssert br.pollFillBuffer() == bfpUnsupported
  server.readIntoProc = originalRead
  doAssert br.pollFillBuffer() == bfpWouldBlock and calls == 1

  let builtin = server.waitReadableProc
  server.waitReadableProc = proc(s: AsyncStream): CpsVoidFuture =
    completedVoidFuture()
  let custom = server.waitReadable(50)
  doAssert custom.finished and not custom.hasError
  server.waitReadableProc = builtin
  let blocked = server.waitReadable(1000)
  doAssert not blocked.finished
  server.closeImmediately()
  doAssert blocked.finished and blocked.getError() of ConnectionClosedError
  client.AsyncStream.close()
  listener.close()
  doAssert getEventLoop().userIoHandleCount == 0
  echo "PASS: TCP readiness honors custom hooks and fails on close"

block testBorrowedWriteSlot:
  let stream = TcpStream()
  let header = "meta"
  let body = "bytes"
  let pending = newCpsVoidFuture()
  var calls = 0
  stream.writevBorrowedProc = proc(s: AsyncStream, first: pointer, n: int,
                                   second: pointer, m: int): CpsVoidFuture =
    inc calls
    doAssert n == header.len and m == body.len
    doAssert equalMem(first, unsafeAddr header[0], n)
    doAssert equalMem(second, unsafeAddr body[0], m)
    pending
  var slot: CpsVoidFuture
  stream.startWritevBorrowed(header, unsafeAddr body[0], body.len, slot)
  doAssert calls == 1 and slot == pending and not slot.finished
  try:
    stream.startWritevBorrowed(header, unsafeAddr body[0], body.len, slot)
    doAssert false, "active slot replaced"
  except ValueError:
    doAssert calls == 1 and slot == pending
  pending.complete()
  slot.read()
  slot = nil
  stream.closed = true
  stream.startWritevBorrowed(header, unsafeAddr body[0], body.len, slot)
  doAssert calls == 1 and slot.finished and slot.getError() of AsyncIoError
  echo "PASS: borrowed writes honor overrides and retain the current operation"

when defined(nimAllocStats) and defined(posix):
  when not defined(cpsSharedFuturesOnly) and
      (defined(linux) or defined(macosx)):
    block testReadDriverCost:
      # Count complete parked turns, excluding the initial arm and resume.
      # Exercise both task kinds so the typed observer cannot allocate on
      # each check while the void observer remains allocation free.
      proc waitVoid(peer: TcpStream, ms: int, step: SignalReadDriver): CpsVoidFuture {.cps.} =
        await peer.driveReadableSignal(ms, step)
      proc waitValue(peer: TcpStream, ms: int, step: SignalReadDriver): CpsFuture[int] {.cps.} =
        await peer.driveReadableSignal(ms, step)
        return 73

      proc measure(peer, client: TcpStream, ms: int, value: bool) =
        var count = 0
        var before: AllocStats
        proc step(signal: FrameSignal): bool =
          if count == 16: before = getAllocStats()
          elif count == 80:
            let cost = getAllocStats() - before
            doAssert cost == default(AllocStats), "64 parked reads allocated " & $cost
          doAssert not signal.stopped
          var ch: char
          doAssert peer.readIntoProc(peer, addr ch, 1) == 1
          doAssert ch == chr(count)
          inc count
          count < 81
        var bytes = newString(81)
        for i in 0 ..< bytes.len: bytes[i] = chr(i)
        runCps(client.AsyncStream.write(bytes))
        if value: doAssert runCps(waitValue(peer, ms, step)) == 73
        else: runCps(waitVoid(peer, ms, step))
        doAssert count == 81
        discard getEventLoop().poll()
        doAssert getEventLoop().pendingTimerCount() == 0

      let listener = tcpListen("127.0.0.1", 0)
      let accepted = listener.accept()
      let client = runCps(tcpConnect("127.0.0.1", listener.localPort))
      let peer = runCps(accepted)
      let previous = localFutureDefaultEnabled()
      try:
        for local in [false, true]:
          setLocalFutureDefault(local)
          for ms in [0, 1000]:
            for value in [false, true]: measure(peer, client, ms, value)
      finally:
        setLocalFutureDefault(previous)
        peer.closeImmediately()
        client.closeImmediately()
        listener.close()
      doAssert getEventLoop().userIoHandleCount() == 0

    block testReadRearmCost:
      # Count only the interval between a warmed registration and the
      # last delivery. Each read consumes exactly one readiness callback.
      proc consume(peer: TcpStream, ms: int): CpsVoidFuture {.cps.} =
        var before: AllocStats
        var i = 0
        while i < 80:
          if i == 16: before = getAllocStats()
          await peer.waitReadableFrame(ms)
          var c: char
          doAssert peer.readIntoProc(peer, addr c, 1) == 1 and c == 'q'
          inc i
        let cost = getAllocStats() - before
        doAssert cost == default(AllocStats), "read rearm allocated " & $cost

      let listener = tcpListen("127.0.0.1", 0)
      let waiting = listener.accept()
      let client = runCps(tcpConnect("127.0.0.1", listener.localPort))
      let peer = runCps(waiting)
      let previous = localFutureDefaultEnabled()
      setLocalFutureDefault(false)
      for ms in [0, 1000]:
        var bytes = newString(80)
        for c in bytes.mitems: c = 'q'
        runCps(client.AsyncStream.write(bytes))
        runCps(consume(peer, ms))
      setLocalFutureDefault(previous)
      peer.closeImmediately()
      client.closeImmediately()
      listener.close()
      discard getEventLoop().poll()
      doAssert getEventLoop().pendingTimerCount() == 0
      echo "PASS: current-thread frame waits rearm without allocations"


  block testImmediateWriteAllocations:
    # Exercise all write entry points. A writable socket needs neither a closure
    # nor a copy of the input to prepare for possible backpressure.
    let listener = tcpListen("127.0.0.1", 0)
    let accepted = listener.accept()
    let client = runCps(tcpConnect("127.0.0.1", listener.localPort))
    let peer = runCps(accepted)
    let stream = client.AsyncStream
    let a = "first"
    let b = "last"
    stream.write("!").read()
    let before = getAllocStats()
    stream.write(a).read()
    stream.writeBorrowed(unsafeAddr b[0], b.len).read()
    stream.writevBorrowed(unsafeAddr a[0], a.len, unsafeAddr b[0], b.len).read()
    doAssert client.pollWritevBorrowed(a, unsafeAddr b[0], b.len) == nil
    var pending: CpsVoidFuture
    client.startWritevBorrowed(a, unsafeAddr b[0], b.len, pending)
    doAssert pending == nil
    client.startWritevBorrowed(b, nil, 0, pending)
    doAssert pending == nil
    let cost = getAllocStats() - before
    doAssert cost == default(AllocStats), "synchronous writes allocated " & $cost
    let buf = newBufferedReader(peer.AsyncStream)
    let expected = "!firstlastfirstlastfirstlastfirstlastlast"
    doAssert runCps(buf.readExact(expected.len)) == expected
    client.closeImmediately()
    peer.closeImmediately()
    listener.close()
    echo "PASS: Immediate owned and borrowed socket writes allocate nothing"

echo "All TCP tests passed!"

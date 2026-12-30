## Keep a test-only duplicate of the socket description. After both workers
## have detached, the duplicate lets us distinguish graceful shutdown and
## drain from an immediate close without relying on TCP reset timing.
import cps/io/tcp
when declared(newLeaseTcpGroup):
  import std/[atomics, monotimes, nativesockets, os, times]
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, dup, close, read,
    write, fcntl, F_GETFD, errno, EAGAIN, EWOULDBLOCK
  import cps/[mt, transform]
  import cps/io/[streams, timeouts]
  from cps/private/idle_slots import retire, ownerUnregistered, RetireDisposition
  from cps/private/socket_stream import closeSocketIo

  type Scenario = enum
    peerGraceful, peerImmediate, ownerGraceful, ownerImmediate,
    detachLastGraceful, detachLastImmediate
  const
    DetachLast = {detachLastGraceful, detachLastImmediate}
    OwnerFirst = {ownerGraceful, ownerImmediate} + DetachLast
    Graceful = {peerGraceful, ownerGraceful, detachLastGraceful}
  import ./lease_policy
  var group = testLeaseGroup(2, slotsPerWorker = 1)
  var worker {.threadvar.}: IdleTcpWorker
  var pairs: array[Scenario, array[2, cint]]
  var witness: array[Scenario, cint]
  var offered, acquired, proceed, returned, stopped: Atomic[int]

  template until(condition: untyped) =
    block:
      let limit = getMonoTime() + initDuration(seconds = 10)
      while not (condition):
        doAssert getMonoTime() < limit, astToStr(condition)
        sleep(1)

  proc watch() =
    worker.watchReadyTcp(testLeaseBudget(1), proc(): bool = false,
      proc(client: TcpStream) = doAssert(false, "unexpected automatic claim"))

  proc setup(id: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      worker = group.openIdleTcpWorker(id)
      if id == 0: watch()

  proc finish() =
    worker.close()
    worker = nil
    discard getEventLoop().poll()
    doAssert getEventLoop().userIoHandleCount() == 0
    discard stopped.fetchAdd(1, moRelease)

  proc park(client: TcpStream): CpsVoidFuture {.cps.} =
    await client.waitAtMessageBoundary()

  proc claim(): TcpStream =
    let limit = getMonoTime() + initDuration(seconds = 5)
    while true:
      result = worker.takeIdleTcp()
      if result != nil: return
      doAssert getMonoTime() < limit, "peer missed an offered socket"
      sleep(1)

  proc helper() =
    for mode in Scenario:
      let n = mode.ord + 1
      until offered.load(moAcquire) == n
      if mode == peerGraceful:
        # A manual probe must leave the ready socket untouched until
        # this worker is able to receive cancellation wakes.
        doAssert worker.takeIdleTcp() == nil
        watch()
      let view = claim()
      doAssert view.isLeased() and view.fd.cint == pairs[mode][0]
      var byte: char
      doAssert view.readIntoProc(view, addr byte, 1) == 1 and byte == 'a'
      let sent = view.write("r")
      doAssert sent.finished and not sent.hasError
      acquired.store(n, moRelease)
      until proceed.load(moAcquire) == n
      doAssert view.leaseStopped() == (mode in OwnerFirst)
      # For an owner-initiated close, try the opposite mode on the peer.
      # The first synchronized close request must win.
      if mode in {peerGraceful, ownerImmediate, detachLastImmediate}: view.close()
      else: view.closeImmediately()
      doAssert view.closed and not view.isLeased()
      returned.store(n, moRelease)
    finish()

  proc verify(mode: Scenario) =
    let remote = pairs[mode][1]
    let copy = witness[mode]
    var byte: char
    doAssert posix.fcntl(pairs[mode][0], posix.F_GETFD) < 0
    doAssert posix.read(remote, addr byte, 1) == 1 and byte == 'r'
    if mode in Graceful:
      doAssert posix.read(remote, addr byte, 1) == 0
      doAssert posix.read(copy, addr byte, 1) == -1
      doAssert errno == EAGAIN or errno == EWOULDBLOCK
    else:
      doAssert posix.read(remote, addr byte, 1) == -1
      doAssert errno == EAGAIN or errno == EWOULDBLOCK
      doAssert posix.read(copy, addr byte, 1) == 1 and byte == 'b'

  proc owner() =
    for mode in Scenario:
      let n = mode.ord + 1
      let client = newTcpStream(SocketHandle(pairs[mode][0]))
      doAssert worker.enrollIdleTcp(client)
      let task = park(client)
      var data = ['a', 'b']
      doAssert posix.write(pairs[mode][1], addr data[0], 2) == 2
      offered.store(n, moRelease)
      until acquired.load(moAcquire) == n
      if mode == ownerGraceful: client.close()
      if mode == ownerImmediate: client.closeImmediately()
      if mode in DetachLast:
        # Split the actual retirement operations at the synchronization
        # point to force the helper to finish during primary deregistration.
        client.closed = true
        let action = client.idleTicket.retire(mode in Graceful)
        doAssert action == RetireDisposition.deferredLeaseRetire
      if mode in OwnerFirst:
        doAssert client.closed and posix.fcntl(pairs[mode][0], posix.F_GETFD) >= 0
      proceed.store(n, moRelease)
      until returned.load(moAcquire) == n
      if mode == peerGraceful:
        # The retirement wake normally uses closeImmediately.
        doAssert worker.takeIdleTcp(false) == nil
      elif mode == peerImmediate:
        # A stale primary read or timer normally uses close.
        client.close()
      elif mode in DetachLast:
        doAssert posix.fcntl(pairs[mode][0], posix.F_GETFD) >= 0
        client.closeSocketIo()
        client.idleTicket.ownerUnregistered()
        client.fd = osInvalidSocket
      doAssert client.closed, $mode
      if not task.finished:
        # A close from inside a pinned callback can queue frame delivery
        # on the owning scheduler. Drive that queue as well as the selector.
        try: runCps(withTimeout(task, 3000))
        except ConnectionClosedError: discard
      doAssert task.finished and task.getError() of ConnectionClosedError, $mode
      verify(mode)
    finish()

  for mode in Scenario:
    doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pairs[mode]) == 0
    for fd in pairs[mode]: setBlocking(SocketHandle(fd), false)
    witness[mode] = posix.dup(pairs[mode][0])
    doAssert witness[mode] >= 0
  let rt = newMultiThreadRuntime(numWorkers = 2)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.startMtIoShards(setup)
  doAssert rt.pinnedCallbackDispatcher(1, helper)
  doAssert rt.pinnedCallbackDispatcher(0, owner)
  until stopped.load(moAcquire) == 2
  rt.shutdownMtRuntime()
  for mode in Scenario:
    discard posix.close(pairs[mode][1])
    discard posix.close(witness[mode])
  echo "PASS: lease close preserves the first close mode and unwatched helpers cannot borrow"
else:
  echo "SKIP: Linux lease backend required"

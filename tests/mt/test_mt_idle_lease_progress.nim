## An observed wait is not a permanent permission to borrow the stream.
## The first message reaches its owner, the second is served despite
## unrelated progress, and a single further packet must wake a parked
## helper without a timer or another packet. Resume the owner mid-lease.
import cps/io/tcp
when declared(newProgressTcpGroup):
  import std/[atomics, monotimes, nativesockets, os, times]
  from std/importutils import privateAccess
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, read, close, TPollfd, Tnfds, poll, POLLIN
  import cps/[mt, transform]
  import cps/io/[streams, timeouts]
  import cps/private/lease_progress
  from cps/private/idle_slots {.all.} as slots import withLane, retirementFd, drainRetirements
  from cps/private/idle_wait import waitForPeer
  import cps/private/lease_retry
  from cps/private/platform import createWakePipe, closePipeFd

  const Faults = (defined(gcc) or defined(clang)) and not defined(cpp)
  when Faults:
    from std/posix import ENOSPC, EINTR
    {.compile: "idle_lease_hint_faults.c".}
    {.passL: "-Wl,--wrap=epoll_ctl".}
    proc fault(fd, error: cint) {.importc: "fail_lease_hint".}
    proc attempts(): cint {.importc: "lease_hint_attempts".}

  proc checkRetry() =
    # Replay the early and late release orderings from LeaseProgress.
    # Two distinct helpers can be waiting on a single lane.
    var pending: LaneRetries
    pending.initRetries(3)
    defer: pending.freeRetries()
    let (reader, writer) = createWakePipe()
    defer:
      closePipeFd(reader)
      closePipeFd(writer)
    var probe = TPollfd(fd: reader.cint, events: POLLIN)
    for i in 1 .. 2:
      pending.slots[i].signal = writer
      pending.slots[i].queue = 7
    let a = addr pending.slots[1]
    let b = addr pending.slots[2]
    doAssert pending.subscribe(1)
    pending.afterRelease()
    pending.waitForRelease(1)
    doAssert a.input() == 7 and posix.poll(addr probe, Tnfds(1), 0) == 0
    for i in 1 .. 2:
      doAssert pending.subscribe(i)
      pending.waitForRelease(i)
      doAssert not pending.subscribe(i)
    doAssert a.input() == -1 and b.input() == -1
    pending.afterRelease()
    pending.afterRelease()
    doAssert a.input() == 7 and b.input() == 7
    var bytes: array[8, byte]
    doAssert posix.read(reader.cint, addr bytes[0], bytes.len) == 2
    doAssert posix.poll(addr probe, Tnfds(1), 0) == 0

  proc checkCredit() =
    var p: ReactorProgress
    var a, b, fresh: SpareTurn
    template see(t: untyped, witnessed: bool): Admission =
      p.consider(t, witnessed, p.snapshot())
    # No published batch. A second observation must suffice.
    doAssert see(a, false) == preferOwner
    doAssert see(b, true) == confirmedWait
    p.debit(b, p.snapshot())
    doAssert b.stop
    # A healthy worker consuming its batch has first choice on new waits.
    for remaining in countdown(8, 1):
      (addr p).publish(1, remaining, true)
      doAssert see(fresh, false) == preferOwner
    doAssert see(fresh, true) == confirmedWait
    # Two distinct helpers see one stable four-entry batch. Their common
    # allowance leaves a place for its owner.
    a = SpareTurn()
    b = SpareTurn()
    (addr p).publish(2, 4, true)
    doAssert see(fresh, false) == preferOwner
    doAssert see(a, false) == excessWork
    p.debit(a, p.snapshot())
    doAssert not a.stop and p.stillExcess(a, p.snapshot())
    doAssert see(b, false) == excessWork
    p.debit(b, p.snapshot())
    doAssert not b.stop
    doAssert see(a, false) == excessWork
    p.debit(a, p.snapshot())
    doAssert a.stop and not p.stillExcess(b, p.snapshot())
    doAssert see(fresh, false) == preferOwner
    # Progress invalidates extra work even when the new batch is larger.
    (addr p).publish(3, 5, true)
    doAssert see(fresh, false) == preferOwner
    b = SpareTurn()
    doAssert see(b, false) == excessWork
    p.debit(b, p.snapshot())
    (addr p).publish(3, 4, true)
    doAssert not p.stillExcess(b, p.snapshot())
    (addr p).publish(4, 6, true)
    doAssert not p.stillExcess(b, p.snapshot())
    doAssert see(fresh, true) == confirmedWait

  var pair: array[2, cint]
  var group = newProgressTcpGroup(2, slotsPerWorker = 1)
  var worker {.threadvar.}: IdleTcpWorker
  privateAccess(typeof(worker[]))
  privateAccess(typeof(worker.endpoint[]))
  privateAccess(typeof(worker.endpoint.lane[]))
  var phase, stopped, automatic: Atomic[int]

  template until(condition: untyped) =
    block:
      let endAt = getMonoTime() + initDuration(seconds = 15)
      while not (condition):
        doAssert getMonoTime() < endAt, astToStr(condition)
        sleep(1)

  proc sendByte(value: char) =
    var b = value
    doAssert posix.write(pair[1], addr b, 1) == 1

  proc expect(s: TcpStream, value: char) =
    var b: char
    doAssert s.fd.cint == pair[0]
    doAssert s.readIntoProc(s, addr b, 1) == 1 and b == value

  proc park(s: TcpStream): CpsVoidFuture {.cps.} =
    await s.waitAtMessageBoundary()

  proc admit(): bool = currentWorkerId == 1 and phase.load(moAcquire) == 6

  proc handle(client: TcpStream) =
    doAssert admit() and client.isLeased() and not client.leaseStopped()
    doAssert automatic.fetchAdd(1, moAcquireRelease) == 0
    client.expect('c')
    phase.store(7, moRelease)
    until phase.load(moAcquire) == 8
    client.returnLease()
    phase.store(9, moRelease)

  proc setup(id: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      worker = group.openIdleTcpWorker(id)
      worker.watchReadyTcp(MaxIdleTcpBatch, admit, handle)

  proc owner() =
    let loop = getEventLoop()
    privateAccess(typeof(loop[]))
    let client = newTcpStream(SocketHandle(pair[0]))
    doAssert worker.enrollIdleTcp(client)
    let healthy = client.park()
    sendByte('0')
    phase.store(-2, moRelease)
    until phase.load(moAcquire) == -1
    runCps(withTimeout(healthy, 3000))
    client.expect('0')
    let initial = client.park()
    sendByte('a')
    phase.store(1, moRelease)
    until phase.load(moAcquire) == 2
    runCps(withTimeout(initial, 3000))
    client.expect('a')
    let current = client.park()
    sendByte('b')
    phase.store(3, moRelease)
    until phase.load(moAcquire) == 4
    # Publish activity on a different batch without reading this socket.
    # The helper's previous observation must survive this advisory change.
    loop.peerWait.progress.publish(loop.ioBatch + 1, 1, true)
    phase.store(5, moRelease)
    until phase.load(moAcquire) == 55
    # A peer must neither spin on the same queued input nor consume it
    # while we hold its lifetime lock. An unlock makes it discoverable.
    withLane worker.endpoint.lane:
      phase.store(56, moRelease)
      until phase.load(moAcquire) == 57
    until phase.load(moAcquire) == 7
    sendByte('d')
    for _ in 0 ..< 4: discard loop.poll()
    doAssert not current.finished and not client.closed
    phase.store(8, moRelease)
    until phase.load(moAcquire) == 9
    runCps(withTimeout(current, 3000))
    client.expect('d')
    doAssert not client.isLeased()
    client.closeImmediately()
    phase.store(10, moRelease)

  proc helper() =
    until phase.load(moAcquire) == -2
    doAssert worker.takeIdleTcp() == nil
    phase.store(-1, moRelease)
    until phase.load(moAcquire) == 1
    # Even a failed rearm leaves the original descriptor and primary
    # registration usable. The next publication must repair the hint.
    when Faults: fault(pair[0], ENOSPC)
    doAssert worker.takeIdleTcp() == nil
    when Faults:
      doAssert attempts() == 1
      doAssert worker.takeIdleTcp() == nil
    phase.store(2, moRelease)
    until phase.load(moAcquire) == 3
    # The first wait was withdrawn. Its old observation cannot authorize b.
    when Faults: fault(pair[0], EINTR)
    doAssert worker.takeIdleTcp() == nil
    when Faults: doAssert attempts() == 2
    phase.store(4, moRelease)
    until phase.load(moAcquire) == 5
    let b = worker.takeIdleTcp()
    doAssert b != nil and b.isLeased()
    b.expect('b')
    b.returnLease()
    sendByte('x')
    doAssert worker.takeIdleTcp() == nil
    let loop = getEventLoop()
    privateAccess(typeof(loop[]))
    let wait = loop.peerWait
    var local = TPollfd(fd: worker.endpoint.retirementFd().cint, events: POLLIN)
    doAssert posix.poll(addr local, Tnfds(1), 0) == 0
    phase.store(55, moRelease)
    until phase.load(moAcquire) == 56
    doAssert wait.waitForPeer(local.fd, 0) == 0
    doAssert worker.takeIdleTcp() == nil
    doAssert wait.retries[0].input() == -1
    for _ in 0 ..< 8:
      doAssert wait.waitForPeer(local.fd, 0) == -1
      doAssert worker.takeIdleTcp() == nil
    doAssert posix.poll(addr local, Tnfds(1), 0) == 0
    phase.store(57, moRelease)
    until posix.poll(addr local, Tnfds(1), 0) == 1
    doAssert wait.retries[0].input() >= 0
    worker.endpoint.drainRetirements()
    doAssert wait.waitForPeer(local.fd, 0) == 0
    let x = worker.takeIdleTcp()
    doAssert x != nil and x.isLeased()
    x.expect('x')
    x.returnLease()
    # A separate, lone readable socket must remain visible after
    # deferral even when no further packet, timer or signal arrives.
    sendByte('c')
    doAssert worker.takeIdleTcp() == nil
    doAssert posix.poll(addr local, Tnfds(1), 0) == 0
    phase.store(6, moRelease)

  proc finish() =
    worker.close()
    worker = nil
    discard stopped.fetchAdd(1, moRelease)

  checkRetry()
  checkCredit()
  doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
  for fd in pair: SocketHandle(fd).setBlocking(false)
  let rt = newMultiThreadRuntime(numWorkers = 2)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.startMtIoShards(setup)
  doAssert rt.pinnedCallbackDispatcher(0, owner)
  doAssert rt.pinnedCallbackDispatcher(1, helper)
  until phase.load(moAcquire) == 10
  doAssert automatic.load(moAcquire) == 1
  for i in 0 .. 1: doAssert rt.pinnedCallbackDispatcher(i, finish)
  until stopped.load(moAcquire) == 2
  rt.shutdownMtRuntime()
  discard posix.close(pair[1])
  echo "PASS: owner preference, fresh wait, unrelated progress, one packet, lock wake, shared credits and owner resumption"
else:
  echo "SKIP: Linux lease backend required"

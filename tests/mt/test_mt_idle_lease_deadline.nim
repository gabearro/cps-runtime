## A message claimed before its idle deadline can finish after that
## deadline. Returning a lease starts a fresh idle interval, even if the
## owner still has the previous alarm in its timer heap.
import cps/io/tcp
when declared(newLeaseTcpGroup):
  import std/[atomics, monotimes, nativesockets, os, times]
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, close
  import cps/[mt, transform]
  import cps/io/[streams, timeouts]

  const IdleMs = 600
  type Timing = enum returnEarly, holdThroughExpiry, detachBeforeAlarm
  var pairs: array[Timing, array[2, cint]]
  import ./lease_policy
  var group = testLeaseGroup(2, slotsPerWorker = 1)
  var worker {.threadvar.}: IdleTcpWorker
  var offered, held, releaseGate, returned, stopped: Atomic[int]
  var secondOffered, secondReturned: Atomic[bool]

  template until(condition: untyped) =
    block:
      let limit = getMonoTime() + initDuration(seconds = 10)
      while not (condition):
        doAssert getMonoTime() < limit, astToStr(condition)
        sleep(1)

  proc send(mode: Timing, value: char) =
    var b = value
    doAssert posix.write(pairs[mode][1], addr b, 1) == 1

  proc expect(s: TcpStream, value: char) =
    var b: char
    doAssert s.readIntoProc(s, addr b, 1) == 1 and b == value

  proc park(s: TcpStream): CpsVoidFuture {.cps.} =
    await s.waitAtMessageBoundary(IdleMs)

  proc setup(id: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      worker = group.openIdleTcpWorker(id)
      worker.watchReadyTcp(testLeaseBudget(1), proc(): bool = false,
        proc(client: TcpStream) = doAssert(false, "unexpected automatic claim"))

  proc finish() =
    worker.close()
    worker = nil
    discard getEventLoop().poll()
    doAssert getEventLoop().userIoHandleCount() == 0
    discard stopped.fetchAdd(1, moRelease)

  proc acquire(mode: Timing, value: char): TcpStream =
    let limit = getMonoTime() + initDuration(seconds = 3)
    while true:
      result = worker.takeIdleTcp()
      if result != nil: break
      doAssert getMonoTime() < limit, "peer missed live idle interval"
      sleep(1)
    doAssert result.fd.cint == pairs[mode][0] and result.isLeased()
    result.expect(value)

  proc peer() =
    for mode in Timing:
      let n = mode.ord + 1
      until offered.load(moAcquire) == n
      let first = acquire(mode, 'a')
      held.store(n, moRelease)
      until releaseGate.load(moAcquire) == n
      doAssert not first.leaseStopped()
      first.returnLease()
      returned.store(n, moRelease)
      if mode == returnEarly:
        until secondOffered.load(moAcquire)
        let second = acquire(mode, 'b')
        second.returnLease()
        secondReturned.store(true, moRelease)
    finish()

  proc owner() =
    for mode in Timing:
      let n = mode.ord + 1
      let client = newTcpStream(SocketHandle(pairs[mode][0]))
      doAssert worker.enrollIdleTcp(client)
      let task = park(client)
      let armed = getMonoTime()
      send(mode, 'a')
      offered.store(n, moRelease)
      until held.load(moAcquire) == n
      if mode == holdThroughExpiry:
        runCps(cpsSleep(IdleMs + 10))
      else:
        runCps(cpsSleep(IdleMs div 2))
      doAssert not task.finished and not client.closed
      let releaseAt = getMonoTime()
      releaseGate.store(n, moRelease)
      until returned.load(moAcquire) == n
      if mode == returnEarly:
        # Advance beyond the original deadline, still inside the renewed
        # interval. Both the old timer and the peer probe must honor it.
        runCps(cpsSleep(IdleMs div 2 + 10))
        doAssert (getMonoTime() - armed).inMilliseconds >= IdleMs
        doAssert not task.finished and not client.closed
        send(mode, 'b')
        secondOffered.store(true, moRelease)
        until secondReturned.load(moAcquire)
        send(mode, 'c')
        runCps(withTimeout(task, 3000))
        doAssert task.finished and not task.hasError
        client.expect('c')
      else:
        if mode == detachBeforeAlarm:
          # The old timer is still in the heap. Drop the ticket before
          # it fires. The owner's retained watch must know the new due time.
          worker.close()
          doAssert not task.finished and not client.closed
        # A consumed alarm or a detached watch must still expire on the
        # renewed deadline without another socket event.
        runCps(withTimeout(task, 3000))
        doAssert task.finished and task.getError() of streams.TimeoutError
        doAssert (getMonoTime() - releaseAt).inMilliseconds >= IdleMs
      client.closeImmediately()
    finish()

  for pair in pairs.mitems:
    doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
    for fd in pair: setBlocking(SocketHandle(fd), false)
  let rt = newMultiThreadRuntime(numWorkers = 2)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.startMtIoShards(setup)
  doAssert rt.pinnedCallbackDispatcher(1, peer)
  doAssert rt.pinnedCallbackDispatcher(0, owner)
  until stopped.load(moAcquire) == 2
  rt.shutdownMtRuntime()
  for pair in pairs: discard posix.close(pair[1])
  echo "PASS: active leases suspend idle expiry and return renews the read deadline"
else:
  echo "SKIP: Linux lease backend required"

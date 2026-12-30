## An auxiliary rearm can fail after the owner has consumed its primary
## read grant. The queued bytes must still reach the owner, and the next
## offer must restore peer service. Interrupting MOD instead must retry.
import cps/io/tcp
when declared(newLeaseTcpGroup) and (defined(gcc) or defined(clang)) and not defined(cpp):
  import std/[atomics, monotimes, nativesockets, os, times]
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, close,
    ENOSPC, EINTR
  import cps/[mt, transform]
  import cps/io/[streams, timeouts]

  {.compile: "idle_lease_hint_faults.c".}
  {.passL: "-Wl,--wrap=epoll_ctl".}
  proc fault(fd, error: cint) {.importc: "fail_lease_hint".}
  proc attempts(): cint {.importc: "lease_hint_attempts".}

  var pair: array[2, cint]
  import ./lease_policy
  var group = testLeaseGroup(2, slotsPerWorker = 1)
  var worker {.threadvar.}: IdleTcpWorker
  var offered, held, consumed, failed, renewed, returned: Atomic[bool]
  var stopped: Atomic[int]

  template until(condition: untyped) =
    block:
      let limit = getMonoTime() + initDuration(seconds = 10)
      while not (condition):
        doAssert getMonoTime() < limit, astToStr(condition)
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

  proc claim(): TcpStream =
    let limit = getMonoTime() + initDuration(seconds = 4)
    while true:
      result = worker.takeIdleTcp()
      if result != nil: return
      doAssert getMonoTime() < limit, "peer missed a renewed lease"
      sleep(1)

  proc setup(id: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      worker = group.openIdleTcpWorker(id)
      worker.watchReadyTcp(testLeaseBudget(1), proc(): bool = false,
        proc(s: TcpStream) = doAssert false)

  proc finish() =
    worker.close()
    worker = nil
    discard getEventLoop().poll()
    doAssert getEventLoop().userIoHandleCount() == 0
    discard stopped.fetchAdd(1, moRelease)

  proc peer() =
    until offered.load(moAcquire)
    let first = claim()
    first.expect('a')
    held.store(true, moRelease)
    until consumed.load(moAcquire)
    fault(pair[0], ENOSPC)
    first.returnLease()
    doAssert attempts() == 1
    for _ in 0 ..< 3: doAssert worker.takeIdleTcp() == nil
    failed.store(true, moRelease)

    until renewed.load(moAcquire)
    let second = claim()
    second.expect('c')
    sendByte('d')
    fault(pair[0], EINTR)
    second.returnLease()
    doAssert attempts() == 2
    let third = claim()
    third.expect('d')
    third.returnLease()
    returned.store(true, moRelease)
    finish()

  proc owner() =
    let s = newTcpStream(SocketHandle(pair[0]))
    doAssert worker.enrollIdleTcp(s)
    let first = park(s)
    sendByte('a')
    offered.store(true, moRelease)
    until held.load(moAcquire)
    sendByte('b')
    # The helper is stopped inside the lease. Drive the owner's pending
    # read now, so progress requires repair after the failed peer MOD.
    for _ in 0 ..< 4: discard getEventLoop().poll()
    doAssert not first.finished and not s.closed
    consumed.store(true, moRelease)
    until failed.load(moAcquire)
    runCps(withTimeout(first, 3000))
    doAssert first.finished and not first.hasError
    s.expect('b')
    let next = park(s)
    sendByte('c')
    renewed.store(true, moRelease)
    until returned.load(moAcquire)
    doAssert not next.finished
    sendByte('e')
    runCps(withTimeout(next, 3000))
    doAssert next.finished and not next.hasError
    s.expect('e')
    s.closeImmediately()
    finish()

  doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
  for fd in pair: setBlocking(SocketHandle(fd), false)
  let rt = newMultiThreadRuntime(numWorkers = 2)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.startMtIoShards(setup)
  doAssert rt.pinnedCallbackDispatcher(0, owner)
  doAssert rt.pinnedCallbackDispatcher(1, peer)
  until stopped.load(moAcquire) == 2
  rt.shutdownMtRuntime()
  discard posix.close(pair[1])
  echo "PASS: failed lease rearm recovered locally and interrupted rearm retried on the peer"
else:
  echo "SKIP: Linux epoll and linker wrapping required"

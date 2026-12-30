## Explicit barriers on two worker reactors make each claim, cancellation,
## close and return happen in order. Force reuse of both the descriptor and
## the single enrollment slot while original references are still live.
import cps/io/tcp
when declared(newLeaseTcpGroup):
  import std/[atomics, monotimes, nativesockets, os, times]
  from std/importutils import privateAccess
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, close,
    dup2, fcntl, F_GETFD, fstat, Stat
  import cps/[mt, transform]
  import cps/io/[streams, timeouts]
  from cps/eventloop {.all.} as implementation import fillReady
  from cps/private/socket_selector import fd

  type
    Scenario = enum
      cancelBefore, expireBefore, cancelDuring, closeDuring, abortDuring,
      closeFromPeer, stopDuring, stopAfterReturn
    Pair = array[2, cint]
  const
    NoLease = {cancelBefore, expireBefore}
    Revoked = {cancelDuring, closeDuring, abortDuring, stopDuring}
  var original, fresh: array[Scenario, Pair]
  import ./lease_policy
  var group = testLeaseGroup(2, slotsPerWorker = 1)
  var worker {.threadvar.}: IdleTcpWorker
  var offered, checked, proceed, returned, replaced, complete, stopped: Atomic[int]

  template until(condition: untyped) =
    block:
      let limit = getMonoTime() + initDuration(seconds = 10)
      while not (condition):
        doAssert getMonoTime() < limit, astToStr(condition)
        sleep(1)

  proc openPair(): Pair =
    doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, result) == 0
    for fd in result: setBlocking(SocketHandle(fd), false)

  proc identity(fd: cint): uint64 =
    var info: Stat
    doAssert posix.fstat(fd, info) == 0
    info.st_ino.uint64

  proc sendByte(fd: cint, value: char) =
    var byte = value
    doAssert posix.write(fd, addr byte, 1) == 1

  proc expect(s: TcpStream, value: char) =
    var byte: char
    doAssert s.readIntoProc(s, addr byte, 1) == 1 and byte == value

  proc park(s: TcpStream, timeout: int): CpsVoidFuture {.cps.} =
    await s.waitAtMessageBoundary(timeout)

  proc attach() =
    worker = group.openIdleTcpWorker(currentWorkerId)
    # Control exactly when a peer checks the single offered socket.
    worker.watchReadyTcp(testLeaseBudget(1), proc(): bool = false,
      proc(client: TcpStream) = doAssert(false, "unexpected automatic claim"))

  proc setup(id: int) {.gcsafe.} =
    {.cast(gcsafe).}: attach()

  proc claim(): TcpStream =
    let limit = getMonoTime() + initDuration(seconds = 5)
    while true:
      result = worker.takeIdleTcp()
      if result != nil: return
      doAssert getMonoTime() < limit, "readable lease never reached the peer"
      sleep(1)

  proc finish() =
    worker.close()
    worker = nil
    discard getEventLoop().poll()
    doAssert getEventLoop().userIoHandleCount() == 0
    discard stopped.fetchAdd(1, moRelease)

  proc checkBinding(view: TcpStream) =
    # A nested runtime can select another loop on the very same OS thread.
    # Completing a lease there would detach the wrong selector. Both forms
    # of close must leave the view usable on its issuing reactor.
    let original = getEventLoop()
    let replacement = newEventLoop()
    let shard = currentIoShardId
    let rt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
    bindCurrentEventLoop(rt, cast[pointer](replacement), shard)
    template rejected(action: untyped) =
      block:
        var refused = false
        try:
          action
        except ValueError:
          refused = true
        doAssert refused and view.isLeased() and not view.closed
    try:
      doAssert getEventLoop() == replacement and replacement.isCurrentThreadOwner()
      rejected(view.returnLease())
      rejected(view.close())
      rejected(view.closeImmediately())
      rejected(view.setLeaseCancellation(nil))
      rejected:
        discard view.leaseStopped()
      doAssert replacement.userIoHandleCount() == 0
    finally:
      bindCurrentEventLoop(rt, cast[pointer](original), shard)
    doAssert not view.leaseStopped()

  proc peer() =
    for mode in Scenario:
      let n = mode.ord + 1
      until offered.load(moAcquire) == n
      let fd = original[mode][0]
      let oldId = identity(fd)
      var borrowed: TcpStream
      if mode in NoLease:
        for i in 0 ..< 3: doAssert worker.takeIdleTcp() == nil
      else:
        borrowed = claim()
        doAssert borrowed.fd.cint == fd and borrowed.isLeased()
        doAssert not borrowed.leaseStopped() and not worker.enrollIdleTcp(borrowed)
        borrowed.expect('a')
        if mode == stopAfterReturn: checkBinding(borrowed)
      checked.store(n, moRelease)
      until proceed.load(moAcquire) == n
      if borrowed != nil:
        # Owner cancellation may already have completed its task. The peer
        # still has to surrender execution before its descriptor can close.
        doAssert identity(fd) == oldId
        doAssert borrowed.leaseStopped() == (mode in Revoked)
        if mode == closeFromPeer: borrowed.closeImmediately()
        else: borrowed.returnLease()
        doAssert borrowed.closed and not borrowed.isLeased()
      returned.store(n, moRelease)
      until replaced.load(moAcquire) == n
      let next = claim()
      let expected = if mode == stopAfterReturn: fresh[mode][0] else: fd
      doAssert next.fd.cint == expected and identity(expected) != oldId
      if borrowed != nil:
        # A returned view retained by application code cannot acquire the
        # replacement socket merely because the same helper won again.
        doAssert borrowed != next and borrowed.closed
        borrowed.closeImmediately()
        let stale = borrowed.write("!")
        doAssert stale.finished and stale.hasError
      doAssert not next.leaseStopped()
      next.expect('b')
      next.returnLease()
      complete.store(n, moRelease)
    finish()

  proc owner() =
    let loop = getEventLoop()
    privateAccess(typeof(loop[]))
    for mode in Scenario:
      let n = mode.ord + 1
      let originalFd = original[mode][0]
      let oldId = identity(originalFd)
      let s = newTcpStream(SocketHandle(originalFd))
      doAssert worker.enrollIdleTcp(s)
      let task = park(s, if mode == expireBefore: 1 else: 0)
      doAssert not task.finished
      if mode == cancelBefore: task.cancel()
      if mode == expireBefore:
        # No timer callback can run before the probe. The peer must check
        # the absolute deadline even if it still sees a pending task.
        let after = getMonoTime() + initDuration(milliseconds = 2)
        until getMonoTime() >= after
        doAssert not task.finished
      sendByte(original[mode][1], 'a')
      if mode == stopAfterReturn:
        # Capture a real token before the helper drains the data. Disable
        # sharing after its return but before dispatching that stale token.
        doAssert loop.pendingEvents == 0
        let count = loop.fillReady(0'i64, 32)
        var found = false
        for i in 0 ..< count:
          if loop.readyEvents[][i].fd == originalFd.int: found = true
        doAssert found
      offered.store(n, moRelease)
      until checked.load(moAcquire) == n
      case mode
      of cancelDuring: task.cancel()
      of closeDuring: s.close()
      of abortDuring: s.closeImmediately()
      of stopDuring:
        worker.close()
        attach()
        # Reattachment is allowed, but the live borrow still occupies the
        # single slot. The next enrollment succeeds only after release.
        let probe = openPair()
        let extra = newTcpStream(SocketHandle(probe[0]))
        doAssert not worker.enrollIdleTcp(extra)
        extra.closeImmediately()
        discard posix.close(probe[1])
      else: discard
      doAssert identity(originalFd) == oldId
      proceed.store(n, moRelease)
      until returned.load(moAcquire) == n
      if mode == stopAfterReturn: worker.close()
      for _ in 0 ..< 4: discard loop.poll()
      var freshFd = fresh[mode][0]
      if mode == stopAfterReturn:
        # A completed peer turn leaves the old socket local. Detaching must
        # let the new worker reuse the slot before that old socket closes.
        doAssert not task.finished and not s.closed
      else:
        if not task.finished: runCps(withTimeout(task, 3000))
        doAssert task.finished
        if mode in {cancelBefore, cancelDuring}: doAssert task.isCancelled
        elif mode == expireBefore: doAssert task.getError() of streams.TimeoutError
        else: doAssert task.getError() of ConnectionClosedError
        if mode in NoLease:
          s.expect('a')
          s.closeImmediately()
        doAssert s.closed and posix.fcntl(originalFd, posix.F_GETFD) < 0
        # Both sockets were opened before starting the runtime. Never
        # overwrite a live descriptor while forcing numeric reuse.
        doAssert posix.dup2(freshFd, originalFd) == originalFd
        discard posix.close(freshFd)
        freshFd = originalFd
      if mode == stopAfterReturn: attach()
      let replacement = newTcpStream(SocketHandle(freshFd))
      doAssert worker.enrollIdleTcp(replacement)
      let next = park(replacement, 0)
      s.closeImmediately()
      task.cancel()
      doAssert not next.finished and identity(freshFd) != oldId
      sendByte(fresh[mode][1], 'b')
      replaced.store(n, moRelease)
      until complete.load(moAcquire) == n
      for _ in 0 ..< 4: discard loop.poll()
      doAssert not next.finished and not replacement.closed
      sendByte(fresh[mode][1], 'c')
      runCps(withTimeout(next, 3000))
      doAssert next.finished and not next.hasError
      replacement.expect('c')
      replacement.closeImmediately()
    finish()

  for mode in Scenario:
    original[mode] = openPair()
    fresh[mode] = openPair()
  let rt = newMultiThreadRuntime(numWorkers = 2)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.startMtIoShards(setup)
  doAssert rt.pinnedCallbackDispatcher(1, peer)
  doAssert rt.pinnedCallbackDispatcher(0, owner)
  until stopped.load(moAcquire) == 2
  rt.shutdownMtRuntime()
  for mode in Scenario:
    discard posix.close(original[mode][1])
    discard posix.close(fresh[mode][1])
  echo "PASS: cancellation, timeout, both closes, worker reattachment and descriptor reuse"
else:
  echo "SKIP: Linux lease backend required"

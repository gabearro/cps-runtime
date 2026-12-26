## macOS can keep a close(2) blocked while waiting for a network filter.
## Hold the shared blocking pool so these checks need no slow OS calls.
when defined(macosx):
  include cps/io/nat
  import cps/mt/mtruntime
  import cps/io/timeouts
  from std/os import sleep
  from std/posix import nil

  proc isOpen(fd: cint): bool =
    posix.fcntl(fd, posix.F_GETFD) >= 0

  var entered, release, expired: Atomic[bool]

  proc gatewayProbe(): CpsFuture[cint] {.cps.} =
    # Keep creation, registration and shutdown on the same owning worker.
    let gate = NatManager(gatewayIp: "127.0.0.1", localIp: "127.0.0.1",
                          gatewayAddr: parseGatewayAddr("127.0.0.1"))
    let owner = getEventLoop()
    let count = owner.userIoHandleCount()
    gate.ensureNatSocket()
    let fd = cint(gate.sock.fd)
    doAssert owner.userIoHandleCount() == count + 1
    await gate.shutdown()
    doAssert gate.sock == nil and owner.userIoHandleCount() == count
    return fd

  proc testSocketRelease() =
    let loop = initMtRuntime(numWorkers = 1, numBlockingThreads = 1)
    var retained: seq[cint]
    try:
      discard spawnBlocking(proc() {.gcsafe.} =
        entered.store(true)
        for i in 0..<5000:
          if release.load(): return
          sleep(1)
        expired.store(true))
      for i in 0..<2000:
        if entered.load(): break
        sleep(1)
      doAssert entered.load()

      # Admission on the main reactor shares the same budget with the
      # network worker. A queued drain job is not itself a descriptor.
      doAssert loop.socketReleaseLoad() == (0, 0, 256)
      doAssert loop.tryAcquireSocketCredit(1, 1)
      doAssert not loop.tryAcquireSocketCredit(1, 1)
      doAssert loop.socketReleaseLoad() == (0, 1, 256)
      retained.add(runCps(withTimeout(gatewayProbe(), 1000)))
      loop.releaseSocketCredit()
      doAssert loop.socketReleaseLoad() == (1, 0, 256)
      doAssert not loop.tryAcquireSocketCredit(8, 1)
      doAssert not loop.tryAcquireSocketCredit(1, 8)
      doAssert loop.tryAcquireSocketCredit(2, 2)
      loop.releaseSocketCredit()
      doAssert retained[^1].isOpen
      doAssert loop.userIoHandleCount == 0
      echo "PASS: gateway shutdown removes the selector watch before the OS close"

      let listener = tcpListen("127.0.0.1", 0)
      let port = listener.localPort
      try:
        for mode in 0 .. 2:
          let ready = listener.accept()
          let dial = if mode == 0:
                       tcpConnectIp("127.0.0.1", port, AF_INET) do (fd: SocketHandle):
                         doAssert cint(fd).isOpen
                     else:
                       tcpConnect("127.0.0.1", port, deferRelease = true)
          let conn = runCps(withTimeout(dial, 1000))
          let other = runCps(withTimeout(ready, 1000))
          let fd = cint(conn.fd)
          doAssert conn.defersSocketRelease == (mode > 0)
          let pending = conn.AsyncStream.read(16)
          doAssert not pending.finished
          runCps(conn.AsyncStream.write("ok"))
          if mode == 1: conn.closeImmediately()
          else: conn.AsyncStream.close()
          conn.AsyncStream.close()
          doAssert pending.finished and pending.hasError
          doAssert fd.isOpen == (mode == 2)
          if mode == 2: retained.add(fd)
          doAssert runCps(withTimeout(other.AsyncStream.read(2), 1000)) == "ok"
          doAssert runCps(withTimeout(other.AsyncStream.read(1), 1000)).len == 0
          other.closeImmediately()
        echo "PASS: graceful close delivers data and EOF, ordinary and explicit closes remain synchronous"
      finally:
        listener.close()

      # Reuse the port after closing our own loopback listener. A bound
      # non-listening socket can silently drop SYNs on macOS instead.
      for cancelNow in [true, false]:
        var captured: cint = -1
        let refused = tcpConnectIp("127.0.0.1", port, deferRelease = true,
          configureSocket = proc(fd: SocketHandle) = captured = cint(fd))
        if cancelNow: refused.cancel()
        runCps(waitAllOrTimeout([refused], 2000))
        doAssert refused.finished and refused.hasError and captured.isOpen
        if cancelNow: doAssert refused.isCancelled()
        retained.add(captured)
      discard loop.poll()
      doAssert loop.userIoHandleCount == 0
      doAssert not expired.load()
      for fd in retained: doAssert fd.isOpen
      doAssert loop.socketReleaseLoad() == (retained.len, 0, 256)
    finally:
      release.store(true)
      loop.shutdownMtRuntime()
    for fd in retained: doAssert not fd.isOpen
    doAssert loop.socketReleaseLoad() == (0, 0, 0)
    doAssert not loop.tryAcquireSocketCredit(1, 1)
    echo "PASS: socket credits count actual descriptors, not scheduled drain jobs"
    echo "PASS: failed and cancelled connects release their watches and shutdown joins all closes"

  testSocketRelease()

## All I/O shards share the runtime’s socket credits.
## A held worker and a pipe keep the pending-close count deterministic.
when defined(macosx):
  import std/[monotimes, times]
  import cps/mt

  var busy, resume, holdExpired: Atomic[bool]
  var retired, winner: Atomic[int]

  proc holdWorker() {.gcsafe.} =
    busy.store(true)
    let deadline = getMonoTime() + initDuration(seconds = 8)
    while not resume.load():
      if getMonoTime() >= deadline:
        holdExpired.store(true)
        return
      sleep(1)

  proc claim(id: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      let loop = getEventLoop()
      doAssert currentIoShardId == id
      doAssert loop.tryAcquireSocketCredit(4, 4)

  proc retire(id: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      let loop = getEventLoop()
      doAssert not loop.tryAcquireSocketCredit(4, 4)
      if id == 0:
        doAssert loop.tryDeferSocketRelease(cint(retired.load()))
        loop.releaseSocketCredit()

  proc releaseOther(id: int) {.gcsafe.} =
    if id == 1:
      {.cast(gcsafe).}: getEventLoop().releaseSocketCredit()

  proc contend(id: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      let loop = getEventLoop()
      doAssert not loop.tryAcquireSocketCredit(4, 1)
      doAssert not loop.tryAcquireSocketCredit(1, 4)
      if loop.tryAcquireSocketCredit(4, 4):
        doAssert winner.exchange(id) == -1

  proc giveBack(id: int) {.gcsafe.} =
    if id == winner.load():
      {.cast(gcsafe).}: getEventLoop().releaseSocketCredit()

  proc testSharedCredits() =
    let loop = initMtRuntime(numWorkers = 2, numBlockingThreads = 1, maxBlockingQueue = 2)
    let rt = currentRuntime()
    var fds: array[2, cint]
    doAssert posix.pipe(fds) == 0
    retired.store(int(fds[0]))
    winner.store(-1)
    try:
      let held = spawnBlocking(holdWorker)
      let deadline = getMonoTime() + initDuration(seconds = 3)
      while not busy.load() and getMonoTime() < deadline: sleep(1)
      doAssert busy.load()
      # Each startMtIoShards call waits for both workers before returning.
      rt.startMtIoShards(claim)
      doAssert loop.socketReleaseLoad() == (0, 2, 2)
      rt.startMtIoShards(retire)
      doAssert loop.socketReleaseLoad() == (1, 1, 2)
      rt.startMtIoShards(releaseOther)
      doAssert loop.socketReleaseLoad() == (1, 0, 2)
      rt.startMtIoShards(contend)
      doAssert winner.load() in 0..1
      doAssert loop.socketReleaseLoad() == (1, 1, 2)
      rt.startMtIoShards(giveBack)
      doAssert loop.socketReleaseLoad() == (1, 0, 2)
      doAssert posix.fcntl(fds[0], posix.F_GETFD) >= 0
      resume.store(true)
      runCps(held)
      let drained = getMonoTime() + initDuration(seconds = 3)
      while loop.socketReleaseLoad().pending != 0 and getMonoTime() < drained: sleep(1)
      doAssert not holdExpired.load()
      doAssert posix.fcntl(fds[0], posix.F_GETFD) == -1
      doAssert loop.socketReleaseLoad() == (0, 0, 2)
      rt.startMtIoShards(claim)
      doAssert loop.socketReleaseLoad() == (0, 2, 2)
      rt.startMtIoShards(releaseOther)
      winner.store(0)
      rt.startMtIoShards(giveBack)
      doAssert loop.socketReleaseLoad() == (0, 0, 2)
    finally:
      resume.store(true)
      loop.shutdownMtRuntime()
      discard posix.close(fds[1])
    doAssert loop.socketReleaseLoad() == (0, 0, 0)
    doAssert not loop.tryAcquireSocketCredit(4, 4)
    echo "PASS: two reactor shards share socket capacity and reclaim credits after physical close"

  testSharedCredits()

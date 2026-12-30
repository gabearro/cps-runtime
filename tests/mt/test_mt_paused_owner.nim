## A blocked reactor worker cannot enter its own callbacks. Ready sockets on
## other owners must keep making progress, and every held socket must run when
## its owner resumes. This test uses a gate, not a wall-clock stall threshold.
import std/[atomics, monotimes, times, os]
import cps/mt
when defined(linux) or defined(macosx):
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, read, write, close

  const Connections = 32
  const ReadsPerSocket = 4
  type Pair = array[2, cint]
  var pairs: array[Connections, Pair]
  var registrations, paused, releaseOwner: Atomic[int]
  var completed: array[8, Atomic[int]]

  proc waitUntil(count: proc(): int, want: int) =
    let deadline = getMonoTime() + initDuration(seconds = 5)
    while count() != want and getMonoTime() < deadline:
      sleep(1)
    doAssert count() == want

  proc registerOne(loop: EventLoop, owner: int, fd: cint, remaining: int) =
    loop.registerRead(fd.int, proc() =
      doAssert currentWorkerId == owner
      var byte: char
      doAssert posix.read(fd, addr byte, 1) == 1 and byte == 'r'
      discard completed[owner].fetchAdd(1, moRelease)
      if remaining == 1:
        loop.unregister(fd.int)
      else:
        registerOne(loop, owner, fd, remaining - 1))

  proc registerWorker(rt: CpsRuntime, owner, workers: int) =
    doAssert rt.pinnedCallbackDispatcher(owner, proc() =
      doAssert currentWorkerId == owner
      let loop = getEventLoop()
      for i in 0 ..< Connections:
        if i mod workers == owner:
          registerOne(loop, owner, pairs[i][0], ReadsPerSocket)
          discard registrations.fetchAdd(1, moRelease))

  proc check(workers: int) =
    doAssert Connections mod workers == 0
    registrations.store(0, moRelaxed)
    paused.store(0, moRelaxed)
    releaseOwner.store(0, moRelaxed)
    for cell in completed.mitems: cell.store(0, moRelaxed)
    for pair in pairs.mitems:
      doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0

    let rt = newMultiThreadRuntime(numWorkers = workers)
    doAssert rt.ioShardCount == workers
    for worker in 0 ..< workers:
      registerWorker(rt, worker, workers)

    waitUntil(proc(): int = registrations.load(moAcquire), Connections)
    doAssert rt.pinnedCallbackDispatcher(0, proc() =
      paused.store(1, moRelease)
      while releaseOwner.load(moAcquire) == 0: sleep(1))
    waitUntil(proc(): int = paused.load(moAcquire), 1)

    for pair in pairs:
      var bytes: array[ReadsPerSocket, char]
      for byte in bytes.mitems: byte = 'r'
      doAssert posix.write(pair[1], addr bytes[0], ReadsPerSocket) == ReadsPerSocket
    let peerCount = proc(): int =
      for worker in 1 ..< workers:
        result += completed[worker].load(moAcquire)
    waitUntil(peerCount, (Connections - Connections div workers) * ReadsPerSocket)
    doAssert completed[0].load(moAcquire) == 0
    releaseOwner.store(1, moRelease)
    waitUntil(proc(): int = completed[0].load(moAcquire),
      Connections div workers * ReadsPerSocket)
    for worker in 0 ..< workers:
      doAssert completed[worker].load(moAcquire) ==
        Connections div workers * ReadsPerSocket
    rt.shutdownMtRuntime()
    for pair in pairs:
      for fd in pair: discard posix.close(fd)
    echo "PASS: paused owner isolates ", Connections div workers,
      " of ", Connections, " continuously ready sockets; peers serve the rest"

  check(4)
  check(8)

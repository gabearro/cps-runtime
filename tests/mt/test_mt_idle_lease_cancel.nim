## A foreign cancellation publishes the task's terminal state before the
## owner can run its cleanup. Helpers must stop active leases and decline
## new claims while the original reactor is still frozen.
import cps/io/tcp
when declared(newLeaseTcpGroup):
  import std/[atomics, monotimes, nativesockets, os, times]
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, close,
    fcntl, F_GETFD
  import cps/[mt, transform]
  import cps/io/streams

  const
    Workers = 3
    Before = 8
    Active = 8
    RaceStart = Before + Active
    Count = RaceStart + 32
  import ./lease_policy
  var group = testLeaseGroup(Workers, slotsPerWorker = Count)
  var pairs: array[Count, array[2, cint]]
  var outputs: array[Count, pointer]
  var claims: array[Count, Atomic[int]]
  var worker {.threadvar.}: IdleTcpWorker
  var clients {.threadvar.}: array[Count, TcpStream]
  var tasks {.threadvar.}: array[Count, CpsVoidFuture]
  var frozen, start, cancelled, resumeOwner: Atomic[bool]
  var ready, live, retired, stopped: Atomic[int]

  template until(condition: untyped) =
    block:
      let limit = getMonoTime() + initDuration(seconds = 15)
      while not (condition):
        doAssert getMonoTime() < limit, astToStr(condition)
        sleep(1)

  proc park(s: TcpStream): CpsVoidFuture {.cps.} =
    await s.waitAtMessageBoundary()
    doAssert false, "cancelled owner resumed"

  proc setup(id: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      worker = group.openIdleTcpWorker(id)
      worker.watchReadyTcp(testLeaseBudget(1), proc(): bool = false,
        proc(s: TcpStream) = doAssert(false, "unexpected automatic claim"))
      if id == 0:
        for i in 0 ..< Count:
          let s = newTcpStream(SocketHandle(pairs[i][0]))
          clients[i] = s
          doAssert worker.enrollIdleTcp(s)
          tasks[i] = park(s)
          doAssert tasks[i].isSharedSafe and not tasks[i].finished
          outputs[i] = cast[pointer](tasks[i])

  proc expect(s: TcpStream, i: int) =
    var b: char
    doAssert s.readIntoProc(s, addr b, 1) == 1 and b.ord == i

  proc finish() =
    worker.close()
    worker = nil
    reset(clients)
    reset(tasks)
    discard stopped.fetchAdd(1, moRelease)

  proc freeze() =
    frozen.store(true, moRelease)
    until resumeOwner.load(moAcquire)
    for _ in 0 ..< Count + 2:
      discard getEventLoop().poll()
      doAssert worker.takeIdleTcp(false) == nil
    for i in 0 ..< Count:
      doAssert tasks[i].isCancelled
      if claims[i].load(moAcquire) == 0:
        # A declined claim leaves every byte and the socket with the owner.
        clients[i].expect(i)
        clients[i].closeImmediately()
      else:
        doAssert clients[i].closed
      doAssert posix.fcntl(pairs[i][0], posix.F_GETFD) < 0
    finish()

  proc helper() =
    discard ready.fetchAdd(1, moRelease)
    until start.load(moAcquire)
    let limit = getMonoTime() + initDuration(seconds = 10)
    var turns = 0
    while turns < Count:
      doAssert getMonoTime() < limit
      if cancelled.load(moAcquire): inc turns
      let s = worker.takeIdleTcp()
      if s == nil:
        sleep(1)
        continue
      var index = -1
      for i in 0 ..< Count:
        if pairs[i][0] == s.fd.cint: index = i
      doAssert index >= Before and s.isLeased()
      doAssert claims[index].fetchAdd(1, moAcquireRelease) == 0
      clients[index] = s
      if index < RaceStart:
        doAssert not s.leaseStopped()
        s.expect(index)
        discard live.fetchAdd(1, moRelease)
    doAssert not resumeOwner.load(moAcquire)
    for s in clients:
      if s == nil: continue
      doAssert s.leaseStopped()
      s.returnLease()
      doAssert s.closed and not s.isLeased()
    discard retired.fetchAdd(1, moRelease)
    finish()

  proc send(i: int) =
    var byte = char(i)
    doAssert posix.write(pairs[i][1], addr byte, 1) == 1

  proc cancelFromController(i: int) =
    # Only the owner retains references. The controller borrows the already
    # promoted task until cancel returns, before releasing the owner barrier.
    let task {.cursor.} = cast[CpsVoidFuture](outputs[i])
    doAssert not task.finished
    task.cancel()
    doAssert task.isCancelled

  for pair in pairs.mitems:
    doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
    for fd in pair: setBlocking(SocketHandle(fd), false)
  let rt = newMultiThreadRuntime(numWorkers = Workers)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.startMtIoShards(setup)
  doAssert rt.pinnedCallbackDispatcher(0, freeze)
  until frozen.load(moAcquire)
  for id in 1 ..< Workers: doAssert rt.pinnedCallbackDispatcher(id, helper)
  until ready.load(moAcquire) == Workers - 1
  for i in 0 ..< Before: cancelFromController(i)
  for i in 0 ..< RaceStart: send(i)
  start.store(true, moRelease)
  until live.load(moAcquire) == Active
  for i in RaceStart ..< Count: send(i)
  # Claim and cancellation may win in either order for the last 32 sockets.
  for i in countdown(Count - 1, Before): cancelFromController(i)
  cancelled.store(true, moRelease)
  until retired.load(moAcquire) == Workers - 1
  doAssert live.load(moAcquire) == Active
  resumeOwner.store(true, moRelease)
  until stopped.load(moAcquire) == Workers
  rt.shutdownMtRuntime()
  for pair in pairs: discard posix.close(pair[1])
  echo "PASS: foreign cancellation before and during service, plus 32 competing claims"
else:
  echo "SKIP: Linux lease backend required"

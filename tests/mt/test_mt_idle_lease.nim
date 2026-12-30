## Two helpers repeatedly serve the same native sockets while the owner is
## stopped with a selected batch. Resume that batch with two live leases and
## a third socket whose input the peer already consumed.
import cps/io/tcp
when declared(newLeaseTcpGroup):
  import std/[atomics, monotimes, nativesockets, os, times]
  from std/importutils import privateAccess
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, close
  import cps/[mt, transform]
  import cps/io/streams
  from cps/eventloop {.all.} as implementation import fillReady
  from cps/private/socket_selector import fd

  const
    Workers = 3
    Held = Workers - 1
    Quiet = Held
    Count = Held + 1
    Rounds = 8
  var pairs: array[Count, array[2, cint]]
  import ./lease_policy
  var group = testLeaseGroup(Workers, slotsPerWorker = Count)
  var worker {.threadvar.}: IdleTcpWorker
  var clients {.threadvar.}: seq[TcpStream]
  var tasks {.threadvar.}: seq[CpsVoidFuture]
  var claims, ownerReads: array[Count, Atomic[int]]
  var ready, returned, heldCount, stopped: Atomic[int]
  var selected, resumeOwner, ownerChecked, releasePeers: Atomic[bool]

  template until(condition: untyped) =
    block:
      let deadline = getMonoTime() + initDuration(seconds = 15)
      while not (condition):
        doAssert getMonoTime() < deadline, astToStr(condition)
        sleep(1)

  proc sendByte(i, value: int) =
    var byte = char(value)
    doAssert posix.write(pairs[i][1], addr byte, 1) == 1

  proc receive(client: TcpStream): int =
    var byte: char
    doAssert client.readIntoProc(client, addr byte, 1) == 1
    byte.ord

  proc park(client: TcpStream, i: int): CpsVoidFuture {.cps.} =
    await client.waitAtMessageBoundary()
    doAssert currentWorkerId == 0 and ownerChecked.load(moAcquire)
    doAssert client.fd.cint == pairs[i][0] and not client.isLeased()
    doAssert client.receive() == 100 + i
    doAssert ownerReads[i].fetchAdd(1, moAcquireRelease) == 0

  proc available(): bool = not resumeOwner.load(moAcquire)

  proc take(client: TcpStream) =
    doAssert currentWorkerId in [1, 2]
    doAssert client.isLeased() and not client.leaseStopped()
    let value = client.receive()
    let i = value mod Count
    let round = value div Count
    doAssert client.fd.cint == pairs[i][0]
    doAssert round < Rounds and (i != Quiet or round == 0)
    doAssert claims[i].fetchAdd(1, moAcquireRelease) == round
    if round == Rounds - 1:
      # Each helper blocks after taking one socket. The other helper must
      # be able to claim another socket from the same lane independently.
      discard heldCount.fetchAdd(1, moRelease)
      until releasePeers.load(moAcquire)
      doAssert not client.leaseStopped()
    client.returnLease()
    discard returned.fetchAdd(1, moRelease)

  proc setup(id: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      worker = group.openIdleTcpWorker(id)
      worker.watchReadyTcp(testLeaseBudget(1), available, take)
      if id == 0:
        for i in 0 ..< Count:
          let client = newTcpStream(SocketHandle(pairs[i][0]))
          clients.add client
          doAssert worker.enrollIdleTcp(client)
          tasks.add park(client, i)

  proc waitForSelection() =
    discard ready.fetchAdd(1, moRelease)
    until selected.load(moAcquire)

  proc selectAndPause() =
    let loop = getEventLoop()
    privateAccess(typeof(loop[]))
    discard loop.poll()
    doAssert loop.pendingEvents == 0
    for i in 0 ..< Count: sendByte(i, i)
    let n = loop.fillReady(0'i64, 32)
    for i in 0 ..< Count:
      var found = false
      for j in 0 ..< n:
        if loop.readyEvents[][j].fd == pairs[i][0].int: found = true
      doAssert found
    selected.store(true, moRelease)
    until resumeOwner.load(moAcquire)
    # Force the old selected batch through the owner. The first two sockets
    # now have more input, but their peers have yet to return execution.
    # The last is quiet and its old token must not wake the parked task.
    for _ in 0 ..< Count + 4: discard loop.poll()
    doAssert loop.pendingEvents == 0
    for i in 0 ..< Count:
      doAssert not tasks[i].finished and not clients[i].closed
      doAssert ownerReads[i].load(moAcquire) == 0
      if i < Held:
        let rejected = clients[i].write("x")
        doAssert rejected.finished and rejected.hasError
    ownerChecked.store(true, moRelease)

  proc finish() =
    if currentWorkerId == 0:
      for i, task in tasks:
        doAssert task.finished and not task.hasError
        doAssert clients[i].fd.cint == pairs[i][0] and not clients[i].closed
    worker.close()
    worker.close()
    for client in clients: client.closeImmediately()
    reset(clients)
    reset(tasks)
    worker = nil
    discard stopped.fetchAdd(1, moRelease)

  for pair in pairs.mitems:
    doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
    for fd in pair: setBlocking(SocketHandle(fd), false)
  let rt = newMultiThreadRuntime(numWorkers = Workers)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.startMtIoShards(setup)
  for id in 1 ..< Workers:
    doAssert rt.pinnedCallbackDispatcher(id, waitForSelection)
  until ready.load(moAcquire) == Held
  doAssert rt.pinnedCallbackDispatcher(0, selectAndPause)
  until selected.load(moAcquire)
  until returned.load(moAcquire) == Count
  for round in 1 ..< Rounds:
    for i in 0 ..< Held: sendByte(i, round * Count + i)
    if round < Rounds - 1:
      until returned.load(moAcquire) == Count + round * Held
  until heldCount.load(moAcquire) == Held
  for i in 0 ..< Held: sendByte(i, 100 + i)
  resumeOwner.store(true, moRelease)
  until ownerChecked.load(moAcquire)
  sendByte(Quiet, 100 + Quiet)
  releasePeers.store(true, moRelease)
  until returned.load(moAcquire) == Held * Rounds + 1
  for i in 0 ..< Count:
    until ownerReads[i].load(moAcquire) == 1
    doAssert claims[i].load(moAcquire) == (if i == Quiet: 1 else: Rounds)
  for id in 0 ..< Workers: doAssert rt.pinnedCallbackDispatcher(id, finish)
  until stopped.load(moAcquire) == Workers
  rt.shutdownMtRuntime()
  for pair in pairs: discard posix.close(pair[1])
  echo "PASS: 17 leases on three original descriptors, stale batch and owner resumption"
else:
  echo "SKIP: Linux lease backend required"

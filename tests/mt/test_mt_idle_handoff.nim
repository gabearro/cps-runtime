## An interrupted owner cannot resume a frame. Its peers can still take
## ready sockets offered explicitly at a protocol boundary. No sleep in
## the owner is used to decide when the transfer test has succeeded.
when defined(linux) or defined(macosx):
  import std/[atomics, monotimes, nativesockets, os, times, strutils]
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, read, close
  import cps/[mt, transform]
  import cps/io/[tcp, streams]

  const
    Offered = 40                 # spans more than one bounded probe
    Ordinary = Offered
    Writing = Offered + 1
    LateWriter = Offered + 2
    Cancelled = Offered + 3
    Expired = Offered + 4
    Full = Offered + 5
    Count = Full + 1
    Workers = 3
  var pairs: array[Count, array[2, cint]]
  var group = newIdleTcpGroup(Workers, slotsPerWorker = Full, stallMs = 3)
  var worker {.threadvar.}: IdleTcpWorker
  var tasks {.threadvar.}: seq[CpsVoidFuture]
  var clients {.threadvar.}: seq[TcpStream]
  var blockedWrite, lateWrite {.threadvar.}: CpsVoidFuture
  var armed, paused, releaseGate, transferred, retired, local, done: Atomic[int]
  var entered, haveOne, finished: Atomic[int]
  var seen: array[Offered, Atomic[int]]

  template until(condition: untyped) =
    block:
      let limit = getMonoTime() + initDuration(seconds = 10)
      while not (condition):
        doAssert getMonoTime() < limit, astToStr(condition)
        sleep(1)

  proc receive(client: TcpStream): char =
    doAssert client.readIntoProc(client, addr result, 1) == 1

  proc park(client: TcpStream, i: int): CpsVoidFuture {.cps.} =
    discard armed.fetchAdd(1, moRelease)
    try:
      if i == Ordinary:
        await client.waitReadableFrame(5000)
      elif i == Expired:
        # The deadline precedes eligibility even if the timeout callback
        # is still queued on the paused owner.
        await client.waitAtMessageBoundary(1)
      else:
        await client.waitAtMessageBoundary(5000)
      doAssert currentWorkerId == 0
      doAssert i in [Ordinary, Writing, LateWriter, Full]
      doAssert client.receive().ord == i
      discard local.fetchAdd(1, moRelease)
    except ConnectionClosedError:
      doAssert currentWorkerId == 0 and i < Offered and client.closed
      discard retired.fetchAdd(1, moRelease)
    except TimeoutError:
      doAssert i == Expired

  proc setup(id: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      worker = group.openIdleTcpWorker(id)
      if id == 0:
        for i in 0 ..< Count:
          let client = newTcpStream(SocketHandle(pairs[i][0]))
          clients.add client
          doAssert worker.enrollIdleTcp(client) == (i != Full)
          if i == Writing:
            blockedWrite = client.write(repeat('w', 4 * 1024 * 1024))
            doAssert not blockedWrite.finished
          tasks.add park(client, i)

  proc stopWorker() =
    worker.close()
    worker.close()
    for client in clients: client.closeImmediately()
    # Thread-local sequences must also release their backing allocations.
    reset(clients)
    reset(tasks)
    blockedWrite = nil
    lateWrite = nil
    worker = nil
    discard done.fetchAdd(1, moRelease)

  for pair in pairs.mitems:
    doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
    for fd in pair: setBlocking(SocketHandle(fd), false)
  let rt = newMultiThreadRuntime(numWorkers = Workers)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.startMtIoShards(setup)
  until armed.load(moAcquire) == Count
  doAssert rt.pinnedCallbackDispatcher(0, proc() =
    tasks[Cancelled].cancel()
    doAssert tasks[Cancelled].isCancelled
    lateWrite = clients[LateWriter].write(repeat('l', 4 * 1024 * 1024))
    doAssert not lateWrite.finished
    doAssert worker.takeIdleTcp(false) == nil
    paused.store(1, moRelease)
    until releaseGate.load(moAcquire) == 1
    # A peer has claimed every offer, but the original watch may still
    # be armed. No writer on this owner may use the handed-off socket.
    let rejected = clients[0].write("x")
    doAssert rejected.finished and rejected.hasError
    # Cancelling an old waiter cannot reclaim its socket from a peer.
    tasks[1].cancel()
    doAssert tasks[1].isCancelled
    if not tasks[Expired].finished: tasks[Expired].cancel()
    doAssert worker.takeIdleTcp(false) == nil
    doAssert clients[Cancelled].receive().ord == Cancelled
    doAssert clients[Expired].receive().ord == Expired
    doAssert not blockedWrite.finished and not lateWrite.finished)
  until paused.load(moAcquire) == 1
  for i, pair in pairs:
    var data = [char(i), char(i)]
    doAssert posix.write(pair[1], addr data[0], 2) == 2

  proc compete() =
    discard entered.fetchAdd(1, moAcquireRelease)
    until entered.load(moAcquire) == Workers - 1
    let limit = getMonoTime() + initDuration(seconds = 5)
    while transferred.load(moAcquire) < Offered:
      doAssert getMonoTime() < limit
      var taken = 0
      let limit = if currentWorkerId == 1: 4 else: 16
      for next in worker.takeIdleTcpBatch(limit):
        let id = next.receive().ord
        doAssert id < Offered, "unexpected socket " & $id
        doAssert seen[id].fetchAdd(1, moAcquireRelease) == 0
        clients.add next
        inc taken
        discard transferred.fetchAdd(1, moAcquireRelease)
        if clients.len == 1:
          # A callback waiting on another peer must not hold the lane lock.
          discard haveOne.fetchAdd(1, moAcquireRelease)
          until haveOne.load(moAcquire) == Workers - 1
      doAssert taken <= limit
      if taken == 0: sleep(1)
    for i in 1 .. 8: doAssert worker.takeIdleTcp() == nil
    discard finished.fetchAdd(1, moRelease)
  for i in 1 ..< Workers:
    doAssert rt.pinnedCallbackDispatcher(i, compete)
  until finished.load(moAcquire) == Workers - 1
  doAssert transferred.load(moAcquire) == Offered
  doAssert local.load(moAcquire) == 0 and retired.load(moAcquire) == 0
  releaseGate.store(1, moRelease)
  until retired.load(moAcquire) == Offered - 1 and local.load(moAcquire) == 4

  doAssert rt.pinnedCallbackDispatcher(0, proc() =
    for i, task in tasks:
      doAssert task.finished and (i in [1, Cancelled, Expired] or not task.hasError)
    stopWorker())
  until done.load(moAcquire) == 1
  proc finishPeer() =
    # Retiring an old owner must neither drain the second byte nor shut
    # down the write side of the peer's duplicate.
    for client in clients:
      var id = client.receive()
      doAssert posix.write(client.fd.cint, addr id, 1) == 1
    stopWorker()
  for i in 1 ..< Workers:
    doAssert rt.pinnedCallbackDispatcher(i, finishPeer)
  until done.load(moAcquire) == Workers
  rt.shutdownMtRuntime()
  for i, pair in pairs:
    if i < Offered:
      var byte: char
      doAssert posix.read(pair[1], addr byte, 1) == 1 and byte.ord == i
    discard posix.close(pair[1])
  echo "PASS: competing peers served 40 ready sockets exclusively and preserved cancellation, deadlines and writes"
else:
  echo "SKIP: POSIX socketpair required"

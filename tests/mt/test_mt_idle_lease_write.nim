## A real blocked write must retain its leased socket and borrowed buffers.
## Revocation must also wake a pending peer read or write with no traffic
## from the other end. Owner writes exclude both earlier and later offers.
import cps/io/tcp
when declared(newLeaseTcpGroup):
  import std/[atomics, monotimes, nativesockets, os, times]
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, read, close,
    setsockopt, SOL_SOCKET, SO_SNDBUF, errno, EINTR, EAGAIN
  import cps/[mt, transform]
  import cps/io/streams

  type CaseId = enum flushPeer, revokeRead, revokeWrite, earlyWrite, lateWrite
  const
    Size = 256 * 1024 + 53
    Split = 9277
    PeerCases = {flushPeer, revokeRead, revokeWrite}
  var pairs: array[CaseId, array[2, cint]]
  import ./lease_policy
  var group = testLeaseGroup(2, slotsPerWorker = CaseId.high.ord + 1)
  var worker {.threadvar.}: IdleTcpWorker
  var clients {.threadvar.}: array[CaseId, TcpStream]
  # Put the pragma on each variable. Only the owner may release its tasks.
  var tasks {.threadvar.}: array[CaseId, CpsVoidFuture]
  var writes {.threadvar.}: array[CaseId, CpsVoidFuture]
  var pendingRead {.threadvar.}: CpsFuture[string]
  var payload {.threadvar.}: string
  var offered, blocked, ownerChecked: Atomic[bool]
  var readErrors, writeErrors, flushed, served, stopped: Atomic[int]

  template until(condition: untyped) =
    block:
      let limit = getMonoTime() + initDuration(seconds = 15)
      while not (condition):
        doAssert getMonoTime() < limit, astToStr(condition)
        sleep(1)

  proc marker(i: CaseId, value: int) =
    var b = char(value)
    doAssert posix.write(pairs[i][1], addr b, 1) == 1

  proc receive(s: TcpStream): int =
    var b: char
    doAssert s.readIntoProc(s, addr b, 1) == 1
    b.ord

  proc byteAt(index: int): char = char((index * 17 + index div 255) mod 256)

  proc beginWrite(s: TcpStream): CpsVoidFuture =
    result = s.writevBorrowed(addr payload[0], Split,
      addr payload[Split], Size - Split)
    doAssert not result.finished

  proc park(s: TcpStream, i: CaseId): CpsVoidFuture {.cps.} =
    await s.waitAtMessageBoundary()
    doAssert currentWorkerId == 0
    doAssert i in {flushPeer, earlyWrite, lateWrite}
    let expected = if i == flushPeer: 99 else: i.ord
    doAssert s.receive() == expected
    discard served.fetchAdd(1, moRelease)

  proc setup(id: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      worker = group.openIdleTcpWorker(id)
      worker.watchReadyTcp(testLeaseBudget(1), proc(): bool = false,
        proc(client: TcpStream) = doAssert(false, "unexpected automatic claim"))
      payload = newString(Size)
      for i in 0 ..< Size: payload[i] = byteAt(i)

  proc afterRead() =
    doAssert currentWorkerId == 1 and pendingRead.finished and pendingRead.hasError
    doAssert readErrors.fetchAdd(1, moAcquireRelease) == 0

  proc afterWrite() =
    doAssert currentWorkerId == 1 and writes[revokeWrite].finished
    doAssert writes[revokeWrite].hasError
    doAssert writeErrors.fetchAdd(1, moAcquireRelease) == 0

  proc afterFlush() =
    doAssert currentWorkerId == 1 and writes[flushPeer].finished
    doAssert not writes[flushPeer].hasError
    clients[flushPeer].returnLease()
    doAssert flushed.fetchAdd(1, moAcquireRelease) == 0

  proc helper() =
    until offered.load(moAcquire)
    var seen: set[CaseId]
    let limit = getMonoTime() + initDuration(seconds = 10)
    while seen != PeerCases:
      doAssert getMonoTime() < limit
      let s = worker.takeIdleTcp()
      if s == nil:
        sleep(1)
        continue
      doAssert s.isLeased() and not s.leaseStopped()
      let i = CaseId(s.receive())
      doAssert i in PeerCases and i notin seen and s.fd.cint == pairs[i][0]
      seen.incl(i)
      clients[i] = s
      if i == revokeRead:
        pendingRead = s.read(1)
        doAssert not pendingRead.finished
        pendingRead.addCallback(afterRead)
      else:
        writes[i] = s.beginWrite()
        if i == flushPeer: writes[i].addCallback(afterFlush)
        else: writes[i].addCallback(afterWrite)
      var refused = false
      try: s.returnLease()
      except ValueError: refused = true
      doAssert refused and s.isLeased() and not s.closed
    # Visit any remaining hints while both owner writes have unread input.
    for _ in 0 ..< 4: doAssert worker.takeIdleTcp() == nil
    blocked.store(true, moRelease)

  proc owner() =
    for i in CaseId:
      let s = newTcpStream(SocketHandle(pairs[i][0]))
      clients[i] = s
      doAssert worker.enrollIdleTcp(s)
      if i == earlyWrite: writes[i] = s.beginWrite()
      tasks[i] = park(s, i)
      if i == lateWrite: writes[i] = s.beginWrite()
      marker(i, i.ord)
    offered.store(true, moRelease)
    until blocked.load(moAcquire)
    doAssert not writes[earlyWrite].finished and not writes[lateWrite].finished
    # This byte is for the original owner after the peer finishes writing.
    marker(flushPeer, 99)
    let rejected = clients[flushPeer].write("x")
    doAssert rejected.finished and rejected.hasError
    tasks[revokeRead].cancel()
    clients[revokeWrite].closeImmediately()
    for _ in 0 ..< 5: discard getEventLoop().poll()
    doAssert not tasks[flushPeer].finished and not clients[flushPeer].closed
    ownerChecked.store(true, moRelease)

  proc drain() =
    let limit = getMonoTime() + initDuration(seconds = 15)
    var bytes: array[4096, char]
    var offset = 0
    while offset < Size:
      doAssert getMonoTime() < limit
      let n = posix.read(pairs[flushPeer][1], addr bytes[0], bytes.len)
      if n < 0:
        doAssert errno == EAGAIN or errno == EINTR
        sleep(1)
      else:
        doAssert n > 0 and offset + n <= Size
        for i in 0 ..< n: doAssert bytes[i] == byteAt(offset + i)
        offset += n

  proc finish() =
    if currentWorkerId == 0:
      doAssert tasks[revokeRead].isCancelled
      doAssert tasks[revokeWrite].getError() of ConnectionClosedError
      for i in [flushPeer, earlyWrite, lateWrite]:
        doAssert tasks[i].finished and not tasks[i].hasError
    else:
      for i in PeerCases: doAssert clients[i].closed and not clients[i].isLeased()
    for s in clients:
      if s != nil: s.closeImmediately()
    worker.close()
    worker = nil
    discard getEventLoop().poll()
    doAssert getEventLoop().userIoHandleCount() == 0
    reset(clients)
    reset(tasks)
    reset(writes)
    pendingRead = nil
    reset(payload)
    discard stopped.fetchAdd(1, moRelease)

  for pair in pairs.mitems:
    doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
    for fd in pair: setBlocking(SocketHandle(fd), false)
    var bytes = 4096.cint
    doAssert posix.setsockopt(SocketHandle(pair[0]), posix.SOL_SOCKET,
      posix.SO_SNDBUF, addr bytes, posix.SockLen(sizeof(bytes))) == 0
  let rt = newMultiThreadRuntime(numWorkers = 2)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.startMtIoShards(setup)
  doAssert rt.pinnedCallbackDispatcher(1, helper)
  doAssert rt.pinnedCallbackDispatcher(0, owner)
  until ownerChecked.load(moAcquire)
  # No input arrives on revokeRead and nobody drains revokeWrite. Only the
  # peer cancellation wake can settle these two suspended operations.
  until readErrors.load(moAcquire) == 1 and writeErrors.load(moAcquire) == 1
  doAssert flushed.load(moAcquire) == 0
  drain()
  until flushed.load(moAcquire) == 1 and served.load(moAcquire) == 3
  for i in 0 .. 1: doAssert rt.pinnedCallbackDispatcher(i, finish)
  until stopped.load(moAcquire) == 2
  rt.shutdownMtRuntime()
  for pair in pairs: discard posix.close(pair[1])
  echo "PASS: borrowed two-span write, suspended I/O revocation and owner write exclusion"
else:
  echo "SKIP: Linux lease backend required"

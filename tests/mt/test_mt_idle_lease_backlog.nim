## Block the first callback of a real selected batch. Helpers share the
## source's allowance. Work arriving locally must end a spare turn. The
## final two grants stay live while the owner resumes the saved batch.
import cps/io/tcp
when declared(newProgressTcpGroup):
  import std/[atomics, monotimes, nativesockets, os, times]
  from std/importutils import privateAccess
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, read, close
  import cps/[mt, transform]
  import cps/io/streams
  from cps/eventloop {.all.} as implementation import fillReady, mayContinuePeerTurn
  from cps/private/socket_selector import fd
  from cps/private/lease_progress import snapshot

  const
    Workers = 3
    Count = 10
    Gate = Count
    Local = Count + 1
  var pairs: array[Count + 2, array[2, cint]]
  var group = newProgressTcpGroup(Workers, Count)
  var worker {.threadvar.}: IdleTcpWorker
  var direct, full {.threadvar.}: bool
  var onLocal {.threadvar.}: int
  var started, held, delivered, returned, stopped: Atomic[int]
  var selected, race, releasePeers, complete: Atomic[bool]
  var peer, local: array[Count, Atomic[int]]

  template until(condition: untyped) =
    block:
      let endAt = getMonoTime() + initDuration(seconds = 15)
      while not (condition):
        doAssert getMonoTime() < endAt, astToStr(condition)
        sleep(1)

  proc send(i, value: int) =
    var b = char(value)
    doAssert posix.write(pairs[i][1], addr b, 1) == 1

  proc receive(s: TcpStream): int =
    var b: char
    doAssert s.readIntoProc(s, addr b, 1) == 1
    b.ord

  proc own(s: TcpStream, i: int): CpsVoidFuture {.cps.} =
    await s.waitAtMessageBoundary()
    doAssert currentWorkerId == 0 and not s.isLeased()
    doAssert s.fd.cint == pairs[i][0] and s.receive() == i + Count
    doAssert local[i].fetchAdd(1, moAcquireRelease) == 0
    discard delivered.fetchAdd(1, moRelease)

  proc available(): bool =
    currentWorkerId != 0 and not full and
      (direct or race.load(moAcquire)) and started.load(moAcquire) < Count

  proc advance() = inc onLocal

  proc take(client: TcpStream) =
    doAssert available() and client.isLeased()
    let i = client.receive()
    doAssert i < Count and client.fd.cint == pairs[i][0]
    doAssert peer[i].fetchAdd(1, moAcquireRelease) == 0
    let n = started.fetchAdd(1, moAcquireRelease)
    case n
    of 0: getEventLoop().scheduleCallback(advance)
    of 1: discard getEventLoop().registerTimer(0, advance)
    of 2: full = true
    of 3: send(Local, 99)
    of Count-2 .. Count-1:
      discard held.fetchAdd(1, moRelease)
      until releasePeers.load(moAcquire)
    else: discard
    client.returnLease()
    discard returned.fetchAdd(1, moRelease)

  proc setup(id: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      worker = group.openIdleTcpWorker(id)
      worker.watchReadyTcp(MaxIdleTcpBatch, available, take)

  proc localInput() =
    var b: char
    doAssert posix.read(pairs[Local][0], addr b, 1) == 1 and b.ord == 99
    getEventLoop().unregister(SocketHandle(pairs[Local][0]))
    advance()

  proc directTurns() =
    let loop = getEventLoop()
    privateAccess(typeof(loop[]))
    until selected.load(moAcquire)
    discard loop.poll()
    direct = true
    # The first exposure is a preference, even for this large batch.
    loop.peerWait.service(0, nil)
    doAssert started.load(moAcquire) == 0
    for i in 0 .. 3:
      if i == 3:
        loop.armReadWatch(SocketHandle(pairs[Local][0]), localInput)
      loop.peerWait.service(0, nil)
      doAssert started.load(moAcquire) == i + 1
      if i == 2:
        doAssert full
        full = false
      else:
        doAssert not loop.mayContinuePeerTurn(nil)
        let before = onLocal
        for _ in 0 ..< 4: discard loop.poll()
        doAssert onLocal == before + 1
    direct = false
    race.store(true, moRelease)

  proc secondHelper() =
    until race.load(moAcquire)

  proc blockOwner() =
    let loop = getEventLoop()
    privateAccess(typeof(loop[]))
    doAssert int(loop.peerWait.progress[].snapshot() and 127'u64) >= Count + 1
    var b: char
    doAssert posix.read(pairs[Gate][0], addr b, 1) == 1
    loop.unregister(SocketHandle(pairs[Gate][0]))
    selected.store(true, moRelease)
    until held.load(moAcquire) == 2
    for i in 0 ..< Count: send(i, Count + i)

  proc owner() =
    let loop = getEventLoop()
    privateAccess(typeof(loop[]))
    var sockets: array[Count,TcpStream]
    var pending: array[Count,CpsVoidFuture]
    for i in 0 ..< Count:
      sockets[i] = newTcpStream(SocketHandle(pairs[i][0]))
      doAssert worker.enrollIdleTcp(sockets[i])
      pending[i] = own(sockets[i],i)
    loop.armReadWatch(SocketHandle(pairs[Gate][0]), blockOwner)
    discard loop.poll()
    send(Gate, 42)
    for i in 0 ..< Count: send(i,i)
    let n = loop.fillReady(0'i64, 32)
    doAssert n >= Count + 1
    # Control callback first regardless of the kernel's ready-list order.
    for i in 0 ..< n:
      if loop.readyEvents[][i].fd == pairs[Gate][0].int:
        if i != 0: swap(loop.readyEvents[][0], loop.readyEvents[][i])
        break
    doAssert loop.readyEvents[][0].fd == pairs[Gate][0].int
    discard loop.poll()
    doAssert held.load(moAcquire) == 2
    for _ in 0 ..< Count + 4: discard loop.poll()
    doAssert delivered.load(moAcquire) == Count - 2
    releasePeers.store(true, moRelease)
    let endAt = getMonoTime() + initDuration(seconds = 10)
    while delivered.load(moAcquire) < Count:
      doAssert getMonoTime() < endAt
      discard loop.poll()
    until returned.load(moAcquire) == Count
    for i in 0 ..< Count:
      doAssert pending[i].finished and not pending[i].hasError
      doAssert local[i].load(moAcquire) == 1 and peer[i].load(moAcquire) == 1
      sockets[i].closeImmediately()
    complete.store(true, moRelease)

  proc finish() =
    worker.close()
    worker = nil
    discard stopped.fetchAdd(1, moRelease)

  for pair in pairs.mitems:
    doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
    for fd in pair: SocketHandle(fd).setBlocking(false)
  let rt = newMultiThreadRuntime(numWorkers = Workers)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.startMtIoShards(setup)
  doAssert rt.pinnedCallbackDispatcher(2, secondHelper)
  doAssert rt.pinnedCallbackDispatcher(1, directTurns)
  doAssert rt.pinnedCallbackDispatcher(0, owner)
  until complete.load(moAcquire)
  for id in 0 ..< Workers: doAssert rt.pinnedCallbackDispatcher(id, finish)
  until stopped.load(moAcquire) == Workers
  rt.shutdownMtRuntime()
  for pair in pairs: discard posix.close(pair[1])
  for i in [Gate, Local]: discard posix.close(pairs[i][0])
  echo "PASS: selected backlog, local priority, competing helpers, original descriptors and active resumption"
else:
  echo "SKIP: Linux lease backend required"

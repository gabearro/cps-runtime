## A reader appends output while every corresponding writer stays ready.
## Count bytes transferred by the current handler, including when a
## pending write is replaced before its first service.
import cps/eventloop
from cps/eventloop {.all.} as testLoop import NativeSockets

when NativeSockets and defined(linux):
  from std/nativesockets import setBlocking, SocketHandle
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, read, write, close,
    dup, dup2

  type
    Pair = array[2, cint]
    Refresh = enum unchanged, reassert, replace
    Callback = proc() {.closure.}

  proc openPair(): Pair =
    doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, result) == 0
    for fd in result: setBlocking(SocketHandle(fd), false)

  proc send(fd: cint, value: char) =
    var b = value
    doAssert write(fd, addr b, 1) == 1

  proc receive(fd: cint, expected: char) =
    var b: char
    doAssert read(fd, addr b, 1) == 1 and b == expected

  proc exercise(width: int, behavior: Refresh, later: bool) =
    let loop = newEventLoop()
    loop.enableCrossThreadWake()
    # Independent registration identities on one duplex stream. Keep
    # the peer drained and enough input available for every turn.
    let pair = openPair()
    var writers = newSeq[cint](width)
    var handlers = newSeq[Callback](width)
    var receipts = newSeq[int](width)
    var reads, changes: int
    for fd in writers.mitems:
      fd = dup(pair[0])
      doAssert fd >= 0
    defer:
      for i, fd in writers:
        loop.unregister(fd.int)
        handlers[i] = nil
        discard close(fd)
      loop.unregister(pair[0].int)
      loop.disableCrossThreadWake()
      for fd in pair: discard close(fd)
    proc makeHandler(i: int): Callback =
      result = proc() =
        loop.unregister(writers[i].int)
        send(writers[i], 'w')
        receive(pair[1], 'w')
        inc receipts[i]
        loop.registerWrite(writers[i].int, handlers[i])
    proc arm(i: int) = loop.registerWrite(writers[i].int, handlers[i])
    proc install(i: int) =
      handlers[i] = makeHandler(i)
      arm(i)
    proc refreshAll() =
      inc changes
      if behavior != unchanged:
        for i in 0 ..< writers.len:
          if behavior == replace: handlers[i] = makeHandler(i)
          arm(i)
    loop.armReadWatch(SocketHandle(pair[0]), proc() =
      receive(pair[0], 'r')
      inc reads
      if later: loop.scheduleCallback(refreshAll)
      else: refreshAll())
    let turns = max(64, 4 * (width + 1))
    var bytes = newString(turns + 1)
    for i in 0 ..< bytes.len: bytes[i] = 'r'
    doAssert write(pair[1], addr bytes[0], bytes.len) == bytes.len
    for i in 0 ..< width: install(i)
    for t in 0 ..< turns: discard loop.poll()
    doAssert reads > 0 and changes == reads
    doAssert loop.getStats().callbackErrors == 0
    for i, count in receipts:
      doAssert count > 0, "writer " & $i & " missed width=" & $width & " behavior=" & $behavior & " later=" & $later & " reads=" & $reads

  proc reuse(explicit: bool) =
    # A pending recheck stores no callback or permission to fire. Replace
    # the file description while the old one is still live through an alias.
    let loop = newEventLoop()
    let old = openPair()
    let fresh = openPair()
    let alias = dup(old[0])
    doAssert alias >= 0
    var calls: int
    proc observe() =
      inc calls
      loop.unregister(old[0].int)
      receive(old[0], 'n')
    send(old[1], 'o')
    for i in 1 .. 3: loop.registerRead(old[0].int, observe)
    if explicit: loop.unregister(old[0].int)
    doAssert dup2(fresh[0], old[0]) == old[0]
    discard close(fresh[0])
    loop.registerRead(old[0].int, observe)
    for i in 1 .. 3: discard loop.poll()
    doAssert calls == 0
    send(fresh[1], 'n')
    discard loop.poll()
    doAssert calls == 1 and loop.userIoHandleCount() == 0
    doAssert loop.getStats().callbackErrors == 0
    receive(alias, 'o')
    for fd in [alias, old[0], old[1], fresh[1]]: discard close(fd)

  proc producerRenewal() =
    # The producer stays readable while it renews itself before renewing
    # an independent, continuously writable peer.
    let loop = newEventLoop()
    let producer = openPair()
    let consumer = openPair()
    defer:
      loop.unregister(producer[0].int)
      loop.unregister(consumer[0].int)
      for fd in producer: discard close(fd)
      for fd in consumer: discard close(fd)
    var reads, writes: int
    proc writeReady() =
      inc writes
      loop.unregister(consumer[0].int)
      send(consumer[0], 'w')
    proc readReady() =
      receive(producer[0], 'r')
      inc reads
      for i in 0 .. 2:
        loop.armReadWatch(SocketHandle(producer[0]), readReady)
      if writes == 0:
        loop.registerWrite(consumer[0].int, writeReady)
    var payload = newString(520)
    for i in 0 ..< payload.len: payload[i] = 'r'
    doAssert write(producer[1], addr payload[0], payload.len) == payload.len
    loop.armReadWatch(SocketHandle(producer[0]), readReady)
    loop.registerWrite(consumer[0].int, writeReady)
    for turn in 1 .. 512:
      discard loop.poll()
      if writes > 0: break
    doAssert writes == 1, "a renewed producer starved its eligible peer"
    doAssert reads > 0 and loop.getStats().callbackErrors == 0
    receive(consumer[1], 'w')

  proc pausedGrant() =
    # A sampled grant to a paused reader cannot hide another ready socket.
    let loop = newEventLoop()
    let paused = openPair()
    let active = openPair()
    defer:
      loop.unregister(paused[0].int)
      loop.unregister(active[0].int)
      for fd in paused: discard close(fd)
      for fd in active: discard close(fd)
    var calls = 0
    proc dormant() = doAssert false, "paused callback ran"
    for i in 1 .. 3:
      loop.armReadWatch(SocketHandle(paused[0]), dormant)
    send(paused[1], 'p')
    loop.disarmReadWatch(SocketHandle(paused[0]))
    loop.armReadWatch(SocketHandle(active[0]), proc() =
      receive(active[0], 'a')
      inc calls)
    send(active[1], 'a')
    discard loop.poll()
    doAssert calls == 1, "paused grant made an eligible socket wait another turn"
    doAssert loop.getStats().callbackErrors == 0

  proc run() =
    let worker = isSchedulerWorker
    isSchedulerWorker = true
    defer: isSchedulerWorker = worker
    producerRenewal()
    pausedGrant()
    for explicit in [false, true]: reuse(explicit)
    for later in [false, true]:
      for behavior in Refresh:
        for width in [1, 31, 129]: exercise(width, behavior, later)
      exercise(512, replace, later)
    echo "PASS: renewed write service and replacement across descriptor reuse"

  run()

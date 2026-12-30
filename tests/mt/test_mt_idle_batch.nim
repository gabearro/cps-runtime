## One loop and three logical workers let the test choose exactly when a
## handler withdraws a wait or stops a worker. test_mt_idle_handoff also
## exercises two real competitors while the owner is interrupted.
import cps/io/tcp
when declared(ReadyTcpGroup):
  import std/[nativesockets, os]
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, close
  import cps/[runtime, eventloop, transform]
  import cps/io/streams

  const PerOwner = 20
  const Count = 2 * PerOwner
  type
    Exit = enum exhaust, leave, fail, slow, stop, withdraw
    HandlerError = object of CatchableError

  proc arm(s: TcpStream): CpsVoidFuture {.cps.} =
    await s.waitAtMessageBoundary(0)

  proc checkMembership[G](group: G) =
    let owner = group.openIdleTcpWorker(0)
    for index in [-1, 0, 2]:
      var caught = false
      try: discard group.openIdleTcpWorker(index)
      except ValueError: caught = true
      doAssert caught
    owner.close()
    let replacement = group.openIdleTcpWorker(0)
    replacement.close()

  proc checkRearm() =
    let group = newReadyTcpGroup(2, slotsPerWorker = 1)
    let owner = group.openIdleTcpWorker(0)
    let peer = group.openIdleTcpWorker(1)
    var pair: array[2, cint]
    doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
    for fd in pair: setBlocking(SocketHandle(fd), false)
    let s = newTcpStream(SocketHandle(pair[0]))
    doAssert owner.enrollIdleTcp(s)
    var byte: char
    for i in 0 ..< 20:
      let first = s.arm()
      doAssert not first.finished
      # On alternate iterations a local writer withdraws an armed offer.
      if i mod 2 == 1:
        runCps(s.write("z"))
        doAssert posix.read(pair[1], addr byte, 1) == 1 and byte == 'z'
      byte = char(i)
      doAssert posix.write(pair[1], addr byte, 1) == 1
      if i mod 2 == 1: doAssert peer.takeIdleTcp() == nil
      runCps(first)
      doAssert s.readIntoProc(s, addr byte, 1) == 1 and byte.ord == i
      # Input arrives during local work. An idle peer consumes a hint
      # without taking the socket. Renewing the boundary must notice the
      # same input even if there is never another write.
      byte = char(100 + i)
      doAssert posix.write(pair[1], addr byte, 1) == 1
      doAssert peer.takeIdleTcp() == nil
      let second = s.arm()
      doAssert not second.finished
      if i != 19:
        runCps(second)
        doAssert s.readIntoProc(s, addr byte, 1) == 1 and byte.ord == 100 + i
      else:
        let moved = peer.takeIdleTcp()
        doAssert moved != nil
        doAssert moved.readIntoProc(moved, addr byte, 1) == 1 and byte.ord == 100 + i
        doAssert owner.takeIdleTcp(false) == nil
        doAssert s.closed and second.finished and second.getError() of ConnectionClosedError
        moved.close()
    peer.close()
    owner.close()
    discard posix.close(pair[1])

  proc check(limit: int, mode: Exit) =
    let group = newReadyTcpGroup(3, slotsPerWorker = PerOwner)
    let owners = [group.openIdleTcpWorker(0), group.openIdleTcpWorker(1)]
    var helper = group.openIdleTcpWorker(2)
    var waiting: array[Count, TcpStream]
    var tasks: array[Count, CpsVoidFuture]
    var remote: array[Count, cint]
    var seen: array[Count, bool]
    for i in 0 ..< Count:
      var pair: array[2, cint]
      doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
      for fd in pair: setBlocking(SocketHandle(fd), false)
      remote[i] = pair[1]
      let s = newTcpStream(SocketHandle(pair[0]))
      waiting[i] = s
      doAssert owners[i div PerOwner].enrollIdleTcp(s)
      tasks[i] = s.arm()
      doAssert not tasks[i].finished
      var byte = char(i)
      doAssert posix.write(pair[1], addr byte, 1) == 1
    for invalid in [-1, MaxIdleTcpBatch + 1]:
      var caught = false
      try:
        for s in helper.takeIdleTcpBatch(invalid): doAssert false
      except ValueError: caught = true
      doAssert caught
    for s in helper.takeIdleTcpBatch(0): doAssert false
    var taken = 0
    var turns = 0
    while taken < Count - ord(mode == withdraw):
      var thisTurn = 0
      let lane = turns mod 2
      inc turns
      doAssert turns <= Count * 2 + 2
      try:
        for s in helper.takeIdleTcpBatch(limit):
          var byte: char
          doAssert s.readIntoProc(s, addr byte, 1) == 1
          let i = ord(byte)
          doAssert i div PerOwner == lane and not seen[i]
          doAssert waiting[i].fd != s.fd
          seen[i] = true
          inc taken
          inc thisTurn
          s.closeImmediately()
          # A recursive call must neither take a socket nor rotate the lane.
          doAssert helper.takeIdleTcp() == nil
          if turns == 1:
            case mode
            of leave: break
            of fail: raise newException(HandlerError, "test callback")
            of slow: sleep(2)  # exhaust the 150 us cooperative time budget
            of stop:
              helper.close()
              helper = nil
            of withdraw:
              if thisTurn == 1:
                # The next descriptor was readable at the first poll.
                # Its task must be rechecked after this callback.
                doAssert i == 0
                tasks[1].cancel()
                doAssert tasks[1].isCancelled
            of exhaust: discard
      except HandlerError as err:
        doAssert turns == 1 and mode == fail and err.msg == "test callback"
      doAssert thisTurn <= limit
      if turns == 1 and mode in {leave, fail, slow, stop}:
        doAssert thisTurn == 1
        if mode == stop:
          # Reattach after all references held by the aborted turn are gone.
          helper = group.openIdleTcpWorker(2)
          break

    if mode == stop:
      # Only the yielded socket left the owner. Every other waiter is local.
      for owner in owners: doAssert owner.takeIdleTcp(false) == nil
      doAssert waiting[0].closed
      for i in 1 ..< Count:
        doAssert not waiting[i].closed
        runCps(tasks[i])
        doAssert tasks[i].finished and not tasks[i].hasError
    else:
      doAssert helper.takeIdleTcp() == nil
      for owner in owners: doAssert owner.takeIdleTcp(false) == nil
      for i in 0 ..< Count:
        if mode == withdraw and i == 1:
          doAssert not seen[i] and tasks[i].isCancelled
          var byte: char
          doAssert waiting[i].readIntoProc(waiting[i], addr byte, 1) == 1 and ord(byte) == i
        else:
          doAssert seen[i] and waiting[i].closed and tasks[i].finished
          doAssert tasks[i].getError() of ConnectionClosedError
    helper.close()
    for owner in owners: owner.close()
    for i in 0 ..< Count:
      waiting[i].closeImmediately()
      discard posix.close(remote[i])
    let loop = getEventLoop()
    discard loop.poll()
    doAssert loop.userIoHandleCount() == 0 and loop.pendingTimerCount() == 0

  checkMembership(newIdleTcpGroup(2, slotsPerWorker = 1))
  checkMembership(newReadyTcpGroup(2, slotsPerWorker = 1))
  checkRearm()
  for limit in [1, 4, 8, 16]:
    for mode in Exit: check(limit, mode)
  echo "PASS: bounded idle batches rotate once and recheck cancellation, time, shutdown and nested calls"
else:
  echo "SKIP: native Linux selector required"

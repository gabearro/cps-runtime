## Change the immediately following, already-admitted frame during a
## synchronous read. Neither the old callback nor a new registration may
## consume the old event. The first ready socket can be any of the cohort.
import cps/[runtime, eventloop, transform]
from cps/eventloop {.all.} as loopInfo import NativeSockets
import cps/io/[tcp, streams]

when defined(linux) and NativeSockets and not defined(cpsSharedFuturesOnly):
  from std/importutils import privateAccess
  from std/nativesockets import setBlocking, SocketHandle
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, close
  from cps/private/socket_selector import fd

  const Count = 5
  type
    Action = enum cancel, replace, closeNext
    Batch = object
      action: Action
      loop: EventLoop
      streams: array[Count, TcpStream]
      writers: array[Count, cint]
      jobs: array[Count, CpsVoidFuture]
      calls: array[Count, int]
      renewed: CpsVoidFuture
      oldEpoch: uint64
      victim: int

  proc receive(s: TcpStream, input: SignalReadDriver): CpsVoidFuture {.cps.} =
    await s.driveReadableSignal(10000, input)

  proc driver(p: ptr Batch, index: int, second: bool): SignalReadDriver =
    result = proc(signal: FrameSignal): bool =
      privateAccess(typeof(p.loop[]))
      let stream = p.streams[index]
      if second:
        doAssert index == p.victim and p.loop.ioBatch > p.oldEpoch
      else:
        doAssert index != p.victim
      var b: char
      doAssert stream.readIntoProc(stream, addr b, 1) == 1
      doAssert b == char(65 + index)
      inc p.calls[index]
      doAssert p.calls[index] == 1
      if p.victim < 0:
        doAssert p.loop.pendingEvents == Count - 1
        let upcoming = p.loop.readyEvents[][p.loop.nextReady].fd
        for j in 0 ..< Count:
          if p.streams[j].fd.int == upcoming: p.victim = j
        let j = p.victim
        doAssert j >= 0 and j != index
        p.oldEpoch = p.loop.ioBatch
        if p.action == closeNext:
          p.streams[j].closeImmediately()
        else:
          p.jobs[j].cancel()
          doAssert p.jobs[j].isCancelled
          if p.action == replace:
            p.renewed = receive(p.streams[j], driver(p, j, true))
      false

  proc exercise(action: Action) =
    var batch = Batch(loop: getEventLoop(), action: action, victim: -1)
    let p = addr batch
    for i in 0 ..< Count:
      var ends: array[2, cint]
      doAssert socketpair(AF_UNIX, SOCK_STREAM, 0, ends) == 0
      setBlocking(SocketHandle(ends[0]), false)
      p.streams[i] = newTcpStream(SocketHandle(ends[0]))
      p.writers[i] = ends[1]
      p.jobs[i] = receive(p.streams[i], driver(p, i, false))
    for i in 0 ..< Count:
      var b = char(65+i)
      doAssert posix.write(p.writers[i], addr b, 1) == 1
    doAssert p.loop.poll()
    doAssert p.victim >= 0 and p.calls[p.victim] == 0
    for attempt in 0 ..< 12:
      discard p.loop.poll()
    for i in 0 ..< Count:
      let victim = i == p.victim
      doAssert p.calls[i] == ord(not victim or action == replace)
      doAssert p.jobs[i].finished
      if victim:
        if action == closeNext: doAssert p.jobs[i].getError() of ConnectionClosedError
        else: doAssert p.jobs[i].isCancelled
      else:
        p.jobs[i].read()
      p.streams[i].closeImmediately()
      discard posix.close(p.writers[i])
    if action == replace:
      doAssert p.renewed.finished
      p.renewed.read()
    discard p.loop.poll()
    doAssert p.loop.userIoHandleCount() == 0 and p.loop.pendingTimerCount() == 0

  let owner = newCurrentThreadRuntime()
  setMainRuntime(owner)
  setCurrentRuntime(owner)
  for local in [true, false]:
    setLocalFutureDefault(local)
    for action in Action: exercise(action)
  echo "PASS: next frame cancellation, replacement and close"
else:
  echo "SKIP: requires native epoll and frame reads"

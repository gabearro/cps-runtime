## Exercise both the final deferred slot and a slot with a sibling.
## The old callback's last capture invokes an ordinary reactor operation.
import cps/[runtime, eventloop, transform]
import cps/io/[tcp, streams]

when (defined(linux) or defined(macosx)) and not defined(cpsSharedFuturesOnly) and
    (compileOption("gc", "arc") or compileOption("gc", "orc") or
     compileOption("gc", "atomicArc")):
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, read, close
  from std/nativesockets import setBlocking, SocketHandle
  from std/os import sleep

  type
    Action = enum pollInput, withdraw, nextCallback, nextFrame, drainAlarm
    Probe = object
      action: Action
      loop: EventLoop
      stream: TcpStream
      next: CpsVoidFuture
      releases, obsolete, successor: int
      fault: bool
    Cleanup = object
      p: ptr Probe

  proc waitOne(stream: TcpStream, ms: int): CpsVoidFuture {.cps.} =
    await stream.waitReadableFrame(ms)

  proc replace(p: ptr Probe) =
    let fd = p[].stream.fd
    p[].loop.armReadWatch(fd, proc() =
      inc p[].successor
      p[].loop.unregister(fd))

  proc `=destroy`(capture: Cleanup) {.raises: [].} =
    let p = capture.p
    if p == nil: return
    inc p[].releases
    try:
      case p[].action
      of pollInput:
        discard p[].loop.poll()
      of withdraw:
        p[].loop.unregister(p[].stream.fd)
      of nextCallback:
        replace(p)
      of nextFrame:
        p[].next = waitOne(p[].stream, 1)
      of drainAlarm:
        # No socket traffic in this case. A consumed timer must be
        # restored at the original deadline, not at a renewed deadline.
        sleep(8)
        p[].loop.shutdownGracefully(200)
    except Exception:
      p[].fault = true

  proc oldRead(p: ptr Probe): proc() {.closure.} =
    let capture = Cleanup(p: p)
    result = proc() = inc capture.p[].obsolete

  proc parkOld(loop: EventLoop, fd: SocketHandle, p: ptr Probe) {.noinline.} =
    var cb = oldRead(p)
    loop.armReadWatch(fd, cb)
    loop.disarmReadWatch(fd)
    reset(cb)

  proc check(action: Action, last: bool) =
    let loop = getEventLoop()
    doAssert loop.ownerRuntime != nil and loop.ownerRuntime.callbackDispatcher == nil
    var pair, spare: array[2, cint]
    doAssert posix.socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
    doAssert posix.socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, spare) == 0
    let fd = SocketHandle(pair[0])
    let other = SocketHandle(spare[0])
    setBlocking(fd, false)
    setBlocking(other, false)
    let stream = newTcpStream(fd)
    var state = Probe(action: action, loop: loop, stream: stream)
    var task: CpsVoidFuture
    defer:
      if task != nil and not task.finished: task.cancel()
      if state.next != nil and not state.next.finished: state.next.cancel()
      loop.unregister(other)
      stream.closeImmediately()
      discard posix.close(pair[1])
      for s in spare: discard posix.close(s)
      discard loop.poll()

    parkOld(loop, fd, addr state)
    if not last:
      loop.armReadWatch(other, proc() = doAssert false)
      loop.disarmReadWatch(other)
    doAssert state.releases == 0 and loop.userIoHandleCount() == 0
    var marker = 'X'
    if action in {pollInput, nextCallback}:
      doAssert posix.write(pair[1], addr marker, 1) == 1
    task = waitOne(stream, if action == drainAlarm: 1 else: 60_000)
    doAssert not state.fault and state.releases == 1 and state.obsolete == 0
    if action == nextFrame:
      doAssert state.next != nil
      sleep(8)
    for attempt in 0 ..< 8: discard loop.poll()
    let label = $action & ", last=" & $last
    doAssert task.finished, label
    case action
    of pollInput:
      doAssert not task.hasError, label
    of withdraw, nextCallback, nextFrame:
      doAssert task.hasError and task.getError() of AsyncIoError, label
      if action == nextCallback: doAssert state.successor == 1, label
      if action == nextFrame:
        doAssert state.next.finished and state.next.hasError, label
        doAssert state.next.getError() of streams.TimeoutError, label
    of drainAlarm:
      doAssert task.hasError and task.getError() of streams.TimeoutError, label
    if action in {pollInput, nextCallback}:
      doAssert posix.read(pair[0], addr marker, 1) == 1 and marker == 'X'
    doAssert loop.userIoHandleCount() == 0, label
    doAssert loop.pendingTimerCount() == 0, label
    echo "PASS: ", label

  for last in [false, true]:
    for action in Action: check(action, last)

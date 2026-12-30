## Directed native retained-read tests. No clocks or performance assertions.
when defined(posix):
  import cps/eventloop
  from std/nativesockets import SocketHandle, setBlocking
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, read, close

  const N = 8
  type
    Ready = proc() {.closure.}
    State = object
      loop: EventLoop
      pair: array[N, array[2, cint]]
      cb: array[N, Ready]
      generation, calls: array[N, int]
      total: int
      refreshPeers: bool

  proc fd(p: ptr State, i: int): SocketHandle =
    SocketHandle(p[].pair[i][0])

  proc listener(p: ptr State, i, version: int): Ready =
    result = proc() =
      let loop = p[].loop
      loop.enterFrameRead(p.fd(i))
      doAssert version == p[].generation[i] and p[].calls[i] == 0
      var marker: char
      doAssert posix.read(p[].pair[i][0], addr marker, 1) == 1
      doAssert marker == char(65 + i)
      inc p[].calls[i]
      inc p[].total
      if p[].refreshPeers:
        # Other events in the outer ready array have the old generation of
        # eligibility. Reusing the same filter must not dispatch them now.
        p[].refreshPeers = false
        for j in 0 ..< N:
          if j != i: loop.disarmReadWatch(p.fd(j))
        for j in 0 ..< N:
          if j != i: loop.armFrameRead(p.fd(j), p[].cb[j])

  proc check(order: array[N, int], change, refresh: bool) =
    let loop = getEventLoop()
    var state = State(loop: loop, refreshPeers: refresh)
    let p = addr state
    doAssert loop.userIoHandleCount() == 0
    for i in 0 ..< N:
      doAssert posix.socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, state.pair[i]) == 0
      setBlocking(p.fd(i), false)
    defer:
      for i in 0 ..< N:
        loop.unregister(p.fd(i))
        for f in state.pair[i]: discard posix.close(f)
      discard loop.poll()
      doAssert loop.userIoHandleCount() == 0

    # Park a group before any rearm. Interior removals swap the last element
    # into the vacated position, just as on normal worker completions.
    for i in 0 ..< N:
      state.cb[i] = listener(p, i, 0)
      loop.armFrameRead(p.fd(i), state.cb[i])
      loop.disarmReadWatch(p.fd(i))
    doAssert loop.userIoHandleCount() == 0
    if change:
      state.generation[0] = 1
      let fresh = listener(p, 0, 1)
      doAssert rawProc(fresh) == rawProc(state.cb[0])
      doAssert rawEnv(fresh) != rawEnv(state.cb[0])
      state.cb[0] = fresh
    for pos, i in order:
      loop.armFrameRead(p.fd(i), state.cb[i])
      doAssert loop.userIoHandleCount() == pos+1

    for i in 0 ..< N:
      var mark = char(65 + i)
      doAssert posix.write(state.pair[i][1], addr mark, 1) == 1
    discard loop.poll()
    if refresh: doAssert state.total == 1
    for attempt in 0 ..< 16:
      if state.total == N: break
      discard loop.poll()
    doAssert state.total == N and loop.userIoHandleCount() == 0
    for count in state.calls: doAssert count == 1

  const fifo = [0,1,2,3,4,5,6,7]
  const lifo = [7,6,5,4,3,2,1,0]
  check(fifo, false, false)
  check(fifo, true, true)
  check(lifo, false, true)
  check(lifo, true, false)
  echo "PASS deferred frame rearm, replacement and ownership"

## Native vectors and packed borrowed spans must preserve the same bytes
## through partial writes, cancellation, replacement and close.

when defined(posix):
  import std/[os, strutils]
  from std/nativesockets import setBlocking, SocketHandle
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, read, close, setsockopt,
    SOL_SOCKET, SO_SNDBUF, EWOULDBLOCK, EAGAIN
  import cps/[runtime, eventloop]
  import cps/io/[tcp, streams]
  from cps/private/socket_stream import isWriting, startPackedWrite, waitWritable

  type Pair = tuple[stream: TcpStream, other: cint]

  proc openPair(): Pair =
    var fds: array[2, cint]
    doAssert posix.socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, fds) == 0
    for fd in fds: setBlocking(SocketHandle(fd), false)
    result = (newTcpStream(SocketHandle(fds[0])), fds[1])
    var bytes = 4096.cint
    doAssert posix.setsockopt(result.stream.fd, posix.SOL_SOCKET, posix.SO_SNDBUF,
      addr bytes, posix.SockLen(sizeof(bytes))) == 0

  proc drain(p: Pair, output: var string) =
    var buf: array[16384, char]
    while true:
      let n = posix.read(p.other, addr buf[0], buf.len)
      if n < 0:
        doAssert int(osLastError()) in [int(EWOULDBLOCK), int(EAGAIN)]
        return
      if n == 0: return
      let start = output.len
      output.setLen(start + n)
      copyMem(addr output[start], addr buf[0], n)

  type Action = enum deliver, cancelPending, closePending

  proc exercise(action: Action, longHeader, packed: bool) =
    let p = openPair()
    let loop = getEventLoop()
    defer:
      p.stream.closeImmediately()
      discard posix.close(p.other)
    let header = if longHeader: repeat("head\0", 12000) else: "head\0"
    let body = repeat("body\0XX", 65536)
    let expected = header & body
    var pending: CpsVoidFuture
    if packed:
      p.stream.startPackedWrite(unsafeAddr expected[0], expected.len, header.len, pending)
    else:
      p.stream.startWritevBorrowed(header, unsafeAddr body[0], body.len, pending)
    doAssert pending != nil and not pending.finished and p.stream.isWriting()
    var conflict: CpsVoidFuture
    p.stream.startWritevBorrowed("duplicate", nil, 0, conflict)
    doAssert conflict != nil and conflict.finished and conflict.hasError
    let waiter = newCpsVoidFuture()
    p.stream.waitWritable(waiter, proc() = doAssert false, "second writer admitted")
    doAssert waiter.finished and waiter.hasError and not pending.finished
    p.stream.waitWritable(conflict, proc() = doAssert false, "finished wait rearmed")
    doAssert p.stream.isWriting()
    var got: string
    case action
    of deliver:
      for step in 0 ..< 100000:
        discard loop.poll()
        p.drain(got)
        if pending.finished and got.len >= expected.len: break
      doAssert pending.finished and not pending.hasError and got == expected
    of cancelPending:
      pending.cancel()
      for step in 1 .. 4: discard loop.poll()
      doAssert pending.isCancelled
      p.drain(got)
      doAssert got.len < expected.len and got == expected[0 ..< got.len]
      # A cancelled writer must not consume the replacement notification.
      var next: CpsVoidFuture
      p.stream.startWritevBorrowed("next\0", nil, 0, next)
      let oldCount = got.len
      for step in 0 ..< 100000:
        discard loop.poll()
        p.drain(got)
        if got.len >= oldCount + 5: break
      doAssert next == nil or (next.finished and not next.hasError)
      doAssert got == expected[0 ..< oldCount] & "next\0"
    of closePending:
      p.stream.closeImmediately()
      doAssert pending.finished and pending.getError() of ConnectionClosedError
    doAssert not p.stream.isWriting()
    # The backing strings must span the whole call, including failure.
    doAssert header & body == expected

  let rt = newCurrentThreadRuntime()
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  for action in Action:
    for longHeader in [false, true]:
      for packed in [false, true]:
        exercise(action, longHeader, packed)
        doAssert getEventLoop().userIoHandleCount() == 0
  echo "PASS native borrowed socket writes"

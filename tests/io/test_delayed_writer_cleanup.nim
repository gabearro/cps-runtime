## A finished writer can still be linked while an external dispatcher holds
## its cleanup job. Admit a replacement and keep its registration intact.
when defined(posix):
  import std/[os, strutils, importutils]
  from std/nativesockets import setBlocking, SocketHandle
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, read, close, setsockopt,
    SOL_SOCKET, SO_SNDBUF, EWOULDBLOCK, EAGAIN
  import cps/[runtime, eventloop]
  import cps/io/[tcp, streams]
  from cps/private/socket_stream import SocketStream, startPackedWrite, isWriting

  type Job = proc() {.closure.}

  proc drain(fd: cint, output: var string) =
    var buf: array[16384, char]
    while true:
      let count = posix.read(fd, addr buf[0], buf.len)
      if count < 0:
        doAssert int(osLastError()) in [int(EWOULDBLOCK), int(EAGAIN)]
        return
      doAssert count > 0
      let pos = output.len
      output.setLen(pos + count)
      copyMem(addr output[pos], addr buf[0], count)

  proc exercise(rt: CpsRuntime, packedFirst: bool) =
    let loop = getEventLoop()
    var fds: array[2, cint]
    doAssert posix.socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, fds) == 0
    for fd in fds: setBlocking(SocketHandle(fd), false)
    let stream = newTcpStream(SocketHandle(fds[0]))
    let socket = SocketStream(stream)
    privateAccess(typeof(socket[]))
    var jobs: seq[Job]
    defer:
      rt.callbackDispatcher = nil
      stream.closeImmediately()
      discard posix.close(fds[1])
    var bytes = 4096.cint
    doAssert posix.setsockopt(stream.fd, posix.SOL_SOCKET, posix.SO_SNDBUF,
      addr bytes, posix.SockLen(sizeof(bytes))) == 0
    rt.callbackDispatcher = proc(job: sink Job) {.gcsafe.} =
      {.cast(gcsafe).}: jobs.add move(job)

    let head = "head\0"
    let before = repeat("old\0", 131072)
    let after = repeat("new\0", 131072)
    let oldBytes = head & before
    let newBytes = head & after
    var old, replacement, conflict: CpsVoidFuture
    if packedFirst:
      stream.startPackedWrite(unsafeAddr oldBytes[0], oldBytes.len, head.len, old)
    else:
      stream.startWritevBorrowed(head, unsafeAddr before[0], before.len, old)
    doAssert old != nil and not old.finished and socket.writer == old
    stream.startWritevBorrowed("conflict", nil, 0, conflict)
    doAssert conflict != nil and conflict.finished and conflict.hasError
    doAssert socket.writer == old
    old.cancel()
    doAssert old.isCancelled and jobs.len > 0
    doAssert socket.writer == old and not stream.isWriting()
    var prefix: string
    drain(fds[1], prefix)
    doAssert prefix.len > 0 and prefix.len < oldBytes.len
    doAssert oldBytes.startsWith(prefix)

    # No poll or cleanup delivery between cancellation and the new write.
    if packedFirst:
      stream.startWritevBorrowed(head, unsafeAddr after[0], after.len, replacement)
    else:
      stream.startPackedWrite(unsafeAddr newBytes[0], newBytes.len, head.len, replacement)
    doAssert replacement != nil and not replacement.finished
    doAssert socket.writer == replacement
    rt.callbackDispatcher = nil
    for job in jobs: job()
    doAssert stream.isWriting() and socket.writer == replacement
    var got: string
    for step in 0 ..< 100000:
      drain(fds[1], got)
      if replacement.finished and got.len == newBytes.len: break
      discard loop.poll()
    doAssert replacement.finished and not replacement.hasError
    doAssert got == newBytes and socket.writer == nil
    doAssert head & before == oldBytes and head & after == newBytes

  let rt = newCurrentThreadRuntime()
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  for useLocal in [false, true]:
    setLocalFutureDefault(useLocal)
    for packed in [false, true]:
      exercise(rt, packed)
      doAssert getEventLoop().userIoHandleCount() == 0
  echo "PASS replacing a finished writer before delayed cleanup"

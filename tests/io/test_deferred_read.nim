## A callback handed to a late custom dispatcher must target one read.
## Emulate an embedder which retains the callback and serially replays it
## on the same thread, after a second task has armed the same socket.
import cps/[runtime, eventloop, transform]
import cps/io/tcp

when defined(posix) and not defined(cpsSharedFuturesOnly):
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, read, close
  from std/nativesockets import setBlocking, SocketHandle

  proc readReady(s: TcpStream): CpsVoidFuture {.cps.} =
    await s.waitReadableFrame(1000)

  proc test() =
    var pair: array[2, cint]
    doAssert posix.socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
    setBlocking(SocketHandle(pair[0]), false)
    let stream = newTcpStream(SocketHandle(pair[0]))
    let loop = getEventLoop()
    let rt = loop.ownerRuntime
    let original = rt.callbackDispatcher
    doAssert original == nil
    defer:
      rt.callbackDispatcher = original
      stream.closeImmediately()
      discard posix.close(pair[1])
      discard loop.poll()

    var retained: proc() {.closure.}
    proc enqueue(job: sink proc() {.closure.}) {.gcsafe.} =
      {.cast(gcsafe).}:
        doAssert retained == nil
        retained = move(job)

    let first = readReady(stream)
    doAssert not first.finished
    rt.callbackDispatcher = enqueue
    var marker = 'a'
    doAssert posix.write(pair[1], addr marker, 1) == 1
    for attempt in 0 ..< 16:
      discard loop.poll()
      if retained != nil: break
    rt.callbackDispatcher = original
    doAssert retained != nil and not first.finished
    retained()
    doAssert first.finished and not first.hasError
    doAssert posix.read(pair[0], addr marker, 1) == 1 and marker == 'a'

    let second = readReady(stream)
    doAssert not second.finished
    retained()
    doAssert not second.finished and loop.userIoHandleCount() == 1
    marker = 'b'
    doAssert posix.write(pair[1], addr marker, 1) == 1
    runCps(second)
    doAssert posix.read(pair[0], addr marker, 1) == 1 and marker == 'b'
    retained()
    retained = nil
    discard loop.poll()
    doAssert loop.userIoHandleCount() == 0 and loop.pendingTimerCount() == 0

  test()

## A direct frame read on an active worker reactor must resume on both timer
## expiry and stream close. These owner-local paths do not use the external
## dispatcher retirement gate.
when defined(posix):
  import std/[atomics, monotimes, nativesockets, os, times]
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM
  import cps/mt
  import cps/transform
  import cps/io/[tcp, streams]

  type Pair = tuple[rx, mate: TcpStream]

  var armed, timedOut, closed, failures: Atomic[int]

  proc openPair(): Pair =
    var fds: array[2, cint]
    doAssert socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0
    setBlocking(SocketHandle(fds[0]), false)
    setBlocking(SocketHandle(fds[1]), false)
    result = (newTcpStream(SocketHandle(fds[0])),
              newTcpStream(SocketHandle(fds[1])))

  proc timeoutCase(rx, mate: TcpStream): CpsVoidFuture {.cps.} =
    defer:
      rx.closeImmediately()
      mate.closeImmediately()
    try:
      await rx.waitReadableFrame(5)
      discard failures.fetchAdd(1, moAcquireRelease)
    except streams.TimeoutError:
      timedOut.store(1, moRelease)

  proc closeCase(rx, mate: TcpStream): CpsVoidFuture {.cps.} =
    defer:
      rx.closeImmediately()
      mate.closeImmediately()
    try:
      await rx.waitReadableFrame(1000)
      discard failures.fetchAdd(1, moAcquireRelease)
    except streams.ConnectionClosedError:
      closed.store(1, moRelease)

  proc setup(worker: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      doAssert worker == 0 and currentWorkerId == 0 and
        getEventLoop().mtActive
      let timeoutPair = openPair()
      let closePair = openPair()
      let timeoutTask = timeoutCase(timeoutPair.rx, timeoutPair.mate)
      let closeTask = closeCase(closePair.rx, closePair.mate)
      doAssert not timeoutTask.finished and not closeTask.finished
      # Retain the output futures for the lifetime of this short fixture. The
      # frame-read registrations own their continuations until terminal
      # delivery, including in the failing implementation under test.
      GC_ref(timeoutTask)
      GC_ref(closeTask)
      armed.store(1, moRelease)
      closePair.rx.closeImmediately()

  let rt = newMultiThreadRuntime(numWorkers = 1)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.startMtIoShards(setup, 1)

  let limit = getMonoTime() + initDuration(seconds = 3)
  while (armed.load(moAcquire) == 0 or timedOut.load(moAcquire) == 0 or
         closed.load(moAcquire) == 0) and getMonoTime() < limit:
    sleep(1)

  shutdownMtRuntime(rt)
  doAssert armed.load(moAcquire) == 1
  doAssert timedOut.load(moAcquire) == 1,
    "worker frame-read timeout did not resume its continuation"
  doAssert closed.load(moAcquire) == 1,
    "worker frame-read close did not resume its continuation"
  doAssert failures.load(moAcquire) == 0
  echo "PASS: worker frame reads resume on timeout and close"
else:
  echo "SKIP: POSIX socketpair required"

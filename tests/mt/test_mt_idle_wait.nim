## Exercise both ppoll failure paths on a real, otherwise idle MT worker.
## The helper must honor a local wake, isolate an application exception,
## release its failed claim and then serve a later request normally.
import cps/io/tcp
when declared(watchReadyTcp) and sizeof(int) == 8 and
    (defined(gcc) or defined(clang)) and not defined(cpp):
  import std/[atomics, os, monotimes, times, nativesockets]
  import cps/[mt, transform]
  import cps/io/streams
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, read, close

  {.compile: "idle_wait_faults.c".}
  {.passL: "-Wl,--wrap=ppoll".}
  proc beginFault() {.importc: "cpsWaitFaultStart".}
  proc restore() {.importc: "cpsWaitFaultEnd".}
  proc occurrences(which: cint): cuint {.importc: "cpsWaitFaultCount".}

  var group = newReadyTcpGroup(2)
  var pairs: array[3, array[2, cint]]
  var worker {.threadvar.}: IdleTcpWorker
  var tasks {.threadvar.}: array[3, CpsVoidFuture]
  var originals {.threadvar.}: array[3, TcpStream]
  var received, retired, done: Atomic[int]
  var paused, resume, localFirst, localServed: Atomic[bool]

  template until(condition: untyped) =
    block:
      let limit = getMonoTime() + initDuration(seconds = 10)
      while not (condition):
        doAssert getMonoTime() < limit, astToStr(condition)
        sleep(1)

  proc consume(s: TcpStream): char =
    doAssert s.readIntoProc(s, addr result, 1) == 1

  proc awaitRead(s: TcpStream, n: int): CpsVoidFuture {.cps.} =
    try:
      await s.waitAtMessageBoundary()
      doAssert n == 2 and s.consume() == 'c'
      s.closeImmediately()
      localServed.store(true, moRelease)
    except ConnectionClosedError:
      doAssert n in 0 .. 1 and s.closed
      discard retired.fetchAdd(1, moRelease)

  proc available(): bool = true

  proc claim(s: TcpStream) =
    doAssert currentWorkerId == 1 and paused.load(moAcquire) and not resume.load(moAcquire)
    doAssert localFirst.load(moAcquire)
    case s.consume()
    of 'a':
      doAssert getEventLoop().stats.callbackErrors == 0
      doAssert received.fetchAdd(1, moAcquireRelease) == 0
      raise newException(ValueError, "application error after claiming the socket")
    of 'b':
      doAssert getEventLoop().stats.callbackErrors == 1
      var byte = 'y'
      doAssert posix.write(s.fd.cint, addr byte, 1) == 1
      s.closeImmediately()
      worker.close()
      worker = nil
      doAssert received.fetchAdd(1, moAcquireRelease) == 1
    else: doAssert false

  proc setup(id: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      worker = group.openIdleTcpWorker(id)
      if id == 0:
        # Even with no capacity for incoming claims, install the automatic
        # retirement watch. Manual endpoints drain with takeIdleTcp(false).
        worker.watchReadyTcp(1, proc(): bool = false, proc(s: TcpStream) = doAssert false)
        for i in 0 .. 2:
          let s = newTcpStream(SocketHandle(pairs[i][0]))
          originals[i] = s
          doAssert worker.enrollIdleTcp(s)
          tasks[i] = awaitRead(s, i)
      else:
        beginFault()
        worker.watchReadyTcp(8, available, claim)
        let other = newReadyTcpGroup(2).openIdleTcpWorker(1)
        for candidate in [worker, other]:
          var rejected = false
          try: candidate.watchReadyTcp(8, available, claim)
          except ValueError: rejected = true
          doAssert rejected
        other.close()

  proc sendOne(i: int, b: char) =
    var ch = b
    doAssert posix.write(pairs[i][1], addr ch, 1) == 1

  for p in pairs.mitems:
    doAssert posix.socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, p) == 0
    for fd in p: setBlocking(SocketHandle(fd), false)
  let rt = newMultiThreadRuntime(numWorkers = 2)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.startMtIoShards(setup)
  doAssert rt.pinnedCallbackDispatcher(0, proc() =
    paused.store(true, moRelease)
    until resume.load(moAcquire))
  until paused.load(moAcquire) and occurrences(1) > 0
  doAssert occurrences(0) == 1
  sendOne(0, 'a')
  # A local post has to rescue a worker whose ppoll is unavailable. The
  # ordinary local selector remains valid and has a scheduler wake pipe.
  doAssert rt.pinnedCallbackDispatcher(1, proc() =
    doAssert received.load(moAcquire) == 0
    restore()
    getEventLoop().scheduleCallback(proc() = localFirst.store(true, moRelease)))
  until received.load(moAcquire) == 1
  sendOne(1, 'b')
  until received.load(moAcquire) == 2
  doAssert occurrences(2) >= 2
  var reply: char
  doAssert posix.read(pairs[1][1], addr reply, 1) == 1 and reply == 'y'
  sendOne(2, 'c')
  resume.store(true, moRelease)
  until retired.load(moAcquire) == 2 and localServed.load(moAcquire)
  doAssert rt.pinnedCallbackDispatcher(0, proc() =
    for f in tasks: doAssert f.finished and not f.hasError
    worker.close()
    worker = nil
    reset(originals)
    reset(tasks)
    done.store(1, moRelease))
  until done.load(moAcquire) == 1
  rt.shutdownMtRuntime()
  for p in pairs:
    doAssert posix.read(p[1], addr reply, 1) == 0
    discard posix.close(p[1])
  echo "PASS: interrupted and refused ppoll, local wake, handler error, later claim and clean detach"
else:
  echo "SKIP: 64-bit Linux epoll with a C compiler and linker wrapping required"

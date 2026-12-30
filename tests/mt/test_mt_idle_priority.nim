## A nested synchronous wait must not steal peer work. Once back at the
## outer park, an idle peer can claim input already selected by the owner.
import cps/io/tcp
when declared(watchReadyTcp):
  import std/[atomics, monotimes, nativesockets, os, times]
  from std/importutils import privateAccess
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, close
  import cps/[mt, transform]
  import cps/io/streams
  from cps/eventloop {.all.} as implementation import fillReady
  from cps/private/socket_selector import fd

  var group = newReadyTcpGroup(2, slotsPerWorker = 1)
  var pair: array[2, cint]
  var worker {.threadvar.}: IdleTcpWorker
  var pending {.threadvar.}: CpsVoidFuture
  var phase, stopped: Atomic[int]
  var selected, retired: Atomic[bool]

  template until(condition: untyped) =
    block:
      let deadline = getMonoTime() + initDuration(seconds = 10)
      while not (condition):
        doAssert getMonoTime() < deadline, astToStr(condition)
        sleep(1)

  proc park(client: TcpStream): CpsVoidFuture {.cps.} =
    try:
      await client.waitAtMessageBoundary()
      doAssert false, "late callback retained a transferred registration"
    except ConnectionClosedError:
      doAssert currentWorkerId == 0 and client.closed
      retired.store(true, moRelease)

  proc available(): bool =
    doAssert phase.load(moAcquire) notin [1, 2]
    true

  proc receive(s: TcpStream) =
    doAssert currentWorkerId == 1 and phase.load(moAcquire) == 3
    var b: char
    doAssert s.readIntoProc(s, addr b, 1) == 1 and b == 'x'
    s.closeImmediately()
    phase.store(4, moRelease)

  proc setup(id: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      worker = group.openIdleTcpWorker(id)
      if id == 0:
        let client = newTcpStream(SocketHandle(pair[0]))
        doAssert worker.enrollIdleTcp(client)
        pending = park(client)
      else:
        worker.watchReadyTcp(1, available, receive)

  proc freezeAfterSelection() =
    let loop = getEventLoop()
    privateAccess(typeof(loop[]))
    discard loop.poll()
    doAssert loop.pendingEvents == 0
    var b = 'x'
    doAssert posix.write(pair[1], addr b, 1) == 1
    let n = loop.fillReady(0'i64, 32)
    var found = false
    for i in 0 ..< n:
      if loop.readyEvents[][i].fd == pair[0].int: found = true
    doAssert found
    selected.store(true, moRelease)
    until phase.load(moAcquire) == 4
    doAssert not retired.load(moAcquire)

  proc nestedWait() =
    pending = newCpsVoidFuture()
    phase.store(1, moRelease)
    runCps(pending)
    phase.store(2, moRelease)
    getEventLoop().scheduleCallback(proc() =
      doAssert phase.load(moAcquire) == 2
      phase.store(3, moRelease))

  proc finish() =
    doAssert pending.finished and not pending.hasError
    worker.close()
    worker = nil
    pending = nil
    discard stopped.fetchAdd(1, moRelease)

  doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
  for s in pair: SocketHandle(s).setBlocking(false)
  let rt = newMultiThreadRuntime(numWorkers = 2)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.startMtIoShards(setup)
  doAssert rt.pinnedCallbackDispatcher(1, nestedWait)
  until phase.load(moAcquire) == 1
  doAssert rt.pinnedCallbackDispatcher(0, freezeAfterSelection)
  until selected.load(moAcquire)
  doAssert rt.pinnedCallbackDispatcher(1, proc() =
    doAssert phase.load(moAcquire) == 1
    pending.complete())
  until retired.load(moAcquire)
  for id in 0 .. 1: doAssert rt.pinnedCallbackDispatcher(id, finish)
  until stopped.load(moAcquire) == 2
  rt.shutdownMtRuntime()
  discard posix.close(pair[1])
  echo "PASS: local work and nested wait precede service of a peer's selected socket"
else:
  echo "SKIP: native Linux selector required"

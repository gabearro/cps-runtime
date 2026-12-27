## A scheduler or embedder may save a job. Deliveries here are serial, on
## the registering thread. An old job cannot consume a new use of the slot.
## Use -d:cpsReplayTurnOnly or -d:cpsReplaySocketOnly to isolate a control.
import cps/[runtime, eventloop, transform]

type SavedJob = proc() {.closure.}

when defined(posix) and not defined(cpsReplayTurnOnly) and
    not defined(cpsSharedFuturesOnly):
  import cps/io/tcp
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, read, close
  from std/nativesockets import setBlocking, SocketHandle

  proc awaitRead(s: TcpStream): CpsVoidFuture {.cps.} =
    await s.waitReadableFrame(5000)

  proc checkRead() =
    var pair: array[2, cint]
    doAssert posix.socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
    setBlocking(SocketHandle(pair[0]), false)
    let stream = newTcpStream(SocketHandle(pair[0]))
    let loop = getEventLoop()
    let rt = loop.ownerRuntime
    let original = rt.callbackDispatcher
    doAssert original == nil and rt.flavor == rfCurrentThread
    defer:
      rt.callbackDispatcher = original
      stream.closeImmediately()
      discard posix.close(pair[1])
      discard loop.poll()

    var queued: SavedJob
    proc save(job: sink SavedJob) {.gcsafe.} =
      {.cast(gcsafe).}:
        doAssert queued == nil
        queued = move(job)

    proc queueRead(value: char): SavedJob =
      # Install the hook after the direct read is already armed.
      rt.callbackDispatcher = save
      defer: rt.callbackDispatcher = original
      var marker = value
      doAssert posix.write(pair[1], addr marker, 1) == 1
      for attempt in 0 ..< 16:
        discard loop.poll()
        if queued != nil: break
      doAssert queued != nil
      result = move(queued)

    var marker: char
    let first = awaitRead(stream)
    doAssert not first.finished
    let old = queueRead('a')
    doAssert not first.finished
    old()
    doAssert first.finished and not first.hasError
    doAssert posix.read(pair[0], addr marker, 1) == 1 and marker == 'a'

    # The next event has fired, but only its own job can deliver it.
    let second = awaitRead(stream)
    doAssert not second.finished
    let fresh = queueRead('b')
    doAssert not second.finished
    old()
    doAssert not second.finished
    fresh()
    doAssert second.finished and not second.hasError
    doAssert posix.read(pair[0], addr marker, 1) == 1 and marker == 'b'

    # Also replay before any readiness, then allow normal inline delivery.
    let third = awaitRead(stream)
    old()
    fresh()
    doAssert not third.finished and loop.userIoHandleCount() == 1
    marker = 'c'
    doAssert posix.write(pair[1], addr marker, 1) == 1
    for attempt in 0 ..< 16:
      discard loop.poll()
      if third.finished: break
    doAssert third.finished and not third.hasError
    doAssert posix.read(pair[0], addr marker, 1) == 1 and marker == 'c'
    old()
    fresh()
    discard loop.poll()
    doAssert loop.userIoHandleCount() == 0 and loop.pendingTimerCount() == 0

  checkRead()
  echo "PASS: retained socket deliveries"

when compileOption("threads") and not defined(cpsReplaySocketOnly) and
    not defined(cpsSharedFuturesOnly):
  import cps/mt

  type
    FirstAction = enum decline, acceptLater, runAndDecline
    Progress = ref object
      steps: int

  proc advance(p: Progress): CpsVoidFuture {.cps.} =
    await nextReactorTurn()
    inc p.steps
    await nextReactorTurn()
    inc p.steps

  proc checkTurns(action: FirstAction) =
    let rt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
    let loop = getEventLoop()
    doAssert loop.mtActive and loop.isCurrentThreadOwner()
    doAssert isSchedulerWorker and localFutureDefaultEnabled()
    let p = Progress()
    let task = advance(p)
    doAssert not task.finished and p.steps == 0

    # Replace the worker hook between registration and dispatch. The
    # fallback for a declined job can rearm the same slot immediately.
    var original = move(rt.pinnedCallbackDispatcher)
    defer: rt.pinnedCallbackDispatcher = move(original)
    var jobs: seq[SavedJob]
    rt.pinnedCallbackDispatcher = proc(worker: int, cb: sink SavedJob): bool {.gcsafe.} =
      {.cast(gcsafe).}:
        doAssert worker == currentWorkerId
        jobs.add cb
        if jobs.len == 1:
          if action == runAndDecline: cb()
          return action == acceptLater
        return true

    for attempt in 0 ..< 16:
      discard loop.poll()
      if jobs.len > 0: break
    doAssert jobs.len > 0
    let old = jobs[0]
    if action == acceptLater:
      doAssert p.steps == 0 and not task.finished
      old()
    doAssert p.steps == 1 and not task.finished
    for attempt in 0 ..< 16:
      if jobs.len >= 2: break
      discard loop.poll()
    doAssert jobs.len == 2 and p.steps == 1 and not task.finished
    let fresh = jobs[1]
    old()
    doAssert p.steps == 1 and not task.finished
    fresh()
    doAssert task.finished and not task.hasError and p.steps == 2
    old()
    fresh()
    doAssert jobs.len == 2 and p.steps == 2
    jobs.setLen(0)

  proc exercise(shard: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      doAssert shard == 0
      for action in FirstAction:
        checkTurns(action)

  proc testWorker() =
    let rt = newMultiThreadRuntime(numWorkers = 1, pinWorkers = false)
    setMainRuntime(rt)
    setCurrentRuntime(rt)
    try:
      rt.startMtIoShards(exercise)
    finally:
      rt.shutdownMtRuntime()

  testWorker()
  echo "PASS: retained nextReactorTurn deliveries"

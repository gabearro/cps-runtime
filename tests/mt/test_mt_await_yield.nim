## The direct form and the shared future both yield twice through the
## worker FIFO. The reactor remains free to service timers and I/O.
import std/[atomics, os, monotimes, times]
import cps/mt
import cps/transform

type Log = ref object
  stage, delivered, cleanups, returned, handled: int
  steps: seq[int]

var done, custom: Atomic[int]
var failure: Atomic[bool]

proc later(log: Log, token: int): CpsFuture[int] {.cps.} =
  let owner = currentWorkerId
  let thread = getThreadId()
  defer: inc log.cleanups
  await cpsYield()
  doAssert owner == currentWorkerId and thread == getThreadId()
  if token < 0: raise newException(ValueError, "declined")
  log.steps.add token
  inc log.returned
  return token

proc stored(log: Log): CpsVoidFuture {.cps.} =
  let pending: CpsVoidFuture = cpsYield()
  doAssert pending != nil and not pending.finished
  pending.addCallback(proc() = inc log.delivered)
  await pending
  doAssert pending.finished and not pending.hasError

proc queueMarker(log: Log) =
  doAssert deferCurrentWorker(proc() =
    doAssert log.stage == 0
    log.stage = 1
    doAssert deferCurrentWorker(proc() =
      doAssert log.stage == 1
      log.stage = 2))

proc noDefer(log: Log): CpsVoidFuture {.cps.} =
  await cpsYield()
  inc log.returned

proc exercise(): CpsVoidFuture {.cps.} =
  let log = Log()
  queueMarker(log)
  await cpsYield()
  doAssert log.stage == 2, "resume overtook an older worker callback"
  await stored(log)
  await cpsYield()
  doAssert log.delivered == 1
  let middle = noDefer(log)
  # This command arrives between the yield and its continuation.
  doAssert deferCurrentWorker(proc() = middle.cancel())
  await cpsYield()
  doAssert middle.isCancelled and log.returned == 0
  let dropped = later(log, 1000)
  doAssert not dropped.finished
  dropped.cancel()
  await cpsYield()
  doAssert dropped.isCancelled and log.cleanups == 1 and log.returned == 0
  try:
    discard await later(log, -1)
    doAssert false
  except ValueError as err:
    doAssert err.msg == "declined"
    inc log.handled
  doAssert log.handled == 1 and log.cleanups == 2
  # The first queued delivery returns its slot before resuming the frame.
  # Cross the local inbox capacity with many independently pending frames.
  var work: seq[CpsFuture[int]]
  for i in 0 ..< 130:
    work.add later(log, i)
  for i in 0 ..< work.len:
    let value = await work[i]
    doAssert value == i
  doAssert log.steps.len == work.len and log.cleanups == work.len + 2
  for i in 0 ..< work.len: doAssert log.steps[i] == i
  for i in 0 ..< 500:
    await cpsYield()
    if i mod 31 == 0: await nextReactorTurn()
    doAssert currentWorkerId == currentIoShardId

proc once(): CpsFuture[int] {.cps.} =
  await cpsYield()
  return 42

proc inlineValue(): CpsPoll[int] {.cps.} =
  await cpsYield()
  return 42

proc catchDispatcher(): CpsPoll[int] {.cps.} =
  try:
    await cpsYield()
  except ValueError as err:
    doAssert err.msg == "dispatcher error"
    return 17
  return 0

proc callsAlias(action: proc(): CpsVoidFuture): CpsPoll[int] {.cps.} =
  await action()
  return 9

proc raisingDispatcher(cb: sink proc() {.closure,gcsafe.}) {.gcsafe.} =
  raise newException(ValueError, "dispatcher error")

proc inlineCompletion(cb: sink proc() {.closure,gcsafe.}) {.gcsafe.} =
  discard custom.fetchAdd(1, moAcquireRelease)
  cb()

proc start(index: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    let future = exercise()
    doAssert not future.finished
    future.addCallback(proc() =
      if future.hasError:
        echo future.getError().msg
        failure.store(true, moRelease)
      discard done.fetchOr(1 shl index, moAcquireRelease))

proc finished(n: int) =
  let stop = getMonoTime() + initDuration(seconds = 15)
  while done.load(moAcquire) != n:
    doAssert getMonoTime() < stop
    sleep(1)
  doAssert not failure.load(moAcquire)

proc hooked(index: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    let answer = once()
    doAssert answer.finished and answer.read() == 42
    done.store(1, moRelease)

proc acrossDispatch(index: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    let runtimePtr = currentRuntimePointer()
    let rt {.cursor.} = cast[CpsRuntime](runtimePtr)
    let before = getRuntimeStats()
    let response = once()
    doAssert not response.finished
    when defined(cpsRuntimeStats) and not defined(cpsSharedFuturesOnly):
      doAssert getRuntimeStats().callbacksRegistered == before.callbacksRegistered
    # Worker setup is complete. There is only one worker. This changes
    # the delivery hook before the scheduled completion runs.
    var old = move(rt.pinnedCallbackDispatcher)
    doAssert rt.pinnedCallbackDispatcher == nil
    response.addCallback(proc() =
      let origin {.cursor.} = cast[CpsRuntime](runtimePtr)
      origin.pinnedCallbackDispatcher = move(old)
      when defined(cpsRuntimeStats) and not defined(cpsSharedFuturesOnly):
        # Only the public response callback belongs to a future. A
        # direct worker yield should consume neither registration nor fire.
        let after = getRuntimeStats()
        doAssert after.callbacksRegistered == before.callbacksRegistered + 1
        doAssert after.callbacksFired == before.callbacksFired + 1
      doAssert response.read() == 42
      done.store(1, moRelease))

when not defined(cpsSharedFuturesOnly):
  proc twoTurns(log: Log, firstReactor: bool): CpsVoidFuture {.cps.} =
    if firstReactor:
      await nextReactorTurn()
    else:
      await cpsYield()
    inc log.returned
    await cpsYield()
    inc log.returned

  proc replayHook(index: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      let ptrOwner = currentRuntimePointer()
      let rt {.cursor.} = cast[CpsRuntime](ptrOwner)
      let log = Log()
      let answer = twoTurns(log, custom.load(moAcquire) == 1)
      doAssert not answer.finished and log.returned == 0
      var saved = move(rt.pinnedCallbackDispatcher)
      # A replacement is installed after the first enqueue. It restores
      # the normal delivery route before running a retained job twice.
      rt.pinnedCallbackDispatcher = proc(worker: int,
          cb: sink proc() {.closure.}): bool {.gcsafe.} =
        {.cast(gcsafe).}:
          let owner {.cursor.} = cast[CpsRuntime](ptrOwner)
          doAssert worker == currentWorkerId
          let retain = owner.pinnedCallbackDispatcher
          owner.pinnedCallbackDispatcher = move(saved)
          cb()
          doAssert log.returned == 1
          cb()
          doAssert log.returned == 1, "replayed delivery consumed the next turn"
          doAssert retain != nil
          return true
      answer.addCallback(proc() =
        doAssert log.returned == 2 and not answer.hasError
        done.store(1, moRelease))

  for firstReactor in 0 .. 1:
    let rt = newMultiThreadRuntime(numWorkers = 1)
    setMainRuntime(rt)
    setCurrentRuntime(rt)
    done.store(0, moRelease)
    custom.store(firstReactor, moRelease)
    rt.startMtIoShards(replayHook)
    finished(1)
    rt.shutdownMtRuntime()
  custom.store(0, moRelease)
  done.store(0, moRelease)

block:
  let rt = newMultiThreadRuntime(numWorkers = 3, maxSchedulerQueue = 4)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.startMtIoShards(start)
  finished(7)
  rt.shutdownMtRuntime()

block:
  let rt = newMultiThreadRuntime(numWorkers = 1)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.yieldDispatcher = inlineCompletion
  done.store(0, moRelease)
  rt.startMtIoShards(hooked)
  finished(1)
  doAssert custom.load(moAcquire) == 1
  rt.shutdownMtRuntime()

block:
  let rt = newMultiThreadRuntime(numWorkers = 1)
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  done.store(0, moRelease)
  rt.startMtIoShards(acrossDispatch)
  finished(1)
  rt.shutdownMtRuntime()

block:
  let rt = newCurrentThreadRuntime()
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  rt.yieldDispatcher = inlineCompletion
  let ready = once()
  doAssert ready.finished and ready.read() == 42
  doAssert custom.load(moAcquire) == 2
  let poll = inlineValue()
  doAssert poll.future == nil and poll.value == 42
  doAssert custom.load(moAcquire) == 3
  let directCall = callsAlias(cpsYield)
  doAssert directCall.future == nil and directCall.value == 9
  doAssert custom.load(moAcquire) == 4
  rt.yieldDispatcher = raisingDispatcher
  let caught = catchDispatcher()
  doAssert caught.future == nil and caught.value == 17
  rt.yieldDispatcher = nil
  let ordinary = once()
  doAssert not ordinary.finished
  doAssert runCps(ordinary) == 42

echo "PASS: direct yields preserve FIFO, custom dispatch, defers, ownership and public futures"

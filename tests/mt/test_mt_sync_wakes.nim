## A worker can own the future while other loops are driving runCps.
## Each blocked selector needs its own wake. Timers bound regressions so
## a missed notification produces an assertion instead of hanging the suite.
import cps/mt
import std/[atomics, os]

type Outcome = enum value, signal, failed, cancelled

var
  answer: CpsFuture[int]
  outer, inner: CpsVoidFuture
  started, returned, expired: Atomic[int]
  outcome: Outcome

proc prepare(worker: int) {.gcsafe.} =
  if worker != 0: return
  {.cast(gcsafe).}:
    answer = newCpsFuture[int]()
    outer = newCpsVoidFuture()
    inner = newCpsVoidFuture()
    answer.ensureShared()
    outer.ensureShared()
    inner.ensureShared()

proc releaseFutures(worker: int) {.gcsafe.} =
  if worker != 0: return
  {.cast(gcsafe).}:
    if outcome == failed: doAssert outer.getError() of ValueError
    answer = nil
    outer = nil
    inner = nil

proc markStarted() =
  discard started.fetchAdd(1, moAcquireRelease)

proc timeout() =
  discard expired.fetchAdd(1, moAcquireRelease)

proc drive() {.gcsafe.} =
  {.cast(gcsafe).}:
    let loop = getEventLoop()
    loop.registerTimer(0, markStarted)
    let guard = loop.registerTimer(2000, timeout)
    if outcome == value:
      doAssert runCps(answer) == 81
    else:
      runCps(outer)
      case outcome
      of signal: doAssert outer.finished and not outer.hasError
      of cancelled: doAssert outer.isCancelled
      of failed:
        # Keep the exception reference on the owning worker under ARC
        # and ORC. Other drivers can observe the published state.
        doAssert outer.hasError and not outer.isCancelled
        when compileOption("gc", "atomicArc"):
          doAssert outer.getError() of ValueError
      else: discard
    guard.cancel()
    discard returned.fetchAdd(1, moAcquireRelease)

proc settle() {.gcsafe.} =
  {.cast(gcsafe).}:
    for i in 0 ..< 1000:
      if started.load(moAcquire) == 3: break
      sleep(1)
    doAssert started.load(moAcquire) == 3
    sleep(10) # Allow an idle iteration after the ready callbacks.
    case outcome
    of value: answer.complete(81)
    of signal: outer.complete()
    of failed: outer.fail(newException(ValueError, "test"))
    of cancelled: outer.cancel()

let loop = initMtRuntime(numWorkers = 3, pinWorkers = false)
let rt = currentRuntime().runtime
for kind in Outcome:
  outcome = kind
  started.store(0, moRelaxed)
  returned.store(0, moRelaxed)
  rt.startMtIoShards(prepare)
  doAssert rt.pinnedCallbackDispatcher(1, drive)
  doAssert rt.pinnedCallbackDispatcher(2, drive)
  doAssert rt.pinnedCallbackDispatcher(0, settle)
  drive()
  for i in 0 ..< 3000:
    if returned.load(moAcquire) == 3: break
    sleep(1)
  doAssert returned.load(moAcquire) == 3
  doAssert expired.load(moAcquire) == 0
  rt.startMtIoShards(releaseFutures)

outcome = signal
rt.startMtIoShards(prepare)
var resumed = false
let guard = loop.registerTimer(2000, timeout)
loop.registerTimer(0, proc() =
  let innerGuard = loop.registerTimer(1000, timeout)
  doAssert rt.pinnedCallbackDispatcher(0, proc() {.gcsafe.} =
    {.cast(gcsafe).}:
      sleep(10)
      inner.complete())
  runCps(inner)
  innerGuard.cancel()
  resumed = true
  doAssert rt.pinnedCallbackDispatcher(0, proc() {.gcsafe.} =
    {.cast(gcsafe).}:
      sleep(10)
      outer.complete()))
runCps(outer)
guard.cancel()
doAssert resumed and outer.finished and expired.load(moAcquire) == 0
rt.startMtIoShards(releaseFutures)
loop.shutdownMtRuntime()
echo "PASS: simultaneous and nested synchronous waits on distinct loops"

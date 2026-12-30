## An exception raised by an await accessor belongs to the enclosing try,
## whether the source was ready or completed after registering a callback.
import cps/runtime except hasError
from cps/runtime as native import nil
import cps/transform

type
  Reading = object
    value: int
  Resolution = enum success, hookRaises, sourceFails
  Delivery = enum ready, inlineCallback, queuedCallback, cancelWhileQueued
  Job = proc() {.closure.}

# Each case runs to completion on this thread. Count calls independently
# from the returned result so duplicate probes and replay are observable.
var checks, reads, catches, successes, failures: int
var raiseOnAccess: bool
var queued: Job

template hasError[T](f: CpsFuture[T]): bool =
  native.hasError(f)

proc read(f: CpsFuture[Reading]): int =
  inc reads
  if raiseOnAccess: raise newException(ValueError, "read")
  f.readBorrowed().value

proc hasError(f: CpsVoidFuture): bool =
  inc checks
  if raiseOnAccess: raise newException(ValueError, "probe")
  native.hasError(f)

proc consumeValue(f: CpsFuture[Reading]): CpsFuture[int] {.cps.} =
  try:
    let value = await f
    inc successes
    return value
  except ValueError as err:
    inc catches
    if err.msg == "read": return 42
    if err.msg == "source": return 43
    return -1

proc consumeSignal(f: CpsVoidFuture): CpsFuture[int] {.cps.} =
  try:
    await f
    inc successes
    return 41
  except ValueError as err:
    inc catches
    if err.msg == "probe": return 42
    if err.msg == "source": return 43
    return -1

proc enqueue(cb: sink Job) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert queued == nil
    queued = move(cb)

proc verify(ok: bool, label, detail: string) =
  if not ok:
    inc failures
    echo "FAIL ", label, " ", detail

proc exercise(rt: CpsRuntime, local, signal: bool, mode: Resolution, delivery: Delivery) =
  let label = "local=" & $local & " signal=" & $signal & " " & $mode & " " & $delivery
  let deferred = delivery in {queuedCallback, cancelWhileQueued}
  doAssert queued == nil
  if deferred: rt.callbackDispatcher = enqueue
  else: rt.callbackDispatcher = nil
  checks = 0
  reads = 0
  catches = 0
  successes = 0
  raiseOnAccess = mode == hookRaises
  let value = newCpsFuture[Reading]()
  let event = newCpsVoidFuture()
  template resolve() =
    if signal:
      if mode == sourceFails: event.fail(newException(ValueError, "source"))
      else: event.complete()
    else:
      if mode == sourceFails: value.fail(newException(ValueError, "source"))
      else: value.complete(Reading(value: 41))

  if delivery == ready: resolve()
  let answer = if signal: consumeSignal(event) else: consumeValue(value)
  if delivery != ready:
    verify(not answer.finished and checks == 0 and reads == 0, label, "premature access")
    resolve()
  if deferred:
    doAssert queued != nil, label
    verify(not answer.finished and checks == 0 and reads == 0, label, "ran before delivery")
    if delivery == cancelWhileQueued: answer.cancel()
    let job = move(queued)
    for attempt in 0 .. 1:
      try:
        job()
      except CatchableError as err:
        verify(false, label, "callback escaped on delivery " & $attempt & " " & err.msg)
    doAssert queued == nil, label

  verify(answer.finished, label, "output left pending")
  if delivery == cancelWhileQueued:
    verify(answer.isCancelled, label, "lost cancellation")
    verify(reads == 0 and checks == 0 and successes == 0 and catches == 0, label, "resumed after cancellation")
    return
  verify(checks == ord(signal), label, "probe count " & $checks)
  verify(reads == ord(not signal and mode != sourceFails), label, "read count " & $reads)
  verify(successes == ord(mode == success), label, "success count " & $successes)
  verify(catches == ord(mode != success), label, "catch count " & $catches)
  if answer.finished:
    let err = answer.getError()
    if err != nil: verify(false, label, "uncaught " & err.msg)
    else:
      let expected = case mode
        of success: 41
        of hookRaises: 42
        of sourceFails: 43
      verify(answer.read() == expected, label, "unexpected return")

var returned, cleanups: int

proc returnGrant(source: PermitSource) =
  inc returned

proc consumeGranted(f: CpsVoidFuture): CpsFuture[int] {.cps.} =
  defer:
    inc cleanups
  try:
    await f
    return 40
  except ValueError:
    return 42

proc grantCases(rt: CpsRuntime) =
  rt.callbackDispatcher = nil
  for immediate in [false, true]:
    for reject in [false, true]:
      raiseOnAccess = reject
      checks = 0
      cleanups = 0
      returned = 0
      let grant = newCpsVoidFuture()
      template publish() =
        grant.grantPermit(PermitSource(returnPermit: returnGrant))
        grant.completeHandoff()
      doAssert grant.tryClaimHandoff()
      if immediate: publish()
      let resultFuture = consumeGranted(grant)
      if not immediate: publish()
      verify(resultFuture.finished and resultFuture.getError() == nil,
             "grant", "completion failed")
      if resultFuture.finished and resultFuture.getError() == nil:
        verify(resultFuture.read() == (if reject: 42 else: 40), "grant", "return")
      verify(checks == 1 and cleanups == 1, "grant", "access and cleanup count")
      verify(returned == ord(reject), "grant", "grant must be returned only on rejection")

proc checkQueuedGrant(rt: CpsRuntime) =
  # Resolve the source with a grant, then cancel its consumer before
  # running the queued delivery. Deferred cleanup may have claimed the
  # frame already. Either path returns the grant exactly once.
  for withCleanup in [false, true]:
    rt.callbackDispatcher = nil
    checks = 0
    returned = 0
    cleanups = 0
    raiseOnAccess = true
    let grant = newCpsVoidFuture()
    doAssert grant.tryClaimHandoff()
    let owner = if withCleanup: consumeGranted(grant) else: consumeSignal(grant)
    doAssert not owner.finished and checks == 0
    rt.callbackDispatcher = enqueue
    grant.grantPermit(PermitSource(returnPermit: returnGrant))
    grant.completeHandoff()
    let deliver = move(queued)
    doAssert deliver != nil and returned == 0
    rt.callbackDispatcher = nil
    owner.cancel()
    doAssert owner.isCancelled and cleanups == ord(withCleanup)
    deliver()
    deliver()
    doAssert returned == 1 and checks == 0 and cleanups == ord(withCleanup)
    doAssert owner.isCancelled and queued == nil

proc resumeCatch(source: CpsFuture[Reading], gate: CpsFuture[int]): CpsPoll[int] {.cps.} =
  try:
    try:
      let value = await source
      return value
    except ValueError as fault:
      let delta = await gate
      if fault.msg != "read": return -1
      return 40 + delta
  except IOError:
    return 17

proc checkNested() =
  raiseOnAccess = true
  for eager in [false, true]:
    for again in [false, true]:
      reads = 0
      let source = newCpsFuture[Reading]()
      let gate = newCpsFuture[int]()
      if eager: source.complete(Reading(value: 41))
      let output = resumeCatch(source, gate).asFuture()
      if not eager: source.complete(Reading(value: 41))
      doAssert not output.finished and reads == 1
      if again: gate.fail(newException(IOError, "nested"))
      else: gate.complete(2)
      doAssert output.read() == (if again: 17 else: 42)
      doAssert reads == 1

proc uncaught(signal: CpsVoidFuture): CpsFuture[int] {.cps.} =
  await signal
  return 42

proc checkUncaught() =
  raiseOnAccess = true
  for immediate in [false, true]:
    checks = 0
    let f = newCpsVoidFuture()
    if immediate: f.complete()
    let output = uncaught(f)
    if not immediate: f.complete()
    doAssert output.finished and output.getError() of ValueError
    doAssert output.getError().msg == "probe" and checks == 1

proc runCases() =
  let previous = tryCurrentRuntime().runtime
  let defaultLocal = localFutureDefaultEnabled()
  let rt = newCurrentThreadRuntime()
  setCurrentRuntime(rt)
  try:
    for local in [true, false]:
      setLocalFutureDefault(local)
      grantCases(rt)
      checkQueuedGrant(rt)
      checkNested()
      checkUncaught()
      for signal in [false, true]:
        for mode in Resolution:
          for delivery in Delivery:
            exercise(rt, local, signal, mode, delivery)
  finally:
    rt.callbackDispatcher = nil
    setLocalFutureDefault(defaultLocal)
    setCurrentRuntime(previous)

runCases()
doAssert failures == 0, $failures & " delayed hook checks failed"
echo "PASS delayed and ready await hooks, cancellation and serial replay"

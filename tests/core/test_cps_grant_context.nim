## A skipped acquisition may give its permit to another waiter inline.
## That waiter must see the delivering caller's current exception, just
## as it would if the cancelled owner had never been entered.
import cps/[runtime, transform]

type
  Job = proc() {.closure.}
  Grant = ref object of PermitSource
    signal: CpsVoidFuture
    actual, notified: ref Exception
    count, cleanup: int

var queued: Job

proc park(job: sink Job) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert queued == nil
    queued = move(job)

proc sees(expected: ref Exception): bool = getCurrentException() == expected

proc giveBack(source: PermitSource) =
  let grant = Grant(source)
  inc grant.count
  grant.actual = getCurrentException()
  grant.signal.complete()

proc skipped(first, gate: CpsVoidFuture): CpsVoidFuture {.cps.} =
  try:
    await first
  except ValueError:
    doAssert sees(first.getError())
    await gate
    doAssert false

proc skippedCleanup(first, gate: CpsVoidFuture, grant: Grant): CpsVoidFuture {.cps.} =
  defer: inc grant.cleanup
  try:
    await first
  except ValueError:
    doAssert sees(first.getError())
    await gate
    doAssert false

proc exercise(local, cleanup, delivering: bool): bool =
  setLocalFutureDefault(local)
  let rt = newCurrentThreadRuntime()
  setCurrentRuntime(rt)
  let grant = Grant(returnPermit: giveBack, signal: newCpsVoidFuture())
  grant.signal.addCallback(proc() = grant.notified = getCurrentException())
  let gate = newCpsVoidFuture()
  doAssert gate.tryClaimHandoff()
  let first = failedVoidFuture(newException(ValueError, "caught"))
  let output = if cleanup: skippedCleanup(first, gate, grant) else: skipped(first, gate)
  doAssert not output.finished
  rt.callbackDispatcher = park
  gate.grantPermit(grant)
  gate.completeHandoff()
  rt.callbackDispatcher = nil
  let deliver = move(queued)
  doAssert deliver != nil and grant.count == 0
  output.cancel()
  doAssert output.isCancelled and grant.cleanup == ord(cleanup)
  var expected: ref Exception
  if delivering:
    try:
      raise newException(IOError, "caller")
    except IOError as active:
      expected = active
      deliver()
      deliver()
      doAssert getCurrentException() == active
  else:
    deliver()
    deliver()
  doAssert getCurrentException() == nil
  doAssert grant.count == 1 and grant.signal.finished and queued == nil
  doAssert output.isCancelled and grant.cleanup == ord(cleanup)
  result = grant.actual == expected and grant.notified == expected
  if not result:
    echo "FAIL grant return context, local=", local, " cleanup=", cleanup,
         " delivering=", delivering, " dispatcher=", grant.actual == expected,
         " waiter=", grant.notified == expected
  setCurrentRuntime(nil)

let oldMode = localFutureDefaultEnabled()
let oldRuntime = tryCurrentRuntime().runtime
var failures = 0
try:
  for local in [false, true]:
    for cleanup in [false, true]:
      for delivering in [false, true]:
        if not exercise(local, cleanup, delivering): inc failures
finally:
  setCurrentRuntime(oldRuntime)
  setLocalFutureDefault(oldMode)
doAssert failures == 0, $failures & " returns ran in the wrong handler"
echo "PASS exception context on skipped grant delivery"

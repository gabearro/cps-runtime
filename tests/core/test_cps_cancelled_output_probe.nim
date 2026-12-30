## An overload for the awaited source must not intercept the state
## machine's own cancellation check and prevent returning a grant.
import cps/runtime except finished
from cps/runtime as native import nil
import cps/transform

var probes, cancelledProbes, returned, entered: int

proc finished(f: CpsVoidFuture): bool =
  inc probes
  if f.isCancelled:
    inc cancelledProbes
    raise newException(ValueError, "cancelled probe")
  native.finished(f)

proc giveBack(source: PermitSource) =
  inc returned

proc consume(gate: CpsVoidFuture): CpsVoidFuture {.cps.} =
  await gate
  inc entered

proc exercise() =
  probes = 0
  cancelledProbes = 0
  returned = 0
  entered = 0
  let gate = newCpsVoidFuture()
  doAssert gate.tryClaimHandoff()
  let output = consume(gate)
  doAssert not native.finished(output) and probes > 0
  output.cancel()
  gate.grantPermit(PermitSource(returnPermit: giveBack))
  gate.completeHandoff()
  doAssert output.isCancelled and entered == 0
  doAssert returned == 1 and cancelledProbes == 0,
    "returns=" & $returned & " cancelled probes=" & $cancelledProbes
  doAssert probes == 1, "only the source should be probed"

let original = localFutureDefaultEnabled()
try:
  for local in [true, false]:
    setLocalFutureDefault(local)
    exercise()
finally:
  setLocalFutureDefault(original)
echo "PASS cancellation bypasses source readiness overloads"

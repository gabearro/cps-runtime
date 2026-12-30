## An acquired permit belongs to user code only after the await completes.
## Test separate custom operations with the native status check unchanged.
import cps/runtime except finished, read
from cps/runtime as native import nil
import cps/transform

type Access = enum accept, rejectReady, rejectRead
var access: Access
var returned, reads, failures: int

template finished[T](f: CpsFuture[T]): bool = native.finished(f)
template read[T](f: CpsFuture[T]): T = native.read(f)

proc finished(f: CpsVoidFuture): bool =
  result = native.finished(f)
  if result and access == rejectReady:
    raise newException(ValueError, "ready")

proc read(f: CpsVoidFuture): int =
  inc reads
  native.read(f)
  if access == rejectRead:
    raise newException(ValueError, "read")
  return 41

proc returnGrant(source: PermitSource) =
  inc returned

proc consumeSignal(f: CpsVoidFuture): CpsFuture[int] {.cps.} =
  try:
    await f
    return 41
  except ValueError as err:
    if err.msg == "ready": return 42
    return -1

proc consumeValue(f: CpsVoidFuture): CpsFuture[int] {.cps.} =
  try:
    let value = await f
    return value
  except ValueError as err:
    if err.msg == "read": return 42
    return -1

proc exercise(local, eager: bool, mode: Access) =
  access = mode
  returned = 0
  reads = 0
  let gate = newCpsVoidFuture()
  doAssert gate.tryClaimHandoff()
  template publish() =
    gate.grantPermit(PermitSource(returnPermit: returnGrant))
    gate.completeHandoff()
  if eager: publish()
  let task = if mode == rejectReady: consumeSignal(gate) else: consumeValue(gate)
  if not eager:
    doAssert not native.finished(task)
    publish()
  doAssert native.finished(task) and task.getError() == nil
  doAssert native.read(task) == (if mode == accept: 41 else: 42)
  doAssert reads == ord(mode != rejectReady)
  if returned != ord(mode != accept):
    inc failures
    echo "FAIL local=", local, " eager=", eager, " mode=", mode, " returned=", returned

let original = localFutureDefaultEnabled()
try:
  for local in [true, false]:
    setLocalFutureDefault(local)
    for eager in [true, false]:
      exercise(local, eager, accept)
      exercise(local, eager, rejectRead)
      # A callback already knows the source is ready and skips this probe.
      if eager: exercise(local, eager, rejectReady)
finally:
  setLocalFutureDefault(original)
doAssert failures == 0, $failures & " grant return checks failed"
echo "PASS granted permits with custom ready and read operations"

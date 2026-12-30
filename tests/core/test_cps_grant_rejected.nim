## An accessor on an otherwise successful acquisition can fail.
## A subsequent waiter must not enter the accessor's exception context.
import cps/runtime except finished, hasError, read
from cps/runtime as native import nil
import cps/transform

type
  Probe = enum readiness, failure, value
  Grant = ref object of PermitSource
    signal: CpsVoidFuture
    actual, notified: ref Exception
    count: int

var
  target: CpsVoidFuture
  test: Probe

proc giveBack(source: PermitSource) =
  let grant = Grant(source)
  inc grant.count
  grant.actual = getCurrentException()
  grant.signal.complete()

template finished[T](f: CpsFuture[T]): bool = native.finished(f)
template hasError[T](f: CpsFuture[T]): bool = native.hasError(f)
template read[T](f: CpsFuture[T]): T = native.read(f)

proc reject(f: CpsVoidFuture, mode: Probe) =
  if f == target and test == mode and native.finished(f):
    raise newException(IOError, $mode)

proc finished(f: CpsVoidFuture): bool =
  reject(f, readiness)
  native.finished(f)

proc hasError(f: CpsVoidFuture): bool =
  reject(f, failure)
  native.hasError(f)

proc read(f: CpsVoidFuture): int =
  reject(f, value)
  native.read(f)
  return 7

proc inside(first, gate: CpsVoidFuture): CpsFuture[int] {.cps.} =
  try:
    await first
    return -1
  except ValueError:
    let n = await gate
    return n

proc outside(gate: CpsVoidFuture): CpsFuture[int] {.cps.} =
  let n = await gate
  return n

proc exercise(local, eager, caught, delivering: bool, mode: Probe): bool =
  setLocalFutureDefault(local)
  test = mode
  let gate = newCpsVoidFuture()
  target = gate
  let grant = Grant(returnPermit: giveBack, signal: newCpsVoidFuture())
  grant.signal.addCallback(proc() = grant.notified = getCurrentException())
  doAssert gate.tryClaimHandoff()
  let first = failedVoidFuture(newException(ValueError, "caught"))
  template publish() =
    gate.grantPermit(grant)
    gate.completeHandoff()
  template invoke(): untyped =
    (if caught: inside(first, gate) else: outside(gate))
  var output: CpsFuture[int]
  if eager: publish()
  else:
    output = invoke()
    doAssert not native.finished(output)
  var expected: ref Exception
  template deliver() =
    if eager: output = invoke()
    else: publish()
  if delivering:
    try:
      raise newException(OSError, "caller")
    except OSError as active:
      expected = active
      deliver()
      doAssert getCurrentException() == active
  else:
    deliver()
  doAssert getCurrentException() == nil
  doAssert native.finished(output) and output.getError() of IOError
  doAssert output.getError().msg == $mode
  doAssert grant.count == 1 and native.finished(grant.signal)
  result = grant.actual == expected and grant.notified == expected
  if not result:
    echo "FAIL rejected ", mode, " local=", local, " eager=", eager,
         " caught=", caught, " delivering=", delivering, " dispatcher=",
         grant.actual == expected, " waiter=", grant.notified == expected

let original = localFutureDefaultEnabled()
var failures = 0
try:
  for local in [true, false]:
    for eager in [true, false]:
      for caught in [true, false]:
        for delivering in [true, false]:
          for mode in Probe:
            if mode != readiness or eager:
              if not exercise(local, eager, caught, delivering, mode): inc failures
finally:
  target = nil
  setLocalFutureDefault(original)
doAssert failures == 0, $failures & " returns ran in the wrong handler"
echo "PASS exception context on rejected grant delivery"

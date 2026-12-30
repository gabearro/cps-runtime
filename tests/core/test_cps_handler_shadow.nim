## Nested handlers may legitimately use the same local name. The inner
## value and active exception must both give way to the outer binding.
import cps/[runtime, transform]

proc sameError(a,b: ref Exception): bool = a == b

proc recover(first, second, gate: CpsVoidFuture): CpsFuture[string] {.cps.} =
  try:
    await first
  except ValueError as err:
    doAssert sameError(err, first.getError()) and sameError(getCurrentException(), err)
    try:
      await second
    except ValueError as err:
      await gate
      doAssert sameError(err, second.getError()) and sameError(getCurrentException(), err)
    except IOError as err:
      await gate
      doAssert sameError(err, second.getError()) and sameError(getCurrentException(), err)
    doAssert sameError(err, first.getError()) and sameError(getCurrentException(), err)
    return err.msg
  return "unexpected success"

proc exercise(eager, different: bool) =
  let first = failedVoidFuture(newException(ValueError, "outer"))
  let second = newCpsVoidFuture()
  let gate = newCpsVoidFuture()
  var inner: ref CatchableError
  if different: inner = newException(IOError, "inner")
  else: inner = newException(ValueError, "inner")
  if eager: second.fail(inner)
  let output = recover(first, second, gate)
  if not eager: second.fail(inner)
  doAssert not output.finished and getCurrentException() == nil
  gate.complete()
  doAssert output.read() == "outer" and getCurrentException() == nil

for eager in [false, true]:
  for different in [false, true]:
    exercise(eager, different)
echo "PASS shadowed handler bindings across suspension"

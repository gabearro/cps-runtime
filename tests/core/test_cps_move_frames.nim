## An inline child may give its sink binding to the caller only after
## the runner unwinds and no observer still owns that frame.
import cps/[runtime, transform]

type Payload = object
  parts: seq[int]

var copies, beforeReturn, onDelivery: int
var saved: proc(): int {.closure.}
var cleanup: seq[int]

proc `=copy`(dest: var Payload, source: Payload) =
  inc copies
  dest.parts = source.parts

proc remember(reader: proc(): int {.closure.}) =
  saved = reader

proc relay(value: sink Payload, gate: CpsVoidFuture,
           retain: bool): CpsFuture[Payload] {.cps.} =
  await gate
  if retain:
    # Escape through another procedure, outside the stored-callback case.
    remember(proc(): int = value.parts[0])
  beforeReturn = copies
  return value

proc receive(input: Payload, gate: CpsVoidFuture, retain: bool): CpsPoll[int] {.cps.} =
  var output = await relay(value = input, gate = gate, retain = retain)
  onDelivery = copies - beforeReturn
  let first = output.parts[0]
  output.parts[0] = -1
  doAssert input.parts[0] == first
  return first

proc unwind(value: sink Payload, gate: CpsVoidFuture,
            replace = false): CpsPoll[Payload] {.cps.} =
  defer:
    cleanup.add value.parts[0]
    if replace: raise newException(KeyError, "cleanup")
  await gate
  try:
    return value
  finally:
    cleanup.add value.parts[^1]

proc inferTransfer[T](value: sink T, gate: CpsVoidFuture): CpsFuture[T] {.cps.} =
  # Inferred types are checked before the frame's fields exist.
  let first = completedFuture(move(value))
  var second = await first
  await gate
  let moved = second.move()
  doAssert value.len == 0 and second.len == 0
  return moved

type MoveChoice = object
  label: string

proc move(choice: MoveChoice): string =
  choice.label

proc customMove(gate: CpsVoidFuture): CpsFuture[string] {.cps.} =
  await gate
  let answer = move(MoveChoice(label: "overload"))
  return answer

proc capturedOverloadedMove(gate: CpsVoidFuture): CpsFuture[string] {.cps.} =
  var choice = MoveChoice(label: "captured overload")
  await gate
  let answer = move(choice)
  return answer

proc genericOverloadedMove[T](choice: sink T,
                              gate: CpsVoidFuture): CpsFuture[string] {.cps.} =
  await gate
  let answer: string = move(choice)
  return answer

proc check(immediate: bool) =
  block:
    let gate = newCpsVoidFuture()
    if immediate: gate.complete()
    let answer = customMove(gate)
    if not immediate: gate.complete()
    doAssert answer.read() == "overload"
  block:
    let gate = newCpsVoidFuture()
    if immediate: gate.complete()
    let answer = capturedOverloadedMove(gate)
    if not immediate: gate.complete()
    doAssert answer.read() == "captured overload"
  block:
    let gate = newCpsVoidFuture()
    if immediate: gate.complete()
    let answer = genericOverloadedMove(MoveChoice(label: "generic overload"), gate)
    if not immediate: gate.complete()
    doAssert answer.read() == "generic overload"
  block:
    let gate = newCpsVoidFuture()
    if immediate: gate.complete()
    var text = "input-" & $immediate
    let expected = text
    let transferred = inferTransfer(move(text), gate)
    if not immediate: gate.complete()
    doAssert text.len == 0 and transferred.read() == expected

  let original = Payload(parts: @[11, 22])
  for retain in [false, true]:
    let gate = newCpsVoidFuture()
    if immediate: gate.complete()
    onDelivery = -1
    let resultSlot = receive(original, gate, retain)
    if not immediate:
      doAssert resultSlot.future != nil and not resultSlot.future.finished
      gate.complete()
    doAssert resultSlot.read() == 11 and original.parts == @[11, 22]
    if retain:
      doAssert saved != nil and saved() == 11
      saved = nil
    when declared(isUniqueRef):
      if immediate:
        if retain: doAssert onDelivery > 0
        else: doAssert onDelivery == 0

  cleanup.setLen(0)
  let gate = newCpsVoidFuture()
  if immediate: gate.complete()
  let answer = unwind(original, gate)
  if not immediate: gate.complete()
  var changed = answer.read()
  changed.parts[0] = -1
  doAssert cleanup == @[22, 11] and answer.read().parts == @[11, 22]
  doAssert original.parts == @[11, 22]

  for replace in [false, true]:
    cleanup.setLen(0)
    let failed = newCpsVoidFuture()
    let reason = newException(ValueError, "source")
    if immediate: failed.fail(reason)
    let outcome = unwind(original, failed, replace)
    if not immediate: failed.fail(reason)
    doAssert cleanup == @[11] and failed.getError() == reason
    if replace: doAssert outcome.future.getError() of KeyError
    else: doAssert outcome.future.getError() == reason

  if not immediate:
    cleanup.setLen(0)
    let pending = newCpsVoidFuture()
    let stopped = unwind(original, pending)
    stopped.future.cancel()
    pending.complete()
    doAssert stopped.future.isCancelled and cleanup == @[11]

let previous = localFutureDefaultEnabled()
for local in [false, true]:
  setLocalFutureDefault(local)
  for immediate in [true, false]: check(immediate)
setLocalFutureDefault(previous)
echo "PASS: CPS sink delivery, retained frames, unwind and cancellation"

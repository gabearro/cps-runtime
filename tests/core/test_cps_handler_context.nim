## A helper called by a suspending except branch should observe the
## caught error, independently of the caller invoking each callback.
import cps/[runtime, transform]
import cps/private/frame_wait

type
  Delivery = enum alreadyFailed, later, direct
  Trace = ref object
    before, after: bool
    entered, exited: int
    caller: ref Exception
    observed: bool

var parked: Continuation
var resume: FrameResume

proc arm(tag: int, frame: Continuation, cb: FrameResume): CpsVoidFuture {.nimcall.} =
  doAssert tag == 1 and parked == nil
  parked = frame
  resume = cb

proc sees(expected: ref Exception): bool {.noinline.} =
  getCurrentException() == expected

proc recover(input, gate: CpsVoidFuture, trace: Trace, route: Delivery): CpsFuture[int] {.cps.} =
  try:
    if route == direct:
      await FrameWait[int](context: 1, arm: arm)
    else:
      await input
    return -1
  except ValueError as caught:
    inc trace.entered
    trace.before = sees(caught)
    await gate
    trace.after = sees(caught)
    inc trace.exited
    return 17

proc exercise(route: Delivery, cancelAtGate: bool): bool =
  let first = newCpsVoidFuture()
  let gate = newCpsVoidFuture()
  let trace = Trace()
  let fault = newException(ValueError, "source")
  if route == alreadyFailed: first.fail(fault)
  var output: CpsFuture[int]
  try:
    raise newException(IOError, "first caller")
  except IOError as active:
    output = recover(first, gate, trace, route)
    case route
    of alreadyFailed: discard
    of later: first.fail(fault)
    of direct:
      let frame = move(parked)
      doAssert frame != nil and resume != nil
      resume(frame, fault)
    doAssert getCurrentException() == active
    doAssert trace.entered == 1 and not output.finished
  doAssert getCurrentException() == nil
  try:
    raise newException(IOError, "second caller")
  except IOError as active:
    trace.caller = active
    output.addCallback(proc() = trace.observed = sees(trace.caller))
    if cancelAtGate: output.cancel()
    gate.complete()
    doAssert getCurrentException() == active
    doAssert trace.observed
  doAssert getCurrentException() == nil
  if cancelAtGate:
    doAssert output.isCancelled and trace.exited == 0
  else:
    doAssert output.finished and output.read() == 17 and trace.exited == 1
  result = trace.before and (cancelAtGate or trace.after)
  if not result:
    echo "FAIL ", route, " cancel=", cancelAtGate, " before=", trace.before, " after=", trace.after

proc nested(first, second, gate: CpsVoidFuture, outside: ref Exception): CpsPoll[int] {.cps.} =
  try:
    await first
  except ValueError:
    doAssert sees(first.getError())
    try:
      await second
    except ValueError, IOError:
      doAssert sees(second.getError())
      await gate
      doAssert sees(second.getError())
    doAssert sees(first.getError())
  # This is a synchronous jump within the same runner invocation.
  doAssert sees(outside)
  return 19

proc inlineArm(tag: int, frame: Continuation, cb: FrameResume): CpsVoidFuture {.nimcall.} =
  doAssert tag == 2
  cb(frame, nil)

proc reenter(input: CpsVoidFuture, outside: ref Exception): CpsFuture[int] {.cps.} =
  try:
    await input
  except ValueError:
    doAssert sees(input.getError())
    await FrameWait[int](context: 2, arm: inlineArm)
  # The next step can run before inlineArm has even returned.
  doAssert sees(outside)
  return 23

proc checkScope() =
  let first = failedVoidFuture(newException(ValueError, "outer handler"))
  let second = failedVoidFuture(newException(IOError, "inner handler"))
  let gate = newCpsVoidFuture()
  let caller = newException(IOError, "delivering caller")
  let output = nested(first, second, gate, caller).asFuture()
  doAssert not output.finished and getCurrentException() == nil
  try:
    raise caller
  except IOError:
    gate.complete()
    doAssert output.read() == 19 and sees(caller)
    doAssert reenter(first, caller).read() == 23 and sees(caller)
  doAssert getCurrentException() == nil

proc failAgain(first, gate: CpsVoidFuture, trace: Trace, explicit: bool): CpsFuture[int] {.cps.} =
  try:
    await first
  except ValueError as caught:
    defer: trace.after = sees(caught)
    await gate
    doAssert sees(caught)
    if explicit: raise newException(IOError, "replacement")
    raise
  return -1

proc failCleanup(first, gate: CpsVoidFuture, trace: Trace): CpsVoidFuture {.cps.} =
  defer: trace.observed = sees(trace.caller)
  try:
    await first
  except ValueError as caught:
    defer:
      trace.after = sees(caught)
      raise newException(IOError, "cleanup")
    await gate
    return

proc checkCleanup() =
  for cancel in [false, true]:
    let first = failedVoidFuture(newException(ValueError, "initial"))
    let gate = newCpsVoidFuture()
    let trace = Trace()
    let output = failCleanup(first, gate, trace)
    doAssert not output.finished
    try:
      raise newException(IOError, "delivering caller")
    except IOError as active:
      trace.caller = active
      if cancel: output.cancel()
      gate.complete()
      doAssert sees(active) and trace.after and trace.observed
      if cancel: doAssert output.isCancelled
      else: doAssert output.finished and output.getError().msg == "cleanup"
    doAssert getCurrentException() == nil

proc checkFailure() =
  for mode in 0 .. 2:
    let first = failedVoidFuture(newException(ValueError, "initial"))
    let gate = newCpsVoidFuture()
    let trace = Trace()
    let output = failAgain(first, gate, trace, mode == 1)
    doAssert not output.finished
    output.addCallback(proc() = trace.observed = sees(trace.caller))
    try:
      raise newException(IOError, "delivering caller")
    except IOError as active:
      trace.caller = active
      if mode == 2: gate.fail(newException(IOError, "gate"))
      else: gate.complete()
      doAssert sees(active)
      doAssert output.finished and output.hasError
      doAssert trace.observed and trace.after
      case mode
      of 0: doAssert output.getError() == first.getError()
      of 1: doAssert output.getError().msg == "replacement"
      else: doAssert output.getError().msg == "gate"
    doAssert getCurrentException() == nil

let original = localFutureDefaultEnabled()
var failures = 0
try:
  for local in [true, false]:
    setLocalFutureDefault(local)
    checkScope()
    checkFailure()
    checkCleanup()
    for route in Delivery:
      for cancelAtGate in [false, true]:
        if not exercise(route, cancelAtGate): inc failures
finally:
  setLocalFutureDefault(original)
doAssert failures == 0, $failures & " handler context checks failed"
echo "PASS exception context during a suspending handler"

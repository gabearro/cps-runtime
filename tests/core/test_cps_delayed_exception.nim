## A queued callback can deliver the same exception that is already an
## ancestor of the native handler invoking it. Preserve all three levels.
import cps/[runtime, transform]
import cps/private/frame_wait

type Job = proc() {.closure.}
var queued: Job

proc enqueue(cb: sink Job) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert queued == nil
    queued = move(cb)

proc report(err: ref CatchableError) {.noinline.} =
  raise err

proc catcher(input: CpsFuture[int], error: ref ValueError,
             park: CpsVoidFuture): CpsFuture[int] {.cps.} =
  try:
    return await input
  except ValueError as caught:
    doAssert caught == error
    if park != nil: await park
    return 17

proc immediate(input: CpsFuture[int], error: ref ValueError): CpsFuture[int] {.cps.} =
  try:
    return await input
  except ValueError as caught:
    doAssert caught == error
    return 17

proc deferred(input: CpsFuture[int], error: ref ValueError,
              cleanups: ptr int): CpsFuture[int] {.cps.} =
  defer: inc cleanups[]
  try:
    return await input
  except ValueError as caught:
    doAssert caught == error
    return 17

var parked: Continuation
var resume: FrameResume

proc arm(mode: int, c: Continuation, deliver: FrameResume): CpsVoidFuture {.nimcall.} =
  doAssert parked == nil and mode == 3
  parked = c
  resume = deliver

proc direct(error: ref ValueError): CpsFuture[int] {.cps.} =
  try:
    await FrameWait[int](context: 3, arm: arm)
    return 0
  except ValueError as caught:
    doAssert caught == error
    return 17

proc run(rt: CpsRuntime, local: bool, mode: int) =
  setLocalFutureDefault(local)
  var cleanups = 0
  let input = newCpsFuture[int]()
  let park = newCpsVoidFuture()
  let error = newException(ValueError, "original")
  let output =
    if mode == 0: immediate(input, error)
    elif mode == 1: deferred(input, error, addr cleanups)
    elif mode == 2: catcher(input, error, park)
    else: direct(error)
  doAssert not output.finished
  try:
    report(newException(IOError, "outer"))
  except IOError as outer:
    try:
      report(error)
    except ValueError as original:
      try:
        report(newException(IOError, "middle"))
      except IOError as middle:
        if mode == 3:
          let frame = move(parked)
          doAssert frame != nil and resume != nil
          resume(frame, original)
        else:
          rt.callbackDispatcher = enqueue
          try: input.fail(original)
          finally: rt.callbackDispatcher = nil
          doAssert getCurrentException() == middle
          doAssert queued != nil and not output.finished
          let job = move(queued)
          job()
        doAssert getCurrentException() == middle
        if mode == 2:
          doAssert not output.finished
          park.complete()
        doAssert getCurrentException() == middle
        doAssert output.finished and output.read() == 17
      doAssert getCurrentException() == original
    doAssert getCurrentException() == outer
  doAssert getCurrentException() == nil
  if mode != 3: doAssert input.getError() == error
  doAssert cleanups == ord(mode == 1)

let prev = tryCurrentRuntime().runtime
let defaultLocal = localFutureDefaultEnabled()
let rt = newCurrentThreadRuntime()
setCurrentRuntime(rt)
try:
  for local in [false, true]:
    for mode in 0 .. 3:
      run(rt, local, mode)
finally:
  rt.callbackDispatcher = nil
  setLocalFutureDefault(defaultLocal)
  setCurrentRuntime(prev)
echo "PASS delayed handler preserves enclosing exceptions"

## Start shutdown when the worker is in an already parked reactor callback.
## An explicit loop.tick waits for the real shutdown signal without running
## the scheduler jobs staged on this owner. No sleep or elapsed-time checks.
import cps/mt
import cps/transform

type
  Phase = enum beforeClose, afterClose
  Form = enum publicFuture, directAwait
  Outcome = enum untested, completed, terminalError, rejected, stalled
  Report = array[Phase, array[Form, Outcome]]
  Budget = ref object
    rescued: bool

var
  beginCase, stopping: Channel[bool]
  results: Channel[Report]
  resumed {.threadvar.}: int

proc oneFrame(): CpsVoidFuture {.cps.} =
  await cpsYield()
  inc resumed

proc submit(form: Form): CpsVoidFuture =
  case form
  of publicFuture: cpsYield()
  of directAwait: oneFrame()

proc watch(f: CpsVoidFuture, budget: Budget, remaining: int) =
  if f.finished: return
  if remaining == 0:
    budget.rescued = true
    f.cancel()
  else:
    getEventLoop().scheduleCallback(proc() = watch(f, budget, remaining - 1))

proc observe(f: CpsVoidFuture): Outcome =
  let budget = Budget()
  watch(f, budget, 32)
  try:
    currentRuntime().blockOn(f)
  except CatchableError:
    if budget.rescued: return stalled
    return rejected
  if budget.rescued: return stalled
  doAssert f.finished
  if f.hasError: return terminalError
  completed

proc unused(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  doAssert false, "scheduler admission was still open"

proc probe() =
  doAssert beginCase.recv()
  let loop = getEventLoop()
  let scheduler {.cursor.} = cast[Scheduler](cast[pointer](currentRuntime().runtime.schedulerPtr))
  discard loop.poll() # Clear the bootstrap wake.
  doAssert loop.userIoHandleCount() == 0 and loop.pendingTimerCount() == 0
  var pending: array[Form, CpsVoidFuture]
  for form in Form:
    pending[form] = submit(form)
    doAssert not pending[form].finished
  # With the default MT poll quantum the first ready callback runs inside
  # the scheduler's parked poll. Its outer park publication is still live.
  # This explicit reactor-only tick leaves both owner submissions in FIFO.
  stopping.send(true)
  loop.tick()
  doAssert not scheduler.schedulePinnedCall(0, unused, nil),
    "the nested poll returned before shutdown closed scheduler admission"
  var report: Report
  for form in Form:
    report[beforeClose][form] = observe(pending[form])
  for form in Form:
    var f: CpsVoidFuture
    try:
      f = submit(form)
    except CatchableError:
      report[afterClose][form] = rejected
      continue
    doAssert f != nil
    report[afterClose][form] = observe(f)
  doAssert resumed == ord(report[beforeClose][directAwait] == completed) +
    ord(report[afterClose][directAwait] == completed)
  results.send(report)

proc setup(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 0
    getEventLoop().scheduleCallback(probe)

beginCase.open()
stopping.open()
results.open()
let rt = newMultiThreadRuntime(numWorkers = 1)
setMainRuntime(rt)
setCurrentRuntime(rt)
rt.startMtIoShards(setup)
beginCase.send(true)
doAssert stopping.recv()
shutdownMtRuntime(rt)
let report = results.recv()
results.close()
stopping.close()
beginCase.close()
for phase in Phase:
  for form in Form:
    echo "phase=", phase, " form=", form, " outcome=", report[phase][form]
for phase in Phase:
  for form in Form:
    doAssert report[phase][form] notin {untested, stalled},
      "yield produced neither a terminal outcome nor an explicit rejection"
echo "PASS: shutdown yields finish or report rejection without requiring a rescue"

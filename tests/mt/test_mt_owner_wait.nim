## Public owner waits, reentrant CPS callbacks, error and cancellation paths.
## A ready watchdog counts reactor opportunities. It never uses wall time.
import cps/mt
import cps/transform

const TurnLimit {.intdefine.} = 512
type
  Budget = ref object
    turns: int
    exhausted: bool
  Trace = ref object
    entries, exits, successes: int
    order: seq[int]
  Outcome = enum succeed, decline, cancelWait
  Binding = object
    tid: int
    runtime, loop, scheduler: pointer

var home {.threadvar.}: Binding
var done: Channel[bool]

proc sameOwner() =
  doAssert isSchedulerWorker and currentWorkerId == 0 and currentIoShardId == 0
  doAssert getThreadId() == home.tid and currentRuntimePointer() == home.runtime
  doAssert currentSchedulerPtr == home.scheduler and cast[pointer](getEventLoop()) == home.loop

proc pulse[F](f: F, b: Budget) =
  if f.finished: return
  inc b.turns
  if b.turns >= TurnLimit:
    b.exhausted = true
    f.cancel()
  else:
    getEventLoop().scheduleCallback(proc() = pulse(f, b))

proc watch[F](f: F): Budget =
  let b = Budget()
  getEventLoop().scheduleCallback(proc() = pulse(f, b))
  b

proc drive(f: CpsFuture[int], viaRun = false): int =
  let b = watch(f)
  try:
    if viaRun: result = runCps(f)
    else: result = currentRuntime().blockOn(f)
  finally:
    sameOwner()
    doAssert not b.exhausted, "typed owner wait stopped servicing scheduler work"

proc drive(f: CpsVoidFuture, viaRun = false) =
  let b = watch(f)
  try:
    if viaRun: runCps(f)
    else: currentRuntime().blockOn(f)
  finally:
    sameOwner()
    doAssert not b.exhausted, "void owner wait stopped servicing scheduler work"

proc regular(outcome: Outcome, viaRun: bool) =
  let typed = newCpsFuture[int]()
  doAssert deferCurrentWorker(proc() =
    sameOwner()
    case outcome
    of succeed: typed.complete(73)
    of decline: typed.fail(newException(ValueError, "typed failure"))
    of cancelWait: typed.cancel())
  try:
    let value = drive(typed, viaRun)
    doAssert outcome == succeed and value == 73
  except ValueError as err:
    doAssert outcome == decline and err.msg == "typed failure"
  except CancellationError:
    doAssert outcome == cancelWait and typed.isCancelled
  doAssert typed.finished

  let empty = newCpsVoidFuture()
  doAssert deferCurrentWorker(proc() =
    sameOwner()
    case outcome
    of succeed: empty.complete()
    of decline: empty.fail(newException(ValueError, "void failure"))
    of cancelWait: empty.cancel())
  drive(empty, viaRun) # Void waits observe termination. read propagates the error.
  doAssert empty.finished
  try:
    empty.read()
    doAssert outcome == succeed
  except ValueError as err:
    doAssert outcome == decline and err.msg == "void failure"
  except CancellationError:
    doAssert outcome == cancelWait and empty.isCancelled

proc orderAndStop() =
  let trace = Trace()
  let ready = newCpsFuture[int]()
  doAssert deferCurrentWorker(proc() = trace.order.add(2))
  let already = newCpsFuture[int]()
  already.complete(11)
  doAssert currentRuntime().blockOn(already) == 11 and trace.order.len == 0
  getEventLoop().scheduleCallback(proc() =
    trace.order.add(1)
    ready.complete(12))
  doAssert drive(ready) == 12
  doAssert trace.order == @[1], "completed reactor wait ran an unrelated scheduler job"

  let terminal = newCpsVoidFuture()
  doAssert deferCurrentWorker(proc() =
    trace.order.add(3)
    getEventLoop().scheduleCallback(proc() = trace.order.add(4)))
  doAssert deferCurrentWorker(proc() =
    trace.order.add(5)
    raise newException(ValueError, "isolated scheduler task"))
  doAssert deferCurrentWorker(proc() =
    trace.order.add(6)
    terminal.complete())
  doAssert deferCurrentWorker(proc() = trace.order.add(7))
  drive(terminal)
  doAssert trace.order == @[1, 2, 3, 4, 5, 6]
  drive(cpsYield(), true)
  doAssert trace.order == @[1, 2, 3, 4, 5, 6, 7]

proc nestedTarget() =
  # Outer finishes while the inner wait owns the shard's wake target.
  let outer = newCpsFuture[int]()
  let trace = Trace()
  doAssert deferCurrentWorker(proc() =
    let inner = newCpsVoidFuture()
    doAssert deferCurrentWorker(proc() =
      trace.order.add(1)
      outer.complete(52))
    doAssert deferCurrentWorker(proc() =
      trace.order.add(2)
      inner.complete())
    doAssert deferCurrentWorker(proc() = trace.order.add(4))
    drive(inner, true)
    trace.order.add(3))
  doAssert drive(outer) == 52
  doAssert trace.order == @[1, 2, 3]
  drive(cpsYield())
  doAssert trace.order == @[1, 2, 3, 4]

proc leaf(trace: Trace, value: int): CpsFuture[int] {.cps.} =
  inc trace.entries
  defer: inc trace.exits
  sameOwner()
  await cpsYield()
  sameOwner()
  await nextReactorTurn()
  sameOwner()
  if value < 0: raise newException(ValueError, "frame failure")
  inc trace.successes
  return value + 1

proc waitWithinResume(trace: Trace): int =
  # Called while the middle frame is itself executing on the owner FIFO.
  drive(leaf(trace, 19), true)

proc middle(trace: Trace): CpsFuture[int] {.cps.} =
  inc trace.entries
  defer: inc trace.exits
  await cpsYield()
  let first = waitWithinResume(trace)
  sameOwner()
  let second = await leaf(trace, 21)
  return first + second

proc top(trace: Trace): CpsVoidFuture {.cps.} =
  inc trace.entries
  defer: inc trace.exits
  let n = await middle(trace)
  doAssert n == 42
  await cpsYield()
  sameOwner()

proc frames() =
  let log = Trace()
  let tree = top(log)
  drive(tree)
  tree.read()
  doAssert log.entries == 4 and log.exits == 4 and log.successes == 2
  try:
    discard drive(leaf(log, -1))
    doAssert false
  except ValueError as err:
    doAssert err.msg == "frame failure"
  doAssert log.entries == 5 and log.exits == 5
  let stopped = leaf(log, 1000)
  doAssert deferCurrentWorker(proc() = stopped.cancel())
  try:
    discard drive(stopped, true)
    doAssert false
  except CancellationError:
    doAssert stopped.isCancelled
  drive(cpsYield()) # Flush the cancelled frame's old delivery.
  doAssert log.entries == 6 and log.exits == 6 and log.successes == 2

proc exercise() =
  home = Binding(tid: getThreadId(), runtime: currentRuntimePointer(),
    loop: cast[pointer](getEventLoop()), scheduler: currentSchedulerPtr)
  sameOwner()
  orderAndStop()
  for viaRun in [false, true]:
    for outcome in Outcome: regular(outcome, viaRun)
  nestedTarget()
  frames()
  sameOwner()
  done.send(true)

proc setup(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 0 and deferCurrentWorker(exercise)

done.open()
let rt = newMultiThreadRuntime(numWorkers = 1)
setMainRuntime(rt)
setCurrentRuntime(rt)
rt.startMtIoShards(setup)
doAssert done.recv()
shutdownMtRuntime(rt)
done.close()
echo "PASS: owner waits, nested frames, return ordering, errors and cancellation"

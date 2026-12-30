## A remote invocation may rely on its own captured graph being returned
## in order. Other work driven by blockOn has no such relationship.
import cps/mt
from cps/private/cross_thread_closure import borrowUntilPinnedReturn

type
  Mode = enum success, failure, cancelled
  Probe = enum reactorReady, reactorTimer, reactorPost, ownerFifo, rawPinned
  Observation = object
    activeBefore, activeAfter, completed: bool
    seen, inherited: set[Probe]
  Report = array[Mode, Observation]

var
  results: Channel[Report]
  sample {.threadvar.}: Report
  mode {.threadvar.}: Mode
  target {.threadvar.}: CpsFuture[int]

proc observe(p: Probe) =
  doAssert isSchedulerWorker and currentWorkerId == 1 and currentIoShardId == 1
  doAssert p notin sample[mode].seen
  sample[mode].seen.incl(p)
  # This is the sole private observation. Its only side effect is to request
  # ordered retirement when a matching borrow exists. The caller has already
  # requested that order before entering the nested wait.
  if borrowUntilPinnedReturn(0): sample[mode].inherited.incl(p)
  if sample[mode].seen == {low(Probe)..high(Probe)}:
    case mode
    of success: target.complete(73)
    of failure: target.fail(newException(ValueError, "nested failure"))
    of cancelled: target.cancel()

proc ready() = observe(reactorReady)
proc timer() = observe(reactorTimer)
proc post(ctx: pointer) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}: observe(reactorPost)
proc ownerJob() = observe(ownerFifo)
proc raw(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 1
    observe(rawPinned)

proc watchdog(f: CpsFuture[int], budget: int) =
  if f.finished: return
  doAssert budget > 0, "nested worker wait did not service all eligible sources"
  getEventLoop().scheduleCallback(proc() = watchdog(f, budget - 1))

proc one(m: Mode) =
  mode = m
  let loop = getEventLoop()
  let scheduler {.cursor.} = cast[Scheduler](cast[pointer](currentRuntime().runtime.schedulerPtr))
  target = newCpsFuture[int]()
  # All probes are static callbacks. None captures the remote invocation.
  loop.scheduleCallback(ready)
  loop.registerTimer(0, timer)
  loop.postRawToEventLoop(post, nil)
  doAssert deferCurrentWorker(ownerJob)
  doAssert scheduler.schedulePinnedCall(1, raw, nil)
  watchdog(target, 64)
  sample[m].activeBefore = borrowUntilPinnedReturn(0)
  try:
    let answer = currentRuntime().blockOn(target)
    doAssert m == success and answer == 73
  except ValueError as err:
    doAssert m == failure and err.msg == "nested failure"
  except CancellationError:
    doAssert m == cancelled and target.isCancelled
  finally:
    sample[m].activeAfter = borrowUntilPinnedReturn(0)
  sample[m].completed = target.finished
  target = nil

proc remote(fromWorker, fromThread: int): SchedulerTask =
  # Capture real values allocated on worker zero. A call from the main
  # thread would follow a different route and could pass vacuously.
  result = proc() {.gcsafe.} =
    {.cast(gcsafe).}:
      doAssert fromWorker == 0 and currentWorkerId == 1
      doAssert fromThread != getThreadId()
      for kind in Mode: one(kind)
      results.send(sample)

proc setup(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 0
    let scheduler {.cursor.} = cast[Scheduler](cast[pointer](currentRuntime().runtime.schedulerPtr))
    var task = remote(currentWorkerId, getThreadId())
    doAssert rawEnv(task) != nil
    doAssert scheduler.schedulePinned(1, move(task))

results.open()
let rt = newMultiThreadRuntime(numWorkers = 2)
setMainRuntime(rt)
setCurrentRuntime(rt)
rt.startMtIoShards(setup, 1)
let report = results.recv()
shutdownMtRuntime(rt)
results.close()
for kind in Mode:
  let r = report[kind]
  echo "mode=", kind, " before=", r.activeBefore, " after=", r.activeAfter,
    " seen=", r.seen, " inherited=", r.inherited
  doAssert r.completed and r.activeBefore and r.activeAfter
  doAssert r.seen == {low(Probe)..high(Probe)}
for r in report:
  doAssert r.inherited == {}, "independent work inherited a remote caller's borrow"
echo "PASS: nested scheduler and reactor work are independent of their remote caller"

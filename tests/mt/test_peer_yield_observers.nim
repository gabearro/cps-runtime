## Worker 1 submits two public yields. Worker 0 registers a sole callback
## on the first and two callbacks on the second. Both workers stay active
## through delivery. The only difference between trials is admission closure.
import cps/mt

type
  Phase = enum running, draining
  YieldId = enum single, multiple
  Hook = enum only, first, second
  Handoff = array[YieldId, pointer]
  Report = object
    published: set[YieldId]
    calls: array[Hook, int]
    rescued: bool

var
  started, registered, retired, closeNow: Channel[bool]
  offer: Channel[Handoff]
  published: Channel[set[YieldId]]
  results: Channel[array[Phase, Report]]
  sample {.threadvar.}: Report
  goal {.threadvar.}: CpsVoidFuture

proc note(which: Hook) =
  doAssert isSchedulerWorker and currentWorkerId == 0 and currentIoShardId == 0
  inc sample.calls[which]
  doAssert sample.calls[which] == 1
  for calls in sample.calls:
    if calls == 0: return
  goal.complete()

proc sole() = note(only)
proc observerA() = note(first)
proc observerB() = note(second)

proc guard(f: CpsVoidFuture, left: int) =
  if f.finished: return
  if left == 0: f.cancel()
  else: getEventLoop().scheduleCallback(proc() = guard(f, left - 1))

proc listener() =
  var report: array[Phase, Report]
  for phase in Phase:
    let handles = offer.recv()
    sample = default(Report)
    goal = newCpsVoidFuture()
    # Only the submitter retains the futures. These borrows last through
    # registration. Static callbacks carry no capture between workers.
    block:
      let a {.cursor.} = cast[CpsVoidFuture](handles[single])
      let b {.cursor.} = cast[CpsVoidFuture](handles[multiple])
      doAssert not a.finished and not b.finished
      a.addCallback(sole)
      b.addCallback(observerA)
      b.addCallback(observerB)
    registered.send(true)
    sample.published = published.recv()
    # Publication has returned on the peer before counting owner turns.
    # Any wake or scheduling delay before this point cannot affect the bound.
    guard(goal, 32)
    runCps(goal)
    sample.rescued = goal.isCancelled
    report[phase] = sample
    goal = nil
    retired.send(true)
  results.send(report)

proc unused(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  doAssert false, "scheduler was still accepting new submissions"

proc producer() =
  doAssert started.recv()
  let loop = getEventLoop()
  let scheduler {.cursor.} = cast[Scheduler](cast[pointer](currentRuntime().runtime.schedulerPtr))
  for phase in Phase:
    discard loop.poll() # Clear prior wake and trailing watchdog callbacks.
    doAssert loop.userIoHandleCount() == 0 and loop.pendingTimerCount() == 0
    var roots: array[YieldId, CpsVoidFuture]
    var handles: Handoff
    for id in YieldId:
      roots[id] = cpsYield()
      roots[id].ensureShared()
      handles[id] = cast[pointer](roots[id])
    offer.send(handles)
    doAssert registered.recv()
    if phase == draining:
      # The first ready callback on this sparse worker runs in its parked
      # poll. A reactor-only tick receives the shutdown wake without
      # consuming either admitted yield in the scheduler's owner FIFO.
      closeNow.send(true)
      loop.tick()
      doAssert not scheduler.schedulePinnedCall(1, unused, nil),
        "unexpected wake before scheduler shutdown"
    var finished: set[YieldId]
    for id in YieldId:
      doAssert not roots[id].finished
      guard(roots[id], 32)
      runCps(roots[id])
      if not roots[id].hasError: finished.incl(id)
    published.send(finished)
    doAssert retired.recv()
    for id in YieldId: doAssert roots[id].finished

proc setup(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    if worker == 0: getEventLoop().scheduleCallback(listener)
    else:
      doAssert worker == 1
      getEventLoop().scheduleCallback(producer)

started.open()
registered.open()
retired.open()
closeNow.open()
offer.open()
published.open()
results.open()
let rt = newMultiThreadRuntime(numWorkers = 2)
setMainRuntime(rt)
setCurrentRuntime(rt)
rt.startMtIoShards(setup)
started.send(true)
doAssert closeNow.recv()
shutdownMtRuntime(rt)
let report = results.recv()
results.close()
published.close()
offer.close()
closeNow.close()
retired.close()
registered.close()
started.close()
for phase in Phase:
  let r = report[phase]
  echo "phase=", phase, " published=", r.published,
    " callbacks=", r.calls, " rescued=", r.rescued
for r in report:
  doAssert r.published == {single, multiple}
  doAssert not r.rescued, "an admitted completion failed to reach its registering worker"
  for hits in r.calls: doAssert hits == 1
echo "PASS: admitted shared yields deliver single and multiple peer registrations"

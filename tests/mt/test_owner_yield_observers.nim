## An admitted yield and its already-registered continuations should not
## change behavior when one more observer is attached before publication.
## Run with the default MT poll quantum on a single sparse worker.
import cps/mt
import cps/transform

type
  Phase = enum running, draining
  Kind = enum soleAwaiter, withObserver
  Report = object
    sources, frames: set[Kind]
    resumes: array[Kind, int]
    observers: int
    rescued: bool

var
  beginCase, closeNow: Channel[bool]
  results: Channel[array[Phase, Report]]
  sample {.threadvar.}: Report
  goal {.threadvar.}: CpsVoidFuture

proc note() =
  doAssert isSchedulerWorker and currentWorkerId == 0 and currentIoShardId == 0
  if sample.resumes[soleAwaiter] == 1 and sample.resumes[withObserver] == 1 and
      sample.observers == 1:
    goal.complete()

proc resumeAfter(source: CpsVoidFuture, kind: Kind): CpsVoidFuture {.cps.} =
  await source
  inc sample.resumes[kind]
  note()

proc observer() =
  inc sample.observers
  note()

proc guard(f: CpsVoidFuture, left: int) =
  if f.finished: return
  if left == 0:
    sample.rescued = true
    f.cancel()
  else:
    getEventLoop().scheduleCallback(proc() = guard(f, left - 1))

proc unused(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  doAssert false, "scheduler was still accepting new submissions"

proc trial(phase: Phase): Report =
  let loop = getEventLoop()
  discard loop.poll() # Retire the last watchdog and any prior control wake.
  doAssert loop.userIoHandleCount() == 0 and loop.pendingTimerCount() == 0
  sample = default(Report)
  goal = newCpsVoidFuture()
  var source, frame: array[Kind, CpsVoidFuture]
  for kind in Kind:
    source[kind] = cpsYield()
    source[kind].ensureShared()
    frame[kind] = resumeAfter(source[kind], kind)
    if kind == withObserver: source[kind].addCallback(observer)
    doAssert not source[kind].finished and not frame[kind].finished
  if phase == draining:
    # This first ready callback runs within the outer parked poll. Its
    # explicit reactor-only tick receives the scheduler's shutdown wake
    # while leaving the already-admitted owner FIFO entries untouched.
    let scheduler {.cursor.} = cast[Scheduler](cast[pointer](currentRuntime().runtime.schedulerPtr))
    closeNow.send(true)
    loop.tick()
    doAssert not scheduler.schedulePinnedCall(0, unused, nil),
      "unexpected wake before shutdown closed admission"
  guard(goal, 32)
  runCps(goal) # The void overload waits for a terminal state, including rescue.
  for kind in Kind:
    if source[kind].finished and not source[kind].hasError: sample.sources.incl(kind)
    if frame[kind].finished and not frame[kind].hasError: sample.frames.incl(kind)
    if not frame[kind].finished: frame[kind].cancel()
  goal = nil
  sample

proc exercise() =
  doAssert beginCase.recv()
  var report: array[Phase, Report]
  for phase in Phase: report[phase] = trial(phase)
  results.send(report)

proc setup(worker: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert worker == 0
    getEventLoop().scheduleCallback(exercise)

beginCase.open()
closeNow.open()
results.open()
let rt = newMultiThreadRuntime(numWorkers = 1)
setMainRuntime(rt)
setCurrentRuntime(rt)
rt.startMtIoShards(setup)
beginCase.send(true)
doAssert closeNow.recv()
shutdownMtRuntime(rt)
let report = results.recv()
results.close()
closeNow.close()
beginCase.close()
for phase in Phase:
  let r = report[phase]
  echo "phase=", phase, " published=", r.sources, " returned=", r.frames,
    " resumes=", r.resumes, " observers=", r.observers, " rescued=", r.rescued
for r in report:
  doAssert r.sources == {soleAwaiter, withObserver}
  doAssert r.frames == r.sources and not r.rescued
  doAssert r.resumes[soleAwaiter] == 1 and r.resumes[withObserver] == 1
  doAssert r.observers == 1
echo "PASS: an extra observer preserves accepted shared yield delivery"

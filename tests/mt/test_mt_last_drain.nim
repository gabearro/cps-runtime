## The blocking hook is still an active owner when shutdown wakes it.
## The teardown hook runs after the final drain and must not queue work.
import std/[atomics, monotimes, os, times]
import cps/mt

# Both exported functions also serve as callbacks with the original arity.
static:
  doAssert compiles(block:
    let enqueue: proc(s: Scheduler, c: sink Continuation) {.nimcall.} =
      scheduleContinuation
    let shutdown: proc(s: Scheduler) {.nimcall.} = shutdownScheduler
    discard (enqueue == nil)
    discard (shutdown == nil))

type
  Phase = enum draining, teardown
  Kind = enum callback, frame
  Probe = object
    scheduler: Atomic[pointer]
    entered, closing: Atomic[bool]
    runs, drops: array[Phase, array[Kind, int]]
    errors: int
  Token = object
    p: ptr Probe
    phase: Phase
    kind: Kind
    owner: int
  Hold = ref Token
  TestFrame = ref object of Continuation
    hold: Hold

proc `=destroy`(token: var Token) {.raises: [].} =
  if token.p == nil: return
  if not isSchedulerWorker or currentWorkerId != 0 or getThreadId() != token.owner:
    inc token.p.errors
  inc token.p.drops[token.phase][token.kind]

proc makeTask(p: ptr Probe, phase: Phase): SchedulerTask =
  let hold = Hold(p: p, phase: phase, kind: callback, owner: getThreadId())
  result = proc() {.gcsafe.} =
    inc hold.p.runs[hold.phase][hold.kind]

proc step(c: sink Continuation): Continuation =
  let h = TestFrame(c).hold
  inc h.p.runs[h.phase][h.kind]
  halt(c)

proc submit(p: ptr Probe, phase: Phase) {.gcsafe.} =
  {.cast(gcsafe).}:
    let scheduler {.cursor.} = cast[Scheduler](p.scheduler.load(moAcquire))
    scheduler.schedule(makeTask(p, phase))
    scheduler.scheduleContinuation(TestFrame(fn: step, state: csRunning,
      hold: Hold(p: p, phase: phase, kind: frame, owner: getThreadId())))

proc pollOwner(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  let p = cast[ptr Probe](ctx)
  p.entered.store(true, moRelease)
  let limit = getMonoTime() + initDuration(seconds = 5)
  while not p.closing.load(moAcquire) and getMonoTime() < limit: sleep(1)
  if not p.closing.load(moAcquire):
    inc p.errors
    return
  p.submit(draining)

proc wakeOwner(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  cast[ptr Probe](ctx).closing.store(true, moRelease)

proc finish(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  let p = cast[ptr Probe](ctx)
  if not isSchedulerWorker or currentWorkerId != worker or currentSchedulerPtr == nil:
    inc p.errors
  p.submit(teardown)

var state: Probe
let rt = newCurrentThreadRuntime()
let sched = newScheduler(rt, 1, maxGlobalQueue = 2, pinWorkers = false,
    reactorCtx = addr state, reactorPoll = pollOwner, reactorWake = wakeOwner,
    reactorTeardown = finish)
state.scheduler.store(cast[pointer](sched), moRelease)
let limit = getMonoTime() + initDuration(seconds = 5)
while not state.entered.load(moAcquire) and getMonoTime() < limit: sleep(1)
sched.shutdownScheduler()
doAssert state.entered.load(moAcquire) and state.errors == 0
for k in Kind:
  doAssert state.runs[draining][k] == 1 and state.drops[draining][k] == 1
  doAssert state.runs[teardown][k] == 0 and state.drops[teardown][k] == 1
echo "PASS: active owner drains both task types and teardown releases both arguments"

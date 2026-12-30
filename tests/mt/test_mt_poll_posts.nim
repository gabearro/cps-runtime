## A reactor may post work yet report no I/O. It need not signal itself.
## The blocking hook records an early park and returns without sleeping.
import std/[atomics, monotimes, times]
import cps/mt
from cps/mt/scheduler {.all.} as schedulerImpl import CpsMtIoPollQuantum

type Probe = object
  scheduler: Atomic[pointer]
  pinned: bool
  width: int
  issued: bool
  calls, earlyParks, misplaced: int
  lastPoll, longest, polls: int
  done: Atomic[bool]

proc receive(p: ptr Probe, id: int): SchedulerTask =
  result = proc() {.gcsafe.} =
    if currentWorkerId != 0 or (p.pinned and p.calls != id): inc p.misplaced
    inc p.calls
    if p.calls == p.width: p.done.store(true, moRelease)

proc probeNow(ctx: pointer, worker: int): bool {.nimcall, gcsafe.} =
  let p = cast[ptr Probe](ctx)
  let address = p.scheduler.load(moAcquire)
  if p.issued or address == nil: return false
  p.issued = true
  {.cast(gcsafe).}:
    let sched {.cursor.} = cast[Scheduler](address)
    for i in 0 ..< p.width:
      if p.pinned:
        doAssert sched.schedulePinned(worker, receive(p, i))
      else:
        sched.schedule(receive(p, i))
  false

proc decline(ctx: pointer, worker: int): bool {.nimcall, gcsafe.} =
  # The drain predicate is an embedder hook too. A negative decision
  # must not hide a local job behind the blocking hook.
  discard probeNow(ctx, worker)
  false

proc idle(ctx: pointer, worker: int): bool {.nimcall, gcsafe.} =
  false

proc blockingPoll(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  let p = cast[ptr Probe](ctx)
  if p.issued and p.calls < p.width: inc p.earlyParks

proc check(pinned: bool, width: int, fromPredicate = false) =
  var state = Probe(pinned: pinned, width: width)
  let rt = newCurrentThreadRuntime()
  let pollNow: SchedulerReactorPollHook = if fromPredicate: idle else: probeNow
  let policy: SchedulerReactorPredicateHook = if fromPredicate: decline else: nil
  let sched = newScheduler(rt, 1, maxGlobalQueue = 2, pinWorkers = false,
    reactorCtx = addr state, reactorPollNow = pollNow, reactorPoll = blockingPoll,
    reactorShouldDrain = policy)
  state.scheduler.store(cast[pointer](sched), moRelease)
  let limit = getMonoTime() + initDuration(seconds = 5)
  while not state.done.load(moAcquire) and getMonoTime() < limit: cpuRelax()
  sched.shutdownScheduler()
  doAssert state.calls == width and state.misplaced == 0
  doAssert state.earlyParks == 0, "parked with local work after poll, pinned=" & $pinned

check(false, 1)
check(false, 1, true)
check(true, 1, true)
check(true, 1)
check(true, 2049) # Also crosses the idle storage release threshold on 32-bit.
proc policyStep(ctx: pointer, worker: int): bool {.nimcall, gcsafe.} =
  let p = cast[ptr Probe](ctx)
  let address = p.scheduler.load(moAcquire)
  if address != nil and p.calls < p.width:
    p.issued = true
    {.cast(gcsafe).}:
      let sched {.cursor.} = cast[Scheduler](address)
      doAssert sched.schedulePinned(worker, receive(p, p.calls))
  false

proc opportunity(ctx: pointer, worker: int): bool {.nimcall, gcsafe.} =
  let p = cast[ptr Probe](ctx)
  p.longest = max(p.longest, p.calls - p.lastPoll)
  p.lastPoll = p.calls
  inc p.polls
  false

proc continuousPolicy() =
  # A producer in the policy supplies just one task at each empty scan.
  # Resetting the budget on each refusal would hide all I/O opportunities.
  var state = Probe(pinned: true, width: 2 * CpsMtIoPollQuantum + 1)
  let rt = newCurrentThreadRuntime()
  let sched = newScheduler(rt, 1, pinWorkers = false, reactorCtx = addr state,
    reactorShouldDrain = policyStep, reactorPollNow = opportunity, reactorPoll = blockingPoll)
  state.scheduler.store(cast[pointer](sched), moRelease)
  let limit = getMonoTime() + initDuration(seconds = 5)
  while not state.done.load(moAcquire) and getMonoTime() < limit: cpuRelax()
  sched.shutdownScheduler()
  doAssert state.calls == state.width and state.misplaced == 0
  doAssert state.earlyParks == 0 and state.polls >= 2
  doAssert max(state.longest, state.calls - state.lastPoll) <= CpsMtIoPollQuantum

continuousPolicy()
echo "PASS: reactor hooks cannot hide local work or consume the next I/O turn"

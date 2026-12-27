## A nil task is the dequeue miss sentinel. It must not hide a later real
## callback and make an owner with a live FIFO enter its blocking hook.
import std/[atomics, monotimes, os, times]
import cps/mt

type Probe = object
  scheduler: pointer
  accepted, issued: bool
  called, earlyParks: int
  done: Atomic[bool]

proc submit(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    let p = cast[ptr Probe](ctx)
    let scheduler {.cursor.} = cast[Scheduler](p.scheduler)
    p.accepted = scheduler.schedulePinned(worker, default(SchedulerTask))
    doAssert scheduler.schedulePinned(worker, proc() {.gcsafe.} =
      inc p.called
      p.done.store(true, moRelease))
    p.issued = true

proc pollOwner(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  let p = cast[ptr Probe](ctx)
  if p.issued and p.called == 0: inc p.earlyParks

var state: Probe
let rt = newCurrentThreadRuntime()
let sched = newScheduler(rt, 1, pinWorkers = false,
  reactorCtx = addr state, reactorPoll = pollOwner)
state.scheduler = cast[pointer](sched)
doAssert sched.schedulePinnedCall(0, submit, addr state)
let limit = getMonoTime() + initDuration(seconds = 5)
while not state.done.load(moAcquire) and getMonoTime() < limit: sleep(1)
sched.shutdownScheduler()
doAssert state.called == 1 and state.earlyParks == 0 and not state.accepted
echo "PASS: empty owner submission is rejected before the next valid callback"

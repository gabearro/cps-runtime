## A reactor may post work yet report no I/O. It need not signal itself.
## The blocking hook records an early park and returns without sleeping.
import std/[atomics, monotimes, times]
import cps/mt

type Probe = object
  scheduler: Atomic[pointer]
  pinned: bool
  width: int
  issued: bool
  calls, earlyParks, misplaced: int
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

proc blockingPoll(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  let p = cast[ptr Probe](ctx)
  if p.issued and p.calls < p.width: inc p.earlyParks

proc check(pinned: bool, width: int) =
  var state = Probe(pinned: pinned, width: width)
  let rt = newCurrentThreadRuntime()
  let sched = newScheduler(rt, 1, maxGlobalQueue = 2, pinWorkers = false,
    reactorCtx = addr state, reactorPollNow = probeNow, reactorPoll = blockingPoll)
  state.scheduler.store(cast[pointer](sched), moRelease)
  let limit = getMonoTime() + initDuration(seconds = 5)
  while not state.done.load(moAcquire) and getMonoTime() < limit: cpuRelax()
  sched.shutdownScheduler()
  doAssert state.calls == width and state.misplaced == 0
  doAssert state.earlyParks == 0, "parked with local work after poll, pinned=" & $pinned

check(false, 1)
check(true, 1)
check(true, 2049) # Also crosses the idle storage release threshold on 32-bit.
echo "PASS: an empty I/O result cannot park a worker with fresh local work"

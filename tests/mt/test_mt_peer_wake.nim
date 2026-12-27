## A blocking reactor hook can schedule work while still marked parked.
## Hold all workers at explicit gates until the wake sequence is known.
import std/[atomics, monotimes, times]
import cps/mt

type Fanout = object
  workers, owner, jobs: int
  active: set[range[0..3]]
  scheduler: Atomic[pointer]
  arrived: Atomic[int]
  sent, released: Atomic[bool]
  count: int
  targets: array[6, int]

var completed: Atomic[int]

proc job() {.gcsafe.} =
  discard completed.fetchAdd(1, moRelease)

proc wake(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  let gate = cast[ptr Fanout](ctx)
  # Only the producer can signal before release. Ignore shutdown wakes.
  if not gate.released.load(moAcquire):
    if gate.count < gate.targets.len: gate.targets[gate.count] = worker
    inc gate.count

proc poll(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  let gate = cast[ptr Fanout](ctx)
  if gate.released.load(moAcquire): return
  discard gate.arrived.fetchAdd(1, moAcquireRelease)
  if worker == gate.owner:
    while gate.arrived.load(moAcquire) < gate.workers or gate.scheduler.load(moAcquire) == nil:
      if gate.released.load(moAcquire): return
      cpuRelax()
    {.cast(gcsafe).}:
      let sched {.cursor.} = cast[Scheduler](gate.scheduler.load(moAcquire))
      for _ in 0 ..< gate.jobs: sched.schedule(job)
    gate.sent.store(true, moRelease)
  while not gate.released.load(moAcquire): cpuRelax()

proc setup(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  # Stand-ins for busy peers wait before publishing their parked flag.
  if worker in cast[ptr Fanout](ctx).active: poll(ctx, worker)

proc check(workers, owner: int, active: set[range[0..3]], expected: openArray[int]) =
  # The first queued job has no competing backlog and needs no wake.
  var gate = Fanout(workers: workers, owner: owner, active: active, jobs: expected.len + 1)
  completed.store(0, moRelaxed)
  let rt = newCurrentThreadRuntime()
  let sched = newScheduler(rt, workers, pinWorkers = false, reactorCtx = addr gate,
    reactorSetup = setup, reactorPoll = poll, reactorWake = wake)
  gate.scheduler.store(cast[pointer](sched), moRelease)
  let limit = getMonoTime() + initDuration(seconds = 3)
  while not gate.sent.load(moAcquire) and getMonoTime() < limit: cpuRelax()
  let sent = gate.sent.load(moAcquire)
  gate.released.store(true, moRelease)
  sched.shutdownScheduler()
  doAssert sent and completed.load(moAcquire) == gate.jobs
  doAssert gate.count == expected.len
  for i, worker in expected: doAssert gate.targets[i] == worker

check(1, 0, {}, [0])
check(2, 1, {0}, [1])
check(2, 0, {}, [1])
check(4, 2, {0, 1}, [3, 3])
check(4, 1, {}, [0, 2, 3, 0, 2, 3])
echo "PASS: fan-out wakes peers in rotation and preserves a solitary poller's signal"

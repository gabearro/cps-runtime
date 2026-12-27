## Hold the owner until every requested source has published its work.
## Check each source only while still runnable, including its initial gap.
import std/[atomics, importutils, monotimes, times]
import cps/mt
import cps/mt/scheduler {.all.}

const
  Depth = 67 # spill the inline owner storage, leave a partial source turn
  TestBurst = 4

type
  Source = enum inbox, owner, cpu, injection
  Mode = enum normal, postInPoll, duringShutdown
  State = object
    scheduler: pointer
    active: set[Source]
    mode: Mode
    ready, start, done: Atomic[bool]
    observing, inPoll, posted: bool
    count, last, worst: array[Source, int]
    total, target, lastPoll, longestPoll, polls, faults: int

var probe: Atomic[pointer]
proc state(): ptr State = cast[ptr State](probe.load(moAcquire))

template awaitTrue(flag: untyped) =
  block:
    let limit = getMonoTime() + initDuration(seconds = 5)
    while not (flag) and getMonoTime() < limit: cpuRelax()
    doAssert flag

proc record(src: Source, id = -1) {.gcsafe.} =
  let p = state()
  if not p.observing or p.inPoll or currentWorkerId != 0: inc p.faults
  if src notin p.active or (id >= 0 and p.count[src] != id): inc p.faults
  inc p.count[src]
  inc p.total
  p.worst[src] = max(p.worst[src], p.total - p.last[src])
  p.last[src] = p.total
  if p.total == p.target:
    p.observing = false
    p.done.store(true, moRelease)

proc pinned(id: int): SchedulerTask =
  result = proc() {.gcsafe.} = record(owner, id)
proc resume(c: sink Continuation): Continuation =
  let p = state()
  if p.count[owner] mod 2 != 1: inc p.faults
  record(owner)
  halt(c)
proc cpuStep() {.gcsafe.} = record(cpu)
proc externalStep() {.gcsafe.} = record(injection)
proc rawStep(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  record(inbox, cast[int](ctx) - 1)

proc prime(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  privateAccess(Scheduler)
  privateAccess(SchedulerObj)
  let p = state()
  {.cast(gcsafe).}:
    let sched {.cursor.} = cast[Scheduler](p.scheduler)
    for i in 0 ..< Depth:
      if owner in p.active:
        if i mod 2 == 0:
          doAssert sched.schedulePinned(worker, pinned(i))
        else:
          sched.scheduleContinuation(Continuation.newContinuation(resume))
      if cpu in p.active: sched.schedule(cpuStep)
    p.ready.store(true, moRelease)
    awaitTrue p.start.load(moAcquire)
    if p.mode == duringShutdown: awaitTrue sched.obj.shutdown.load(moAcquire)
  p.observing = true

proc poll(ctx: pointer, worker: int): bool {.nimcall, gcsafe.} =
  let p = cast[ptr State](ctx)
  if not p.observing: return false
  if p.inPoll: inc p.faults
  p.inPoll = true
  inc p.polls
  p.longestPoll = max(p.longestPoll, p.total - p.lastPoll)
  p.lastPoll = p.total
  if p.mode == postInPoll and not p.posted:
    p.posted = true
    {.cast(gcsafe).}:
      let sched {.cursor.} = cast[Scheduler](p.scheduler)
      doAssert sched.schedulePinned(worker, pinned(Depth))
  p.inPoll = false
  false

proc exercise(active: set[Source], mode = normal) =
  let extra = int(mode == postInPoll)
  var p = State(active: active, mode: mode, target: Depth * active.card + extra)
  probe.store(addr p, moRelease)
  let rt = newCurrentThreadRuntime()
  let s = newScheduler(rt, 1, maxGlobalQueue = 128, pinWorkers = false,
                       reactorCtx = addr p, reactorPollNow = poll)
  p.scheduler = cast[pointer](s)
  doAssert s.schedulePinnedCall(0, prime, nil)
  awaitTrue p.ready.load(moAcquire)
  for i in 1 .. Depth:
    if inbox in active: doAssert s.schedulePinnedCall(0, rawStep, cast[pointer](i))
    if injection in active: s.schedule(externalStep)
  p.start.store(true, moRelease)
  if mode != duringShutdown: awaitTrue p.done.load(moAcquire)
  s.shutdownScheduler()
  probe.store(nil, moRelease)
  doAssert p.total == p.target and p.faults == 0
  for source in active:
    doAssert p.count[source] == Depth + int(source == owner) * extra
    doAssert p.worst[source] <= 1 + (active.card - 1) * TestBurst,
      $source & " service gap " & $p.worst[source] & " active=" & $active
  if mode == duringShutdown:
    doAssert p.polls == 0
  else:
    doAssert max(p.longestPoll, p.total - p.lastPoll) <= CpsMtIoPollQuantum
  doAssert p.posted == (mode == postInPoll)

const allSources = {inbox, owner, cpu, injection}
for bits in 1 .. 15:
  var active: set[Source]
  for source in Source:
    if (bits and (1 shl ord(source))) != 0: incl active, source
  exercise(active)
if CpsMtIoPollQuantum < 4 * Depth:
  exercise(allSources, postInPoll)
exercise(allSources, duringShutdown)
echo "PASS: bounded service for every active subset, deferred poll submissions and shutdown drain"

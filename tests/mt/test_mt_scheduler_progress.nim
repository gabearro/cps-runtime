## Progress guarantees for stealing, bounded injection and blocking shutdown.
## All gates use unmanaged atomics to keep the fixtures valid under ARC/ORC.
import std/[atomics, os, monotimes, times]
import cps/mt

template waitFor(condition: untyped) =
  block:
    let deadline = getMonoTime() + initDuration(seconds = 3)
    while not (condition) and getMonoTime() < deadline:
      sleep(1)
    doAssert condition

var workReady, releaseOwners: Atomic[bool]
var stolen: Atomic[bool]

proc setupSteal(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  if worker == 0:
    waitFor releaseOwners.load(moAcquire)
  elif worker == 1:
    # First victim of worker 1 is worker 2 with the scheduler's fixed seed.
    waitFor workReady.load(moAcquire)

proc offerWork(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    let sched {.cursor.} = cast[Scheduler](ctx)
    sched.schedule(proc() {.gcsafe.} =
      stolen.store(currentWorkerId == 1, moRelease))
    workReady.store(true, moRelease)
    waitFor releaseOwners.load(moAcquire)

proc testSteal() =
  let rt = newCurrentThreadRuntime()
  let sched = newScheduler(rt, 3, reactorSetup = setupSteal, pinWorkers = false)
  doAssert sched.schedulePinnedCall(2, offerWork, cast[pointer](sched))
  waitFor stolen.load(moAcquire)
  releaseOwners.store(true, moRelease)
  sched.shutdownScheduler()
  echo "PASS: an idle worker considers every victim before parking"

# The sparse reactor skips the opportunistic poll before a steal.
# Keep the owner occupied until its peer drains the entire deque.
const StolenJobs = 256
var stealReady: Atomic[bool]
var stolenJobsRun, firstProbe: Atomic[int]

proc awaitBatch(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  if worker == 1: waitFor stealReady.load(moAcquire)

proc sparselyRegistered(ctx: pointer, worker: int): bool {.nimcall, gcsafe.} =
  false

proc probeSteals(ctx: pointer, worker: int): bool {.nimcall, gcsafe.} =
  if worker == 1 and firstProbe.load(moRelaxed) == 0:
    firstProbe.store(stolenJobsRun.load(moRelaxed), moRelease)
  false

proc stolenStep() {.gcsafe.} =
  doAssert currentWorkerId == 1
  if stolenJobsRun.fetchAdd(1, moAcquireRelease) == 0:
    # Exceed the time slice even with a large configured task quantum.
    sleep(1)

proc offerBatch(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    let sched {.cursor.} = cast[Scheduler](ctx)
    for i in 0 ..< StolenJobs:
      sched.schedule(stolenStep)
    stealReady.store(true, moRelease)
    waitFor stolenJobsRun.load(moAcquire) == StolenJobs

proc testStealProgress() =
  let rt = newCurrentThreadRuntime()
  let sched = newScheduler(rt, 2, reactorSetup = awaitBatch,
    reactorShouldDrain = sparselyRegistered, reactorPollNow = probeSteals,
    pinWorkers = false)
  doAssert sched.schedulePinnedCall(0, offerBatch, cast[pointer](sched))
  waitFor stolenJobsRun.load(moAcquire) == StolenJobs
  sched.shutdownScheduler()
  doAssert firstProbe.load(moAcquire) in 1 .. 8,
    "the worker must check its reactor while stealing"
  echo "PASS: a stream of stolen tasks still yields to a sparse reactor"

var ownersReady, sent, callbacks, localRuns, fillers: Atomic[int]
var ringsFull: Atomic[bool]

proc fillInjection() {.gcsafe.} =
  discard fillers.fetchAdd(1, moRelease)

proc rendezvous() {.gcsafe.} =
  discard callbacks.fetchAdd(1, moAcquireRelease)
  waitFor callbacks.load(moAcquire) == 2
  waitFor ringsFull.load(moAcquire)

proc fillAndSend(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    let sched {.cursor.} = cast[Scheduler](ctx)
    # Fill this worker's 16 inline slots and grow the owner FIFO.
    for i in 0 ..< 18:
      doAssert sched.schedulePinned(worker, proc() {.gcsafe.} =
        discard localRuns.fetchAdd(1, moRelease))
    discard ownersReady.fetchAdd(1, moAcquireRelease)
    waitFor ownersReady.load(moAcquire) == 2
    # Each worker invokes a callback from the other worker. Returning
    # the closure must never wait for the other worker.
    doAssert sched.schedulePinned(1 - worker, rendezvous)
    discard sent.fetchAdd(1, moAcquireRelease)
    waitFor sent.load(moAcquire) == 2

proc testRemoteRelease() =
  let rt = newCurrentThreadRuntime()
  let sched = newScheduler(rt, 2, maxGlobalQueue = 4, pinWorkers = false)
  for worker in 0..1:
    doAssert sched.schedulePinnedCall(worker, fillAndSend, cast[pointer](sched))
  waitFor callbacks.load(moAcquire) == 2
  # Both workers are inside callbacks. Fill both two-slot injection
  # shards using an external producer before either closure can return.
  for i in 0 ..< 4: sched.schedule(fillInjection)
  ringsFull.store(true, moRelease)
  waitFor localRuns.load(moAcquire) == 36 and fillers.load(moAcquire) == 4
  sched.shutdownScheduler()
  echo "PASS: remote closure returns progress when both injection rings are full"

var callbacksRun, cpuAt: Atomic[int]
var schedulerPtr: pointer

proc repeatPinned() {.gcsafe.} =
  if callbacksRun.fetchAdd(1, moAcquireRelease) < 10_000:
    {.cast(gcsafe).}:
      let scheduler {.cursor.} = cast[Scheduler](schedulerPtr)
      doAssert scheduler.schedulePinned(0, repeatPinned)

proc startPinnedChain() {.gcsafe.} =
  {.cast(gcsafe).}:
    let scheduler {.cursor.} = cast[Scheduler](schedulerPtr)
    scheduler.schedule(proc() {.gcsafe.} =
      cpuAt.store(callbacksRun.load(moAcquire), moRelease))
    doAssert scheduler.schedulePinned(0, repeatPinned)

proc testCpuProgress() =
  let rt = newCurrentThreadRuntime()
  let sched = newScheduler(rt, 1, pinWorkers = false)
  schedulerPtr = cast[pointer](sched)
  cpuAt.store(-1, moRelaxed)
  sched.schedule(startPinnedChain)
  waitFor callbacksRun.load(moAcquire) == 10_001
  sched.shutdownScheduler()
  doAssert cpuAt.load(moAcquire) in 0 ..< 10_000
  echo "PASS: a self-rescheduling callback cannot starve the CPU deque"

var started, rejected, stopped: Atomic[bool]

proc submitDuringShutdown() {.gcsafe.} =
  {.cast(gcsafe).}:
    let rt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
    started.store(true, moRelease)
    # A rejected callback signals that the scheduler has begun joining us.
    while rt.pinnedCallbackDispatcher(currentWorkerId, proc() {.closure.} = discard):
      sleep(1)
    try:
      discard spawnBlocking(proc(): int {.gcsafe.} = 42)
    except ValueError:
      rejected.store(true, moRelease)

proc shutdownWithSubmission() {.thread.} =
  {.cast(gcsafe).}:
    let rt = newMultiThreadRuntime(numWorkers = 1, numBlockingThreads = 1, pinWorkers = false)
    doAssert rt.pinnedCallbackDispatcher(0, submitDuringShutdown)
    waitFor started.load(moAcquire)
    rt.shutdownMtRuntime()
    stopped.store(true, moRelease)

proc testShutdown() =
  var owner: Thread[void]
  createThread(owner, shutdownWithSubmission)
  waitFor stopped.load(moAcquire)
  joinThread(owner)
  doAssert rejected.load(moAcquire)
  echo "PASS: shutdown rejects late blocking submissions without deadlocking"

var pollStarted, pollStopped: Atomic[bool]

proc alwaysReady(ctx: pointer, worker: int): bool {.nimcall, gcsafe.} =
  pollStarted.store(true, moRelease)
  true

proc shutdownWithReadyReactor() {.thread.} =
  {.cast(gcsafe).}:
    let rt = newCurrentThreadRuntime()
    let sched = newScheduler(rt, 1, reactorPollNow = alwaysReady, pinWorkers = false)
    waitFor pollStarted.load(moAcquire)
    sched.shutdownScheduler()
    pollStopped.store(true, moRelease)

proc testReactorShutdown() =
  var owner: Thread[void]
  createThread(owner, shutdownWithReadyReactor)
  waitFor pollStopped.load(moAcquire)
  joinThread(owner)
  echo "PASS: an always-ready reactor cannot delay scheduler shutdown forever"

# A local job submits one successor each time it returns. A worker
# with no available thieves must still service the older job first.
var
  repostOwner {.threadvar.}: pointer
  younger {.threadvar.}: int
  serviced {.threadvar.}: int
  beforeOlder: Channel[int]

proc repost() {.gcsafe.} =
  inc younger
  if younger < 4096:
    {.cast(gcsafe).}:
      let s {.cursor.} = cast[Scheduler](repostOwner)
      s.schedule(repost)
  elif serviced >= 0:
    beforeOlder.send(serviced)

proc olderJob() {.gcsafe.} =
  doAssert serviced == -1
  serviced = younger
  if younger == 4096: beforeOlder.send(serviced)

proc startChain(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    let s {.cursor.} = cast[Scheduler](ctx)
    repostOwner = ctx
    younger = 0
    serviced = -1
    s.schedule(olderJob)
    s.schedule(repost)

proc testLocalService() =
  beforeOlder.open()
  let rt = newCurrentThreadRuntime()
  let s = newScheduler(rt, 1)
  doAssert s.schedulePinnedCall(0, startChain, cast[pointer](s))
  let count = beforeOlder.recv()
  s.shutdownScheduler()
  beforeOlder.close()
  doAssert count == 0, "younger CPU submissions bypassed the older job"
  echo "PASS: local work cannot be starved by self-resubmission"

when isMainModule:
  testLocalService()
  testSteal()
  testStealProgress()
  testRemoteRelease()
  testCpuProgress()
  testShutdown()
  testReactorShutdown()

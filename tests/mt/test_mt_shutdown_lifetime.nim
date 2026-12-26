## Multithreaded-runtime shutdown ownership regressions.
##
## Workers must outlive remote uses of their closures and reactors. Repeating
## concurrent completion followed by immediate shutdown also catches allocator
## corruption that a single run can miss.

when not (compileOption("gc", "atomicArc") or compileOption("gc", "arc") or
          compileOption("gc", "orc")):
  {.error: "test requires --mm:arc, --mm:orc, or --mm:atomicArc".}

import cps/mt
import cps/transform
import std/[atomics, os]

const ShutdownRounds = 32

for round in 0 ..< ShutdownRounds:
  let loop = initMtRuntime(numWorkers = 2)
  var callbackHits: Atomic[int]
  callbackHits.store(0, moRelaxed)

  proc exerciseShutdown(): CpsVoidFuture {.cps.} =
    let gate = newCpsVoidFuture()
    gate.ensureShared()
    for callbackIdx in 0 ..< 16:
      gate.addCallback(proc() =
        discard callbackIdx
        discard callbackHits.fetchAdd(1, moAcquireRelease)
      )
    let completer = spawnBlocking(proc() {.gcsafe.} =
      {.cast(gcsafe).}:
        gate.complete()
    )
    await gate
    await completer
    while callbackHits.load(moAcquire) != 16:
      await cpsYield()

  runCps(exerciseShutdown())
  doAssert callbackHits.load(moAcquire) == 16
  loop.shutdownMtRuntime()

echo "PASS: repeated MT runtime shutdown preserves worker-owned lifetimes"

template waitFor(condition: untyped) =
  block:
    var attempts = 0
    while not (condition):
      inc attempts
      doAssert attempts < 3000, "timed out waiting for " & astToStr(condition)
      sleep(1)

# Delay consumption until the submitting thread has exited. The receiver
# must own the complete call, including argument storage and queue node.
var held, proceed: Atomic[bool]
var delivered: Atomic[int]

proc holdWorker(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  held.store(true, moRelease)
  waitFor proceed.load(moAcquire)

proc verifyCall(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  doAssert worker == 0 and currentWorkerId == worker
  doAssert delivered.fetchAdd(1, moAcquireRelease) == cast[int](ctx)

proc sendThenExit(ctx: pointer) {.thread.} =
  let scheduler {.cursor.} = cast[Scheduler](ctx)
  for i in 0 ..< 128:
    doAssert scheduler.schedulePinnedCall(0, verifyCall, cast[pointer](i))

block testQueuedCallsAfterSenderExits:
  let runtime = newCurrentThreadRuntime()
  let scheduler = newScheduler(runtime, numWorkers = 1, pinWorkers = false)
  doAssert scheduler.schedulePinnedCall(0, holdWorker, nil)
  waitFor held.load(moAcquire)
  var sender: Thread[pointer]
  createThread(sender, sendThenExit, cast[pointer](scheduler))
  joinThread(sender)
  doAssert delivered.load(moAcquire) == 0
  proceed.store(true, moRelease)
  waitFor delivered.load(moAcquire) == 128
  scheduler.shutdownScheduler()
  echo "PASS: queued calls survive sender exit and preserve FIFO order"

# A closure invoked on a different worker is still owned by its creator.
# Shutdown must keep the idle creator alive until the release comes back.
var remoteInvocations, ownerReleases: Atomic[int]

type ShutdownSentinel = object
  ownerThread: int

proc `=destroy`(sentinel: ShutdownSentinel) =
  if sentinel.ownerThread != 0:
    doAssert currentWorkerId == 0 and getThreadId() == sentinel.ownerThread
    discard ownerReleases.fetchAdd(1, moRelease)

proc noop(ctx: pointer, worker: int) {.nimcall, gcsafe.} = discard

proc delayedRemoteTask(ctx: pointer): SchedulerTask =
  let sentinel = ShutdownSentinel(ownerThread: getThreadId())
  result = proc() {.gcsafe.} =
    doAssert currentWorkerId == 1 and getThreadId() != sentinel.ownerThread
    discard remoteInvocations.fetchAdd(1, moRelease)
    # A rejected submission tells us shutdown has actually begun. Leave
    # the creator time to reach its idle path before returning the closure.
    let scheduler {.cursor.} = cast[Scheduler](ctx)
    waitFor not scheduler.schedulePinnedCall(1, noop, nil)
    sleep(20)

proc submitRemoteTask(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  let scheduler {.cursor.} = cast[Scheduler](ctx)
  doAssert scheduler.schedulePinned(1, delayedRemoteTask(ctx))

block testRemoteReleaseDuringShutdown:
  let runtime = newCurrentThreadRuntime()
  let scheduler = newScheduler(runtime, numWorkers = 2, pinWorkers = false)
  doAssert scheduler.schedulePinnedCall(0, submitRemoteTask, cast[pointer](scheduler))
  waitFor remoteInvocations.load(moAcquire) > 0
  scheduler.shutdownScheduler()
  doAssert remoteInvocations.load(moAcquire) == 1
  doAssert ownerReleases.load(moAcquire) == 1
  echo "PASS: shutdown returns a remote closure to its creator exactly once"

# Shutdown borrows the reactor while waking it. Make poll return during
# that wake so the worker is ready to drop the reactor before wake returns.
var pollStarted, wakeInFlight, pollReturning, teardownAfterWake: Atomic[bool]

proc shutdownPoll(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  pollStarted.store(true, moRelease)
  waitFor wakeInFlight.load(moAcquire)
  pollReturning.store(true, moRelease)

proc shutdownWake(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  wakeInFlight.store(true, moRelease)
  waitFor pollReturning.load(moAcquire)
  sleep(20)
  wakeInFlight.store(false, moRelease)

proc shutdownTeardown(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  teardownAfterWake.store(not wakeInFlight.load(moAcquire), moRelease)

block testWakeBeforeTeardown:
  let runtime = newCurrentThreadRuntime()
  let scheduler = newScheduler(runtime, numWorkers = 1, pinWorkers = false,
    reactorPoll = shutdownPoll, reactorWake = shutdownWake,
    reactorTeardown = shutdownTeardown)
  waitFor pollStarted.load(moAcquire)
  scheduler.shutdownScheduler()
  doAssert teardownAfterWake.load(moAcquire)
  echo "PASS: reactor teardown waits for the shutdown wake to finish"

# Start shutdown at the transition into the worker's first selector wait.
# There is no submission, timer, or second worker to supply an incidental
# wake. The worker must either skip poll or receive the shutdown signal.
var atParkGate, leaveParkGate, selectorWoken: Atomic[bool]

proc parkGate(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  atParkGate.store(true, moRelease)
  while not leaveParkGate.load(moAcquire): cpuRelax()

proc boundedPoll(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  # A real selector blocks indefinitely on a missed wake. Put the bound
  # inside the hook so a failure reports the cause rather than hanging join.
  for i in 0 ..< 512:
    if selectorWoken.load(moAcquire): return
    cpuRelax()
  waitFor selectorWoken.load(moAcquire)

proc signalPoll(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  selectorWoken.store(true, moRelease)

block testShutdownWhileParking:
  let runtime = newCurrentThreadRuntime()
  for offset in 0 ..< 512:
    atParkGate.store(false, moRelaxed)
    leaveParkGate.store(false, moRelaxed)
    selectorWoken.store(false, moRelaxed)
    let scheduler = newScheduler(runtime, numWorkers = 1, maxGlobalQueue = 8,
      pinWorkers = false, reactorSetup = parkGate, reactorPoll = boundedPoll,
      reactorWake = signalPoll)
    while not atParkGate.load(moAcquire): sleep(0)
    leaveParkGate.store(true, moRelease)
    # Sweep fixed instruction offsets across the worker's empty queue checks.
    for i in 0 ..< offset: discard atParkGate.load(moRelaxed)
    scheduler.shutdownScheduler()
  echo "PASS: a worker entering a blocking poll cannot miss shutdown"

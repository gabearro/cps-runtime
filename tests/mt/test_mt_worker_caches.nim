## A CPS worker owns the lifetime of its thread-local caches, including
## workers that leave the setup barrier early. No other thread frees them.
import std/atomics
import cps/runtime
import cps/transform
from cps/runtime {.all.} as signalCache import completedWrites, completedReads
from cps/transform {.all.} as frameCache import freeFrames
import cps/mt/[scheduler, threadpool, reactorpool]
import cps/private/worker_caches

var exits: Atomic[int]
var thread {.threadvar.}: int

proc late() {.nimcall, gcsafe, raises: [].} =
  doAssert thread == getThreadId()
  doAssert not tryRegisterThreadCache(late)
  # A late shutdown hook can still complete inline but may not populate
  # an empty cache or resurrect an already dropped cache.
  doAssert cachedCompletedVoidFuture().finished
  doAssert cachedCompletedFuture(true).finished
  doAssert completedWrites[0] == nil and completedReads[0] == nil
  discard exits.fetchAdd(1, moRelease)

proc prepare(populate: bool) {.gcsafe.} =
  thread = getThreadId()
  # The first registered callback runs last. Re-registering the same
  # cleanup must not run it twice or consume any further slots.
  for i in 0 ..< 20:
    doAssert tryRegisterThreadCache(late)
  if populate:
    doAssert cachedCompletedVoidFuture().finished
    when declared(isUniqueRef) and declared(onThreadDestruction):
      doAssert completedWrites[0] != nil

proc setup(ctx: pointer, i: int) {.gcsafe.} =
  prepare(i != 0)
  if i == 1 and ctx != nil:
    raise newException(ValueError, "setup declined")

proc blockingSetup(ctx: pointer) {.gcsafe.} = prepare(false)
proc reactorSetup(i: int) {.gcsafe.} = prepare(true)

proc consume(gate: CpsVoidFuture): CpsPoll[int] {.cps.} =
  await gate
  return 42

var order {.threadvar.}: int

proc record[i: static int]() {.nimcall, gcsafe, raises: [].} =
  doAssert order == i
  dec order

proc crowded() {.thread.} =
  beginWorkerCaches()
  doAssert not tryRegisterThreadCache(nil)
  for hook in [record[0], record[1], record[2], record[3],
               record[4], record[5], record[6], record[7]]:
    doAssert tryRegisterThreadCache(hook)
  doAssert not tryRegisterThreadCache(record[8])
  doAssert tryRegisterThreadCache(record[2])
  # Exhaustion disables caching without losing a successful completion.
  doAssert cachedCompletedFuture(true).read()
  {.cast(gcsafe).}:
    doAssert consume(cachedCompletedVoidFuture()).read() == 42
  doAssert completedWrites[0] == nil and completedReads[0] == nil
  for cell in freeFrames: doAssert cell == nil
  order = 7
  endWorkerCaches()
  doAssert order == -1

proc reuse() {.thread.} =
  # Keep a caller's two references across the explicit cache release.
  beginWorkerCaches()
  let signal = cachedCompletedVoidFuture()
  let flag = cachedCompletedFuture(true)
  {.cast(gcsafe).}:
    doAssert consume(signal).read() == 42
  when declared(isUniqueRef) and declared(onThreadDestruction):
    doAssert completedWrites[0] == signal and completedReads[0] == flag
    when not defined(cpp):
      doAssert freeFrames[0] != nil
  endWorkerCaches()
  doAssert signal.finished and flag.read()
  doAssert completedWrites[0] == nil and completedReads[0] == nil
  {.cast(gcsafe).}:
    doAssert consume(cachedCompletedVoidFuture()).read() == 42
  doAssert completedWrites[0] == nil
  for cell in freeFrames: doAssert cell == nil

var raw: Thread[void]
createThread(raw, crowded)
joinThread(raw)
createThread(raw, reuse)
joinThread(raw)
let rt = newCurrentThreadRuntime()
let workers = newScheduler(rt, 3, maxGlobalQueue = 64, reactorSetup = setup,
                           waitForSetup = true)
workers.shutdownScheduler()
doAssert exits.load(moAcquire) == 3
var refused = false
try:
  let failed = newScheduler(rt, 3, maxGlobalQueue = 64, reactorSetup = setup,
                            reactorCtx = addr refused, waitForSetup = true)
  failed.shutdownScheduler()
except ResourceExhaustedError:
  refused = true
doAssert refused and exits.load(moAcquire) == 6
let blocking = newThreadPool(2, workerSetup = blockingSetup, maxPendingTasks = 64)
blocking.shutdown()
doAssert exits.load(moAcquire) == 8
let reactors = startReactorPool(reactorSetup, numReactors = 2, pinReactors = false)
reactors.shutdown()
doAssert exits.load(moAcquire) == 10
echo "PASS: local cache shutdown on all workers and failed setup"

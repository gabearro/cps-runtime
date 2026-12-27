## Verify that the MT runtime executes CPS continuations on scheduler workers,
## leaving the reactor thread dedicated to readiness and timer processing.

when not (compileOption("gc", "atomicArc") or compileOption("gc", "arc") or
          compileOption("gc", "orc")):
  {.error: "test requires --mm:arc, --mm:orc, or --mm:atomicArc".}

import cps/mt
import cps/transform
import std/[atomics, os]

let reactorThread = getThreadId()
let loop = initMtRuntime(numWorkers = 2, numBlockingThreads = 1)
var continuationThread: Atomic[int]
continuationThread.store(-1, moRelaxed)

proc recordExecutionThread(): CpsVoidFuture {.cps.} =
  await cpsYield()
  continuationThread.store(getThreadId(), moRelease)

let fut = recordExecutionThread()
var spins = 0
while not fut.finished and spins < 10_000:
  loop.tick()
  inc spins

doAssert fut.finished, "worker-dispatched continuation did not finish"
doAssert not fut.hasError(), "worker-dispatched continuation failed"
let workerThread = continuationThread.load(moAcquire)
doAssert workerThread >= 0, "continuation thread was not recorded"
doAssert workerThread != reactorThread,
  "MT continuation unexpectedly executed on the reactor thread"

loop.shutdownMtRuntime()
echo "PASS: MT continuation executes on a scheduler worker"

# Submit more frames than the injection shard and inline FIFO can hold.
# Resumes must stay deferred and keep their original publication order.
type LabelledFrame = ref object of Continuation
  label: int
var publishing, published, reentered: Atomic[bool]
var resumeCount: Atomic[int]

proc observeResume(c: sink Continuation): Continuation =
  if publishing.load(moAcquire): reentered.store(true, moRelease)
  let expected = resumeCount.fetchAdd(1, moAcquireRelease)
  doAssert LabelledFrame(c).label == expected
  halt(c)

proc publishBatch(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    let scheduler {.cursor.} = cast[Scheduler](ctx)
    publishing.store(true, moRelease)
    for i in 0 ..< 20:
      scheduler.scheduleContinuation(LabelledFrame(fn: observeResume, state: csRunning, label: i))
    publishing.store(false, moRelease)
    published.store(true, moRelease)

block saturatedResumes:
  let rt = newCurrentThreadRuntime()
  let scheduler = newScheduler(rt, numWorkers = 1, maxGlobalQueue = 2,
                               pinWorkers = false)
  doAssert scheduler.schedulePinnedCall(0, publishBatch, cast[pointer](scheduler))
  for i in 0 ..< 3000:
    if published.load(moAcquire): break
    sleep(1)
  doAssert published.load(moAcquire)
  scheduler.shutdownScheduler()
  doAssert not reentered.load(moAcquire)
  doAssert resumeCount.load(moAcquire) == 20
  # A handle retained after shutdown rejects work like the pinned APIs.
  scheduler.scheduleContinuation(Continuation.newContinuation(observeResume))
  scheduler.schedule(proc() {.gcsafe.} =
    discard resumeCount.fetchAdd(1, moAcquireRelease))
  doAssert resumeCount.load(moAcquire) == 20
  echo "PASS: saturated continuations stay deferred and a stopped scheduler rejects work"

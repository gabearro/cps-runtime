## Regression test for owner-pinned callback overflow.
##
## Completing a future must never invoke its await callback inline while the
## future is still draining callbacks. In particular, filling both owner-local
## queues used to make the overflow fallback recurse into the future destructor.

when not (compileOption("gc", "atomicArc") or compileOption("gc", "arc") or
          compileOption("gc", "orc")):
  {.error: "test requires --mm:arc, --mm:orc, or --mm:atomicArc".}

import cps/mt
import cps/transform
import std/[atomics, os]

# A callback that keeps rescheduling itself must not keep earlier overflow
# work stranded in the injection ring. Observe the order on a single worker.
var callbacksRun: Atomic[int]
var overflowAt: Atomic[int]

proc repeatLocal() {.gcsafe.} =
  {.cast(gcsafe).}:
    if callbacksRun.fetchAdd(1, moRelaxed) < 1024:
      let owner {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
      discard owner.pinnedCallbackDispatcher(currentWorkerId, repeatLocal)

block testPinnedProgress:
  let runtime = newMultiThreadRuntime(numWorkers = 1, pinWorkers = false)
  runtime.startMtIoShards(proc(shardId: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      let owner {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
      for i in 0 ..< 16:
        doAssert owner.pinnedCallbackDispatcher(shardId, repeatLocal)
      doAssert owner.pinnedCallbackDispatcher(shardId, proc() {.closure, gcsafe.} =
        overflowAt.store(callbacksRun.load(moRelaxed), moRelease))
    )
  for i in 0 ..< 3000:
    if overflowAt.load(moAcquire) > 0: break
    sleep(1)
  runtime.shutdownMtRuntime()
  doAssert overflowAt.load(moAcquire) in 1 .. 32,
    "local callbacks starved an older overflow callback"

# Draining a fixed batch must still yield to the local CPU deque before
# draining the entire injection ring. Only new arrivals need to check it.
var batchRun: Atomic[int]
var cpuAt: Atomic[int]

block testLocalCpuProgress:
  # A poll quantum of one can run the CPU task first.
  cpuAt.store(-1, moRelaxed)
  let runtime = newCurrentThreadRuntime()
  let scheduler = newScheduler(runtime, numWorkers = 1, pinWorkers = false)
  scheduler.schedule(proc() {.gcsafe.} =
    {.cast(gcsafe).}:
      for i in 0 ..< 64:
        doAssert scheduler.schedulePinned(0, proc() {.gcsafe.} =
          discard batchRun.fetchAdd(1, moRelaxed))
      scheduler.schedule(proc() {.gcsafe.} =
        cpuAt.store(batchRun.load(moRelaxed), moRelease))
  )
  for i in 0 ..< 3000:
    if cpuAt.load(moAcquire) >= 0: break
    sleep(1)
  scheduler.shutdownScheduler()
  doAssert cpuAt.load(moAcquire) in 0 ..< 64,
    "the injection ring crowded out the worker's local CPU deque"
  doAssert batchRun.load(moAcquire) == 64

type GateHolder = ref object
  gate: CpsVoidFuture

proc waitDropAndMark(holder: GateHolder,
                     resumed: ptr Atomic[bool]): CpsVoidFuture {.cps.} =
  await holder.gate
  holder.gate = nil
  resumed[].store(true, moRelease)

let rt = newMultiThreadRuntime(numWorkers = 1, maxSchedulerQueue = 2,
                               pinWorkers = false)
let resumed = cast[ptr Atomic[bool]](allocShared0(sizeof(Atomic[bool])))
resumed[].store(false, moRelaxed)

rt.startMtIoShards(proc(shardId: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    let holder = GateHolder(gate: newCpsVoidFuture())
    discard waitDropAndMark(holder, resumed)

    # Fill the 16-entry owner-local queue and two-entry bounded injection ring.
    # The awaited continuation is therefore forced through the rare overflow.
    for _ in 0 ..< 18:
      doAssert rt.pinnedCallbackDispatcher(shardId,
        proc() {.closure, gcsafe.} = discard)

    holder.gate.complete()
    doAssert holder.gate != nil,
      "pinned overflow resumed an await callback inline during completion"
)

var spins = 0
while not resumed[].load(moAcquire) and spins < 100_000:
  sleep(0)
  inc spins
doAssert resumed[].load(moAcquire), "deferred overflow callback did not run"

rt.shutdownMtRuntime()
deallocShared(resumed)
echo "PASS: owner-pinned overflow remains deferred"

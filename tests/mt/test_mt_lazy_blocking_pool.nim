## Verify that the blocking pool consumes no threads until blocking work exists.

when not (compileOption("gc", "atomicArc") or compileOption("gc", "arc") or
          compileOption("gc", "orc")):
  {.error: "test requires --mm:arc, --mm:orc, or --mm:atomicArc".}

import std/atomics
import cps/mt

let loop = initMtRuntime(numWorkers = 2, numBlockingThreads = 1)
let rt = currentRuntime().runtime
doAssert rt.blockingPoolPtr == nil,
  "blocking pool should not be allocated during MT runtime initialization"

let fut = spawnBlocking(proc(): int {.gcsafe.} = 42)
while not fut.finished:
  loop.tick()

doAssert fut.read() == 42
doAssert rt.blockingPoolPtr != nil,
  "first blocking submission should initialize the blocking pool"

loop.shutdownMtRuntime()
echo "PASS: MT blocking pool initializes lazily"

block rawJobLifetime:
  # No managed closure or future is needed for one-way descriptor release.
  # A successful submission is drained on shutdown. A rejected one remains
  # the caller's responsibility, even if the pool is already retired.
  var finished: Atomic[int]
  proc countJob(ctx: pointer) {.nimcall, gcsafe, raises: [].} =
    discard finished.fetchAdd(1, moRelaxed)
    deallocShared(ctx)
  let pool = newThreadPool(numThreads = 1, maxPendingTasks = 2)
  let accepted = cast[ptr RawPoolJobHeader](allocShared0(sizeof(RawPoolJobHeader)))
  accepted.run = countJob
  doAssert pool.trySubmitRawJob(accepted)
  pool.shutdown()
  doAssert finished.load() == 1
  let rejected = cast[ptr RawPoolJobHeader](allocShared0(sizeof(RawPoolJobHeader)))
  rejected.run = countJob
  doAssert not pool.trySubmitRawJob(rejected)
  deallocShared(rejected)
  doAssert finished.load() == 1
  echo "PASS: owned job is drained and retired pool rejects new work"

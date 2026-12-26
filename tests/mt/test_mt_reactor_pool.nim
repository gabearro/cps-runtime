## Verify sharded reactor startup and cross-thread shutdown.

import cps/reactorpool
import cps/runtime
import cps/eventloop
import std/atomics

var startedMask: Atomic[int]
var localFutureMask: Atomic[int]
var tickMask: Atomic[int]
startedMask.store(0, moRelaxed)
localFutureMask.store(0, moRelaxed)

proc setupShard(shardId: int) {.gcsafe.} =
  discard startedMask.fetchOr(1 shl shardId, moAcquireRelease)
  if newCpsVoidFuture().isLocalFast():
    discard localFutureMask.fetchOr(1 shl shardId, moAcquireRelease)

  # Hold only plain values in the callback. Taking an owning reference
  # here would cover up an early release by the reactor itself.
  {.cast(gcsafe).}:
    let id = tryCurrentRuntime().runtimeId()
    let binding = currentRuntimePointer()
    let loop = getEventLoop()
    doAssert id != 0 and cast[pointer](loop.ownerRuntime) == binding
    doAssert cast[pointer](loop) == cast[pointer](loop.ownerRuntime.eventLoopPtr)
    discard loop.registerTimer(0, proc() =
      # Exercise allocator reuse in the same shard before reading the
      # borrowed runtime after setup. Run this even on immediate shutdown.
      let other = newCurrentThreadRuntime()
      doAssert cast[pointer](other) != binding and other.id != id
      doAssert currentRuntimePointer() == binding
      doAssert tryCurrentRuntime().runtimeId() == id
      doAssert getEventLoop().ownerRuntime.id == id
      discard tickMask.fetchOr(1 shl shardId, moRelease)
    )

proc skipOneShard(shardId: int) {.gcsafe.} =
  if shardId == 1: raise newException(ValueError, "setup failed")
  setupShard(shardId)

# A peer may reject setup before the other shards enter their first
# tick. They must finish their ready work and join before the error reaches
# the caller. The next pool should start with independent bindings.
block:
  var failed = false
  try:
    let unexpected = startReactorPool(skipOneShard, numReactors = 4,
                                      pinReactors = false)
    unexpected.shutdown()
  except CatchableError:
    failed = true
  doAssert failed
  doAssert startedMask.load(moAcquire) == 0b1101
  doAssert tickMask.load(moAcquire) == 0b1101
  startedMask.store(0, moRelaxed)
  localFutureMask.store(0, moRelaxed)
  tickMask.store(0, moRelaxed)

let pool = startReactorPool(setupShard, numReactors = 4)

doAssert startedMask.load(moAcquire) == 0b1111,
  "all reactor shards should execute their setup callback"
when defined(cpsSharedFuturesOnly):
  doAssert localFutureMask.load(moAcquire) == 0,
    "shared-futures-only builds should retain shared-safe futures"
else:
  doAssert localFutureMask.load(moAcquire) == 0b1111,
    "isolated reactor shards should default to local-fast futures"
pool.shutdown()
doAssert tickMask.load(moAcquire) == 0b1111,
  "each reactor must keep its runtime alive after setup and until shutdown"
echo "PASS: sharded reactor pool starts and shuts down"

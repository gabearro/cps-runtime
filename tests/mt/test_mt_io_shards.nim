## Verify that MT scheduler workers own independent event-loop shards.

when not (compileOption("gc", "atomicArc") or compileOption("gc", "arc") or
          compileOption("gc", "orc")):
  {.error: "test requires --mm:arc, --mm:orc, or --mm:atomicArc".}

import std/[atomics, os, monotimes, times]
import cps/mt
import cps/transform
import cps/io/[tcp, streams]

const ShardCount = 4

var setupMask: Atomic[int]
var timerMask: Atomic[int]
var affinityFailures: Atomic[int]

proc setupShard(shardId: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    let expectedBit = 1 shl shardId
    if currentIoShardId != shardId or currentWorkerId != shardId or
       not isReactorThread or
       currentEventLoopPtr != cast[pointer](getEventLoop()):
      discard affinityFailures.fetchAdd(1, moAcquireRelease)
    discard setupMask.fetchOr(expectedBit, moAcquireRelease)
    discard getEventLoop().registerTimer(10, proc() =
      if currentIoShardId != shardId or currentWorkerId != shardId:
        discard affinityFailures.fetchAdd(1, moAcquireRelease)
      discard timerMask.fetchOr(expectedBit, moAcquireRelease)
    )

let rt = newMultiThreadRuntime(numWorkers = ShardCount)
setMainRuntime(rt)
setCurrentRuntime(rt)

doAssert rt.ioShardCount() == ShardCount
rt.startMtIoShards(setupShard)
doAssert setupMask.load(moAcquire) == (1 shl ShardCount) - 1

let deadline = getMonoTime() + initDuration(seconds = 3)
while timerMask.load(moAcquire) != (1 shl ShardCount) - 1 and
      getMonoTime() < deadline:
  sleep(1)

doAssert timerMask.load(moAcquire) == (1 shl ShardCount) - 1,
  "every worker-owned reactor should fire its timer"
doAssert affinityFailures.load(moAcquire) == 0,
  "I/O shard callbacks must remain on their owning scheduler workers"

# Cancellation cleanup is queued on an MT worker. Replace a wait before
# the cancelled callback can run, then reuse the fd for successive reads.
var readinessState: Atomic[int]

proc checkReadiness(): CpsVoidFuture {.cps.} =
  let listener = tcpListen("127.0.0.1", 0)
  let accepting = listener.accept()
  let client = await tcpConnect("127.0.0.1", listener.localPort)
  let server = await accepting
  listener.close()
  for i in 0 ..< 128:
    let cancelled = server.waitReadable(20)
    cancelled.cancel()
    let current = server.waitReadable(1000)
    if i == 0:
      await cpsSleep(35)
      doAssert not current.finished
    await client.AsyncStream.write("x")
    await current
    let received = await server.AsyncStream.read(1)
    doAssert received == "x"
  client.closeImmediately()
  server.closeImmediately()
  doAssert getEventLoop().userIoHandleCount == 0

proc testReadiness(shardId: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    let done = checkReadiness()
    done.addCallback(proc() =
      readinessState.store(if done.hasError: -1 else: 1, moRelease))

rt.startMtIoShards(testReadiness, numShards = 1)
let limit = getMonoTime() + initDuration(seconds = 5)
while readinessState.load(moAcquire) == 0 and getMonoTime() < limit:
  sleep(1)
doAssert readinessState.load(moAcquire) == 1
echo "PASS: Worker-owned TCP readiness survives queued cancellation cleanup"

shutdownMtRuntime(rt)
echo "PASS: MT scheduler workers own independent I/O reactor shards"

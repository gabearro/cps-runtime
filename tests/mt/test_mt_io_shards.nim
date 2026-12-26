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

doAssert ioShardCount(rt) == ShardCount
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

type WorkerReadLog = ref object
  owner, resumed, cleaned: int

proc readOnOwner(peer: TcpStream, log: WorkerReadLog, failRead: bool):
    CpsFuture[string] {.cps.} =
  defer:
    doAssert currentWorkerId == log.owner
    inc log.cleaned
  await peer.waitReadableFrame(2000)
  doAssert currentWorkerId == log.owner and currentIoShardId == log.owner
  inc log.resumed
  if failRead: raise newException(ValueError, "worker read failed")
  let value = await peer.AsyncStream.read(1)
  await cpsYield()
  doAssert currentWorkerId == log.owner
  return value

proc checkFrameReads(peer, client: TcpStream): CpsVoidFuture {.cps.} =
  let log = WorkerReadLog(owner: currentWorkerId)
  let abandoned = readOnOwner(peer, log, false)
  doAssert not abandoned.finished
  abandoned.cancel()
  # Reuse the socket before cancellation callbacks can run. A delayed
  # callback must only be able to retire its own registration.
  let replacement = readOnOwner(peer, log, false)
  doAssert not replacement.finished
  await nextReactorTurn()
  doAssert abandoned.isCancelled and log.cleaned == 1 and log.resumed == 0
  doAssert not replacement.finished
  await client.AsyncStream.write("a")
  let first = await replacement
  doAssert first == "a" and log.cleaned == 2 and log.resumed == 1
  let failure = readOnOwner(peer, log, true)
  doAssert not failure.finished
  await client.AsyncStream.write("b")
  try:
    discard await failure
    doAssert false
  except ValueError as err:
    doAssert err.msg == "worker read failed"
  let second = await readOnOwner(peer, log, false)
  doAssert second == "b" and log.cleaned == 4 and log.resumed == 3
  let closing = readOnOwner(peer, log, false)
  doAssert not closing.finished
  peer.closeImmediately()
  try:
    discard await closing
    doAssert false
  except ConnectionClosedError:
    doAssert log.cleaned == 5 and log.resumed == 3

when defined(linux):
  from std/posix import sysconf, SC_OPEN_MAX, fcntl, F_DUPFD_CLOEXEC, close
  import std/strutils

  proc fdTableSlots(): int =
    # Linux exposes descriptor capacity separately from open file count.
    # procfs is optional, e.g. in a chroot.
    try:
      for line in lines("/proc/self/status"):
        if line.startsWith("FDSize:"): return parseInt(line.splitWhitespace()[1])
    except system.IOError, OSError:
      discard

  proc checkListenerCapacity() =
    # Only this shard opens sockets during this test.
    const Target = 256
    let before = fdTableSlots()
    let listener = tcpListen("127.0.0.1", 0, backlog = Target)
    let after = fdTableSlots()
    if before > 0 and before <= Target div 2 and sysconf(SC_OPEN_MAX) >= Target:
      let probe = fcntl(listener.fd.cint, F_DUPFD_CLOEXEC, cint(Target div 2))
      if probe >= 0:
        discard posix.close(probe)
        doAssert after >= Target
        doAssert probe == Target div 2, "listener retained a duplicate fd"
    listener.close()

proc turnSequence(log: WorkerReadLog, count: int): CpsFuture[int] {.cps.} =
  defer:
    doAssert currentWorkerId == log.owner
    inc log.cleaned
  for i in 0 ..< count:
    await nextReactorTurn()
    doAssert currentWorkerId == log.owner and currentIoShardId == log.owner
    inc log.resumed
  return count

proc checkTurns(): CpsVoidFuture {.cps.} =
  # All three frames are in flight together. Each delivery may immediately
  # rearm its own slot. A cancelled frame must run cleanup exactly once.
  let log = WorkerReadLog(owner: currentWorkerId)
  let first = turnSequence(log, 8)
  let dropped = turnSequence(log, 1)
  let last = turnSequence(log, 16)
  doAssert log.resumed == 0 and not dropped.finished
  dropped.cancel()
  let a = await first
  let b = await last
  doAssert a == 8 and b == 16 and dropped.isCancelled
  doAssert log.cleaned == 3 and log.resumed == a + b

proc checkReadiness(): CpsVoidFuture {.cps.} =
  await checkTurns()
  when defined(linux): checkListenerCapacity()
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
  await checkFrameReads(server, client)
  client.closeImmediately()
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

# A local callback can keep the worker runnable forever. Even if the
# queue never empties, a due timer should not wait a full 64 slow calls.
const PinnedCalls = 48
var pinnedDone, firedAt: Atomic[int]

proc slowChain() {.gcsafe.} =
  {.cast(gcsafe).}:
    let step = pinnedDone.load(moRelaxed)
    if step == 0:
      getEventLoop().registerTimer(0, proc() =
        firedAt.store(pinnedDone.load(moRelaxed), moRelease))
    if step < 16: sleep(1)
    pinnedDone.store(step + 1, moRelease)
    if step + 1 < PinnedCalls:
      doAssert deferCurrentWorker(slowChain)

proc startChain(shardId: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert deferCurrentWorker(slowChain)

rt.startMtIoShards(startChain, numShards = 1)
let chainLimit = getMonoTime() + initDuration(seconds = 5)
while (pinnedDone.load(moAcquire) < PinnedCalls or firedAt.load(moAcquire) == 0) and
      getMonoTime() < chainLimit:
  sleep(1)
doAssert pinnedDone.load(moAcquire) == PinnedCalls
doAssert firedAt.load(moAcquire) in 1 .. 16
echo "PASS: Worker timers progress during a chain of slow local callbacks"

# A burst in one queue must not monopolize a worker. Preload all
# sources before leaving the pinned setup call. Check order and progress
# without measuring wall time or assuming a specific batch size.
const QueueItems = 1024
var readyCount, postedCount, timerCount, progress: Atomic[int]

proc postedItem(ctx: pointer) {.nimcall, gcsafe.} =
  doAssert currentWorkerId == 0
  doAssert postedCount.fetchAdd(1, moAcquireRelease) == cast[int](ctx) - 1

proc readyItem(i: int): proc() {.closure.} =
  result = proc() =
    doAssert currentWorkerId == 0
    doAssert readyCount.fetchAdd(1, moAcquireRelease) == i

proc timerItem(i: int): proc() {.closure.} =
  result = proc() =
    doAssert timerCount.fetchAdd(1, moAcquireRelease) == i
    if i == 0:
      doAssert postedCount.load(moAcquire) < QueueItems
      doAssert readyCount.load(moAcquire) < QueueItems
      # Each worker queue gets one batch, even when the wake descriptor
      # is readable. Another batch must wait until after task selection.
      let beforeReady = readyCount.load(moAcquire)
      let beforePosted = postedCount.load(moAcquire)
      doAssert deferCurrentWorker(proc() =
        doAssert readyCount.load(moAcquire) == beforeReady
        doAssert postedCount.load(moAcquire) == beforePosted
        progress.store(timerCount.load(moAcquire), moRelease))

proc startBurst(shardId: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    let loop = getEventLoop()
    let past = getMonoTime() - initDuration(seconds = 1)
    for i in 0 ..< QueueItems:
      loop.scheduleCallback(readyItem(i))
      loop.postRawToEventLoop(postedItem, cast[pointer](i + 1))
      loop.registerTimerAt(past + initDuration(microseconds = i), timerItem(i))

rt.startMtIoShards(startBurst, numShards = 1)
let burstLimit = getMonoTime() + initDuration(seconds = 5)
while min(readyCount.load(moAcquire),
          min(postedCount.load(moAcquire), timerCount.load(moAcquire))) < QueueItems and
      getMonoTime() < burstLimit:
  sleep(1)
doAssert progress.load(moAcquire) in 1 ..< QueueItems
doAssert readyCount.load(moAcquire) == QueueItems
doAssert postedCount.load(moAcquire) == QueueItems
doAssert timerCount.load(moAcquire) == QueueItems
echo "PASS: Worker callbacks, posts and timers take turns in order"

when defined(posix):
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, read, close
  from std/nativesockets import setBlocking, SocketHandle

  proc testWorkerPoll(shardId: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      # Warm up on ready descriptors, then make the first batch slow
      # enough to yield. Replacing the callbacks while the fds are empty
      # must not deliver leftover events to the new registrations.
      let loop = getEventLoop()
      var peers: array[24, array[2, cint]]
      var slow = false
      var called = 0
      var mark = 'a'
      for pair in peers.mitems:
        doAssert posix.socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
        setBlocking(SocketHandle(pair[0]), false)
        loop.registerRead(int(pair[0]), proc() =
          if slow: sleep(1))
        doAssert posix.write(pair[1], addr mark, 1) == 1
      for i in 0 ..< 6: discard loop.poll()
      slow = true
      discard loop.poll()

      proc replace(fd: cint) =
        var initial: char
        doAssert posix.read(fd, addr initial, 1) == 1 and initial == 'a'
        loop.registerRead(int(fd), proc() =
          var value: char
          doAssert posix.read(fd, addr value, 1) == 1 and value == 'b'
          loop.unregister(SocketHandle(fd))
          inc called
          # A nested poll must not overwrite the outer event buffer.
          if called == 1: discard loop.poll())
      for pair in peers: replace(pair[0])
      discard loop.poll()
      doAssert called == 0
      mark = 'b'
      for pair in peers:
        doAssert posix.write(pair[1], addr mark, 1) == 1
      for i in 0 ..< 128:
        if called == peers.len: break
        discard loop.poll()
      doAssert called == peers.len

      # A timer that comes due inside a callback should run before the
      # next task selection, even if the socket remains the only I/O.
      let probe = peers[0]
      var fired, sawInput: bool
      loop.registerRead(int(probe[0]), proc() =
        loop.unregister(SocketHandle(probe[0]))
        sawInput = true
        sleep(3))
      doAssert posix.write(probe[1], addr mark, 1) == 1
      loop.registerTimer(1, proc() = fired = true)
      for i in 0 ..< 16:
        discard loop.poll()
        if sawInput: break
      doAssert sawInput and fired
      var unread: char
      doAssert posix.read(probe[0], addr unread, 1) == 1

      # A callback can create the first timer, or insert one earlier than
      # the pre-poll deadline. Both must be visible before task selection.
      for earlier in [false, true]:
        var future: TimerHandle
        if earlier: future = loop.registerTimer(10_000, proc() = doAssert false)
        fired = false
        sawInput = false
        loop.registerRead(int(probe[0]), proc() =
          loop.unregister(SocketHandle(probe[0]))
          doAssert posix.read(probe[0], addr unread, 1) == 1
          sawInput = true
          loop.registerTimer(0, proc() = fired = true))
        doAssert posix.write(probe[1], addr mark, 1) == 1
        for i in 0 ..< 16:
          discard loop.poll()
          if sawInput: break
        doAssert sawInput and fired, "new deadline must run on its I/O turn"
        if earlier: future.cancel()

      # All watches have two bytes. Yield to a newly due deadline, then
      # deliver the saved suffix and every rearm exactly once. Include
      # batches too small for the ordinary periodic clock sample.
      var first, second, observed: int
      proc install(fd: SocketHandle) =
        proc again() =
          var value: char
          doAssert posix.read(cint(fd), addr value, 1) == 1 and value == '2'
          inc second
          loop.unregister(fd)
        loop.armReadWatch(fd, proc() =
          loop.disarmReadWatch(fd)
          var value: char
          doAssert posix.read(cint(fd), addr value, 1) == 1 and value == '1'
          inc first
          if first == 1:
            loop.registerTimer(0, proc() = observed = first)
          loop.rearmReadWatch(fd, again, getMonoTime()))
      let bytes = "12"
      for count in [2, peers.len]:
        first = 0
        second = 0
        observed = 0
        for i in 0 ..< count:
          install(SocketHandle(peers[i][0]))
          doAssert posix.write(peers[i][1], unsafeAddr bytes[0], 2) == 2
        for i in 0 ..< 16:
          discard loop.poll()
          if first > 0: break
        doAssert observed == 1 and observed == first, "a due rearm must yield before the next socket"
        for i in 0 ..< 128:
          if second == count: break
          discard loop.poll()
        doAssert first == count and second == count

      for pair in peers:
        for fd in pair: discard posix.close(fd)

  rt.startMtIoShards(testWorkerPoll, numShards = 1)
  echo "PASS: Worker polls skip replaced callbacks and preserve nested readiness"

shutdownMtRuntime(rt)
echo "PASS: MT scheduler workers own independent I/O reactor shards"

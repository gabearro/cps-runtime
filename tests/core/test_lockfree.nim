## Stress tests for lock-free data structures
##
## Tests MPSC queue, Chase-Lev deque, and lock-free futures
## under concurrent load. Must be compiled with --mm:atomicArc.

when not compileOption("gc", "atomicArc"):
  {.error: "test_lockfree.nim requires --mm:atomicArc for thread-safe reference counting.".}

import std/[atomics, os, sysatomics]
import cps/private/mpsc_queue
import cps/private/mpsc_ring
import cps/private/mpmc_ring
import cps/private/chase_lev
import cps/runtime
import cps/eventloop

# ============================================================
# MPSC Queue: 4 producers × 10000 items, 1 consumer
# ============================================================

const MpscProducerCount = 4
const MpscItemsPerProducer = 10000

type CallbackMpscQueue = MpscQueue[CrossThreadCallback]

var gMpscQ: CallbackMpscQueue
var mpscTotalReceived: Atomic[int]

proc countReceived() {.nimcall, gcsafe.} =
  discard mpscTotalReceived.fetchAdd(1, moRelaxed)

proc mpscProducer(args: (ptr CallbackMpscQueue, int)) {.thread.} =
  let q = args[0]
  for i in 0 ..< MpscItemsPerProducer:
    # Let each producer exit as soon as its final node is linked.
    # A top-level function carries no sender-owned closure environment.
    var cb: CrossThreadCallback = countReceived
    doAssert rawEnv(cb) == nil
    let node = allocNode(cb)
    enqueue(q[], node)

proc testMpscQueue() =
  echo "Testing MPSC queue..."
  initMpscQueue(gMpscQ)
  mpscTotalReceived.store(0, moRelaxed)

  var threads: array[MpscProducerCount,
                     Thread[(ptr CallbackMpscQueue, int)]]
  for i in 0 ..< MpscProducerCount:
    createThread(threads[i], mpscProducer, (addr gMpscQ, i))

  # Consumer: drain until we've received all items
  let expected = MpscProducerCount * MpscItemsPerProducer
  var received = 0
  var spinCount = 0
  while received < expected:
    let node = dequeue(gMpscQ)
    if node != nil:
      let cb = takePayload(node)
      freeNode(node)
      cb()
      inc received
      spinCount = 0
    else:
      inc spinCount
      if spinCount > 1000:
        sleep(0)  # yield to OS
        spinCount = 0

  doAssert mpscTotalReceived.load(moRelaxed) == expected
  for i in 0 ..< MpscProducerCount:
    joinThread(threads[i])

  assert received == expected, "MPSC: expected " & $expected & " items, got " & $received
  echo "PASS: MPSC queue - " & $expected & " items from " & $MpscProducerCount & " producers"

# ============================================================
# Bounded MPSC Ring: 4 producers x 10000 items, 1 consumer
# ============================================================

const
  MpscRingProducerCount = 4
  MpscRingItemsPerProducer = 10000
  MpscRingCapacity = 128

type MpscRingProducerArg = object
  queue: ptr MpscRingQueue[int]
  producerIdx: int

var gMpscRing: MpscRingQueue[int]

proc mpscRingProducer(arg: MpscRingProducerArg) {.thread.} =
  for itemIdx in 0 ..< MpscRingItemsPerProducer:
    var value = arg.producerIdx * MpscRingItemsPerProducer + itemIdx + 1
    var spins = 64
    while not arg.queue[].tryEnqueue(value):
      if spins > 0:
        cpuRelax()
        dec spins
      else:
        sleep(0)
        spins = 64

proc testMpscRing() =
  echo "Testing bounded MPSC ring..."
  initMpscRingQueue(gMpscRing, MpscRingCapacity)
  let expected = MpscRingProducerCount * MpscRingItemsPerProducer
  var seen = newSeq[bool](expected + 1)
  var threads: array[MpscRingProducerCount, Thread[MpscRingProducerArg]]

  for i in 0 ..< MpscRingProducerCount:
    createThread(threads[i], mpscRingProducer,
      MpscRingProducerArg(queue: addr gMpscRing, producerIdx: i))

  var received = 0
  while received < expected:
    var value = 0
    if gMpscRing.tryDequeue(value):
      assert value > 0 and value <= expected, "MPSC ring produced invalid value"
      assert not seen[value], "MPSC ring produced duplicate value " & $value
      seen[value] = true
      inc received
    else:
      cpuRelax()

  for i in 0 ..< MpscRingProducerCount:
    joinThread(threads[i])
  assert gMpscRing.isEmpty(), "MPSC ring should be empty after draining"
  deinitMpscRingQueue(gMpscRing)
  echo "PASS: bounded MPSC ring - " & $expected & " unique items"

# ============================================================
# Chase-Lev Deque: 1 owner + 3 thieves, 50000 items
# ============================================================

const ChaseLevTotalItems = 50000
const ChaseLevThieves = 3

var clDeque: ChaseLevDeque[int]
var clStolen: array[ChaseLevThieves, Atomic[int]]
var clOwnerDone: Atomic[bool]

proc chaseLevThief(args: (ptr ChaseLevDeque[int], int)) {.thread.} =
  let d = args[0]
  let thiefIdx = args[1]
  var count = 0
  while true:
    let item = steal(d[])
    if item != 0:  # 0 = default(int) = empty
      inc count
    elif clOwnerDone.load(moAcquire):
      # Owner is done, try a few more steals
      var extraCount = 0
      for retry in 0 ..< 100:
        let extra = steal(d[])
        if extra != 0:
          inc count
          inc extraCount
      break
    else:
      # Spin
      discard
  clStolen[thiefIdx].store(count, moRelease)

proc testChaseLevDeque() =
  echo "Testing Chase-Lev deque..."
  initChaseLevDeque(clDeque)
  clOwnerDone.store(false, moRelaxed)
  for i in 0 ..< ChaseLevThieves:
    clStolen[i].store(0, moRelaxed)

  var thieves: array[ChaseLevThieves, Thread[(ptr ChaseLevDeque[int], int)]]
  for i in 0 ..< ChaseLevThieves:
    createThread(thieves[i], chaseLevThief, (addr clDeque, i))

  # Owner: push items in batches, popping locally to keep deque within capacity
  var ownerPopped = 0
  const batchSize = 4096
  var pushed = 0
  for i in 1 .. ChaseLevTotalItems:  # Use 1-based to distinguish from default(0)
    var item = i
    while not push(clDeque, item):
      doAssert item == i
      cpuRelax()
    inc pushed
    # When batch is full, drain the local deque before pushing more
    if pushed mod batchSize == 0:
      while true:
        let v = pop(clDeque)
        if v == 0:
          break
        inc ownerPopped
    # Occasionally pop locally to exercise pop/steal races
    elif i mod 7 == 0:
      let v = pop(clDeque)
      if v != 0:
        inc ownerPopped

  # Pop remaining items from local deque
  while true:
    let v = pop(clDeque)
    if v == 0:
      break
    inc ownerPopped

  clOwnerDone.store(true, moRelease)

  for i in 0 ..< ChaseLevThieves:
    joinThread(thieves[i])

  var totalStolen = 0
  for i in 0 ..< ChaseLevThieves:
    totalStolen += clStolen[i].load(moAcquire)

  let totalConsumed = ownerPopped + totalStolen
  assert totalConsumed == ChaseLevTotalItems,
    "Chase-Lev: expected " & $ChaseLevTotalItems & " items, got " & $totalConsumed &
    " (owner=" & $ownerPopped & ", stolen=" & $totalStolen & ")"

  destroyChaseLevDeque(clDeque)
  echo "PASS: Chase-Lev deque - " & $ChaseLevTotalItems & " items (owner=" &
    $ownerPopped & ", stolen=" & $totalStolen & ")"

# Fill every slot and wrap repeatedly while thieves are still moving
# earlier items. A lost item can leave a scheduled future pending forever.
const WrapCount = ChaseLevCapacity * 24
type Ticket = object
  number, check: int
var seen: array[WrapCount + 1, Atomic[bool]]
var finishedPushing: Atomic[bool]

proc claimTicket(ticket: Ticket, previous: var int) =
  doAssert ticket.number in previous + 1 .. WrapCount
  doAssert ticket.check == -ticket.number
  doAssert not seen[ticket.number].exchange(true, moRelaxed)
  previous = ticket.number

proc takeTicket[oldest: static bool](q: ptr ChaseLevDeque[Ticket]) {.thread.} =
  var previous: int
  while true:
    let ticket = when oldest: q[].claimOldest() else: q[].steal()
    if ticket.number == 0:
      if finishedPushing.load(moAcquire) and q[].isEmpty(): return
      cpuRelax()
    else:
      claimTicket(ticket, previous)

proc testDequeWrap(oldest: static bool) =
  finishedPushing.store(false, moRelaxed)
  for i in 1 .. WrapCount: seen[i].store(false, moRelaxed)
  var previous: int
  var q: ChaseLevDeque[Ticket]
  q.initChaseLevDeque()
  for i in 1 .. ChaseLevCapacity:
    var ticket = Ticket(number: i, check: -i)
    doAssert q.push(ticket)
  var extra = Ticket(number: 1, check: -1)
  doAssert not q.push(extra) and extra.number == 1
  var thieves: array[3, Thread[ptr ChaseLevDeque[Ticket]]]
  for t in mitems(thieves): createThread(t, takeTicket[oldest], addr q)
  for i in ChaseLevCapacity + 1 .. WrapCount:
    var ticket = Ticket(number: i, check: -i)
    while not q.push(ticket):
      doAssert ticket.number == i and ticket.check == -i
      cpuRelax()
    when oldest:
      # Owner claims at the same end as its peers while continuing to
      # publish. Every consumer must see a strictly increasing subsequence.
      if (i and 1) == 0:
        let local = q.claimOldest()
        if local.number != 0: claimTicket(local, previous)
  finishedPushing.store(true, moRelease)
  for t in mitems(thieves): joinThread(t)
  doAssert q.isEmpty()
  for i in 1 .. WrapCount: doAssert seen[i].load(moRelaxed)
  q.destroyChaseLevDeque()
  echo "PASS: wrapped deque delivers each ticket exactly once"

# ============================================================
# Lock-free futures: racing addCallback vs complete
# ============================================================

const FutureTestCount = 100
const FutureCallbackThreads = 4

var futCallbacksFired: Atomic[int]

type
  FutureTestArg = object
    futures: ptr UncheckedArray[CpsVoidFuture]
    failures: ptr UncheckedArray[ref CatchableError]
    count: int

proc futureCallbackAdder(arg: FutureTestArg) {.thread.} =
  ## Add callbacks to all futures. Some may already be completed.
  {.cast(gcsafe).}:
    for i in 0 ..< arg.count:
      let fut = arg.futures[i]
      fut.addCallback(proc() =
        discard futCallbacksFired.fetchAdd(1, moRelaxed)
      )

proc futureCompleter(arg: FutureTestArg) {.thread.} =
  ## Complete all even-indexed futures from this thread.
  {.cast(gcsafe).}:
    for i in countup(0, arg.count - 1, 2):
      let fut = arg.futures[i]
      complete(fut)

proc futureCompleter2(arg: FutureTestArg) {.thread.} =
  ## Complete all odd-indexed futures from this thread.
  {.cast(gcsafe).}:
    for i in countup(1, arg.count - 1, 2):
      let fut = arg.futures[i]
      complete(fut)

proc testLockFreeFutures() =
  echo "Testing lock-free futures..."
  futCallbacksFired.store(0, moRelaxed)

  # Create futures
  var futures = newSeq[CpsVoidFuture](FutureTestCount)
  for i in 0 ..< FutureTestCount:
    futures[i] = newCpsVoidFuture()

  let buf = cast[ptr UncheckedArray[CpsVoidFuture]](addr futures[0])
  let arg = FutureTestArg(futures: buf, count: FutureTestCount)

  # Launch callback adder threads
  var adders: array[FutureCallbackThreads, Thread[FutureTestArg]]
  for i in 0 ..< FutureCallbackThreads:
    createThread(adders[i], futureCallbackAdder, arg)

  # Launch completers (split evens/odds across two threads)
  var comp1: Thread[FutureTestArg]
  var comp2: Thread[FutureTestArg]
  createThread(comp1, futureCompleter, arg)
  createThread(comp2, futureCompleter2, arg)

  # Wait for all threads
  for i in 0 ..< FutureCallbackThreads:
    joinThread(adders[i])
  joinThread(comp1)
  joinThread(comp2)

  # Verify: each future should have exactly FutureCallbackThreads callbacks fired
  let expectedCallbacks = FutureTestCount * FutureCallbackThreads
  let actualCallbacks = futCallbacksFired.load(moAcquire)
  assert actualCallbacks == expectedCallbacks,
    "Futures: expected " & $expectedCallbacks & " callbacks, got " & $actualCallbacks
  echo "PASS: Lock-free futures - " & $FutureTestCount & " futures × " &
    $FutureCallbackThreads & " callback threads = " & $actualCallbacks & " callbacks"

proc testSignalWaitRace() =
  # A local wait may be promoted before a different thread cancels it.
  # Its original stop signal must be safe to detach on that thread.
  proc cancelWait(wait: ptr CpsVoidFuture) {.thread.} =
    {.cast(gcsafe).}: wait[].cancel()
  let previous = localFutureDefaultEnabled()
  setLocalFutureDefault(true)
  let stop = newCpsVoidFuture()
  var local = sleepOrSignal(60_000, stop)
  setLocalFutureDefault(previous)
  local.ensureShared()
  var canceller: Thread[ptr CpsVoidFuture]
  createThread(canceller, cancelWait, addr local)
  joinThread(canceller)
  doAssert local.isCancelled and not stop.finished
  stop.complete()

  const count = 2048
  var signals = newSeq[CpsVoidFuture](count)
  var waits = newSeq[CpsVoidFuture](count)
  futCallbacksFired.store(0, moRelaxed)
  when defined(cpsRuntimeStats):
    let before = getRuntimeStats()
  for i in 0 ..< count:
    signals[i] = newCpsVoidFuture()
    waits[i] = sleepOrSignal(60_000, signals[i])
    if i mod 2 == 0:
      signals[i].addCallback(proc() =
        discard futCallbacksFired.fetchAdd(1, moRelaxed))

  # Cancellation may detach its own callback while another thread adds
  # a listener or claims the stack. Every other listener must survive.
  let arg = FutureTestArg(
    futures: cast[ptr UncheckedArray[CpsVoidFuture]](addr signals[0]),
    count: count)
  var adder, evens, odds: Thread[FutureTestArg]
  createThread(adder, futureCallbackAdder, arg)
  createThread(evens, futureCompleter, arg)
  createThread(odds, futureCompleter2, arg)
  for wait in waits: wait.cancel()
  joinThread(adder)
  joinThread(evens)
  joinThread(odds)
  for wait in waits:
    doAssert wait.finished and (wait.isCancelled or not wait.hasError)
  doAssert futCallbacksFired.load(moAcquire) == count + count div 2
  let loop = getEventLoop()
  discard loop.poll()
  doAssert loop.pendingTimerCount() == 0
  when defined(cpsRuntimeStats):
    let stats = getRuntimeStats()
    doAssert stats.callbackNodesAllocated - before.callbackNodesAllocated ==
      stats.callbackNodesFreed - before.callbackNodesFreed
  echo "PASS: Signal wait cancellation preserves racing listeners"

proc testCallbackProducerExit() =
  # Drain on a fresh thread after the registering thread has exited. The OS
  # may reuse its thread-local allocator address. Keep the futures themselves
  # on the main thread and use callbacks without captured environments.
  const count = 512
  var futures = newSeq[CpsVoidFuture](count)
  for fut in futures.mitems:
    fut = newCpsVoidFuture()
  let arg = FutureTestArg(
    futures: cast[ptr UncheckedArray[CpsVoidFuture]](addr futures[0]),
    count: count)
  proc register(arg: FutureTestArg) {.thread.} =
    {.cast(gcsafe).}:
      for i in 0 ..< arg.count:
        for _ in 1 .. FutureCallbackThreads:
          arg.futures[i].addCallback(proc() =
            discard futCallbacksFired.fetchAdd(1, moRelaxed))
  proc drain(arg: FutureTestArg) {.thread.} =
    {.cast(gcsafe).}:
      for i in 0 ..< arg.count:
        arg.futures[i].complete()
  futCallbacksFired.store(0, moRelaxed)
  var worker: Thread[FutureTestArg]
  createThread(worker, register, arg)
  joinThread(worker)
  createThread(worker, drain, arg)
  joinThread(worker)
  doAssert futCallbacksFired.load(moAcquire) == count * FutureCallbackThreads
  echo "PASS: callback storage outlives the registering thread"

# ============================================================
# Lock-free futures: typed CpsFuture[int]
# ============================================================

proc testTypedFutures() =
  echo "Testing typed lock-free futures..."
  var count = 0
  for i in 0 ..< 1000:
    let fut = newCpsFuture[int]()
    fut.addCallback(proc() =
      inc count
    )
    complete(fut, i * 2)
    assert fut.finished
    assert fut.read() == i * 2

  assert count == 1000, "Typed futures: expected 1000 callbacks, got " & $count
  echo "PASS: Typed lock-free futures - 1000 complete/read cycles"

# ============================================================
# Lock-free futures: cancel races with complete
# ============================================================

proc testCancelRace() =
  echo "Testing cancel/complete race..."
  var completedCount = 0
  var cancelledCount = 0

  for i in 0 ..< 1000:
    let fut = newCpsVoidFuture()
    fut.addCallback(proc() =
      if fut.hasError():
        inc cancelledCount
      else:
        inc completedCount
    )
    if i mod 2 == 0:
      complete(fut)
    else:
      cancel(fut)

  assert completedCount + cancelledCount == 1000,
    "Cancel race: expected 1000 total, got " & $(completedCount + cancelledCount)
  assert completedCount == 500
  assert cancelledCount == 500
  echo "PASS: Cancel/complete race - completed=" & $completedCount & ", cancelled=" & $cancelledCount

# ============================================================
# Lock-free futures: addCallback vs complete/fail/cancel mix
# ============================================================

proc futureCompleterThird(arg: FutureTestArg) {.thread.} =
  {.cast(gcsafe).}:
    for i in countup(0, arg.count - 1, 3):
      let fut = arg.futures[i]
      complete(fut)

proc futureFailerThird(arg: FutureTestArg) {.thread.} =
  {.cast(gcsafe).}:
    for i in countup(1, arg.count - 1, 3):
      let fut = arg.futures[i]
      fail(fut, arg.failures[i])

proc futureCancellerThird(arg: FutureTestArg) {.thread.} =
  {.cast(gcsafe).}:
    for i in countup(2, arg.count - 1, 3):
      let fut = arg.futures[i]
      cancel(fut)

proc testTerminalMixRace() =
  echo "Testing addCallback vs complete/fail/cancel race..."
  futCallbacksFired.store(0, moRelaxed)

  var futures = newSeq[CpsVoidFuture](FutureTestCount)
  for i in 0 ..< FutureTestCount:
    futures[i] = newCpsVoidFuture()

  let buf = cast[ptr UncheckedArray[CpsVoidFuture]](addr futures[0])
  # A user-provided exception retains its identity. Allocate the payload
  # on the observing thread so its storage outlives the short-lived sender.
  var failures: array[FutureTestCount, ref CatchableError]
  for i in countup(1, FutureTestCount - 1, 3):
    failures[i] = newException(CatchableError, "boom")
  let arg = FutureTestArg(futures: buf, count: FutureTestCount,
    failures: cast[ptr UncheckedArray[ref CatchableError]](addr failures[0]))

  var adders: array[FutureCallbackThreads, Thread[FutureTestArg]]
  for i in 0 ..< FutureCallbackThreads:
    createThread(adders[i], futureCallbackAdder, arg)

  var comp: Thread[FutureTestArg]
  var failer: Thread[FutureTestArg]
  var canceller: Thread[FutureTestArg]
  createThread(comp, futureCompleterThird, arg)
  createThread(failer, futureFailerThird, arg)
  createThread(canceller, futureCancellerThird, arg)

  for i in 0 ..< FutureCallbackThreads:
    joinThread(adders[i])
  joinThread(comp)
  joinThread(failer)
  joinThread(canceller)

  let expectedCallbacks = FutureTestCount * FutureCallbackThreads
  let actualCallbacks = futCallbacksFired.load(moAcquire)
  assert actualCallbacks == expectedCallbacks,
    "Terminal mix: expected " & $expectedCallbacks & " callbacks, got " & $actualCallbacks

  for i in 0 ..< FutureTestCount:
    let fut = futures[i]
    assert fut.finished
    case i mod 3
    of 0:
      assert not fut.hasError()
    of 1:
      assert fut.hasError() and fut.getError() == failures[i]
      assert not fut.isCancelled()
    else:
      assert fut.isCancelled() and fut.hasError()
      let failure = fut.getError()
      doAssert failure of CancellationError
      try:
        fut.read()
        doAssert false
      except CatchableError as e:
        doAssert e == failure
  echo "PASS: addCallback vs complete/fail/cancel race"

# ============================================================
# runCps wait/wake race: single + concurrent waiters
# ============================================================

type
  CompleteAfterArg = object
    fut: CpsVoidFuture
    delayMs: int

  WaiterArg = object
    runtime: CpsRuntime
    fut: CpsVoidFuture

proc completeAfterDelay(arg: CompleteAfterArg) {.thread.} =
  sleep(arg.delayMs)
  {.cast(gcsafe).}:
    complete(arg.fut)

proc waiterThread(arg: WaiterArg) {.thread.} =
  {.cast(gcsafe).}:
    setCurrentRuntime(arg.runtime)
    runCps(arg.fut)
    # The selector is thread-affine even under AtomicARC. Detach and retire it
    # on the thread that created it before returning the runtime reference.
    let loop = getEventLoop()
    arg.runtime.eventLoopPtr = nil
    setCurrentRuntime(nil)
    discard loop

proc testRunCpsWakeRace() =
  echo "Testing runCps wait/wake race..."
  # Single waiter stress
  for _ in 0 ..< 200:
    let fut = newCpsVoidFuture()
    var c: Thread[CompleteAfterArg]
    createThread(c, completeAfterDelay, CompleteAfterArg(fut: fut, delayMs: 1))
    runCps(fut)
    joinThread(c)
    assert fut.finished

  # Concurrent waiters on independent runtimes
  const WaiterCount = 16
  var waiters: array[WaiterCount, Thread[WaiterArg]]
  var completers: array[WaiterCount, Thread[CompleteAfterArg]]
  var runtimes = newSeq[CpsRuntime](WaiterCount)
  var futures = newSeq[CpsVoidFuture](WaiterCount)

  for i in 0 ..< WaiterCount:
    let rt = newCurrentThreadRuntime()
    runtimes[i] = rt
    let fut = newCpsVoidFuture()
    fut.bindFutureRuntime(toHandle(rt))
    futures[i] = fut
    createThread(waiters[i], waiterThread, WaiterArg(runtime: rt, fut: fut))
    createThread(completers[i], completeAfterDelay, CompleteAfterArg(fut: fut, delayMs: 1))

  for i in 0 ..< WaiterCount:
    joinThread(completers[i])
  for i in 0 ..< WaiterCount:
    joinThread(waiters[i])
    assert futures[i].finished

  echo "PASS: runCps wait/wake race"

# ============================================================
# Callback node lifecycle: allocation/free balance
# ============================================================

proc testCallbackNodeLifecycleNoLeak() =
  echo "Testing callback node lifecycle (no leak)..."
  resetRuntimeStats()

  const FutureCount = 2000
  const CallbacksPerFuture = 6
  var callbacksRan = 0

  for i in 0 ..< FutureCount:
    let fut = newCpsVoidFuture()
    for _ in 0 ..< CallbacksPerFuture:
      fut.addCallback(proc() =
        inc callbacksRan
      )
    case i mod 3
    of 0:
      complete(fut)
    of 1:
      fail(fut, newException(CatchableError, "boom"))
    else:
      cancel(fut)
    assert fut.finished

  # Already-terminal fast-path should not allocate callback nodes.
  let doneFut = newCpsVoidFuture()
  complete(doneFut)
  for _ in 0 ..< 100:
    doneFut.addCallback(proc() =
      inc callbacksRan
    )

  let stats = getRuntimeStats()
  assert stats.callbackNodesAllocated >= FutureCount * (CallbacksPerFuture - 1),
    "Unexpectedly low callback node allocations: " & $stats.callbackNodesAllocated
  assert stats.callbackNodesAllocated <= FutureCount * CallbacksPerFuture,
    "Unexpectedly high callback node allocations: " & $stats.callbackNodesAllocated
  assert stats.callbackNodesFreed == stats.callbackNodesAllocated,
    "Callback node leak detected: allocated=" &
    $stats.callbackNodesAllocated & ", freed=" & $stats.callbackNodesFreed
  assert callbacksRan == FutureCount * CallbacksPerFuture + 100,
    "Expected callback invocations did not run: " & $callbacksRan
  echo "PASS: callback node lifecycle balanced (allocated=" &
    $stats.callbackNodesAllocated & ", freed=" & $stats.callbackNodesFreed & ")"

# ============================================================
# Run all tests
# ============================================================

testMpscQueue()
testMpscRing()
testChaseLevDeque()

block testQuiescentDrain:
  var ring: ChaseLevDeque[seq[int]]
  ring.initChaseLevDeque()
  defer: ring.destroyChaseLevDeque()
  for i in 0 .. 2:
    var payload = @[i]
    var empty: seq[int]
    doAssert ring.push(payload) and ring.push(empty)
    ring.drainAll()
    doAssert ring.isEmpty and ring.len == 0
  echo "PASS: default values do not stop the work-stealing deque drain"

block testConsumerTakesPayload:
  var ring: MpmcRingQueue[seq[int]]
  ring.initMpmcRingQueue(2)
  defer: ring.deinitMpmcRingQueue()
  var payload = @[1, 2, 3]
  var received: seq[int]
  for i in 0 .. 7:
    payload[0] = i
    doAssert ring.tryEnqueue(payload)
    payload[0] = -1
    when defined(nimAllocStats):
      let before = getAllocStats()
    doAssert ring.tryDequeue(received)
    when defined(nimAllocStats):
      let after = getAllocStats()
      for key, value in fieldPairs(after - before):
        when key == "allocCount": doAssert value == 0
    doAssert received == @[i, 2, 3]
    doAssert not ring.tryDequeue(received)
  echo "PASS: bounded multi-consumer queue transfers the stored payload"

testDequeWrap(false)
testDequeWrap(true)
testLockFreeFutures()
testSignalWaitRace()
testCallbackProducerExit()
testTypedFutures()
testCancelRace()
testTerminalMixRace()
testRunCpsWakeRace()
when defined(cpsRuntimeStats):
  testCallbackNodeLifecycleNoLeak()
else:
  echo "SKIP: callback node lifecycle stats test (compile with -d:cpsRuntimeStats)"
echo ""
echo "All lock-free stress tests passed!"

## A worker creates local-fast futures by default. Putting one into a shared
## queue must promote it before another worker can inspect or complete it.
import cps/[mt, transform]
import cps/io/[timeouts, streams]
import cps/concurrency/[channels, sync]
import std/options

type Waiters = object
  mutex: AsyncMutex
  semaphore: AsyncSemaphore
  event: AsyncEvent
  full, empty, closing: AsyncChannel[int]
  cancelled, locked, acquired, signalled, sent: CpsVoidFuture
  received, closed: CpsFuture[int]

var waits: Waiters

proc enqueueWaiters(workerId: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    waits.mutex = newAsyncMutex()
    doAssert waits.mutex.tryLock()
    waits.cancelled = waits.mutex.lock()
    waits.cancelled.cancel()
    waits.locked = waits.mutex.lock()
    waits.semaphore = newAsyncSemaphore(1)
    doAssert waits.semaphore.tryAcquire()
    waits.acquired = waits.semaphore.acquire()
    waits.event = newAsyncEvent()
    waits.signalled = waits.event.wait()
    waits.full = newAsyncChannel[int](1)
    doAssert waits.full.trySend(1)
    waits.sent = waits.full.send(2)
    waits.empty = newAsyncChannel[int]()
    waits.received = waits.empty.recv()
    waits.closing = newAsyncChannel[int]()
    waits.closed = waits.closing.recv()

proc clearWaiters(workerId: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    waits = default(Waiters)

let rt = newMultiThreadRuntime(numWorkers = 1, pinWorkers = false)
# Synchronous setup calls bracket the main-thread operations. The fixture
# stays alive and there are no concurrent reference-count changes under ARC.
rt.startMtIoShards(enqueueWaiters)
waits.mutex.unlock()
waits.semaphore.release()
waits.event.set()
doAssert waits.full.tryRecv().get == 1
doAssert waits.full.tryRecv().get == 2
doAssert waits.empty.trySend(3)
waits.closing.close()
doAssert waits.cancelled.isCancelled
waits.locked.read()
waits.acquired.read()
waits.signalled.read()
waits.sent.read()
doAssert waits.received.read() == 3
doAssert waits.closed.finished and waits.closed.getError() of ChannelClosed
rt.startMtIoShards(clearWaiters)
rt.shutdownMtRuntime()
echo "PASS: worker-queued sync and channel waiters can be completed by another thread"

block reservation:
  # Force cancellation between choosing a waiter and publishing the result.
  let f = newLocalCpsFuture[string]()
  var callbacks = 0
  doAssert f.tryClaimHandoff()
  f.addCallback(proc() = inc callbacks)
  f.ensureShared()
  f.cancel()
  doAssert not f.tryClaimHandoff()
  doAssert not f.finished and callbacks == 0
  f.completeHandoff("payload")
  doAssert callbacks == 1 and f.read() == "payload"

  let cancelled = newLocalCpsVoidFuture()
  cancelled.cancel()
  doAssert not cancelled.tryClaimHandoff()
  echo "PASS: cancellation and handoff have exactly one winner"

proc timeoutCases(): CpsVoidFuture {.cps.} =
  # A timer can run after a worker reserves the operation, before it
  # publishes a value. Neither timeout nor explicit cancellation may win.
  let reserved = newCpsFuture[int]()
  let timedValue = withTimeout(reserved, 0)
  doAssert reserved.tryClaimHandoff()
  discard getEventLoop().poll()
  doAssert not timedValue.finished
  timedValue.cancel()
  doAssert not timedValue.finished
  reserved.completeHandoff(42)
  let value = await timedValue
  doAssert value == 42

  # Cancellation must reach the waiter before returning to the caller.
  let m = newAsyncMutex()
  doAssert m.tryLock()
  let waiting = m.lock()
  let timedLock = withTimeout(waiting, 1000)
  timedLock.cancel()
  m.unlock()
  doAssert timedLock.isCancelled and waiting.isCancelled and not m.isLocked

  # The opposite ordering commits the grant even when the callback that
  # forwards the result to the wrapper has not had a turn on this worker.
  doAssert m.tryLock()
  let granted = withTimeout(m.lock(), 1000)
  m.unlock()
  granted.cancel()
  await granted
  doAssert not granted.isCancelled and m.isLocked
  m.unlock()

  let ch = newAsyncChannel[int](1)
  let inner = ch.recv()
  let timed = withTimeout(inner, 1000)
  let outer = withTimeout(timed, 2000)
  outer.cancel()
  doAssert ch.trySend(1)
  doAssert outer.isCancelled and timed.isCancelled and inner.isCancelled
  doAssert ch.tryRecv().get == 1
  let reservedRecv = withTimeout(ch.recv(), 1000)
  doAssert ch.trySend(2)
  reservedRecv.cancel()
  let delivered = await reservedRecv
  doAssert delivered == 2 and ch.isEmpty

let loop = initMtRuntime(numWorkers = 1, numBlockingThreads = 1)
let cases = timeoutCases()
runCps(cases)
cases.read()
echo "PASS: timeout and explicit cancellation respect in-flight handoffs"

when compileOption("gc", "atomicArc"):
  # Only AtomicARC supports simultaneous raw-thread access to the same ref.
  import std/[atomics, sysatomics]

  const rounds = 5_000
  var start, done: Atomic[int]
  var pending: CpsVoidFuture
  var receiver: CpsFuture[int]

  proc cancelWaiters() {.thread.} =
    {.cast(gcsafe).}:
      for i in 1 .. (3 * rounds):
        while start.load(moAcquire) < i: cpuRelax()
        if i <= 2 * rounds: pending.cancel()
        else: receiver.cancel()
        done.store(i, moRelease)

  template raceCancel(i: int, transfer: untyped) =
    start.store(i, moRelease)
    transfer
    while done.load(moAcquire) < i: cpuRelax()

  let mutex = newAsyncMutex()
  let ch = newAsyncChannel[int](1)
  var canceller: Thread[void]
  createThread(canceller, cancelWaiters)
  for i in 1 .. rounds:
    doAssert mutex.tryLock()
    pending = mutex.lock()
    raceCancel(i):
      mutex.unlock()
    doAssert mutex.isLocked == (not pending.isCancelled)
    if mutex.isLocked: mutex.unlock()

  for i in (rounds + 1) .. (2 * rounds):
    doAssert ch.trySend(1)
    pending = ch.send(2)
    raceCancel(i):
      doAssert ch.tryRecv().get == 1
    let item = ch.tryRecv()
    if pending.isCancelled: doAssert item.isNone
    else: doAssert item.get == 2

  for i in (2 * rounds + 1) .. (3 * rounds):
    receiver = ch.recv()
    raceCancel(i):
      doAssert ch.trySend(3)
    let item = ch.tryRecv()
    if receiver.isCancelled: doAssert item.get == 3
    else: doAssert item.isNone and receiver.read() == 3
  joinThread(canceller)
  echo "PASS: concurrent cancellation cannot consume a lock or lose channel data"

  proc transferToWaiter() {.thread.} =
    {.cast(gcsafe).}:
      for i in 1 .. (2 * rounds):
        while start.load(moAcquire) < i: cpuRelax()
        if i <= rounds: mutex.unlock()
        else: doAssert ch.trySend(i)
        done.store(i, moRelease)

  template raceTimeout(i: int, operation: untyped): untyped =
    block:
      let explicit = (i mod 2) == 1
      let timed = withTimeout(operation, if explicit: 1000 else: 0)
      start.store(i, moRelease)
      if explicit: timed.cancel()
      while not timed.finished: loop.tick()
      while done.load(moAcquire) < i: cpuRelax()
      if timed.hasError:
        if explicit: doAssert timed.isCancelled
        else: doAssert timed.getError() of TimeoutError
      timed

  start.store(0, moRelaxed)
  done.store(0, moRelaxed)
  var producer: Thread[void]
  createThread(producer, transferToWaiter)
  for i in 1 .. rounds:
    doAssert mutex.tryLock()
    let timed = raceTimeout(i, mutex.lock())
    doAssert mutex.isLocked == (not timed.hasError)
    if mutex.isLocked: mutex.unlock()
  for i in (rounds + 1) .. (2 * rounds):
    let timed = raceTimeout(i, ch.recv())
    if timed.hasError: doAssert ch.tryRecv().get == i
    else: doAssert timed.read() == i and ch.isEmpty
  joinThread(producer)
  echo "PASS: simultaneous unlock/send and timed cancellation preserve each grant"

loop.shutdownMtRuntime()

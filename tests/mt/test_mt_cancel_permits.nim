## A queued permit is owned by the awaiting frame only once it resumes.
## Test both inline dispatch and cancellation behind a worker callback.
import cps/[mt, transform]
import cps/concurrency/sync
import cps/io/timeouts

proc skippedMutex(m: AsyncMutex, timed: bool): CpsVoidFuture {.cps.} =
  if timed:
    await withTimeout(withTimeout(m.lock(), 1000), 1500)
  else:
    await m.lock()
  doAssert false, "cancelled task entered critical section"

proc skippedSemaphore(s: AsyncSemaphore): CpsVoidFuture {.cps.} =
  await s.acquire()
  doAssert false, "cancelled task acquired a permit"

proc parkedWithDefer(m: AsyncMutex, released: ptr int): CpsVoidFuture {.cps.} =
  defer:
    inc released[]
  await m.lock()
  doAssert false, "cancelled task resumed after defer cleanup"

block inlineDispatch:
  # On a current-thread runtime, waking a waiter may immediately run its
  # callback. Returning permits one frame at a time would overflow the stack.
  let mutex = newAsyncMutex()
  doAssert mutex.tryLock()
  for i in 0 ..< 5000:
    skippedMutex(mutex, false).cancel()
  let survivor = mutex.lock()
  mutex.unlock()
  doAssert survivor.finished and not survivor.hasError and mutex.isLocked
  mutex.unlock()
  doAssert not mutex.isLocked
  echo "PASS: 5000 cancelled mutex waiters do not recurse or starve a live waiter"

proc verifyWorkerHandoff(): CpsVoidFuture {.cps.} =
  let m = newAsyncMutex()
  let s = newAsyncSemaphore(1)
  for i in 0 ..< 1000:
    doAssert m.tryLock()
    doAssert s.tryAcquire()
    let mutexOwner = skippedMutex(m, (i and 1) != 0)
    let semaphoreOwner = skippedSemaphore(s)
    let survivor = m.lock()
    let nextPermit = s.acquire()
    if (i and 2) != 0:
      m.unlock()
      s.release()
    # Cancellation can happen on either side of the grant, before the
    # continuation runs on this worker.
    mutexOwner.cancel()
    semaphoreOwner.cancel()
    if (i and 2) == 0:
      doAssert m.tryUnlock()
      s.release()
    var yields = 0
    while not survivor.finished or not nextPermit.finished:
      doAssert yields < 20, "cancelled acquisition stranded the next waiter"
      await cpsYield()
      inc yields
    doAssert not survivor.hasError and not nextPermit.hasError
    doAssert m.isLocked and s.availablePermits == 0
    m.unlock()
    s.release()
    doAssert not m.isLocked and s.availablePermits == 1

  var released = 0
  doAssert m.tryLock()
  let cancelled = parkedWithDefer(m, addr released)
  cancelled.cancel()
  await cpsYield()
  doAssert released == 1
  m.unlock()
  await cpsYield()
  doAssert not m.isLocked and released == 1

let rt = initMtRuntime(numWorkers = 2)
let check = verifyWorkerHandoff()
runCps(check)
check.read()
rt.shutdownMtRuntime()
echo "PASS: direct, nested timeout and deferred mutex/semaphore handoffs"

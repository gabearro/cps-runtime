## A producer owns its handles independently of the reactor's heap.
## The queue carries the registration. Both sides can release their last
## handle at once, including while a timer is firing or being retired.
import std/[atomics, monotimes, times]
import cps/eventloop

const Count = 4096

type Batch = object
  target: pointer
  finished: Atomic[bool]
  fired: Atomic[int]
  retired: TimerHandle

type DropCapture = object
  released: ptr Atomic[int]

proc `=destroy`(capture: DropCapture) =
  if capture.released != nil:
    discard capture.released[].fetchAdd(1, moRelaxed)

proc dropCallback(released: ptr Atomic[int]): proc() {.closure.} =
  let capture = new(DropCapture)
  capture.released = released
  result = proc() = discard capture.released

proc postThenStop(batch: ptr Batch) {.thread.} =
  {.cast(gcsafe).}:
    let loop {.cursor.} = cast[EventLoop](batch.target)
    batch.retired = loop.registerTimer(60_000, dropCallback(addr batch.fired))

proc checkUndeliveredPost() =
  let loop = newEventLoop()
  loop.enableCrossThreadWake()
  var batch = Batch(target: cast[pointer](loop))
  var producer: Thread[ptr Batch]
  createThread(producer, postThenStop, addr batch)
  joinThread(producer)
  doAssert not batch.retired.isCancelled
  loop.disableCrossThreadWake()
  doAssert batch.fired.load(moAcquire) == 1
  doAssert not batch.retired.isCancelled
  batch.retired.cancel()

proc tickCounter(batch: ptr Batch): proc() {.closure.} =
  result = proc() =
    discard batch.fired.fetchAdd(1, moRelaxed)

proc schedule(batch: ptr Batch) {.thread.} =
  {.cast(gcsafe).}:
    let loop {.cursor.} = cast[EventLoop](batch.target)
    doAssert loop.shouldProxyToReactor()
    for i in 0 ..< Count:
      var h = loop.registerTimer(0, tickCounter(batch))
      let original = h
      if i == 0:
        batch.retired = move(h)
        doAssert h.isCancelled and not batch.retired.isCancelled
      else:
        h = default(TimerHandle)
      doAssert not original.isCancelled
      let distant = loop.registerTimer(60_000, proc() = doAssert false)
      let alias = distant
      alias.cancel()
      doAssert distant.isCancelled
    batch.finished.store(true, moRelease)

proc exercise() =
  let loop = newEventLoop()
  loop.enableCrossThreadWake()
  defer: loop.disableCrossThreadWake()
  var batch = Batch(target: cast[pointer](loop))
  var producer: Thread[ptr Batch]
  createThread(producer, schedule, addr batch)
  let deadline = getMonoTime() + initDuration(seconds = 30)
  while not batch.finished.load(moAcquire) or loop.hasUserIoWork():
    discard loop.poll()
    doAssert getMonoTime() < deadline
  joinThread(producer)
  doAssert batch.fired.load(moAcquire) == Count
  doAssert loop.pendingTimerCount() == 0
  # The entry has retired. Replacement must still respect a retained alias.
  let previous = batch.retired
  doAssert not previous.isCancelled
  loop.replaceTimerAt(batch.retired, getMonoTime(), tickCounter(addr batch))
  doAssert previous.isCancelled and not batch.retired.isCancelled
  discard loop.poll()
  doAssert batch.fired.load(moAcquire) == Count + 1
  batch.retired.cancel()

exercise()
checkUndeliveredPost()
echo "PASS: remote timer ownership, cancellation and replacement"

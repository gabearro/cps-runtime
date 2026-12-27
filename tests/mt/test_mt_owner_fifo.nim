## Owner-local callbacks must stay deferred and keep their original FIFO order.
import std/[atomics, monotimes, os, times]
import cps/mt

type Run = object
  scheduler: pointer
  width: int
  filling: bool
  delivered, misplaced, reentered: int
  done: Atomic[bool]

proc submit(run: ptr Run, id: int) {.gcsafe.}

proc receive(run: ptr Run, id: int): SchedulerTask =
  result = proc() {.gcsafe.} =
    if run.filling: inc run.reentered
    if currentWorkerId != 0 or run.delivered != id: inc run.misplaced
    inc run.delivered
    if id == 0:
      # Grow a full ring after its head has advanced.
      run.filling = true
      for next in run.width ..< 2 * run.width: submit(run, next)
      run.filling = false
    elif id < run.width:
      # Keep the new callbacks behind everything enqueued by the first one.
      run.filling = true
      submit(run, 2 * run.width + id - 1)
      run.filling = false
    if run.delivered == 3 * run.width - 1:
      run.done.store(true, moRelease)

proc submit(run: ptr Run, id: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    let scheduler {.cursor.} = cast[Scheduler](run.scheduler)
    doAssert scheduler.schedulePinned(0, receive(run, id))

proc prime(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  let run = cast[ptr Run](ctx)
  run.filling = true
  for i in 0 ..< run.width: submit(run, i)
  run.filling = false

proc exercise(width: int) =
  let rt = newCurrentThreadRuntime()
  let s = newScheduler(rt, 1, maxGlobalQueue = 2, pinWorkers = false)
  var run = Run(scheduler: cast[pointer](s), width: width)
  doAssert s.schedulePinnedCall(0, prime, addr run)
  let deadline = getMonoTime() + initDuration(seconds = 5)
  while not run.done.load(moAcquire) and getMonoTime() < deadline:
    sleep(1)
  s.shutdownScheduler()
  doAssert run.done.load(moAcquire)
  doAssert run.delivered == 3 * width - 1
  doAssert run.reentered == 0
  doAssert run.misplaced == 0, "out-of-order callbacks at width " & $width

for width in [1, 15, 16, 17, 31, 32, 33, 512, 1024, 1041]:
  exercise(width)
echo "PASS: deferred callbacks preserve owner order across wrap, growth and refill"

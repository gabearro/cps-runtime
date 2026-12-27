## Drive one owner FIFO through a wrapped inline prefix, sustained refill,
## partial and full overflow drains, and an immediate new burst on empty.
import std/[atomics, monotimes, os, times]
import cps/mt

const
  firstEmpty = 180 + 80
  inlineEmpty = firstEmpty + 16
  burstEmpty = inlineEmpty + 2049
  partialEmpty = burstEmpty + 17
  finalEmpty = partialEmpty + 80

type Journal = object
  scheduler: pointer
  issued, delivered, faults: int
  filling: bool
  done: Atomic[bool]

proc refill(p: ptr Journal, depth: int) {.gcsafe.}

proc callback(p: ptr Journal, id: int): SchedulerTask =
  result = proc() {.gcsafe.} =
    if p.filling or currentWorkerId != 0 or p.delivered != id: inc p.faults
    inc p.delivered
    case p.delivered
    of 1 .. 13: refill(p, 8)
    of 14: refill(p, 17)
    # Let the active depth fall below 16 before refilling. The new
    # callbacks must still follow the oldest overflow entry.
    of 19 .. 40: refill(p, 14)
    of 41 .. 180: refill(p, 80)
    # Each of the following callbacks starts with no queued siblings.
    # Refill immediately, before the worker gets a chance to park.
    of firstEmpty: refill(p, 16)
    of inlineEmpty: refill(p, 2049)
    of burstEmpty: refill(p, 17)
    of partialEmpty: refill(p, 80)
    of finalEmpty: p.done.store(true, moRelease)
    else: discard

proc refill(p: ptr Journal, depth: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    let scheduler {.cursor.} = cast[Scheduler](p.scheduler)
    p.filling = true
    let stop = p.delivered + depth
    while p.issued < stop:
      let id = p.issued
      inc p.issued
      doAssert scheduler.schedulePinned(0, callback(p, id))
    p.filling = false

proc prime(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  refill(cast[ptr Journal](ctx), 8)

let rt = newCurrentThreadRuntime()
let sched = newScheduler(rt, 1, maxGlobalQueue = 2, pinWorkers = false)
var state = Journal(scheduler: cast[pointer](sched))
doAssert sched.schedulePinnedCall(0, prime, addr state)
let limit = getMonoTime() + initDuration(seconds = 5)
while not state.done.load(moAcquire) and getMonoTime() < limit: sleep(1)
sched.shutdownScheduler()
doAssert state.issued == finalEmpty and state.delivered == finalEmpty
doAssert state.faults == 0
echo "PASS: owner FIFO preserves order across wrapped prefixes, drains and immediate refill"

## Each callback queues another callback after its own queue entry has been
## removed. Reusing the slot must leave the running closure intact.
import std/[atomics, monotimes, os, times]
import cps/mt

const
  Depth = 1041
  Total = 2 * Depth

type
  Journal = object
    scheduler: pointer
    owner: int
    filling: bool
    calls, drops, faults: int
    phase: array[Total, byte]
    done: Atomic[bool]
  Token = object
    log: ptr Journal
    id: int
  Keep = ref Token

proc `=destroy`(token: var Token) {.raises: [].} =
  let p = token.log
  if p == nil: return
  if currentWorkerId != 0 or getThreadId() != p.owner or p.phase[token.id] != 2:
    inc p.faults
  p.phase[token.id] = 3
  inc p.drops
  if p.drops == Total: p.done.store(true, moRelease)

proc enqueue(p: ptr Journal, id: int) {.gcsafe.}

proc keepCallback(p: ptr Journal, id: int): SchedulerTask =
  let token = Keep(log: p, id: id)
  result = proc() {.gcsafe.} =
    let log = token.log
    let index = token.id
    if log.filling or index != log.calls or log.phase[index] != 0: inc log.faults
    log.phase[index] = 1
    inc log.calls
    if index < Depth:
      enqueue(log, index + Depth)
    if token.log != log or token.id != index or log.phase[index] != 1: inc log.faults
    log.phase[index] = 2
    if index == Depth div 2:
      raise newException(IOError, "exercise ordinary callback error handling")

proc enqueue(p: ptr Journal, id: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    let scheduler {.cursor.} = cast[Scheduler](p.scheduler)
    p.filling = true
    if not scheduler.schedulePinned(0, keepCallback(p, id)): inc p.faults
    p.filling = false

proc prime(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  let p = cast[ptr Journal](ctx)
  p.owner = getThreadId()
  for i in 0 ..< Depth: enqueue(p, i)

let rt = newCurrentThreadRuntime()
let sched = newScheduler(rt, 1, maxGlobalQueue = 2, pinWorkers = false)
var log = Journal(scheduler: cast[pointer](sched))
doAssert sched.schedulePinnedCall(0, prime, addr log)
let limit = getMonoTime() + initDuration(seconds = 5)
while not log.done.load(moAcquire) and getMonoTime() < limit: sleep(1)
sched.shutdownScheduler()
doAssert log.calls == Total and log.drops == Total and log.faults == 0
for phase in log.phase: doAssert phase == 3
echo "PASS: immediate FIFO reuse preserves every running capture and its owner"

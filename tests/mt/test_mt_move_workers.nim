## Ownership at bounded-queue admission, retry and worker shutdown.
import std/[atomics, monotimes, os, times]
import cps/mt/threadpool
import cps/private/[mpmc_ring, mpsc_ring]

type Ticket = object
  drops: ptr int

proc `=destroy`(ticket: Ticket) =
  if ticket.drops != nil: inc ticket.drops[]

proc `=copy`(dst: var Ticket, src: Ticket) {.error.}
proc `=sink`(dst: var Ticket, src: Ticket) =
  raise newException(ValueError, "user hook inside a ring reservation")

proc exerciseTickets[R](_: typedesc[R]) =
  var drops: array[4, int]
  block:
    var ring: R
    when R is MpmcRingQueue[Ticket]:
      ring.initMpmcRingQueue(2)
      template submit(item: untyped): bool = ring.tryEnqueueMove(item)
    else:
      ring.initMpscRingQueue(2)
      template submit(item: untyped): bool = ring.tryEnqueue(item)
    var first = Ticket(drops: addr drops[0])
    var second = Ticket(drops: addr drops[1])
    var retry = Ticket(drops: addr drops[2])
    var received = Ticket(drops: addr drops[3])
    doAssert not ring.tryDequeue(received)
    doAssert received.drops == addr(drops[3])
    doAssert submit(first) and first.drops == nil
    doAssert submit(second) and second.drops == nil
    doAssert not submit(retry)
    doAssert retry.drops == addr(drops[2])
    doAssert ring.tryDequeue(received)
    doAssert received.drops == addr(drops[0])
    doAssert drops == [0, 0, 0, 1]
    doAssert submit(retry) and retry.drops == nil
    when R is MpmcRingQueue[Ticket]: ring.deinitMpmcRingQueue()
    else: ring.deinitMpscRingQueue()
    doAssert drops == [0, 1, 1, 1]
  doAssert drops == [1, 1, 1, 1]

type CopyProbe = object
  id: int

proc `=destroy`(probe: CopyProbe) = discard
proc `=copy`(dst: var CopyProbe, src: CopyProbe) =
  if src.id < 0: raise newException(ValueError, "expected copy failure")
  dst.id = src.id

proc exerciseCopy() =
  var ring: MpmcRingQueue[CopyProbe]
  ring.initMpmcRingQueue(2)
  defer: ring.deinitMpmcRingQueue()
  var original = CopyProbe(id: -1)
  try:
    discard ring.tryEnqueue(original)
    doAssert false, "expected copy failure"
  except ValueError:
    doAssert ring.len == 0 and original.id == -1
  original.id = 1
  doAssert ring.tryEnqueue(original)
  original.id = 2
  doAssert ring.tryEnqueue(original)
  var received: CopyProbe
  doAssert ring.tryDequeue(received) and received.id == 1
  doAssert ring.tryDequeue(received) and received.id == 2

type
  Gate = object
    entered, resume: Atomic[bool]
  Job = object
    header: RawPoolJobHeader
    gate: ptr Gate
    fail: bool
    calls: int

proc runJob(ctx: pointer) {.nimcall, gcsafe.} =
  let job = cast[ptr Job](ctx)
  inc job.calls
  if job.gate != nil:
    job.gate.entered.store(true, moRelease)
    while not job.gate.resume.load(moAcquire): sleep(1)
  if job.fail: raise newException(IOError, "expected job failure")

proc exercisePool() =
  # The worker may borrow these addresses until shutdown joins it.
  var gate: Gate
  var jobs: array[4, Job]
  for job in jobs.mitems: job.header.run = runJob
  jobs[0].gate = addr gate
  jobs[1].fail = true
  let pool = newThreadPool(numThreads = 1, maxPendingTasks = 2)
  try:
    doAssert pool.trySubmitRawJob(addr jobs[0])
    let deadline = getMonoTime() + initDuration(seconds = 5)
    while not gate.entered.load(moAcquire) and getMonoTime() < deadline:
      sleep(1)
    doAssert gate.entered.load(moAcquire)
    doAssert pool.trySubmitRawJob(addr jobs[1])
    doAssert pool.trySubmitRawJob(addr jobs[2])
    doAssert not pool.trySubmitRawJob(addr jobs[3])
    gate.resume.store(true, moRelease)
    doAssert pool.submitRawJob(addr jobs[3])
  finally:
    gate.resume.store(true, moRelease)
    pool.shutdown()
  doAssert not pool.trySubmitRawJob(addr jobs[3])
  for job in jobs: doAssert job.calls == 1

exerciseTickets(MpmcRingQueue[Ticket])
exerciseTickets(MpscRingQueue[Ticket])
exerciseCopy()
exercisePool()
echo "PASS: bounded jobs survive rejection, retry, failure and shutdown exactly once"

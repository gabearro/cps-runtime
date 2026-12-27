## Force a steal, then a full-deque spill. A captured callback queues
## cancellation on its blocked owner before raising a catchable error.
import std/[atomics, monotimes, os, times]
import cps/mt
from cps/private/chase_lev import ChaseLevCapacity
when not compileOption("gc", "atomicArc"):
  from cps/private/cross_thread_closure import borrowUntilPinnedReturn

type
  Trial = object
    scheduler: pointer
    owner, thread: int
    spill: bool
    ready, start, entered, cancelled, replied: Atomic[bool]
    local, remote: Atomic[int]
    retired: array[bool, Atomic[int]]
  Capture = object
    trial: ptr Trial
    remote: bool

var trial {.threadvar.}: ptr Trial
const
  # Three captured steals fill the two-slot return shard, then spill.
  PlainSteals = 3
  StolenJobs = PlainSteals + 2
  LocalGate = not defined(cpsSharedFuturesOnly) and not compileOption("gc", "atomicArc")

template waitFor(test: untyped) =
  block:
    let deadline = getMonoTime() + initDuration(seconds = 10)
    while not (test) and getMonoTime() < deadline: sleep(1)
    doAssert test

proc `=destroy`(capture: Capture) =
  let t = capture.trial
  if t != nil:
    when not compileOption("gc", "atomicArc"):
      doAssert getThreadId() == t.thread
    discard t.retired[capture.remote].fetchAdd(1, moRelease)

proc localJob() {.gcsafe.} =
  doAssert getThreadId() == trial.thread
  discard trial.local.fetchAdd(1, moRelease)

proc reply() {.gcsafe.} =
  doAssert getThreadId() == trial.thread
  doAssert not trial.replied.exchange(true, moAcquireRelease)

proc staticJob() {.gcsafe.} =
  doAssert getThreadId() != trial.thread
  when not compileOption("gc", "atomicArc"):
    doAssert borrowUntilPinnedReturn(trial.owner)
  let scheduler {.cursor.} = cast[Scheduler](trial.scheduler)
  doAssert scheduler.schedulePinned(trial.owner, reply)
  doAssert not trial.replied.load(moAcquire)
  discard trial.remote.fetchAdd(1, moRelease)

proc independent(t: ptr Trial): SchedulerTask =
  let token = Capture(trial: t, remote: true)
  result = proc() {.gcsafe.} =
    doAssert getThreadId() != token.trial.thread
    discard token.trial.remote.fetchAdd(1, moRelease)

proc captured(t: ptr Trial, remote: bool): SchedulerTask =
  let token = Capture(trial: t, remote: remote)
  when LocalGate:
    let gate = if remote: newLocalCpsVoidFuture() else: nil
    if remote:
      doAssert gate.isLocalFast
      gate.addCallback(proc() =
        doAssert getThreadId() == t.thread and gate.isCancelled
        doAssert not t.cancelled.exchange(true, moAcquireRelease))
  result = proc() {.gcsafe.} =
    if not token.remote:
      localJob()
      return
    let run = token.trial
    doAssert getThreadId() != run.thread
    when LocalGate:
      {.cast(gcsafe).}: gate.cancel()
      doAssert not run.cancelled.load(moAcquire)
    elif not compileOption("gc", "atomicArc"):
      doAssert borrowUntilPinnedReturn(run.owner)
    if run.spill:
      run.entered.store(true, moRelease)
      # Keep the peer occupied until every earlier job ran locally.
      waitFor(run.local.load(moAcquire) == ChaseLevCapacity)
    discard run.remote.fetchAdd(1, moRelease)
    raise newException(ValueError, "expected remote failure")

proc holdPeer(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  trial = cast[ptr Trial](ctx)
  trial.ready.store(true, moRelease)
  waitFor(trial.start.load(moAcquire))

proc publish(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    trial = cast[ptr Trial](ctx)
    trial.owner = worker
    trial.thread = getThreadId()
    let scheduler {.cursor.} = cast[Scheduler](trial.scheduler)
    if trial.spill:
      scheduler.schedule(captured(trial, false))
      for _ in 1 ..< ChaseLevCapacity: scheduler.schedule(localJob)
    else:
      for _ in 1 .. PlainSteals: scheduler.schedule(independent(trial))
    scheduler.schedule(captured(trial, true))
    if not trial.spill: scheduler.schedule(staticJob)
    trial.start.store(true, moRelease)
    if trial.spill:
      waitFor(trial.entered.load(moAcquire))
    else:
      # The producer cannot take a job or consume its own return shard.
      waitFor(trial.remote.load(moAcquire) == StolenJobs)

proc exercise(spill: bool) =
  let rt = newMultiThreadRuntime(numWorkers = 2, maxSchedulerQueue = 4,
                                 pinWorkers = false)
  let scheduler {.cursor.} = cast[Scheduler](cast[pointer](rt.schedulerPtr))
  var t = Trial(scheduler: cast[pointer](scheduler), spill: spill)
  let owner = int(spill)
  doAssert scheduler.schedulePinnedCall(1 - owner, holdPeer, addr t)
  waitFor(t.ready.load(moAcquire))
  doAssert scheduler.schedulePinnedCall(owner, publish, addr t)
  waitFor(t.remote.load(moAcquire) == (if spill: 1 else: StolenJobs))
  if not spill: waitFor(t.replied.load(moAcquire))
  when LocalGate:
    waitFor(t.cancelled.load(moAcquire))
  rt.shutdownMtRuntime()
  doAssert t.local.load(moAcquire) == (if spill: ChaseLevCapacity else: 0)
  doAssert t.retired[false].load(moAcquire) == int(spill)
  doAssert t.retired[true].load(moAcquire) == (if spill: 1 else: PlainSteals + 1)

exercise(false)
exercise(true)
echo "PASS: stolen and spilled CPU jobs retire their captures after failure"

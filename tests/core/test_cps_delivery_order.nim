## Serialized, single-owner differential checks for the one-shot contract.
## Each pair has two distinct logical waits. Replay both the public dispatch
## job and the raw callback supplied by the CPS transform. The outer one-shot
## guard must not be able to hide a second call to the generated registration.
import cps/[runtime, transform]

type
  Job = proc() {.closure.}
  Timing = enum inRegistration, queued, afterReturn, lateQueued
  Outcome = enum success, failSecond, throwInRead, cancelFirst, cancelSecond
  Log = ref object
    entries: seq[int]
    first, second, caught, cleanup: int
  Gate = ref object
    id: int
    timing: Timing
    source: CpsFuture[int]
    log: Log
    outcome: Outcome
    inside, published: bool
    armed, probed, reads: int

var
  publishing = -1
  raw, dispatched: array[2, Job]
  queuedMode: array[2, bool]
  deliveries: array[2, int]

proc replay(id: int) =
  let external = dispatched[id]
  let direct = raw[id]
  doAssert external != nil and direct != nil
  external()
  direct()

proc dispatch(cb: sink Job) {.gcsafe.} =
  {.cast(gcsafe).}:
    let id = publishing
    # Cancellation and deferred-cleanup observers are not source events.
    if id < 0 or dispatched[id] != nil:
      cb()
      return
    dispatched[id] = move(cb)
    if not queuedMode[id]:
      let run = dispatched[id]
      run()

proc publish(g: Gate) =
  doAssert not g.published and g.armed == 1
  g.published = true
  let previous = publishing
  publishing = g.id
  try:
    if g.id == 1 and g.outcome == failSecond:
      g.source.fail(newException(ValueError, "delivery"))
    else:
      g.source.complete(20 + 2 * g.id)
  finally:
    publishing = previous
  doAssert dispatched[g.id] != nil

proc finished(g: Gate): bool = g.source.finished
proc getError(g: Gate): ref CatchableError = g.source.getError()

proc hasError(g: Gate): bool =
  # First observable instruction in a valid resumption, before the next
  # suspension has been published. A late claim re-enters this very hook.
  inc g.probed
  doAssert g.probed == 1 and g.log.entries.len == g.id
  doAssert g.inside == (g.timing == inRegistration)
  g.log.entries.add(g.id)
  replay(g.id)
  g.source.hasError

proc read(g: Gate): int =
  inc g.reads
  doAssert g.reads == 1 and g.probed == 1
  replay(g.id)
  if g.id == 1 and g.outcome == throwInRead:
    raise newException(ValueError, "read")
  g.source.read()

proc forward(id: int) =
  inc deliveries[id]
  doAssert deliveries[id] == 1
  # A separate guard must retire the public dispatcher token before its
  # user callback runs, even if the registration underneath is one-shot.
  let external = dispatched[id]
  doAssert external != nil
  external()
  let direct = raw[id]
  direct()
  direct()

proc addCallback(g: Gate, cb: sink Job) =
  let id = g.id
  inc g.armed
  doAssert g.armed == 1 and raw[id] == nil and not g.finished
  raw[id] = move(cb)
  g.inside = true
  try:
    g.source.addCallback(proc() = forward(id))
    if id == 1:
      # First registration has not yet returned in the synchronous case.
      replay(0)
      doAssert g.log.entries == @[0] and g.probed == 0
    if g.timing in {inRegistration, queued}: publish(g)
  finally:
    g.inside = false

proc receive(a, b: Gate, log: Log): CpsPoll[int] {.cps.} =
  defer:
    inc log.cleanup
  try:
    let x = await a
    inc log.first
    let y = await b
    inc log.second
    return x + y
  except ValueError:
    inc log.caught
    return -1

proc deliver(g: Gate) =
  if not g.published:
    publish(g)
  if queuedMode[g.id]:
    doAssert deliveries[g.id] == 0 and g.probed == 0
    let run = dispatched[g.id]
    run()
  doAssert deliveries[g.id] == 1
  replay(g.id)

proc check(firstTime, secondTime: Timing, outcome: Outcome) =
  let log = Log()
  let a = Gate(id: 0, log: log, timing: firstTime, source: newCpsFuture[int](),
               outcome: outcome)
  let b = Gate(id: 1, log: log, timing: secondTime, source: newCpsFuture[int](),
               outcome: outcome)
  queuedMode = [firstTime in {queued, lateQueued}, secondTime in {queued, lateQueued}]
  defer:
    for id in 0 .. 1:
      raw[id] = nil
      dispatched[id] = nil
      deliveries[id] = 0

  let poll = receive(a, b, log)
  doAssert poll.future != nil and a.armed == 1
  let task = poll.future
  if firstTime != inRegistration:
    doAssert not task.finished and log.entries.len == 0
    doAssert log.first == 0 and b.armed == 0 and log.cleanup == 0
  if outcome == cancelFirst:
    task.cancel()
    doAssert task.isCancelled
  deliver(a)
  if outcome == cancelFirst:
    doAssert task.isCancelled and log.cleanup == 1
    doAssert log.entries.len == 0 and a.reads == 0 and b.armed == 0
    doAssert log.first == 0 and log.second == 0 and log.caught == 0
    return

  doAssert a.probed == 1 and a.reads == 1 and log.first == 1 and b.armed == 1
  if secondTime != inRegistration:
    doAssert not task.finished and log.entries == @[0] and log.cleanup == 0
    if secondTime == lateQueued: publish(b)
    # Idle or a distinct second job already queued. Neither permits the
    # retired callback to claim the second wait.
    replay(0)
    doAssert not task.finished and b.probed == 0 and log.second == 0
  if outcome == cancelSecond:
    task.cancel()
    doAssert task.isCancelled
  deliver(b)
  replay(0)
  replay(1)
  doAssert task.finished and log.cleanup == 1
  doAssert deliveries == [1, 1] and log.first == 1
  if outcome == cancelSecond:
    doAssert task.isCancelled and log.entries == @[0]
    doAssert log.second == 0 and log.caught == 0 and b.reads == 0
  else:
    doAssert log.entries == @[0, 1] and b.probed == 1
    doAssert b.reads == ord(outcome != failSecond)
    doAssert log.second == ord(outcome == success)
    doAssert log.caught == ord(outcome != success)
    doAssert task.read() == (if outcome == success: 42 else: -1)

proc exercise() =
  let before = tryCurrentRuntime().runtime
  let local = localFutureDefaultEnabled()
  let rt = newCurrentThreadRuntime()
  setCurrentRuntime(rt)
  rt.callbackDispatcher = dispatch
  var cases = 0
  try:
    for fast in [false, true]:
      setLocalFutureDefault(fast)
      for firstTime in Timing:
        for secondTime in Timing:
          for outcome in Outcome:
            if outcome == cancelFirst and firstTime == inRegistration: continue
            if outcome == cancelSecond and secondTime == inRegistration: continue
            check(firstTime, secondTime, outcome)
            inc cases
  finally:
    rt.callbackDispatcher = nil
    setLocalFutureDefault(local)
    setCurrentRuntime(before)
  doAssert cases == 144
  echo "PASS serialized resume schedules ", cases

exercise()

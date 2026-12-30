## A callback can complete or park this poll again during its initial
## registration. The outer activation must still return its published future.
import std/macros
import cps/[runtime, transform]

type
  Job = proc() {.closure.}
  Outcome = enum doneNow, failNow, parkAgain, failLater, cancelLater
  Registration = ref object
    source: CpsVoidFuture
    mode: Outcome
    active, enteredInline: bool
    starts, ends, catches: int
  Resource = object
    id: int

var queued: Job
var releases: int

proc `=destroy`(item: Resource) =
  if item.id != 0: inc releases

proc acquire(): ref Resource =
  new(result)
  result.id = 42

proc finished(r: Registration): bool = r.source.finished
proc hasError(r: Registration): bool = r.source.hasError
proc getError(r: Registration): ref CatchableError = r.source.getError()

proc addCallback(r: Registration, cb: sink Job) =
  r.source.addCallback(move(cb))
  r.active = true
  try:
    if r.mode == failNow: r.source.fail(newException(ValueError, "first"))
    else: r.source.complete()
  finally:
    r.active = false

proc receive[T](r: Registration, gate: CpsVoidFuture, tag: T): CpsPoll[string] {.cps.} =
  let owner = acquire()
  try:
    await r
    inc r.starts
    r.enteredInline = r.active
    if r.mode notin {doneNow, failNow}: await gate
    inc r.ends
    return $tag & "-" & $owner.id
  except ValueError as err:
    inc r.catches
    return err.msg & "-" & $owner.id

proc dispatch(cb: sink Job) {.gcsafe.} =
  {.cast(gcsafe).}:
    doAssert queued == nil
    queued = move(cb)

proc deliver() =
  doAssert queued != nil
  let job = move(queued)
  job()
  # Replaying a custom dispatcher token must not deliver twice.
  job()

proc check(mode: Outcome, delayed: bool) =
  let r = Registration(source: newCpsVoidFuture(), mode: mode)
  let gate = newCpsVoidFuture()
  let answer = receive(r, gate, "value")
  doAssert answer.future != nil and not r.active
  if delayed:
    doAssert not answer.future.finished and r.starts == 0 and r.catches == 0
    deliver()
  if mode != failNow: doAssert r.enteredInline != delayed
  if mode in {parkAgain, failLater, cancelLater}:
    doAssert not answer.future.finished and r.starts == 1 and r.ends == 0
    if mode == cancelLater: answer.future.cancel()
    if mode == failLater: gate.fail(newException(ValueError, "second"))
    else: gate.complete()
    if delayed: deliver()
  doAssert queued == nil and answer.future.finished
  doAssert r.starts == ord(mode != failNow)
  doAssert r.catches == ord(mode in {failNow, failLater})
  doAssert r.ends == ord(mode in {doneNow, parkAgain})
  case mode
  of doneNow, parkAgain: doAssert answer.read() == "value-42"
  of failNow: doAssert answer.read() == "first-42"
  of failLater: doAssert answer.read() == "second-42"
  of cancelLater: doAssert answer.future.isCancelled

# The client can overload even an exact CpsFuture instantiation. The
# eager path and the callback must resolve the same user operations.
type Packet = ref object
  value, checks, reads: int

proc hasError(f: CpsFuture[Packet]): bool =
  let p = f.readBorrowed()
  inc p.checks
  false

proc read(f: CpsFuture[Packet]): int =
  let p = f.readBorrowed()
  inc p.reads
  p.value

proc consume(f: CpsFuture[Packet]): CpsFuture[int] {.cps.} =
  let value = await f
  return value + 1

# Here both state queries still refer to runtime operations. The
# specialized value read must be resolved independently of those guards.
type Reading = ref object
  calls: int

proc read(f: CpsFuture[Reading]): int =
  let value = f.readBorrowed()
  inc value.calls
  return 23

proc readOnly(f: CpsFuture[Reading]): CpsFuture[int] {.cps.} =
  let n = await f
  return n + 1

proc checkReady() =
  for immediate in [true, false]:
    let value = Reading()
    let source = newCpsFuture[Reading]()
    if immediate: source.complete(value)
    let observed = readOnly(source)
    if not immediate:
      doAssert not observed.finished and value.calls == 0
      source.complete(value)
    doAssert observed.read() == 24 and value.calls == 1

    let p = Packet(value: 41)
    let f = newCpsFuture[Packet]()
    if immediate:
      f.complete(p)
    let resultFuture = consume(f)
    doAssert resultFuture.finished == immediate
    if not immediate:
      doAssert p.reads == 0 and p.checks == 0
      f.complete(p)
    doAssert resultFuture.read() == 42
    doAssert p.reads == 1 and p.checks == 1
  let claimed = newCpsFuture[Packet]()
  doAssert claimed.tryClaimHandoff()
  let consumer = consume(claimed)
  doAssert not consumer.finished
  let value = Packet(value: 43)
  claimed.completeHandoff(value)
  doAssert consumer.read() == 44
  doAssert value.reads == 1 and value.checks == 1

proc twice(f: CpsFuture[seq[string]]): CpsFuture[string] {.cps.} =
  var words = await f
  words[0].add "!"
  let original = await f
  return words[0] & " " & original[0]

proc checkForwarded() =
  let words = completedFuture(@["sample"])
  let linked = newCpsFuture[seq[string]]()
  linked.linkCancellationSource(words)
  linked.completeFrom(words)
  let indirect = newCpsFuture[seq[string]]()
  indirect.completeFrom(linked)
  for source in [words, linked, indirect]:
    doAssert twice(source).read() == "sample! sample"
    doAssert source.read() == @["sample"]
  indirect.ensureShared()
  doAssert twice(indirect).read() == "sample! sample"

# The client can assign a site number when a template is expanded.
# Resolving the ready path must expand each access just once.
type Instrumented = object
  code: int

var sites {.compileTime.}: int
var observedSite: int

macro nextSite(): untyped =
  inc sites
  result = newLit(sites)

template finished(f: CpsFuture[Instrumented]): bool =
  block:
    const site = nextSite()
    observedSite = site
    runtime.finished(f)

proc awaitInstrumented(f: CpsFuture[Instrumented]): CpsFuture[int] {.cps.} =
  let msg = await f
  return msg.code

proc checkInstrumented() =
  for immediate in [false, true]:
    observedSite = 0
    let source = newCpsFuture[Instrumented]()
    if immediate: source.complete(Instrumented(code: 41))
    let answer = awaitInstrumented(source)
    doAssert observedSite == 1
    if not immediate:
      doAssert not answer.finished
      source.complete(Instrumented(code: 41))
    doAssert answer.read() == 41

proc awaitClaimed(f: CpsFuture[int]): CpsFuture[int] {.cps.} =
  let value = await f
  return value + 1

proc checkClaimed() =
  # A claimed handoff excludes cancellation but still owes publication.
  # Use only the built-in accessors so this passes through inspectAwait.
  let f = newCpsFuture[int]()
  doAssert f.tryClaimHandoff()
  let consumer = awaitClaimed(f)
  f.cancel()
  doAssert not f.finished and not f.isCancelled and not consumer.finished
  f.completeHandoff(41)
  doAssert consumer.read() == 42

proc runCases() =
  let original = tryCurrentRuntime().runtime
  let previous = localFutureDefaultEnabled()
  let rt = newCurrentThreadRuntime()
  setCurrentRuntime(rt)
  try:
    for local in [true, false]:
      setLocalFutureDefault(local)
      checkInstrumented()
      checkReady()
      checkClaimed()
      checkForwarded()
    for delayed in [false, true]:
      if delayed: rt.callbackDispatcher = dispatch
      for local in [true, false]:
        setLocalFutureDefault(local)
        for mode in Outcome:
          let before = releases
          let enclosing = getCurrentException()
          check(mode, delayed)
          doAssert getCurrentException() == enclosing
          when defined(gcArc) or defined(gcOrc) or defined(gcAtomicArc):
            doAssert releases == before + 1
  finally:
    rt.callbackDispatcher = nil
    setLocalFutureDefault(previous)
    setCurrentRuntime(original)

try:
  raise newException(IOError, "enclosing")
except IOError:
  runCases()
echo "PASS: published result survives registration, nested suspension and queued delivery"

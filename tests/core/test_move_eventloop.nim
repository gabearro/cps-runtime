## Ownership at timer cleanup, native registration and task aggregation.
import cps/eventloop
import std/monotimes
from cps/eventloop {.all.} as testLoop import NativeSockets

type
  TimerTrial = object
    loop: EventLoop
    released, obsolete, successor, errors, expected: int
    nested: bool
  Capture = object
    trial: ptr TimerTrial

proc `=destroy`(capture: Capture) {.raises: [].} =
  let t = capture.trial
  if t == nil: return
  inc t.released
  try:
    if t.loop.pendingTimerCount() != t.expected: inc t.errors
    if t.nested: discard t.loop.poll()
    discard t.loop.registerTimer(0, proc() = inc t.successor)
  except Exception:
    inc t.errors

proc obsoleteTimer(t: ptr TimerTrial): proc() {.closure.} =
  let capture = new(Capture)
  capture.trial = t
  result = proc() = inc capture.trial.obsolete

proc checkCleanup(width: int, nested: bool) =
  # 254 cancelled entries between two live ones trigger compaction on
  # the 256th push. Smaller groups exercise the cancelled suffix.
  let compact = width == 254
  var t = TimerTrial(loop: newEventLoop(), expected: 1 + ord(compact), nested: nested)
  let root = t.loop.registerTimer(60_000, proc() = doAssert false)
  var cb = obsoleteTimer(addr t)
  let old = t.loop.registerTimer(120_000, move(cb))
  doAssert cb == nil
  old.cancel()
  for i in 1 ..< width:
    let extra = t.loop.registerTimer(120_000 + i, proc() = doAssert false)
    extra.cancel()
  doAssert t.released == 0
  var last: TimerHandle
  if compact:
    last = t.loop.registerTimer(180_000, proc() = doAssert false)
    doAssert t.released == 1
  for i in 0 ..< 3: discard t.loop.poll()
  doAssert t.released == 1 and t.errors == 0
  doAssert t.obsolete == 0 and t.successor == 1
  doAssert t.loop.pendingTimerCount() == t.expected
  root.cancel()
  last.cancel()
  discard t.loop.poll()
  doAssert not t.loop.hasWork()

type
  ReplacementTrial = object
    loop: EventLoop
    slot: TimerHandle
    first, second, releases: int
  ReplacementCapture = object
    trial: ptr ReplacementTrial

proc `=destroy`(capture: ReplacementCapture) =
  if capture.trial != nil:
    let trial = capture.trial
    inc trial.releases
    trial.loop.replaceTimerAt(trial.slot, getMonoTime(),
      proc() = inc trial.second)

proc replacementTimer(trial: ptr ReplacementTrial): proc() {.closure.} =
  let capture = new(ReplacementCapture)
  capture.trial = trial
  result = proc() = discard capture.trial

proc checkReentrantReplacement() =
  var trial = ReplacementTrial(loop: newEventLoop())
  let anchor = trial.loop.registerTimer(60_000, proc() = discard)
  var cb = replacementTimer(addr trial)
  let cancelled = trial.loop.registerTimer(120_000, move(cb))
  cancelled.cancel()
  for i in 0 ..< 252:
    let extra = trial.loop.registerTimer(120_001 + i, proc() = discard)
    extra.cancel()
  let alias = trial.loop.registerTimer(60_000, proc() = discard)
  trial.slot = alias
  trial.loop.replaceTimerAt(trial.slot, getMonoTime(),
    proc() = inc trial.first)
  discard trial.loop.poll()
  doAssert trial.releases == 1
  doAssert trial.first == 0 and trial.second == 1
  anchor.cancel()
  alias.cancel()
  trial.slot.cancel()
  discard trial.loop.poll()

proc checkDeepCopiedHandle() =
  let loop = newEventLoop()
  let source = loop.registerTimer(0, proc() = discard)
  let aggregate = deepCopy(@[(source, 7)])
  doAssert aggregate[0][1] == 7 and not aggregate[0][0].isCancelled
  source.cancel()
  doAssert aggregate[0][0].isCancelled
  discard loop.poll()

type Payload = object
  parts: seq[string]

var copies: int
proc `=copy`(dest: var Payload, source: Payload) =
  inc copies
  dest.parts = source.parts

proc checkTasks() =
  let a = completedFutureOwned(Payload(parts: @["first"]))
  let b = newCpsFuture[Payload]()
  var name = "worker" & $copies
  let first = spawn(a, name)
  let second = spawnOn(currentRuntime(), b, name)
  let original = name
  name[0] = 'W'
  doAssert first.name == original and second.name == original
  copies = 0
  let both = allTasks([first, second])
  b.completeOwned(Payload(parts: @["second"]))
  doAssert both.finished and not both.hasError
  # Each input must remain readable. The assembled sequence has a
  # single owner and needs no additional element copies on publication.
  doAssert copies == 2, "unexpected result copies: " & $copies
  var changed = both.read()
  changed[0].parts[0] = "changed"
  doAssert both.readBorrowed()[0].parts[0] == "first"
  doAssert a.readBorrowed().parts[0] == "first"
  doAssert b.readBorrowed().parts[0] == "second"
  let pending = newCpsFuture[Payload]()
  let cancelled = allTasks([first, spawn(pending)])
  cancelled.cancel()
  pending.completeOwned(Payload(parts: @["late"]))
  doAssert cancelled.isCancelled and pending.readBorrowed().parts[0] == "late"

proc checkWaiters() =
  let first = newCpsFuture[int]()
  let last = newCpsFuture[int]()
  let single = waitAll(first)
  let repeated = waitAll(first, first, last)
  let skipped = waitAll(completedFuture(0), last)
  first.complete(1)
  doAssert single.finished and not repeated.finished and not skipped.finished
  last.complete(2)
  doAssert repeated.finished and skipped.finished
  let a = newCpsVoidFuture()
  let b = newCpsVoidFuture()
  let both = waitAll(a, b)
  let signal = newCpsVoidFuture()
  let interrupted = waitAllOrSignal([a, b], 60_000, signal)
  signal.complete()
  doAssert interrupted.finished and not both.finished
  b.complete()
  doAssert not both.finished
  a.complete()
  doAssert both.finished
  discard getEventLoop().poll()

when NativeSockets:
  import cps/private/socket_selector {.all.}
  from std/nativesockets import SocketHandle, setBlocking
  from std/selectors import Event, IOSelectorsException
  from std/posix import pipe, close, dup, read, write

  type Ticket = object
    drops: ptr int

  proc `=destroy`(ticket: Ticket) =
    if ticket.drops != nil: inc ticket.drops[]

  proc `=copy`(dest: var Ticket, source: Ticket) {.error.}
  proc `=sink`(dest: var Ticket, source: Ticket) =
    raise newException(ValueError, "assignment hook during selector registration")

  proc checkRetry() =
    var drops: int
    let selector = newSocketSelector[Ticket]()
    var ends: array[2, cint]
    doAssert posix.pipe(ends) == 0
    defer:
      selector.close()
      for fd in ends: discard posix.close(fd)
    let closed = posix.dup(ends[0])
    doAssert closed >= 0 and posix.close(closed) == 0
    var pending = Ticket(drops: addr drops)
    try:
      selector.registerPending(SocketHandle(closed), {Event.Read}, pending)
      doAssert false, "closed descriptor accepted"
    except IOSelectorsException:
      discard
    doAssert drops == 0 and pending.drops != nil and selector.count == 0
    let fd = SocketHandle(ends[0])
    selector.registerPending(fd, {Event.Read}, pending)
    doAssert drops == 0 and pending.drops == nil and selector.count == 1
    doAssert selector.getData(fd).drops == addr(drops)
    let grant = selector.unregisterForReplacement(fd)
    doAssert drops == 1 and selector.count == 0
    selector.registerHandle(fd, {Event.Read}, Ticket(drops: addr drops), grant)
    doAssert drops == 1 and selector.count == 1 and selector.contains(fd)
    selector.unregister(fd)
    doAssert drops == 2
    try:
      selector.registerHandle(SocketHandle(closed), {Event.Read}, Ticket(drops: addr drops))
      doAssert false, "closed descriptor accepted"
    except IOSelectorsException:
      discard
    doAssert drops == 3 and selector.count == 0

  proc checkLiteral() =
    type Names = array[6, string]
    const names: Names = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta"]
    let install: proc(s: SocketSelector[Names], fd: SocketHandle,
                      events: set[Event], data: sink Names,
                      replacement: ReplacementGrant) {.nimcall.} = registerHandle[Names]
    let selector = newSocketSelector[Names]()
    var ends: array[2, cint]
    doAssert posix.pipe(ends) == 0
    defer:
      selector.close()
      for fd in ends: discard posix.close(fd)
    let fd = SocketHandle(ends[0])
    install(selector, fd, {Event.Read}, names, default(ReplacementGrant))
    doAssert selector.getData(fd) == names
    selector.unregister(fd)
    var retained = names
    install(selector, fd, {Event.Read}, retained, default(ReplacementGrant))
    retained[0][0] = 'A'
    doAssert selector.getData(fd) == names and retained[0] == "Alpha"
    selector.unregister(fd)

  checkRetry()
  checkLiteral()

  type
    WatchTrial = object
      loop: EventLoop
      fd: SocketHandle
      original, replacement, drops: int
    WatchCapture = object
      trial: ptr WatchTrial

  proc `=destroy`(capture: WatchCapture) =
    if capture.trial != nil: inc capture.trial.drops

  proc receive(t: ptr WatchTrial, expected: char) =
    var byte: char
    doAssert posix.read(cint(t.fd), addr byte, 1) == 1 and byte == expected

  proc replace(t: ptr WatchTrial) =
    t.loop.unregister(t.fd)
    t.loop.registerRead(t.fd, proc() =
      t.receive('c')
      inc t.replacement
      t.loop.unregister(t.fd))
    doAssert t.loop.poll() and t.replacement == 1
    doAssert t.drops == 0

  proc watch(t: ptr WatchTrial): proc() {.closure.} =
    let hold = new(WatchCapture)
    hold.trial = t
    result = proc() =
      let state = hold.trial
      inc state.original
      if state.original == 1: state.receive('a')
      else:
        state.receive('b')
        replace(state)

  proc checkWatch() =
    var ends: array[2, cint]
    doAssert posix.pipe(ends) == 0
    var t = WatchTrial(loop: newEventLoop(), fd: SocketHandle(ends[0]))
    defer:
      t.loop.unregister(t.fd)
      for fd in ends: discard posix.close(fd)
    setBlocking(t.fd, false)
    t.loop.registerOwnedRead(t.fd, watch(addr t))
    var bytes = "abc"
    doAssert posix.write(ends[1], addr bytes[0], 3) == 3
    doAssert t.loop.poll() and t.original == 1 and t.drops == 0
    doAssert t.loop.poll() and t.original == 2 and t.drops == 1
    doAssert t.replacement == 1 and not t.loop.hasWork()

  checkWatch()

for nested in [false, true]:
  for width in [1, 8, 254]:
    checkCleanup(width, nested)
checkReentrantReplacement()
checkDeepCopiedHandle()
let previous = localFutureDefaultEnabled()
for local in [false, true]:
  setLocalFutureDefault(local)
  checkTasks()
  checkWaiters()
setLocalFutureDefault(previous)
echo "PASS: reentrant timer cleanup, selector ownership and task result transfers"

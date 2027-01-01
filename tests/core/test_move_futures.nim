## Exercise public completion with a resource which can only be moved.
## A cancelled or losing publication must still retire its argument once.
import cps/runtime

type
  Releases = array[10, int]
  Ticket = object
    released: ptr int
    id: int

proc `=destroy`(value: Ticket) =
  if value.released != nil: inc value.released[]

proc `=copy`(dest: var Ticket, source: Ticket) {.error.}

proc exercise(releases: var Releases) =
  template ticket(n: int): Ticket =
    Ticket(released: addr releases[n], id: n)

  var input = ticket(0)
  let published = newCpsFuture[Ticket]()
  published.complete(val = move(input))
  doAssert input.released == nil
  published.complete(ticket(1))
  published.completeOwned(ticket(2))
  doAssert published.readBorrowed().id == 0
  doAssert releases[0] == 0 and releases[1] == 1 and releases[2] == 1
  published.ensureShared()
  published.completeTransferred(ticket(3))
  doAssert published.readBorrowed().id == 0 and releases[3] == 1

  let stopped = newCpsFuture[Ticket]()
  stopped.cancel()
  stopped.complete(ticket(4))
  doAssert stopped.isCancelled and releases[4] == 1
  let ready = completedFuture(val = ticket(5))
  let local = completedLocalFuture(val = ticket(6))
  let owned = completedFutureOwned(ticket(7))
  let inlinePoll = CpsPoll[Ticket](value: ticket(8)).asFuture()
  let pendingPoll = CpsPoll[Ticket](future: ready, value: ticket(9)).asFuture()
  doAssert pendingPoll == ready and pendingPoll.readBorrowed().id == 5
  doAssert local.readBorrowed().id == 6 and owned.readBorrowed().id == 7
  doAssert inlinePoll.readBorrowed().id == 8 and releases[9] == 1

proc checkAliases() =
  # A large immutable literal can be passed by address by Nim's C backend.
  type Names = array[4, string]
  const names: Names = ["one", "two", "three", "four"]
  let publish: proc(fut: CpsFuture[Names], val: sink Names) {.nimcall.} =
    complete[Names]
  let direct = newCpsFuture[Names]()
  publish(direct, names)
  publish(direct, ["a", "b", "c", "d"])
  doAssert direct.read() == names and completedFuture(names).read() == names
  doAssert completedLocalFuture(names).read() == names
  doAssert CpsPoll[Names](value: names).asFuture().read() == names

  var data = newSeq[string](2)
  data[0] = "first"
  data[1] = "second"
  let before = addr data[0]
  let snapshot = completedFuture(data)
  let target = newCpsFuture[seq[string]]()
  target.complete(move(data))
  doAssert data.len == 0
  doAssert (unsafeAddr target.readBorrowed()[0]) == before
  doAssert (unsafeAddr snapshot.readBorrowed()[0]) != before
  let retained = newCpsFuture[seq[string]]()
  retained.complete(snapshot.readBorrowed())
  doAssert (unsafeAddr retained.readBorrowed()[0]) != (unsafeAddr snapshot.readBorrowed()[0])
  var mutable = target.read()
  mutable[0][0] = 'F'
  doAssert snapshot.read()[0] == "first" and target.read()[0] == "first"

  let sharedError = newException(IOError, "original")
  let failed = newCpsFuture[int]()
  let signal = newCpsVoidFuture()
  failed.fail(err = sharedError)
  signal.fail(err = sharedError)
  doAssert failed.getError() == sharedError and signal.getError() == sharedError
  doAssert failedFuture[int](err = sharedError).getError() == sharedError
  doAssert failedLocalFuture[int](err = sharedError).getError() == sharedError
  doAssert failedVoidFuture(err = sharedError).getError() == sharedError
  doAssert failedLocalVoidFuture(err = sharedError).getError() == sharedError

proc checkTrampoline() =
  type Frame = ref object of Continuation
    attempts: int
  proc step(c: sink Continuation): Continuation {.nimcall.} =
    inc Frame(c).attempts
    if Frame(c).attempts == 1: raise newException(IOError, "retry")
    halt(move(c))
  let c = Frame(fn: step)
  var t = initTrampoline(c)
  try:
    discard t.bounce()
    doAssert false
  except IOError:
    discard
  doAssert not t.bounce() and c.attempts == 2 and c.isFinished()

let original = localFutureDefaultEnabled()
for local in [false, true]:
  setLocalFutureDefault(local)
  var releases = default(Releases)
  exercise(releases)
  for count in releases: doAssert count == 1
  checkAliases()
setLocalFutureDefault(original)
checkTrampoline()
echo "PASS: move-only completion, retained reads, errors and trampoline retry"

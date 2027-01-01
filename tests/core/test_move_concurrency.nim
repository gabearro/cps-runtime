## Verify transfer of non-copyable resources and snapshots of shared values.
import std/options
import cps/[runtime, eventloop, transform]
import cps/concurrency/[channels, broadcast, asynciter, taskgroup]

type Token = object
  id: int

var released: array[101, int]
proc `=destroy`(token: Token) =
  if token.id != 0: inc released[token.id]
proc `=copy`(dest: var Token, source: Token) {.error.}

proc transferTokens() =
  let ch = newAsyncChannel[Token](1)
  doAssert ch.trySend(Token(id: 1))
  doAssert not ch.trySend(Token(id: 2))
  let cancelled = ch.send(Token(id: 3))
  let pending = ch.send(Token(id: 4))
  cancelled.cancel()
  doAssert cancelled.isCancelled and not pending.finished
  var resumed = 0
  pending.addCallback(proc() =
    inc resumed
    let refilled = ch.tryRecv()
    doAssert refilled.get().id == 4
    doAssert ch.trySend(Token(id: 5))
  )
  let first = ch.recv()
  doAssert first.readBorrowed().id == 1 and resumed == 1
  let next = ch.tryRecv()
  doAssert next.get().id == 5

  let stale = ch.recv()
  stale.cancel()
  let direct = ch.recv()
  doAssert ch.send(Token(id: 6)).finished
  doAssert stale.isCancelled and direct.readBorrowed().id == 6
  let ready = ch.recv()
  doAssert ch.trySend(Token(id: 7))
  doAssert ready.readBorrowed().id == 7

  doAssert ch.trySend(Token(id: 8))
  let blocked = ch.send(Token(id: 9))
  ch.close()
  doAssert blocked.getError() of ChannelClosed
  doAssert not ch.trySend(Token(id: 10))
  doAssert ch.send(Token(id: 11)).getError() of ChannelClosed
  let last = ch.recv()
  doAssert last.readBorrowed().id == 8
  doAssert first.readBorrowed().id == 1 and direct.readBorrowed().id == 6

  let unbounded = newAsyncChannel[Token]()
  for i in 12 .. 100:
    var token = Token(id: i)
    doAssert unbounded.trySend(move(token))
  unbounded.close()
  for i in 12 .. 100:
    let item = unbounded.recv()
    doAssert item.readBorrowed().id == i

type Large = object
  body: array[128, uint64]
  name: string
const literal = Large(name: "large constant")

proc sendLarge(s: Sender[Large]): CpsVoidFuture =
  s.emit(literal)

proc checkLiterals() =
  let ch = newAsyncChannel[Large](1)
  doAssert ch.trySend(literal)
  let parked = ch.send(literal)
  doAssert not parked.finished
  let buffered = ch.recv()
  doAssert parked.finished and buffered.readBorrowed().name == literal.name
  doAssert ch.tryRecv().get().name == literal.name
  let waiting = ch.recv()
  doAssert ch.trySend(literal)
  doAssert waiting.readBorrowed().name == literal.name
  ch.close()
  let source = newAsyncIterator[Large](sendLarge)
  doAssert runCps(source.next()).get().name == literal.name

proc produce(s: Sender[seq[string]]): CpsVoidFuture {.cps.} =
  var reusable = @["first"]
  await s.emit(reusable)
  reusable[0] = "skip"
  await s.emit(reusable)
  await cpsYield()
  reusable[0] = "last"
  await s.emit(move(reusable))

proc checkSnapshots() =
  let ch = newAsyncChannel[seq[string]](1)
  var retry = @["retry"]
  doAssert ch.trySend(@["occupied"])
  doAssert not ch.trySend(retry)
  doAssert retry == @["retry"]
  discard ch.tryRecv()
  doAssert ch.trySend(retry)
  retry[0] = "changed"
  let queued = ch.recv()
  doAssert queued.read() == @["retry"]
  ch.close()

  let bus = newBroadcast[seq[string]](1)
  let direct = bus.subscribe().recv()
  let buffered = bus.subscribe()
  bus.send(retry)
  retry[0] = "reused"
  var snapshot = direct.read()
  snapshot[0] = "modified"
  doAssert direct.read() == @["changed"] and buffered.recv().read() == @["changed"]
  bus.close()

  let source = newAsyncIterator[seq[string]](produce)
  let kept = source.filter(proc(x: seq[string]): bool = x[0] != "skip")
  let resultFut = kept.take(2).collect()
  doAssert runCps(resultFut) == @[@["first"], @["last"]]
  doAssert resultFut.read() == @[@["first"], @["last"]]

  let group = newTaskGroup(epCollectAll)
  let blocked = newCpsVoidFuture()
  group.spawn(blocked)
  let early = group.wait()
  let allErrors = group.waitAll()
  blocked.fail(newException(ValueError, "recorded"))
  doAssert early.getError() of TaskGroupError
  doAssert allErrors.read().len == 1 and allErrors.read()[0].msg == "recorded"
  let late = group.wait()
  let lateError = late.getError()
  doAssert lateError of TaskGroupError
  doAssert cast[ref TaskGroupError](lateError).errors[0].msg == "recorded"
  doAssert group.waitAll().read()[0].msg == "recorded"

let original = localFutureDefaultEnabled()
for local in [false, true]:
  setLocalFutureDefault(local)
  reset(released)
  transferTokens()
  when defined(gcArc) or defined(gcOrc) or defined(gcAtomicArc):
    for i in 1 .. 100:
      doAssert released[i] == 1, "token " & $i & " released " & $released[i] & " times"
  checkLiterals()
  checkSnapshots()
setLocalFutureDefault(original)
echo "verified exclusive channel transfers, reentry and independent snapshots"

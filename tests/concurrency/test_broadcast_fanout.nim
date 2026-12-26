## Recheck mixed queues, bounded and spilled delivery batches, callback
## reentry, promotion of a selected waiter, and owned payload snapshots.
import std/options
import cps/runtime
import cps/concurrency/broadcast

type
  RejectedCallback = object of CatchableError
  Action = enum sendBroadcast, sendWatch, closeBroadcast, removeReceiver, closeWatch

var dispatchCount, rejectedCalls: int
proc reject(cb: sink proc() {.closure.}) {.gcsafe.} =
  inc dispatchCount
  raise newException(RejectedCallback, "one callback was rejected")

proc noteOne(slot: ptr int): proc() {.closure.} =
  result = proc() = inc slot[]

proc rejectOne(broken: CpsRuntime, action: Action, badIndex: int,
              withObserver: bool) =
  const width = 41
  let bus = newBroadcast[int](2)
  let watch = newWatch[int](0)
  var waits: array[width, CpsFuture[int]]
  var seen: array[width, int]
  let single = if action == removeReceiver: bus.subscribe() else: nil
  for i in 0 ..< width:
    case action
    of sendBroadcast, closeBroadcast:
      waits[i] = bus.subscribe().recv()
    of removeReceiver:
      waits[i] = single.recv()
    of sendWatch, closeWatch:
      let reader = watch.subscribe()
      doAssert reader.recv().read() == 0
      waits[i] = reader.recv()
    if i != badIndex or withObserver:
      waits[i].addCallbackOn(RuntimeHandle(), noteOne(addr seen[i]))
    if i == badIndex:
      # LIFO callback dispatch. The rejected callback is the newest one.
      waits[i].addCallbackOn(RuntimeHandle(runtime: broken),
        proc() = inc rejectedCalls)
  dispatchCount = 0
  rejectedCalls = 0
  case action
  of sendBroadcast: bus.send(73)
  of sendWatch: watch.send(73)
  of closeBroadcast: bus.close()
  of closeWatch: watch.close()
  of removeReceiver: bus.unsubscribe(single)
  doAssert dispatchCount == 1 and rejectedCalls == 0
  for i, f in waits:
    # All selected receivers settle even if an earlier callback was rejected.
    doAssert f.finished
    if action in {sendBroadcast, sendWatch}:
      doAssert f.readBorrowed() == 73
    else:
      doAssert f.getError() of BroadcastClosed
    if i != badIndex or withObserver: doAssert seen[i] == 1
  bus.close()
  watch.close()


type CheckedMove = object
  id: int

var claimed: bool
proc `=destroy`(v: CheckedMove) = discard
proc `=copy`(dst: var CheckedMove, src: CheckedMove) = dst.id = src.id
proc `=sink`(dst: var CheckedMove, src: CheckedMove) =
  if claimed: raise newException(ValueError, "custom move during handoff")
  dst.id = src.id

proc checkSelection() =
  let bus = newBroadcast[CheckedMove](2)
  var waits: array[19, CpsFuture[CheckedMove]]
  for w in waits.mitems: w = bus.subscribe().recv()
  let direct = newCpsFuture[CheckedMove]()
  doAssert direct.tryClaimHandoff()
  claimed = true
  try:
    direct.completeHandoff(CheckedMove(id: 72))
    bus.send(CheckedMove(id: 73))
  finally:
    claimed = false
  doAssert direct.finished and direct.readBorrowed().id == 72
  for w in waits:
    doAssert w.finished and w.readBorrowed().id == 73
  bus.close()

proc rejection() =
  let broken = newCurrentThreadRuntime()
  broken.callbackDispatcher = reject
  for action in Action:
    for index in [0, 15, 16, 40]:
      for observer in [false, true]:
        rejectOne(broken, action, index, observer)

proc logIndex(log: ptr seq[int], index: int): proc() {.closure.} =
  result = proc() = log[].add index

proc ordered(n: int) =
  let bus = newBroadcast[int](5)
  var first, second: seq[CpsFuture[int]]
  var a, b: seq[int]
  for i in 0 ..< n:
    let rx = bus.subscribe()
    for j in 0 ..< i mod 4:
      let discarded = rx.recv()
      discarded.cancel()
    first.add rx.recv()
    second.add rx.recv()
    first[i].addCallback(logIndex(addr a, i))
    second[i].addCallback(logIndex(addr b, i))
  first[0].addCallback(proc() =
    if n > 1:
      # The last waiter is reserved, even when it lives in an overflow
      # batch. Its original delivery must survive promotion and cancel.
      first[^1].ensureShared()
      first[^1].cancel()
    bus.send(89))
  bus.send(37)
  doAssert a.len == n and b.len == n
  for i in 0 ..< n:
    doAssert a[i] == i and b[i] == i
    doAssert first[i].read() == 37 and second[i].read() == 89
  bus.close()

proc mixed() =
  const N = 91
  let bus = newBroadcast[int](3)
  var members: array[N, BroadcastReceiver[int]]
  var gone, direct: array[N, CpsFuture[int]]
  for i in 0 ..< N:
    members[i] = bus.subscribe()
    if i > 5 and i mod 4 == 2:
      gone[i] = members[i].recv()
      gone[i].cancel()
    if i > 5 and i mod 3 != 0:
      direct[i] = members[i].recv()
  bus.send(73)
  for i in 0 ..< N:
    if gone[i] != nil: doAssert gone[i].isCancelled
    if direct[i] == nil:
      doAssert members[i].tryRecv().get == 73
    else:
      doAssert direct[i].read() == 73
    doAssert members[i].tryRecv().isNone
  bus.close()

proc ownedSnapshots() =
  var bus = newBroadcast[seq[string]](3)
  var members: seq[BroadcastReceiver[seq[string]]]
  var selected, stillWaiting: seq[CpsFuture[seq[string]]]
  for i in 0 ..< 83:
    members.add bus.subscribe()
    selected.add members[^1].recv()
    stillWaiting.add members[^1].recv()
  var payload = @["first", "second"]
  selected[0].addCallback(proc() =
    payload[0] = "changed"
    bus.unsubscribe(members[^1])
    bus.close()
    members.setLen(0)
    bus = nil)
  bus.send(payload)
  doAssert payload[0] == "changed" and bus == nil
  for f in selected: doAssert f.read() == @["first", "second"]
  for f in stillWaiting:
    doAssert f.finished and f.getError() of BroadcastClosed

proc largeValues() =
  type Page = array[1024, byte]
  var data: Page
  for i in 0 ..< data.len: data[i] = byte((i * 13 + 19) mod 251)
  let bus = newBroadcast[Page](1)
  var waits: seq[CpsFuture[Page]]
  for i in 0 ..< 25: waits.add bus.subscribe().recv()
  bus.send(data)
  for f in waits: doAssert f.read() == data
  bus.close()

var destroyed: int
type
  LeaseValue = object
    id: int
  Lease = ref LeaseValue
proc `=destroy`(v: LeaseValue) =
  if v.id == 178: inc destroyed

proc lastReference() =
  var bus = newBroadcast[Lease]()
  var data = Lease(id: 178)
  var waits: seq[CpsFuture[Lease]]
  for i in 0 ..< 51: waits.add bus.subscribe().recv()
  waits[0].addCallback(proc() =
    data = nil
    bus = nil)
  bus.send(data)
  for f in waits: doAssert f.read().id == 178
  doAssert destroyed == 0

type Payload = object
  id: int
var faultAt: int
proc `=copy`(target: var Payload, source: Payload) =
  if faultAt > 0:
    dec faultAt
    if faultAt == 0: raise newException(ValueError, "copy stopped")
  target.id = source.id

proc raisingCopy(limit: int) =
  let bus = newBroadcast[Payload](2)
  var receives: seq[CpsFuture[Payload]]
  for i in 0 ..< 61: receives.add bus.subscribe().recv()
  var stopped = false
  let source = Payload(id: 4)
  faultAt = limit
  try:
    bus.send(source)
  except ValueError:
    stopped = true
  finally:
    faultAt = 0
  doAssert stopped
  var delivered = 0
  for f in receives:
    if f.finished:
      doAssert f.read().id == 4
      inc delivered
  doAssert delivered > 0 and delivered < receives.len
  bus.send(Payload(id: 5))
  for i, f in receives:
    doAssert f.finished and f.read().id == (if i < delivered: 4 else: 5)
  bus.close()

let rt = newCurrentThreadRuntime()
setCurrentRuntime(rt)
for local in [false, true]:
  setLocalFutureDefault(local)
  for n in [1, 3, 7, 8, 15, 16, 17, 31, 32, 33, 65, 257]:
    ordered(n)
  mixed()
  ownedSnapshots()
  largeValues()
  destroyed = 0
  lastReference()
  doAssert destroyed == 1
  raisingCopy(5)
  raisingCopy(39)
  checkSelection()
  rejection()
setLocalFutureDefault(false)
setCurrentRuntime(nil)
echo "verified direct, buffered, nested and cancelled publication with inline and overflow storage"

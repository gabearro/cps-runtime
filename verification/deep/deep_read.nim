## Finite application-level work. No selector state is needed to decide
## whether a peer is owed a callback. Buffer observations until the end.
import cps/eventloop
from std/nativesockets import setBlocking, SocketHandle
from std/posix import socketpair, AF_UNIX, SOCK_STREAM, read, write, close,
  EAGAIN, EWOULDBLOCK
import std/[os, strutils]

type
  Pair = array[2, cint]
  Action = enum arm, give, take, post, ran, turn
  Observation = object
    kind: Action
    who, value, ok: int

proc run(width, limit: int, placement, renewal: string, units: int) =
  doAssert width in 1 .. 128 and limit in 0 .. 8 and units in 1 .. 16
  doAssert placement in ["none", "before", "after", "both", "outer", "leaf"]
  doAssert renewal in ["none", "self", "peer", "others", "replace", "refill"]
  let name = "work-" & $width & "-" & $limit & "-" & placement & "-" &
             renewal & "-" & $units
  let loop = newEventLoop()
  loop.enableCrossThreadWake()
  var pairs = newSeq[Pair](width)
  for p in pairs.mitems:
    doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, p) == 0
    setBlocking(SocketHandle(p[0]), false)
    setBlocking(SocketHandle(p[1]), false)
  defer:
    for p in pairs:
      loop.unregister(p[0].int)
      for f in p: discard close(f)
    loop.disableCrossThreadWake()
  var credits = newSeq[int](width)
  var version = newSeq[int](width)
  var trace = newSeqOfCap[Observation]((width + 12) * width * units)
  var remaining = width * units
  var calls, depth, peak, posted, completed, emptyTurns, rounds, inner: int
  var firstMiss: int

  proc record(kind: Action, i = 0, v = 0, ok = 0) =
    trace.add Observation(kind: kind, who: i, value: v, ok: ok)

  proc grant(i, count: int) =
    var payload: array[16, char]
    doAssert write(pairs[i][1], addr payload[0], count) == count
    record(give, i, count)

  proc marker() =
    inc completed
    record(ran)

  proc enqueue() =
    inc posted
    record(post)
    loop.scheduleCallback(marker)

  proc install(i: int)
  proc renew(i: int, replace: bool) =
    let fd = SocketHandle(pairs[i][0])
    if replace: loop.unregister(fd)
    else: loop.disarmReadWatch(fd)
    install(i)

  proc deliver(i, revision: int) =
    var ch: char
    let size = read(pairs[i][0], addr ch, 1)
    if size != 1:
      let err = osLastError().int
      doAssert size < 0 and err in [EAGAIN.int, EWOULDBLOCK.int]
    record(take, i, revision, ord(size == 1))
    inc calls
    doAssert calls <= width * units * 4 + 128
    if size != 1 or revision != version[i]: return
    dec credits[i]
    dec remaining
    if renewal == "self" or renewal == "refill":
      if credits[i] > 0:
        renew(i, false)
        if renewal == "refill": grant(i, 1)
    elif renewal == "peer":
      let j = (i + 1) mod width
      if j != i and credits[j] > 0: renew(j, false)
    elif renewal in ["others", "replace"]:
      # Bytes stay in place. The other readers are continuously eligible
      # apart from the inline switch to a new application callback.
      for j in 0 ..< width:
        if j != i and credits[j] > 0: renew(j, renewal == "replace")
    if placement in ["before", "both"]: enqueue()
    if depth < limit:
      inc depth
      inc inner
      peak = max(peak, depth)
      try:
        discard loop.poll()
      finally:
        dec depth
    if placement in ["after", "both"] or
        (placement == "outer" and depth == 0) or
        (placement == "leaf" and depth == limit):
      enqueue()

  proc install(i: int) =
    inc version[i]
    let revision = version[i]
    loop.armReadWatch(SocketHandle(pairs[i][0]), proc() = deliver(i, revision))
    record(arm, i, revision)

  for i in 0 ..< width:
    credits[i] = units
    install(i)
    grant(i, (if renewal == "refill": 1 else: units))

  var tail = 0
  while rounds < width * units * 4 + 16:
    inc rounds
    let owed = remaining > 0 or posted > completed
    let prior = calls + completed
    let didWork = loop.poll()
    doAssert didWork == (calls + completed > prior)
    if not didWork and owed:
      inc emptyTurns
      if firstMiss == 0:
        firstMiss = rounds
    record(turn)
    if remaining == 0 and posted == completed:
      inc tail
      if tail >= 3: break
  let stats = loop.getStats()
  doAssert stats.callbackErrors == 0 and stats.wakeSignalsSent == 0
  doAssert stats.totalIoEvents == int64(calls) and stats.totalCallbacksRun == int64(completed)
  echo "begin ", name
  for e in trace:
    case e.kind
    of arm: echo "arm ", e.who, " ", e.value
    of give: echo "give ", e.who, " ", e.value
    of take: echo "take ", e.who, " ", e.value, " ", e.ok
    of post: echo "post"
    of ran: echo "run"
    of turn: echo "turn"
  echo "done"
  stderr.writeLine(name, " turns=", rounds, " calls=", calls, " nested=", inner,
    " maxDepth=", peak, " markers=", completed, "/", posted,
    " outstanding=", remaining, " occupiedEmpty=", emptyTurns,
    " firstEmpty=", firstMiss)

let previous = isSchedulerWorker
isSchedulerWorker = true
try:
  if paramCount() == 0:
    for width in [1, 2, 4, 33]:
      for mode in ["none", "peer", "others", "replace"]:
        run(width, 0, "after", mode, 1)
    for level in [1, 2, 4, 8]:
      for slot in ["none", "before", "after", "both", "outer", "leaf"]:
        for mode in ["none", "self", "peer", "others", "replace", "refill"]:
          run(7, level, slot, mode, 3)
  elif paramCount() == 5:
    run(parseInt(paramStr(1)), parseInt(paramStr(2)), paramStr(3), paramStr(4),
        parseInt(paramStr(5)))
  else:
    quit("usage: deep_read [WIDTH DEPTH MARKERS RENEWAL UNITS]", 2)
finally:
  isSchedulerWorker = previous

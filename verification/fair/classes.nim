## Count useful service per completed outer turn, entirely through public
## APIs. A peer is either explicitly paused or eligible throughout. At most
## one live application socket participates, with independent directions
## on duplicate handles in duplex mode, as in the native SocketStream.
import cps/eventloop
from std/nativesockets import setBlocking, SocketHandle
from std/posix import socketpair, AF_UNIX, SOCK_STREAM, read, write, close, dup
import std/[monotimes, os, strutils]

type
  Pair = array[2, cint]
  Totals = array[5, int]  # timer, local, posted, received, sent

proc pair(): Pair =
  doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, result) == 0
  for f in result: setBlocking(SocketHandle(f), false)

proc sendOne(fd: cint, value: char) =
  var ch = value
  doAssert write(fd, addr ch, 1) == 1

proc receiveOne(fd: cint, value: char) =
  var ch: char
  doAssert read(fd, addr ch, 1) == 1 and ch == value

proc trial(worker: bool, paused: int, direction, local, posts: string, turns: int) =
  doAssert paused in 0 .. 256 and turns in 1 .. 2048
  doAssert direction in ["rx", "tx", "both"]
  doAssert local in ["self", "timer"]
  doAssert posts in ["off", "self", "timer"]
  let previous = isSchedulerWorker
  isSchedulerWorker = worker
  defer: isSchedulerWorker = previous
  let loop = newEventLoop()
  loop.enableCrossThreadWake()
  let target = pair()
  let rx = direction != "tx"
  let tx = direction != "rx"
  let writer = if direction == "both": dup(target[0]) else: target[0]
  doAssert writer >= 0
  var quiet = newSeq[Pair](paused)
  for p in quiet.mitems: p = pair()
  defer:
    for p in quiet:
      loop.unregister(p[0].int)
      for f in p: discard close(f)
    loop.unregister(target[0].int)
    if direction == "both":
      loop.unregister(writer.int)
      discard close(writer)
    for fd in target: discard close(fd)
    loop.disableCrossThreadWake()

  # A paused filter retains a byte yet owes no callback. Establish these
  # first, without changing registrations during any measured opportunity.
  for p in quiet:
    let fd = SocketHandle(p[0])
    loop.armReadWatch(fd, proc() =
      doAssert false, "disarmed peer was delivered")
    loop.disarmReadWatch(fd)
    sendOne(p[1], 'p')

  var rows = newSeq[Totals](turns)
  var hits: Totals
  var running = true
  let deadline = getMonoTime()

  proc localCb() =
    inc hits[1]
    doAssert hits[1] < 1024
    if running and local == "self": loop.scheduleCallback(localCb)

  proc postedCb() {.gcsafe.} =
    {.cast(gcsafe).}:
      inc hits[2]
      doAssert hits[2] < 1024
      if running and posts == "self": loop.postToEventLoop(postedCb)

  proc timerCb() =
    inc hits[0]
    doAssert hits[0] < 1024
    if running:
      # One continually due producer, not an advancing clock threshold.
      loop.registerTimerAt(deadline, timerCb)
      if local == "timer": loop.scheduleCallback(localCb)
      if posts == "timer": loop.postToEventLoop(postedCb)

  if rx:
    loop.armReadWatch(SocketHandle(target[0]), proc() =
      receiveOne(target[0], 'r')
      inc hits[3])
    # Even the final read in the observation window leaves a byte owed.
    var payload = repeat('r', turns + 8)
    doAssert write(target[1], addr payload[0], payload.len) == payload.len
  if tx:
    loop.registerWrite(writer.int, proc() =
      sendOne(writer, 'w')
      receiveOne(target[1], 'w')
      inc hits[4])
  if local == "self": loop.scheduleCallback(localCb)
  if posts == "self": loop.postToEventLoop(postedCb)
  loop.registerTimerAt(deadline, timerCb)

  for t in 0 ..< turns:
    hits = default(Totals)
    discard loop.poll()
    rows[t] = hits

  # Stop recurring producers and consume outstanding callbacks before
  # releasing their environments. These turns are not in the observations.
  running = false
  loop.unregister(target[0].int)
  if direction == "both": loop.unregister(writer.int)
  for p in quiet: loop.unregister(p[0].int)
  for i in 0 ..< 4:
    hits = default(Totals)
    discard loop.poll()
  loop.drainCrossThreadQueue()
  doAssert loop.getStats().callbackErrors == 0

  let mode = if worker: "worker" else: "manual"
  let name = mode & "-" & $paused & "-" & direction & "-" & local & "-" & posts
  echo "case ", name, " ", turns, " ", ord(posts != "off"), " ", ord(rx), " ", ord(tx)
  for r in rows:
    echo r[0], " ", r[1], " ", r[2], " ", r[3], " ", r[4]
  echo "done"

if paramCount() == 0:
  for paused in [0, 1, 2, 8, 31, 32, 33, 64, 96]:
    for direction in ["rx", "tx", "both"]:
      for local in ["self", "timer"]:
        trial(true, paused, direction, local, "off", 128)
      for posts in ["self", "timer"]:
        trial(true, paused, direction, "self", posts, 128)
        trial(true, paused, direction, "timer", posts, 128)
    trial(false, paused, "both", "timer", "timer", 128)
elif paramCount() == 6:
  doAssert paramStr(1) in ["worker", "manual"]
  trial(paramStr(1) == "worker", parseInt(paramStr(2)), paramStr(3),
        paramStr(4), paramStr(5), parseInt(paramStr(6)))
else:
  quit("usage: classes [worker|manual PAUSED rx|tx|both self|timer off|self|timer TURNS]", 2)

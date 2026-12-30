## Every client renews itself with an already due absolute deadline.
## Existing service is owed first, then the new cohort in deadline order.
import cps/eventloop
import std/[monotimes, times]

proc exercise(width: int, worker, nested, tied: bool) =
  const Rounds = 9
  let loop = newEventLoop()
  let prior = isSchedulerWorker
  isSchedulerWorker = worker
  if worker: loop.enableCrossThreadWake()
  defer:
    if worker: loop.disableCrossThreadWake()
    isSchedulerWorker = prior
  let origin = getMonoTime() - initDuration(seconds = 1)
  var calls, depth: int
  var seen = newSeq[bool](width * Rounds)
  var t = newSeq[TimerHandle](width)
  let future = loop.registerTimer(60000, proc() = doAssert false)
  proc arm(id, round: int) =
    let rank = if tied: 0 elif (round and 1) == 0: id else: width - id - 1
    let whenDue = origin + initDuration(nanoseconds = rank - width * round)
    loop.replaceTimerAt(t[id], whenDue, proc() =
      doAssert calls div width == round, "renewal displaced an earlier service cohort"
      if not tied: doAssert calls mod width == rank, "distinct due times lost order"
      doAssert not seen[round * width + id]
      seen[round * width + id] = true
      inc calls
      if round + 1 < Rounds:
        arm(id, round + 1)
        if nested and depth == 0 and calls mod 3 == 2:
          inc depth
          try: discard loop.poll()
          finally: dec depth)
    if (round + id) mod 4 == 0:
      let cancelled = loop.registerTimerAt(whenDue, proc() = doAssert false)
      cancelled.cancel()
  for i in countdown(width - 1, 0): arm(i, 0)
  for turn in 1 .. width * Rounds:
    let before = calls
    discard loop.poll()
    doAssert calls > before, "continuously due work did not advance"
    if calls == width * Rounds: break
  doAssert calls == width * Rounds
  for paid in seen: doAssert paid
  future.cancel()
  discard loop.poll()
  doAssert loop.pendingTimerCount() == 0 and loop.getStats.callbackErrors == 0

for worker in [false, true]:
  for nested in [false, true]:
    for tied in [false, true]:
      for width in [1, 2, 3, 31, 64, 65, 257]:
        exercise(width, worker, nested, tied)
echo "PASS: 56 repeated-timer schedules, with cancellation, nested polls and deadlines"

when defined(posix):
  # A manually driven reactor also has to reach an active socket.
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, read, close
  from std/nativesockets import setBlocking, SocketHandle

  type Source = enum readySource, timerSource, postSource

  proc sample(source: Source, limit: int) =
    let loop = newEventLoop()
    doAssert not isSchedulerWorker
    loop.enableCrossThreadWake()
    defer: loop.disableCrossThreadWake()
    var pair: array[2, cint]
    doAssert posix.socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
    setBlocking(SocketHandle(pair[0]), false)
    defer:
      loop.unregister(pair[0].int)
      for fd in pair: discard posix.close(fd)

    let deadline = getMonoTime() - initDuration(milliseconds = 10)
    var firstIo = -1
    var calls = 0
    var running = true
    proc service() {.gcsafe.} =
      {.cast(gcsafe).}:
        inc calls
        if running and calls < limit:
          case source
          of readySource: loop.scheduleCallback(service)
          of timerSource: discard loop.registerTimerAt(deadline, service)
          of postSource: loop.postToEventLoop(service)

    loop.registerRead(pair[0].int, proc() =
      var ch: char
      doAssert posix.read(pair[0], addr ch, 1) == 1 and ch == 'x'
      doAssert firstIo == -1
      firstIo = calls
      loop.unregister(pair[0].int))
    var mark = 'x'
    doAssert posix.write(pair[1], addr mark, 1) == 1
    case source
    of readySource: loop.scheduleCallback(service)
    of timerSource: discard loop.registerTimerAt(deadline, service)
    of postSource: loop.postToEventLoop(service)

    var turns = 0
    while firstIo < 0 and turns < 8:
      inc turns
      discard loop.poll()
    running = false
    for i in 0 ..< 3: discard loop.poll()
    doAssert firstIo >= 0 and calls <= limit and loop.getStats.callbackErrors == 0
    if limit >= 256:
      doAssert firstIo < limit, "repeated callbacks monopolized a manual poll"

  for source in Source:
    for limit in [8, 256, 4096]:
      sample(source, limit)

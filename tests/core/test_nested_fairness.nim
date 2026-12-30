## Actual level-triggered sockets. No sleeps, time thresholds or CPU placement.
## Each callback queues one local marker after its optional nested poll.
## This makes both the inner and outer worker dispatch yield immediately.
import cps/eventloop
from cps/eventloop {.all.} as loopInternals import NativeSockets, WorkerIoBatch

when defined(linux) or defined(macosx):
  from std/nativesockets import setBlocking, SocketHandle
  when defined(linux):
    from std/posix import dup, dup2
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, read, write, close

  from std/importutils import privateAccess

  proc drained(loop: EventLoop): bool =
    privateAccess(typeof(loop[]))
    loop.pendingEvents == 0 and not loop.inDispatch

  type Pair = array[2, cint]
  const Width = 2 * WorkerIoBatch

  proc openAll(pairs: var openArray[Pair]) =
    for p in pairs.mitems:
      doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, p) == 0
      setBlocking(SocketHandle(p[0]), false)

  proc dispose(loop: EventLoop, pairs: openArray[Pair]) =
    for p in pairs:
      loop.unregister(p[0].int)
      for f in p: discard close(f)
    loop.disableCrossThreadWake()

  proc pulse(p: Pair, value: char) =
    var c = value
    doAssert write(p[1], addr c, 1) == 1

  proc take(p: Pair, value: char) =
    var c: char
    doAssert read(p[0], addr c, 1) == 1 and c == value

  proc replacement(reuseFilter: bool) =
    let loop = newEventLoop()
    loop.enableCrossThreadWake()
    var pairs: array[Width + 2, Pair]
    openAll(pairs)
    defer: loop.dispose(pairs)
    var first, witnesses, fresh, markers: int
    var released = false
    proc mark() = inc markers
    proc replace(i: int) =
      let f = SocketHandle(pairs[i][0])
      take(pairs[i], 'a')
      if reuseFilter: loop.disarmReadWatch(f)
      else: loop.unregister(f)
      loop.armReadWatch(f, proc() =
        doAssert released, "old token reached a newer read"
        take(pairs[i], 'b')
        loop.unregister(f)
        inc fresh)
    proc witness(i: int) =
      loop.registerRead(pairs[i][0].int, proc() =
        take(pairs[i], 'w')
        loop.unregister(pairs[i][0].int)
        inc witnesses
        loop.scheduleCallback(mark))
    proc original(i: int) =
      loop.registerRead(pairs[i][0].int, proc() =
        doAssert first == 0, "retired read replayed"
        first = i + 1
        take(pairs[i], 'a')
        loop.unregister(pairs[i][0].int)
        # Consume and replace all other tokens while their original
        # batch is current. The same-filter variant keeps generation,
        # so a merged suffix must retain the original batch epoch.
        for j in 0 ..< Width:
          if j != i: replace(j)
        for j in Width ..< pairs.len: pulse(pairs[j], 'w')
        # Nested polling must still make progress on newly ready sockets.
        for attempt in 0 ..< Width + 2:
          if witnesses > 0: break
          discard loop.poll()
        doAssert witnesses > 0
        loop.scheduleCallback(mark))
    for i in Width ..< pairs.len: witness(i)
    for i in 0 ..< Width:
      original(i)
      pulse(pairs[i], 'a')
    for t in 0 ..< Width * 2: discard loop.poll()
    doAssert first > 0 and witnesses == 2 and markers == 3 and fresh == 0
    released = true
    for i in 0 ..< Width:
      if i + 1 != first: pulse(pairs[i], 'b')
    for t in 0 ..< Width * 2: discard loop.poll()
    doAssert fresh == Width - 1 and loop.userIoHandleCount == 0
    doAssert loop.getStats.callbackErrors == 0
    echo "PASS: replacement before nested selection, reuseFilter=", reuseFilter

  proc overlap(queue: bool) =
    # Both polls can select the same persistent watch. If an inner call
    # consumes its byte, a saved outer token must not invoke it again.
    let loop = newEventLoop()
    loop.enableCrossThreadWake()
    var pairs: array[4, Pair]
    openAll(pairs)
    defer: loop.dispose(pairs)
    var hits: array[4, int]
    var calls, markers, round: int
    proc mark() = inc markers
    proc watch(i: int) =
      loop.registerRead(pairs[i][0].int, proc() =
        inc hits[i]
        doAssert hits[i] == round, "overlapping batches replayed a consumed read"
        take(pairs[i], 'x')
        inc calls
        if calls == 1:
          discard loop.poll()
          doAssert calls >= 2, "nested poll failed to service a different ready watch"
        if queue: loop.scheduleCallback(mark))
    for i in 0 ..< pairs.len: watch(i)
    for pass in 1 .. 2:
      round = pass
      calls = 0
      markers = 0
      for p in pairs: pulse(p, 'x')
      for t in 0 ..< Width: discard loop.poll()
      doAssert calls == pairs.len and markers == (if queue: calls else: 0)
      doAssert loop.userIoHandleCount == pairs.len
      doAssert loop.getStats.callbackErrors == 0
    doAssert loop.drained, "quiescence left a ready token or active dispatch"
    echo "PASS: overlapping persistent watches, queued=", queue

  proc rotation(nested: bool, width: int, aliased = false) =
    let
      Windows = 2
      Turns = width * 4
    let loop = newEventLoop()
    loop.enableCrossThreadWake()
    var pairs = newSeq[Pair](width)
    openAll(pairs)
    defer: loop.dispose(pairs)
    # Even if the same socket monopolizes every call it stays readable.
    var payload = newSeq[char](2 * Windows * Turns + 1)
    var hits = newSeq[int](width)
    var calls, markers, inner: int
    var inside = false
    proc mark() = inc markers
    proc watch(i: int) =
      loop.registerRead(pairs[i][0].int, proc() =
        take(pairs[i], '\0')
        inc calls
        inc hits[i]
        if inside:
          inc inner
        elif nested:
          inside = true
          try: discard loop.poll()
          finally: inside = false
        loop.scheduleCallback(mark))
    when defined(linux):
      # Keep the old open file description alive while reusing its
      # number for the last watch. Both can still appear in epoll.
      var old: Pair
      if aliased:
        let fd = pairs[^1][0]
        loop.registerRead(fd.int, proc() =
          doAssert false, "retired alias dispatched")
        old = [dup(fd), pairs[^1][1]]
        doAssert old[0] >= 0
        var tmp: array[1, Pair]
        openAll(tmp)
        doAssert dup2(tmp[0][0], fd) == fd
        doAssert close(tmp[0][0]) == 0
        pairs[^1][1] = tmp[0][1]
      defer:
        if aliased:
          for f in old: discard close(f)
    for i in 0 ..< width:
      watch(i)
      doAssert write(pairs[i][1], addr payload[0], payload.len) == payload.len

    when defined(linux):
      if aliased: pulse(old, 's')

    for window in 1 .. Windows:
      let priorInner = inner
      for n in hits.mitems: n = 0
      for t in 0 ..< Turns:
        let before = calls
        discard loop.poll()
        doAssert calls - before in (1 - ord(aliased)) .. (1 + ord(nested)), "lost progress or skipped a yield"
        doAssert markers == calls, "a queued marker did not run"
      var visited = 0
      for n in hits:
        if n > 0: inc visited
      echo "nested=", nested, " alias=", aliased, " window=", window, " visited=", visited,
        "/", width, " callbacks=", calls, " inner=", inner - priorInner
      doAssert not nested or inner > priorInner
      doAssert loop.getStats.callbackErrors == 0
      doAssert visited == width, "continuously readable sockets were skipped across rotations"

  proc run() =
    let previous = isSchedulerWorker
    isSchedulerWorker = true
    defer: isSchedulerWorker = previous
    replacement(false)
    replacement(true)
    overlap(true)
    when NativeSockets:
      rotation(false, Width)
      for width in [Width div 2 + 1, Width, Width + 1, Width + Width div 2 + 1]:
        rotation(true, width)
      when defined(linux):
        rotation(true, Width + 2, aliased = true)
    else:
      # The stdlib poll selector scans from index zero every time.
      # Exercise the admitted suffix independently of selector fairness.
      rotation(false, WorkerIoBatch)
      rotation(true, WorkerIoBatch)
    overlap(false)
    echo "PASS: bounded progress with recursive polling and queued work"
  run()

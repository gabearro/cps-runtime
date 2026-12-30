## Finite traces for the owner cursor. Read the actual token order
## after admission. All readiness, registration, cancellation and nested
## polls go through public APIs. No sleeps, clocks or injected events.
import cps/eventloop
from cps/eventloop {.all.} as source import NativeSockets

when NativeSockets and defined(linux):
  from std/importutils import privateAccess
  from std/nativesockets import setBlocking, SocketHandle
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, read, write, close
  from cps/private/socket_selector import fd

  type
    Pair = array[2, cint]
    Callback = proc() {.closure.}
    Cursor = object
      epoch: uint64
      head: int
      suffix: seq[int]
      dispatching: bool

  proc cursor(loop: EventLoop): Cursor =
    # The only private access. Observe the suffix at the instant a callback
    # first has control. Never retain a pointer into event or selector storage.
    privateAccess(typeof(loop[]))
    result.epoch = loop.ioBatch
    result.head = loop.nextReady
    result.dispatching = loop.inDispatch
    doAssert loop.pendingEvents >= 0 and result.head >= 0
    doAssert result.head + loop.pendingEvents <= loop.readyEvents[].len
    for i in result.head ..< result.head + loop.pendingEvents:
      result.suffix.add(loop.readyEvents[][i].fd)

  proc openPair(): Pair =
    doAssert socketpair(AF_UNIX, SOCK_STREAM, 0, result) == 0
    for f in result: setBlocking(SocketHandle(f), false)

  proc pulse(p: Pair, token: char) =
    var value = token
    doAssert write(p[1], addr value, 1) == 1

  proc take(f: int, token: char) =
    var value: char
    doAssert read(cint(f), addr value, 1) == 1 and value == token

  proc dispose(loop: EventLoop, pairs: openArray[Pair]) =
    for p in pairs:
      loop.unregister(p[0].int)
      for f in p: discard close(f)
    loop.disableCrossThreadWake()

  proc admit(loop: EventLoop, p: Pair, cb: Callback, token: char) =
    # The live renewals put the whole cohort in the native recheck FIFO.
    # Roles are assigned only after seeing the returned keys.
    for i in 0 .. 2: loop.armReadWatch(SocketHandle(p[0]), cb)
    pulse(p, token)

  proc checkSuffix(view: Cursor, original: seq[int], consumed: int) =
    doAssert view.head == consumed + 1
    doAssert view.suffix.len == original.len - consumed
    for i, f in view.suffix: doAssert f == original[consumed + i]

  # The initial admission is A, dry*, B, X, Y, C, D, E, U, T. A drains the
  # dry prefix without modifying its watches. B rearms X on its existing
  # filter, then cancels Y. Destroying Y's capture calls poll inside B.
  # C and D recursively poll again. U and T survive all five stack frames.
  type
    Chain = object
      loop: EventLoop
      pairs: seq[Pair]
      admitted: seq[int]
      epoch: uint64
      dry, rank, entries, depth, peak, markers, rearmed: int
      cancelFd, releases: int
      worker, cancelling: bool
      releaseFailure: string
    Capture = object
      state: ptr Chain
      key: int

  proc `=destroy`(capture: Capture) {.raises: [].} =
    let s = capture.state
    if s == nil or capture.key != s.cancelFd: return
    inc s.releases
    try:
      doAssert s.cancelling and s.depth == 2 and s.entries == 2
      doAssert s.loop.poll()
      doAssert s.entries == 5 and s.depth == 2
    except Exception as err:
      s.releaseFailure = err.msg

  proc afterRearm(s: ptr Chain, f: int): Callback =
    result = proc() =
      # X stayed readable after rearming. Its old token cannot authorize
      # delivery even though the underlying filter identity did not change.
      doAssert s.entries == 7 and s.loop.cursor.epoch > s.epoch
      take(f, 'r')
      s.loop.unregister(f)
      inc s.rearmed

  proc alterPeers(s: ptr Chain) =
    let x = s.admitted[s.dry + 1]
    let y = s.admitted[s.dry + 2]
    take(x, 'a')
    s.loop.disarmReadWatch(SocketHandle(x))
    s.loop.armReadWatch(SocketHandle(x), afterRearm(s, x))
    for p in s.pairs:
      if p[0].int == x: pulse(p, 'r')
    s.cancelFd = y
    s.cancelling = true
    s.loop.unregister(y)
    s.cancelling = false
    doAssert s.releaseFailure.len == 0, s.releaseFailure
    doAssert s.releases == 1 and s.entries == 5
    take(y, 'a') # no stale callback consumed the cancelled watch's byte

  proc enter(s: ptr Chain, f: int) =
    let view = s.loop.cursor
    doAssert view.dispatching
    inc s.depth
    defer: dec s.depth
    s.peak = max(s.peak, s.depth)
    inc s.entries
    let entry = s.entries
    if entry == 1:
      doAssert view.head == 1 and view.suffix.len == s.dry + 8
      s.epoch = view.epoch
      s.admitted = view.suffix
      s.rank = view.suffix.len
    else:
      # Each successful claim strictly shrinks the prefix ending in T.
      # Check every remaining key as well as the numeric rank, so replacing
      # the whole batch with a shorter fresh one cannot pass this oracle.
      const positions = [0, 3, 4, 5, 6, 7] # B C D E U T
      doAssert entry in 2 .. 7
      let at = s.dry + positions[entry - 2]
      doAssert f == s.admitted[at] and view.epoch == s.epoch
      checkSuffix(view, s.admitted, at + 1)
      doAssert view.suffix.len < s.rank
      s.rank = view.suffix.len
    take(f, 'a')
    s.loop.unregister(f)
    case entry
    of 1:
      for i in 0 ..< s.dry: take(s.admitted[i], 'a')
      doAssert s.loop.poll()
    of 2: alterPeers(s)
    of 3, 4: doAssert s.loop.poll()
    else: discard
    if entry <= 5:
      doAssert s.entries == 5
      let tail = s.loop.cursor
      doAssert tail.dispatching and tail.epoch == s.epoch
      checkSuffix(tail, s.admitted, s.dry + 6)
    if s.worker and entry in [1, 6, 7]:
      s.loop.scheduleCallback(proc() = inc s.markers)

  proc install(s: ptr Chain, p: Pair) {.noinline.} =
    # The closure alone owns this capture after install returns.
    let capture = new(Capture)
    capture.state = s
    capture.key = p[0].int
    let cb = proc() = enter(capture.state, capture.key)
    s.loop.admit(p, cb, 'a')

  proc chainTrace(worker: bool, dry: int) =
    let previous = isSchedulerWorker
    isSchedulerWorker = worker
    defer: isSchedulerWorker = previous
    var state = Chain(loop: newEventLoop(), worker: worker, dry: dry,
                      cancelFd: -1, pairs: newSeq[Pair](dry + 9))
    let s = addr state
    let loop = s.loop
    if worker: loop.enableCrossThreadWake()
    for p in s.pairs.mitems: p = openPair()
    defer: loop.dispose(s.pairs)
    for p in s.pairs: install(s, p)
    doAssert loop.poll()
    doAssert s.peak == 5 and s.depth == 0 and s.releases == 1
    if worker:
      for completed in 5 .. 6:
        let tail = loop.cursor
        doAssert not tail.dispatching and tail.epoch == s.epoch
        doAssert s.entries == completed and s.markers == completed - 4
        doAssert tail.suffix.len == 7 - completed
        doAssert loop.poll()
      doAssert s.markers == 3
    doAssert s.entries == 7 and s.rank == 0 and s.rearmed == 0
    doAssert loop.userIoHandleCount() == dry + 1
    doAssert loop.poll() and s.rearmed == 1
    doAssert not loop.poll()
    doAssert loop.userIoHandleCount() == dry and s.entries == 7
    doAssert loop.getStats().callbackErrors == 0
    echo "PASS shared suffix worker=", worker, " dry=", dry, " depth=", s.peak

  # A -> B -> C. With just one dry token left, a nested empty poll must
  # preserve it exactly. A second nested poll obtains a different cohort.
  # Its first callback posts a marker, forcing a yield with two saved keys.
  # None of the three returning old frames owns those two keys.
  proc displacedTrace() =
    let previous = isSchedulerWorker
    isSchedulerWorker = true
    defer: isSchedulerWorker = previous
    let loop = newEventLoop()
    loop.enableCrossThreadWake()
    var pairs: array[7, Pair]
    for p in pairs.mitems: p = openPair()
    defer: loop.dispose(pairs)
    var epoch: uint64
    var original: seq[int]
    var replacement: Cursor
    var oldCalls, newCalls, markers, returns, finalRead: int

    proc mark() = inc markers
    proc fresh(f: int): Callback =
      result = proc() =
        let view = loop.cursor
        doAssert view.dispatching and view.epoch == epoch + 1
        if newCalls == 0:
          doAssert view.head == 1 and view.suffix.len == 2
          replacement = view
        else:
          doAssert returns == 3 and f == replacement.suffix[newCalls - 1]
          checkSuffix(view, replacement.suffix, newCalls)
        take(f, 'n')
        loop.unregister(f)
        inc newCalls
        loop.scheduleCallback(mark)

    proc originalRead(f: int): Callback =
      result = proc() =
        let view = loop.cursor
        if oldCalls == 3:
          doAssert newCalls == 3 and f == original[^1] and view.epoch > epoch + 1
          take(f, 'z')
          loop.unregister(f)
          inc finalRead
          return
        if oldCalls == 0:
          doAssert view.head == 1 and view.suffix.len == 3
          epoch = view.epoch
          original = view.suffix
        else:
          doAssert view.epoch == epoch and f == original[oldCalls - 1]
          checkSuffix(view, original, oldCalls)
        take(f, 'o')
        loop.unregister(f)
        inc oldCalls
        if oldCalls == 3:
          take(original[^1], 'o')
          doAssert not loop.poll()
          doAssert loop.cursor == view, "an empty nested poll changed its caller's suffix"
          for i in 4 .. 6:
            loop.admit(pairs[i], fresh(pairs[i][0].int), 'n')
        doAssert loop.poll()
        doAssert oldCalls == 3 and newCalls == 1 and markers == 1
        doAssert loop.cursor == replacement, "an old frame moved the replacement cursor"
        inc returns

    for i in 0 .. 3:
      loop.admit(pairs[i], originalRead(pairs[i][0].int), 'o')
    doAssert loop.poll()
    doAssert returns == 3 and newCalls == 1
    var settled = replacement
    settled.dispatching = false
    doAssert loop.cursor == settled
    for n in 2 .. 3:
      doAssert loop.poll()
      doAssert newCalls == n and markers == n
    doAssert not loop.poll() and loop.userIoHandleCount() == 1
    for p in pairs:
      if p[0].int == original[^1]: pulse(p, 'z')
    doAssert loop.poll() and finalRead == 1
    doAssert not loop.poll() and loop.userIoHandleCount() == 0
    doAssert loop.getStats().callbackErrors == 0
    echo "PASS empty probe and epoch displacement across three old frames"

  # A manual loop can become entirely empty inside its first callback.
  # Runtime quiescence may discard the remaining retired keys without
  # selecting a new batch. The Lean model retains them as invalid tokens.
  proc quiescentTrace() =
    let previous = isSchedulerWorker
    isSchedulerWorker = false
    defer: isSchedulerWorker = previous
    let loop = newEventLoop()
    var pairs: array[3, Pair]
    for p in pairs.mitems: p = openPair()
    defer: loop.dispose(pairs)
    var calls: int
    proc removeAll() =
      inc calls
      doAssert calls == 1
      let before = loop.cursor
      doAssert before.suffix.len == 2
      for p in pairs: loop.unregister(p[0].int)
      doAssert not loop.poll()
      let after = loop.cursor
      doAssert after.dispatching and after.epoch == before.epoch
      doAssert after.suffix.len == 0
    for p in pairs: loop.admit(p, removeAll, 'q')
    doAssert loop.poll() and calls == 1 and loop.userIoHandleCount() == 0
    for p in pairs: take(p[0].int, 'q')
    doAssert not loop.poll() and loop.getStats().callbackErrors == 0
    echo "PASS empty manual loop discards retired suffix without delivery"

  for worker in [false, true]:
    for dry in [0, 1, 7, 23]: chainTrace(worker, dry)
  chainTrace(false, 55)
  displacedTrace()
  quiescentTrace()
else:
  echo "SKIP: native Linux socket selector required"

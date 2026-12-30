## Run against the Linux native selector with ARC, ORC or Atomic ARC.
## The default oracle requires preservation. The separate, explicit
## -d:nestedExpectedLegacy build reproduces a lost queue position on the old scheduler.
## No private fields, injected readiness, elapsed-time checks or sleeps.
import cps/eventloop
from cps/eventloop {.all.} as testLoop import NativeSockets

when NativeSockets and defined(linux):
  from std/nativesockets import SocketHandle, setBlocking
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, read, write, close,
    dup, dup2

  type
    Pair = array[2, cint]
    Callback = proc() {.closure.}
    DuringDrop = enum noPoll, dry, sibling, withdraw, reuse, supersede
    Rearm = enum refresh, retained
    Trial = object
      loop: EventLoop
      target, fresh: Pair
      action: DuringDrop
      prefix, drops, retiredCalls, dropErrors, activeAtDrop: int
      polls, markers, installErrors: int
      worker, replacing: bool
      order, firstNested, afterDrop: string
    Capture = object
      trial: ptr Trial

  proc openPair(): Pair =
    doAssert socketpair(AF_UNIX, SOCK_STREAM, 0, result) == 0
    for fd in result: setBlocking(SocketHandle(fd), false)

  proc pulse(pair: Pair, value: char) =
    var byte = value
    doAssert write(pair[1], addr byte, 1) == 1

  proc take(fd: cint, expected: char) =
    var byte: char
    doAssert read(fd, addr byte, 1) == 1 and byte == expected

  proc ready(s: ptr Trial, fd: cint, byte, tag: char): Callback =
    result = proc() =
      take(fd, byte)
      s.loop.unregister(fd.int)
      s.order.add(tag)
      if s.worker:
        # Yield when a productive batch has another token. Subsequent
        # service may come from the saved suffix or a fresh selection.
        s.loop.scheduleCallback(proc() = inc s.markers)

  proc onRelease(s: ptr Trial) =
    inc s.drops
    doAssert s.replacing and s.drops == 1
    s.activeAtDrop = s.loop.userIoHandleCount()
    if s.action != noPoll:
      # Cross one complete 64-position prefix per poll, plus the prefix
      # containing the held position. A live, dry peer keeps select active.
      let turns = if s.action == sibling: 2 else: 1 + s.prefix div 64
      for i in 0 ..< turns:
        discard s.loop.poll()
        inc s.polls
        if i == 0: s.firstNested = s.order
    s.afterDrop = s.order
    let fd = s.target[0]
    case s.action
    of withdraw, reuse:
      # No live native registration exists here. This must cancel the
      # pending transfer even if the outer ADD will still succeed.
      s.loop.unregister(fd.int)
      if s.action == reuse:
        doAssert dup2(s.fresh[0], fd) == fd
    of supersede:
      # A nested install owns this slot. The outer caller must see a
      # registration failure and must leave the nested callback in place.
      s.loop.armReadWatch(SocketHandle(fd), ready(s, fd, 't', 'N'))
    else: discard

  proc `=destroy`(capture: Capture) {.raises: [].} =
    if capture.trial != nil:
      try: onRelease(capture.trial)
      except Exception: inc capture.trial.dropErrors

  proc queue(loop: EventLoop, fd: cint, callback: Callback) =
    # Two renewals exercise both the older two-step grant and a FIFO
    # which grants a position immediately on the first renewal.
    for i in 0 .. 2:
      loop.armReadWatch(SocketHandle(fd), callback)

  proc installOld(s: ptr Trial) {.noinline.} =
    # Keep the last strong reference in the installed closure. No managed
    # reference leads from this capture back to its owner or the loop.
    let capture = new(Capture)
    capture.trial = s
    let old = proc() = inc capture.trial.retiredCalls
    queue(s.loop, s.target[0], old)

  proc renew(loop: EventLoop, fd: cint, callback: Callback, how: Rearm) =
    if how == retained: loop.disarmReadWatch(SocketHandle(fd))
    loop.armReadWatch(SocketHandle(fd), callback)

  proc run(worker: bool, action: DuringDrop, how: Rearm, prefix: int): string =
    let oldWorker = isSchedulerWorker
    isSchedulerWorker = worker
    defer: isSchedulerWorker = oldWorker
    var state = Trial(loop: newEventLoop(), worker: worker, action: action,
                      prefix: prefix, target: openPair())
    let s = addr state
    let loop = s.loop
    if worker: loop.enableCrossThreadWake()
    let peer = openPair()
    var pairs = @[peer, s.target]
    var alias = -1.cint
    defer:
      for pair in pairs:
        loop.unregister(pair[0].int)
        for fd in pair: discard close(fd)
      if alias >= 0: discard close(alias)
      if worker: loop.disableCrossThreadWake()

    if action == reuse:
      s.fresh = openPair()
      pairs.add(s.fresh)
      alias = dup(s.target[0])
      doAssert alias >= 0

    # Prefix entries are real, active reads without data. Do not remove
    # them during the nested poll. The older socket is continuously ready.
    proc idle() = doAssert false, "dry prefix was dispatched"
    for i in 0 ..< prefix:
      let p = openPair()
      pairs.add(p)
      queue(loop, p[0], idle)
    installOld(s)
    pulse(s.target, 't')
    let peerCb = ready(s, peer[0], 'p', 'P')
    loop.armReadWatch(SocketHandle(peer[0]), peerCb)

    if action == sibling:
      # A younger renewed sibling must be probed past the held head. An
      # ordinary ready decoy distinguishes this from polling native events
      # immediately, regardless of the order in which epoll returns them.
      let ordinary = openPair()
      let younger = openPair()
      pairs.add(ordinary)
      pairs.add(younger)
      loop.armReadWatch(SocketHandle(ordinary[0]), ready(s, ordinary[0], 'd', 'D'))
      queue(loop, younger[0], ready(s, younger[0], 's', 'S'))
      pulse(ordinary, 'd')
      pulse(younger, 's')

    let fd = s.target[0]
    let replacement = ready(s, fd, (if action == reuse: 'f' else: 't'), 'T')
    let before = loop.userIoHandleCount()
    doAssert s.drops == 0
    s.replacing = true
    loop.registerRead(SocketHandle(fd), replacement,
                      proc(message: string) = inc s.installErrors)
    s.replacing = false
    doAssert s.drops == 1 and s.dropErrors == 0 and s.retiredCalls == 0
    doAssert s.activeAtDrop == before - 1
    doAssert s.installErrors == ord(action == supersede)
    doAssert s.polls == (if action == noPoll: 0 elif action == sibling: 2
                         else: 1 + prefix div 64)
    if action == sibling:
      doAssert s.firstNested == "S" and s.afterDrop == "SD"
    else:
      doAssert s.afterDrop.len == 0
    doAssert loop.userIoHandleCount() == prefix + 2

    # P acquires a position before either registration is renewed again.
    # A restored T stays ahead of P. A withdrawn or fresh T starts behind P.
    # Repeated rearm must neither silently lose a grant nor duplicate one.
    queue(loop, peer[0], peerCb)
    for i in 0 ..< 7:
      if action != supersede: renew(loop, fd, replacement, how)
      renew(loop, peer[0], peerCb, how)
    if action == reuse: pulse(s.fresh, 'f')
    pulse(peer, 'p')
    for turn in 1 .. 6:
      discard loop.poll()
      if s.order.len == s.afterDrop.len + 2: break
    # No replay of a retired, held, saved or already-consumed callback.
    for i in 1 .. 2: discard loop.poll()
    doAssert s.retiredCalls == 0 and s.drops == 1
    doAssert loop.getStats().callbackErrors == 0
    doAssert loop.userIoHandleCount() == prefix
    doAssert s.markers == (if worker: s.order.len else: 0)
    if action == reuse: take(alias, 't')
    result = s.order

  proc main() =
    const legacy = defined(nestedExpectedLegacy)
    var cases, failed, inversions: int
    for worker in [false, true]:
      for how in Rearm:
        for action in DuringDrop:
          for prefix in [0, 1, 62, 63, 64, 65, 127, 128]:
            if action != dry and prefix != 0: continue
            let observed = run(worker, action, how, prefix)
            let expected = case action
                           of noPoll: "TP"
                           of dry: (if legacy: "PT" else: "TP")
                           of sibling: (if legacy: "SDPT" else: "SDTP")
                           of withdraw, reuse: "PT"
                           of supersede: "PN"
            inc cases
            if (action == dry and observed == "PT") or
                (action == sibling and observed == "SDPT"): inc inversions
            if observed != expected:
              inc failed
              echo "FAIL worker=", worker, " action=", action, " rearm=", how,
                   " prefix=", prefix, " observed=", observed, " expected=", expected
    echo "nested replacement cases=", cases, " legacyOracle=", legacy,
         " lostPositions=", inversions, " mismatches=", failed
    doAssert failed == 0

  main()
else:
  echo "SKIP: native Linux socket selector required"

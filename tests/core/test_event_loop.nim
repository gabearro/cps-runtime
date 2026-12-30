## Tests for CPS event loop

import cps/runtime
import cps/transform
import cps/eventloop
import std/[monotimes, times]

type PendingCapture = object
  released, invoked: ptr int

proc `=destroy`(capture: PendingCapture) =
  if capture.released != nil: inc capture.released[]

proc pendingPost(released, invoked: ptr int): proc() {.closure, gcsafe.} =
  let probe = PendingCapture(released: released, invoked: invoked)
  result = proc() {.gcsafe.} = inc probe.invoked[]

proc rawPost(context: pointer) {.nimcall, gcsafe.} =
  inc cast[ptr int](context)[]

block shutdownWithQueuedWork:
  let loop = newEventLoop()
  var invoked, released: int
  loop.enableCrossThreadWake()
  loop.postToEventLoop(pendingPost(addr released, addr invoked))
  loop.postRawToEventLoop(rawPost, addr invoked)
  doAssert invoked == 0 and released == 0
  loop.disableCrossThreadWake()
  doAssert released == 1 and invoked == 0
  loop.enableCrossThreadWake()
  loop.drainCrossThreadQueue()
  loop.disableCrossThreadWake()
  doAssert released == 1 and invoked == 0
  echo "PASS: shutdown releases queued captures without invoking managed or raw posts"

when not compileOption("gc", "atomicArc"):
  import cps/private/cross_thread_closure

  proc retainRoute(ctx: pointer) {.nimcall, gcsafe.} =
    inc cast[ptr int](ctx)[]

  proc returnPost(ctx: pointer, owner: int, task: OwnedClosureTask) {.nimcall, gcsafe.} =
    doAssert owner == 12
    dec cast[ptr int](ctx)[]
    var pending = task
    type Callback = proc() {.closure, gcsafe.}
    releaseClosureTask(pending, Callback)

  block releaseRouteOnShutdown:
    let loop = newEventLoop()
    var invoked, released, retained: int
    loop.enableCrossThreadWake()
    let previous = currentClosureReturnRoute()
    bindClosureReturnRoute(ClosureReturnRoute(ctx: addr retained, owner: 12,
      retain: retainRoute, release: returnPost))
    try:
      loop.postToEventLoop(pendingPost(addr released, addr invoked))
      loop.postToEventLoop(pendingPost(addr released, addr invoked))
    finally:
      bindClosureReturnRoute(previous)
    doAssert retained == 2 and released == 0
    loop.disableCrossThreadWake()
    doAssert invoked == 0 and released == 2 and retained == 0
    echo "PASS: queued callbacks return through their retained owner routes exactly once"

# Test 1: cpsSleep
block testCpsSleep:
  proc sleepTest(): CpsVoidFuture {.cps.} =
    await cpsSleep(50)

  let start = getMonoTime()
  let fut = sleepTest()
  runCps(fut)
  let elapsed = (getMonoTime() - start).inMilliseconds
  assert elapsed >= 40, "Sleep should take at least 40ms, took " & $elapsed & "ms"
  echo "PASS: cpsSleep"

# Test 2: cpsYield
block testCpsYield:
  var counter = 0

  proc yieldTest(): CpsVoidFuture {.cps.} =
    counter = 1
    await cpsYield()
    counter = 2

  let fut = yieldTest()
  assert counter == 1, "Should have executed first part"
  runCps(fut)
  assert counter == 2, "Should have executed second part after yield"
  echo "PASS: cpsYield"

block testReactorTurn:
  # Saving the operation before entering a runtime must not enqueue on
  # the previous loop. The new loop alone can complete this frame.
  proc later(op: typeof(nextReactorTurn())): CpsFuture[int] {.cps.} =
    await op
    return 17

  let initial = getEventLoop()
  let op = nextReactorTurn()
  let rt = newCurrentThreadRuntime()
  withRuntime(rt.toHandle()):
    let loop = getEventLoop()
    doAssert loop != initial
    let work = later(op)
    doAssert not work.finished
    discard loop.poll()
    doAssert work.finished and work.read == 17
    doAssert not loop.hasWork()
  doAssert not initial.hasWork()
  echo "PASS: A reactor turn binds to the loop that awaits it"

# Test 3: Multiple concurrent CPS procs
block testConcurrent:
  var log: seq[string]

  proc task1(): CpsVoidFuture {.cps.} =
    log.add "t1-start"
    await cpsSleep(30)
    log.add "t1-end"

  proc task2(): CpsVoidFuture {.cps.} =
    log.add "t2-start"
    await cpsSleep(10)
    log.add "t2-end"

  let f1 = task1()
  let f2 = task2()
  let combined = waitAll(f1, f2)
  runCps(combined)
  assert "t1-start" in log
  assert "t2-start" in log
  assert "t1-end" in log
  assert "t2-end" in log
  # t2 should finish before t1 since it has shorter sleep
  let t2EndIdx = log.find("t2-end")
  let t1EndIdx = log.find("t1-end")
  assert t2EndIdx < t1EndIdx, "t2 should finish before t1"
  echo "PASS: Concurrent CPS procs"

# Test 4: Chained awaits with values
block testChainedAwaits:
  proc addOne(x: int): CpsFuture[int] =
    let f = newCpsFuture[int]()
    let loop = getEventLoop()
    loop.registerTimer(5, proc() =
      f.complete(x + 1)
    )
    return f

  proc chainTest(): CpsFuture[int] {.cps.} =
    let a = await addOne(0)
    let b = await addOne(a)
    let c = await addOne(b)
    return c

  let result = runCps(chainTest())
  assert result == 3, "Expected 3, got " & $result
  echo "PASS: Chained awaits with values"

proc testRuntimeOwnsLoop() =
  # The runtime's type-erased field must be able to drop the final reference
  # when this scope ends, with no typed loop reference keeping it alive.
  let rt = newCurrentThreadRuntime()
  withRuntime(rt.toHandle()):
    doAssert getEventLoop().ownerRuntime == rt
    doAssert getEventLoop() == getEventLoop(rt.toHandle())

when defined(posix):
  from std/posix import open, close, O_RDONLY
  proc nextFreeFd(): cint =
    let fd = posix.open("/dev/null", O_RDONLY)
    doAssert fd >= 0
    doAssert posix.close(fd) == 0
    fd
  let firstFree = nextFreeFd()
testRuntimeOwnsLoop()
when defined(posix):
  doAssert nextFreeFd() == firstFree, "temporary runtime leaked its selector"
echo "PASS: current-thread runtime releases its event loop"

when defined(posix):
  import std/nativesockets
  from std/posix import pipe, read, write, close

  proc testReadReplacement(nested, raised, frame: bool) =
    # Both reads are ready on entry. The first callback consumes both bytes
    # and installs a new wait. It must not inherit the previous notification.
    let loop = getEventLoop()
    var ends: array[2, array[2, cint]]
    var first = -1
    var later = 0
    var marker = 'r'
    proc socket(i: int): SocketHandle = SocketHandle(ends[i][0])
    proc arm(fd: SocketHandle, cb: proc() {.closure.}) =
      if frame: loop.armFrameRead(fd, cb)
      else: loop.registerRead(fd, cb)
    proc install(i: int) =
      let fd = socket(i)
      arm(fd, proc() =
        if frame: loop.enterFrameRead(fd)
        doAssert first == -1
        first = i
        for j in 0 .. 1:
          loop.unregister(socket(j))
          var value: char
          doAssert posix.read(ends[j][0], addr value, 1) == 1 and value == 'r'
        if nested: discard loop.poll()
        let next = if raised: i else: 1 - i
        arm(socket(next), proc() =
          if frame: loop.enterFrameRead(socket(next))
          inc later
          loop.unregister(socket(next)))
        if raised: raise newException(ValueError, "earlier callback"))
    for i in 0 .. 1:
      doAssert posix.pipe(ends[i]) == 0
      install(i)
      doAssert posix.write(ends[i][1], addr marker, 1) == 1
    discard loop.poll()
    doAssert first >= 0
    doAssert later == 0, "delivered an old readiness event to a replacement wait"
    discard loop.poll()
    doAssert later == 0
    let dest = if raised: first else: 1 - first
    doAssert posix.write(ends[dest][1], addr marker, 1) == 1
    discard loop.poll()
    doAssert later == 1, "the newer registration must survive the old callback"
    for i in 0 .. 1:
      doAssert posix.close(ends[i][0]) == 0
      doAssert posix.close(ends[i][1]) == 0

  for nested in [false, true]:
    for raised in [false, true]:
      for frame in [false, true]:
        testReadReplacement(nested, raised, frame)
  echo "PASS: replacement waits receive only later readiness"

  proc testReadWatch() =
    # Use two instances of the same closure. Replacing the environment
    # must work even when its function pointer stays the same.
    let loop = newEventLoop()
    var ends: array[2, cint]
    doAssert posix.pipe(ends) == 0
    let fd = SocketHandle(ends[0])
    setBlocking(fd, false)
    var calls: string
    proc reader(tag: char): proc() {.closure.} =
      result = proc() =
        var c: char
        doAssert posix.read(ends[0], addr c, 1) == 1
        loop.disarmReadWatch(fd)
        calls.add tag
        calls.add c

    # A caller may store the public operation by its original proc type.
    type
      Ready = proc() {.closure.}
      ArmWatch = proc(loop: EventLoop, fd: SocketHandle, cb: Ready) {.nimcall.}
      StoredWatch = proc(loop: EventLoop, fd: SocketHandle, cb: Ready) {.closure.}
    let named: ArmWatch = armReadWatch
    let stored: StoredWatch = named
    let first = reader('A')
    let second = reader('B')
    let data = "12345"
    doAssert posix.write(ends[1], unsafeAddr data[0], data.len) == data.len
    for i in 0 .. 3:
      if i == 0: named(loop, fd, first)
      elif i == 1: stored(loop, fd, first)
      elif i == 2: loop.armReadWatch(fd, second)
      else: loop.registerOwnedRead(fd, first)
      doAssert loop.userIoHandleCount() == 1
      for attempt in 0 ..< 8:
        discard loop.poll()
        if calls.len != 2 * i: break
      doAssert calls.len == 2 * (i + 1)
      doAssert loop.userIoHandleCount() == 0
      # More data is still ready, but the operation stopped.
      discard loop.poll()
      doAssert calls.len == 2 * (i + 1)
    doAssert calls == "A1A2B3A4"
    loop.unregister(fd)
    for i in 0 ..< 3: discard loop.poll()
    doAssert calls == "A1A2B3A4"
    doAssert posix.close(ends[0]) == 0 and posix.close(ends[1]) == 0

  testReadWatch()
  echo "PASS: one-shot watches distinguish replacement from synchronous rearm"

  proc testFrameAndOrdinaryRead() =
    # A frame consumes its own notification before entry. A normal
    # replacement still controls its disarm and can install a new frame.
    let loop = newEventLoop()
    var ends: array[2, cint]
    doAssert posix.pipe(ends) == 0
    let fd = SocketHandle(ends[0])
    setBlocking(fd, false)
    var calls: string
    proc receive() =
      var c: char
      doAssert posix.read(ends[0], addr c, 1) == 1
      calls.add(c)
    proc finalRead() =
      loop.enterFrameRead(fd)
      doAssert loop.userIoHandleCount() == 0
      receive()
    proc ordinary() =
      doAssert loop.userIoHandleCount() == 1
      loop.disarmReadWatch(fd)
      receive()
      loop.armFrameRead(fd, finalRead)
    proc repeated() =
      loop.enterFrameRead(fd)
      doAssert loop.userIoHandleCount() == 0
      receive()
      let seen = calls.len
      if seen == 1:
        let now = getMonoTime()
        when defined(linux) or defined(macosx):
          doAssert loop.continueFrameRead(fd, now)
        else:
          loop.rearmFrameRead(fd, repeated, now)
        doAssert loop.userIoHandleCount() == 1
        return
      discard loop.poll()
      doAssert calls.len == seen
      doAssert not loop.continueFrameRead(fd, getMonoTime())
      if seen == 2:
        # Force the selector to acquire a distant slot between dispatch
        # and rearm. F_DUPFD selects a free descriptor.
        when declared(posix.F_DUPFD):
          let other = posix.fcntl(ends[0], posix.F_DUPFD, ends[0] + 128)
          if other >= 0:
            loop.registerRead(SocketHandle(other), proc() = doAssert false)
            loop.unregister(SocketHandle(other))
            doAssert posix.close(other) == 0
        loop.rearmFrameRead(fd, repeated, getMonoTime())
      else:
        loop.armReadWatch(fd, ordinary)
        doAssert not loop.continueFrameRead(fd, getMonoTime())
        raise newException(ValueError, "earlier frame")
    loop.armFrameRead(fd, repeated)
    let data = "123456"
    doAssert posix.write(ends[1], unsafeAddr data[0], data.len) == data.len
    for attempt in 0 ..< 14: discard loop.poll()
    doAssert calls == "12345" and loop.userIoHandleCount() == 0
    doAssert not loop.continueFrameRead(fd, getMonoTime())
    loop.unregister(fd)
    doAssert posix.close(ends[0]) == 0 and posix.close(ends[1]) == 0

  testFrameAndOrdinaryRead()
  echo "PASS: nested read preserves the replacement watch and its disarm mode"

  proc testPausedReaders() =
    # Leave the second byte unread while other descriptors are
    # rearmed. A deferred disarm cannot claim more events for its old
    # callback, disturb a replacement, or change the active handle count.
    let loop = newEventLoop()
    const Count = 32
    var pipes: array[Count, array[2, cint]]
    var paused, resumed: int
    proc register(i: int, first: bool) =
      let fd = SocketHandle(pipes[i][0])
      loop.registerRead(fd, proc() =
        var c: char
        doAssert posix.read(pipes[i][0], addr c, 1) == 1
        if first:
          doAssert c == 'a'
          loop.disarmOwned(fd)
          inc paused
        else:
          doAssert c == 'b'
          loop.unregister(fd)
          inc resumed)
    let pair = "ab"
    for i in 0 ..< Count:
      doAssert posix.pipe(pipes[i]) == 0
      setBlocking(SocketHandle(pipes[i][0]), false)
      register(i, true)
      doAssert posix.write(pipes[i][1], unsafeAddr pair[0], 2) == 2
    for i in 0 ..< Count:
      if paused == Count: break
      discard loop.poll()
    doAssert paused == Count and loop.userIoHandleCount() == 0
    register(1, false)
    register(Count - 1, false)
    doAssert loop.userIoHandleCount() == 2
    for i in 0 ..< 64: discard loop.poll()
    doAssert paused == Count and resumed == 2 and loop.userIoHandleCount() == 0
    for i in countdown(Count - 2, 0):
      if i != 1: register(i, false)
    for i in 0 ..< Count:
      if resumed == Count: break
      discard loop.poll()
    doAssert resumed == Count and loop.userIoHandleCount() == 0
    for p in pipes:
      doAssert posix.close(p[0]) == 0 and posix.close(p[1]) == 0

  testPausedReaders()
  echo "PASS: paused readers keep their unread data until rearmed"

  when defined(linux) or defined(macosx):
    from std/posix import dup, dup2

    proc testRecycledFd(disarm, keepAlias: bool) =
      let loop = newEventLoop()
      var original, replacement: array[2, cint]
      doAssert posix.pipe(original) == 0 and posix.pipe(replacement) == 0
      let fd = SocketHandle(original[0])
      var stale, current: int
      loop.registerRead(fd, proc() = inc stale)
      if disarm: loop.disarm(fd)
      let alias = if keepAlias: posix.dup(original[0]) else: -1.cint
      if keepAlias: doAssert alias >= 0
      # Replace the number without an intervening unregister. On Linux a
      # surviving alias can still generate events for the old description.
      doAssert posix.dup2(replacement[0], original[0]) == original[0]
      doAssert posix.close(replacement[0]) == 0
      loop.registerRead(fd, proc() =
        inc current
        loop.unregister(fd))
      var mark = 'r'
      if keepAlias:
        doAssert posix.write(original[1], addr mark, 1) == 1
        discard loop.poll()
        doAssert current == 0 and stale == 0
        doAssert posix.close(alias) == 0
      doAssert posix.write(replacement[1], addr mark, 1) == 1
      discard loop.poll()
      doAssert stale == 0 and current == 1 and loop.userIoHandleCount() == 0
      doAssert posix.close(original[0]) == 0
      doAssert posix.close(original[1]) == 0
      doAssert posix.close(replacement[1]) == 0

    for disarm in [false, true]:
      for alias in [false, true]:
        testRecycledFd(disarm, alias)
    echo "PASS: recycled descriptors receive only current readiness"

  when defined(linux):
    from std/posix import socketpair, AF_UNIX, SOCK_STREAM, shutdown, SHUT_WR,
      send, recv, errno, EAGAIN, EWOULDBLOCK

    proc testHalfClosedReader() =
      # Reading EOF and writing a response are independent. Keep the
      # send buffer full while the peer stops sending, then make room.
      let loop = newEventLoop()
      var pair: array[2, cint]
      doAssert socketpair(posix.AF_UNIX, posix.SOCK_STREAM, 0, pair) == 0
      let sender = SocketHandle(pair[0])
      let receiver = SocketHandle(pair[1])
      setBlocking(sender, false)
      setBlocking(receiver, false)
      var data: array[8192, byte]
      var filled, notifications: int
      while true:
        let n = posix.send(sender, addr data[0], data.len, 0)
        if n < 0:
          doAssert errno == EAGAIN or errno == EWOULDBLOCK
          break
        doAssert n > 0
        filled += int(n)
      doAssert filled > 0 and posix.shutdown(receiver, SHUT_WR) == 0
      loop.registerWrite(sender, proc() =
        inc notifications
        loop.unregister(sender))
      for i in 0 ..< 8: discard loop.poll()
      doAssert notifications == 0 and loop.userIoHandleCount() == 1
      while filled > 0:
        let n = posix.recv(receiver, addr data[0], data.len, 0)
        doAssert n > 0
        filled -= int(n)
      discard loop.poll()
      doAssert notifications == 1 and loop.userIoHandleCount() == 0
      doAssert posix.close(pair[0]) == 0 and posix.close(pair[1]) == 0

    testHalfClosedReader()
    echo "PASS: half-close does not wake a blocked writer"

proc checkWaitGroups() =
  let ready = completedFuture(7)
  let failed = newCpsFuture[int]()
  failed.fail(newException(ValueError, "input"))
  let stopped = newCpsFuture[int]()
  stopped.cancel()
  let empty: CpsFuture[int] = nil
  let settled = [empty, ready, failed, stopped]
  doAssert waitAll(settled).finished
  doAssert waitAllOrTimeout(settled, 60_000).finished

  let owner = newCpsFuture[int]()
  var group = @[empty, ready, owner, stopped]
  let one = waitAll(group)
  let quit = newCpsVoidFuture()
  let guard = waitAllOrSignal(group, 60_000, quit)
  group.add(owner)
  let another = newCpsFuture[int]()
  group.add(another)
  let all = waitAll(group)
  group.setLen(0)
  doAssert not one.finished and not all.finished and not guard.finished
  owner.fail(newException(ValueError, "expected"))
  doAssert one.finished and not one.hasError
  doAssert guard.finished and not guard.hasError and not quit.finished
  doAssert not all.finished
  another.cancel()
  doAssert all.finished and not all.hasError

  let voidInput = newCpsVoidFuture()
  let late = waitAll([voidInput])
  late.cancel()
  doAssert not voidInput.finished
  voidInput.complete()
  doAssert late.isCancelled
  doAssert waitAll([voidInput, voidInput]).finished

block testWaitGroups:
  let prev = localFutureDefaultEnabled()
  defer: setLocalFutureDefault(prev)
  for local in [false, true]:
    setLocalFutureDefault(local)
    checkWaitGroups()
  echo "PASS: Wait groups preserve completion, error and cancellation semantics"

block testCompletedBlockOn:
  # Entering a different runtime must not require a selector for a
  # terminal result. The first pending operation must still drive it.
  for local in [false, true]:
    let caller = newCurrentThreadRuntime()
    let target = newCurrentThreadRuntime()
    let handle = target.toHandle
    withRuntime(caller.toHandle):
      let previous = localFutureDefaultEnabled()
      setLocalFutureDefault(local)
      defer: setLocalFutureDefault(previous)
      let done = completedFuture(81)
      doAssert handle.blockOn(done) == 81 and done.futureRuntime().runtime == target
      handle.blockOn(completedVoidFuture())
      let failed = newCpsFuture[int]()
      let error = newException(IOError, "target failed")
      failed.fail(error)
      try:
        discard handle.blockOn(failed)
        doAssert false
      except IOError as failure:
        doAssert failure == error
      let cancelled = newCpsVoidFuture()
      cancelled.cancel()
      handle.blockOn(cancelled)
      doAssert cancelled.isCancelled
      doAssert currentRuntimePointer() == cast[pointer](caller)
      doAssert target.eventLoopPtr == nil
      let pending = newCpsFuture[int]()
      getEventLoop(handle).scheduleCallback(proc() =
        doAssert currentRuntimePointer() == cast[pointer](target)
        pending.complete(42))
      doAssert handle.blockOn(pending) == 42
      doAssert currentRuntimePointer() == cast[pointer](caller)

echo "All event loop tests passed!"

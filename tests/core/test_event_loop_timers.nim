## Event loop timer/ready-queue hardening tests.

import cps/eventloop

when defined(posix):
  from std/posix import pipe, write, close

  when defined(nimAllocStats):
    block testLocalUnregister:
      let loop = getEventLoop()
      var fds: array[2, cint]
      doAssert pipe(fds) == 0
      proc onReady() = discard
      loop.registerRead(fds[0].int, onReady)
      let before = getAllocStats()
      loop.unregister(fds[0].int)
      let cost = getAllocStats() - before
      discard close(fds[0])
      discard close(fds[1])
      doAssert cost == default(AllocStats), "local unregister allocated " & $cost
      echo "PASS: Removing a local registration skips cross-thread setup"

  block testReadyAfterIo:
    let loop = getEventLoop()
    var fds: array[2, cint]
    doAssert pipe(fds) == 0
    var steps: seq[int]
    loop.resetStats()
    loop.registerRead(fds[0].int, proc() =
      loop.unregister(fds[0].int)
      steps.add(1)
      loop.scheduleCallback(proc() =
        steps.add(3)
        loop.scheduleCallback(proc() = steps.add(4)))
      steps.add(2))
    var message = 'x'
    doAssert write(fds[1], addr message, 1) == 1
    loop.tick()
    doAssert steps == @[1, 2, 3]
    doAssert loop.getStats().totalCallbacksRun == 1
    doAssert loop.getStats().totalIoEvents == 1
    discard loop.poll()
    doAssert steps == @[1, 2, 3, 4]
    doAssert loop.getStats().totalCallbacksRun == 2
    discard close(fds[0])
    discard close(fds[1])
    echo "PASS: callbacks queued by I/O run after the batch without another tick"


block testScheduleCallbackReadyQueue:
  let loop = getEventLoop()
  var ran = false

  loop.scheduleCallback(proc() =
    ran = true
  )

  loop.tick()
  assert ran, "scheduleCallback should enqueue and execute through ready queue"
  echo "PASS: scheduleCallback executes via ready queue"

when defined(nimAllocStats):
  block testLocalReadyAllocations:
    let loop = getEventLoop()
    var ran = 0
    proc record() = inc ran
    loop.scheduleCallback(record)
    discard loop.poll()
    let before = getAllocStats()
    for _ in 1 .. 128:
      loop.scheduleCallback(record)
      discard loop.poll()
    let cost = getAllocStats() - before
    doAssert ran == 129
    doAssert cost == default(AllocStats), "local callbacks allocated " & $cost
    echo "PASS: Local callbacks reuse the existing queue without posting"

block testReadyCallbackExceptionDoesNotStopLoop:
  let loop = getEventLoop()
  loop.resetStats()
  var afterThrow = false

  loop.scheduleCallback(proc() =
    raise newException(ValueError, "ready callback failure")
  )
  loop.scheduleCallback(proc() =
    afterThrow = true
  )

  loop.tick()

  let stats = loop.getStats()
  assert afterThrow, "Ready callback after a throwing callback should still run"
  assert stats.callbackErrors >= 1, "Expected ready callback error to be counted"
  echo "PASS: Ready callback exception is isolated"

block testTimerCallbackExceptionDoesNotStopLoop:
  let loop = getEventLoop()
  loop.resetStats()
  var afterThrow = false

  discard loop.registerTimer(0, proc() =
    raise newException(ValueError, "timer callback failure")
  )
  discard loop.registerTimer(0, proc() =
    afterThrow = true
  )

  loop.tick()

  let stats = loop.getStats()
  assert afterThrow, "Timer callback after a throwing callback should still run"
  assert stats.callbackErrors >= 1, "Expected timer callback error to be counted"
  echo "PASS: Timer callback exception is isolated"

when not compileOption("panics"):
  import cps/transform
  from std/strutils import contains

  block testResumedAssertion:
    # A defect cannot be delivered by a failed future. Swallowing it in the
    # reactor strands the caller until an unrelated timeout fires.
    proc session(gate: CpsVoidFuture): CpsVoidFuture {.cps.} =
      try:
        await gate
        doAssert not gate.finished, "assertion after suspension"
      finally:
        await completedVoidFuture()

    let loop = getEventLoop()
    for timer in [false, true]:
      let gate = newCpsVoidFuture()
      let task = session(gate)
      doAssert not task.finished
      if timer:
        loop.registerTimer(0, proc() = gate.complete())
      else:
        loop.scheduleCallback(proc() = gate.complete())
      var raised = false
      try:
        discard loop.poll()
      except AssertionDefect as e:
        raised = e.msg.contains("assertion after suspension")
      doAssert raised, "Resumed assertion did not reach the event loop caller"
    echo "PASS: Ready and timer callbacks propagate CPS assertion defects"

  when defined(posix):
    block testIoCallbackDefect:
      let loop = getEventLoop()
      var fds: array[2, cint]
      doAssert pipe(fds) == 0
      var raised = false
      try:
        loop.registerRead(fds[0].int, proc() =
          raise newException(AssertionDefect, "I/O callback defect"))
        var message = 'x'
        doAssert write(fds[1], addr message, 1) == 1
        discard loop.poll()
      except AssertionDefect as e:
        raised = e.msg == "I/O callback defect"
      finally:
        loop.unregister(fds[0].int)
        discard close(fds[0])
        discard close(fds[1])
      doAssert raised, "I/O assertion did not reach the event loop caller"
      echo "PASS: I/O callbacks propagate assertion defects"

block testFutureCallbackExceptionDoesNotEscapeCompletion:
  let fut = newCpsVoidFuture()
  var afterThrow = false
  var completeReturned = false

  fut.addCallback(proc() =
    raise newException(ValueError, "future callback failure")
  )
  fut.addCallback(proc() =
    afterThrow = true
  )

  try:
    fut.complete()
    completeReturned = true
  except CatchableError:
    completeReturned = false

  assert completeReturned, "Future completion should not rethrow callback errors"
  assert afterThrow, "Future callback after a throwing callback should still run"
  echo "PASS: Future callback exception is isolated"

block testFailedFutureStillRaisesOnRead:
  let fut = newCpsVoidFuture()
  var raised = false

  fut.fail(newException(ValueError, "future failure"))

  runCps(fut)
  try:
    fut.read()
  except ValueError:
    raised = true

  assert raised, "Failed futures should still raise when read"
  echo "PASS: Failed future semantics preserved"

block testManyTimersFireAndDrain:
  let loop = getEventLoop()
  var fired = 0
  const N = 512

  for _ in 0 ..< N:
    discard loop.registerTimer(0, proc() =
      inc fired
    )

  var spins = 0
  while fired < N and spins < 32:
    loop.tick()
    inc spins

  assert fired == N, "Expected all timers to fire (" & $N & "), got " & $fired
  assert not loop.hasWork(), "Timer queue should be drained after all timers fire"
  echo "PASS: Many timers fire and drain without retained metadata"

block testCancelledTimerDoesNotRetainWork:
  let loop = getEventLoop()
  var fired = false

  let h = loop.registerTimer(60000, proc() =
    fired = true
  )
  cancel(h)

  loop.tick()

  assert not fired, "Cancelled timer callback must not run"
  assert not loop.hasWork(), "Cancelled timer must not keep event loop work alive"
  echo "PASS: Cancelled timer does not retain active work"

block testTimerBurstAndRecovery:
  let rt = newCurrentThreadRuntime()
  withRuntime(rt.toHandle()):
    let loop = getEventLoop()
    var fired = 0
    var unexpected = 0
    var handles: seq[TimerHandle]
    for i in 0 ..< 8192:
      handles.add loop.registerTimer(20000 + ((i * 13) mod 37), proc() = inc unexpected)
    for i in countdown(handles.high, 0):
      handles[i].cancel()
    discard loop.poll()
    doAssert loop.pendingTimerCount() == 0
    let root = loop.registerTimer(60_000, proc() = inc unexpected)
    for i in 1 .. 1536:
      let cancelled = loop.registerTimer(120_000 + i, proc() = inc unexpected)
      cancelled.cancel()
    # The previous large heap cannot postpone compaction after the burst.
    doAssert loop.pendingTimerCount() < 512
    discard loop.poll()
    doAssert loop.pendingTimerCount() == 1
    for i in 1 .. 1500:
      if i mod 11 == 0:
        loop.registerTimer(0, proc() = inc fired)
      else:
        let handle = loop.registerTimer(75_000 + (i mod 17), proc() = inc unexpected)
        handle.cancel()
    discard loop.poll()
    doAssert fired == 1500 div 11 and unexpected == 0
    root.cancel()
    discard loop.poll()
    doAssert loop.pendingTimerCount() == 0 and not loop.hasWork()
  echo "PASS: timer compaction follows the current load after a burst"

block testCancelledPrefixWithMixedDeadlines:
  let rt = newCurrentThreadRuntime()
  withRuntime(rt.toHandle()):
    let loop = getEventLoop()
    var fired, expected: seq[int]
    var unexpected = 0
    const count = 512
    proc schedule(i: int): TimerHandle =
      # All deadlines are already due. Space them apart so the expected
      # order is independent of clock resolution and registration order.
      loop.registerTimer((i - count) * 1000, proc() = fired.add(i))
    var timers: array[count, TimerHandle]
    for index in 0 ..< count:
      let i = (index * 37) mod count
      timers[i] = schedule(i)
    for i, handle in timers:
      if i < count div 2 or i mod 5 == 0:
        handle.cancel()
      else:
        expected.add(i)
    let later = loop.registerTimer(60_000, proc() = inc unexpected)
    discard loop.poll()
    doAssert fired == expected and unexpected == 0
    doAssert loop.pendingTimerCount() == 1
    later.cancel()
    discard loop.poll()
    doAssert not loop.hasWork()
  echo "PASS: Cancelling early timers preserves the remaining deadline order"

block testCancelledTimersBehindLiveRootStayBounded:
  let loop = getEventLoop()
  let live = loop.registerTimer(60000, proc() = discard)

  # A live, earlier deadline prevents root-only pruning from reaching these
  # cancelled entries. The heap must compact them before their deadlines.
  for _ in 0 ..< 4096:
    let cancelled = loop.registerTimer(120000, proc() = discard)
    cancelled.cancel()

  assert loop.pendingTimerCount() < 512,
    "Cancelled timer entries behind a live root must remain bounded"
  live.cancel()
  discard loop.poll()
  assert loop.pendingTimerCount() == 0,
    "Cancelling the remaining live root should drain the timer heap"
  echo "PASS: Cancelled timers behind a live root stay bounded"


proc testSignalWaitCleanup(local: bool) =
  let previous = localFutureDefaultEnabled()
  setLocalFutureDefault(local)
  defer: setLocalFutureDefault(previous)

  let loop = getEventLoop()
  let stop = newCpsVoidFuture()
  var notified = 0
  stop.addCallback(proc() = inc notified)
  when defined(cpsRuntimeStats):
    let before = getRuntimeStats()
  for batch in 1 .. 4:
    var sleepers: seq[CpsVoidFuture]
    for i in 1 .. 64:
      sleepers.add sleepOrSignal(1, stop)
    for sleeper in sleepers:
      runCps(sleeper)
      sleeper.read()
    let input = newCpsVoidFuture()
    let gate = waitAllOrSignal([input], 60_000, stop)
    input.complete()
    gate.read()

  # Losing and cancelled waits must release their registrations before
  # shutdown, while leaving any other listeners and inputs untouched.
  let cancelled = sleepOrSignal(60_000, stop)
  cancelled.cancel()
  let pending = newCpsVoidFuture()
  let gate = waitAllOrSignal([pending], 60_000, stop)
  gate.cancel()
  doAssert cancelled.isCancelled and gate.isCancelled and not pending.finished
  pending.complete()
  discard loop.poll()
  doAssert loop.pendingTimerCount() == 0 and not loop.hasWork()
  doAssert not stop.finished and notified == 0
  when defined(cpsRuntimeStats):
    let stats = getRuntimeStats()
    doAssert stats.callbackNodesAllocated - before.callbackNodesAllocated <=
      stats.callbackNodesFreed - before.callbackNodesFreed + 1

  # Two waits share the callback code, but only the older one cancels.
  let older = sleepOrSignal(60_000, stop)
  let active = sleepOrSignal(60_000, stop)
  older.cancel()
  stop.complete()
  doAssert older.isCancelled and active.finished
  active.read()
  doAssert notified == 1
  discard loop.poll()
  doAssert not loop.hasWork()
  when defined(cpsRuntimeStats):
    let final = getRuntimeStats()
    doAssert final.callbackNodesAllocated - before.callbackNodesAllocated ==
      final.callbackNodesFreed - before.callbackNodesFreed

testSignalWaitCleanup(false)
testSignalWaitCleanup(true)
echo "PASS: Expired and cancelled waits leave only live stop listeners"

from std/monotimes import getMonoTime

block testTimerReplacement:
  let loop = getEventLoop()
  var handle: TimerHandle
  var callbacks = 0

  proc tick() = inc callbacks
  proc rearm() =
    inc callbacks
    loop.replaceTimerAt(handle, getMonoTime(), tick)

  loop.replaceTimerAt(handle, getMonoTime(), tick)
  let queued = handle
  loop.replaceTimerAt(handle, getMonoTime(), rearm)
  doAssert queued.isCancelled and not handle.isCancelled
  queued.cancel()
  for i in 0 ..< 3: discard loop.poll()
  doAssert callbacks == 2

  # A previous handle can outlive removal from the heap. Neither an old
  # alias nor a cancellation from the previous callback owns the new wait.
  let previous = handle
  loop.replaceTimerAt(handle, getMonoTime(), tick)
  previous.cancel()
  doAssert previous.isCancelled and not handle.isCancelled
  discard loop.poll()
  doAssert callbacks == 3
  loop.replaceTimerAt(handle, getMonoTime(), tick)
  handle.cancel()
  discard loop.poll()
  doAssert callbacks == 3
  echo "PASS: replacing a timer leaves old handles cancelled"

echo "All event loop timer tests passed!"

block testNestedReadyDrain:
  let loop = getEventLoop()
  var order: seq[int]
  loop.scheduleCallback(proc() =
    order.add(1)
    let done = newCpsVoidFuture()
    loop.scheduleCallback(proc() =
      order.add(3)
      done.complete())
    runCps(done)
    order.add(4))
  loop.scheduleCallback(proc() = order.add(2))
  loop.tick()
  doAssert order == @[1, 2, 3, 4]
  doAssert not loop.hasWork()
  echo "PASS: nested runCps drains pending callbacks exactly once in order"

block testShortTimersYield:
  let loop = getEventLoop()
  loop.resetStats()
  for i in 1 .. 8:
    runCps(cpsSleep(1))
  # A tick can wake early, so allow considerable slack, but never thousands
  # of empty polls for the last fraction of each millisecond.
  doAssert loop.getStats().tickCount < 128
  echo "PASS: short timers wait without spinning"

when defined(linux):
  from std/nativesockets import SocketHandle

  block testRearmAfterBatch:
    # Rearm part of a batch in a different order. Explicitly unregister
    # another part, then let the next blocking wait remove the rest.
    let loop = getEventLoop()
    var pipes: array[96, array[2, cint]]
    var called = 0
    proc signal() = inc called
    for p in mitems(pipes):
      doAssert pipe(p) == 0
      loop.registerRead(p[0].int, signal)
      loop.disarmOwned(SocketHandle(p[0]))
      loop.disarmOwned(SocketHandle(p[0]))
    var x = 'x'
    for i in 0 ..< pipes.len:
      let j = (17 * i) mod pipes.len
      let fd = pipes[j][0]
      if j mod 3 == 0:
        loop.registerRead(fd.int, signal)
        doAssert write(pipes[j][1], addr x, 1) == 1
      elif j mod 3 == 1:
        loop.unregister(fd.int)
    loop.tick()
    doAssert loop.userIoHandleCount == 32
    doAssert called == 32
    for p in pipes:
      loop.unregister(p[0].int)
      discard close(p[0])
      discard close(p[1])
    doAssert loop.userIoHandleCount == 0
    echo "PASS: Deferred disarms respect rearm, explicit removal and flush"

proc testPendingSignalWaits(local: bool) =
  let previous = localFutureDefaultEnabled()
  setLocalFutureDefault(local)
  defer: setLocalFutureDefault(previous)

  when defined(cpsRuntimeStats):
    let before = getRuntimeStats()
  let signal = newCpsVoidFuture()
  var order: seq[int]
  proc mark(i: int): proc() {.closure.} =
    result = proc() = order.add(i)

  var pending: array[64, CpsVoidFuture]
  for i in 0 ..< pending.len:
    pending[i] = sleepOrSignal(60_000, signal)
  let duplicate = mark(0)
  signal.addCallback(duplicate)
  let first = sleepOrSignal(60_000, signal)
  first.addCallback(mark(1))
  signal.addCallback(duplicate)

  # Withdraw in registration order. Insert more waiters between removals.
  for i, wait in pending:
    if i mod 4 == 2:
      let input = newCpsFuture[int]()
      let gate = waitAllOrSignal([input], 60_000, signal)
      input.complete(i)
      gate.read()
    wait.cancel()
    doAssert wait.isCancelled
  signal.detachSignalCallback(duplicate)
  doAssert not first.finished and not signal.finished and order.len == 0

  # Once completion claims the stack, cancellation may win inside another
  # callback. The first wait must still notify its observer exactly once.
  let last = sleepOrSignal(60_000, signal)
  last.addCallback(proc() =
    order.add(2)
    first.cancel())
  signal.complete()
  last.read()
  doAssert first.isCancelled and order == @[2, 1, 0]
  discard getEventLoop().poll()
  doAssert getEventLoop().pendingTimerCount() == 0
  when defined(cpsRuntimeStats):
    let after = getRuntimeStats()
    doAssert after.callbackNodesAllocated - before.callbackNodesAllocated ==
      after.callbackNodesFreed - before.callbackNodesFreed

testPendingSignalWaits(false)
testPendingSignalWaits(true)
echo "PASS: Pending signal withdrawals preserve order and nested cancellation"

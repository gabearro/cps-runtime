## Tests for CPS runtime core

import cps/runtime

block testCompletedSignalOwner:
  # Synchronous I/O can finish on a thread that subsequently runs
  # another reactor. The next result must obey its own caller's policy.
  proc bindOne(owner: CpsRuntime) =
    withRuntime(owner.toHandle):
      let first = cachedCompletedVoidFuture()
      first.pinFutureRuntime()
      doAssert first.isRuntimePinned() and first.futureRuntime().runtime == owner

  proc verify(owner: CpsRuntime, local: bool) =
    setLocalFutureDefault(local)
    withRuntime(owner.toHandle):
      let held = cachedCompletedVoidFuture()
      doAssert held.finished and not held.hasError and not held.isRuntimePinned()
      let control = completedVoidFuture()
      doAssert held.isLocalFast() == control.isLocalFast()
      doAssert held.futureRuntime().runtime == control.futureRuntime().runtime
      held.pinFutureRuntime()
      var invoked = 0
      held.addCallback(proc() =
        let nested = cachedCompletedVoidFuture()
        doAssert nested != held and nested.finished and not nested.isRuntimePinned()
        inc invoked)
      doAssert invoked == 1 and held.isRuntimePinned()
      let other = cachedCompletedVoidFuture()
      doAssert other != held and not other.isRuntimePinned()
      doAssert held.futureRuntime().runtime == owner
      var simultaneous: array[12, CpsVoidFuture]
      for i in 0 ..< simultaneous.len:
        let next = cachedCompletedVoidFuture()
        doAssert next != held and next != other and not next.isRuntimePinned()
        for j in 0 ..< i:
          doAssert simultaneous[j] != next and simultaneous[j].isRuntimePinned()
        next.pinFutureRuntime()
        simultaneous[i] = next

  let initial = localFutureDefaultEnabled()
  for local in [false, true, false]:
    setLocalFutureDefault(not local)
    bindOne(newCurrentThreadRuntime())
    verify(newCurrentThreadRuntime(), local)
  setLocalFutureDefault(initial)
  echo "PASS: cached completions respect runtime changes and retained results"

# Test basic continuation lifecycle
block testContinuationLifecycle:
  var stepCount = 0

  proc step2(c: sink Continuation): Continuation {.nimcall.} =
    inc stepCount
    return halt(c)

  proc step1(c: sink Continuation): Continuation {.nimcall.} =
    inc stepCount
    c.fn = step2
    return c

  var cont = Continuation()
  cont.fn = step1
  cont.state = csRunning

  discard run(cont)
  assert stepCount == 2, "Expected 2 steps, got " & $stepCount
  echo "PASS: Continuation lifecycle"

# Test future completion
block testFutureCompletion:
  var fut = newCpsFuture[int]()
  assert not fut.finished
  fut.complete(42)
  assert fut.finished
  assert fut.read() == 42
  echo "PASS: Future completion"

# Test future callbacks
block testFutureCallbacks:
  var callbackFired = false
  var fut = newCpsFuture[string]()
  fut.addCallback(proc() =
    callbackFired = true
  )
  assert not callbackFired
  fut.complete("hello")
  assert callbackFired
  echo "PASS: Future callbacks"

# Test void future
block testVoidFuture:
  var fut = newCpsVoidFuture()
  var done = false
  fut.addCallback(proc() =
    done = true
  )
  fut.complete()
  assert done
  echo "PASS: Void future"

# Test future error propagation
block testFutureError:
  var fut = newCpsFuture[int]()
  var gotError = false
  fut.addCallback(proc() =
    gotError = true
  )
  fut.fail(newException(IOError, "test error"))
  assert gotError
  assert fut.finished
  var caught = false
  try:
    discard fut.read()
  except IOError:
    caught = true
  assert caught
  echo "PASS: Future error propagation"

# Test trampoline
block testTrampoline:
  var counter = 0

  proc stepC(c: sink Continuation): Continuation {.nimcall.} =
    inc counter
    return halt(c)

  proc stepB(c: sink Continuation): Continuation {.nimcall.} =
    inc counter
    c.fn = stepC
    return c

  proc stepA(c: sink Continuation): Continuation {.nimcall.} =
    inc counter
    c.fn = stepB
    return c

  var cont = Continuation()
  cont.fn = stepA
  cont.state = csRunning

  var t = initTrampoline(cont)
  var bounces = 0
  while t.bounce():
    inc bounces
  # stepA -> stepB -> stepC -> halt
  # bounces: stepA runs (returns stepB), stepB runs (returns stepC), stepC runs (returns halted)
  assert counter == 3, "Expected 3 steps, got " & $counter
  echo "PASS: Trampoline"

when defined(nimAllocStats):
  block testLocalCompletionAllocations:
    # Completing on the owning thread needs no cross-worker fallback closure.
    let ready = newLocalCpsVoidFuture()
    let number = newLocalCpsFuture[int]()
    let before = getAllocStats()
    ready.complete()
    number.complete(42)
    let cost = getAllocStats() - before
    doAssert ready.finished and number.read() == 42
    doAssert cost == default(AllocStats), "local completions allocated " & $cost
    echo "PASS: Completing local futures on their owner allocates nothing"

block testDropLastReferenceOnCompletion:
  type Holder = ref object
    pending: CpsVoidFuture
  let holder = Holder(pending: newLocalCpsVoidFuture())
  var ran = false
  holder.pending.addCallback(proc() = ran = true)
  holder.pending.addCallback(proc() = holder.pending = nil)
  holder.pending.complete()
  doAssert holder.pending == nil and ran
  echo "PASS: Callback delivery retains the completing future"

block testTwoLocalCallbacks:
  for promote in [false, true]:
    for outcome in 0 .. 2:
      let pending = newLocalCpsFuture[int]()
      var order = ""
      pending.addCallback(proc() = order.add 'a')
      pending.addCallback(proc() =
        order.add 'b'
        pending.ensureShared()
        pending.addCallback(proc() = order.add 'c'))
      if promote: pending.ensureShared()
      case outcome
      of 0: pending.complete(41)
      of 1: pending.cancel()
      else: pending.fail(newException(IOError, "interrupted"))
      doAssert order == "bca", order

  when defined(nimAllocStats) and not defined(cpsSharedFuturesOnly):
    var calls = 0
    proc record() = inc calls
    let item = newLocalCpsVoidFuture()
    let before = getAllocStats()
    item.addCallback(record)
    item.addCallback(record)
    let added = getAllocStats() - before
    item.complete()
    doAssert calls == 2 and added == default(AllocStats)
  echo "PASS: two listeners share inline storage and preserve callback order"

block testFailureCallbacks:
  for promoted in [false, true]:
    for outcome in 0 .. 2:
      let pending = newLocalCpsVoidFuture()
      pending.pinFutureRuntime()
      var calls = ""
      pending.addFailureCallback(proc() = calls.add "a")
      pending.addCallback(proc() = calls.add "b")
      pending.addFailureCallback(proc() = calls.add "c")
      if promoted: pending.ensureShared()
      case outcome
      of 0: pending.complete()
      of 1: pending.cancel()
      else: pending.fail(newException(IOError, "failed"))
      pending.addFailureCallback(proc() = calls.add "d")
      pending.cancel()
      if outcome == 0:
        doAssert calls == "b"
      else:
        doAssert calls == "cbad", calls
  echo "PASS: Failure callbacks preserve ordering, promotion and cancellation"

block testTypedFailureCallbacks:
  for promoted in [false, true]:
    for outcome in 0 .. 2:
      let pending = newLocalCpsFuture[string]()
      pending.pinFutureRuntime()
      var calls = ""
      pending.addFailureCallback(proc() = calls.add "a")
      pending.addCallback(proc() = calls.add "b")
      if promoted: pending.ensureShared()
      case outcome
      of 0: pending.complete("ready")
      of 1: pending.cancel()
      else: pending.fail(newException(IOError, "failed"))
      pending.addFailureCallback(proc() = calls.add "c")
      if outcome == 0:
        doAssert pending.read() == "ready" and calls == "b"
      else:
        doAssert calls == "bac", calls
  echo "PASS: Typed failure callbacks preserve ordering with promotion"

block testPromoteWhileDelivering:
  let signal = newLocalCpsVoidFuture()
  signal.pinFutureRuntime()
  let value = newLocalCpsFuture[int]()
  var order = ""
  signal.addFailureCallback(proc() = order.add 'a')
  signal.addCallback(proc() = order.add 'b')
  signal.addCallback(proc() = order.add 'c')
  signal.addCallback(proc() =
    order.add 'd'
    signal.ensureShared())
  signal.cancel()
  doAssert order == "dcba"
  value.addCallback(proc() = order.add '1')
  value.addCallback(proc() = order.add '2')
  value.addCallback(proc() =
    order.add '3'
    value.ensureShared())
  value.complete(42)
  doAssert value.read() == 42 and order == "dcba321"
  echo "PASS: Promotion during callback delivery preserves remaining callbacks"


block testReadBorrowed:
  # Borrowed observers see the same storage. A normal read still creates
  # an independent result that callers can modify without affecting peers.
  for shared in [false, true]:
    let f = newLocalCpsFuture[seq[string]]()
    if shared: f.ensureShared()
    f.complete(@["item-" & $shared, "second"])
    let original {.cursor.} = f.readBorrowed()
    let same {.cursor.} = f.readBorrowed()
    doAssert (unsafeAddr original[0]) == (unsafeAddr same[0])
    var copy = f.read()
    copy[0][0] = 'X'
    doAssert original[0][0] == 'i' and same[0] == f.read()[0]
    when defined(nimAllocStats):
      let before = getAllocStats()
      for i in 0 ..< 100:
        doAssert f.readBorrowed()[i mod 2].len > 0
      doAssert getAllocStats() - before == default(AllocStats)
    let failed = newLocalCpsFuture[string]()
    let cancelled = newLocalCpsFuture[seq[int]]()
    if shared:
      failed.ensureShared()
      cancelled.ensureShared()
    let error = newException(ValueError, "test failure")
    failed.fail(error)
    cancelled.cancel()
    try:
      discard failed.readBorrowed()
      doAssert false
    except ValueError as got:
      doAssert got == error
    try:
      discard cancelled.readBorrowed()
      doAssert false
    except CatchableError as got:
      doAssert got == cancelled.getError()
  echo "PASS: borrowed future results preserve storage and terminal errors"

block testForwardedValue:
  proc payload(): seq[string] =
    var text = "worker"
    text.add "-response"
    @[text, text & "-copy"]
  for sharedSource in [false, true]:
    for sharedDest in [false, true]:
      var saved = newLocalCpsFuture[seq[string]]()
      if sharedDest: saved.ensureShared()
      var calls = 0
      saved.addCallback(proc() =
        inc calls
        doAssert saved.readBorrowed() == payload())
      block:
        let original = newLocalCpsFuture[seq[string]]()
        if sharedSource: original.ensureShared()
        original.complete(payload())
        saved.completeFrom(original)
        saved.complete(@["ignored"])
        saved.completeFrom(completedFuture(@["also ignored"]))
        doAssert calls == 1
        let a {.cursor.} = original.readBorrowed()
        let b {.cursor.} = saved.readBorrowed()
        if saved.isLocalFast and original.isLocalFast:
          doAssert (unsafeAddr a[0]) == (unsafeAddr b[0])
        var mutable = saved.read()
        mutable[0][0] = 'X'
        doAssert a == payload() and b == a
      saved.ensureShared()
      doAssert saved.readBorrowed() == payload()
  var chain = newLocalCpsFuture[seq[string]]()
  chain.complete(payload())
  let borrowed = unsafeAddr chain.readBorrowed()[0]
  for i in 0 ..< 8192:
    let next = newLocalCpsFuture[seq[string]]()
    next.completeFrom(chain)
    chain = next
  if chain.isLocalFast:
    doAssert (unsafeAddr chain.readBorrowed()[0]) == borrowed
  doAssert chain.readBorrowed() == payload()
  let target = newCpsFuture[int]()
  let pending = newCpsFuture[int]()
  try:
    target.completeFrom(pending)
    doAssert false
  except ValueError:
    doAssert not target.finished
  pending.complete(42)
  target.completeFrom(pending)
  doAssert target.read() == 42
  for cancelled in [false, true]:
    let source = newCpsFuture[string]()
    let dest = newCpsFuture[string]()
    let error = newException(ValueError, "original")
    if cancelled: source.cancel()
    else: source.fail(error)
    dest.completeFrom(source)
    doAssert dest.hasError() and dest.isCancelled == cancelled
    if not cancelled: doAssert dest.getError() == error
    let abandoned = newCpsFuture[string]()
    abandoned.cancel()
    abandoned.completeFrom(completedFuture("late"))
    doAssert abandoned.isCancelled
  echo "PASS: forwarding retains the first completed value and preserves cancellation"

block testOwnedCompletion:
  type
    Names = array[3, string]
    Pair = tuple[first, second: string]

  # The compiler can pass a large constant by address. Keep the public
  # procedure type usable and never move out of the constant's storage.
  let publish: proc(f: CpsFuture[Pair], value: sink Pair) {.nimcall.} =
    completeTransferred[Pair]
  let previous = localFutureDefaultEnabled()
  for local in [true, false]:
    setLocalFutureDefault(local)
    let ready = completedFutureOwned(("hello", "world"))
    doAssert ready.read() == ("hello", "world")
    var names: Names = ["violet", "green", "gold"]
    let copied = completedFuture(names)
    let owned = newCpsFuture[Names]()
    owned.completeOwned(names)
    names[0][0] = 'V'
    doAssert copied.read()[0] == "violet"
    doAssert owned.read()[0] == "violet"
    owned.completeOwned(["red", "red", "red"])
    doAssert owned.read() == copied.read()
    let reserved = newCpsFuture[Names]()
    doAssert reserved.tryClaimHandoff()
    # Claiming a handoff excludes cancellation but does not publish a result.
    var delivered = 0
    reserved.addCallback(proc() = inc delivered)
    reserved.cancel()
    doAssert not reserved.finished and not reserved.isCancelled and delivered == 0
    reserved.completeHandoff(["violet", "green", "gold"])
    doAssert reserved.finished and delivered == 1 and reserved.read() == copied.read()
    let stopped = newCpsFuture[Names]()
    stopped.cancel()
    stopped.completeOwned(["red", "red", "red"])
    doAssert stopped.finished and stopped.isCancelled
    let shared = newCpsFuture[Pair]()
    shared.ensureShared()
    publish(shared, ("one", "two"))
    publish(shared, ("later", "ignored"))
    doAssert shared.read() == ("one", "two")
  setLocalFutureDefault(previous)
  echo "PASS: owned completions preserve constants, aliases and the first result"

block testFailureCallbackTargets:
  let a = newCurrentThreadRuntime()
  let b = newCurrentThreadRuntime()

  proc run(a, b: CpsRuntime, share, fail: bool) =
    var trace: string
    withRuntime(a.toHandle):
      let pending = newLocalCpsFuture[int]()
      pending.addFailureCallback(proc() =
        doAssert currentRuntimePointer() == cast[pointer](a)
        trace.add 'f')
      pending.addCallbackOn(b.toHandle, proc() =
        doAssert currentRuntimePointer() == cast[pointer](b)
        trace.add 'b')
      pending.addCallback(proc() =
        doAssert currentRuntimePointer() == cast[pointer](a)
        trace.add 'a')
      if share: pending.ensureShared()
      withRuntime(b.toHandle):
        if fail: pending.cancel()
        else: pending.complete(42)
      doAssert trace == (if fail: "abf" else: "ab")
      doAssert currentRuntimePointer() == cast[pointer](a)

  for share in [true, false]:
    for fail in [true, false]: run(a, b, share, fail)
  echo "PASS: a failure callback keeps its original target across promotion"

block testCurrentThreadCallbackDelivery:
  type Job = proc() {.closure.}
  proc exercise(promote, raisesError: bool) =
    let owner = newCurrentThreadRuntime()
    var jobs: seq[Job]
    var invoked: int
    proc enqueue(job: sink Job) {.gcsafe.} =
      {.cast(gcsafe).}: jobs.add move(job)
    proc listener() =
      inc invoked
      if invoked == 1: jobs[0]()  # Reenter before this delivery returns.
      if raisesError: raise newException(ValueError, "listener")

    withRuntime(owner.toHandle):
      let response = newLocalCpsFuture[int]()
      let write = newLocalCpsVoidFuture()
      response.addCallback(listener)
      write.addCallback(listener)
      if promote:
        response.ensureShared()
        write.ensureShared()
      # Install the queue after registration, remove it before delivery.
      owner.callbackDispatcher = enqueue
      response.complete(1)
      write.cancel()
      owner.callbackDispatcher = nil
      doAssert jobs.len == 2 and invoked == 0
      for i in 0 .. 1:
        var raised = false
        try: jobs[i]()
        except ValueError: raised = true
        doAssert raised == raisesError and invoked == i + 1
        jobs[i]()
        doAssert invoked == i + 1
      jobs.setLen(0)

  for promote in [false, true]:
    for raisesError in [false, true]: exercise(promote, raisesError)
  echo "PASS: retained current-thread jobs consume exactly one subscription"

block testSubscriptionTransfer:
  proc exercise(share: int, state: int, other: bool, isVoid: static bool) =
    let owner = newCurrentThreadRuntime()
    let foreign = newCurrentThreadRuntime()
    withRuntime(owner.toHandle):
      var order: string
      proc listener(c: char): proc() {.closure.} =
        result = proc() = order.add c
      let original = listener('o')
      let moved = listener('r')
      when isVoid:
        let f = newLocalCpsVoidFuture()
      else:
        let f = newLocalCpsFuture[int]()
      f.addFailureCallback(listener('f'))
      f.addCallback(original)
      if share == 1: f.ensureShared()
      # Matching a function without its closure environment is insufficient.
      doAssert not f.replaceLocalCallback(listener('x'), moved)
      doAssert not f.replaceLocalCallback(nil, moved)
      doAssert not f.replaceLocalCallback(original, nil)
      withRuntime(foreign.toHandle):
        doAssert not f.replaceLocalCallback(original, moved)
      if other: f.addCallback(listener('a'))
      let expected = f.isLocalFast and not other
      doAssert f.replaceLocalCallback(original, moved) == expected
      if share == 2: f.ensureShared()
      f.addCallback(listener('n'))
      case state
      of 0:
        when isVoid: f.complete()
        else: f.complete(7)
      of 1: f.fail(newException(IOError, "response"))
      else: f.cancel()
      doAssert not f.replaceLocalCallback(original, moved)
      doAssert not f.replaceLocalCallback(moved, original)
      let head = if other: "nao" elif expected: "nr" else: "no"
      doAssert order == head & (if state == 0: "" else: "f"), order
  for share in 0..2:
    for state in 0..2:
      for other in [true, false]:
        exercise(share, state, other, false)
        exercise(share, state, other, true)
  echo "PASS: local callback transfers preserve the stack and registration target"

block testCompletionWakeTarget:
  # The waiter is already registered when its completion callback moves
  # the result to another runtime. The original owner must still wake up.
  proc checkOwner(local: bool, action: int) =
    let owner = newCurrentThreadRuntime()
    let destination = newCurrentThreadRuntime()
    var wakes, unrelated: int
    owner.wakeReactor = proc() {.gcsafe.} = inc wakes
    destination.wakeReactor = proc() {.gcsafe.} = inc unrelated
    withRuntime(owner.toHandle):
      var value = newLocalCpsFuture[int]()
      if not local: value.ensureShared()
      # runCps binds a waiter before entering the loop. A shared-only
      # build can create an unbound future even via newLocalCpsFuture.
      value.bindFutureRuntime(owner.toHandle)
      var trace: string
      value.addFailureCallback(proc() = trace.add 'f')
      value.addCallback(proc() = trace.add 'a')
      value.addCallback(proc() = trace.add 'b')
      value.addCallback(proc() =
        doAssert value.finished
        value.bindFutureRuntime(destination.toHandle)
        value = nil)
      owner.runCpsWaitEnter()
      destination.runCpsWaitEnter()
      case action
      of 0: value.completeOwned(7)
      of 1: value.fail(newException(IOError, "done"))
      else: value.cancel()
      owner.runCpsWaitLeave()
      destination.runCpsWaitLeave()
      doAssert value == nil and wakes == 1 and unrelated == 0
      doAssert trace == (if action == 0: "ba" else: "baf")

  for local in [true, false]:
    for action in 0..2: checkOwner(local, action)
  echo "PASS: completing a future wakes its waiting runtime across rebinding"

echo "All CPS core tests passed!"

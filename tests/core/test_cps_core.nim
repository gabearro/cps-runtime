## Tests for CPS runtime core

import cps/runtime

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

echo "All CPS core tests passed!"

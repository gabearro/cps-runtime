## Tests for CPS try/except with await support
##
## Verifies that await inside try/except blocks works correctly:
## - Typed exception catching
## - `except Type as e:` with variable binding
## - Multiple awaits inside try
## - Bare except catch-all
## - Code after try/except continues normally
## - Synchronous exceptions inside try body (before await)

import cps/runtime
import cps/eventloop
import cps/transform
import std/strutils

# Helper: a CPS proc that always fails
proc failWith(msg: string): CpsVoidFuture {.cps.} =
  raise newException(ValueError, msg)

# Helper: a CPS proc that returns a value or fails
proc mayFail(x: int, shouldFail: bool): CpsFuture[int] {.cps.} =
  await cpsYield()
  if shouldFail:
    raise newException(ValueError, "fail: " & $x)
  return x * 10

# ============================================================
# Test 1: Await inside try/except catches typed exception
# ============================================================

block testTryExceptTyped:
  var caught = ""

  proc main(): CpsVoidFuture {.cps.} =
    try:
      await failWith("boom")
    except ValueError:
      caught = "caught ValueError"

  caught = ""
  runCps(main())
  assert caught == "caught ValueError", "Expected 'caught ValueError', got: " & caught
  echo "PASS: Await inside try/except catches typed exception"

# ============================================================
# Test 2: Except with `as` variable binding
# ============================================================

block testTryExceptAs:
  var errorMsg = ""

  proc main(): CpsVoidFuture {.cps.} =
    try:
      await failWith("details here")
    except ValueError as e:
      errorMsg = e.msg

  errorMsg = ""
  runCps(main())
  assert errorMsg == "details here", "Expected 'details here', got: " & errorMsg
  echo "PASS: Except with 'as' variable binding"

# ============================================================
# Test 3: Successful await inside try - no exception
# ============================================================

block testTryExceptSuccess:
  proc main(): CpsFuture[int] {.cps.} =
    var res = 0
    try:
      let val = await mayFail(5, false)
      res = val
    except ValueError:
      res = -1
    return res

  let val = runCps(main())
  assert val == 50, "Expected 50, got: " & $val
  echo "PASS: Successful await inside try"

# ============================================================
# Test 4: Code after try/except continues normally
# ============================================================

block testAfterTryExcept:
  var log: seq[string]

  proc main(): CpsVoidFuture {.cps.} =
    log.add "before"
    try:
      await failWith("err")
    except ValueError:
      log.add "caught"
    log.add "after"

  log = @[]
  runCps(main())
  assert log == @["before", "caught", "after"],
    "Expected [before, caught, after], got: " & $log
  echo "PASS: Code after try/except continues normally"

# ============================================================
# Test 5: Multiple awaits inside try
# ============================================================

block testMultipleAwaitsInTry:
  proc main(): CpsFuture[int] {.cps.} =
    var res = 0
    try:
      let a = await mayFail(2, false)
      let b = await mayFail(3, false)
      res = a + b
    except ValueError:
      res = -1
    return res

  let val = runCps(main())
  assert val == 50, "Expected 50 (20+30), got: " & $val
  echo "PASS: Multiple awaits inside try"

# ============================================================
# Test 6: Second await fails in try
# ============================================================

block testSecondAwaitFails:
  var caught = ""

  proc main(): CpsVoidFuture {.cps.} =
    try:
      let a = await mayFail(1, false)
      let b = await mayFail(2, true)  # This one fails
      discard a
      discard b
    except ValueError as e:
      caught = e.msg

  caught = ""
  runCps(main())
  assert caught == "fail: 2", "Expected 'fail: 2', got: " & caught
  echo "PASS: Second await fails in try"

# ============================================================
# Test 7: Bare except catch-all
# ============================================================

block testBareExcept:
  var caught = false

  proc main(): CpsVoidFuture {.cps.} =
    try:
      await failWith("something")
    except:
      caught = true

  caught = false
  runCps(main())
  assert caught, "Expected bare except to catch"
  echo "PASS: Bare except catch-all"

# ============================================================
# Test 8: Unmatched exception propagates to future
# ============================================================

block testUnmatchedException:
  proc failWithIO(): CpsVoidFuture {.cps.} =
    raise newException(IOError, "io error")

  proc main(): CpsVoidFuture {.cps.} =
    try:
      await failWithIO()
    except ValueError:
      discard  # Only catches ValueError, not IOError

  let fut = main()
  runCps(fut)
  assert fut.hasError, "Expected future to have error for unmatched exception"
  echo "PASS: Unmatched exception propagates to future"

# ============================================================
# Test 9: Return inside except handler
# ============================================================

block testReturnInsideExcept:
  proc errorHandler(shouldFail: bool): CpsFuture[string] {.cps.} =
    try:
      let val = await mayFail(42, shouldFail)
      return "ok: " & $val
    except ValueError as e:
      return "caught: " & e.msg

  # Test the error path: return inside except
  let errResult = runCps(errorHandler(true))
  assert errResult == "caught: fail: 42", "Expected 'caught: fail: 42', got: " & errResult

  # Test the success path: return inside try
  let okResult = runCps(errorHandler(false))
  assert okResult == "ok: 420", "Expected 'ok: 420', got: " & okResult
  echo "PASS: Return inside except handler"

# ============================================================
# Test 10: Failed future in try/except preserves handler value
# ============================================================

block testFailedFuturePreservesHandler:
  proc failingFuture(): CpsFuture[int] {.cps.} =
    raise newException(ValueError, "future failed")

  proc main(): CpsFuture[string] {.cps.} =
    var msg = "not set"
    try:
      let val = await failingFuture()
      msg = "unexpected: got " & $val
    except ValueError as e:
      msg = "caught: " & e.msg
    return msg

  let result = runCps(main())
  assert result == "caught: future failed",
    "Expected 'caught: future failed', got: " & result
  echo "PASS: Failed future in try/except preserves handler value"

# ============================================================
# Test 11: Await inside except handler body
# ============================================================

block testAwaitInExceptHandler:
  proc formatError(msg: string): CpsFuture[string] {.cps.} =
    return "formatted: " & msg

  proc failingFuture(): CpsFuture[int] {.cps.} =
    raise newException(ValueError, "something broke")

  proc main(): CpsFuture[string] {.cps.} =
    var msg = "not set"
    try:
      let val = await failingFuture()
      msg = "unexpected: got " & $val
    except ValueError as e:
      let formatted = await formatError(e.msg)
      msg = formatted
    return msg

  let result = runCps(main())
  assert result == "formatted: something broke",
    "Expected 'formatted: something broke', got: " & result
  echo "PASS: Await inside except handler body"

# ============================================================
# Test 12: Multiple awaits inside except handler body
# ============================================================

block testMultipleAwaitsInExceptHandler:
  proc asyncPrefix(): CpsFuture[string] {.cps.} =
    return "ERROR"

  proc asyncSuffix(): CpsFuture[string] {.cps.} =
    return "!!!"

  proc failingFuture(): CpsFuture[int] {.cps.} =
    raise newException(ValueError, "fail")

  proc main(): CpsFuture[string] {.cps.} =
    try:
      let val = await failingFuture()
      return "unexpected: " & $val
    except ValueError as e:
      let prefix = await asyncPrefix()
      let suffix = await asyncSuffix()
      return prefix & ": " & e.msg & suffix

  let result = runCps(main())
  assert result == "ERROR: fail!!!",
    "Expected 'ERROR: fail!!!', got: " & result
  echo "PASS: Multiple awaits inside except handler body"

# ============================================================
# Test 13: Await in except handler with bare except (no type)
# ============================================================

block testAwaitInBareExceptHandler:
  proc asyncLog(msg: string): CpsFuture[string] {.cps.} =
    return "logged: " & msg

  proc failingFuture(): CpsFuture[int] {.cps.} =
    raise newException(IOError, "disk error")

  proc main(): CpsFuture[string] {.cps.} =
    try:
      let val = await failingFuture()
      return "unexpected: " & $val
    except CatchableError:
      let msg = await asyncLog("caught something")
      return msg

  let result = runCps(main())
  assert result == "logged: caught something",
    "Expected 'logged: caught something', got: " & result
  echo "PASS: Await in except handler with bare except"

# ============================================================
# Test 14: Await as call argument (auto-extracted)
# ============================================================

block testAwaitAsCallArgument:
  proc getValue(): CpsFuture[int] {.cps.} =
    return 42

  proc main(): CpsFuture[seq[int]] {.cps.} =
    var results: seq[int] = @[]
    results.add(await getValue())
    results.add(await getValue())
    return results

  let result = runCps(main())
  assert result == @[42, 42],
    "Expected @[42, 42], got: " & $result
  echo "PASS: Await as call argument (auto-extracted)"

# ============================================================
# Test 15: Except handler without 'as' variable but with await
# ============================================================

block testExceptNoAsVarWithAwait:
  proc asyncRecover(): CpsFuture[int] {.cps.} =
    return -1

  proc failingFuture(): CpsFuture[int] {.cps.} =
    raise newException(ValueError, "nope")

  proc main(): CpsFuture[int] {.cps.} =
    try:
      return await failingFuture()
    except ValueError:
      let recovered = await asyncRecover()
      return recovered

  let result = runCps(main())
  assert result == -1,
    "Expected -1, got: " & $result
  echo "PASS: Except handler without 'as' variable but with await"

# ============================================================
# Test 16: try-expression binding with await in except branch
# ============================================================

block testTryExprBindingAwaitInExceptBranch:
  proc mayFailValue(shouldFail: bool): CpsFuture[int] {.cps.} =
    if shouldFail:
      raise newException(ValueError, "boom")
    return 41

  proc asyncCleanup(): CpsVoidFuture {.cps.} =
    await cpsYield()

  proc main(shouldFail: bool): CpsFuture[int] {.cps.} =
    let value =
      try:
        await mayFailValue(shouldFail)
      except ValueError:
        await asyncCleanup()
        return -1
    return value + 1

  let okResult = runCps(main(false))
  assert okResult == 42, "Expected 42, got: " & $okResult
  let errResult = runCps(main(true))
  assert errResult == -1, "Expected -1, got: " & $errResult
  echo "PASS: try-expression binding with await in except branch"

# ============================================================
# Test 17: While-loop back-edge inside try/except with awaits
# ============================================================

block testWhileBackEdgeInTryExcept:
  proc stepForward(x: int): CpsFuture[int] {.cps.} =
    await cpsYield()
    return x + 1

  proc main(): CpsFuture[int] {.cps.} =
    var i = 0
    try:
      while i < 3:
        let optionalBranch = i < 0
        if optionalBranch:
          await cpsYield()
        let nextVal = await stepForward(i)
        i = nextVal
    except CatchableError:
      return -1
    return i

  let result = runCps(main())
  assert result == 3, "Expected 3 after three loop iterations, got: " & $result
  echo "PASS: while-loop back-edge inside try/except with awaits"

# ============================================================
# Test 18: `except ... as e` after awaited loop in try body
# ============================================================

block testExceptAsAfterAwaitedLoop:
  proc main(): CpsFuture[string] {.cps.} =
    var i = 0
    try:
      while i < 2:
        await cpsYield()
        inc i
      raise newException(IOError, "loop boom")
    except CatchableError as e:
      let msg = e.msg.toLowerAscii
      return msg

  let result = runCps(main())
  assert result == "loop boom", "Expected 'loop boom', got: " & result
  echo "PASS: except-as binding works after awaited loop in try body"

# ============================================================
# Test 19: Sync for-loop locals after await compile and run
# ============================================================

block testSyncForLocalsAfterAwait:
  proc main(): CpsFuture[uint32] {.cps.} =
    await cpsYield()
    let settings = @[
      (1'u16, 11'u32),
      (5'u16, 99'u32)
    ]
    var selected = 0'u32
    for i in 0 ..< settings.len:
      let setting = settings[i]
      let id = setting[0]
      let value = setting[1]
      if id == 5'u16:
        selected = value
    return selected

  let result = runCps(main())
  assert result == 99'u32, "Expected 99, got: " & $result
  echo "PASS: sync for-loop locals after await"

# ============================================================
# Test: Nested if-with-await in try body + await in except handler
# Regression test for a bug where Phase C of splitTryBlock did not
# re-wrap nnkTryStmt nodes inside IfBranchInfo preStmts, causing
# the handler body (with raw 'await') to survive into the output.
# ============================================================

block testNestedIfAwaitInTryWithAwaitHandler:
  proc nestedIfTry(flag: bool): CpsFuture[int] {.cps.} =
    try:
      if flag:
        if true:
          await cpsYield()
        else:
          await cpsYield()
      else:
        await cpsYield()
      return 42
    except CatchableError as e:
      await cpsYield()
      return -1

  let result = runCps(nestedIfTry(true))
  assert result == 42, "Expected 42, got: " & $result
  let result2 = runCps(nestedIfTry(false))
  assert result2 == 42, "Expected 42, got: " & $result2
  echo "PASS: nested if-with-await in try + await in except handler"

block testNestedIfAwaitInTryWithAwaitHandlerError:
  proc nestedIfTryFail(flag: bool): CpsFuture[int] {.cps.} =
    try:
      if flag:
        if true:
          let x = await mayFail(1, true)  # will raise
          return x
        else:
          await cpsYield()
      else:
        let y = await mayFail(2, true)  # will raise
        return y
      return 99
    except CatchableError as e:
      await cpsYield()
      return -1

  let result = runCps(nestedIfTryFail(true))
  assert result == -1, "Expected -1 (handler), got: " & $result
  let result2 = runCps(nestedIfTryFail(false))
  assert result2 == -1, "Expected -1 (handler), got: " & $result2
  echo "PASS: nested if-with-await in try, error routed to await-handler"

block testSynchronousFailureOutsideHandler:
  proc parse(reply: string): int =
    raise newException(ValueError, reply)

  proc readReply(source: CpsFuture[string]): CpsFuture[int] {.cps, nosinks.} =
    var reply: string
    try:
      reply = await source
    except IOError:
      return -1
    # The transport handler no longer applies when the parser runs.
    return parse(reply)

  proc observe(request: CpsFuture[int]): CpsFuture[string] {.cps.} =
    try:
      discard await request
    except ValueError as err:
      return err.msg
    return "unexpected success"

  proc beforeAwait(gate: CpsVoidFuture): CpsVoidFuture {.cps.} =
    discard parse("early")
    await gate

  let source = newCpsFuture[string]()
  let pending = readReply(source)
  let observed = observe(pending)
  doAssert not pending.finished and not observed.finished
  source.complete("refused")
  doAssert pending.finished and pending.hasError
  doAssert observed.finished and observed.read() == "refused"

  let immediate = readReply(source)
  doAssert immediate.finished and immediate.hasError
  doAssert observe(immediate).read() == "refused"
  let early = beforeAwait(newCpsVoidFuture())
  doAssert early.finished and early.hasError
  doAssert early.getError of ValueError and early.getError.msg == "early"
  echo "PASS: Synchronous failures settle CPS futures before and after suspension"

block testNestedAwaitHandlers:
  proc classify(source: CpsVoidFuture): CpsFuture[string] {.cps.} =
    try:
      try:
        await source
        raise newException(IOError, "after read")
      except ValueError as inner:
        if inner.msg == "replace":
          raise newException(IOError, "replacement")
        if inner.msg == "rethrow":
          raise
        return "inner"
    except ValueError as outside:
      return "outer " & outside.msg
    except IOError as io:
      return "io " & io.msg

  proc expect(source: CpsVoidFuture, expected: string) =
    let response = classify(source)
    if not response.finished:
      runCps(cpsYield())
    doAssert response.finished, "exception escaped the resume callback"
    doAssert response.read() == expected

  expect(failedVoidFuture(newException(ValueError, "match")), "inner")
  expect(failedVoidFuture(newException(ValueError, "replace")), "io replacement")
  expect(failedVoidFuture(newException(IOError, "outer")), "io outer")
  let deferred = newCpsVoidFuture()
  scheduleCallback(proc() = deferred.fail(newException(ValueError, "rethrow")))
  expect(deferred, "outer rethrow")
  expect(cpsYield(), "io after read")
  echo "PASS: Nested handlers retain their own exception and resume scope"

block testReraiseAcrossSuspendedHandler:
  proc recover(gate: CpsVoidFuture): CpsFuture[string] {.cps.} =
    try:
      try:
        await failedVoidFuture(newException(ValueError, "original"))
      except ValueError, IOError:
        await gate
        raise
    except ValueError as original:
      await cpsYield()
      return original.msg
    except IOError as replacement:
      await cpsYield()
      return replacement.msg
    return "unreachable"

  doAssert runCps(recover(cpsYield())) == "original"
  let deferred = newCpsVoidFuture()
  let pending = recover(deferred)
  scheduleCallback(proc() = deferred.fail(newException(IOError, "replacement")))
  doAssert runCps(pending) == "replacement"
  echo "PASS: Suspended handlers reraise their own error or propagate a new one"

block testLoopExitFromAwaitHandler:
  proc poll(source: CpsVoidFuture): CpsFuture[int] {.cps.} =
    var attempts = 0
    while attempts < 3:
      inc attempts
      try:
        await source
      except IOError:
        if attempts == 1: continue
        break
      return -1
    return attempts

  let failed = newCpsVoidFuture()
  let pending = poll(failed)
  scheduleCallback(proc() = failed.fail(newException(IOError, "closed")))
  doAssert runCps(pending) == 2
  echo "PASS: Delayed failure handlers can continue and break the enclosing loop"

block testReentrantFailure:
  proc report(err: ref CatchableError) =
    raise err

  proc replace(original, replacement: ref ValueError): CpsPoll[int] {.cps.} =
    try:
      report(original)
    except ValueError:
      report(replacement)
    return -1

  proc recover(source: CpsFuture[int]): CpsPoll[int] {.cps.} =
    try:
      return await source
    except ValueError:
      return 99

  proc retry(source: CpsFuture[int], error: ref ValueError,
             release: CpsVoidFuture, exits: ptr int): CpsPoll[int] {.cps.} =
    defer: inc exits[]
    var hits = 0
    while hits < 2:
      try:
        return await source
      except ValueError as caught:
        doAssert caught == error
        inc hits
    await release
    return hits

  proc check(local, cancel: bool) =
    let source = if local: newLocalCpsFuture[int]() else: newCpsFuture[int]()
    let release = newCpsVoidFuture()
    let error = newException(ValueError, "original")
    var exits = 0
    let waiting = retry(source, error, release, addr exits).asFuture()
    var ready: CpsFuture[int]
    var late = false
    try:
      report(newException(IOError, "outer"))
    except IOError as outer:
      let replacement = newException(ValueError, "replacement")
      let changed = replace(error, replacement)
      doAssert changed.future != nil and changed.future.getError() == replacement
      doAssert getCurrentException() == outer
      try:
        report(error)
      except ValueError as original:
        try:
          report(newException(IOError, "middle"))
        except IOError as middle:
          source.fail(original)
          doAssert getCurrentException() == middle
        doAssert getCurrentException() == original
        let inline = recover(source)
        doAssert inline.read() == 99 and getCurrentException() == original
        ready = retry(source, error, release, addr exits).asFuture()
        doAssert getCurrentException() == original
        source.addCallback(proc() =
          try:
            discard source.read()
          except ValueError as caught:
            late = caught == error
        )
        doAssert getCurrentException() == original
      doAssert getCurrentException() == outer
    doAssert getCurrentException() == nil
    doAssert late and source.getError() == error
    doAssert not waiting.finished and not ready.finished and exits == 0
    if cancel:
      ready.cancel()
      doAssert ready.isCancelled and exits == 1
    release.complete()
    doAssert exits == 2 and waiting.read() == 2
    if cancel: doAssert ready.isCancelled
    else: doAssert ready.read() == 2

  for local in [false, true]:
    check(local, false)
    check(local, true)
  echo "PASS: Awaiting the same failure preserves enclosing exceptions and cleanup"

echo ""
echo "All try/except tests passed!"

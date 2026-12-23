## Tests for CPS macro transformation

import cps/runtime
import cps/transform
import cps/eventloop
import std/strformat
from cps/io/streams import nil

# Test 1: Simple CPS proc with no awaits
block testSimpleProc:
  proc simpleAdd(a: int, b: int): CpsFuture[int] {.cps.} =
    return a + b

  let fut = simpleAdd(3, 4)
  assert fut.finished
  assert fut.read() == 7
  echo "PASS: Simple CPS proc (no awaits)"

# Test 2: CPS proc that awaits a pre-completed future
block testAwaitCompleted:
  proc makeValue(): CpsFuture[int] =
    let f = newCpsFuture[int]()
    f.complete(42)
    return f

  proc awaitTest(): CpsFuture[int] {.cps.} =
    let x = await makeValue()
    return x

  let fut = awaitTest()
  assert fut.finished, "Future should be finished"
  assert fut.read() == 42
  echo "PASS: Await pre-completed future"

# Test 3: CPS void proc
block testVoidProc:
  var sideEffect = 0

  proc voidProc(): CpsVoidFuture {.cps.} =
    sideEffect = 99

  let fut = voidProc()
  assert fut.finished
  assert sideEffect == 99
  echo "PASS: Void CPS proc"

# Test 4: Multiple sequential awaits
block testSequentialAwaits:
  proc makeInt(x: int): CpsFuture[int] =
    let f = newCpsFuture[int]()
    f.complete(x)
    return f

  proc sequentialTest(): CpsFuture[int] {.cps.} =
    let a = await makeInt(10)
    let b = await makeInt(20)
    return a + b

  let fut = sequentialTest()
  assert fut.finished
  assert fut.read() == 30
  echo "PASS: Sequential awaits"

# Test 5: Await with event loop (deferred completion)
block testDeferredAwait:
  proc delayedValue(): CpsFuture[string] =
    let f = newCpsFuture[string]()
    # Schedule completion on the event loop
    scheduleCallback(proc() =
      f.complete("delayed!")
    )
    return f

  proc deferredTest(): CpsFuture[string] {.cps.} =
    let val = await delayedValue()
    return val

  let fut = deferredTest()
  assert not fut.finished, "Should not be finished yet"
  let result = runCps(fut)
  assert result == "delayed!"
  echo "PASS: Deferred await with event loop"

# Test 6: CPS proc with local variables
block testLocalVars:
  proc localVarTest(x: int): CpsFuture[int] {.cps.} =
    let doubled = x * 2
    let tripled = x * 3
    return doubled + tripled

  let fut = localVarTest(5)
  assert fut.finished
  assert fut.read() == 25  # 10 + 15
  echo "PASS: Local variables in CPS proc"

# Test 7: Lambda captures env variable correctly
block testLambdaCapture:
  proc lambdaTest(): CpsFuture[int] {.cps.} =
    var x = 10
    let cb = proc(): int = x + 5
    await cpsYield()
    return cb()

  let val = runCps(lambdaTest())
  assert val == 15, "Expected 15, got: " & $val
  echo "PASS: Lambda captures env variable"

# Test 8: Lambda parameter shadows env variable
block testLambdaShadow:
  proc shadowTest(): CpsFuture[int] {.cps.} =
    var x = 100
    let cb = proc(x: int): int = x * 2  # param 'x' shadows env 'x'
    await cpsYield()
    return cb(7)  # should be 14, not 200

  let val = runCps(shadowTest())
  assert val == 14, "Expected 14 (param shadow), got: " & $val
  echo "PASS: Lambda parameter shadows env variable"

# Test 9: Lambda with return doesn't confuse CPS return
block testLambdaReturn:
  proc returnTest(): CpsFuture[int] {.cps.} =
    var x = 5
    let cb = proc(): int =
      if true:
        return x + 1
      return 0
    await cpsYield()
    return cb()

  let val = runCps(returnTest())
  assert val == 6, "Expected 6, got: " & $val
  echo "PASS: Lambda return doesn't confuse CPS return"

# Test 10: Nested lambda with local var shadowing
block testLambdaLocalShadow:
  proc localShadowTest(): CpsFuture[int] {.cps.} =
    var x = 50
    let cb = proc(): int =
      var x = 3  # local shadows env var
      return x
    await cpsYield()
    return cb() + x  # should be 3 + 50 = 53

  let val = runCps(localShadowTest())
  assert val == 53, "Expected 53, got: " & $val
  echo "PASS: Lambda local var shadows env variable"

block testAwaitCallbackLabels:
  type Parsed = object
    name: string
    entries: seq[string]

  proc submit(cb: proc(): Parsed): CpsFuture[Parsed] =
    let fut = newCpsFuture[Parsed]()
    scheduleCallback(proc() = fut.complete(cb()))
    fut

  proc label(name: string): string = "label-" & name

  proc parse(name: string, previous: Parsed): CpsFuture[Parsed] {.cps.} =
    let parsed = await submit(proc(): Parsed =
      let pair = (name: name, prior: previous.name)
      Parsed(name: pair.name, entries: @[label(name = name), pair.prior])
    )
    return parsed

  let parsed = runCps(parse("new", Parsed(name: "old")))
  doAssert parsed.name == "new"
  doAssert parsed.entries == @["label-new", "old"]
  echo "PASS: Callback field, tuple and argument labels stay identifiers"

block testAwaitCallbackShadow:
  proc submit(cb: proc(name: int): string): CpsFuture[string] =
    completedFuture(cb(4))

  proc parse(name: string, suffix: string): CpsFuture[string] {.cps.} =
    let parsed = await submit(proc(name: int): string =
      let suffix = "inner"
      $name & suffix
    )
    return name & parsed & suffix

  doAssert runCps(parse("outer", "!")) == "outer4inner!"
  echo "PASS: Await type inference respects callback parameters and locals"

block testInferredParameterTypes:
  var defaults = 0
  proc label(value: int): string =
    inc defaults
    "label-" & $value

  proc announce(left, right: int, tag: string, allowScrape = true,
                title = label(left + right)): CpsFuture[string] {.cps, nosinks.} =
    let text = await completedFuture(title)
    await cpsYield()
    return if allowScrape: tag & text else: tag

  let pending = announce(1, 2, "a:")
  doAssert not pending.finished and defaults == 1
  doAssert runCps(pending) == "a:label-3"
  doAssert runCps(announce(2, 4, "b:", allowScrape = false)) == "b:"
  doAssert runCps(announce(3, 5, "c:", title = "custom")) == "c:custom"
  doAssert defaults == 2

  proc choose[T](value: T, alternate = value): CpsFuture[T] {.cps.} =
    await cpsYield()
    return alternate

  doAssert runCps(choose(7)) == 7
  doAssert runCps(choose("original", "override")) == "override"
  echo "PASS: CPS captures inferred parameter types and evaluates defaults once per call"

block testConditionalAwait:
  var started: seq[int]

  proc mark(value: int): CpsFuture[int] =
    started.add value
    let fut = newCpsFuture[int]()
    scheduleCallback(proc() = fut.complete(value))
    fut

  proc choose(first: bool): CpsFuture[int] {.cps.} =
    let value = if first: await mark(1) else: await mark(2)
    return value

  for first in [true, false]:
    started.setLen(0)
    let expected = if first: 1 else: 2
    doAssert runCps(choose(first)) == expected
    doAssert started == @[expected]

  proc chooseCase(value: int): CpsFuture[int] {.cps.} =
    let selected = case await mark(value)
                   of 1: await mark(10)
                   of 2:
                     let offset = await mark(20)
                     offset + (await mark(3))
                   else: 0
    return selected

  started.setLen(0)
  doAssert runCps(chooseCase(2)) == 23
  doAssert started == @[2, 20, 3]
  started.setLen(0)
  doAssert runCps(chooseCase(4)) == 0
  doAssert started == @[4]

  proc dispatch(): CpsFuture[int] {.cps.} =
    case await mark(2)
    of 1: return await mark(10)
    of 2: return await mark(20)
    else: return 0

  started.setLen(0)
  doAssert runCps(dispatch()) == 20
  doAssert started == @[2, 20]

  proc singlePattern(): CpsFuture[int] {.cps.} =
    let value = case (await mark(1)) > 0
                of false, true: await mark(5)
    return value

  started.setLen(0)
  doAssert runCps(singlePattern()) == 5
  doAssert started == @[1, 5]
  echo "PASS: Conditional expressions start only the selected branch"

block testConditionalAwaitGuard:
  proc choose(first: bool, pending: CpsFuture[bool]): CpsFuture[int] {.cps.} =
    return if await completedFuture(first): 1
           elif await pending: await completedFuture(2)
           else: 3

  let gate = newCpsFuture[bool]()
  let skipped = choose(true, gate)
  doAssert skipped.finished and skipped.read() == 1
  let waiting = choose(false, gate)
  doAssert not waiting.finished
  gate.complete(true)
  doAssert runCps(waiting) == 2
  echo "PASS: An unselected elif cannot suspend the caller"

block testLoopBindingShadow:
  proc collect(): CpsFuture[seq[int]] {.cps.} =
    var values: seq[int]
    for i in 0 ..< 2:
      await cpsYield()
      values.add i
    for i in 1 .. 4:
      values.add i
    for (i, extra) in [(5, 6), (7, 8)]:
      values.add i
      values.add extra
    return values

  doAssert runCps(collect()) == @[0, 1, 1, 2, 3, 4, 5, 6, 7, 8]

  proc submit(cb: proc(): int): CpsFuture[int] = completedFuture(cb())

  proc total(i: int): CpsFuture[int] {.cps.} =
    let subtotal = await submit(proc(): int =
      var sum = 0
      for i in 1 .. i:
        sum += i
      sum
    )
    return subtotal + i

  doAssert runCps(total(4)) == 14
  echo "PASS: Synchronous loops shadow captured names only in their bodies"

block testShortCircuitAwait:
  type Item = ref object
    value: int
  var checks: seq[int]

  proc check(value: int): CpsFuture[bool] =
    checks.add value
    let fut = newCpsFuture[bool]()
    scheduleCallback(proc() = fut.complete(true))
    fut

  proc evaluate(item: Item): CpsFuture[bool] {.cps.} =
    let valid = item != nil and (await check(item.value))
    if item == nil or (await check(item.value + 1)):
      return valid
    return false

  doAssert not runCps(evaluate(nil))
  doAssert checks.len == 0
  doAssert runCps(evaluate(Item(value: 4)))
  doAssert checks == @[4, 5]

  proc loop(): CpsFuture[int] {.cps.} =
    var i = 0
    while i < 2 and (await check(i)):
      inc i
      continue
    return i

  checks.setLen(0)
  doAssert runCps(loop()) == 2
  doAssert checks == @[0, 1]
  echo "PASS: Boolean guards skip unneeded awaits and repeat on continue"

block testOverloadedOperators:
  type Flag = object
    enabled: bool
  proc `and`(left: bool, right: Flag): bool = right.enabled

  proc evaluate(): CpsFuture[int] {.cps.} =
    let flag = false and (await completedFuture(Flag(enabled: true)))
    let bits = 6 and (await completedFuture(3))
    return bits + ord(flag)

  doAssert runCps(evaluate()) == 3
  echo "PASS: User-defined and bitwise operators still evaluate both operands"

when defined(nimAllocStats):
  block testReadyAwaitAllocation:
    # Frame and result allocation are per invocation. Neither a plain await
    # nor a try/except await should allocate a closure for a ready future.
    proc consume(n: int, value: CpsFuture[int],
                 signal: CpsVoidFuture): CpsFuture[int] {.cps.} =
      var total = 0
      for i in 0 ..< n:
        let v = await value
        try:
          await signal
          total += v
        except CatchableError:
          return -1
      return total

    let value = completedFuture(1)
    let signal = completedVoidFuture()
    proc measure(n: int): AllocStats =
      let before = getAllocStats()
      let done = consume(n, value, signal)
      doAssert done.finished and done.read() == n
      getAllocStats() - before

    discard measure(1)
    doAssert measure(16) == measure(4096)
    echo "PASS: Completed awaits have a fixed allocation cost"

block testConditionalTransport:
  # A disabled transport can refer to an API that does not exist in this
  # build. Its awaits must stay out of both the code and the frame types.
  when defined(cpsTestAlternateTransport):
    proc alternateRead(): CpsFuture[int] = completedFuture(7)

  proc receive(enabled: bool): CpsFuture[int] {.cps.} =
    if enabled:
      when defined(cpsTestAlternateTransport):
        let reply = await alternateRead()
        if reply > 0:
          return await completedFuture(reply)
      else:
        await cpsYield()
        return 2
    when not defined(cpsTestAlternateTransport):
      await cpsYield()
    return 0

  doAssert runCps(receive(false)) == 0
  when defined(cpsTestAlternateTransport):
    doAssert runCps(receive(true)) == 7
  else:
    doAssert runCps(receive(true)) == 2
  echo "PASS: Only enabled transport branches contribute awaits"

block testQualifiedExceptionHandlers:
  proc receive(source: CpsFuture[int]): CpsFuture[string] {.cps.} =
    try:
      let n = await source
      return $n
    except streams.TimeoutError as timeout:
      await cpsYield()
      return timeout.msg

  proc classify(source: CpsFuture[int]): CpsFuture[string] {.cps.} =
    try:
      let n = await source
      return $n
    except streams.TimeoutError:
      return "timeout"
    except system.CatchableError:
      return "other"

  let immediate = failedFuture[int](newException(streams.TimeoutError, "immediate"))
  doAssert runCps(receive(immediate)) == "immediate"
  let deferred = newCpsFuture[int]()
  let wrapped = receive(deferred)
  scheduleCallback(proc() = deferred.fail(newException(streams.TimeoutError, "deferred")))
  doAssert runCps(wrapped) == "deferred"
  let unmatched = receive(failedFuture[int](newException(ValueError, "propagate")))
  doAssert unmatched.finished and unmatched.hasError and unmatched.getError() of ValueError
  doAssert runCps(classify(failedFuture[int](newException(ValueError, "other")))) == "other"
  echo "PASS: Qualified exceptions retain matching, binding and propagation"

block testSuspendingBlocks:
  proc receive(source: CpsFuture[int]): CpsFuture[int] {.cps.} =
    var total = 0
    block finished:
      for i in 0 ..< 3:
        block:
          inc total
          let n = await source
          if i == 0: continue
          if i == 1: break
          total += n
          break finished
        total += 10
      total = -1
    return total

  proc recover(source: CpsFuture[int]): CpsFuture[int] {.cps.} =
    var answer = 0
    block attempt:
      try:
        answer = await source
      except ValueError:
        break attempt
      inc answer
    return answer

  proc shadow(value: int): CpsFuture[int] {.cps.} =
    var total = 0
    block:
      let value = await completedFuture(value + 1)
      block:
        let value = await completedFuture(value + 1)
        total += value
      await cpsYield()
      total += value
    return total + value

  doAssert runCps(shadow(3)) == 12
  doAssert runCps(receive(completedFuture(7))) == 20
  let deferred = newCpsFuture[int]()
  let pending = receive(deferred)
  doAssert not pending.finished
  scheduleCallback(proc() = deferred.complete(7))
  doAssert runCps(pending) == 20
  doAssert runCps(recover(completedFuture(7))) == 8
  let failed = newCpsFuture[int]()
  let recovered = recover(failed)
  scheduleCallback(proc() = failed.fail(newException(ValueError, "missing")))
  doAssert runCps(recovered) == 0
  echo "PASS: Suspended blocks retain pre-await code and their own exits"

block testSuspendingLocals:
  const width = 17
  var reads = 0
  proc readIndex(): CpsFuture[int] =
    inc reads
    return completedFuture(reads)

  proc readTwo(): CpsFuture[int] {.cps.} =
    let first, second: int = await readIndex()
    return first * 10 + second

  proc readPair(source: CpsFuture[(int, int)]): CpsFuture[int] {.cps.} =
    const width = 2
    type Window = array[width, int]
    var window: Window
    let (a, b) = await source
    var
      first = await completedFuture(a)
      second = await completedFuture(first + b)
    window[0] = first
    window[1] = await completedFuture(second)
    await cpsYield()
    return window[0] * width + window[1]

  proc readOne(): CpsFuture[int] {.cps.} =
    const width = 1
    type Window = array[width, int]
    let values: Window = [7]
    await cpsYield()
    return values[width - 1]

  let source = newCpsFuture[(int, int)]()
  let pending = readPair(source)
  scheduleCallback(proc() = source.complete((3, 5)))
  doAssert runCps(pending) == 14
  doAssert runCps(readOne()) == 7
  doAssert runCps(readTwo()) == 12 and reads == 2
  doAssert width == 17
  echo "PASS: Local types, constants and ordered bindings survive callbacks"

block testNestedAwaits:
  var started: seq[int]
  proc increment(n: int): CpsFuture[int] =
    started.add n
    let f = newCpsFuture[int]()
    scheduleCallback(proc() = f.complete(n + 1))
    return f

  proc readNested(source: CpsFuture[int]): CpsFuture[int] {.cps.} =
    let n = await increment(await increment(await source))
    return await increment(await increment(n))

  proc write(n: int): CpsVoidFuture =
    started.add n
    return completedVoidFuture()

  proc copy(source: CpsFuture[int]): CpsVoidFuture {.cps.} =
    await write(await increment(await source))

  let gate = newCpsFuture[int]()
  let pending = readNested(gate)
  doAssert started.len == 0
  scheduleCallback(proc() = gate.complete(4))
  doAssert runCps(pending) == 8
  doAssert started == @[4, 5, 6, 7]
  started.setLen(0)
  runCps(copy(completedFuture(10)))
  doAssert started == @[10, 11]
  started.setLen(0)
  let failed = copy(failedFuture[int](newException(ValueError, "inner")))
  doAssert failed.hasError and failed.getError() of ValueError and started.len == 0
  echo "PASS: Directly nested awaits run once from the inside out"

block testDeferredResource:
  type Resource = ref object
    closes: int
    events: seq[string]

  proc use(resource: Resource, source: CpsFuture[int]): CpsFuture[int] {.cps.} =
    let stream = await completedFuture(resource)
    defer:
      inc stream.closes
      stream.events.add "close"
    stream.events.add "open"
    let value = await source
    defer: stream.events.add "flush"
    stream.events.add "read"
    return value + stream.closes

  let resource = Resource()
  let source = newCpsFuture[int]()
  let pending = use(resource, source)
  doAssert resource.events == @["open"] and resource.closes == 0
  pending.addCallback(proc() = resource.events.add "observer")
  scheduleCallback(proc() = source.complete(3))
  doAssert runCps(pending) == 3
  runCps(cpsYield())
  doAssert resource.events == @["open", "read", "flush", "close", "observer"]
  doAssert resource.closes == 1

  let failedResource = Resource()
  let failedSource = newCpsFuture[int]()
  let failed = use(failedResource, failedSource)
  failedSource.fail(newException(IOError, "read"))
  runCps(cpsYield())
  doAssert failed.hasError and failed.getError() of IOError
  doAssert failedResource.events == @["open", "close"]

  let cancelledResource = Resource()
  let late = newCpsFuture[int]()
  let cancelled = use(cancelledResource, late)
  cancelled.cancel()
  runCps(cpsYield())
  doAssert cancelled.isCancelled and cancelledResource.closes == 1
  late.complete(42)
  runCps(cpsYield())
  doAssert cancelledResource.events == @["open", "close"]

  let cancelledChild = newCpsFuture[int]()
  let childResource = Resource()
  let parent = use(childResource, cancelledChild)
  cancelledChild.cancel()
  runCps(cpsYield())
  doAssert parent.hasError and parent.getError() of CancellationError
  doAssert childResource.events == @["open", "close"]

  var active: CpsVoidFuture
  proc cancelDuringRead(stream: Resource, next: CpsVoidFuture): CpsVoidFuture {.cps.} =
    defer:
      inc stream.closes
      stream.events.add "close"
    await cpsYield()
    active.cancel()
    stream.events.add "still using stream"
    await next
    stream.events.add "unexpected resume"

  let busy = Resource()
  let next = newCpsVoidFuture()
  active = cancelDuringRead(busy, next)
  runCps(cpsYield())
  doAssert active.isCancelled and busy.events == @["still using stream", "close"]
  next.complete()
  runCps(cpsYield())
  doAssert busy.closes == 1 and busy.events.len == 2
  echo "PASS: Deferred cleanup precedes publication and survives cancellation"

block testDeferredScope:
  var log: seq[string]
  proc scoped(): CpsVoidFuture {.cps.} =
    defer: log.add "outer"
    for i in 0 ..< 2:
      defer: log.add "iteration " & $i
      await cpsYield()
      if i == 0: continue
      block done:
        defer: log.add "block"
        await cpsYield()
        break done
    try:
      defer: log.add "protected"
      await failedVoidFuture(newException(IOError, "read"))
    except IOError:
      log.add "caught"
    log.add "done"

  proc broken(): CpsVoidFuture {.cps.} =
    defer: log.add "last"
    defer: raise newException(ValueError, "cleanup")
    await cpsYield()

  runCps(scoped())
  doAssert log == @["iteration 0", "block", "iteration 1", "protected", "caught", "done", "outer"]
  log.setLen(0)
  let failed = broken()
  runCps(failed)
  doAssert failed.hasError and failed.getError() of ValueError
  doAssert failed.getError().msg == "cleanup"
  doAssert log == @["last"]
  echo "PASS: Deferred cleanup follows scope exits and drains after errors"

block testRepeatedLocalDefaults:
  type RoundState = object
    bias: int = 17

  proc snapshots(): CpsFuture[seq[int]] {.cps.} =
    var history: seq[int]
    var peers = @["outer"]
    var turn = 0
    while turn < 4:
      var peers: seq[string]
      var first, second: int
      var state: RoundState
      var scratch {.noinit.}: int
      scratch = turn
      if turn mod 2 == 0:
        var extra: seq[string]
        history.add extra.len
        extra.add "temporary"
      peers.add $turn
      inc first
      second += 2
      await cpsYield()
      history.add peers.len + first + second + state.bias + scratch
      state.bias = -1
      inc turn
    history.add peers[0].len
    return history

  proc nestedBlocks(): CpsFuture[seq[int]] {.cps.} =
    var sizes: seq[int]
    for i in 0 ..< 3:
      var batch: seq[int]
      batch.add i
      block:
        var batch: seq[int]
        sizes.add batch.len
        batch.add i
        batch.add i
        await cpsYield()
        sizes.add batch.len
      sizes.add batch.len
    return sizes

  doAssert runCps(snapshots()) == @[0, 21, 22, 0, 23, 24, 5]
  doAssert runCps(nestedBlocks()) == @[0, 2, 1, 0, 2, 1, 0, 2, 1]
  echo "PASS: Loop and block locals restart at their declared defaults"

block testInterpolatedCaptures:
  proc render(name: string): CpsFuture[string] {.cps.} =
    let count = await completedFuture(3)
    var title = fmt"{{{name}}}/{count:02}"
    block:
      let name = await completedFuture("peer")
      title.add &" {name} {count * 2}"
    let describe = proc(name: string): string = fmt"{name}:{count}"
    await cpsYield()
    return title & " " & describe("slot") & strformat.fmt" {name}"

  doAssert runCps(render("file")) == "{file}/03 peer 6 slot:3 file"
  echo "PASS: Interpolation keeps formatting, block and callback scope"

block testContinuationFieldNames:
  proc resolve(quick: CpsFuture[int]): CpsFuture[int] {.cps.} =
    let state = 3
    let answer = await quick
    return state + answer

  proc describe(state: int, fn: string, runtimeOwner, resumePermit: int,
                fut: CpsFuture[int], env: string): CpsFuture[string] {.cps.} =
    let cpsDeferred = "ready"
    let future = await fut
    let parent = fn
    let label = proc(env: string): string = fmt"{state}:{parent}:{future}:{env}"
    defer: discard state
    await cpsYield()
    return label("inner") & &" {runtimeOwner}:{resumePermit}:{cpsDeferred}:{env}"

  proc receive(source: CpsFuture[int]): CpsFuture[int] {.cps.} =
    let state = await source
    let State = await completedFuture(2)
    let fn = proc(): int = state + 1
    let fut = fn()
    await cpsYield()
    return fut + State

  proc recover(): CpsFuture[string] {.cps.} =
    try:
      await failedVoidFuture(newException(IOError, "closed"))
      return "unexpected"
    except IOError as state:
      await cpsYield()
      return state.msg

  doAssert runCps(resolve(completedFuture(7))) == 10
  let description = describe(3, "peer", 4, 5, completedFuture(6), "outer")
  doAssert runCps(description) == "3:peer:6:inner 4:5:ready:outer"
  let source = newCpsFuture[int]()
  let pending = receive(source)
  scheduleCallback(proc() = source.complete(3))
  doAssert runCps(pending) == 6
  doAssert runCps(recover()) == "closed"
  echo "PASS: User bindings stay distinct from continuation metadata"

echo "All CPS macro tests passed!"

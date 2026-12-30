## Tests for CPS macro transformation

import cps/runtime
import cps/transform
import cps/eventloop
import cps/private/frame_wait
import cps/concurrency/sync
import std/[macros, strformat]
from cps/io/streams import nil

block testPromotionDuringInlineLoop:
  # Resume a local dispatcher, then change its output mode without another
  # suspension. A ready await still has to observe cancellation on entry.
  type Progress = ref object
    task: CpsFuture[int]
    entered, finished: int
  proc drive(p: Progress, gate, ready: CpsVoidFuture, stop: bool): CpsFuture[int] {.cps.} =
    await gate
    while p.entered < 5:
      inc p.entered
      if p.entered == 3:
        p.task.ensureShared()
        if stop: p.task.cancel()
      await ready
      inc p.finished
    return p.finished

  let initial = localFutureDefaultEnabled()
  for local in [true, false]:
    setLocalFutureDefault(local)
    for stop in [true, false]:
      let p = Progress()
      let gate = newCpsVoidFuture()
      let ready = newCpsVoidFuture()
      ready.complete()
      p.task = drive(p, gate, ready, stop)
      doAssert not p.task.finished
      when not defined(cpsSharedFuturesOnly):
        doAssert p.task.isLocalFast == local
      gate.complete()
      doAssert p.task.finished and p.task.isSharedSafe
      if stop:
        doAssert p.task.isCancelled and p.entered == 3 and p.finished == 2
      else:
        doAssert p.task.read() == 5 and p.entered == 5
      p.task = nil
  setLocalFutureDefault(initial)
  echo "PASS: ready awaits see promotion and cancellation during a loop"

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

block testOwnedCallbacks:
  type
    Reader = proc(): string {.closure.}
    Token = object
      label: int
  var released = 0

  proc `=destroy`(token: Token) =
    if token.label != 0: inc released

  proc reader(label: int): Reader =
    var token = new Token
    token.label = label
    return proc(): string = "held " & $token.label

  proc fromFactory(gate: CpsVoidFuture): CpsFuture[string] {.cps.} =
    let callback: proc(): string {.closure.} = reader(37)
    await gate
    return callback()

  proc capture[T](value: T, gate: CpsVoidFuture): CpsFuture[Reader] {.cps.} =
    var token = new Token
    token.label = 24
    var next: proc(): string {.closure.}
    next = proc(): string = $value & ":" & $token.label
    let read = proc(): string = next()
    await gate
    inc token.label
    return read

  proc counter(gate: CpsVoidFuture): CpsPoll[int] {.cps.} =
    var count = 0
    let increment = proc() = inc count
    let snapshot = proc(): int = count
    increment()
    await gate
    count += 10
    increment()
    return snapshot()

  let pending = newCpsVoidFuture()
  let delayed = counter(pending)
  let immediate = counter(completedVoidFuture())
  doAssert immediate.future == nil and immediate.value == 12
  pending.complete()
  doAssert delayed.read() == 12

  proc check() =
    let gate = newCpsVoidFuture()
    let external = fromFactory(gate)
    let task = capture("item", gate)
    doAssert released == 0
    gate.complete()
    doAssert external.read() == "held 37"
    var saved = task.read()
    doAssert saved() == "item:25" and released == 1
    saved = nil
    doAssert task.read()() == "item:25"

  check()
  doAssert released == 2
  for cancelFirst in [true, false]:
    let gate = newCpsVoidFuture()
    let suspended = capture("late", gate)
    if cancelFirst: suspended.cancel()
    gate.fail(newException(ValueError, "stop"))
    doAssert suspended.hasError and suspended.isCancelled == cancelFirst
  doAssert released == 4
  echo "PASS: callbacks own live bindings across suspension and release them at last use"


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

  # Older Nim versions reject a generic default that refers to an
  # earlier argument, even on an ordinary, non-CPS procedure.
  when compiles(block:
    proc ordinary[T](value: T, alternate = value): T = alternate
    discard ordinary(7)
    discard ordinary("original", "override")
  ):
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

block testForwardEdges:
  # Expand a straight-line chain long enough to cross a dispatcher group.
  # A suspension or failure at any point must resume exactly once.
  type Chain = ref object
    ready, gate: CpsVoidFuture
    waitAt, visited, cleaned: int

  proc step(c: Chain): CpsVoidFuture =
    inc c.visited
    if c.visited == c.waitAt: c.gate else: c.ready

  macro expandChain(code: untyped): untyped =
    proc expand(n: NimNode): NimNode =
      result = n.copyNimNode()
      for item in n:
        if item.kind == nnkCall and item[0].eqIdent("repeatStep"):
          for i in 1 .. 36: result.add item[1][0].copyNimTree()
        else:
          result.add expand(item)
    expand(code)

  expandChain:
    proc walk(c: Chain): CpsPoll[int] {.cps.} =
      defer: inc c.cleaned
      try:
        repeatStep:
          await step(c)
      except ValueError:
        await c.ready
        return -c.visited
      return c.visited

  let ready = completedVoidFuture()
  for i in 0 .. 36:
    for mode in 0 .. 2:
      let c = Chain(ready: ready, gate: newCpsVoidFuture(), waitAt: i)
      let task = walk(c)
      if i == 0:
        doAssert task.future == nil and task.read() == 36
      else:
        doAssert task.future != nil and c.visited == i and c.cleaned == 0
        case mode
        of 0:
          c.gate.complete()
          doAssert task.read() == 36
        of 1:
          c.gate.fail(newException(ValueError, "step"))
          doAssert task.read() == -i and c.visited == i
        else:
          task.future.cancel()
          c.gate.complete()
          doAssert task.future.isCancelled and c.visited == i
      doAssert c.cleaned == 1
  echo "PASS: straight-line and suspended chains preserve state and cleanup"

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

block testReturningAggregateValues:
  type
    Labels = array[3, string]
    Data = object
      labels: Labels
      fields: seq[(string, string)]

  const example = Data(labels: ["red", "blue", "white"],
                       fields: @[("first", "one"), ("second", "two")])

  proc readyValue(): CpsFuture[Labels] {.cps.} =
    return ["red", "blue", "white"]

  proc delayedValue(gate: CpsVoidFuture): CpsFuture[Data] {.cps.} =
    await gate
    return example

  let previous = localFutureDefaultEnabled()
  for local in [true, false]:
    setLocalFutureDefault(local)
    for i in 0 ..< 3:
      doAssert readyValue().read() == example.labels
      let gate = newCpsVoidFuture()
      let answer = delayedValue(gate)
      doAssert not answer.finished
      gate.complete()
      var copy = answer.read()
      copy.fields[0][1] = "changed"
      doAssert answer.read() == example
      doAssert example.fields[0][1] == "one"
  setLocalFutureDefault(previous)
  echo "PASS: immediate and suspended returns support array and object constants"

block testImmediateAndSuspendedPoll:
  type
    Names = array[3, string]
    Saved = proc(): string {.closure.}
    Settings = object
      label: string = "initial"

  proc evaluate[T](source: CpsFuture[T], gate: CpsVoidFuture): CpsPoll[T] {.cps.} =
    let item = await source
    await gate
    return item

  proc labels(gate: CpsVoidFuture): CpsPoll[Names] {.cps.} =
    await gate
    return ["red", "green", "blue"]

  proc save(id: int, gate: CpsVoidFuture): CpsPoll[Saved] {.cps.} =
    var settings: Settings
    doAssert settings.label == "initial"
    settings.label = "item " & $id
    await gate
    return (proc(): string = settings.label)

  let previous = localFutureDefaultEnabled()
  for local in [true, false]:
    setLocalFutureDefault(local)
    let ready = completedVoidFuture()
    var saved: seq[Saved]
    for i in 0 ..< 16:
      let direct = labels(ready)
      doAssert direct.future == nil and direct.value == ["red", "green", "blue"]
      saved.add save(i, ready).value
    for i, readName in saved:
      doAssert readName() == "item " & $i
    for firstReady in [true, false]:
      for lastReady in [true, false]:
        let source = newCpsFuture[string]()
        let gate = newCpsVoidFuture()
        if firstReady: source.complete("answer")
        if lastReady: gate.complete()
        let outcome = evaluate(source, gate)
        doAssert (outcome.future == nil) == (firstReady and lastReady)
        let task = outcome.asFuture()
        doAssert task.finished == (firstReady and lastReady)
        if not firstReady: source.complete("answer")
        if not lastReady:
          doAssert not task.finished
          gate.complete()
        doAssert task.read() == "answer"
    let failure = newException(ValueError, "failed")
    doAssert evaluate(failedFuture[int](failure), ready).asFuture().getError() == failure
    let gate = newCpsVoidFuture()
    let cancelled = labels(gate).asFuture()
    cancelled.cancel()
    gate.complete()
    doAssert cancelled.isCancelled
  setLocalFutureDefault(previous)
  echo "PASS: inline results, escaping closures, errors and late completions"

block testFrameRegistration:
  # Unlike a later reactor notification, a callback inside arm can queue
  # its next step before the registering procedure has even returned.
  type Mode = enum immediate, failed, declined, declinedFailure, raised
  var queued, frame: Continuation
  var entered, cleaned: int
  proc enqueue(c: sink Continuation) {.nimcall, gcsafe.} =
    {.cast(gcsafe).}:
      doAssert queued == nil
      queued = move(c)
  proc arm(mode: Mode, c: Continuation, resume: FrameResume): CpsVoidFuture {.nimcall.} =
    doAssert c.isSuspended and not c.isRunning
    case mode
    of immediate: resume(c, nil)
    of failed: resume(c, newException(ValueError, "during registration"))
    of declined: return completedVoidFuture()
    of declinedFailure: return failedVoidFuture(newException(ValueError, "declined"))
    of raised: raise newException(ValueError, "register")
  proc active() =
    inc entered
    doAssert frame.isRunning and frame.state == csRunning
    doAssert not frame.isFinished and not frame.isSuspended
  proc perform(mode: Mode): CpsFuture[int] {.cps.} =
    try:
      await FrameWait[Mode](context: mode, arm: arm)
      active()
      return 17
    except ValueError:
      active()
      return -1
  proc resumeOne() =
    doAssert queued != nil and queued.isRunning
    frame = queued
    discard runUntilSuspend(move(queued))
  proc ordinary(first, last: CpsVoidFuture): CpsVoidFuture {.cps.} =
    await first
    active()
    await last
  proc waiting(sem: AsyncSemaphore): CpsPoll[int] {.cps.} =
    defer: inc cleaned
    await sem.acquire()
    inc entered
    sem.release()
    return 17

  let previous = mtDispatcher
  try:
    mtDispatcher = enqueue
    for mode in Mode:
      entered = 0
      let task = perform(mode)
      resumeOne()
      if mode == immediate:
        doAssert not task.finished and entered == 0
        doAssert queued == frame and not queued.isSuspended
        resumeOne()
      doAssert task.read() == (if mode in {immediate, declined}: 17 else: -1)
      doAssert entered == 1 and queued == nil
      doAssert frame.isFinished and not frame.isRunning
    for failFirst in [false, true]:
      entered = 0
      let first = newCpsVoidFuture()
      let last = newCpsVoidFuture()
      let task = ordinary(first, last)
      resumeOne()
      doAssert frame.isSuspended and not frame.isRunning
      if failFirst:
        first.fail(newException(ValueError, "first"))
        doAssert task.finished and task.getError() of ValueError and entered == 0
      else:
        first.complete()
        doAssert queued == frame and not queued.isSuspended
        resumeOne()
        doAssert frame.isSuspended and not frame.isRunning and entered == 1
        last.complete()
        if queued != nil: resumeOne()
        task.read()
      doAssert frame.isFinished and not frame.isRunning and queued == nil
    mtDispatcher = nil
    entered = 0
    for early in [false, true]:
      cleaned = 0
      let sem = newAsyncSemaphore(1)
      doAssert sem.tryAcquire()
      let task = waiting(sem).future
      doAssert task != nil and not task.finished
      let next = sem.acquire()
      if early: task.cancel()
      mtDispatcher = enqueue
      sem.release()
      mtDispatcher = nil
      if not early:
        doAssert queued != nil and not next.finished
        task.cancel()
      if queued != nil:
        frame = queued
        var trampoline = initTrampoline(move(queued))
        # One bounded step detects a replay without spinning the test.
        doAssert not trampoline.bounce()
        doAssert frame.isFinished and not frame.isRunning
      doAssert task.isCancelled and entered == 0 and cleaned == 1
      doAssert next.finished and not next.hasError and not sem.tryAcquire()
      sem.release()
      doAssert sem.availablePermits == 1
  finally:
    mtDispatcher = previous
    frame = nil
    queued = nil
  echo "PASS: registration, resume and cancelled permits have one owner"

block testCompletionDuringRegistration:
  # Cause a real future to complete just after the readiness check.
  # Registering its callback can immediately queue the next step.
  type Between = object
    source: CpsVoidFuture

  proc finished(op: Between): bool =
    result = op.source.finished
    if not result: op.source.complete()
  proc addCallback(op: Between, cb: sink proc() {.closure.}) =
    op.source.addCallback(move(cb))
  proc hasError(op: Between): bool = op.source.hasError
  proc getError(op: Between): ref CatchableError = op.source.getError()

  var scheduled: Continuation
  proc enqueue(c: sink Continuation) {.nimcall, gcsafe.} =
    {.cast(gcsafe).}:
      doAssert scheduled == nil
      scheduled = move(c)
  proc resume() =
    doAssert scheduled != nil and scheduled.fn != nil
    discard runUntilSuspend(move(scheduled))

  proc during(op: Between): CpsFuture[int] {.cps.} =
    await op
    return 17

  let previous = mtDispatcher
  mtDispatcher = enqueue
  try:
    let task = during(Between(source: newCpsVoidFuture()))
    resume()
    doAssert not task.finished
    resume()
    doAssert task.read() == 17 and scheduled == nil
  finally:
    mtDispatcher = previous
  echo "PASS: an inline callback preserves its queued resume step"

block testPollComposition:
  type Log = ref object
    order: string

  proc child(log: Log, source: CpsFuture[int]): CpsPoll[int] {.cps.} =
    log.order.add 'a'
    defer: log.order.add 'b'
    let item = await source
    return item + 1

  proc parent(log: Log, source: CpsFuture[int], gate: CpsVoidFuture): CpsPoll[int] {.cps.} =
    defer: log.order.add 'z'
    try:
      let value = await child(log, source)
      log.order.add 'c'
      await gate
      return value
    except ValueError:
      return -1

  let previous = localFutureDefaultEnabled()
  for local in [true, false]:
    setLocalFutureDefault(local)
    for suspended in [false, true]:
      for action in ["success", "failure", "cancel"]:
        let log = Log()
        let input = newCpsFuture[int]()
        let gate = newCpsVoidFuture()
        proc provide() =
          if action == "failure": input.fail(newException(ValueError, "failed"))
          else: input.complete(4)
        if not suspended: provide()
        if not suspended and action != "cancel": gate.complete()
        let result = parent(log, input, gate)
        doAssert (result.future == nil) == (not suspended and action != "cancel")
        if suspended:
          doAssert log.order == "a"
          provide()
        if action == "cancel":
          doAssert log.order == "abc"
          result.future.cancel()
          gate.complete()
          doAssert result.future.isCancelled and log.order == "abcz"
        else:
          if not gate.finished: gate.complete()
          if action == "failure":
            doAssert result.read() == -1 and log.order == "abz"
          else:
            doAssert result.read() == 5 and log.order == "abcz"
  setLocalFutureDefault(previous)
  echo "PASS: nested inline and suspended results preserve lexical cleanup"

block testDispatchOrder:
  # run and the inline entry must agree for a bound worker, a caller
  # outside the scheduler and a worker temporarily bound elsewhere.
  var scheduled: Continuation
  proc enqueue(c: sink Continuation) {.gcsafe.} =
    {.cast(gcsafe).}:
      doAssert scheduled == nil
      scheduled = move(c)
  let original = tryCurrentRuntime().runtime
  let dispatcher = mtDispatcher
  let wasWorker = isSchedulerWorker
  let workerId = currentWorkerId
  let target = newCurrentThreadRuntime()
  let other = newCurrentThreadRuntime()
  try:
    mtDispatcher = nil
    for worker in [false, true]:
      isSchedulerWorker = worker
      for matching in [false, true]:
        let bound = if matching: target else: other
        setCurrentRuntime(bound)
        for enabled in [false, true]:
          if enabled: target.continuationDispatcher = enqueue
          else: target.continuationDispatcher = nil
          let queued = enabled and not (matching and worker)
          let frame = Continuation(runtimeOwner: target)
          var entered = false
          try:
            runInlineIfLocal(frame):
              doAssert tryCurrentRuntime().runtime == target
              entered = true
              raise newException(ValueError, "owner exit")
          except ValueError:
            doAssert entered
          doAssert entered == (not queued) and scheduled == nil
          doAssert tryCurrentRuntime().runtime == bound
          discard run(frame)
          if queued: doAssert scheduled == frame
          else: doAssert scheduled == nil
          doAssert tryCurrentRuntime().runtime == bound
          scheduled = nil
  finally:
    target.continuationDispatcher = nil
    isSchedulerWorker = wasWorker
    setCurrentRuntime(original)
    currentWorkerId = workerId
    mtDispatcher = dispatcher
    scheduled = nil

block testPollRuntimeBinding:
  # No thread-local runtime is bound. The main runtime must still control
  # entry into an awaiting procedure, just as it does for a normal future.
  var scheduled: Continuation
  var seen: seq[int64]
  proc enqueue(c: sink Continuation) {.gcsafe.} =
    {.cast(gcsafe).}:
      doAssert scheduled == nil
      scheduled = move(c)
  proc identify(signal: CpsVoidFuture): CpsPoll[int64] {.cps.} =
    seen.add tryCurrentRuntime().runtimeId
    await signal
    return tryCurrentRuntime().runtimeId

  let original = mainRuntime().runtime
  let bound = tryCurrentRuntime().runtime
  let previousDispatcher = mtDispatcher
  let current = newCurrentThreadRuntime()
  let other = newCurrentThreadRuntime()
  let ready = completedVoidFuture()
  try:
    setCurrentRuntime(nil)
    mtDispatcher = nil
    setMainRuntime(current)
    let immediate = identify(ready)
    doAssert immediate.future == nil and immediate.value == current.id
    doAssert seen == @[current.id] and tryCurrentRuntime().runtime == nil
    current.continuationDispatcher = enqueue
    let queued = identify(ready)
    doAssert queued.future != nil and scheduled != nil and seen.len == 1
    discard runUntilSuspend(move(scheduled))
    doAssert queued.future.read() == current.id and seen == @[current.id, current.id]
    doAssert tryCurrentRuntime().runtime == nil
    let stopped = identify(ready)
    stopped.future.cancel()
    discard runUntilSuspend(move(scheduled))
    doAssert stopped.future.isCancelled and seen.len == 2
    setCurrentRuntime(other)
    doAssert identify(ready).value == other.id and seen[^1] == other.id
    doAssert scheduled == nil and tryCurrentRuntime().runtime == other
  finally:
    current.continuationDispatcher = nil
    setMainRuntime(original)
    setCurrentRuntime(bound)
    mtDispatcher = previousDispatcher
  echo "PASS: an inline poll honors the runtime owner and dispatcher"

block testReturnInsideResumedHandler:
  proc recover(gate: CpsVoidFuture): CpsPoll[int] {.cps.} =
    try:
      await gate
      return 1
    except ValueError:
      let answer = proc(): int =
        return 23
      return answer()
  proc ordinary(gate: CpsVoidFuture): CpsFuture[int] {.cps.} =
    try:
      await gate
      return 1
    except ValueError:
      let answer = proc(): int =
        return 23
      return answer()

  for early in [true, false]:
    let gate = newCpsVoidFuture()
    if early: gate.fail(newException(ValueError, "early"))
    let polled = recover(gate)
    let regular = ordinary(gate)
    if not early: gate.fail(newException(ValueError, "late"))
    doAssert polled.read() == 23 and regular.read() == 23
  echo "PASS: nested returns survive immediate and delayed exception handling"

block testReadyAndDelayedLargeValues:
  type Page = array[1024, int]
  proc page(n: int): Page =
    result[0] = n
    result[^1] = -n
  proc after(signal: CpsVoidFuture, n: int): CpsPoll[Page] {.cps.} =
    await signal
    return page(n)
  proc waitForPage(signal: CpsVoidFuture): CpsFuture[Page] =
    # Return from the initial caller before the suspension resolves.
    after(signal, 77).asFuture()

  let pending = newCpsVoidFuture()
  let delayed = waitForPage(pending)
  let signal = completedVoidFuture()
  for i in 1 .. 64:
    let ready = after(signal, i)
    doAssert ready.future == nil
    doAssert ready.value[0] == i and ready.value[^1] == -i
  doAssert not delayed.finished
  pending.complete()
  doAssert delayed.read() == page(77)
  echo "PASS: a ready return slot stays independent of suspended large values"

block testPollValueOwnership:
  type Message = tuple[label: string, parts: seq[int]]

  proc makeMessage(n: int): Message =
    ("part " & $n, @[n, n + 1])

  proc child(n: int, signal: CpsVoidFuture): CpsPoll[Message] {.cps.} =
    await signal
    return makeMessage(n)

  proc forward(n: int, signal: CpsVoidFuture): CpsPoll[Message] {.cps.} =
    if n > 0:
      return await child(n, signal)
    return makeMessage(0)

  proc readTwice(source: CpsPoll[Message], gate: CpsVoidFuture): CpsFuture[Message] {.cps.} =
    var first = await source
    first.label[0] = 'P'
    first.parts[0] = -1
    await gate
    let again = await source
    doAssert first.parts[0] == -1 and first.label[0] == 'P'
    doAssert again.label[0] == 'p' and again.parts[0] == 7
    return await source

  let previous = localFutureDefaultEnabled()
  for local in [true, false]:
    setLocalFutureDefault(local)
    for immediate in [true, false]:
      let signal = newCpsVoidFuture()
      if immediate: signal.complete()
      let item = forward(7, signal)
      doAssert (item.future == nil) == immediate
      let gate = newCpsVoidFuture()
      let task = readTwice(item, gate)
      if not immediate: signal.complete()
      doAssert not task.finished
      doAssert item.read() == makeMessage(7)
      gate.complete()
      doAssert task.read() == makeMessage(7) and item.read() == makeMessage(7)
  setLocalFutureDefault(previous)
  echo "PASS: forwarding a temporary leaves a named poll readable across suspension"

block testSinkReturn:
  type Message = tuple[text: string, values: seq[int]]
  var saved: proc(): Message {.closure.}
  var cleanup: Message
  var seen = 0

  proc makeMessage(id: int): Message = ("item " & $id, @[id, id + 1])

  proc typed[T](value: sink T, wait: CpsVoidFuture): CpsPoll[T] {.cps.} =
    await wait
    return value

  proc retain(value: sink Message, wait: CpsVoidFuture): CpsPoll[Message] {.cps.} =
    await wait
    saved = proc(): Message = value
    return value

  proc observe(value: sink Message, wait: CpsVoidFuture): CpsPoll[Message] {.cps.} =
    defer:
      inc seen
      cleanup = value
    await wait
    return value

  let original = makeMessage(81)
  for immediate in [true, false]:
    let signal = newCpsVoidFuture()
    if immediate: signal.complete()
    seen = 0
    let a = typed(original, signal)
    let b = retain(original, signal)
    let c = observe(original, signal)
    if not immediate: signal.complete()
    var copy = b.read()
    copy.values[0] = -1
    doAssert a.read() == original and c.read() == original
    doAssert cleanup == original and seen == 1
    doAssert saved() == makeMessage(81) and b.read() == original
    saved = nil
  let pending = newCpsVoidFuture()
  let cancelled = observe(makeMessage(25), pending)
  cancelled.future.cancel()
  pending.complete()
  doAssert cancelled.future.isCancelled and seen == 2 and cleanup == makeMessage(25)
  echo "PASS: owned input survives a captured return, cleanup and cancellation"

block testOptionalCaptures:
  proc copyValue(xs: seq[int], gate: CpsVoidFuture): CpsPoll[int] {.cps.} =
    let unused {.cpsIfUsed.} = xs
    await gate
    return xs.len

  proc keepValue(xs: seq[int], gate: CpsVoidFuture): CpsPoll[int] {.cps.} =
    let kept {.cpsIfUsed.} = xs
    await gate
    return kept[0]

  let values = @[21, 33, 54]
  let gate = newCpsVoidFuture()
  let result = keepValue(values, gate)
  gate.complete()
  doAssert result.read() == 21 and copyValue(values, gate).read() == 3
  when defined(nimAllocStats) and declared(isUniqueRef):
    let before = getAllocStats()
    for i in 0 ..< 100:
      doAssert copyValue(values, gate).read() == 3
    let noSnapshot = getAllocStats() - before
    let withCopy = getAllocStats()
    for i in 0 ..< 100:
      doAssert keepValue(values, gate).read() == 21
    let withSnapshot = getAllocStats() - withCopy
    doAssert withSnapshot.allocCount >= noSnapshot.allocCount + 100
  echo "PASS: unused optional snapshots avoid an extra copy"

block testReadyFutureLifetime:
  type Reader = proc(): string {.closure.}
  var readers: seq[Reader]
  var cleanups = 0

  proc item(id: int, gate: CpsVoidFuture, save: bool): CpsFuture[string] {.cps.} =
    defer: inc cleanups
    await gate
    let label = "value " & $id
    if save:
      readers.add (proc(): string = label)
    return label

  proc finish(gate: CpsVoidFuture): CpsVoidFuture {.cps.} =
    await gate

  let original = localFutureDefaultEnabled()
  for local in [true, false]:
    setLocalFutureDefault(local)
    cleanups = 0
    readers.setLen(0)
    let signal = newCpsVoidFuture()
    let late = item(43, signal, false)
    let cancelled = item(77, signal, false)
    cancelled.cancel()
    let ready = completedVoidFuture()
    var kept: seq[CpsFuture[string]]
    var done: seq[CpsVoidFuture]
    for id in 0 ..< 32:
      kept.add item(id, ready, id mod 2 == 0)
      done.add finish(ready)
      doAssert kept[^1].finished and done[^1].finished
      if id > 0:
        doAssert kept[^1] != kept[^2] and done[^1] != done[^2]
    doAssert not late.finished
    signal.complete()
    doAssert cancelled.isCancelled and late.read() == "value 43"
    doAssert cleanups == 34
    for i, task in kept:
      doAssert task.read() == "value " & $i
    for i, readName in readers:
      doAssert readName() == "value " & $(2 * i)
  setLocalFutureDefault(original)
  echo "PASS: public future identity, escaped closures and cancellation across ready calls"

block testDirectAwaits:
  var inputCount, returned, consumed: int
  var saved: CpsFuture[int]

  proc argument(): int =
    inc inputCount
    return 3

  proc counted(n: int, gate: CpsVoidFuture): CpsFuture[int] {.cps.} =
    defer: inc returned
    await gate
    if n < 0: raise newException(ValueError, "negative")
    return n + 4

  proc consume(n: int): CpsVoidFuture {.cps.} =
    doAssert n == 7
    inc consumed

  proc checked(gate: CpsVoidFuture): CpsVoidFuture {.cps.} =
    let n = await counted(gate = gate, n = argument())
    await consume(n)

  proc pipeline(gate: CpsVoidFuture): CpsPoll[int] {.cps.} =
    try:
      await checked(gate)
      return 1
    except ValueError as err:
      doAssert err.msg == "failed"
      return -1

  proc named(gate: CpsVoidFuture): CpsPoll[int] {.cps.} =
    let f = counted(4, gate)
    saved = f
    return await f

  proc ignored(_: int): CpsFuture[int] {.cps.} =
    return 10

  let initial = localFutureDefaultEnabled()
  for local in [true, false]:
    setLocalFutureDefault(local)
    let ready = completedVoidFuture()
    doAssert named(ready).read() == 8
    let first = saved
    doAssert named(ready).read() == 8 and saved != first
    doAssert first.read() == 8 and ignored(9).read() == 10
    doAssert checked(ready) != checked(ready)
    doAssert counted(-1, ready).getError().msg == "negative"

    let slow = newCpsVoidFuture()
    let error = newCpsVoidFuture()
    let pending = pipeline(slow)
    let stopped = pipeline(slow)
    let failed = pipeline(error)
    doAssert pending.future != nil and not pending.future.finished
    stopped.future.cancel()
    let before = consumed
    error.fail(newException(ValueError, "failed"))
    doAssert failed.read() == -1 and consumed == before
    slow.complete()
    doAssert pending.read() == 1 and stopped.future.isCancelled
    # Cancellation stops the outer activation. The operation supplied by
    # the caller still owns both inner computations until they settle.
    doAssert consumed == before + 2
    for i in 0 ..< 16: doAssert pipeline(ready).read() == 1
    let calls = inputCount
    let exits = returned
    let seen = consumed
    when defined(nimAllocStats) and declared(isUniqueRef) and not defined(cpp):
      let baseline = getAllocStats()
    for i in 0 ..< 64: doAssert pipeline(ready).read() == 1
    doAssert (inputCount, returned, consumed) == (calls + 64, exits + 64, seen + 64)
    when defined(nimAllocStats) and declared(isUniqueRef) and not defined(cpp):
      doAssert getAllocStats() - baseline == default(AllocStats)
  setLocalFutureDefault(initial)
  echo "PASS: direct, public and retained calls agree across suspension and failure"

block testDispatchedChild:
  var scheduled: Continuation
  var calls = 0
  proc enqueue(c: sink Continuation) {.nimcall, gcsafe.} =
    {.cast(gcsafe).}:
      doAssert scheduled == nil
      scheduled = move(c)
  proc child(signal: CpsVoidFuture): CpsFuture[int] {.cps.} =
    inc calls
    await signal
    return 19
  proc parent(signal: CpsVoidFuture): CpsPoll[int] {.cps.} =
    mtDispatcher = enqueue
    return await child(signal)

  let previous = mtDispatcher
  try:
    mtDispatcher = nil
    let task = parent(completedVoidFuture())
    doAssert task.future != nil and not task.future.finished
    doAssert scheduled != nil and calls == 0
    mtDispatcher = nil
    discard runUntilSuspend(move(scheduled))
    doAssert task.read() == 19 and calls == 1
  finally:
    mtDispatcher = previous
  echo "PASS: a directly awaited child honors a dispatcher installed by its parent"

block testDirectCallbackType:
  var dispatched, invoked: int
  template issue(fn, argument: untyped): untyped =
    block:
      inc dispatched
      let action = fn
      let x = argument
      var poll: CpsPoll[int]
      if x == 0: poll.value = 12
      else: poll.future = action(x)
      poll
  type
    Selected {.cpsAwaitVia: issue.} = proc(n: int): CpsFuture[int] {.closure.}
    Other = proc(n: int): CpsFuture[int] {.closure.}
  let source = newCpsFuture[int]()
  let compute: Selected = proc(n: int): CpsFuture[int] =
    inc invoked
    if n == 0: completedFuture(12) else: source
  proc immediate(action: Selected, n: int): CpsPoll[int] {.cps.} =
    let value = await action(n)
    return value + 1
  proc later(action: Selected): CpsPoll[int] {.cps.} =
    let future = action(0)
    return await future
  proc ordinary(action: Other): CpsPoll[int] {.cps.} =
    return await action(0)
  doAssert immediate(compute, 0).read() == 13
  doAssert dispatched == 1 and invoked == 0
  doAssert later(compute).read() == 12 and ordinary(compute).read() == 12
  doAssert dispatched == 1 and invoked == 2
  let pending = immediate(compute, 1)
  doAssert pending.future != nil and not pending.future.finished
  source.complete(3)
  doAssert pending.read() == 4 and dispatched == 2 and invoked == 3
  echo "PASS: only directly awaited callbacks use their type's adapter"

block testReturningAwaitedLocal:
  type Message = tuple[label: string, parts: seq[int]]
  var saved: proc(): Message {.closure.}
  var cleanup: Message

  proc direct(source: CpsFuture[Message], remember: bool): CpsPoll[Message] {.cps.} =
    var reply = await source
    reply.parts.add 3
    if remember:
      saved = proc(): Message = reply
    return reply

  proc compatible(source: CpsFuture[Message], remember: bool): CpsFuture[Message] {.cps.} =
    var reply = await source
    reply.parts.add 3
    if remember:
      saved = proc(): Message = reply
    return reply

  proc throughAdapter(source: CpsFuture[Message], remember: bool): CpsPoll[Message] {.cps.} =
    let reply = await compatible(source, remember)
    return reply

  proc observed(source: CpsFuture[Message]): CpsPoll[Message] {.cps.} =
    let reply = await source
    defer: cleanup = reply
    return reply

  proc widen(source: CpsFuture[int32]): CpsPoll[int64] {.cps.} =
    let small = await source
    return small

  let initial: Message = ("separate", @[1, 2])
  let expected: Message = ("separate", @[1, 2, 3])
  let previous = localFutureDefaultEnabled()
  for local in [true, false]:
    setLocalFutureDefault(local)
    for immediate in [true, false]:
      for remember in [true, false]:
        for paired in [true, false]:
          saved = nil
          cleanup = default(Message)
          let source = newCpsFuture[Message]()
          if immediate: source.complete(initial)
          let outp = if paired: throughAdapter(source, remember) else: direct(source, remember)
          let after = observed(source)
          if not immediate:
            doAssert outp.future != nil and not outp.future.finished
            source.complete(initial)
          var a = outp.read()
          doAssert a == expected
          a.parts[1] = -1
          a.label[0] = 'X'
          doAssert source.read() == initial and outp.read() == expected
          doAssert after.read() == initial and cleanup == initial
          if remember:
            doAssert saved != nil
            for n in 1 .. 4:
              discard direct(completedFuture((label: $n, parts: @[n])), false)
              discard throughAdapter(completedFuture((label: $n, parts: @[n])), false)
            doAssert saved() == expected
            saved = nil
          else:
            doAssert saved == nil
      let num = newCpsFuture[int32]()
      if immediate: num.complete(27'i32)
      let wide = widen(num)
      if not immediate: num.complete(27'i32)
      doAssert wide.read() == 27'i64
  setLocalFutureDefault(previous)
  echo "PASS: returning an awaited local preserves saved captures, conversions and deferred work"

when defined(c) or defined(cpp):
  block testImportedFrameField:
    # The backend knows sizeof(struct tm), the Nim VM does not.
    type NativeTime {.importc: "struct tm", header: "<time.h>".} = object
      tm_year: cint
    proc year(offset: cint, ready: CpsVoidFuture): CpsPoll[cint] {.cps.} =
      var stamp: NativeTime
      stamp.tm_year = offset
      await ready
      return stamp.tm_year

    doAssert year(122, completedVoidFuture()).read() == 122
    let gate = newCpsVoidFuture()
    let suspended = year(126, gate)
    doAssert suspended.future != nil and not suspended.future.finished
    gate.complete()
    doAssert runCps(suspended.future) == 126
    echo "PASS: CPS handles imported fields of unknown compile-time size"

block:
  # Public procedure effects are inferred from the checked implementation.
  # A forward declaration on its own would allow Exception and RootEffect.
  proc done(n: int): CpsFuture[int] {.cps.} = return n + 1
  proc notify(): CpsVoidFuture {.cps.} = discard
  proc start(n: int): CpsFuture[int] {.raises: [], tags: [].} =
    discard notify()
    done(n)
  doAssert start(6).read() == 7
  echo "PASS: Inline CPS wrappers keep their exception and side effect bounds"

echo "All CPS macro tests passed!"

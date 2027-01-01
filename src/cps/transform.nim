## CPS Transformation Macro
##
## Transforms normal Nim procedures into continuation-passing style.
## The `cps` macro rewrites a proc so that every "suspend point"
## (calls to other CPS procs via `await`) splits the body into a
## chain of continuation steps.
##
## Supports `await` inside try/except blocks: the future's error is
## re-raised inside a matching try/except so Nim handles dispatch.

import std/[atomics, macros, sets, tables, sequtils, sugar]
import ./runtime
from ./runtime {.all.} as awaitRuntime import AwaitStatus, inspectAwait, copyAwaitValue
import ./private/frame_wait
import ./private/failure_context
import ./private/worker_caches

## Expand the CPS future mode operation for the current transform.
template cpsFutureMode*(mode: untyped) {.pragma.}

## Permit an unused let capture to skip its initializer. Use this only
## for a pure snapshot that has no required effects.
template cpsIfUsed* {.pragma.}

type
  CpsFutureCtorMode = enum
    fcmLocal
    fcmShared

type
  VarInfo = object
    name: string
    typ: NimNode     # explicit type (may be nnkEmpty)
    defVal: NimNode  # default value expression (may be nnkEmpty)

  DeferredAction = proc(c: Continuation) {.nimcall.}
  SafeDeferredAction = proc(c: Continuation) {.nimcall, gcsafe.}
  DeferredState[Action] = object
    active: Atomic[int]  # Steps using the frame, or -1 after cancellation.
    watching: bool
    first: tuple[id: int, action: Action]
    stack: seq[tuple[id: int, action: Action]]

# Scratch cells are owned by one thread. Never cache the process-visible
# future or a frame that suspended, escaped, or still holds user values.
# C++ can embed nonassignable fields such as std::atomic in a frame.
# Keep the inline result path there without assigning whole objects.
const
  ReuseFrames = declared(isUniqueRef) and not defined(cpp)
  SkipLargeFrame = 2048
type FrameCleanup = enum fcUnused, fcRegistered, fcReleased
var
  freeFrames {.threadvar.}: array[32, Continuation]
  nextFrame {.threadvar.}: int
  frameCleanup {.threadvar.}: FrameCleanup

proc dropFrames() {.gcsafe, raises: [].} =
  # An earlier application shutdown hook may still call a CPS proc.
  frameCleanup = fcReleased
  reset(freeFrames)

proc frameSlot[T: Continuation](): var uint8 {.raises: [].} =
  # A hint is one byte per generated poll type, never a reference. A
  # different call may have evicted the cell, so always check its type.
  var slot {.threadvar.}: uint8
  slot

template reusableFrame(T: typedesc): bool =
  # Imported C types can have a size known only to the backend.
  # Keep the ordinary frame constructor unless the bound is provable.
  when ReuseFrames and compiles(static(sizeof(typeof(default(T)[])))):
    sizeof(typeof(default(T)[])) <= SkipLargeFrame
  else:
    false

proc acquireFrame[T: Continuation](): T {.inline.} =
  when reusableFrame(T):
    let i = int(frameSlot[T]())
    if freeFrames[i] != nil and freeFrames[i] of T:
      result = T(move(freeFrames[i]))

proc storeFrame[T: Continuation](frame: sink Continuation) =
  when reusableFrame(T):
    if isUniqueRef(frame):
      let typed {.cursor.} = T(frame)
      # Switch to an empty branch so destruction runs here. Do not retain
      # fields, or initialize values with custom defaults until their call.
      reset(typed[])
      when declared(onThreadDestruction):
        case frameCleanup
        of fcRegistered: discard
        of fcReleased: return
        of fcUnused:
          if not tryRegisterThreadCache(dropFrames):
            frameCleanup = fcReleased
            return
          frameCleanup = fcRegistered
      var i = int(frameSlot[T]())
      if freeFrames[i] != nil:
        # Recursion may have returned a different cell of this type.
        if freeFrames[i] of T: return
        i = nextFrame
        frameSlot[T]() = uint8(i)
      if i == nextFrame: nextFrame = (i + 1) mod freeFrames.len
      freeFrames[i] = move(frame)

proc finishInput[T](frame: Continuation, input: var T, reply: var CpsPoll[T]) {.inline.} =
  # An escaping closure may keep the only reference *inside* the runner.
  # Check after unwinding, with a separate reference held by its caller.
  try:
    when declared(isUniqueRef):
      if isUniqueRef(frame):
        reply.value = move(input)
        return
    reply.value = input
  except CatchableError as err:
    reply.future = failedFuture[T](err)



proc deliverPoll[T](fut: CpsFuture[T], initial: ptr CpsPoll[T], value: sink T) {.inline.} =
  if fut == nil: initial[].value = move(value)
  else: completeOwned(fut, move(value))

proc failPoll(env: auto, err: sink ref CatchableError) {.inline.} =
  if env.fut == nil:
    when env.fut is CpsVoidFuture: env.fut = failedVoidFuture(move(err))
    else: env.fut = failedFuture[typeof(read(env.fut))](move(err))
  else:
    fail(env.fut, move(err))

# Only procedures with defers carry this state. Actions are plain functions
# taking the frame explicitly, avoiding a frame -> closure -> frame cycle.
proc armDeferred(env: auto, id: int, action: auto) =
  # The first live action fits in the frame. Only overlapping scopes
  # or multiple defers need to allocate an overflow sequence.
  if env.cpsDeferred.first.action == nil:
    env.cpsDeferred.first = (id, action)
  else:
    env.cpsDeferred.stack.add (id, action)

proc drainDeferred(env: auto, first: int) =
  var failure: ref CatchableError
  while env.cpsDeferred.first.action != nil:
    let stacked = env.cpsDeferred.stack.len > 0
    let item = if stacked: env.cpsDeferred.stack[^1] else: env.cpsDeferred.first
    if item.id < first: break
    if stacked: env.cpsDeferred.stack.setLen(env.cpsDeferred.stack.len - 1)
    else: env.cpsDeferred.first.action = nil
    try:
      item.action(env)
    except CatchableError as err:
      failure = err  # The remaining outer defers must still run.
  if failure != nil:
    raise failure

proc failDeferred(env: auto, err: sink ref CatchableError) =
  var failure = move(err)
  try:
    drainDeferred(env, 0)
  except CatchableError as cleanupError:
    failure = cleanupError
  failPoll(env, move(failure))

template completeDeferred(env, value: untyped) =
  block:
    # Evaluate the return expression while its resources are still valid.
    var answer: typeof(read(env.fut)) = value
    drainDeferred(env, 0)
    completeOwned(env.fut, move(answer))

template completePoll(env, initial, value: untyped) =
  block:
    # Evaluate the result before cleanup and never move directly from a
    # literal passed by address. Resumed calls already own a future.
    var answer: typeof(read(env.fut)) = value
    when compiles(env.cpsDeferred): drainDeferred(env, 0)
    deliverPoll(env.fut, initial, move(answer))

template completePoll(env: untyped) =
  when compiles(env.cpsDeferred): drainDeferred(env, 0)
  if env.fut != nil: complete(env.fut)

template completeDeferred(env: untyped) =
  drainDeferred(env, 0)
  complete(env.fut)

proc claimCancelled(env: auto): bool {.inline.} =
  # Only an idle frame can be claimed, either by the observer or the
  # last step out. Once claimed, it cannot be entered again.
  var idle = 0
  env.fut != nil and env.fut.isCancelled and
    env.cpsDeferred.active.compareExchange(idle, -1, moAcquireRelease, moAcquire)

proc finishCancelled(env: auto) =
  try:
    drainDeferred(env, 0)
  except CatchableError:
    discard  # Cancellation is already the published outcome.

proc cancelDeferred(env: auto) =
  if claimCancelled(env): finishCancelled(env)

proc ownerCleanup(env: auto): proc() {.closure, gcsafe.} =
  # The owner executes this closure. A cancelling thread may only move
  # it into the owner's queue, after claiming the idle frame.
  result = proc() {.gcsafe.} =
    {.cast(gcsafe).}: finishCancelled(env)

proc deferredObserver(env: auto): proc() {.closure.} =
  when compiles(env.cpsWaitStop) and compileOption("threads"):
    var cleanup = ownerCleanup(env)
    result = proc() =
      if not claimCancelled(env): return
      # The first suspension may predate the first socket wait. Look up
      # its owner only after claiming the frame, never while a step runs.
      let slot {.cursor.} = env.cpsWaitStop
      if slot != nil and slot.owner != currentThreadIdentity():
        slot.post(move(cleanup))
      else:
        finishCancelled(env)
  else:
    result = proc() = cancelDeferred(env)

proc watchDeferredCancellation(env: auto) =
  # Install once, only when suspending with live cleanup actions.
  if env.cpsDeferred.watching or env.cpsDeferred.first.action == nil: return
  env.cpsDeferred.watching = true
  var stop = deferredObserver(env)
  if env.fut.isLocalFast: env.fut.addFailureCallback(move(stop))
  else: env.fut.addCallback(move(stop))

proc enterDeferred[Action](state: var DeferredState[Action]): bool =
  var active = state.active.load(moAcquire)
  while active >= 0:
    if state.active.compareExchange(active, active + 1, moAcquireRelease, moAcquire):
      return true

proc leaveDeferred[Action](state: var DeferredState[Action]): bool {.inline.} =
  # Generic callers instantiate the frame template outside this module.
  # Keep private state access here, just as on entry.
  state.active.fetchSub(1, moAcquireRelease) == 1

template withDeferredFrame(env, body, skipped, failure, reject: untyped) =
  # A step returns its frame by sink. Keep a separate owner until after
  # the finally block has released this step's claim.
  let owner = env
  if enterDeferred(owner.cpsDeferred):
    try:
      body
    except CatchableError as failure:
      reject
      owner.fn = nil
      owner.state = csFinished
    finally:
      if leaveDeferred(owner.cpsDeferred):
        cancelDeferred(owner)
  else:
    # Cleanup can claim a frame after a grant was queued. A poll can
    # return this frame to the trampoline. Retire the entry before
    # returning its permit so no later bounce can replay the step.
    owner.fn = nil
    owner.state = csFinished
    skipped

# ---- NimNode construction helpers ----

proc newIdentDefs(name: NimNode, typ = newEmptyNode(),
                  defVal = newEmptyNode()): NimNode =
  ## Shorthand for nnkIdentDefs.newTree(name, typ, defVal).
  nnkIdentDefs.newTree(name, typ, defVal)

proc frameIdent(): NimNode =
  ## Shared by a step and the callbacks it emits. The leading underscore
  ## keeps a user parameter, closure binding or template named env distinct.
  ident"_cpsFrame"

proc capturedField(name: string): NimNode =
  ## Keep user bindings separate from Continuation fields and frame metadata.
  ## A suffix preserves Nim's distinction between e.g. state and State.
  ident(name & "_cpsLocal")

type CpsCapture[T] = ref object
  value*: T

proc isFrameField(n: NimNode): bool =
  n.kind == nnkDotExpr and n[0] == frameIdent() and n[1].kind == nnkIdent

proc closeOverLocals(value: NimNode, shared: var HashSet[string]): NimNode =
  ## The frame must own a stored callback across suspension. Keep the
  ## callback's own captures independent so it cannot retain its owner.
  var refs = initOrderedTable[string, NimNode]()
  proc bindLocals(n: NimNode): NimNode =
    if n.isFrameField:
      let name = $n[1]
      if name notin refs: refs[name] = genSym(nskParam, "binding" & $refs.len)
      return newDotExpr(refs[name], ident"value")
    result = n.copyNimNode()
    for part in n: result.add bindLocals(part)
  let callback = bindLocals(value)
  if refs.len == 0: return value
  let factory = genSym(nskProc, "bindCallback")
  var params = @[ident"auto"]
  let create = newCall(factory)
  for name, binding in refs:
    shared.incl name
    params.add newIdentDefs(binding, ident"auto")
    create.add newCall(ident"_cpsCapture", newDotExpr(frameIdent(), ident(name)))
  let def = newProc(factory, params, newStmtList(callback))
  nnkBlockStmt.newTree(newEmptyNode(), newStmtList(def, create))

proc accessCaptures(n: NimNode, shared: HashSet[string]): NimNode =
  ## Rewrite only after every step has contributed its captured names.
  if n.kind == nnkCall and n.len == 2 and n[0].eqIdent("_cpsCapture"):
    return n[1]
  if n.isFrameField and $n[1] in shared:
    return newDotExpr(n, ident"value")
  result = n.copyNimNode()
  for part in n: result.add accessCaptures(part, shared)

proc toStmtList(nodes: NimNode): NimNode =
  ## Copy all children of a NimNode into a fresh StmtList.
  result = newStmtList()
  for child in nodes:
    result.add child.copyNimTree()

iterator identDefNames(def: NimNode): NimNode =
  ## Yield the name nodes of an nnkIdentDefs (skipping type and default value).
  ## In `x, y: int = 0`, yields `x` and `y`.
  for j in 0 ..< def.len - 2:
    yield def[j]

proc bindingName(n: NimNode): string =
  if n.kind == nnkPragmaExpr: $n[0] else: $n

proc newVarDecl(name: NimNode, typ = newEmptyNode(),
                defVal = newEmptyNode()): NimNode =
  ## Shorthand for `var name: typ = defVal` as a statement.
  nnkVarSection.newTree(newIdentDefs(name, typ, defVal))

proc isAwaitCall(n: NimNode): bool =
  n.kind in {nnkCall, nnkCommand} and n[0].kind == nnkIdent and $n[0] == "await"

proc isFormatLiteral(n: NimNode): bool =
  if n.kind == nnkCall and n[0].eqIdent("_cpsFormat"): return true
  if n.kind notin {nnkCallStrLit, nnkCall, nnkCommand, nnkPrefix} or
      n.len != 2 or n[1].kind notin {nnkStrLit, nnkRStrLit, nnkTripleStrLit}:
    return false
  if n.kind == nnkPrefix: return n[0].eqIdent("&")
  n[0].eqIdent("fmt") or (n[0].kind == nnkDotExpr and
    n[0][0].eqIdent("strformat") and n[0][1].eqIdent("fmt"))

proc scopedFormat(n: NimNode, names: HashSet[string], inferTypes = false,
                  aliases = default(Table[string, NimNode])): NimNode =
  ## strformat parses its expressions after CPS has moved locals into the
  ## frame. Supply lexical names without parsing the pattern or copying data.
  let bound = n[0].eqIdent("_cpsFormat")
  let original = if bound: n[1] else: n
  if inferTypes:
    # The frame type is defined before any of the values exist. Resolve
    # the same literal formatter with no substitutions for typeof only.
    result = original.copyNimTree()
    result[1].strVal = ""
    return
  if aliases.len > 0:
    # Block binding passes run inside out, before the final field map exists.
    result = if bound: n.copyNimTree() else: newCall(ident"_cpsFormat", original)
    for name in names:
      result.add nnkExprEqExpr.newTree(ident(name), aliases[name])
    return
  if names.len == 0 and not bound: return n
  var fields: Table[string, NimNode]
  for name in names:
    if name[0] != '_': fields[name] = ident(name)
  if bound:
    for i in countdown(n.len - 1, 2):
      fields[$n[i][0]] = n[i][1]
  let envId = frameIdent()
  var scope = newStmtList()
  for name, binding in fields:
    let local = ident(name)
    let field = capturedField($binding)
    scope.add quote do:
      template `local`: untyped {.used.} = `envId`.`field`
  scope.add original
  nnkBlockStmt.newTree(newEmptyNode(), scope)

proc isDirectAwaitStmt(s: NimNode): bool =
  ## Check if a statement is a top-level await pattern (not nested).
  s.isAwaitCall or
    (s.kind in {nnkLetSection, nnkVarSection} and
     s[0].kind == nnkIdentDefs and s[0][^1].isAwaitCall) or
    (s.kind == nnkDiscardStmt and s[0].isAwaitCall) or
    (s.kind == nnkAsgn and s[0].kind == nnkIdent and s[1].isAwaitCall)

proc hasNestedAwait(n: NimNode): bool =
  ## Check if any descendant node is an await call.
  n.isAwaitCall or n.anyIt(hasNestedAwait(it))

proc bindBlockBreaks(n, label: NimNode, id: int, used: var bool,
                     innermost = true): NimNode =
  ## Resolve breaks before splitting a block across multiple step procs.
  ## Nested loops own their unlabelled breaks, but may exit a named block.
  case n.kind
  of nnkProcDef, nnkFuncDef, nnkLambda, nnkDo, nnkIteratorDef,
     nnkTemplateDef, nnkMacroDef:
    return n
  of nnkBreakStmt:
    if (n[0].kind == nnkEmpty and innermost) or
        (label.kind != nnkEmpty and n[0].eqIdent(label)):
      used = true
      return newCall(ident"_cpsBlockJump", newLit(id))
    return n
  of nnkBlockStmt:
    if label.kind == nnkEmpty or n[0].eqIdent(label): return n
  else: discard
  let direct = innermost and n.kind notin {nnkWhileStmt, nnkForStmt, nnkBlockStmt}
  result = n.copyNimNode()
  for child in n:
    result.add bindBlockBreaks(child, label, id, used, direct)

proc hasHandlerJump(n: NimNode): bool =
  n.kind in {nnkBreakStmt, nnkContinueStmt} or
    (n.kind == nnkCall and n[0].eqIdent("_cpsBlockJump")) or
    n.anyIt(hasHandlerJump(it))

proc liftAwaitInBody(body: NimNode): NimNode
var tryFinallyCounter {.compileTime.}: int = 0

proc findUnsupportedTryFinallyControl(n: NimNode): NimNode =
  ## Find unsupported control transfer inside transformed try/finally code.
  case n.kind
  of nnkProcDef, nnkFuncDef, nnkLambda, nnkDo:
    return nil
  of nnkReturnStmt, nnkBreakStmt, nnkContinueStmt:
    return n
  else:
    for child in n:
      let bad = findUnsupportedTryFinallyControl(child)
      if bad != nil:
        return bad
  return nil

proc findUnsafeTryFinallyProtectedControl(n: NimNode; inLoop = false): NimNode =
  ## Find control transfer that can escape the lowered protected body and
  ## bypass appended finally statements.
  case n.kind
  of nnkProcDef, nnkFuncDef, nnkLambda, nnkDo:
    return nil
  of nnkReturnStmt:
    return n
  of nnkBreakStmt:
    if n.len > 0 and n[0].kind != nnkEmpty:
      return n
    if not inLoop:
      return n
    return nil
  of nnkContinueStmt:
    if not inLoop:
      return n
    return nil
  else:
    let nextInLoop = inLoop or n.kind in {nnkWhileStmt, nnkForStmt}
    for child in n:
      let bad = findUnsafeTryFinallyProtectedControl(child, nextInLoop)
      if bad != nil:
        return bad
  return nil

proc lowerTryFinallyStmt(s: NimNode): NimNode =
  ## Scope synchronous cleanup across suspension. A finally that itself
  ## awaits needs the explicit exception and continuation path below.
  expectKind s, nnkTryStmt

  var finallyBody: NimNode = nil
  var elseBody: NimNode = nil
  let liftedTryBody = liftAwaitInBody(s[0])
  var innerExcepts: seq[NimNode]

  for i in 1 ..< s.len:
    let branch = s[i]
    case branch.kind
    of nnkExceptBranch:
      var newExcept = nnkExceptBranch.newTree()
      for j in 0 ..< branch.len - 1:
        newExcept.add branch[j].copyNimTree()
      newExcept.add liftAwaitInBody(branch[^1])
      innerExcepts.add newExcept
    of nnkElse:
      if elseBody != nil:
        error("Unsupported CPS try/finally: multiple else branches", branch)
      elseBody = liftAwaitInBody(branch[0])
    of nnkFinally:
      if finallyBody != nil:
        error("Unsupported CPS try/finally: multiple finally branches", branch)
      finallyBody = branch[0]
    else:
      error("Unsupported CPS try/finally branch kind: " & $branch.kind, branch)

  var innerTryBody = liftedTryBody.toStmtList()
  var elseFlagSym: NimNode = nil
  if elseBody != nil:
    let elseId = $tryFinallyCounter
    elseFlagSym = ident("_cpsTryElseRan_" & elseId)
    innerTryBody.add newAssignment(elseFlagSym, newLit(true))

  # Build the core body: either raw stmts or wrapped in try/except
  proc buildCoreBody(): NimNode =
    if innerExcepts.len > 0:
      result = nnkTryStmt.newTree(innerTryBody)
      for eb in innerExcepts:
        result.add eb.copyNimTree()
    else:
      result = innerTryBody.toStmtList()

  # Wrap a body node in a StmtList with else-guard var decl + if check.
  # Always returns a StmtList for use as a try body.
  proc wrapWithElseGuard(body: NimNode): NimNode =
    result = newStmtList()
    if elseBody != nil:
      result.add newVarDecl(elseFlagSym.copyNimTree(), ident"bool", newLit(false))
    if body.kind == nnkStmtList:
      for s in body: result.add s
    else:
      result.add body
    if elseBody != nil:
      result.add nnkIfStmt.newTree(
        nnkElifBranch.newTree(elseFlagSym.copyNimTree(), elseBody.copyNimTree()))

  if finallyBody == nil:
    return wrapWithElseGuard(buildCoreBody())

  var protectedBody = wrapWithElseGuard(buildCoreBody())

  let badFinally = findUnsupportedTryFinallyControl(finallyBody)
  if badFinally != nil:
    error("Unsupported CPS try/finally control transfer: return/break/continue inside finally is not supported", badFinally)

  # Return is never safe in lowered protected bodies. break/continue are only
  # safe when they target loops nested inside the protected body.
  let badTryBody = findUnsafeTryFinallyProtectedControl(protectedBody)
  if badTryBody != nil:
    if not hasNestedAwait(s):
      # No suspension here. Keep the native finally around the guarded
      # return, just as for a lock template expanded after this macro.
      return newStmtList(s)
    error("Unsupported CPS try/finally control transfer: return or escaping break/continue inside try/except/else body is not supported", badTryBody)

  let finallyId = $tryFinallyCounter
  inc tryFinallyCounter
  if hasNestedAwait(protectedBody) and not hasNestedAwait(finallyBody):
    # Cancellation can discard the continuation following the protected
    # body. Arm cleanup on entry so the frame still owns it in that case.
    # The block drains only this scope before subsequent statements run.
    protectedBody.insert(0, nnkDefer.newTree(finallyBody.copyNimTree()))
    return newStmtList(nnkBlockStmt.newTree(newEmptyNode(), protectedBody))

  let liftedFinally = liftAwaitInBody(finallyBody)
  let hadExcSym = ident("_cpsFinallyHadExc_" & finallyId)
  let excSym = ident("_cpsFinallyExc_" & finallyId)
  let caughtSym = ident("_cpsFinallyCaught_" & finallyId)

  result = newStmtList()
  result.add newVarDecl(hadExcSym, ident"bool", newLit(false))
  result.add newVarDecl(excSym, nnkRefTy.newTree(ident"CatchableError"), newNilLit())

  var tryNode = nnkTryStmt.newTree(protectedBody)

  var catchBody = newStmtList()
  catchBody.add newAssignment(hadExcSym, newLit(true))
  catchBody.add newAssignment(excSym, caughtSym)
  tryNode.add nnkExceptBranch.newTree(
    nnkInfix.newTree(ident"as", ident"CatchableError", caughtSym),
    catchBody
  )
  result.add tryNode

  for fs in liftedFinally:
    result.add fs.copyNimTree()

  result.add nnkIfStmt.newTree(
    nnkElifBranch.newTree(
      hadExcSym.copyNimTree(),
      newStmtList(nnkRaiseStmt.newTree(excSym.copyNimTree()))
    )
  )
  return result

var liftAwaitCounter {.compileTime.}: int = 0

proc isControlTransferStmt(n: NimNode): bool =
  n.kind in {nnkReturnStmt, nnkBreakStmt, nnkContinueStmt, nnkRaiseStmt}

proc desugarAwaitTryExprBinding(s: NimNode): seq[NimNode] =
  ## Rewrites:
  ##   let x = try: ... except: ...
  ## into:
  ##   var _tmp: T
  ##   try: _tmp = ...
  ##   except: ...
  ##   let x = _tmp
  ##
  ## This preserves try/except semantics while making awaits visible to the
  ## CPS splitter as top-level await statements inside a try block.
  if s.kind notin {nnkLetSection, nnkVarSection} or s.len != 1:
    return @[]
  let def = s[0]
  if def.kind != nnkIdentDefs or def.len < 3:
    return @[]
  let rhs = def[^1]
  if rhs.kind != nnkTryStmt or not hasNestedAwait(rhs):
    return @[]
  if def.len != 3:
    error("CPS macro does not support multi-binding let/var with await in try expression; split declarations", s)

  let tryBody = rhs[0]
  if tryBody.kind != nnkStmtList or tryBody.len == 0:
    error("CPS macro requires non-empty try body for await try-expression binding", rhs)

  let tryValue = tryBody[^1]
  var tmpType: NimNode
  if def[1].kind != nnkEmpty:
    tmpType = def[1].copyNimTree()
  else:
    if isControlTransferStmt(tryValue):
      error("CPS macro cannot infer type for await try-expression binding whose try body ends with control transfer; add an explicit type", s)
    if tryValue.isAwaitCall:
      tmpType = nnkCall.newTree(
        ident"typeof",
        nnkCall.newTree(ident"read", tryValue[1].copyNimTree())
      )
    else:
      tmpType = nnkCall.newTree(ident"typeof", tryValue.copyNimTree())

  let tmpName = ident("_cpsTryExprTmp_" & $liftAwaitCounter)
  inc liftAwaitCounter

  proc assignOrKeep(tmp: NimNode, n: NimNode): NimNode =
    if isControlTransferStmt(n):
      n.copyNimTree()
    else:
      nnkAsgn.newTree(tmp.copyNimTree(), n.copyNimTree())

  proc rewriteLastToAssign(body: NimNode): NimNode =
    ## Copy a branch body, replacing the last expression with an assignment to tmpName.
    result = newStmtList()
    if body.kind == nnkStmtList and body.len > 0:
      for j in 0 ..< body.len - 1:
        result.add body[j].copyNimTree()
      result.add assignOrKeep(tmpName, body[^1])
    elif body.kind != nnkStmtList:
      result.add assignOrKeep(tmpName, body)

  var rewrittenTry = nnkTryStmt.newTree(rewriteLastToAssign(tryBody))
  for i in 1 ..< rhs.len:
    let branch = rhs[i]
    case branch.kind
    of nnkExceptBranch:
      var eb = nnkExceptBranch.newTree()
      for j in 0 ..< branch.len - 1:
        eb.add branch[j].copyNimTree()
      eb.add rewriteLastToAssign(branch[^1])
      rewrittenTry.add eb
    of nnkElse:
      rewrittenTry.add nnkElse.newTree(rewriteLastToAssign(branch[0]))
    else:
      rewrittenTry.add branch.copyNimTree()

  let tmpDecl = newVarDecl(tmpName.copyNimTree(),
                           defVal = nnkCall.newTree(ident"default", tmpType.copyNimTree()))
  let bindingKind = if s.kind == nnkLetSection: nnkLetSection else: nnkVarSection
  let finalBinding = bindingKind.newTree(
    newIdentDefs(def[0].copyNimTree(), def[1].copyNimTree(), tmpName.copyNimTree()))

  result = @[tmpDecl, rewrittenTry, finalBinding]

proc liftAwaitArgs(n: NimNode, lifted: var seq[NimNode]): NimNode

macro needsRightOperand(expression: typed): untyped =
  ## Resolve the operator after env field types are available. Only Nim's
  ## built-in boolean operators short-circuit. Integer and user-defined
  ## operators with the same spelling still evaluate both operands.
  result = newLit(true)
  if expression.kind != nnkInfix or expression[0].kind != nnkSym:
    return
  let impl = expression[0].getImpl()
  if impl.kind notin {nnkProcDef, nnkFuncDef}: return
  for pragma in impl.pragma:
    if pragma.kind == nnkExprColonExpr and pragma[0].eqIdent("magic"):
      case pragma[1].strVal
      of "And": return expression[1]
      of "Or": return newCall(bindSym"not", expression[1])
      else: discard

proc liftConditionalExpr(n: NimNode, lifted: var seq[NimNode]): NimNode =
  ## Evaluate the selector once, then run each branch's lifts only on that
  ## path. Keep the final values in an expression so Nim still infers their
  ## common type, including for mixed synchronous and asynchronous arms.
  let selected = ident("_cpsBranch_" & $liftAwaitCounter)
  inc liftAwaitCounter
  let isCase = n.kind == nnkCaseStmt
  var selector = if isCase: nnkCaseStmt.newTree(liftAwaitArgs(n[0], lifted))
                 else: nnkIfExpr.newTree()
  var dispatch = nnkIfStmt.newTree()
  result = nnkIfExpr.newTree()
  for i in ord(isCase) ..< n.len:
    let branch = n[i]
    var body = branch[^1]
    let index = newLit(i)
    let arm = newStmtList(index)
    if branch.kind == nnkOfBranch:
      var pattern = branch.copyNimTree()
      pattern[^1] = arm
      selector.add pattern
    elif branch.kind in {nnkElse, nnkElseExpr}:
      selector.add (if isCase: nnkElse else: nnkElseExpr).newTree(arm)
    elif i > 0 and hasNestedAwait(branch[0]):
      # An awaited elif guard must itself be conditional on previous guards.
      # Evaluate the remaining chain inside the fallback branch.
      selector.add (if isCase: nnkElse else: nnkElseExpr).newTree(arm)
      body = nnkIfExpr.newTree()
      for j in i ..< n.len:
        body.add n[j]
    else:
      selector.add (if isCase: nnkElifBranch else: nnkElifExpr).newTree(
        liftAwaitArgs(branch[0], lifted), arm)

    var pre = newStmtList()
    if body.kind in {nnkStmtList, nnkStmtListExpr} and body.len > 0:
      for j in 0 ..< body.len - 1:
        pre.add body[j]
      pre = liftAwaitInBody(pre)
      body = body[^1]
    var localLifts: seq[NimNode]
    let value = liftAwaitArgs(body, localLifts)
    for stmt in localLifts:
      pre.add stmt
    if isCase and n.len == 2:
      # A single exhaustive pattern still evaluates its selector.
      lifted.add nnkDiscardStmt.newTree(selector)
      for stmt in pre:
        lifted.add stmt
      return value
    if pre.len == 0:
      pre.add nnkDiscardStmt.newTree(newEmptyNode())
    if i == n.len - 1 or selector[^1].kind in {nnkElse, nnkElseExpr}:
      dispatch.add nnkElse.newTree(pre)
      result.add nnkElseExpr.newTree(newStmtList(value))
      break
    let matches = nnkInfix.newTree(ident"==", selected, index)
    dispatch.add nnkElifBranch.newTree(matches, pre)
    result.add nnkElifExpr.newTree(matches.copyNimTree(), newStmtList(value))

  lifted.add nnkLetSection.newTree(newIdentDefs(selected, defVal = selector))
  lifted.add dispatch

proc liftAwaitArgs(n: NimNode, lifted: var seq[NimNode]): NimNode =
  ## Recursively walk an expression and lift any `await` calls that appear
  ## as arguments to other calls into preceding `let` statements.
  ## Returns the rewritten expression with awaits replaced by temp idents.
  ## Does NOT lift top-level awaits (those are handled by splitStmtForAwait).
  if n.isAwaitCall:
    # Finish any nested arguments before starting their enclosing future.
    let awaited = n.copyNimTree()
    if hasNestedAwait(n[1]):
      awaited[1] = liftAwaitArgs(n[1], lifted)
    let tmpName = ident("_cpsAwaitArg_" & $liftAwaitCounter)
    inc liftAwaitCounter
    lifted.add nnkLetSection.newTree(
      newIdentDefs(tmpName, defVal = awaited)
    )
    return tmpName
  if n.kind == nnkInfix and n.len == 3 and
      (n[0].eqIdent("and") or n[0].eqIdent("or")) and hasNestedAwait(n[2]):
    # Snapshot the left operand once, before the right side can suspend.
    let left = ident("_cpsLeft_" & $liftAwaitCounter)
    inc liftAwaitCounter
    let leftValue = liftAwaitArgs(n[1], lifted)
    lifted.add nnkLetSection.newTree(newIdentDefs(left, defVal = leftValue))
    var pending: seq[NimNode]
    let right = liftAwaitArgs(n[2], pending)
    result = nnkInfix.newTree(n[0].copyNimTree(), left, right)
    if pending.len > 0:
      let condition = newCall(bindSym"needsRightOperand", result.copyNimTree())
      lifted.add nnkIfStmt.newTree(
        nnkElifBranch.newTree(condition, newStmtList(pending)))
    return
  case n.kind
  of nnkProcDef, nnkFuncDef, nnkLambda, nnkDo:
    return n.copyNimTree()  # Don't descend into nested procs
  of nnkIfExpr, nnkIfStmt, nnkCaseStmt:
    if hasNestedAwait(n):
      return liftConditionalExpr(n, lifted)
    return n.copyNimTree()
  else:
    result = n.copyNimNode()
    for child in n:
      result.add liftAwaitArgs(child, lifted)

proc liftAwaitInStmt(s: NimNode): seq[NimNode] =
  ## If a statement has await calls nested inside call arguments (not at
  ## the top level), hoist them into preceding let statements.
  ## Returns one or more statements (the lifts + the rewritten original).

  if s.kind in {nnkLetSection, nnkVarSection}:
    # Each initializer runs in source order. The splitter consumes one
    # declaration at a time, including those after the first suspension.
    if s.len > 1 and hasNestedAwait(s):
      for definition in s:
        result.add liftAwaitInStmt(s.kind.newTree(definition))
      return
    if s.len == 1 and s[0].kind == nnkIdentDefs and s[0].len > 3 and
        hasNestedAwait(s):
      # Nim evaluates a shared initializer separately for every name.
      for name in s[0].identDefNames:
        result.add liftAwaitInStmt(s.kind.newTree(
          newIdentDefs(name, s[0][^2], s[0][^1].copyNimTree())))
      return
    if s.len == 1 and s[0].kind == nnkVarTuple and hasNestedAwait(s):
      # Evaluate the future once, then give each binding its own env field.
      let tupleValue = ident("_cpsTuple_" & $liftAwaitCounter)
      inc liftAwaitCounter
      let source = nnkLetSection.newTree(newIdentDefs(tupleValue, defVal = s[0][^1]))
      result = liftAwaitInStmt(source)
      proc unpack(binding, value: NimNode, output: var seq[NimNode]) =
        if binding.kind == nnkVarTuple:
          for i in 0 ..< binding.len - 2:
            unpack(binding[i], nnkBracketExpr.newTree(value, newLit(i)), output)
        elif not binding.eqIdent("_"):
          output.add s.kind.newTree(newIdentDefs(binding, defVal = value))
      unpack(s[0], tupleValue, result)
      return

  let desugaredTryBinding = desugarAwaitTryExprBinding(s)
  if desugaredTryBinding.len > 0:
    return desugaredTryBinding

  # Leave the outer await in place for splitStmtForAwait, lifting only
  # its arguments. The outer future may be void or have an explicit type.
  if isDirectAwaitStmt(s) or (s.kind == nnkReturnStmt and s[0].isAwaitCall):
    template directAwait(stmt: NimNode): NimNode =
      (if stmt.isAwaitCall: stmt
       elif stmt.kind in {nnkLetSection, nnkVarSection}: stmt[0][^1]
       else: stmt[^1])
    let operand = directAwait(s)[1]
    if hasNestedAwait(operand):
      let updated = s.copyNimTree()
      directAwait(updated)[1] = liftAwaitArgs(operand, result)
      result.add updated
      return
    return @[s]

  # Check if there's a nested await that needs lifting
  if not hasNestedAwait(s):
    return @[s]

  var lifted: seq[NimNode]
  let rewritten = liftAwaitArgs(s, lifted)
  if lifted.len > 0:
    result = lifted
    result.add rewritten
  else:
    result = @[s]

proc liftAwaitInBody(body: NimNode): NimNode =
  ## Pre-process a statement list, lifting nested await-in-argument calls.
  ## Recurses into if/while/for/try bodies.
  result = newStmtList()
  for s in body:
    case s.kind
    of nnkDefer:
      if hasNestedAwait(s):
        error("CPS defer bodies must be synchronous", s)
      result.add s
    of nnkIfStmt:
      var newIf = nnkIfStmt.newTree()
      for i, branch in s.pairs:
        if branch.kind == nnkElifBranch:
          if i > 0 and hasNestedAwait(branch[0]):
            var tail = nnkIfStmt.newTree()
            for j in i ..< s.len:
              tail.add s[j]
            newIf.add nnkElse.newTree(liftAwaitInBody(newStmtList(tail)))
            break
          var guards: seq[NimNode]
          let condition = liftAwaitArgs(branch[0], guards)
          for guard in guards:
            result.add guard
          newIf.add nnkElifBranch.newTree(
            condition,
            liftAwaitInBody(branch[1])
          )
        elif branch.kind == nnkElse:
          newIf.add nnkElse.newTree(liftAwaitInBody(branch[0]))
        else:
          newIf.add branch.copyNimTree()
      result.add newIf
    of nnkWhileStmt:
      if hasNestedAwait(s[0]):
        # A guard with an await must be re-evaluated at each loop entry,
        # including after a continue.
        let stop = nnkIfStmt.newTree(nnkElifBranch.newTree(
          newCall(bindSym"not", s[0]), newStmtList(nnkBreakStmt.newTree(newEmptyNode()))))
        var loopBody = newStmtList(stop)
        for stmt in s[1]:
          loopBody.add stmt
        result.add nnkWhileStmt.newTree(newLit(true), liftAwaitInBody(loopBody))
      else:
        result.add nnkWhileStmt.newTree(s[0].copyNimTree(), liftAwaitInBody(s[1]))
    of nnkForStmt:
      var newFor = nnkForStmt.newTree()
      for i in 0 ..< s.len - 1:
        newFor.add s[i].copyNimTree()
      newFor.add liftAwaitInBody(s[^1])
      result.add newFor
    of nnkTryStmt:
      let hasFinally = s.anyIt(it.kind == nnkFinally)
      if hasFinally:
        let loweredTry = lowerTryFinallyStmt(s)
        for loweredStmt in loweredTry:
          result.add loweredStmt
        continue

      var newTry = nnkTryStmt.newTree()
      newTry.add liftAwaitInBody(s[0])
      for i in 1 ..< s.len:
        let branch = s[i]
        if branch.kind == nnkExceptBranch:
          var newExcept = nnkExceptBranch.newTree()
          for j in 0 ..< branch.len - 1:
            newExcept.add branch[j].copyNimTree()
          newExcept.add liftAwaitInBody(branch[^1])
          newTry.add newExcept
        elif branch.kind == nnkElse:
          newTry.add nnkElse.newTree(liftAwaitInBody(branch[0]))
        else:
          newTry.add branch.copyNimTree()
      result.add newTry
    of nnkBlockStmt:
      result.add nnkBlockStmt.newTree(
        s[0].copyNimTree(),
        liftAwaitInBody(s[1])
      )
    of nnkCaseStmt:
      var key = s[0].copyNimTree()
      if key.kind notin {nnkIdent, nnkSym} and hasNestedAwait(s):
        # The splitter expands case into comparisons. Do not re-evaluate
        # a selector with side effects for every candidate pattern.
        var guards: seq[NimNode]
        let value = liftAwaitArgs(key, guards)
        for guard in guards:
          result.add guard
        key = ident("_cpsCaseKey_" & $liftAwaitCounter)
        inc liftAwaitCounter
        result.add nnkLetSection.newTree(newIdentDefs(key, defVal = value))
      var newCase = nnkCaseStmt.newTree(key)
      for i in 1 ..< s.len:
        let branch = s[i]
        if branch.kind == nnkOfBranch:
          var newOf = nnkOfBranch.newTree()
          for j in 0 ..< branch.len - 1:
            newOf.add branch[j].copyNimTree()
          newOf.add liftAwaitInBody(branch[^1])
          newCase.add newOf
        elif branch.kind == nnkElse:
          newCase.add nnkElse.newTree(liftAwaitInBody(branch[0]))
        elif branch.kind == nnkElifBranch:
          newCase.add nnkElifBranch.newTree(
            branch[0].copyNimTree(),
            liftAwaitInBody(branch[1]))
        else:
          newCase.add branch.copyNimTree()
      result.add newCase
    else:
      let expanded = liftAwaitInStmt(s)
      for e in expanded:
        result.add e

proc getContainerExpr(iterExpr: NimNode): NimNode =
  ## Unwrap items/pairs/mitems/mpairs wrappers to get the underlying container.
  if iterExpr.kind == nnkCall and iterExpr.len == 2:
    if $iterExpr[0] in ["items", "mitems", "pairs", "mpairs"]:
      return iterExpr[1]
  if iterExpr.kind == nnkDotExpr:
    if $iterExpr[1] in ["items", "mitems", "pairs", "mpairs"]:
      return iterExpr[0]
  return iterExpr

proc desugarRangeFor(loopVar, startVal, endVal, body: NimNode,
                     offsetOp, breakCmpOp, stepCmd: string): NimNode =
  ## Common helper for range-based for-loop desugaring.
  ## Generates: var _cpsEnd = endVal; var loopVar = startVal ± 1; while true: step; if cmp: break; <body>
  let endVar = ident("_cpsEnd_" & $loopVar)
  result = newStmtList()
  result.add newVarDecl(endVar, defVal = endVal.copyNimTree())
  result.add newVarDecl(loopVar.copyNimTree(), defVal =
    nnkInfix.newTree(ident(offsetOp), startVal.copyNimTree(), newIntLitNode(1)))
  var whileBody = newStmtList()
  whileBody.add nnkCommand.newTree(ident(stepCmd), loopVar.copyNimTree())
  whileBody.add nnkIfStmt.newTree(
    nnkElifBranch.newTree(
      nnkInfix.newTree(ident(breakCmpOp), loopVar.copyNimTree(), endVar.copyNimTree()),
      newStmtList(nnkBreakStmt.newTree(newEmptyNode()))))
  for s in body:
    whileBody.add s.copyNimTree()
  result.add nnkWhileStmt.newTree(ident"true", whileBody)

proc desugarFor(forStmt: NimNode): NimNode =
  ## Desugar range-based `for` into `var + while true + inc/break` for CPS splitting.
  ## The increment is placed at the TOP of the loop body so that `continue`
  ## does not skip it (classic pre-increment desugaring).
  ##
  ## Supports: for i in a..<b, for i in a..b, for i in countdown(b, a)
  ## Returns a stmtList of the desugared code, or nil if unsupported.
  expectKind forStmt, nnkForStmt
  let loopVar = forStmt[0]
  let iterExpr = forStmt[^2]
  let body = forStmt[^1]

  # for i in a ..< b
  if iterExpr.kind == nnkInfix and $iterExpr[0] == "..<":
    return desugarRangeFor(loopVar, iterExpr[1], iterExpr[2], body, "-", ">=", "inc")

  # for i in a .. b
  if iterExpr.kind == nnkInfix and $iterExpr[0] == "..":
    return desugarRangeFor(loopVar, iterExpr[1], iterExpr[2], body, "-", ">", "inc")

  # for i in countdown(b, a) — startVal is high, endVal is low
  if iterExpr.kind == nnkCall and $iterExpr[0] == "countdown" and iterExpr.len >= 3:
    return desugarRangeFor(loopVar, iterExpr[1], iterExpr[2], body, "+", "<", "dec")

  # Fallback: iterable container (seq, array, string)
  let numVars = forStmt.len - 2
  let containerExpr = getContainerExpr(iterExpr)
  if numVars notin {1, 2}:
    return nil

  # Name used for internal variable naming (element var name)
  let elemName = if numVars == 2: $forStmt[1] else: $forStmt[0]
  let contVar = ident("_cpsCont_" & elemName)
  let idxVar = ident("_cpsForIdx_" & elemName)

  result = newStmtList()
  result.add newVarDecl(contVar, defVal = containerExpr.copyNimTree())
  result.add newVarDecl(idxVar, defVal = newIntLitNode(-1))

  var whileBody = newStmtList()
  whileBody.add nnkCommand.newTree(ident"inc", idxVar.copyNimTree())
  whileBody.add nnkIfStmt.newTree(
    nnkElifBranch.newTree(
      nnkInfix.newTree(ident">=", idxVar.copyNimTree(),
        nnkCall.newTree(ident"len", contVar.copyNimTree())),
      newStmtList(nnkBreakStmt.newTree(newEmptyNode()))))
  if numVars == 2:
    whileBody.add newVarDecl(forStmt[0].copyNimTree(), defVal = idxVar.copyNimTree())
  let elemVar = if numVars == 2: forStmt[1] else: forStmt[0]
  whileBody.add newVarDecl(elemVar.copyNimTree(), defVal =
    nnkBracketExpr.newTree(contVar.copyNimTree(), idxVar.copyNimTree()))
  for s in body:
    whileBody.add s.copyNimTree()
  result.add nnkWhileStmt.newTree(ident"true", whileBody)

type
  ExceptBranch = object
    types: seq[NimNode]  # exception types (empty seq = bare except)
    asVar: string        # "as" variable name (empty = none)
    body: NimNode        # handler body (nnkStmtList)
    hasAwait: bool              # handler body contains await
    handlerContStartIdx: int    # first continuation segment for handler (-1 if no await)
    handlerContCount: int       # number of continuation segments for handler

proc extractExceptBranches(tryStmt: NimNode): seq[ExceptBranch] =
  ## Extract except branches from a nnkTryStmt node.
  for i in 1 ..< tryStmt.len:
    let branch = tryStmt[i]
    if branch.kind == nnkExceptBranch:
      var eb: ExceptBranch
      eb.body = branch[^1]
      for j in 0 ..< branch.len - 1:
        let expr = branch[j]
        if expr.kind == nnkInfix and $expr[0] == "as":
          eb.types.add expr[1]
          eb.asVar = $expr[2]
        else:
          eb.types.add expr
      result.add eb

proc handlerBinding(branch: ExceptBranch): string =
  # A helper can inspect the active exception even without an explicit
  # "as" binding. Keep a bare except bare, including its type coverage.
  if branch.asVar != "": branch.asVar
  else: "_cpsCaught" & $branch.handlerContStartIdx

proc preserveReraise(n: NimNode, binding: var string): NimNode =
  ## A bare raise must explicitly propagate the original caught error.
  case n.kind
  of nnkProcDef, nnkFuncDef, nnkLambda, nnkDo, nnkIteratorDef,
     nnkTemplateDef, nnkMacroDef, nnkExceptBranch:
    return n
  of nnkRaiseStmt:
    if n[0].kind != nnkEmpty: return n
    if binding.len == 0:
      binding = "_cpsReraise_" & $liftAwaitCounter
      inc liftAwaitCounter
    return nnkRaiseStmt.newTree(ident(binding))
  else:
    result = n.copyNimNode()
    for child in n:
      result.add preserveReraise(child, binding)

proc collectLocals(body: NimNode, vars: var seq[VarInfo]) =
  for n in body:
    case n.kind
    of nnkVarSection, nnkLetSection:
      for def in n:
        if def.kind == nnkIdentDefs:
          let typ = def[^2]
          let defVal = def[^1]
          for nameNode in def.identDefNames:
            # Skip vars that are await results (handled separately),
            # UNLESS they have an explicit type annotation — in that case
            # collect them so the explicit type is used for the env field
            # instead of typeof (which may not work in generic contexts).
            if defVal.isAwaitCall:
              if typ.kind != nnkEmpty:
                vars.add VarInfo(name: bindingName(nameNode), typ: typ, defVal: newEmptyNode())
              continue
            vars.add VarInfo(name: bindingName(nameNode), typ: typ, defVal: defVal)
    of nnkForStmt:
      # If the for loop has nested await, it will be desugared to var+while+inc.
      # Collect the loop variable(s) so they get env fields.
      if hasNestedAwait(n):
        let iterExpr = n[^2]
        let numVars = n.len - 2

        let isRange = (iterExpr.kind == nnkInfix and $iterExpr[0] in ["..<", ".."]) or
                      (iterExpr.kind == nnkCall and $iterExpr[0] == "countdown" and iterExpr.len >= 3)

        if isRange and numVars == 1:
          let loopVar = $n[0]
          vars.add VarInfo(name: "_cpsEnd_" & loopVar, typ: newEmptyNode(), defVal: iterExpr[2])
          vars.add VarInfo(name: loopVar, typ: newEmptyNode(), defVal: iterExpr[1])
        elif numVars in {1, 2}:
          # Iterable container: add container capture, internal index, element var
          let elemName = if numVars == 2: $n[1] else: $n[0]
          let container = getContainerExpr(iterExpr)
          vars.add VarInfo(name: "_cpsCont_" & elemName, typ: newEmptyNode(), defVal: container.copyNimTree())
          vars.add VarInfo(name: "_cpsForIdx_" & elemName, typ: ident"int", defVal: newEmptyNode())
          if numVars == 2:
            vars.add VarInfo(name: $n[0], typ: ident"int", defVal: newEmptyNode())
          vars.add VarInfo(name: elemName, typ: newEmptyNode(),
                           defVal: nnkBracketExpr.newTree(container.copyNimTree(), newIntLitNode(0)))

        collectLocals(n[^1], vars)
    of nnkExceptBranch:
      # Locals in except handlers only need env storage when that handler
      # itself crosses an await boundary. Collecting sync-only handlers causes
      # type inference to reference out-of-scope `as` bindings.
      if n.len > 0 and hasNestedAwait(n[^1]):
        collectLocals(n[^1], vars)
    else:
      if n.len > 0:
        collectLocals(n, vars)

type
  SegmentKind = enum
    skNormal        # Existing linear segment
    skIfDispatch    # If/elif/else condition evaluation + dispatch
    skWhileEntry    # While condition check + body first chunk

  IfBranchInfo = object
    condition: NimNode          # nnkEmpty for else
    preStmts: seq[NimNode]      # Sync stmts before first await (or all stmts if no await)
    hasAwait: bool
    awaitExpr: NimNode
    awaitTarget: string
    contStartIdx: int           # First continuation segment index (-1 if no await)
    contCount: int              # Number of continuation segments for this branch

  ExceptScope = object
    branches: seq[ExceptBranch]
    afterTry: int

  Segment = object
    kind: SegmentKind
    # skNormal fields:
    preStmts: seq[NimNode]
    hasAwait: bool
    awaitExpr: NimNode       # the future expression (e.g., makeValue())
    awaitTarget: string      # variable name for result ("" if none)
    handlers: seq[ExceptScope]  # Innermost first, resolved by splitTryBlock
    caught: string              # Innermost out-of-line except body, if any
    overrideNextIdx: int     # -1 = default (i+1), >= 0 = explicit target
    breakTargetIdx: int      # -1 = not in loop, else step for break
    continueTargetIdx: int   # -1 = not in loop, else step for continue
    # skIfDispatch fields:
    ifBranches: seq[IfBranchInfo]
    afterIfIdx: int
    # skWhileEntry fields:
    whileCond: NimNode
    whileBodyBranch: IfBranchInfo   # reuses IfBranchInfo for body
    afterWhileIdx: int
    whileCondStepIdx: int           # self-index for loop-back

proc addAwaitSegment(segments: var seq[Segment], currentPre: var seq[NimNode],
                     awaitExpr: NimNode, awaitTarget: string,
                     breakTargetIdx: int = -1,
                     continueTargetIdx: int = -1) =
  ## Helper to add an await segment and reset currentPre.
  segments.add Segment(
    kind: skNormal,
    preStmts: currentPre,
    hasAwait: true,
    awaitExpr: awaitExpr,
    awaitTarget: awaitTarget,
    overrideNextIdx: -1,
    breakTargetIdx: breakTargetIdx,
    continueTargetIdx: continueTargetIdx,
    afterIfIdx: -1,
    afterWhileIdx: -1
  )
  currentPre = @[]

proc collectAwaitTargets(segments: seq[Segment]): seq[(string, NimNode)] =
  ## Collect all (awaitTarget, awaitExpr) pairs from segments, including
  ## those nested inside if-dispatch branches and while-entry bodies.
  for seg in segments:
    if seg.hasAwait and seg.awaitTarget != "":
      result.add (seg.awaitTarget, seg.awaitExpr)
    if seg.kind == skIfDispatch:
      for branch in seg.ifBranches:
        if branch.hasAwait and branch.awaitTarget != "":
          result.add (branch.awaitTarget, branch.awaitExpr)
    if seg.kind == skWhileEntry:
      if seg.whileBodyBranch.hasAwait and seg.whileBodyBranch.awaitTarget != "":
        result.add (seg.whileBodyBranch.awaitTarget, seg.whileBodyBranch.awaitExpr)

proc splitStmtForAwait(s: NimNode, segments: var seq[Segment],
                       currentPre: var seq[NimNode]): bool =
  ## Try to split a statement at an await point. Returns true if handled.
  template emitAwait(futExpr, target: untyped) =
    addAwaitSegment(segments, currentPre, futExpr, target)
    return true

  if s.kind in {nnkLetSection, nnkVarSection}:
    let def = s[0]
    if def.kind == nnkIdentDefs and def[^1].isAwaitCall:
      emitAwait(def[^1][1], bindingName(def[0]))
  if s.isAwaitCall:
    emitAwait(s[1], "")
  if s.kind == nnkDiscardStmt and s[0].isAwaitCall:
    emitAwait(s[0][1], "")
  if s.kind == nnkAsgn and s[1].isAwaitCall:
    emitAwait(s[1][1], $s[0])
  return false

proc isBuildCondition(n: NimNode): bool =
  ## Only move conditions whose meaning is independent of procedure scope.
  case n.kind
  of nnkCall: n.len == 2 and n[0].eqIdent("defined")
  of nnkPrefix: n[0].eqIdent("not") and isBuildCondition(n[1])
  of nnkInfix:
    (n[0].eqIdent("and") or n[0].eqIdent("or")) and
      isBuildCondition(n[1]) and isBuildCondition(n[2])
  of nnkPar: n.len == 1 and isBuildCondition(n[0])
  else: false

proc specializeBuildFlags(prc, n, transform: NimNode, path: var seq[int]): NimNode =
  ## A disabled branch may reference unavailable symbols. Let Nim select
  ## the branch before we lift its awaits or infer continuation field types.
  if n.kind in {nnkProcDef, nnkFuncDef, nnkLambda, nnkDo, nnkIteratorDef,
                nnkTemplateDef, nnkMacroDef}: return
  for i, child in n:
    if n.kind == nnkStmtList and child.kind == nnkWhenStmt and
        child.allIt(it.kind == nnkElse or isBuildCondition(it[0])) and
        hasNestedAwait(child):
      # Splice just this arm into a copy. Only the selected copy expands
      # the macro again, including any remaining build-time choices.
      let indices = path
      proc specialize(body: NimNode): NimNode =
        let selected = prc.copyNimTree()
        var parent = selected[6]
        for j in indices: parent = parent[j]
        parent.del(i)
        for j, stmt in body: parent.insert(i + j, stmt)
        newStmtList(newCall(transform, selected))

      result = nnkWhenStmt.newTree()
      for branch in child:
        let arm = branch.copyNimTree()
        arm[^1] = specialize(arm[^1])
        result.add arm
      if child[^1].kind != nnkElse:
        result.add nnkElse.newTree(specialize(newStmtList()))
      return
    path.add i
    result = specializeBuildFlags(prc, child, transform, path)
    path.setLen(path.len - 1)
    if result != nil: return

# Ordinary calls still own a future. When the resolved callee is one of
# our wrappers and the result goes straight into an await, the caller
# can instead provide a slot for a result that never suspends.
template cpsAwaitTarget(entry: untyped) {.pragma.}

type VoidPoll = object
  future: CpsVoidFuture

template returnOrComplete[T](slot: ptr CpsPoll[T], expression: untyped): untyped =
  block:
    # A large literal can be passed by address in read-only storage.
    # Materialize it in a writable cell before transferring ownership.
    var owned: T = expression
    if slot == nil: completedFutureOwned(move(owned))
    else:
      slot[].value = move(owned)
      CpsFuture[T](nil)

proc selectCall(source: NimNode, allowVoid: bool): NimNode {.compileTime.} =
  if source.kind != nnkCall or source[0].kind != nnkSym or
      source[0].symKind != nskProc:
    return
  let impl = source[0].getImpl
  if impl.kind != nnkProcDef or impl[4].kind != nnkPragma or
      impl[2].kind == nnkGenericParams: return
  for pragma in impl[4]:
    if not defined(cpsSharedFuturesOnly) and allowVoid and pragma.kind == nnkExprColonExpr and
        pragma[0] == bindSym"frameAwaitVia" and impl[3][0] == bindSym"CpsVoidFuture":
      result = newCall(pragma[1])
      for i in 1 ..< source.len: result.add source[i]
      return
    if pragma.kind != nnkExprColonExpr or pragma[0] != bindSym"cpsAwaitTarget":
      continue
    # Use the declared return type. Inferred calls can name a temporary
    # alias generated while lifting a local such as "let pending = next(req)".
    let output = impl[3][0]
    var response: NimNode
    if allowVoid and output == bindSym"CpsVoidFuture":
      response = bindSym"VoidPoll"
    elif output.kind == nnkBracketExpr and output.len == 2 and
        output[1].getSize in 0 .. SkipLargeFrame:
      response = nnkBracketExpr.newTree(bindSym"CpsPoll", output[1])
    else:
      return
    let dest = genSym(nskVar, "reply")
    let call = newCall(pragma[1], nnkAddr.newTree(dest))
    for i in 1 ..< source.len: call.add source[i]
    result = quote do:
      block:
        var `dest`: `response`
        var pending = `call`
        if pending != nil: `dest`.future = move(pending)
        move(`dest`)
    return

proc tryPollCpsCall*(call: NimNode): NimNode {.compileTime.} =
  ## Build a CpsPoll expression for an adapter calling a resolved typed
  ## CPS procedure. Supply positional arguments in declaration order.
  ## A nil node means the adapter should use the ordinary call.
  selectCall(call, false)

proc callbackAwait(source: NimNode): NimNode {.compileTime.} =
  if source.kind != nnkCall: return
  let callee = source[0]
  if callee.kind == nnkSym and callee.symKind in {nskProc, nskMethod, nskFunc}: return
  let typ = callee.getTypeInst
  if typ.kind != nnkSym or typ.symKind != nskType: return
  let decl = typ.getImpl
  if decl.kind != nnkTypeDef or decl[0].kind != nnkPragmaExpr or
      decl[2].kind != nnkProcTy: return
  for item in decl[0][1]:
    if item.kind == nnkExprColonExpr and item[0] == bindSym"cpsAwaitVia":
      result = newCall(item[1])
      for arg in source: result.add arg
      return

proc returnSkippedGrant(frame: Continuation, fut: CpsVoidFuture) {.noinline.} =
  # The owner can be cancelled after an acquisition succeeds but before
  # its callback enters. Only the actual grant may be returned. Do not
  # call the user's status hook on an abandoned registration.
  if fut != nil and inspectAwait(fut) == AwaitStatus.succeeded:
    preparePermitResume(frame, fut)
    abandonResumePermit(frame)

template inDeliveryScope(caller, body: untyped) =
  # The accessor may have thrown. Keep that exception for its own
  # handler while a returned permit wakes the next waiter.
  let active = getCurrentException()
  setCurrentException(caller)
  try:
    body
  finally:
    setCurrentException(active)

template checkedProbe(frame, fut, fused, rejected, caller, query: untyped): untyped =
  when fut is CpsVoidFuture and not fused:
    # A custom readiness or error check can reject a successful acquisition.
    # Return its grant even when the accessor itself raises.
    block:
      let before = caller
      var state = rejected
      try:
        state = query
      finally:
        if state == rejected:
          inDeliveryScope(before): returnSkippedGrant(frame, fut)
      state
  else:
    query

template assignAwait(frame, fut, caller, assignment: untyped) =
  # A custom read can produce a value even for a void future. Transfer a
  # permit only after reading that value and storing it in the frame.
  when fut is CpsVoidFuture:
    block:
      let before = caller
      var stored = false
      try:
        assignment
        stored = true
      finally:
        if not stored:
          inDeliveryScope(before): abandonResumePermit(frame)
  else:
    assignment

macro observeFuture(frame, fut, ready, failed, builtinReady, builtinFailed: typed,
                    observation, fused, caller: untyped): untyped =
  # Resolve the original operations once at the call site. Preserve custom
  # accessors, including templates that reserve a slot during expansion.
  if ready == builtinReady and failed == builtinFailed:
    result = quote do:
      const `fused` = true
      let `observation` = inspectAwait(`fut`)
  else:
    result = quote do:
      const `fused` = false
      let `observation` = checkedProbe(`frame`, `fut`, false, AwaitStatus.failed, `caller`):
        if not `ready`: AwaitStatus.pending
        elif `failed`: AwaitStatus.failed
        else: AwaitStatus.succeeded

macro awaitValue(fut, selected, builtin: typed): untyped =
  # A user overload can even return a different type from read().
  if selected == builtin: newCall(bindSym"copyAwaitValue", fut)
  else: selected

macro directAwait(source: typed): untyped =
  result = selectCall(source, true)
  if result == nil: result = callbackAwait(source)
  if result == nil: result = source

macro cps*(prc: untyped): untyped =
  ## Lower a procedure into a resumable state machine. Return CpsFuture[T]
  ## or CpsVoidFuture for the ordinary async API. A typed procedure may use
  ## CpsPoll[T] to deliver a synchronous result without allocating a future.
  ## Ready awaits continue in the same activation. A pending await registers
  ## the next step only after the result is available for cancellation.
  expectKind prc, nnkProcDef

  var path: seq[int]
  let specialized = specializeBuildFlags(prc, prc[6], bindSym"cps", path)
  if specialized != nil: return specialized

  let procName = prc[0]
  let params = prc[3]
  var body = liftAwaitInBody(prc[6])
  let returnType = params[0]
  let procPragmas = prc[4]

  var futureCtorMode =
    when defined(cpsSharedFuturesOnly):
      fcmShared
    else:
      fcmShared

  proc pragmaName(pragma: NimNode): string =
    ## Extract the pragma name from an entry in a pragma list.
    case pragma.kind
    of nnkIdent, nnkSym:
      $pragma
    of nnkExprColonExpr:
      if pragma.len == 2 and pragma[0].kind in {nnkIdent, nnkSym}:
        $pragma[0]
      else:
        ""
    of nnkCall, nnkCommand:
      if pragma.len > 0 and pragma[0].kind in {nnkIdent, nnkSym}:
        $pragma[0]
      else:
        ""
    else:
      ""

  var wrapperPragmas: seq[NimNode]
  var stepPragmas: seq[NimNode]
  var seenStepPragmas: HashSet[string]

  if procPragmas.kind == nnkPragma:
    for pragma in procPragmas:
      let pName = pragmaName(pragma)
      if pName == "cpsFutureMode":
        if pragma.kind != nnkExprColonExpr or pragma.len != 2:
          error("cpsFutureMode must be 'local' or 'shared'", pragma)
        let modeNode = pragma[1]
        if modeNode.kind != nnkIdent:
          error("cpsFutureMode must be 'local' or 'shared'", modeNode)
        let modeName = $modeNode
        if modeName == "shared":
          futureCtorMode = fcmShared
        elif modeName == "local":
          when defined(cpsSharedFuturesOnly):
            futureCtorMode = fcmShared
          else:
            futureCtorMode = fcmLocal
        else:
          error("cpsFutureMode must be 'local' or 'shared'", modeNode)
        continue

      if pName == "cps":
        continue

      wrapperPragmas.add pragma.copyNimTree()
      if pName in ["nosinks", "gcsafe"] and pName notin seenStepPragmas:
        seenStepPragmas.incl pName
        stepPragmas.add pragma.copyNimTree()

  # Extract base name without export marker for generating internal identifiers
  let procBaseName = if procName.kind == nnkPostfix: $procName[1] else: $procName
  let cpsContractErrorSym = ident"CpsContractError"
  let missingReturnMsg = newLit(
    "CPS contract violation: non-void CPS proc '" &
    procBaseName &
    "' reached end without return"
  )

  # Extract generic parameters
  let genericParams = prc[2]  # nnkGenericParams or nnkEmpty
  let isGeneric = genericParams.kind == nnkGenericParams
  let genericIdents = if isGeneric:
    collect:
      for param in genericParams:
        for nameNode in param.identDefNames:
          nameNode
  else:
    newSeq[NimNode]()

  proc makeGenericInst(baseName: NimNode): NimNode =
    if isGeneric:
      var bracket = nnkBracketExpr.newTree(baseName)
      for gi in genericIdents:
        bracket.add gi.copyNimTree()
      return bracket
    else:
      return baseName

  var innerResultType: NimNode
  var isVoid: bool
  var futureType: NimNode
  let polling = returnType.kind == nnkBracketExpr and returnType[0].eqIdent("CpsPoll")
  let newTypedFutureSym =
    if futureCtorMode == fcmShared: bindSym"newCpsFuture"
    else: bindSym"newLocalCpsFuture"
  let newVoidFutureSym =
    if futureCtorMode == fcmShared: bindSym"newCpsVoidFuture"
    else: bindSym"newLocalCpsVoidFuture"
  let completedTypedFutureSym =
    if futureCtorMode == fcmShared: bindSym"completedFutureOwned"
    else: bindSym"completedLocalFuture"
  let completedVoidFutureSym =
    if futureCtorMode == fcmShared: bindSym"completedVoidFuture"
    else: bindSym"completedLocalVoidFuture"
  let failedTypedFutureSym =
    if futureCtorMode == fcmShared: bindSym"failedFuture"
    else: bindSym"failedLocalFuture"
  let failedVoidFutureSym =
    if futureCtorMode == fcmShared: bindSym"failedVoidFuture"
    else: bindSym"failedLocalVoidFuture"

  proc addUnreachableWarningPragma(procNode: NimNode) =
    ## CPS lowering intentionally emits terminal transitions (`return env`) in
    ## many branches; Nim's static analysis can report false positive
    ## `UnreachableCode` warnings at macro expansion sites. Scope suppression to
    ## generated CPS procs only.
    if procNode.kind != nnkProcDef:
      return
    var pragmaNode = procNode[4]
    if pragmaNode.kind == nnkEmpty:
      pragmaNode = nnkPragma.newTree()
    pragmaNode.add nnkExprColonExpr.newTree(
      nnkBracketExpr.newTree(ident"warning", ident"UnreachableCode"),
      bindSym"off"
    )
    pragmaNode.add nnkExprColonExpr.newTree(
      nnkBracketExpr.newTree(ident"hint", ident"XDeclaredButNotUsed"),
      bindSym"off"
    )
    procNode[4] = pragmaNode

  proc appendPragmas(procNode: NimNode, extraPragmas: seq[NimNode]) =
    if procNode.kind != nnkProcDef or extraPragmas.len == 0:
      return
    var pragmaNode = procNode[4]
    if pragmaNode.kind == nnkEmpty:
      pragmaNode = nnkPragma.newTree()
    for pragma in extraPragmas:
      pragmaNode.add pragma.copyNimTree()
    procNode[4] = pragmaNode

  proc buildWrapperParams(): seq[NimNode] =
    result = @[returnType]
    for i in 1 ..< params.len:
      result.add params[i].copyNimTree()  # skip return type (params[0])

  proc applyGenericParams(procNode: NimNode) =
    if isGeneric:
      procNode[2] = genericParams.copyNimTree()

  if returnType.kind == nnkEmpty or
     (returnType.kind == nnkIdent and $returnType == "void"):
    isVoid = true
    futureType = ident"CpsVoidFuture"
    innerResultType = newEmptyNode()
  elif polling:
    innerResultType = returnType[1]
    futureType = nnkBracketExpr.newTree(bindSym"CpsFuture", innerResultType)
  elif returnType.kind == nnkBracketExpr and $returnType[0] == "CpsFuture":
    isVoid = false
    innerResultType = returnType[1]
    futureType = returnType
  elif returnType.kind == nnkIdent and $returnType == "CpsVoidFuture":
    isVoid = true
    futureType = ident"CpsVoidFuture"
    innerResultType = newEmptyNode()
  else:
    error("CPS proc must return CpsFuture[T], CpsVoidFuture or CpsPoll[T]", prc)

  proc plainSignature(): bool =
    # Forward exactly the original arguments. Leave compiler-bound or
    # unnamed parameters and implicit generics on the ordinary path.
    for i in 1 ..< params.len:
      let group = params[i]
      if group.kind != nnkIdentDefs: return false
      for name in group.identDefNames:
        if name.kind != nnkIdent or name.eqIdent("_"): return false
      let typ = group[^2]
      if typ.kind in {nnkEmpty, nnkVarTy, nnkStaticTy}: return false
      let head = if typ.kind in {nnkCommand, nnkBracketExpr}: typ[0] else: typ
      if head.kind == nnkIdent:
        for special in ["static", "auto", "typedesc", "varargs", "openArray"]:
          if head.eqIdent(special): return false
    true

  let paired = not polling and not isGeneric and plainSignature() and
               (not isVoid or returnType.eqIdent("CpsVoidFuture")) and
               futureCtorMode == fcmShared and
               wrapperPragmas.len == stepPragmas.len
  let pollType =
    if not paired: returnType
    elif isVoid: bindSym"VoidPoll"
    else: nnkBracketExpr.newTree(bindSym"CpsPoll", innerResultType.copyNimTree())
  let slot = genSym(nskParam, "initial")
  let other = genSym(nskProc, procBaseName & "Entry")
  proc privateEntry(advertised: NimNode): NimNode =
    advertised[0] = other
    advertised[3].insert(1, newIdentDefs(slot, nnkPtrTy.newTree(pollType.copyNimTree())))
    advertised
  proc publicEntry(): NimNode =
    # One body handles both entry points. Preserve the public signature,
    # including overload resolution, callbacks and named arguments.
    let call = newCall(other, newNilLit())
    for i in 1 ..< params.len:
      for name in params[i].identDefNames: call.add ident($name)
    let wrapper = newProc(procName, buildWrapperParams(), newStmtList(nnkReturnStmt.newTree(call)))
    appendPragmas(wrapper, wrapperPragmas)
    # The private entry symbol is a compiler hint for direct awaits.
    # Exposing its generated name in a public API signature is misleading.
    when not defined(nimdoc):
      wrapper.addPragma(nnkExprColonExpr.newTree(bindSym"cpsAwaitTarget", other))
    wrapper

  proc announce(entry: NimNode): NimNode =
    # Declare the public name for recursive calls, but infer its effects
    # after checking the implementation. A call to a forward declaration
    # alone would make even an infallible wrapper raise Exception.
    let fwd = publicEntry()
    fwd[6] = newEmptyNode()
    newStmtList(privateEntry(entry), fwd)

  proc awaitSource(source: NimNode): NimNode =
    if source.kind in {nnkCall, nnkCommand}: newCall(bindSym"directAwait", source)
    else: source

  # Check for `result` usage in the proc body (conflicts with step function return value)
  var hasHandlers = false
  proc checkForResult(n: NimNode) =
    if n.kind == nnkExceptBranch: hasHandlers = true
    case n.kind
    of nnkProcDef, nnkFuncDef, nnkLambda, nnkDo:
      discard  # Don't descend into nested procs/lambdas
    of nnkIdent:
      if $n == "result":
        error("CPS procs cannot use 'result' — it conflicts with the step function's return value. Use an explicit variable and 'return' instead.", n)
    else:
      for child in n:
        checkForResult(child)
  checkForResult(body)

  # ============================================================
  # Fast path: No-await CPS procs skip env/step/trampoline entirely
  # ============================================================
  if not hasNestedAwait(body):
    # Rewrite `return expr` → `return completedFutureOwned[T](expr)`
    # Rewrite `return` → `return completedVoidFuture()`
    # Don't descend into nested procs/lambdas.
    proc pollFuture(fut: NimNode): NimNode =
      if not polling: return fut
      nnkObjConstr.newTree(returnType.copyNimTree(), nnkExprColonExpr.newTree(ident"future", fut))

    let done =
      if paired and isVoid:
        quote do:
          (if `slot` == nil: `completedVoidFutureSym`() else: nil)
      else:
        newCall(completedVoidFutureSym)

    proc rewriteReturns(n: NimNode): NimNode =
      case n.kind
      of nnkProcDef, nnkFuncDef, nnkLambda, nnkDo:
        return n  # don't rewrite returns inside nested procs
      of nnkReturnStmt:
        if isVoid or n[0].kind == nnkEmpty:
          return nnkReturnStmt.newTree(done.copyNimTree())
        elif paired:
          let ready = nnkBracketExpr.newTree(bindSym"returnOrComplete", innerResultType)
          return nnkReturnStmt.newTree(newCall(ready, slot, n[0]))
        elif polling:
          return nnkReturnStmt.newTree(nnkObjConstr.newTree(returnType.copyNimTree(),
            nnkExprColonExpr.newTree(ident"value", n[0])))
        else:
          return nnkReturnStmt.newTree(
            nnkBracketExpr.newTree(completedTypedFutureSym, innerResultType).newCall(n[0])
          )
      else:
        result = n.copyNimNode()
        for child in n:
          result.add rewriteReturns(child)

    let rewrittenBody = rewriteReturns(body)
    var fastBody = newStmtList()

    if isVoid:
      let e = ident"e"
      fastBody.add quote do:
        try:
          `rewrittenBody`
          return `done`
        except CatchableError as `e`:
          return `failedVoidFutureSym`(`e`)
    else:
      let e = ident"e"
      # For typed procs, the body should contain return statements (rewritten above).
      # The try/except catches any raised exceptions and returns a failed future.
      let missing = pollFuture(quote do:
        `failedTypedFutureSym`[`innerResultType`](newException(`cpsContractErrorSym`, `missingReturnMsg`)))
      let failure = pollFuture(quote do: `failedTypedFutureSym`[`innerResultType`](`e`))
      fastBody.add quote do:
        try:
          `rewrittenBody`
          return `missing`
        except CatchableError as `e`:
          return `failure`

    if hasHandlers:
      # Route returns through a normal exit after native handlers have
      # been popped. A finally inside the catch would run too early.
      let finish = genSym(nskLabel, "finish")
      proc stageReturns(node: NimNode): NimNode =
        if node.kind in RoutineNodes: return node
        if node.kind == nnkReturnStmt:
          return newStmtList(newAssignment(ident"result", node[0]),
                             nnkBreakStmt.newTree(finish))
        result = node.copyNimNode()
        for child in node: result.add stageReturns(child)
      let staged = stageReturns(fastBody)
      fastBody = quote do:
        let enclosing = getCurrentException()
        block `finish`:
          `staged`
        setCurrentException(enclosing)
    let fastProc = newProc(name = procName, params = buildWrapperParams(), body = fastBody)
    appendPragmas(fastProc, wrapperPragmas)
    addUnreachableWarningPragma(fastProc)
    applyGenericParams(fastProc)
    if paired:
      let fwd = newProc(name = procName, params = buildWrapperParams(), body = newEmptyNode())
      appendPragmas(fwd, wrapperPragmas)
      return newStmtList(announce(fwd), privateEntry(fastProc), publicEntry())
    return newStmtList(fastProc)

  # Keep procedure-local compile-time declarations in scope for the
  # environment types and every step, without leaking names to the caller.
  var localDecls = newStmtList()
  var executable = newStmtList()
  for stmt in body:
    if stmt.kind in {nnkConstSection, nnkTypeSection}:
      localDecls.add stmt
    else:
      executable.add stmt
  body = executable

  # Keep the calling convention on the wrapper. A sink parameter is
  # already owned and its frame field stores the underlying value type.
  var finalInput: NimNode
  let procParams = collect:
    for i in 1 ..< params.len:
      let identDef = params[i]
      for nameNode in identDef.identDefNames:
        let name = bindingName(nameNode)
        var typ = identDef[^2]
        if typ.kind in {nnkCommand, nnkBracketExpr} and typ.len == 2 and
            typ[0].eqIdent("sink"):
          typ = typ[1]
          # A direct return of this binding may use the caller's result
          # slot. Check frame and cleanup eligibility after lowering defers.
          if typ == innerResultType and
              body.len > 0 and body[^1].kind == nnkReturnStmt and nameNode == body[^1][0]:
            finalInput = capturedField(name)
        elif typ.kind == nnkEmpty and identDef[^1].kind != nnkEmpty:
          # Nim infers the type in the wrapper, where earlier parameters
          # are in scope. Keep that type for the frame without copying or
          # evaluating the default expression a second time.
          let formal = ident(name)
          typ = genSym(nskType, "cpsParamType")
          localDecls.add quote do:
            type `typ` = typeof(`formal`)
        (name, typ)

  # The environment is flat. Give block bindings distinct names before
  # collecting fields, resolving each initializer in the preceding scope.
  var typeMap = procParams.toTable()
  proc rewriteCapturedRefs(n: NimNode, names: HashSet[string],
                           inferTypes: bool, aliases = default(Table[string, NimNode])): NimNode

  var repeatedDefaults: HashSet[string]
  proc isolateBlockLocals(n: NimNode, repeated = false, blockBody = false) =
    if n.kind in {nnkProcDef, nnkFuncDef, nnkLambda, nnkDo, nnkIteratorDef,
                  nnkTemplateDef, nnkMacroDef}: return
    let inLoop = repeated or n.kind in {nnkWhileStmt, nnkForStmt}
    let splitBlock = n.kind == nnkBlockStmt and hasNestedAwait(n)
    for child in n:
      isolateBlockLocals(child, inLoop, splitBlock)
    if n.kind == nnkTryStmt and hasNestedAwait(n):
      # Rename from the inside out before extracting defers and splitting
      # the branch. Each suspended "as" binding gets its own typed field.
      for branch in n:
        if branch.kind != nnkExceptBranch or branch.len != 2: continue
        let spec = branch[0]
        if spec.kind != nnkInfix or not spec[0].eqIdent("as") or
            not (hasNestedAwait(branch[^1]) or hasHandlerJump(branch[^1])): continue
        let name = $spec[2]
        let field = ident("_cpsExcept_" & $liftAwaitCounter & "_" & name)
        inc liftAwaitCounter
        spec[2] = field
        branch[^1] = rewriteCapturedRefs(branch[^1], [name].toHashSet(), false,
                                          {name: field}.toTable())
      return
    if n.kind != nnkStmtList or not (blockBody or repeated): return
    var names: HashSet[string]
    var aliases: Table[string, NimNode]
    for i, stmt in n.pairs:
      if stmt.kind in {nnkLetSection, nnkVarSection}:
        for j, definition in stmt.pairs:
          if definition.kind != nnkIdentDefs: continue
          # A declaration reached on each turn is a fresh binding even if
          # its storage survives a suspension. Keep shadowed fields distinct.
          let needsDefault = repeated and stmt.kind == nnkVarSection and
                             definition[^1].kind == nnkEmpty
          if not blockBody and not needsDefault and names.len == 0: continue
          let updated = rewriteCapturedRefs(definition, names, false, aliases)
          for k in 0 ..< definition.len - 2:
            let binding = definition[k]
            let name = bindingName(binding)
            if not (blockBody or needsDefault or name in names): continue
            let field = ident("_cpsBlock_" & $liftAwaitCounter & "_" & name)
            inc liftAwaitCounter
            names.incl name
            aliases[name] = field
            if binding.kind == nnkPragmaExpr:
              updated[k][0] = field
            else:
              updated[k] = field
            if needsDefault and not (binding.kind == nnkPragmaExpr and
                binding[1].anyIt(it.eqIdent("noinit"))):
              repeatedDefaults.incl $field
          stmt[j] = updated
      elif names.len > 0:
        n[i] = rewriteCapturedRefs(stmt, names, false, aliases)

  isolateBlockLocals(body)

  # A native defer would run when a step suspends. Record it at its
  # original execution point, and drain on lexical or procedure exit.
  var deferredBodies: seq[NimNode]
  var deferTargets: seq[tuple[label: NimNode, first: int, loop: bool]]

  proc drainMarker(first: int): NimNode =
    newCall(ident"_cpsDrain", newLit(first))

  proc lowerDefers(n: NimNode, root = false): NimNode =
    let first = deferredBodies.len
    case n.kind
    of nnkStmtList:
      result = newStmtList()
      var armedHere = false
      for stmt in n:
        if stmt.kind == nnkDefer:
          result.add newCall(ident"_cpsArm", newLit(deferredBodies.len))
          deferredBodies.add stmt[0]
          armedHere = true
        else:
          result.add lowerDefers(stmt)
      if armedHere and not root:
        result.add drainMarker(first)
    of nnkForStmt, nnkWhileStmt, nnkBlockStmt:
      let loop = n.kind != nnkBlockStmt
      deferTargets.add ((if loop: newEmptyNode() else: n[0]), first, loop)
      result = n.copyNimNode()
      for i in 0 ..< n.len - 1: result.add n[i]
      result.add lowerDefers(n[^1])
      discard deferTargets.pop()
    of nnkBreakStmt, nnkContinueStmt:
      for i in countdown(deferTargets.high, 0):
        let target = deferTargets[i]
        if n.kind == nnkContinueStmt and not target.loop: continue
        if n.kind == nnkBreakStmt and n[0].kind != nnkEmpty and
            not target.label.eqIdent(n[0]): continue
        if target.first < deferredBodies.len:
          return newStmtList(drainMarker(target.first), n)
        break
      return n
    of nnkTryStmt:
      # A preserved blocking scope must drain its own native defers before
      # its finally runs. The outer CPS frame drains only after that exit.
      if n[^1].kind == nnkFinally and not hasNestedAwait(n): return n
      result = nnkTryStmt.newTree(lowerDefers(n[0]))
      let protectedDefers = first < deferredBodies.len
      for i in 1 ..< n.len:
        let handler = lowerDefers(n[i])
        if protectedDefers and handler.kind == nnkExceptBranch:
          handler[^1].insert(0, drainMarker(first))
        result.add handler
    of nnkIfStmt, nnkWhenStmt, nnkElifBranch, nnkElse, nnkCaseStmt,
       nnkOfBranch, nnkExceptBranch:
      result = n.copyNimNode()
      for child in n:
        result.add lowerDefers(child)
    else:
      return n

  body = lowerDefers(body, root = true)
  let hasDefers = deferredBodies.len > 0
  # A directly awaited wrapper and an explicit poll can both supply an
  # inline slot. After suspension publishWait has already installed a future.
  let pairedSteps = paired and localDecls.len == 0
  let lazyOutput = pairedSteps or (polling and futureCtorMode == fcmShared)
  # A local callback may keep a returned binding independently of the
  # frame. Exclude these procedures from moving out of a unique frame.
  proc storesCallback(n: NimNode): bool =
    if n.kind in {nnkIdentDefs, nnkAsgn} and n[^1].kind in {nnkLambda, nnkDo}:
      return true
    n.anyIt(storesCallback(it))
  let shareLocals = storesCallback(body)
  if not lazyOutput or isVoid or hasDefers or shareLocals:
    finalInput = nil
  elif body.len != 0 and body[^1].kind == nnkReturnStmt and body[^1][0].kind == nnkIdent:
    # A directly returned await binding can use the same test as a sink
    # parameter. Check uniqueness after the runner and its closures unwind.
    let returned = body[^1][0]
    for stmt in body:
      if stmt.kind in {nnkVarSection, nnkLetSection}:
        for d in stmt:
          if d.kind == nnkIdentDefs and d.len == 3 and d[0] == returned and
              d[^1].isAwaitCall:
            finalInput = capturedField(bindingName(d[0]))
  if finalInput != nil:
    body[^1][0] = newCall(ident"_cpsReturnInput", body[^1][0])

  # Collect local variables with explicit types
  var localVars: seq[VarInfo]
  collectLocals(body, localVars)

  var seenNames: HashSet[string]
  var uniqueVars: seq[VarInfo]
  for v in localVars:
    if v.name notin seenNames:
      seenNames.incl v.name
      uniqueVars.add v
  localVars = uniqueVars

  # ============================================================
  # Phase 1: Split body at await points to find segments
  # ============================================================

  proc newNormalSegment(preStmts: seq[NimNode], hasAwait: bool = false,
                        breakTargetIdx: int = -1,
                        continueTargetIdx: int = -1): Segment =
    Segment(kind: skNormal, preStmts: preStmts, hasAwait: hasAwait,
            overrideNextIdx: -1,
            breakTargetIdx: breakTargetIdx, continueTargetIdx: continueTargetIdx,
            afterIfIdx: -1, afterWhileIdx: -1)

  var blockExits: seq[int]

  # Forward declarations needed for mutual recursion
  proc splitBody(stmts: NimNode, segments: var seq[Segment],
                 currentPre: var seq[NimNode],
                 loopBreakTarget: int = -1,
                 loopContinueTarget: int = -1)

  proc splitTryBlock(s: NimNode, segments: var seq[Segment],
                     currentPre: var seq[NimNode],
                     loopBreakTarget: int = -1,
                     loopContinueTarget: int = -1)

  proc splitBranchBody(branchBody: NimNode, segments: var seq[Segment],
                       loopBreakTarget: int = -1,
                       loopContinueTarget: int = -1): IfBranchInfo =
    ## Process a branch body (if/elif/else/while body) that may contain awaits.
    ## Returns IfBranchInfo describing the first await and any continuation segments.
    ## The branch body is scanned linearly: statements before the first await go
    ## into preStmts, the first await creates the initial continuation segment,
    ## and remaining statements are recursively split into further continuation segments.
    var pre: seq[NimNode]
    var foundAwait = false
    var remaining: seq[NimNode]

    for i in 0 ..< branchBody.len:
      let s = branchBody[i]
      if not foundAwait and (isDirectAwaitStmt(s) or hasNestedAwait(s)):
        foundAwait = true
        for j in i ..< branchBody.len:
          remaining.add branchBody[j]
        break
      else:
        pre.add s

    if not foundAwait:
      # No await in this branch - all statements are sync
      return IfBranchInfo(
        preStmts: pre,
        hasAwait: false,
        contStartIdx: -1,
        contCount: 0
      )

    # There is an await. Split the remaining statements into continuation segments.
    let contStartIdx = segments.len
    var contPre: seq[NimNode]
    # Feed remaining stmts into a temporary stmtList and splitBody it
    var remainingNode = newStmtList()
    for s in remaining:
      remainingNode.add s

    # We need to create continuation segments for these remaining statements.
    # Use splitBody recursively, which appends to segments.
    splitBody(remainingNode, segments, contPre,
              loopBreakTarget, loopContinueTarget)
    # Flush any trailing non-await stmts as a final continuation segment
    if contPre.len > 0:
      segments.add newNormalSegment(contPre,
                                   breakTargetIdx = loopBreakTarget,
                                   continueTargetIdx = loopContinueTarget)

    let contCount = segments.len - contStartIdx

    # The first continuation segment has the await info we need
    if contCount > 0 and segments[contStartIdx].hasAwait:
      result = IfBranchInfo(
        preStmts: pre,
        hasAwait: true,
        awaitExpr: segments[contStartIdx].awaitExpr,
        awaitTarget: segments[contStartIdx].awaitTarget,
        contStartIdx: contStartIdx,
        contCount: contCount
      )
    else:
      # The "remaining" had nested await (e.g. inside try, nested if)
      # but the first stmt wasn't a direct await. The first continuation
      # segment is a passthrough that transitions to the next.
      result = IfBranchInfo(
        preStmts: pre,
        hasAwait: true,
        awaitExpr: newEmptyNode(),
        awaitTarget: "",
        contStartIdx: contStartIdx,
        contCount: contCount
      )

  proc splitBody(stmts: NimNode, segments: var seq[Segment],
                 currentPre: var seq[NimNode],
                 loopBreakTarget: int = -1,
                 loopContinueTarget: int = -1) =
    ## Recursively split a statement list at await points.
    for stmtIdx in 0 ..< stmts.len:
      var s = stmts[stmtIdx]
      var handled = false

      if s.kind == nnkBlockStmt and hasNestedAwait(s):
        let id = blockExits.len
        blockExits.add -1
        var exits = false
        let inner = bindBlockBreaks(s[1], s[0], id, exits)
        splitBody(inner, segments, currentPre, loopBreakTarget,
                  loopContinueTarget)
        if exits:
          if currentPre.len > 0:
            segments.add newNormalSegment(currentPre, false, loopBreakTarget,
                                          loopContinueTarget)
            currentPre = @[]
          # A dedicated merge step also handles blocks at the end of a
          # branch, loop or try body with out-of-line exception handlers.
          blockExits[id] = segments.len
          segments.add newNormalSegment(@[])
        continue

      # Handle try/except containing await
      if not handled and s.kind == nnkTryStmt and hasNestedAwait(s):
        # Flush currentPre as a normal segment before processing try block
        if currentPre.len > 0:
          segments.add newNormalSegment(currentPre,
                                       breakTargetIdx = loopBreakTarget,
                                       continueTargetIdx = loopContinueTarget)
          currentPre = @[]
        splitTryBlock(s, segments, currentPre, loopBreakTarget, loopContinueTarget)
        handled = true

      # Handle return await expr → desugar to await + return
      if not handled and s.kind == nnkReturnStmt and s[0].isAwaitCall:
        let tmpName = "_cpsRetAwait_" & $segments.len
        addAwaitSegment(segments, currentPre, s[0][1], tmpName,
                        loopBreakTarget, loopContinueTarget)
        # No user code can observe this compiler-owned slot again.
        currentPre.add nnkReturnStmt.newTree(newCall(bindSym"move", ident(tmpName)))
        handled = true

      # Handle case containing await → desugar to if/elif/else
      # Inline the case expression directly into conditions (no temp variable).
      # The case expression is typically a simple variable which rewrite()
      # will correctly transform to env.varName.
      if not handled and s.kind == nnkCaseStmt and hasNestedAwait(s):
        let caseExpr = s[0]

        var ifStmt = nnkIfStmt.newTree()
        for branchIdx in 1 ..< s.len:
          let branch = s[branchIdx]
          if branch.kind == nnkOfBranch:
            var cond: NimNode = nil
            for j in 0 ..< branch.len - 1:
              let pattern = branch[j]
              var patternCond: NimNode
              if pattern.kind == nnkRange:
                patternCond = nnkInfix.newTree(ident"and",
                  nnkInfix.newTree(ident">=", caseExpr.copyNimTree(), pattern[0]),
                  nnkInfix.newTree(ident"<=", caseExpr.copyNimTree(), pattern[1]))
              elif pattern.kind == nnkInfix and $pattern[0] == "..":
                patternCond = nnkInfix.newTree(ident"and",
                  nnkInfix.newTree(ident">=", caseExpr.copyNimTree(), pattern[1]),
                  nnkInfix.newTree(ident"<=", caseExpr.copyNimTree(), pattern[2]))
              else:
                patternCond = nnkInfix.newTree(ident"==", caseExpr.copyNimTree(), pattern)
              if cond == nil:
                cond = patternCond
              else:
                cond = nnkInfix.newTree(ident"or", cond, patternCond)
            ifStmt.add nnkElifBranch.newTree(cond, branch[^1])
          elif branch.kind == nnkElse:
            ifStmt.add branch
          elif branch.kind == nnkElifBranch:
            ifStmt.add branch

        s = ifStmt
        # Fall through to nnkIfStmt handler below

      # Handle if/elif/else containing await
      if not handled and s.kind == nnkIfStmt and hasNestedAwait(s):
        # Reserve a slot for the dispatch segment FIRST, so it comes before
        # continuation segments in the step function list
        let dispatchIdx = segments.len
        segments.add Segment(
          kind: skIfDispatch,
          preStmts: currentPre,
          overrideNextIdx: -1,
          breakTargetIdx: loopBreakTarget,
          continueTargetIdx: loopContinueTarget,
          afterIfIdx: -1,
          afterWhileIdx: -1
        )
        currentPre = @[]

        var branches: seq[IfBranchInfo]
        for branchIdx in 0 ..< s.len:
          let branch = s[branchIdx]
          var cond: NimNode
          var branchBodyNode: NimNode
          if branch.kind == nnkElifBranch:
            cond = branch[0]
            branchBodyNode = branch[1]
          elif branch.kind == nnkElse:
            cond = newEmptyNode()
            branchBodyNode = branch[0]
          else:
            continue

          var info = splitBranchBody(branchBodyNode, segments,
                                      loopBreakTarget, loopContinueTarget)
          info.condition = cond

          # Add a merge-jump segment after each branch with await,
          # similar to how while loops add a loop-back segment.
          # This ensures that even when inner structures (nested if, while)
          # set overrideNextIdx on their own last segments, the merge segment
          # still correctly jumps to the outer if's afterIfIdx.
          if info.hasAwait and info.contCount > 0:
            segments.add newNormalSegment(@[],
                                          breakTargetIdx = loopBreakTarget,
                                          continueTargetIdx = loopContinueTarget)
            info.contCount += 1

          branches.add info

        segments[dispatchIdx].ifBranches = branches

        # Set afterIfIdx = current end of segments (where next code will go)
        let afterIfIdx = segments.len
        segments[dispatchIdx].afterIfIdx = afterIfIdx

        # Set overrideNextIdx on each branch's merge segment to afterIfIdx.
        for br in branches:
          if br.hasAwait and br.contCount > 0:
            let mergeIdx = br.contStartIdx + br.contCount - 1
            segments[mergeIdx].overrideNextIdx = afterIfIdx

        handled = true

      # Handle while containing await
      if not handled and s.kind == nnkWhileStmt and hasNestedAwait(s):
        # Flush currentPre as a normal segment that transitions to condition step
        if currentPre.len > 0:
          segments.add newNormalSegment(currentPre,
                                       breakTargetIdx = loopBreakTarget,
                                       continueTargetIdx = loopContinueTarget)
          currentPre = @[]

        # Reserve condition step slot
        let condIdx = segments.len
        segments.add Segment(
          kind: skWhileEntry,
          overrideNextIdx: -1,
          breakTargetIdx: -1,
          continueTargetIdx: -1,
          afterIfIdx: -1,
          afterWhileIdx: -1,
          whileCond: s[0],
          whileCondStepIdx: condIdx
        )

        # Process while body — break goes to afterWhile, continue goes to condIdx
        let bodyInfo = splitBranchBody(s[1], segments, -1, condIdx)

        # Always add a loop-back segment that transitions back to condition.
        # This avoids overwriting nested loops' overrideNextIdx.
        # Body segments naturally flow (via i+1) to this loop-back.
        let loopBackIdx = segments.len
        var loopBackSeg = newNormalSegment(@[])
        loopBackSeg.overrideNextIdx = condIdx
        segments.add loopBackSeg

        # afterWhileIdx = where code continues after the while
        let afterWhileIdx = segments.len
        segments[condIdx].afterWhileIdx = afterWhileIdx
        segments[condIdx].whileBodyBranch = bodyInfo

        # Patch break/continue targets in body continuation segments.
        # Only patch segments not already claimed by a nested loop.
        if bodyInfo.hasAwait and bodyInfo.contCount > 0:
          for ci in bodyInfo.contStartIdx ..< bodyInfo.contStartIdx + bodyInfo.contCount:
            if segments[ci].breakTargetIdx < 0:
              segments[ci].breakTargetIdx = afterWhileIdx
            if segments[ci].continueTargetIdx < 0:
              segments[ci].continueTargetIdx = condIdx
        # Also patch the loop-back segment itself
        segments[loopBackIdx].breakTargetIdx = afterWhileIdx
        segments[loopBackIdx].continueTargetIdx = condIdx

        handled = true

      # Handle for loop containing await — desugar to var + while + inc
      if not handled and s.kind == nnkForStmt and hasNestedAwait(s):
        let desugared = desugarFor(s)
        if desugared != nil:
          # Feed the desugared statements back into splitBody
          splitBody(desugared, segments, currentPre,
                    loopBreakTarget, loopContinueTarget)
          handled = true
        else:
          error("Unsupported for-loop pattern with await. Supported: range-based (a..<b, a..b, countdown) and indexable containers (seq, array, string).", s)

      # Normal (non-try) await patterns
      if not handled:
        handled = splitStmtForAwait(s, segments, currentPre)

      if not handled:
        currentPre.add s

  proc splitTryBlock(s: NimNode, segments: var seq[Segment],
                     currentPre: var seq[NimNode],
                     loopBreakTarget: int = -1,
                     loopContinueTarget: int = -1) =
    ## Emit the protected region first, then any out-of-line handlers.
    ## The completed scopes are attached to steps once their targets exist.
    var branches = extractExceptBranches(s)
    let tryBody = s[0]
    let segsBefore = segments.len

    var tryPre: seq[NimNode]
    splitBody(tryBody, segments, tryPre,
              loopBreakTarget, loopContinueTarget)

    # Flush trailing sync stmts from the try body as a SEPARATE segment
    if tryPre.len > 0:
      segments.add newNormalSegment(
        tryPre,
        breakTargetIdx = loopBreakTarget,
        continueTargetIdx = loopContinueTarget)

    let tryBodyEnd = segments.len

    # A callback cannot directly jump to a block or loop in the caller.
    for branchIdx in 0 ..< branches.len:
      if hasNestedAwait(branches[branchIdx].body) or hasHandlerJump(branches[branchIdx].body):
        branches[branchIdx].hasAwait = true

        let handlerStart = segments.len
        var handlerPre: seq[NimNode]
        let handlerBody = preserveReraise(branches[branchIdx].body, branches[branchIdx].asVar)
        splitBody(handlerBody, segments, handlerPre,
                  loopBreakTarget, loopContinueTarget)
        if handlerPre.len > 0:
          segments.add newNormalSegment(handlerPre,
                                       breakTargetIdx = loopBreakTarget,
                                       continueTargetIdx = loopContinueTarget)

        branches[branchIdx].handlerContStartIdx = handlerStart
        branches[branchIdx].handlerContCount = segments.len - handlerStart

    let afterIdx = segments.len

    # Ensure successful completion of the final try-body segment continues
    # after the try/except, not into handler continuation segments.
    #
    # Preserve an explicit control-flow override (for example a while
    # loop-back segment that already points to its condition step).
    if tryBodyEnd > segsBefore and segments[tryBodyEnd - 1].overrideNextIdx < 0:
      segments[tryBodyEnd - 1].overrideNextIdx = afterIdx

    # If await handlers appended extra continuation segments, try-body control
    # targets that pointed at the original try-body boundary must be retargeted
    # to the real after-try index.
    if afterIdx > tryBodyEnd:
      for idx in segsBefore ..< tryBodyEnd:
        for scope in segments[idx].handlers.mitems:
          if scope.afterTry == tryBodyEnd: scope.afterTry = afterIdx
        if segments[idx].overrideNextIdx == tryBodyEnd:
          segments[idx].overrideNextIdx = afterIdx
        if segments[idx].breakTargetIdx == tryBodyEnd:
          segments[idx].breakTargetIdx = afterIdx
        if segments[idx].continueTargetIdx == tryBodyEnd:
          segments[idx].continueTargetIdx = afterIdx
        if segments[idx].kind == skIfDispatch and segments[idx].afterIfIdx == tryBodyEnd:
          segments[idx].afterIfIdx = afterIdx
        elif segments[idx].kind == skWhileEntry and segments[idx].afterWhileIdx == tryBodyEnd:
          segments[idx].afterWhileIdx = afterIdx

    # Preserve inner handlers. A non-match or rethrow must reach the next
    # lexical scope, and each matching handler has its own resume step.
    for idx in segsBefore ..< tryBodyEnd:
      segments[idx].handlers.add ExceptScope(branches: branches, afterTry: afterIdx)

    # Jump over sibling handlers on success.
    for branch in branches:
      if branch.hasAwait and branch.handlerContCount > 0:
        let lastIdx = branch.handlerContStartIdx + branch.handlerContCount - 1
        let binding = handlerBinding(branch)
        for i in branch.handlerContStartIdx .. lastIdx:
          if segments[i].caught == "": segments[i].caught = binding
        if segments[lastIdx].overrideNextIdx < 0:
          segments[lastIdx].overrideNextIdx = afterIdx

  var segments: seq[Segment]
  var currentPre: seq[NimNode]

  splitBody(body, segments, currentPre)

  segments.add newNormalSegment(currentPre)

  # ============================================================
  # Phase 2: Build environment type (with await target fields)
  # ============================================================

  var knownNames = procParams.mapIt(it[0]).toHashSet()
  for v in localVars:
    knownNames.incl v.name

  # Collect bindings needed by handler continuation steps.
  # These need to be in the env so they persist across await points in the handler.
  for seg in segments:
    for scope in seg.handlers:
      for branch in scope.branches:
        if not branch.hasAwait or branch.handlerContCount == 0: continue
        let binding = handlerBinding(branch)
        if binding notin seenNames:
          let excType = if branch.asVar == "":
            nnkRefTy.newTree(bindSym"Exception")
          elif branch.types.len == 1:
            nnkRefTy.newTree(branch.types[0].copyNimTree())
          else:
            nnkRefTy.newTree(ident"CatchableError")
          localVars.add VarInfo(
            name: binding,
            typ: excType,
            defVal: newEmptyNode()
          )
          seenNames.incl binding
          knownNames.incl binding

  let envTypeName = ident(procBaseName & "Env")
  var envFields = nnkRecList.newTree()
  envFields.add newIdentDefs(ident"fut", futureType)
  if segments.anyIt(it.hasAwait and it.awaitTarget == ""):
    envFields.add newIdentDefs(ident"cpsWaitStop", bindSym"FrameStop")
  if finalInput != nil: envFields.add newIdentDefs(ident"returnInput", bindSym"bool")
  if hasDefers:
    let actionType = if "gcsafe" in seenStepPragmas: bindSym"SafeDeferredAction"
                     else: bindSym"DeferredAction"
    envFields.add newIdentDefs(ident"cpsDeferred",
      nnkBracketExpr.newTree(bindSym"DeferredState", actionType))

  # Only captured values need an inactive state. The runtime fields
  # all have empty defaults and can be accessed even during cleanup.
  let useCell = lazyOutput and ReuseFrames
  let controls = envFields
  if useCell: envFields = nnkRecList.newTree()
  for (name, typ) in procParams:
    envFields.add newIdentDefs(capturedField(name), typ)

  let readSym = ident"read"

  var typeAliases: seq[NimNode]  # type sections to emit before env type
  var aliasIdx = 0

  proc getOrCreateAlias(typeExpr: NimNode): NimNode =
    ## For simple types (ident, bracketExpr), return as-is.
    ## For typeof expressions, create a type alias and return the alias ident.
    ## Wraps typeof(expr) as typeof(block: (let cpsTmp = expr; cpsTmp))
    ## to force proc overload resolution (avoids Nim resolving to iterator
    ## yield types, e.g. split returning string instead of seq[string]).
    if typeExpr.kind in {nnkIdent, nnkBracketExpr, nnkSym}:
      return typeExpr
    if isGeneric:
      # For generic procs, typeof expressions reference generic params and
      # must be evaluated at instantiation time. Skip alias creation and
      # use the raw typeof expression directly in the generic env type fields.
      return typeExpr
    let aliasName = genSym(nskType, "cpsType" & $aliasIdx)
    inc aliasIdx
    var wrappedExpr = typeExpr.copyNimTree()
    # Wrap typeof(expr) → typeof(block: (let cpsTmp = expr; cpsTmp))
    if wrappedExpr.kind == nnkCall and wrappedExpr.len == 2 and
       wrappedExpr[0].kind == nnkIdent and $wrappedExpr[0] == "typeof":
      let innerExpr = wrappedExpr[1]
      let tmpIdent = genSym(nskLet, "cpsTmp")
      wrappedExpr = nnkCall.newTree(
        ident"typeof",
        nnkBlockStmt.newTree(
          newEmptyNode(),
          nnkStmtList.newTree(
            nnkLetSection.newTree(
              newIdentDefs(tmpIdent, defVal = innerExpr)
            ),
            tmpIdent.copyNimTree()
          )
        )
      )
    typeAliases.add nnkTypeSection.newTree(
      nnkTypeDef.newTree(
        aliasName,
        if isGeneric: genericParams.copyNimTree() else: newEmptyNode(),
        wrappedExpr
      )
    )
    return makeGenericInst(aliasName)

  proc excludeLoopBinding(known: var HashSet[string], binding: NimNode) =
    ## Loop bindings shadow captured names only inside the loop body.
    case binding.kind
    of nnkIdent, nnkSym:
      known.excl $binding
    of nnkVarTuple:
      for child in binding:
        excludeLoopBinding(known, child)
    of nnkPragmaExpr:
      excludeLoopBinding(known, binding[0])
    else:
      discard

  proc excludeProcLocals(known: var HashSet[string], procNode: NimNode) =
    ## Exclude formal parameter names and local variable names from `known`.
    ## Used when descending into nested procs/lambdas to avoid rewriting
    ## shadowed names.
    let formalParams = procNode[3]
    if formalParams.kind == nnkFormalParams:
      for i in 1 ..< formalParams.len:
        for nameNode in formalParams[i].identDefNames:
          known.excl $nameNode
    if procNode[6].kind != nnkEmpty:
      var innerLocals: seq[VarInfo]
      collectLocals(procNode[6], innerLocals)
      for v in innerLocals:
        known.excl v.name

  proc rewriteCapturedRefs(n: NimNode, names: HashSet[string],
                           inferTypes: bool, aliases: Table[string, NimNode]): NimNode =
    ## Apply the same identifier rules to block aliases, inferred types
    ## and callback captures. Preserve labels, bindings and member names.
    template visit(child: NimNode): NimNode =
      rewriteCapturedRefs(child, names, inferTypes, aliases)

    if isFormatLiteral(n):
      return scopedFormat(n, names, inferTypes, aliases)
    case n.kind
    of nnkIdent:
      let name = $n
      if name in names:
        if name in aliases: return aliases[name]
        if not inferTypes:
          return newDotExpr(frameIdent(), capturedField(name))
        if name in typeMap:
          return nnkCall.newTree(ident"default", typeMap[name].copyNimTree())
      return n.copyNimTree()
    of nnkBreakStmt:
      return n.copyNimTree()
    of nnkBlockStmt:
      result = nnkBlockStmt.newTree(n[0].copyNimTree(), visit(n[1]))
    of nnkExceptBranch:
      var innerNames = names
      result = n.copyNimNode()
      for i in 0 ..< n.len - 1:
        let spec = n[i]
        if spec.kind == nnkInfix and spec[0].eqIdent("as"):
          innerNames.excl $spec[2]
        result.add spec.copyNimTree()
      result.add rewriteCapturedRefs(n[^1], innerNames, inferTypes, aliases)
    of nnkDotExpr:
      result = n.copyNimNode()
      result.add visit(n[0])
      result.add n[1].copyNimTree()
    of nnkExprColonExpr, nnkExprEqExpr:
      result = n.copyNimNode()
      result.add n[0].copyNimTree()
      result.add visit(n[1])
    of nnkForStmt:
      var bodyNames = names
      result = n.copyNimNode()
      for i in 0 ..< n.len - 2:
        excludeLoopBinding(bodyNames, n[i])
        result.add n[i].copyNimTree()
      result.add visit(n[^2])
      result.add rewriteCapturedRefs(n[^1], bodyNames, inferTypes, aliases)
    of nnkProcDef, nnkFuncDef, nnkLambda, nnkDo:
      var innerNames = names
      excludeProcLocals(innerNames, n)
      result = n.copyNimNode()
      for i, child in n.pairs:
        if i == 6 and child.kind != nnkEmpty:
          result.add rewriteCapturedRefs(child, innerNames, inferTypes, aliases)
        else:
          result.add child.copyNimTree()
    of nnkIdentDefs:
      result = n.copyNimNode()
      for nameNode in n.identDefNames:
        result.add nameNode.copyNimTree()
      result.add n[^2].copyNimTree()
      result.add visit(n[^1])
    else:
      # Erase an explicit move in a type-only expression. The generated
      # runtime step retains the actual move on its writable frame slot.
      if inferTypes and n.kind in {nnkCall, nnkCommand}:
        if n.len == 2 and n[0].eqIdent("move") and
            n[1].kind == nnkIdent and $n[1] in names:
          if isGeneric:
            return visit(n[1])
          # Keep overload resolution for a user-defined `move` while giving
          # system.move a writable slot in this type-only expression.
          let slot = genSym(nskVar, "cpsTypeMoveSlot")
          return nnkBlockStmt.newTree(
            newEmptyNode(),
            nnkStmtList.newTree(
              nnkVarSection.newTree(
                newIdentDefs(slot, defVal = visit(n[1]))
              ),
              nnkCall.newTree(n[0].copyNimTree(), slot.copyNimTree())
            )
          )
        if n.len == 1 and n[0].kind == nnkDotExpr and n[0][1].eqIdent("move") and
            n[0][0].kind == nnkIdent and $n[0][0] in names:
          return visit(n[0][0])
        if n.len == 2 and n[0].kind == nnkDotExpr and
            n[0][0].eqIdent("system") and n[0][1].eqIdent("move"):
          return visit(n[1])
        if n.len == 2 and n[0].eqIdent("addr"):
          return nnkCall.newTree(
            ident"default",
            nnkPtrTy.newTree(nnkCall.newTree(ident"typeof", visit(n[1])))
          )
      result = n.copyNimNode()
      for child in n:
        result.add visit(child)

  # Pre-populate typeMap with await target types so both local vars and
  # other await targets can reference them in typeof expressions.
  # This avoids ordering issues where a local var's typeof references an
  # await target that hasn't been added to typeMap yet (or vice versa).
  proc awaitTargetTypeExpr(awaitExpr: NimNode): NimNode =
    let rewrittenFutExpr = rewriteCapturedRefs(awaitExpr, knownNames, inferTypes = true)
    nnkCall.newTree(
      ident"typeof",
      nnkCall.newTree(readSym, rewrittenFutExpr)
    )

  # Pre-populate typeMap in three passes to handle cross-references:
  # - Await target `data` may reference local var `chunkSize`
  # - Local var `parts` may reference await target `statusLine`
  # Pass 1: local vars (raw typeof, no aliases — so await targets can reference them)
  # Pass 2: await targets (raw typeof, no aliases — so local vars can reference them)
  # Pass 3: re-process local vars with await targets now available
  # Then: create aliases for all typeof entries
  proc buildTypeofExpr(defVal: NimNode): NimNode =
    ## Build the type expression for a local variable's default value.
    let rewritten = rewriteCapturedRefs(defVal, knownNames, inferTypes = true)
    return nnkCall.newTree(ident"typeof", rewritten)

  for v in localVars:
    if v.typ.kind != nnkEmpty:
      typeMap[v.name] = v.typ
    elif v.defVal.kind in {nnkLambda, nnkDo}:
      let lambdaParams = v.defVal[3]
      let closureType = nnkProcTy.newTree(
        lambdaParams.copyNimTree(),
        nnkPragma.newTree(ident"closure")
      )
      typeMap[v.name] = closureType
    elif v.defVal.kind != nnkEmpty:
      typeMap[v.name] = buildTypeofExpr(v.defVal)

  proc prePopulateAwaitTargets() =
    for (target, expr) in collectAwaitTargets(segments):
      if target notin seenNames:
        seenNames.incl target
        knownNames.incl target
        typeMap[target] = awaitTargetTypeExpr(expr)

  prePopulateAwaitTargets()

  # Iterative fixed-point: keep reprocessing locals and await targets until
  # typeMap stabilizes. This handles transitive typeof chains of any depth
  # (e.g., local → await → local → local → await).
  proc reProcessLocals() =
    for v in localVars:
      if v.typ.kind == nnkEmpty and v.defVal.kind notin {nnkEmpty, nnkLambda, nnkDo}:
        typeMap[v.name] = buildTypeofExpr(v.defVal)

  proc reProcessAwaitTargets() =
    for (target, expr) in collectAwaitTargets(segments):
      typeMap[target] = awaitTargetTypeExpr(expr)

  proc typeMapSnapshot(): seq[string] =
    collect:
      for k, v in typeMap: k & "=" & v.repr

  for iteration in 0 ..< 5:
    let prev = typeMapSnapshot()
    reProcessLocals()
    reProcessAwaitTargets()
    if typeMapSnapshot() == prev:
      break  # Fixed point reached

  # Now create aliases for all typeof entries in typeMap
  for v in localVars:
    if v.name in typeMap:
      let entry = typeMap[v.name]
      if entry.kind == nnkCall and entry.len >= 1 and entry[0].kind == nnkIdent and $entry[0] == "typeof":
        typeMap[v.name] = getOrCreateAlias(entry)
  for (target, _) in collectAwaitTargets(segments):
    if target in typeMap:
      let entry = typeMap[target]
      if entry.kind == nnkCall and entry.len >= 1 and entry[0].kind == nnkIdent and $entry[0] == "typeof":
        typeMap[target] = getOrCreateAlias(entry)

  # Callback fields must retain their closure even when the procedure
  # creating it returns before the next step runs.
  for v in localVars:
    if v.typ.kind != nnkEmpty:
      envFields.add newIdentDefs(capturedField(v.name), v.typ)
    elif v.defVal.kind in {nnkLambda, nnkDo}:
      let closureType = nnkProcTy.newTree(
        v.defVal[3].copyNimTree(), nnkPragma.newTree(ident"closure"))
      envFields.add newIdentDefs(capturedField(v.name), closureType)
    elif v.defVal.kind != nnkEmpty:
      envFields.add newIdentDefs(capturedField(v.name), typeMap[v.name])

  let localVarNames = localVars.mapIt(it.name).toHashSet()

  # Add await target fields (after local vars in the env layout)
  var emittedAwaitFields: HashSet[string]
  proc addAwaitTargetField(awaitTarget: string, awaitExpr: NimNode) =
    # Skip if already emitted as a local var field or await field
    if awaitTarget != "" and awaitTarget notin emittedAwaitFields and
       awaitTarget notin localVarNames:
      emittedAwaitFields.incl awaitTarget
      # Type was already pre-populated in typeMap above
      let typeofExpr = typeMap[awaitTarget]
      envFields.add newIdentDefs(capturedField(awaitTarget), typeofExpr)

  for (target, expr) in collectAwaitTargets(segments):
    addAwaitTargetField(target, expr)

  let bindings = envFields
  var shared: HashSet[string]
  if useCell:
    if envFields.len == 0: envFields.add newNilLit()
    controls.add nnkRecCase.newTree(
      newIdentDefs(ident"activeCell", bindSym"bool"),
      nnkOfBranch.newTree(newLit(true), envFields),
      nnkElse.newTree(nnkRecList.newTree(newNilLit())))
    envFields = controls

  let envTypeDefName =
    when compileOption("gc", "orc"):
      nnkPragmaExpr.newTree(
        envTypeName,
        nnkPragma.newTree(ident"acyclic")
      )
    else:
      envTypeName

  let typeSection = nnkTypeSection.newTree(
    nnkTypeDef.newTree(
      envTypeDefName,
      if isGeneric: genericParams.copyNimTree() else: newEmptyNode(),
      nnkRefTy.newTree(
        nnkObjectTy.newTree(
          newEmptyNode(),
          nnkOfInherit.newTree(ident"Continuation"),
          envFields
        )
      )
    )
  )

  # ============================================================
  # Phase 3: Generate step functions
  # ============================================================

  # Bind runtime identifiers
  let hasErrorSym = ident"hasError"
  let getErrorSym = ident"getError"
  let addCallbackSym = ident"addCallback"
  # Private output state belongs to the runtime. Only the awaited source
  # participates in user-defined readiness and value accessors.
  let finishedSym = bindSym("finished", brClosed)
  let failSym =
    if hasDefers: bindSym"failDeferred"
    elif lazyOutput: bindSym"failPoll"
    else: bindSym"fail"
  let completeSym =
    if lazyOutput: bindSym"completePoll"
    elif hasDefers: bindSym"completeDeferred"
    elif isVoid: bindSym"complete"
    else: bindSym"completeOwned"
  let completionTarget = if hasDefers or lazyOutput: frameIdent() else: newDotExpr(frameIdent(), ident"fut")
  let runSym = bindSym"run"
  let currentRuntimePointerSym = bindSym"currentRuntimePointer"
  let cpsRuntimeTypeSym = bindSym"CpsRuntime"
  let setFutureRootContinuationSym = bindSym"setFutureRootContinuation"

  # Only the initial synchronous invocation can see the caller's slot.
  # It is never a frame field or captured by a resume callback.
  let firstWait = genSym(nskParam, "initialResult")
  proc newOutput(): NimNode =
    if isVoid: newCall(newVoidFutureSym)
    else: newCall(nnkBracketExpr.newTree(newTypedFutureSym, innerResultType))
  proc publishWait(env: NimNode): NimNode =
    # Publish the owning reference before registration can run a callback.
    if not lazyOutput: return newStmtList()
    let fresh = newOutput()
    result = quote do:
      if `env`.fut == nil:
        `env`.fut = `fresh`
        `setFutureRootContinuationSym`(`env`.fut, `env`)
        `firstWait`[].future = `env`.fut

  proc genHalt(envId: NimNode): NimNode =
    ## Generate `env.state = csFinished; env.fn = nil` (marks continuation done).
    quote do:
      `envId`.state = csFinished
      `envId`.fn = nil


  # Ready awaits and ordinary control flow stay on this activation. Only
  # entering from the caller or a callback requires a trampoline entry.
  let numSteps = segments.len
  let envTypeInst = makeGenericInst(envTypeName)
  let runner = genSym(nskProc, procBaseName & "RunSteps")
  let runSteps = makeGenericInst(runner)
  let protected = newLit(hasHandlers)
  let current = genSym(nskVar, "stepIndex")
  let advance = genSym(nskLabel, "advance")
  var entries = newSeq[NimNode](numSteps)

  # The splitter uses empty steps to join branches and close loops.
  # Resolve these edges at compile time. Keep real work, exception scopes,
  # terminal actions and the cancellation check at every destination.
  var landing = newSeq[int](numSteps)
  for i in countdown(numSteps - 1, 0):
    landing[i] = i
    let seg = segments[i]
    if i == 0 or seg.kind != skNormal or seg.hasAwait or
        seg.preStmts.len != 0 or seg.handlers.len != 0: continue
    let dest = if seg.overrideNextIdx >= 0: seg.overrideNextIdx else: i + 1
    if dest > i and dest < numSteps:
      landing[i] = landing[dest]
    elif dest >= 0 and dest < i and segments[dest].kind == skWhileEntry:
      landing[i] = dest

  # A permit can arrive only on the success edge of an await. Compute
  # all possible landing points, including loop back edges and the
  # branch optimization that emits the first await in its parent.
  var mayResume = newSeq[bool](numSteps)
  for i, seg in segments:
    if seg.hasAwait:
      let dest = if seg.overrideNextIdx >= 0: seg.overrideNextIdx else: i + 1
      if dest < numSteps: mayResume[landing[dest]] = true

  # Give consecutive states distinct block exits. A forward jump can
  # leave to a statically known target without re-entering the dispatcher.
  # Bound nesting for large machines. Backward edges, including continue,
  # and entries from callbacks always retain the normal case dispatch.
  const BlockStates = 32
  var activeStep = -1
  var exits = newSeq[NimNode](numSteps)
  for i in 0 ..< numSteps:
    if landing[i] == i:
      exits[i] = genSym(nskLabel, "atStep" & $i)

  proc handlerStep(body: NimNode): NimNode =
    # Each activation borrows its own caller's exception. Never store that
    # exception in the frame, since the next caller can be on another stack.
    let binding = segments[activeStep].caught
    if binding == "": return body
    let caught = newDotExpr(frameIdent(), capturedField(binding))
    let caller = ident"_cpsHandlerCaller"
    # A finally outside a native except can run before the compiler pops
    # that except on a return or labelled break. Leave the native scopes
    # first. Each distinct transfer then restores the caller and continues
    # to its original target, without a runtime branch or an extra frame.
    var transfers: seq[tuple[target, label: NimNode]]
    proc stage(n: NimNode): NimNode =
      if n.kind in RoutineNodes: return n
      if n.kind == nnkReturnStmt or
          (n.kind == nnkBreakStmt and n.len == 1 and
           (n[0] == advance or n[0] in exits)):
        for item in transfers:
          if item.target == n: return nnkBreakStmt.newTree(item.label)
        let label = genSym(nskLabel, "leaveHandler")
        transfers.add (n, label)
        return nnkBreakStmt.newTree(label)
      result = n.copyNimNode()
      for child in n: result.add stage(child)
    let done = genSym(nskLabel, "handlerFallthrough")
    let restore = newCall(bindSym"setCurrentException", caller)
    var work = newStmtList(stage(body), restore, nnkBreakStmt.newTree(done))
    for item in transfers:
      work = newStmtList(nnkBlockStmt.newTree(item.label, work),
                         restore.copyNimTree(), item.target)
    quote do:
      block:
        let `caller` = getCurrentException()
        setCurrentException(`caught`)
        block `done`:
          `work`

  proc handoff(body: NimNode): NimNode =
    # Registration, resumption and publication can all enter another
    # continuation synchronously, before the current step has exited.
    if segments[activeStep].caught == "": return body
    let caller = ident"_cpsHandlerCaller"
    quote do:
      block:
        let active = getCurrentException()
        setCurrentException(`caller`)
        `body`
        setCurrentException(active)

  proc rejectAwait(cause: NimNode): NimNode =
    if segments[activeStep].caught == "":
      return newCall(failSym, completionTarget, cause)
    let failure = genSym(nskVar, "failure")
    let publish = handoff(newCall(failSym, completionTarget, newCall(bindSym"move", failure)))
    quote do:
      block:
        var `failure` = `cause`
        `publish`

  proc jump(target: int): NimNode =
    let dest = landing[target]
    if activeStep >= 0 and dest > activeStep and
        dest div BlockStates == activeStep div BlockStates:
      return nnkBreakStmt.newTree(exits[dest])
    let index = newLit(dest)
    quote do:
      `current` = `index`
      break `advance`

  proc entry(requested: int): NimNode =
    let target = landing[requested]
    if entries[target] == nil:
      let name = genSym(nskProc, procBaseName & "Step" & $target)
      when (NimMajor, NimMinor) < (2, 2):
        # Nim 2.0 cannot assign a gensymmed generic proc instance to
        # a function pointer. Keep its unique spelling for name lookup.
        entries[target] = if isGeneric: ident(name.repr) else: name
      else:
        entries[target] = name
    makeGenericInst(entries[target])

  proc prepareResume(envId: NimNode, target: int): NimNode =
    let step = entry(target)
    quote do:
      `envId`.state = csRunning
      `envId`.fn = `step`

  proc resumeAt(envId: NimNode, target: int): NimNode =
    let setup = prepareResume(envId, target)
    let step = entry(target)
    let enter = bindSym"runInlineIfLocal"
    # This callback knows the entry point statically. As on first entry,
    # the generated step consumes all local jumps before returning. Honor
    # both dispatcher hooks and restore the previous runtime on exit.
    quote do:
      `setup`
      `enter`(`envId`):
        discard `step`(`envId`)
        return
      discard `runSym`(`envId`)

  # Native try/finally blocks, including those introduced by statement
  # templates, can still refer to the current frame while unwinding. Stage
  # their returns until cleanup has run, before moving the frame or waking
  # another task that could immediately try to acquire the same lock.
  var cleanupDepth = -1  # -1 outside a statement, 0 outside native cleanup
  var returnLabel, returnValue: NimNode

  var hasOptionalInit = false

  proc rewrite(n: NimNode, knownNames: HashSet[string],
               breakTarget = -1, continueTarget = -1,
               inTryScope: bool = false): NimNode =
    let envId = frameIdent()
    if isFormatLiteral(n):
      return scopedFormat(n, knownNames)
    case n.kind
    of nnkIdent:
      if $n in knownNames:
        return newDotExpr(envId, capturedField($n))
      return n
    of nnkLetSection, nnkVarSection:
      result = newStmtList()
      for def in n:
        if def.kind == nnkIdentDefs:
          let defVal = def[^1]
          var allKnown = true
          for nameNode in def.identDefNames:
            if bindingName(nameNode) notin knownNames:
              allKnown = false
              break

          if allKnown:
            for nameNode in def.identDefNames:
              let name = bindingName(nameNode)
              let field = newDotExpr(envId, capturedField(name))
              if defVal.kind != nnkEmpty:
                let init = newAssignment(field, rewrite(defVal, knownNames,
                  breakTarget, continueTarget, inTryScope))
                if n.kind == nnkLetSection and nameNode.kind == nnkPragmaExpr and
                    nameNode[1].anyIt(it.eqIdent("cpsIfUsed")):
                  hasOptionalInit = true
                  result.add newCall(ident"_cpsInitIfUsed", init)
                else: result.add init
              elif name in repeatedDefaults:
                # reset() can zero nonzero object field defaults under ARC.
                result.add newAssignment(field, newCall(bindSym"default",
                  newCall(bindSym"typeof", field.copyNimTree())))
          else:
            var section = n.copyNimNode()
            var defCopy = def.copyNimNode()
            for nameNode in def.identDefNames:
              defCopy.add nameNode.copyNimTree()
            defCopy.add def[^2].copyNimTree()  # type
            if defVal.kind != nnkEmpty:
              defCopy.add rewrite(defVal, knownNames, breakTarget, continueTarget, inTryScope)
            else:
              defCopy.add defVal.copyNimTree()
            section.add defCopy
            result.add section
      return result
    of nnkReturnStmt:
      if cleanupDepth > 0:
        if returnLabel == nil:
          returnLabel = genSym(nskLabel, "earlyReturn")
          if not isVoid: returnValue = genSym(nskVar, "savedResult")
        result = newStmtList()
        if not isVoid:
          result.add newAssignment(returnValue, rewrite(n[0], knownNames,
            breakTarget, continueTarget, inTryScope))
        result.add nnkBreakStmt.newTree(returnLabel)
        return
      let halt = genHalt(envId)
      if n[0].kind == nnkEmpty or isVoid:
        let publish = handoff(newCall(completeSym, completionTarget))
        return quote do:
          `publish`
          `halt`
          return true
      else:
        if finalInput != nil and n[0].kind == nnkCall and n[0][0].eqIdent("_cpsReturnInput"):
          return quote do:
            when compiles(finishInput(`envId`, `envId`.`finalInput`, `firstWait`[])):
              if `envId`.fut == nil: `envId`.returnInput = true
              else: `completeSym`(`completionTarget`, `firstWait`, `envId`.`finalInput`)
            else:
              # Preserve converters and inferred return types at the source.
              `completeSym`(`completionTarget`, `firstWait`, `envId`.`finalInput`)
            `halt`
            return true
        let retVal = rewrite(n[0], knownNames, breakTarget, continueTarget, inTryScope)
        var publish =
          if lazyOutput: newCall(completeSym, completionTarget, firstWait, retVal)
          else: newCall(completeSym, completionTarget, retVal)
        if segments[activeStep].caught != "":
          # Evaluate the result in the handler, then notify its observers
          # with the delivering caller's original exception active.
          let answer = genSym(nskVar, "answer")
          publish[^1] = newCall(bindSym"move", answer)
          let notify = handoff(publish)
          publish = quote do:
            var `answer`: `innerResultType` = `retVal`
            `notify`
        return quote do:
          `publish`
          `halt`
          return true
    of nnkRaiseStmt:
      if inTryScope:
        if n[0].kind == nnkEmpty:
          return n.copyNimTree()
        let errExpr = rewrite(n[0], knownNames, breakTarget, continueTarget, inTryScope)
        if n[0].kind == nnkIdent and $n[0] == segments[activeStep].caught:
          # A suspended bare raise now names an already active exception.
          return quote do:
            when `errExpr` is ref CatchableError: leaveActiveFailure(`errExpr`)
            raise `errExpr`
        return nnkRaiseStmt.newTree(errExpr)
      let halt = genHalt(envId)
      if n[0].kind == nnkEmpty:
        let getCurExc = ident"getCurrentException"
        return quote do:
          `failSym`(`completionTarget`, cast[ref CatchableError](`getCurExc`()))
          `halt`
          return true
      else:
        let errExpr = rewrite(n[0], knownNames, breakTarget, continueTarget, inTryScope)
        let reject = rejectAwait(errExpr)
        return quote do:
          `reject`
          `halt`
          return true
    of nnkBreakStmt:
      if breakTarget >= 0: return jump(breakTarget)
      return n
    of nnkContinueStmt:
      if continueTarget >= 0: return jump(continueTarget)
      return n
    of nnkBlockStmt:
      # An unsplit block owns break, while continue still targets its loop.
      result = nnkBlockStmt.newTree(n[0], rewrite(n[1], knownNames, -1,
                                                 continueTarget, inTryScope))
    of nnkForStmt:
      # Non-split for loop (no await inside — still in the same step function).
      # Clear break/continue targets so that break/continue inside this loop
      # remain normal Nim break/continue instead of being rewritten as CPS
      # step transitions. Without this, `break` inside a non-split for loop
      # that's nested in a CPS-split while loop gets rewritten to
      # a jump to the outer loop exit, which bypasses any
      # enclosing try/finally blocks (e.g. withLock's release).
      result = n.copyNimNode()
      var bodyNames = knownNames
      for i in 0 ..< n.len - 2:
        excludeLoopBinding(bodyNames, n[i])
        result.add n[i].copyNimTree()
      result.add rewrite(n[^2], knownNames, breakTarget, continueTarget, inTryScope)
      result.add rewrite(n[^1], bodyNames, -1, -1, inTryScope)
    of nnkWhileStmt:
      # Same as nnkForStmt: non-split while loops should use normal
      # break/continue, not CPS step transitions.
      result = n.copyNimNode()
      # Condition
      result.add rewrite(n[0], knownNames, breakTarget, continueTarget, inTryScope)
      # Body: clear break/continue targets
      result.add rewrite(n[1], knownNames, -1, -1, inTryScope)
    of nnkExprColonExpr, nnkExprEqExpr:
      # Object constructor field or keyword arg: don't rewrite the field name (first child)
      result = n.copyNimNode()
      result.add n[0].copyNimTree()  # field name stays as-is
      result.add rewrite(n[1], knownNames, breakTarget, continueTarget, inTryScope)  # value is rewritten
    of nnkDotExpr:
      # Field access: rewrite the object (left) but not the field name (right)
      result = n.copyNimNode()
      result.add rewrite(n[0], knownNames, breakTarget, continueTarget, inTryScope)
      result.add n[1].copyNimTree()  # field name stays as-is
    of nnkTryStmt:
      # Preserve raise semantics within try/except/finally regions so local
      # handlers can intercept before we fail the root future.
      result = n.copyNimNode()
      let outerDepth = cleanupDepth
      if cleanupDepth >= 0 and n[^1].kind == nnkFinally: inc cleanupDepth
      for child in n:
        result.add rewrite(child, knownNames, breakTarget, continueTarget, true)
      cleanupDepth = outerDepth
    of nnkExceptBranch:
      # Don't rewrite the `as` variable binding in `except Type as e:`.
      # Also exclude the `as` variable from knownNames when rewriting the body.
      result = n.copyNimNode()
      var exceptKnown = knownNames
      for i in 0 ..< n.len - 1:
        let child = n[i]
        if child.kind == nnkInfix and child.len == 3 and $child[0] == "as":
          # except Type as varName — keep the infix node but don't rewrite the binding ident
          let asVarName = $child[2]
          exceptKnown.excl asVarName
          var infixCopy = child.copyNimNode()
          infixCopy.add child[0].copyNimTree()  # "as"
          infixCopy.add child[1].copyNimTree()  # Type
          infixCopy.add child[2].copyNimTree()  # varName (keep as ident)
          result.add infixCopy
        else:
          result.add child.copyNimTree()
      # Rewrite the body (last child) with the as var excluded
      result.add rewrite(n[^1], exceptKnown, breakTarget, continueTarget, inTryScope)
    of nnkSym:
      return n
    of nnkProcDef, nnkFuncDef, nnkLambda, nnkDo:
      result = rewriteCapturedRefs(n, knownNames, inferTypes = false)
    of nnkCall, nnkCommand:
      if n.len == 2 and n[0].eqIdent("_cpsArm"):
        let id = n[1]
        let action = genSym(nskProc, "deferredAction")
        let frame = genSym(nskParam, "frame")
        let frameType = makeGenericInst(envTypeName)
        let deferred = deferredBodies[id.intVal.int]
        var localNames = knownNames
        var locals: seq[VarInfo]
        collectLocals(deferred, locals)
        for local in locals:
          localNames.excl local.name
        var cleanup = rewriteCapturedRefs(deferred, localNames, inferTypes = false)
        if segments[activeStep].caught != "":
          # Unlike a normal step, cancellation cleanup may be called outside
          # guardFrame. Restore the caller before a failed cleanup propagates
          # to the next outer defer.
          let failure = genSym(nskVar, "cleanupFailure")
          let checked = quote do:
            try: `cleanup`
            except CatchableError as err: `failure` = err
          let scoped = handlerStep(checked)
          cleanup = quote do:
            var `failure`: ref CatchableError
            `scoped`
            if `failure` != nil:
              leaveActiveFailure(`failure`)
              raise `failure`
        return quote do:
          proc `action`(`frame`: Continuation) {.nimcall.} =
            let `envId` {.used.} = `frameType`(`frame`)
            `cleanup`
          armDeferred(`envId`, `id`, `action`)
      if n.len == 2 and n[0].eqIdent("_cpsDrain"):
        return newCall(bindSym"drainDeferred", envId, n[1])
      if n.len == 2 and n[0].eqIdent("_cpsBlockJump"):
        return jump(blockExits[n[1].intVal.int])
      # Normal call — rewrite children
      result = n.copyNimNode()
      for child in n:
        let suite = child.kind == nnkStmtList
        let outerDepth = cleanupDepth
        if cleanupDepth >= 0 and suite: inc cleanupDepth
        result.add rewrite(child, knownNames, breakTarget, continueTarget, inTryScope or suite)
        cleanupDepth = outerDepth
    else:
      result = n.copyNimNode()
      for child in n:
        result.add rewrite(child, knownNames, breakTarget, continueTarget, inTryScope)

  proc rewriteStatement(n: NimNode, names: HashSet[string],
                        breakTarget = -1, continueTarget = -1,
                        inTryScope = false): NimNode =
    cleanupDepth = 0
    var body = rewrite(n, names, breakTarget, continueTarget, inTryScope)
    cleanupDepth = -1
    if returnLabel == nil: return body
    # A labelled break unwinds native finally clauses first. Normal
    # fallthrough skips the exit actions, including when a finalizer raised
    # and a local handler caught the error instead of returning.
    let normal = genSym(nskLabel, "fallthrough")
    body = newStmtList(body, nnkBreakStmt.newTree(normal))
    let early = returnLabel
    let value = returnValue
    returnLabel = nil
    returnValue = nil
    let storage = if isVoid: newStmtList()
                  else: nnkVarSection.newTree(newIdentDefs(value, innerResultType.copyNimTree()))
    # Only the generated staging slot is ours. Any source binding that
    # a finally or a captured callback still observes stays intact.
    let finish = rewrite(nnkReturnStmt.newTree(
      if isVoid: newEmptyNode() else: newCall(bindSym"move", value)), names)
    body = quote do:
      `storage`
      block `early`:
        `body`
      `finish`
    result = nnkBlockStmt.newTree(normal, body)

  # A void callback cannot return the runner's handoff flag.
  proc fixCallbackReturns(n: NimNode): NimNode =
    # Only the outer return belongs to the void callback. A nested
    # routine still has its own result, even after a delayed failure.
    if n.kind in RoutineNodes: return n
    # An exception handler returning from a callback uses its published
    # future. The initial caller may no longer be on the stack.
    if lazyOutput and n.kind == nnkSym and n == firstWait:
      return newNilLit()
    if n.kind == nnkReturnStmt and n.len > 0 and n[0].kind != nnkEmpty:
      return nnkReturnStmt.newTree(newEmptyNode())
    result = n.copyNimNode()
    for child in n:
      result.add fixCallbackReturns(child)

  proc wrapExceptScope(body, envId: NimNode, scope: ExceptScope,
                       forCallback: bool): NimNode =
    ## Generate the same lexical handler for a step and for its suspended callback.
    let transitionBody =
      if forCallback: prepareResume(envId, scope.afterTry)
      else: jump(scope.afterTry)
    var tryNode = nnkTryStmt.newTree(newStmtList(body))
    for branch in scope.branches:
      var eb = nnkExceptBranch.newTree()

      if branch.hasAwait and branch.handlerContCount > 0:
        # A handler that suspends or exits a loop needs its own step.
        var exception: NimNode
        if branch.types.len <= 1 and branch.asVar != "":
          let kind = if branch.types.len == 1: branch.types[0] else: ident"CatchableError"
          exception = ident"_cpsExcLocal"
          eb.add nnkInfix.newTree(ident"as", kind.copyNimTree(), exception)
        else:
          for t in branch.types:
            eb.add t.copyNimTree()
          if branch.asVar != "":
            # Nim does not allow "as" on a multi-type except list.
            exception = quote do: cast[ref CatchableError](getCurrentException())

        var handlerBody = newStmtList()
        let asId = capturedField(handlerBinding(branch))
        if branch.asVar == "": exception = newCall(bindSym"getCurrentException")
        handlerBody.add quote do:
          `envId`.`asId` = `exception`
        if forCallback: handlerBody.add prepareResume(envId, branch.handlerContStartIdx)
        else: handlerBody.add jump(branch.handlerContStartIdx)
        eb.add handlerBody
      else:
        # No await in handler — inline as before
        # Add type matchers
        if branch.types.len > 0:
          for t in branch.types:
            if branch.asVar != "":
              eb.add nnkInfix.newTree(ident"as", t.copyNimTree(), ident(branch.asVar))
            else:
              eb.add t.copyNimTree()

        # Handler body: rewrite user code, exclude `as` var from known names
        var handlerBody = newStmtList()
        # A delayed delivery is still suspended when its status or read
        # operation raises. Publish the landing before entering user code.
        if forCallback: handlerBody.add transitionBody.copyNimTree()
        var handlerKnown = knownNames
        if branch.asVar != "":
          handlerKnown.excl branch.asVar
        for s in branch.body:
          handlerBody.add rewriteStatement(s, handlerKnown, inTryScope = true)

        if forCallback:
          handlerBody = fixCallbackReturns(handlerBody)
        else:
          handlerBody.add transitionBody.copyNimTree()
        eb.add handlerBody

      tryNode.add eb

    return tryNode

  proc wrapExceptScopes(body, envId: NimNode, seg: Segment, forCallback = false): NimNode =
    result = body
    for scope in seg.handlers:
      result = wrapExceptScope(result, envId, scope, forCallback)


  proc contractFailReturn(envId: NimNode): NimNode =
    let halt = genHalt(envId)
    quote do:
      `failSym`(`completionTarget`, newException(`cpsContractErrorSym`, `missingReturnMsg`))
      `halt`
      return true

  proc contractFailInCallback(envId: NimNode): NimNode =
    let halt = genHalt(envId)
    quote do:
      `failSym`(`completionTarget`, newException(`cpsContractErrorSym`, `missingReturnMsg`))
      `halt`

  # ---- Await code generation helpers ----

  proc guardFrame(envId, code: NimNode, skipped = newStmtList()): NimNode =
    # Keep errors inside the CPS boundary even when there is no user
    # handler. An exception escaping a resume callback would otherwise
    # leave the caller's future pending. Deferred frames guard their own body.
    let failure = ident"_cpsDeliveryFailure"
    let reject = rejectAwait(failure)
    if hasDefers:
      let release = handoff(newStmtList(skipped, newCall(bindSym"abandonResumePermit", envId)))
      return newCall(bindSym"withDeferredFrame", envId, code, release, failure, reject)
    let halt = genHalt(envId)
    result = quote do:
      try:
        `code`
      except CatchableError as `failure`:
        `reject`
        `halt`

  proc buildAfterReadActions(envId: NimNode, nextIdx: int):
      tuple[inline, callback: NimNode] =
    ## Build the transition/complete/contractFail code that runs after
    ## reading the awaited future's value. Returns inline and callback variants.
    if nextIdx < numSteps:
      result.inline = jump(nextIdx)
      result.callback = resumeAt(envId, nextIdx)
    else:
      if isVoid:
        let halt = genHalt(envId)
        result.inline = quote do:
          `completeSym`(`completionTarget`)
          `halt`
          return true
        result.callback = quote do:
          `completeSym`(`completionTarget`)
          `halt`
      else:
        result.inline = contractFailReturn(envId)
        result.callback = contractFailInCallback(envId)

  proc genAwaitDispatch(envId, source: NimNode, awaitTarget: string,
                        inlineAfterRead, callbackAfterRead: NimNode,
                        nextIdx: int, seg = Segment()): NimNode =
    ## Allocate the resume closure only if this await actually suspends.
    ## A closure declared directly in the step captures its locals at entry,
    ## even for futures that are already complete.
    let halt = genHalt(envId)
    let af = genSym(nskLet, "awaited")
    let observe = bindSym"observeFuture"
    let builtinFinished = finishedSym
    let builtinError = bindSym("hasError", brClosed)
    let snapshotSafe = genSym(nskConst, "snapshotSafe")
    let pending = ident"_cpsPending"
    let attach = genSym(nskProc, "attachResume")
    let incoming = genSym(nskParam, "incoming")
    let registration = genSym(nskVar, "registration")
    var inlineError: NimNode
    if seg.handlers.len > 0:
      inlineError = quote do:
        let failure = `getErrorSym`(`af`)
        leaveActiveFailure(failure)
        raise failure
    else:
      inlineError = newStmtList(rejectAwait(newCall(getErrorSym, af)), halt)

    let caller = if segments[activeStep].caught == "": newCall(bindSym"getCurrentException")
                 else: ident"_cpsHandlerCaller"
    var inlineBody = newStmtList()
    var readPending = newStmtList()
    if awaitTarget != "":
      let tf = capturedField(awaitTarget)
      let readValue = bindSym"awaitValue"
      let builtinRead = bindSym("read", brClosed)
      inlineBody.add quote do:
        when `af` is CpsFuture and `snapshotSafe`:
          `envId`.`tf` = `readValue`(`af`, `readSym`(`af`), `builtinRead`(`af`))
        else:
          assignAwait(`envId`, `af`, `caller`):
            `envId`.`tf` = `readSym`(`af`)
      readPending.add quote do:
        assignAwait(`envId`, `pending`, `caller`):
          `envId`.`tf` = `readSym`(`pending`)
    inlineBody.add inlineAfterRead

    proc makeResume(failed, err: NimNode, future = false): NimNode =
      # Do not let a user accessor escape into the dispatcher. Probe the
      # source once, under the same lexical handlers as the inline path.
      let skipped = newStmtList()
      let accepted = newStmtList()
      if future:
        skipped.add quote do:
          when `pending` is CpsVoidFuture:
            returnSkippedGrant(`envId`, `pending`)
        accepted.add quote do:
          when `pending` is CpsVoidFuture:
            preparePermitResume(`envId`, `pending`)
        accepted.add readPending
      # Returning a grant can immediately enter a different waiter. It
      # belongs to the delivering caller's scope, even on cancellation.
      let release = handoff(newStmtList(skipped.copyNimTree(), newCall(bindSym"abandonResumePermit", envId)))
      let resume = newStmtList()
      resume.add quote do:
        if `finishedSym`(`envId`.fut):
          `release`
          `halt`
          return
      if seg.handlers.len > 0:
        # Keep the transition out of the protected region. The next step
        # can run immediately and has its own set of lexical handlers.
        let success = genSym(nskLabel, "awaitSucceeded")
        let resolve = quote do:
          if `failed`:
            let failure = `err`
            leaveActiveFailure(failure)
            raise failure
          `accepted`
          break `success`
        let handled = wrapExceptScopes(resolve, envId, seg, forCallback = true)
        let resumeHandler = handoff(nnkDiscardStmt.newTree(newCall(runSym, envId)))
        resume.add quote do:
          block `success`:
            `handled`
            if `envId`.fn != nil:
              `resumeHandler`
            return
      else:
        let reject = rejectAwait(err)
        resume.add quote do:
          if `failed`:
            `reject`
            `halt`
            return
          `accepted`
      resume.add handoff(callbackAfterRead)
      handlerStep(guardFrame(envId, resume, skipped.copyNimTree()))

    proc preserveHandler(body: var NimNode, argument, typ: NimNode): NimNode =
      # A queued completion can run inside an unrelated native exception
      # handler. Restore its exception after all generated handlers leave,
      # including ones that return directly from the task. This static
      # helper captures nothing and is needed only for protected awaits.
      result = newStmtList()
      if seg.handlers.len == 0: return
      let deliver = genSym(nskProc, "deliverAwait")
      let invoke = body
      result.add quote do:
        proc `deliver`(`envId`: `envTypeInst`, `argument`: `typ`) {.nimcall.} =
          `invoke`
      body = quote do:
        let enclosing = getCurrentException()
        `deliver`(`envId`, `argument`)
        setCurrentException(enclosing)

    let suspendOutput = publishWait(envId)
    let query = quote do:
      checkedProbe(`envId`, `pending`, `snapshotSafe`, true, `caller`, `hasErrorSym`(`pending`))
    var guardedResume = makeResume(query, newCall(getErrorSym, pending), true)
    let delivery = preserveHandler(guardedResume, pending, newCall(ident"typeof", af))
    let watch = if hasDefers: newCall(bindSym"watchDeferredCancellation", envId)
                else: newStmtList()
    # The source is a fresh mutable temporary. Consuming it does not
    # mutate a named input that the caller uses again.
    # The source has already been evaluated once. An inline child needs
    # no future. A pending child hands off its existing future unchanged.
    let unwrapped = quote do:
      (when `source` is CpsPoll or `source` is VoidPoll: `source`.future else: `source`)
    var directBody = newStmtList()
    if awaitTarget.len > 0:
      let tf = capturedField(awaitTarget)
      directBody.add quote do:
        `envId`.`tf` = move(`source`.value)
    directBody.add inlineAfterRead.copyNimTree()
    result = newStmtList()
    result.add quote do:
      when `source` is CpsPoll or `source` is VoidPoll:
        if `source`.future == nil:
          `directBody`
    if awaitTarget.len == 0:
      # Owner-local, single-consumer I/O can keep the continuation directly.
      # Resume through the same cancellation, catch and defer guards as an
      # ordinary future. A declined registration returns a normal future.
      let resumeWait = genSym(nskProc, "resumeWait")
      let error = ident"_cpsFrameError"
      let hasError = quote do: `error` != nil
      var resumeFrame = makeResume(hasError, error)
      let frameDelivery = preserveHandler(resumeFrame, error, nnkRefTy.newTree(bindSym"CatchableError"))
      let fallback = genSym(nskVar, "fallback")
      let arm = handoff(newCall(bindSym"armFrame", source, envId, resumeWait, fallback))
      if not hasDefers and nextIdx < numSteps:
        # A successful local frame handoff has no result to copy and no
        # permit to transfer. Its target already checks cancellation on
        # entry. The dispatch and failure paths still guard before handoff.
        let setup = prepareResume(envId, nextIdx)
        let start = newCall(runSteps, envId, newLit(landing[nextIdx]))
        if lazyOutput: start.add newNilLit()
        let enter = bindSym"runInlineIfLocal"
        let direct = quote do:
          if `error` == nil:
            `enter`(`envId`):
              `setup`
              discard runWithHandlers(`protected`, `start`)
              return
        resumeFrame = newStmtList(direct, resumeFrame)
      result.add quote do:
        when `source` is FrameWait or `source` is OwnedFrameWait or `source` is FrameChoice:
          var `fallback`: CpsVoidFuture
          when `source` is FrameChoice:
            # A custom dispatcher may have completed before this await.
            # Let the ordinary finished check handle that result without
            # publishing a future or cancellation observer for the caller.
            `fallback` = move(`source`.future)
          if `fallback` == nil:
            `suspendOutput`
            `frameDelivery`
            proc `resumeWait`(frame: Continuation, `error`: ref CatchableError) {.nimcall.} =
              # The delivering callback keeps its frame until resume returns.
              let `envId` {.cursor.} = `envTypeInst`(frame)
              `resumeFrame`
            # Publish suspension before arm can deliver. A successful handoff
            # owns the frame, even when it has already queued the next step.
            `watch`
            `arm`
            if `fallback` == nil: return false
          let `af` {.cursor.} = `fallback`
        else:
          let `af` {.cursor.} = `unwrapped`
    else:
      result.add quote do:
        let `af` {.cursor.} = `unwrapped`
    let observation = genSym(nskLet, "awaitObservation")
    let status = bindSym"AwaitStatus"
    let subscribe = handoff(newCall(attach, envId, af))
    result.add quote do:
      when `af` is CpsFuture or `af` is CpsVoidFuture:
        `observe`(`envId`, `af`, `af`.finished, `hasErrorSym`(`af`),
                  `builtinFinished`(`af`), `builtinError`(`af`),
                  `observation`, `snapshotSafe`, `caller`)
      else:
        const `snapshotSafe` = false
        let `observation` =
          if not `af`.finished: `status`.pending
          elif `hasErrorSym`(`af`): `status`.failed
          else: `status`.succeeded
      if `observation` != `status`.pending:
        if `observation` == `status`.failed:
          `inlineError`
          return true
        when `af` is CpsVoidFuture:
          preparePermitResume(`envId`, `af`)
        `inlineBody`
      else:
        `delivery`
        proc `attach`(`incoming`: `envTypeInst`, `pending`: typeof(`af`)) {.nimcall.} =
          # A custom dispatcher can retain the callback while the frame
          # parks again. Take this registration before entering user code
          # so a nested or repeated delivery cannot resume the next wait.
          var `registration` = `incoming`
          `addCallbackSym`(`pending`, proc() =
            if `registration` == nil: return
            let `envId` = move(`registration`)
            `guardedResume`
          )
        `suspendOutput`
        `watch`
        # The source can finish between checking and subscribing. Its
        # callback then owns the next step, even when it runs immediately
        # and a dispatcher has already enqueued the same frame.
        `envId`.fn = nil
        `envId`.state = csSuspended
        `subscribe`
        return false

  proc genStepTransition(envId: NimNode, target: int): NimNode =
    if target >= 0 and target < numSteps:
      jump(target)
    else:
      buildAfterReadActions(envId, numSteps).inline

  # Helper: generate transition to next step (no await).
  proc generateTransition(seg: Segment, i: int, stepBody: var NimNode,
                          envId: NimNode) =
    let nextIdx = if seg.overrideNextIdx >= 0: seg.overrideNextIdx else: i + 1
    stepBody.add genStepTransition(envId, nextIdx)

  # Helper: generate the await handling code for a normal segment.
  proc generateNormalAwaitStep(seg: Segment, i: int, stepBody: var NimNode,
                                envId, envTypeName: NimNode) =
    let futExpr = awaitSource(rewrite(seg.awaitExpr, knownNames))
    let af = ident"awaitFut"
    stepBody.add quote do:
      var `af` = `futExpr`

    let nextIdx = if seg.overrideNextIdx >= 0: seg.overrideNextIdx else: i + 1
    let (inlineAfterRead, callbackAfterRead) = buildAfterReadActions(envId, nextIdx)

    stepBody.add genAwaitDispatch(envId, af, seg.awaitTarget,
                                  inlineAfterRead, callbackAfterRead, nextIdx, seg)

  proc genBranchAwaitOrTransition(br: IfBranchInfo, body: var NimNode,
                                    envId: NimNode) =
    ## Generate await dispatch or step transition for a branch with continuations.
    ## Used by both skIfDispatch and skWhileEntry code generation.
    let firstCont = segments[br.contStartIdx]
    if firstCont.hasAwait and firstCont.preStmts.len == 0 and
        firstCont.handlers.len == 0:
      let futExpr = awaitSource(rewrite(firstCont.awaitExpr, knownNames))
      let af = genSym(nskVar, "awaitFut")
      body.add quote do:
        var `af` = `futExpr`
      let contNextIdx = if firstCont.overrideNextIdx >= 0:
        firstCont.overrideNextIdx
      elif br.contStartIdx + 1 < numSteps: br.contStartIdx + 1
      else: numSteps
      let (inl, cb) = buildAfterReadActions(envId, contNextIdx)
      body.add genAwaitDispatch(envId, af, firstCont.awaitTarget, inl, cb, contNextIdx)
    else:
      body.add jump(br.contStartIdx)

  var terminal = finishedSym
  var prepareCheck = newStmtList()
  if numSteps > 2:
    terminal = genSym(nskTemplate, "isComplete")
    prepareCheck.add newCall(bindSym"defineRunCheck", terminal,
                             newDotExpr(frameIdent(), ident"fut"))
  var bodies = newSeq[NimNode](numSteps)
  for i in 0 ..< numSteps:
    if landing[i] != i: continue
    activeStep = i
    let seg = segments[i]
    let envId = frameIdent()
    var stepBody = newStmtList()

    let preambleHalt = genHalt(envId)
    let done =
      if lazyOutput: quote do: `envId`.fut != nil and `terminal`(`envId`.fut)
      else: quote do: `terminal`(`envId`.fut)
    let release = handoff(newCall(bindSym"abandonResumePermit", envId))
    stepBody.add quote do:
      if `done`:
        `release`
        `preambleHalt`
        return true
    if mayResume[i]:
      stepBody.add quote do:
        acceptResumePermit(`envId`)

    let brTarget = if seg.breakTargetIdx < numSteps: seg.breakTargetIdx else: -1
    let ctTarget = if seg.continueTargetIdx < numSteps: seg.continueTargetIdx else: -1

    case seg.kind
    of skNormal:
      for s in seg.preStmts:
        stepBody.add rewriteStatement(s, knownNames, brTarget, ctTarget, seg.handlers.len > 0)

      if seg.hasAwait:
        generateNormalAwaitStep(seg, i, stepBody, envId, envTypeName)
      else:
        generateTransition(seg, i, stepBody, envId)

    of skIfDispatch:
      for s in seg.preStmts:
        stepBody.add rewriteStatement(s, knownNames, brTarget, ctTarget, seg.handlers.len > 0)

      var ifStmt = nnkIfStmt.newTree()

      for br in seg.ifBranches:
        var branchBody = newStmtList()
        for s in br.preStmts:
          branchBody.add rewriteStatement(s, knownNames, brTarget, ctTarget, seg.handlers.len > 0)

        if br.hasAwait and br.contCount > 0:
          genBranchAwaitOrTransition(br, branchBody, envId)
        else:
          branchBody.add genStepTransition(envId, seg.afterIfIdx)

        if br.condition.kind == nnkEmpty:
          ifStmt.add nnkElse.newTree(branchBody)
        else:
          ifStmt.add nnkElifBranch.newTree(
            rewrite(br.condition, knownNames), branchBody)

      stepBody.add ifStmt

      # Fallthrough (no else branch matched)
      if seg.ifBranches.len > 0 and seg.ifBranches[^1].condition.kind != nnkEmpty:
        stepBody.add genStepTransition(envId, seg.afterIfIdx)

    of skWhileEntry:
      let afterWhileStep = if seg.afterWhileIdx < numSteps: seg.afterWhileIdx else: -1
      let whCtTarget = seg.whileCondStepIdx

      for s in seg.preStmts:
        stepBody.add rewriteStatement(s, knownNames, afterWhileStep, whCtTarget, seg.handlers.len > 0)

      let whileCond = rewrite(seg.whileCond, knownNames, afterWhileStep, whCtTarget)
      let br = seg.whileBodyBranch

      var trueBody = newStmtList()
      for s in br.preStmts:
        trueBody.add rewriteStatement(s, knownNames, afterWhileStep, whCtTarget, seg.handlers.len > 0)

      if br.hasAwait and br.contCount > 0:
        genBranchAwaitOrTransition(br, trueBody, envId)
      else:
        # No await in while body — loop back to condition
        trueBody.add jump(whCtTarget)

      let falseBody = newStmtList(genStepTransition(envId, afterWhileStep))

      stepBody.add nnkIfStmt.newTree(
        nnkElifBranch.newTree(whileCond, trueBody),
        nnkElse.newTree(falseBody)
      )

    bodies[i] = handlerStep(guardFrame(envId, wrapExceptScopes(stepBody, envId, seg)))

  let startIndex = genSym(nskParam, "start")
  let env = frameIdent()
  let afterStep = nnkReturnStmt.newTree(newLit(lazyOutput))
  # Each label encloses the dispatcher and all earlier steps in this
  # group. Exiting a block unwinds lexical cleanup, then enters the
  # destination with exactly the same guards as a fresh callback.
  let invalid = nnkElse.newTree(nnkReturnStmt.newTree(newLit(false)))
  var groups = nnkCaseStmt.newTree(current)
  for first in countup(0, numSteps - 1, BlockStates):
    let last = min(first + BlockStates, numSteps) - 1
    let enter = nnkCaseStmt.newTree(current)
    var body = newStmtList(enter)
    for i in first .. last:
      if bodies[i] == nil: continue
      let label = exits[i]
      enter.add nnkOfBranch.newTree(newLit(i), newStmtList(nnkBreakStmt.newTree(label)))
      let step = newStmtList(bodies[i], afterStep.copyNimTree())
      body = newStmtList(nnkBlockStmt.newTree(label, body),
                         nnkBlockStmt.newTree(newEmptyNode(), step))
    if enter.len == 1: continue
    enter.add invalid.copyNimTree()
    if numSteps <= BlockStates:
      groups = body
    else:
      let span = nnkInfix.newTree(ident"..", newLit(first), newLit(last))
      groups.add nnkOfBranch.newTree(span, body)
  if numSteps > BlockStates: groups.add invalid

  var dispatcher = quote do:
    # The caller or delivering wait owns the frame across this call.
    # True asks the caller to return that same frame, even on a failed
    # operation. False maps to nil after handoff or an invalid entry.
    proc `runner`(`env`: `envTypeInst`, `startIndex`: int):
                  bool {.nimcall.} =
      var `current` = `startIndex`
      `prepareCheck`
      while true:
        block `advance`:
          `groups`
  if lazyOutput:
    dispatcher[3].add newIdentDefs(firstWait, nnkPtrTy.newTree(pollType.copyNimTree()))
  var boxTypes = initOrderedTable[string, NimNode]()
  if shareLocals:
    proc ownCallbacks(n: NimNode) =
      if n.kind == nnkAsgn and n[0].isFrameField and n[1].kind in {nnkLambda, nnkDo}:
        n[1] = closeOverLocals(n[1], shared)
      else:
        for part in n: ownCallbacks(part)
    ownCallbacks(dispatcher)
  if shared.len > 0:
    for def in bindings:
      if def.kind == nnkIdentDefs and $def[0] in shared:
        let box = nnkBracketExpr.newTree(bindSym"CpsCapture", def[1])
        def[1] = box
        boxTypes[$def[0]] = box
    dispatcher = accessCaptures(dispatcher, shared)
  # Inspect lowered accesses, including closures and implicit format
  # arguments. Keep the original initialization point for every use.
  if hasOptionalInit:
    proc references(node, field: NimNode): int =
      if node.kind == nnkDotExpr and node[1] == field: return 1
      for part in node:
        result += references(part, field)
        if result > 1: break
    proc settle(node: NimNode) =
      for i, part in node.pairs:
        if part.kind == nnkCall and part[0].eqIdent("_cpsInitIfUsed"):
          let init = part[1]
          node[i] = if references(dispatcher, init[0][1]) > 1: init
                    else: newStmtList()
        else: settle(part)
    settle(dispatcher)
  appendPragmas(dispatcher, stepPragmas)
  addUnreachableWarningPragma(dispatcher)
  applyGenericParams(dispatcher)

  # ============================================================
  # Phase 4: Generate wrapper proc
  # ============================================================

  let firstStep = entry(0)
  let envLocal = genSym(nskVar, "env")
  var wrapperBody = newStmtList()

  # Construct the frame with its captured parameters already in place.
  # Reusing a cell and allocating a new one apply the same initializers.
  proc initializedFrame(typ: NimNode): NimNode =
    result = nnkObjConstr.newTree(typ)
    if useCell:
      result.add nnkExprColonExpr.newTree(ident"activeCell", newLit(true))
    for (name, _) in procParams:
      let field = capturedField(name)
      if $field notin shared:
        result.add nnkExprColonExpr.newTree(field, ident(name))
    for name, t in boxTypes:
      let init = nnkObjConstr.newTree(t.copyNimTree())
      for (param, _) in procParams:
        if name == $capturedField(param):
          init.add nnkExprColonExpr.newTree(ident"value", ident(param))
      result.add nnkExprColonExpr.newTree(ident(name), init)

  let newFrame = initializedFrame(envTypeInst)
  if useCell:
    let take = newCall(nnkBracketExpr.newTree(bindSym"acquireFrame", envTypeInst))
    let reuse =
      if pairedSteps:
        quote do:
          (if `slot` != nil: `take` else: nil)
      else:
        take
    let existing = initializedFrame(quote do: typeof(`envLocal`[]))
    let eligible = newCall(bindSym"reusableFrame", envTypeInst)
    wrapperBody.add quote do:
      # Exclude oversized frames at compile time. Their constructor
      # must not create a stack-sized copy in an unreachable branch.
      when `eligible`:
        var `envLocal` = `reuse`
        if `envLocal` == nil:
          `envLocal` = `newFrame`
        else:
          `envLocal`[] = `existing`
      else:
        var `envLocal` = `newFrame`
  else:
    wrapperBody.add quote do:
      var `envLocal` = `newFrame`
  wrapperBody.add quote do:
    `envLocal`.fn = `firstStep`
    `envLocal`.state = csRunning
    `envLocal`.runtimeOwner =
      cast[`cpsRuntimeTypeSym`](`currentRuntimePointerSym`())

  let retire = bindSym"storeFrame"
  if lazyOutput:
    let enter = bindSym"runInlineIfLocal"
    let settledFrame = genSym(nskLet, "ready")
    let target = if pairedSteps: slot else: nnkAddr.newTree(ident"result")
    let transfer =
      if finalInput == nil: newStmtList()
      else:
        quote do:
          when compiles(finishInput(`settledFrame`, `settledFrame`.`finalInput`, `target`[])):
            if `settledFrame`.returnInput:
              finishInput(`settledFrame`, `settledFrame`.`finalInput`, `target`[])
    let settledOwner = genSym(nskVar, "settled")
    let release =
      if useCell:
        quote do: `retire`[`envTypeInst`](move(`settledOwner`))
      else:
        newStmtList()
    let attempt = quote do:
      `enter`(`envLocal`):
        # Keep the owner here. Borrowing a moved temporary can keep it
        # alive across finishInput and the frame pool's uniqueness check.
        if not runWithHandlers(`protected`, `runSteps`(`envLocal`, 0, `target`)):
          return
        var `settledOwner`: Continuation = move(`envLocal`)
        if `target`[].future == nil:
          let `settledFrame` {.cursor.} = `envTypeInst`(`settledOwner`)
          if `settledFrame`.fut == nil:
            `transfer`
            `release`
          else:
            `target`[].future = `settledFrame`.fut
        return
    if pairedSteps:
      wrapperBody.add quote do:
        if `slot` != nil: `attempt`
    else:
      wrapperBody.add attempt

  let fresh = newOutput()
  wrapperBody.add quote do:
    `envLocal`.fut = `fresh`
    `setFutureRootContinuationSym`(`envLocal`.fut, `envLocal`)

  # Dispatch can run the continuation on another worker immediately.
  # Retain the result first and transfer the environment without a caller
  # alias that ORC would otherwise release on the submitting thread.
  let wrapperFuture = genSym(nskVar, "cpsResult")
  wrapperBody.add quote do:
    var `wrapperFuture` = `envLocal`.fut
  if polling and lazyOutput:
    wrapperBody.add quote do:
      discard `runSym`(move(`envLocal`))
  else:
    let enter = bindSym"runInlineIfLocal"
    let start = newCall(runSteps, newCall(bindSym"move", envLocal), newLit(0))
    if pairedSteps: start.add newNilLit()
    wrapperBody.add quote do:
      `enter`(`envLocal`):
        discard runWithHandlers(`protected`, `start`)
      if `envLocal` != nil:
        discard `runSym`(move(`envLocal`))
  if polling:
    wrapperBody.add quote do:
      result.future = move(`wrapperFuture`)
  else:
    wrapperBody.add quote do:
      return move(`wrapperFuture`)

  let wrapperProc = newProc(name = procName, params = buildWrapperParams(), body = wrapperBody)
  appendPragmas(wrapperProc, wrapperPragmas)
  applyGenericParams(wrapperProc)

  # Forward declare wrapper proc for recursive self-calls
  let wrapperFwd = newProc(name = procName, params = buildWrapperParams(), body = newEmptyNode())
  appendPragmas(wrapperFwd, wrapperPragmas)
  applyGenericParams(wrapperFwd)

  # Forward-declare only the entries that can be reached from outside.
  var forwardDecls, stepProcs: seq[NimNode]
  for index, name in entries:
    if name == nil: continue
    let cp = ident"c"
    let start = newLit(index)
    let runBody =
      if lazyOutput:
        quote do:
          runWithHandlers(`protected`, `runSteps`(`envTypeInst`(`cp`), `start`, nil))
      else: quote do: runWithHandlers(`protected`, `runSteps`(`envTypeInst`(`cp`), `start`))
    let step = quote do:
      proc `name`(`cp`: sink Continuation): Continuation {.nimcall.} =
        if `runBody`: return move(`cp`)
        return nil
    appendPragmas(step, stepPragmas)
    applyGenericParams(step)
    let fwd = step.copyNimTree()
    fwd[6] = newEmptyNode()
    forwardDecls.add fwd
    stepProcs.add step

  result = newStmtList()
  if localDecls.len == 0:
    if pairedSteps: result.add announce(wrapperFwd)
    else: result.add wrapperFwd
  else:
    result.add localDecls
  for ta in typeAliases:
    result.add ta
  result.add typeSection
  for fd in forwardDecls:
    result.add fd
  result.add dispatcher
  for sp in stepProcs:
    result.add sp
  if localDecls.len > 0:
    result.add wrapperBody
    wrapperProc[6] = result
    result = newStmtList()
  if pairedSteps:
    result.add privateEntry(wrapperProc)
    result.add publicEntry()
  else: result.add wrapperProc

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

## Expand the CPS future mode operation for the current transform.
template cpsFutureMode*(mode: untyped) {.pragma.}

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
    stack: seq[tuple[id: int, action: Action]]

# Only procedures with defers carry this state. Actions are plain functions
# taking the frame explicitly, avoiding a frame -> closure -> frame cycle.
proc armDeferred(env: auto, id: int, action: auto) =
  env.cpsDeferred.stack.add (id, action)

proc drainDeferred(env: auto, first: int) =
  var failure: ref CatchableError
  while env.cpsDeferred.stack.len > 0 and env.cpsDeferred.stack[^1].id >= first:
    let item = env.cpsDeferred.stack.pop()
    try:
      item.action(env)
    except CatchableError as err:
      failure = err  # The remaining outer defers must still run.
  if failure != nil:
    raise failure

proc failDeferred(env: auto, err: ref CatchableError) =
  try:
    drainDeferred(env, 0)
  except CatchableError as cleanupError:
    fail(env.fut, cleanupError)
    return
  fail(env.fut, err)

template completeDeferred(env, value: untyped) =
  block:
    # Evaluate the return expression while its resources are still valid.
    let answer: typeof(read(env.fut)) = value
    drainDeferred(env, 0)
    complete(env.fut, answer)

template completeDeferred(env: untyped) =
  drainDeferred(env, 0)
  complete(env.fut)

proc cancelDeferred(env: auto) =
  # A cancellation may arrive while another worker still uses a resource.
  # Only an idle frame can be claimed, either here or by the last step out.
  var idle = 0
  if env.fut.isCancelled and
      env.cpsDeferred.active.compareExchange(idle, -1, moAcquireRelease, moAcquire):
    try:
      drainDeferred(env, 0)
    except CatchableError:
      discard  # Cancellation is already the published outcome.

proc watchDeferredCancellation(env: auto) =
  # Install once, only when suspending with live cleanup actions.
  if env.cpsDeferred.watching or env.cpsDeferred.stack.len == 0: return
  env.cpsDeferred.watching = true
  env.fut.addCallback(proc() = cancelDeferred(env))

proc enterDeferred[Action](state: var DeferredState[Action]): bool =
  var active = state.active.load(moAcquire)
  while active >= 0:
    if state.active.compareExchange(active, active + 1, moAcquireRelease, moAcquire):
      return true

template withDeferredFrame(env, body: untyped) =
  # A step returns its frame by sink. Keep a separate owner until after
  # the finally block has released this step's claim.
  let owner = env
  if enterDeferred(owner.cpsDeferred):
    try:
      body
    except CatchableError as err:
      failDeferred(owner, err)
      owner.fn = nil
      owner.state = csFinished
    finally:
      if owner.cpsDeferred.active.fetchSub(1, moAcquireRelease) == 1:
        cancelDeferred(owner)
  else:
    # A cancellation observer may have drained the frame before the
    # already queued acquisition callback arrived.
    abandonResumePermit(owner)

# ---- NimNode construction helpers ----

proc newIdentDefs(name: NimNode, typ = newEmptyNode(),
                  defVal = newEmptyNode()): NimNode =
  ## Shorthand for nnkIdentDefs.newTree(name, typ, defVal).
  nnkIdentDefs.newTree(name, typ, defVal)

proc frameIdent(): NimNode =
  ## Shared by a step and the callbacks it emits. The leading underscore
  ## keeps a user parameter, closure binding or template named env distinct.
  ident"_cpsFrame"

proc capturedField(name: string, cursorField = false): NimNode =
  ## Keep user bindings separate from Continuation fields and frame metadata.
  ## A suffix preserves Nim's distinction between e.g. state and State.
  let field = ident(name & "_cpsLocal")
  if cursorField:
    return nnkPragmaExpr.newTree(field, nnkPragma.newTree(ident"cursor"))
  field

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

proc preserveReraise(n: NimNode, binding: var string): NimNode =
  ## A continuation does not inherit the original exception stack. Retain
  ## the caught error only if this handler will need it for a bare raise.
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

macro cps*(prc: untyped): untyped =
  ## Transform the CPS syntax at compile time.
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
  let newTypedFutureSym =
    if futureCtorMode == fcmShared: bindSym"newCpsFuture"
    else: bindSym"newLocalCpsFuture"
  let newVoidFutureSym =
    if futureCtorMode == fcmShared: bindSym"newCpsVoidFuture"
    else: bindSym"newLocalCpsVoidFuture"
  let completedTypedFutureSym =
    if futureCtorMode == fcmShared: bindSym"completedFuture"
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
  elif returnType.kind == nnkBracketExpr and $returnType[0] == "CpsFuture":
    isVoid = false
    innerResultType = returnType[1]
    futureType = returnType
  elif returnType.kind == nnkIdent and $returnType == "CpsVoidFuture":
    isVoid = true
    futureType = ident"CpsVoidFuture"
    innerResultType = newEmptyNode()
  else:
    error("CPS proc must return CpsFuture[T] or CpsVoidFuture", prc)

  # Check for `result` usage in the proc body (conflicts with step function return value)
  proc checkForResult(n: NimNode) =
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
    # Rewrite `return expr` → `return completedFuture[T](expr)`
    # Rewrite `return` → `return completedVoidFuture()`
    # Don't descend into nested procs/lambdas.
    proc rewriteReturns(n: NimNode): NimNode =
      case n.kind
      of nnkProcDef, nnkFuncDef, nnkLambda, nnkDo:
        return n  # don't rewrite returns inside nested procs
      of nnkReturnStmt:
        if isVoid or n[0].kind == nnkEmpty:
          return nnkReturnStmt.newTree(newCall(completedVoidFutureSym))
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
          return `completedVoidFutureSym`()
        except CatchableError as `e`:
          return `failedVoidFutureSym`(`e`)
    else:
      let e = ident"e"
      # For typed procs, the body should contain return statements (rewritten above).
      # The try/except catches any raised exceptions and returns a failed future.
      fastBody.add quote do:
        try:
          `rewrittenBody`
          return `failedTypedFutureSym`[`innerResultType`](
            newException(`cpsContractErrorSym`, `missingReturnMsg`)
          )
        except CatchableError as `e`:
          return `failedTypedFutureSym`[`innerResultType`](`e`)

    let fastProc = newProc(name = procName, params = buildWrapperParams(), body = fastBody)
    appendPragmas(fastProc, wrapperPragmas)
    addUnreachableWarningPragma(fastProc)
    applyGenericParams(fastProc)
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

  # Collect proc parameters
  let procParams = collect:
    for i in 1 ..< params.len:
      let identDef = params[i]
      for nameNode in identDef.identDefNames:
        let name = bindingName(nameNode)
        var typ = identDef[^2]
        if typ.kind == nnkEmpty and identDef[^1].kind != nnkEmpty:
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
        # Push return to next segment's pre-statements
        currentPre.add nnkReturnStmt.newTree(ident(tmpName))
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
        if branch.hasAwait and branch.asVar != "" and branch.asVar notin seenNames:
          let excType = if branch.types.len == 1:
            nnkRefTy.newTree(branch.types[0].copyNimTree())
          else:
            nnkRefTy.newTree(ident"CatchableError")
          localVars.add VarInfo(
            name: branch.asVar,
            typ: excType,
            defVal: newEmptyNode()
          )
          seenNames.incl branch.asVar
          knownNames.incl branch.asVar

  let envTypeName = ident(procBaseName & "Env")
  var envFields = nnkRecList.newTree()
  envFields.add newIdentDefs(ident"fut", futureType)
  if hasDefers:
    let actionType = if "gcsafe" in seenStepPragmas: bindSym"SafeDeferredAction"
                     else: bindSym"DeferredAction"
    envFields.add newIdentDefs(ident"cpsDeferred",
      nnkBracketExpr.newTree(bindSym"DeferredState", actionType))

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
      # default(Type) has no address. Only during type inference, substitute
      # the corresponding pointer type instead of taking an rvalue's address.
      if inferTypes and n.kind == nnkCommand and n.len == 2 and
         n[0].kind == nnkIdent and $n[0] == "addr":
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

  # Add local variable fields first (original ordering preserved for env layout)
  proc hasClosureProcPragma(typeExpr: NimNode): bool =
    if typeExpr.kind != nnkProcTy or typeExpr.len < 2:
      return false
    let pragmaNode = typeExpr[1]
    if pragmaNode.kind != nnkPragma:
      return false
    for p in pragmaNode:
      if p.kind == nnkIdent and $p == "closure":
        return true
      if p.kind == nnkExprColonExpr and p.len == 2 and
         p[0].kind == nnkIdent and $p[0] == "closure":
        return true
    return false

  for v in localVars:
    if v.typ.kind != nnkEmpty:
      let useCursor = hasClosureProcPragma(v.typ)
      envFields.add newIdentDefs(capturedField(v.name, useCursor), v.typ)
    elif v.defVal.kind in {nnkLambda, nnkDo}:
      # Lambda values: build explicit proc type with {.closure.} pragma
      # to avoid nimcall/closure mismatch after rewriting captures env.
      # Marking those fields as `.cursor` breaks env->closure->env ARC cycles.
      let closureType = nnkProcTy.newTree(
        v.defVal[3].copyNimTree(), nnkPragma.newTree(ident"closure"))
      envFields.add newIdentDefs(capturedField(v.name, true), closureType)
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
  let finishedSym = ident"finished"
  let failSym = if hasDefers: bindSym"failDeferred" else: bindSym"fail"
  let completeSym = if hasDefers: bindSym"completeDeferred" else: bindSym"complete"
  let completionTarget = if hasDefers: frameIdent() else: newDotExpr(frameIdent(), ident"fut")
  let runSym = bindSym"run"
  let currentRuntimePointerSym = bindSym"currentRuntimePointer"
  let cpsRuntimeTypeSym = bindSym"CpsRuntime"
  let setFutureRootContinuationSym = bindSym"setFutureRootContinuation"

  proc genHalt(envId: NimNode): NimNode =
    ## Generate `env.state = csFinished; env.fn = nil` (marks continuation done).
    quote do:
      `envId`.state = csFinished
      `envId`.fn = nil

  # Forward-declare stepNames so rewrite() can reference it for
  # block exit resolution. Populated after Phase 1.
  var stepNames: seq[NimNode]

  # Native try/finally blocks, including those introduced by statement
  # templates, can still refer to the current frame while unwinding. Stage
  # their returns until cleanup has run, before moving the frame or waking
  # another task that could immediately try to acquire the same lock.
  var cleanupDepth = -1  # -1 outside a statement, 0 outside native cleanup
  var returnLabel, returnValue, jumpLabel: NimNode

  proc jumpTo(target: NimNode): NimNode =
    let env = frameIdent()
    result = newStmtList(newAssignment(newDotExpr(env, ident"fn"), target))
    if cleanupDepth > 0:
      if jumpLabel == nil: jumpLabel = genSym(nskLabel, "earlyJump")
      result.add nnkBreakStmt.newTree(jumpLabel)
    else:
      result.add nnkReturnStmt.newTree(env)

  proc rewrite(n: NimNode, knownNames: HashSet[string],
               breakTarget: NimNode = nil,
               continueTarget: NimNode = nil,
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
                result.add newAssignment(
                  field,
                  rewrite(defVal, knownNames, breakTarget, continueTarget, inTryScope)
                )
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
        return quote do:
          `completeSym`(`completionTarget`)
          `halt`
          return `envId`
      else:
        let retVal = rewrite(n[0], knownNames, breakTarget, continueTarget, inTryScope)
        return quote do:
          `completeSym`(`completionTarget`, `retVal`)
          `halt`
          return `envId`
    of nnkRaiseStmt:
      if inTryScope:
        if n[0].kind == nnkEmpty:
          return n.copyNimTree()
        let errExpr = rewrite(n[0], knownNames, breakTarget, continueTarget, inTryScope)
        return nnkRaiseStmt.newTree(errExpr)
      let halt = genHalt(envId)
      if n[0].kind == nnkEmpty:
        let getCurExc = ident"getCurrentException"
        return quote do:
          `failSym`(`completionTarget`, cast[ref CatchableError](`getCurExc`()))
          `halt`
          return `envId`
      else:
        let errExpr = rewrite(n[0], knownNames, breakTarget, continueTarget, inTryScope)
        return quote do:
          `failSym`(`completionTarget`, `errExpr`)
          `halt`
          return `envId`
    of nnkBreakStmt:
      if breakTarget != nil: return jumpTo(breakTarget)
      return n
    of nnkContinueStmt:
      if continueTarget != nil: return jumpTo(continueTarget)
      return n
    of nnkBlockStmt:
      # An unsplit block owns break, while continue still targets its loop.
      result = nnkBlockStmt.newTree(n[0], rewrite(n[1], knownNames, nil,
                                                 continueTarget, inTryScope))
    of nnkForStmt:
      # Non-split for loop (no await inside — still in the same step function).
      # Clear break/continue targets so that break/continue inside this loop
      # remain normal Nim break/continue instead of being rewritten as CPS
      # step transitions. Without this, `break` inside a non-split for loop
      # that's nested in a CPS-split while loop gets rewritten to
      # `env.fn = outerBreakTarget; return env`, which bypasses any
      # enclosing try/finally blocks (e.g. withLock's release).
      result = n.copyNimNode()
      var bodyNames = knownNames
      for i in 0 ..< n.len - 2:
        excludeLoopBinding(bodyNames, n[i])
        result.add n[i].copyNimTree()
      result.add rewrite(n[^2], knownNames, breakTarget, continueTarget, inTryScope)
      result.add rewrite(n[^1], bodyNames, nil, nil, inTryScope)
    of nnkWhileStmt:
      # Same as nnkForStmt: non-split while loops should use normal
      # break/continue, not CPS step transitions.
      result = n.copyNimNode()
      # Condition
      result.add rewrite(n[0], knownNames, breakTarget, continueTarget, inTryScope)
      # Body: clear break/continue targets
      result.add rewrite(n[1], knownNames, nil, nil, inTryScope)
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
        let cleanup = rewriteCapturedRefs(deferred, localNames, inferTypes = false)
        return quote do:
          proc `action`(`frame`: Continuation) {.nimcall.} =
            let `envId` {.used.} = `frameType`(`frame`)
            `cleanup`
          armDeferred(`envId`, `id`, `action`)
      if n.len == 2 and n[0].eqIdent("_cpsDrain"):
        return newCall(bindSym"drainDeferred", envId, n[1])
      if n.len == 2 and n[0].eqIdent("_cpsBlockJump"):
        return jumpTo(stepNames[blockExits[n[1].intVal.int]])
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
                        breakTarget: NimNode = nil, continueTarget: NimNode = nil,
                        inTryScope = false): NimNode =
    cleanupDepth = 0
    var body = rewrite(n, names, breakTarget, continueTarget, inTryScope)
    cleanupDepth = -1
    if returnLabel == nil and jumpLabel == nil: return body
    # A labelled break unwinds native finally clauses first. Normal
    # fallthrough skips the exit actions, including when a finalizer raised
    # and a local handler caught the error instead of returning.
    let normal = genSym(nskLabel, "fallthrough")
    body = newStmtList(body, nnkBreakStmt.newTree(normal))
    if returnLabel != nil:
      let early = returnLabel
      let value = returnValue
      returnLabel = nil
      returnValue = nil
      let storage = if isVoid: newStmtList()
                    else: nnkVarSection.newTree(newIdentDefs(value, innerResultType.copyNimTree()))
      let finish = rewrite(nnkReturnStmt.newTree(
        if isVoid: newEmptyNode() else: value), names)
      body = quote do:
        `storage`
        block `early`:
          `body`
        `finish`
    if jumpLabel != nil:
      let jump = jumpLabel
      let env = frameIdent()
      jumpLabel = nil
      body = quote do:
        block `jump`:
          `body`
        return `env`
    result = nnkBlockStmt.newTree(normal, body)

  # Helper: in callback context, `return env` is invalid (callback returns void).
  # Replace `return <expr>` with bare `return`.
  proc fixCallbackReturns(n: NimNode): NimNode =
    if n.kind == nnkReturnStmt and n.len > 0 and n[0].kind != nnkEmpty:
      return nnkReturnStmt.newTree(newEmptyNode())
    result = n.copyNimNode()
    for child in n:
      result.add fixCallbackReturns(child)

  # Populate stepNames (forward-declared before rewrite()) now that Phase 1
  # is complete and we know the segment count.
  let numSteps = segments.len
  for i in 0 ..< numSteps:
    stepNames.add ident(procBaseName & "Step" & $i)

  # Keep bare idents for proc definitions; instantiate stepNames for transitions
  # Sequences share their backing storage after assignment, so make an actual
  # copy before replacing stepNames with generic instantiations.
  let stepBareNames = stepNames.mapIt(it.copyNimTree())
  if isGeneric:
    for i in 0 ..< numSteps:
      stepNames[i] = makeGenericInst(stepBareNames[i])
  let envTypeInst = makeGenericInst(envTypeName)

  proc wrapExceptScope(body, envId: NimNode, scope: ExceptScope,
                       forCallback: bool): NimNode =
    ## Generate the same lexical handler for a step and for its suspended callback.
    let afterStep = stepNames[scope.afterTry]
    let transitionBody = if forCallback:
      quote do:
        `envId`.fn = `afterStep`
        discard `runSym`(`envId`)
    else:
      quote do:
        `envId`.fn = `afterStep`
        return `envId`
    var tryNode = nnkTryStmt.newTree(newStmtList(body))
    for branch in scope.branches:
      var eb = nnkExceptBranch.newTree()

      if branch.hasAwait and branch.handlerContCount > 0:
        # A handler that suspends or exits a loop needs its own step.
        let handlerStep = stepNames[branch.handlerContStartIdx]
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
        if branch.asVar != "":
          let asId = capturedField(branch.asVar)
          handlerBody.add quote do:
            `envId`.`asId` = `exception`
        if forCallback:
          handlerBody.add quote do:
            `envId`.fn = `handlerStep`
            discard `runSym`(`envId`)
        else:
          handlerBody.add quote do:
            `envId`.fn = `handlerStep`
            return `envId`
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
        var handlerKnown = knownNames
        if branch.asVar != "":
          handlerKnown.excl branch.asVar
        for s in branch.body:
          handlerBody.add rewriteStatement(s, handlerKnown, inTryScope = true)

        # After handler: transition to afterTryStep
        handlerBody.add transitionBody.copyNimTree()
        if forCallback:
          handlerBody = fixCallbackReturns(handlerBody)
        eb.add handlerBody

      tryNode.add eb

    return tryNode

  proc wrapExceptScopes(body, envId: NimNode, seg: Segment, forCallback = false): NimNode =
    result = body
    for scope in seg.handlers:
      result = wrapExceptScope(result, envId, scope, forCallback)

  var stepProcs: seq[NimNode]

  proc contractFailReturn(envId: NimNode): NimNode =
    let halt = genHalt(envId)
    quote do:
      `failSym`(`completionTarget`, newException(`cpsContractErrorSym`, `missingReturnMsg`))
      `halt`
      return `envId`

  proc contractFailInCallback(envId: NimNode): NimNode =
    let halt = genHalt(envId)
    quote do:
      `failSym`(`completionTarget`, newException(`cpsContractErrorSym`, `missingReturnMsg`))
      `halt`

  # ---- Await code generation helpers ----

  proc guardFrame(envId, code: NimNode): NimNode =
    # Keep errors inside the CPS boundary even when there is no user
    # handler. An exception escaping a resume callback would otherwise
    # leave the caller's future pending. Deferred frames guard their own body.
    if hasDefers:
      return newCall(bindSym"withDeferredFrame", envId, code)
    let halt = genHalt(envId)
    result = quote do:
      try:
        `code`
      except CatchableError as err:
        `failSym`(`completionTarget`, err)
        `halt`

  proc buildAfterReadActions(envId: NimNode, nextIdx: int):
      tuple[inline, callback: NimNode] =
    ## Build the transition/complete/contractFail code that runs after
    ## reading the awaited future's value. Returns inline and callback variants.
    if nextIdx < numSteps:
      let nextStep = stepNames[nextIdx]
      result.inline = quote do:
        `envId`.fn = `nextStep`
        return `envId`
      result.callback = quote do:
        `envId`.fn = `nextStep`
        discard `runSym`(`envId`)
    else:
      if isVoid:
        let halt = genHalt(envId)
        result.inline = quote do:
          `completeSym`(`completionTarget`)
          `halt`
          return `envId`
        result.callback = quote do:
          `completeSym`(`completionTarget`)
      else:
        result.inline = contractFailReturn(envId)
        result.callback = contractFailInCallback(envId)

  proc genAwaitDispatch(envId, af: NimNode, awaitTarget: string,
                        inlineAfterRead, callbackAfterRead: NimNode,
                        seg = Segment()): NimNode =
    ## Allocate the resume closure only if this await actually suspends.
    ## A closure declared directly in the step captures its locals at entry,
    ## even for futures that are already complete.
    let halt = genHalt(envId)
    let pending = ident"_cpsPending"
    let attach = genSym(nskProc, "attachResume")
    var inlineError, callbackError: NimNode
    if seg.handlers.len > 0:
      inlineError = nnkRaiseStmt.newTree(newCall(getErrorSym, af))
      let failure = nnkRaiseStmt.newTree(newCall(getErrorSym, pending))
      callbackError = wrapExceptScopes(failure, envId, seg, forCallback = true)
    else:
      inlineError = quote do:
        `failSym`(`completionTarget`, `getErrorSym`(`af`))
        `halt`
      callbackError = quote do:
        `failSym`(`completionTarget`, `getErrorSym`(`pending`))

    var inlineBody = newStmtList()
    var callbackBody = newStmtList()
    if awaitTarget != "":
      let tf = capturedField(awaitTarget)
      inlineBody.add quote do:
        `envId`.`tf` = `readSym`(`af`)
      callbackBody.add quote do:
        `envId`.`tf` = `readSym`(`pending`)
    inlineBody.add inlineAfterRead
    callbackBody.add callbackAfterRead

    let resume = quote do:
      if `finishedSym`(`envId`.fut):
        abandonResumePermit(`envId`)
        `halt`
      elif `hasErrorSym`(`pending`):
        `callbackError`
      else:
        `callbackBody`
    let guardedResume = guardFrame(envId, resume)
    let watch = if hasDefers: newCall(bindSym"watchDeferredCancellation", envId)
                else: newStmtList()
    quote do:
      if `af`.finished:
        if `hasErrorSym`(`af`):
          `inlineError`
          return `envId`
        when `af` is CpsVoidFuture:
          preparePermitResume(`envId`, `af`)
        `inlineBody`
      else:
        proc `attach`(`envId`: `envTypeInst`, `pending`: typeof(`af`)) {.nimcall.} =
          `addCallbackSym`(`pending`, proc() =
            when `pending` is CpsVoidFuture:
              if not `hasErrorSym`(`pending`):
                preparePermitResume(`envId`, `pending`)
            `guardedResume`
          )
        `watch`
        `attach`(`envId`, `af`)
        `envId`.fn = nil
        `envId`.state = csSuspended
        return `envId`

  proc genStepTransition(envId: NimNode, targetStep: NimNode): NimNode =
    ## Generate a simple step transition (env.fn = step; return env).
    ## If targetStep is nil, generates end-of-proc handling.
    if targetStep != nil:
      quote do:
        `envId`.fn = `targetStep`
        return `envId`
    else:
      let (inl, _) = buildAfterReadActions(envId, numSteps)
      inl

  # Helper: generate transition to next step (no await).
  proc generateTransition(seg: Segment, i: int, stepBody: var NimNode,
                          envId: NimNode) =
    let nextIdx = if seg.overrideNextIdx >= 0: seg.overrideNextIdx else: i + 1
    let targetStep = if nextIdx < numSteps: stepNames[nextIdx] else: nil
    stepBody.add genStepTransition(envId, targetStep)

  # Helper: generate the await handling code for a normal segment.
  proc generateNormalAwaitStep(seg: Segment, i: int, stepBody: var NimNode,
                                envId, envTypeName: NimNode) =
    let futExpr = rewrite(seg.awaitExpr, knownNames)
    let af = ident"awaitFut"
    stepBody.add quote do:
      let `af` = `futExpr`

    let nextIdx = if seg.overrideNextIdx >= 0: seg.overrideNextIdx else: i + 1
    let (inlineAfterRead, callbackAfterRead) = buildAfterReadActions(envId, nextIdx)

    stepBody.add genAwaitDispatch(envId, af, seg.awaitTarget,
                                  inlineAfterRead, callbackAfterRead, seg)

  proc genBranchAwaitOrTransition(br: IfBranchInfo, body: var NimNode,
                                    envId: NimNode) =
    ## Generate await dispatch or step transition for a branch with continuations.
    ## Used by both skIfDispatch and skWhileEntry code generation.
    let firstCont = segments[br.contStartIdx]
    if firstCont.hasAwait and firstCont.preStmts.len == 0 and
        firstCont.handlers.len == 0:
      let futExpr = rewrite(firstCont.awaitExpr, knownNames)
      let af = genSym(nskLet, "awaitFut")
      body.add quote do:
        let `af` = `futExpr`
      let contNextIdx = if firstCont.overrideNextIdx >= 0:
        firstCont.overrideNextIdx
      elif br.contStartIdx + 1 < numSteps: br.contStartIdx + 1
      else: numSteps
      let (inl, cb) = buildAfterReadActions(envId, contNextIdx)
      body.add genAwaitDispatch(envId, af, firstCont.awaitTarget, inl, cb)
    else:
      let firstContStep = stepNames[br.contStartIdx]
      body.add quote do:
        `envId`.fn = `firstContStep`
        return `envId`

  for i in 0 ..< numSteps:
    let seg = segments[i]
    let envId = frameIdent()
    let cParam = ident"c"
    var stepBody = newStmtList()

    let preambleHalt = genHalt(envId)
    stepBody.add quote do:
      if `finishedSym`(`envId`.fut):
        abandonResumePermit(`envId`)
        `preambleHalt`
        return `envId`
      acceptResumePermit(`envId`)

    # Resolve break/continue targets for this segment
    let brTarget = if seg.breakTargetIdx >= 0 and seg.breakTargetIdx < numSteps:
      stepNames[seg.breakTargetIdx]
    else:
      nil
    let ctTarget = if seg.continueTargetIdx >= 0 and seg.continueTargetIdx < numSteps:
      stepNames[seg.continueTargetIdx]
    else:
      nil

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

      let afterIfStep = if seg.afterIfIdx < numSteps:
        stepNames[seg.afterIfIdx]
      else: nil

      var ifStmt = nnkIfStmt.newTree()

      for br in seg.ifBranches:
        var branchBody = newStmtList()
        for s in br.preStmts:
          branchBody.add rewriteStatement(s, knownNames, brTarget, ctTarget, seg.handlers.len > 0)

        if br.hasAwait and br.contCount > 0:
          genBranchAwaitOrTransition(br, branchBody, envId)
        else:
          branchBody.add genStepTransition(envId, afterIfStep)

        if br.condition.kind == nnkEmpty:
          ifStmt.add nnkElse.newTree(branchBody)
        else:
          ifStmt.add nnkElifBranch.newTree(
            rewrite(br.condition, knownNames), branchBody)

      stepBody.add ifStmt

      # Fallthrough (no else branch matched)
      if seg.ifBranches.len > 0 and seg.ifBranches[^1].condition.kind != nnkEmpty:
        stepBody.add genStepTransition(envId, afterIfStep)

    of skWhileEntry:
      let afterWhileStep = if seg.afterWhileIdx < numSteps:
        stepNames[seg.afterWhileIdx]
      else: nil
      let whCtTarget = stepNames[seg.whileCondStepIdx]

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
        let condStep = stepNames[seg.whileCondStepIdx]
        trueBody.add quote do:
          `envId`.fn = `condStep`
          return `envId`

      let falseBody = newStmtList(genStepTransition(envId, afterWhileStep))

      stepBody.add nnkIfStmt.newTree(
        nnkElifBranch.newTree(whileCond, trueBody),
        nnkElse.newTree(falseBody)
      )

    let stepBareName = stepBareNames[i]
    let guardedStep = guardFrame(envId, wrapExceptScopes(stepBody, envId, seg))
    let stepProc = quote do:
      proc `stepBareName`(`cParam`: sink Continuation): Continuation {.nimcall.} =
        let `envId` = `envTypeInst`(`cParam`)
        `guardedStep`
    appendPragmas(stepProc, stepPragmas)
    addUnreachableWarningPragma(stepProc)
    applyGenericParams(stepProc)
    stepProcs.add stepProc

  # ============================================================
  # Phase 4: Generate wrapper proc
  # ============================================================

  let firstStep = stepNames[0]
  let envLocal = genSym(nskVar, "env")
  var wrapperBody = newStmtList()

  wrapperBody.add quote do:
    var `envLocal` = `envTypeInst`()
    `envLocal`.fn = `firstStep`
    `envLocal`.state = csRunning
    `envLocal`.runtimeOwner =
      cast[`cpsRuntimeTypeSym`](`currentRuntimePointerSym`())

  if isVoid:
    wrapperBody.add quote do:
      `envLocal`.fut = `newVoidFutureSym`()
  else:
    wrapperBody.add quote do:
      `envLocal`.fut = `newTypedFutureSym`[`innerResultType`]()

  for (name, _) in procParams:
    let nameId = ident(name)
    let field = capturedField(name)
    wrapperBody.add quote do:
      `envLocal`.`field` = `nameId`

  wrapperBody.add quote do:
    `setFutureRootContinuationSym`(`envLocal`.fut, `envLocal`)

  # Dispatch can run the continuation on another worker immediately.
  # Retain the result first and transfer the environment without a caller
  # alias that ORC would otherwise release on the submitting thread.
  let wrapperFuture = genSym(nskLet, "cpsResult")
  wrapperBody.add quote do:
    let `wrapperFuture` = `envLocal`.fut
    discard `runSym`(move(`envLocal`))
    return `wrapperFuture`

  let wrapperProc = newProc(name = procName, params = buildWrapperParams(), body = wrapperBody)
  appendPragmas(wrapperProc, wrapperPragmas)
  applyGenericParams(wrapperProc)

  # Forward declare wrapper proc for recursive self-calls
  let wrapperFwd = newProc(name = procName, params = buildWrapperParams(), body = newEmptyNode())
  appendPragmas(wrapperFwd, wrapperPragmas)
  applyGenericParams(wrapperFwd)

  # Build forward declarations for step functions
  let forwardDecls = collect:
    for sn in stepBareNames:
      let cp = ident"c"
      let fwd = quote do:
        proc `sn`(`cp`: sink Continuation): Continuation {.nimcall.}
      appendPragmas(fwd, stepPragmas)
      applyGenericParams(fwd)
      fwd

  result = newStmtList()
  if localDecls.len == 0:
    result.add wrapperFwd  # Before aliases: needed for recursive typeof refs
  else:
    result.add localDecls
  for ta in typeAliases:
    result.add ta
  result.add typeSection
  for fd in forwardDecls:
    result.add fd
  for sp in stepProcs:
    result.add sp
  if localDecls.len > 0:
    result.add wrapperBody
    wrapperProc[6] = result
    result = newStmtList()
  result.add wrapperProc

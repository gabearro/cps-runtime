## Keep the caller's native exception stack intact when a failed await
## or a completion callback immediately catches the same error again.

from std/importutils import privateAccess

proc detachFailure(current: ref Exception, failure: ref CatchableError) =
  # Nim links active exceptions through "up". Reraising one of these
  # objects overwrites its link (C) or skips the corresponding push (C++).
  # Start at its original parent. The caller still owns the entire chain.
  privateAccess(Exception)
  var cursor {.cursor.} = current
  var ahead {.cursor.} = current
  while cursor != nil:
    if cursor == failure:
      setCurrentException(cursor.up)
      return
    cursor = cursor.up
    # Native code may already have reraised an active object.
    if ahead != nil: ahead = ahead.up
    if ahead != nil: ahead = ahead.up
    if cursor == ahead: break

proc leaveActiveFailure*(failure: ref CatchableError) {.inline.} =
  ## Detach a failure from the current exception chain before propagating it.
  detachFailure(getCurrentException(), failure)

template deliverFailure*(failure, body: untyped) =
  ## Preserve the surrounding exception on normal callback completion.
  block:
    let enclosing = getCurrentException()
    # One retained reference protects both the traversal and restoration.
    detachFailure(enclosing, failure)
    body
    setCurrentException(enclosing)

template runWithHandlers*(protected: static bool, call: untyped): untyped =
  ## Run a generated step and restore the caller's exception after it returns.
  # On a normal return from a handler a replacement error can leave
  # the exception it replaced active in the caller. Restore after the
  # generated procedure returns, once all native handlers have popped.
  when protected:
    block:
      let enclosing = getCurrentException()
      var frame = call
      setCurrentException(enclosing)
      move(frame)
  else:
    call

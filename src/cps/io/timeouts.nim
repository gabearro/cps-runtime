## CPS I/O Timeouts
##
## Race a future against a timer. An atomic flag assigns cleanup to exactly
## one terminal path, even if cancellation synchronously fires a callback.

import std/atomics
import ../runtime
import ../eventloop
import ./streams

type TimeoutState[F] = ref object
  inner, output: F
  resolved: Atomic[bool]

proc passResult[F](inner, output: F) =
  if inner.hasError():
    output.fail(inner.getError())
  else:
    when F is CpsVoidFuture:
      output.complete()
    else:
      output.completeFrom(inner)

proc raceTimeout[F](inner, output: F, ms: int): F =
  output.pinFutureRuntime()
  output.linkCancellationSource(inner)
  if inner.finished:
    passResult(inner, output)
    return output

  let st = TimeoutState[F](inner: inner, output: output)

  proc afterHandoff(pending, dest: F): proc() {.closure.} =
    result = proc() =
      if pending.isCancelled:
        # A nonblocking syscall returned without completing the transfer
        # and acknowledged the timer's cancellation request.
        dest.fail(newException(TimeoutError, "Operation timed out"))
      else:
        passResult(pending, dest)

  proc onTimer(state: TimeoutState[F]): proc() {.closure.} =
    result = proc() =
      var expected = false
      if state.resolved.compareExchange(expected, true):
        let pending = move(state.inner)
        let dest = move(state.output)
        # A busy worker can poll timers while the completed operation's
        # callback is still queued. Preserve its value or original error.
        if pending.finished:
          passResult(pending, dest)
        else:
          pending.cancel()
          if pending.isCancelled:
            dest.fail(newException(TimeoutError, "Operation timed out"))
          else:
            # A concurrent handoff won the cancellation race. Wait for its
            # payload rather than timing out a lock or message already taken.
            pending.addCallback(afterHandoff(pending, dest))

  proc onComplete(state: TimeoutState[F], timer: TimerHandle): proc() {.closure.} =
    result = proc() =
      var expected = false
      if state.resolved.compareExchange(expected, true):
        timer.cancel()
        let completed = move(state.inner)
        let dest = move(state.output)
        passResult(completed, dest)

  let timer = getEventLoop().registerTimer(ms, onTimer(st))
  inner.addCallback(onComplete(st, timer))
  output

proc withTimeout*[T](fut: CpsFuture[T], ms: int): CpsFuture[T] =
  ## Forward the result, or fail with TimeoutError after `ms` milliseconds.
  ## Cancellation reaches the pending operation immediately. A handoff already
  ## committed by the operation takes precedence over timeout or cancellation.
  raceTimeout(fut, newCpsFuture[T](), ms)

proc withTimeout*(fut: CpsVoidFuture, ms: int): CpsVoidFuture =
  ## Forward completion, or fail with TimeoutError after `ms` milliseconds.
  ## Cancellation reaches the pending operation immediately. A handoff already
  ## committed by the operation takes precedence over timeout or cancellation.
  raceTimeout(fut, newCpsVoidFuture(), ms)

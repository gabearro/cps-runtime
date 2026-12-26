## Private, single-consumer await operation. The owner reactor can store the
## frame and a static resume function directly. Declining the handoff returns
## a normal future with all the usual completion and cancellation behavior.
import ../runtime
import ./mpsc_queue

type
  FrameResume* = proc(frame: Continuation, error: ref CatchableError) {.nimcall.}

  FrameWait*[T] = object
    context*: T
    arm*: proc(context: T, frame: Continuation, resume: FrameResume): CpsVoidFuture {.nimcall.}

  FrameStop* = ref object
    ## A task owns at most one private wait. Reuse its completion observer
    ## across arms, including after an inline resume on another socket.
    owner*, reactor*: pointer
    stopped: bool
    post*: proc(cb: sink CrossThreadCallback) {.closure.}
    done*: proc(): bool {.closure.}
    withdraw*: proc() {.closure.}

  OwnedFrameWait*[T] = object
    context*: T
    arm*: proc(context: T, frame: Continuation, resume: FrameResume,
               slot: var FrameStop): CpsVoidFuture {.nimcall.}

proc retire(stop: FrameStop) =
  # A completion callback can start a replacement read before the
  # previously registered failure observer runs.
  stop.stopped = true
  if stop.withdraw != nil:
    let release = move(stop.withdraw)
    release()

proc retireIfFinished*(stop: FrameStop) =
  ## Withdraw a finished frame wait when called on its owner thread.
  if stop.owner == currentThreadIdentity() and stop.done != nil and stop.done():
    stop.retire()

proc isDone[F](output: F): proc(): bool {.closure.} =
  # Keep the predicate separate from the observer capturing the slot.
  result = proc(): bool = output.finished

proc onOwner(stop: FrameStop): CrossThreadCallback =
  result = proc() {.gcsafe.} =
    {.cast(gcsafe).}: stop.retire()

proc observe[F](stop: FrameStop, output: F) =
  stop.done = isDone(output)
  # Prepare the callback on its owner. A foreign cancelling thread may
  # exit before the owner processes this message.
  var cleanup = onOwner(stop)
  output.addCallback(proc() =
    if stop.owner == currentThreadIdentity():
      stop.retire()
    else:
      stop.post(move(cleanup))
  )

proc armOwned*[T, F](op: OwnedFrameWait[T], frame: Continuation,
                     resume: FrameResume, slot: var FrameStop,
                     output: F): CpsVoidFuture {.inline.} =
  ## Arm the frame on its owner and observe the output for early completion.
  result = op.arm(op.context, frame, resume, slot)
  if slot != nil:
    if slot.done == nil: slot.observe(output)
    # A previous step can cancel its own output before awaiting again.
    if slot.stopped: slot.retire()

template armFrame*(op, frame, resume, fallback: untyped) =
  ## An empty slot transfers delivery to the callback. A declined
  ## operation or an exception keeps the frame in its current step.
  block:
    let entry = frame.fn
    frame.fn = nil
    frame.state = csSuspended
    template restoreEntry() =
      frame.state = csRunning
      frame.fn = entry
    try:
      when op is OwnedFrameWait:
        fallback = armOwned(op, frame, resume, frame.cpsWaitStop, frame.fut)
      else:
        fallback = op.arm(op.context, frame, resume)
    except CatchableError:
      restoreEntry()
      raise
    if fallback != nil: restoreEntry()

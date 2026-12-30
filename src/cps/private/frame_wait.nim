## Private, single-consumer await operation. The owner reactor can store the
## frame and a static resume function directly. Declining the handoff returns
## a normal future with all the usual completion and cancellation behavior.
import ../runtime
import ./mpsc_queue

## Bind a private single-consumer operation to a public future constructor.
## Only a direct await can use the operation. Stored calls still create
## normal futures and can be shared, observed or cancelled independently.
template frameAwaitVia*(adapter: typed) {.pragma.}

type
  FrameResume* = proc(frame: Continuation, error: ref CatchableError) {.nimcall.}

  FrameWait*[T] = object
    context*: T
    arm*: proc(context: T, frame: Continuation, resume: FrameResume): CpsVoidFuture {.nimcall.}

  FrameChoice* = object
    ## An operation that can choose its ordinary public future before
    ## publishing a suspended frame. A completed future stays inline.
    future*: CpsVoidFuture
    arm*: proc(frame: Continuation, resume: FrameResume): CpsVoidFuture {.nimcall.}

  FrameSignal* {.byref.} = object
    ## Read-only completion state for the task that owns a private wait.
    ## A void task can be checked directly without a predicate closure.
    task: CpsVoidFuture
    query: proc(): bool {.closure.}

  FrameStop* = ref object
    ## A task owns at most one private wait. Reuse its completion observer
    ## across arms, including after an inline resume on another socket.
    # A void wait reads the withdrawal identity and the signal's task.
    # Leave the slower predicate and cross-thread posting state after them.
    withdraw*: proc() {.closure.}
    signal*: FrameSignal
    owner*, reactor*: pointer
    stopped: bool
    post*: proc(cb: sink CrossThreadCallback) {.closure.}

  OwnedFrameWait*[T] = object
    context*: T
    arm*: proc(context: T, frame: Continuation, resume: FrameResume,
               slot: var FrameStop, task: CpsVoidFuture): CpsVoidFuture {.nimcall.}

proc observing*(signal: FrameSignal): bool {.inline.} =
  ## Return whether this wait already observes the output of its frame.
  signal.task != nil or signal.query != nil

proc stopped*(signal: FrameSignal): bool {.inline.} =
  ## Completion includes failure and cancellation. The owning task can
  ## switch from local to shared storage between any two checks.
  if signal.task != nil: signal.task.finished
  else: signal.query == nil or signal.query()

template defineStopCheck*(name: untyped, input: FrameSignal) =
  ## Define a completion check scoped to one driver invocation. Keep the
  ## frame and signal alive for each check. Promotion uses the full query.
  let observed {.cursor.} = input.task
  defineRunCheck(done, observed)
  # Missing, shared and promoted tasks always take the full check.
  # An owner-local pending task needs just the selected state byte.
  template name(): bool = done(observed, input.stopped)

proc retire(stop: FrameStop) =
  # A completion callback can start a replacement read before the
  # previously registered failure observer runs.
  stop.stopped = true
  if stop.withdraw != nil:
    let release = move(stop.withdraw)
    release()

proc retireIfFinished*(stop: FrameStop) =
  ## Withdraw a finished frame wait when called on its owner thread.
  if stop.owner == currentThreadIdentity() and stop.signal.observing and stop.signal.stopped:
    stop.retire()

proc isDone[F](output: F): proc(): bool {.closure.} =
  # Keep the predicate separate from the observer capturing the slot.
  result = proc(): bool = output.finished

proc onOwner(stop: FrameStop): CrossThreadCallback =
  result = proc() {.gcsafe.} =
    {.cast(gcsafe).}: stop.retire()

proc observe[F](stop: FrameStop, output: F) =
  when F is CpsVoidFuture:
    stop.signal.task = output
  else:
    stop.signal.query = isDone(output)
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
  when F is CpsVoidFuture:
    result = op.arm(op.context, frame, resume, slot, output)
  else:
    result = op.arm(op.context, frame, resume, slot, nil)
  if slot != nil:
    if not slot.signal.observing: slot.observe(output)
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
      elif op is FrameChoice:
        fallback = op.arm(frame, resume)
      else:
        fallback = op.arm(op.context, frame, resume)
    except CatchableError:
      restoreEntry()
      raise
    if fallback != nil: restoreEntry()

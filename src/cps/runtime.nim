## CPS Runtime Core
##
## Provides the fundamental types and execution machinery for
## continuation-passing style async programming in Nim.
##
## The core idea: every suspendable procedure is transformed into a
## chain of continuation objects. Each continuation captures:
## - The next function to call (the "bounce")
## - The local state needed by that function (stored in a typed Env)
## - Error state for exception propagation
##
## Execution uses a trampoline: instead of recursing through continuations,
## each step returns the next continuation to run, and a loop drives them.

import std/[deques, atomics, locks, sysatomics, os, typetraits]
from std/bitops import countTrailingZeroBits
import ./private/cross_thread_closure
import ./private/failure_context
import ./private/worker_caches

## Opt a callback type into direct awaits. The supplied adapter takes
## the callback and its positional arguments. Ordinary calls are unchanged.
template cpsAwaitVia*(adapter: typed) {.pragma.}

export prepareCrossThreadClosure, OwnedClosureTask, ClosureReturnRoute,
       currentClosureReturnRoute, takeClosureTask, runClosureTask,
       releaseClosureTask

when compileOption("gc", "orc"):
  {.pragma: cpsMtAcyclic, acyclic.}
else:
  {.pragma: cpsMtAcyclic.}

type
  CancellationError* = object of CatchableError
    ## Raised when a future or task is cancelled.

  CpsContractError* = object of CatchableError
    ## Raised when CPS-generated code violates required control-flow contracts.

  FuturePerfMode* = enum
    fpSharedSafe
    fpLocalFast

  ContinuationState* = enum
    csRunning    ## Currently executing
    csSuspended  ## Waiting for external event (I/O, timer, etc.)
    csFinished   ## Completed successfully
    csError      ## Completed with an error

  PermitSource* = ref object of RootObj
    ## Source of an exclusive grant that a cancelled CPS resume must return.
    ## The release function is shared by all grants from a given source.
    returnPermit*: proc(source: PermitSource) {.nimcall.}

  Continuation* {.cpsMtAcyclic.} = ref object of RootObj
    ## Base type for all CPS continuations.
    ## Concrete continuations inherit from this and add their local state.
    fn*: proc(c: sink Continuation): Continuation {.nimcall.}
      ## The next step to execute. Returns the next continuation, or nil if done.
    state*: ContinuationState
    runtimeOwner* {.cursor.}: CpsRuntime
    resumePermit: PermitSource

  RuntimeFlavor* = enum
    rfCurrentThread
    rfMultiThread

  RuntimeConfig* = object
    flavor*: RuntimeFlavor
    numWorkers*: int
    pinWorkers*: bool  ## Request one allowed CPU per worker on Linux.
    numBlockingThreads*: int
    maxSchedulerQueue*: int
    maxBlockingQueue*: int

  CpsRuntime* {.cpsMtAcyclic.} = ref object
    ## Owning runtime object (Tokio-like Runtime).
    id*: int64
    flavor*: RuntimeFlavor
    eventLoopPtr*: RootRef
    ioShardSetPtr*: RootRef
    ioShardCount*: int
    schedulerPtr*: RootRef
    blockingPoolPtr*: RootRef
    blockingThreadCount*: int
    maxBlockingQueue*: int
    continuationDispatcher*: proc(c: sink Continuation) {.closure, gcsafe.}
    callbackDispatcher*: proc(cb: sink proc() {.closure.}) {.closure, gcsafe.}
    pinnedCallbackDispatcher*: proc(workerId: int,
      cb: sink proc() {.closure.}): bool {.closure, gcsafe.}
    admittedCancellationDispatcher: proc(workerId: int,
      cb: sink proc() {.closure.}): bool {.closure, gcsafe.}
    closureReleaseDispatcher*: proc(workerId: int,
      task: OwnedClosureTask): bool {.closure, gcsafe.}
    ownedClosureDispatcher*: proc(workerId: int,
      task: OwnedClosureTask): bool {.closure, gcsafe.}
    yieldDispatcher*: proc(cb: sink proc() {.closure, gcsafe.}) {.closure, gcsafe.}
    wakeReactor*: proc() {.closure, gcsafe.}
    wakeIoShard*: proc(workerId: int) {.closure, gcsafe.}
    waitWakeSeq: Atomic[uint64]
    waitInitState: Atomic[int]  ## 0=uninit, 1=initializing, 2=ready
    waiters: Atomic[int]
    mtActive*: bool
    # The currently blocked synchronous driver on each loop. Keys are
    # identities only. An inner runCps temporarily replaces the outer key.
    primaryWait: Atomic[pointer]
    shardWaitCount: Atomic[int]
    shardWaits: seq[Atomic[pointer]]
    waitBuckets: seq[Atomic[uint]]
    waitBucketMask: int
    # Compare identities at publication. A worker can install a different
    # delivery hook after the same reusable callback was registered.
    nativePinnedProc, nativePinnedEnv: pointer
    nativeCallbackProc, nativeCallbackEnv: pointer
    ownerCompletion: proc(rt: CpsRuntime, worker: int,
      cb: var proc() {.closure.}): bool {.nimcall, gcsafe.}
    # Cold path publication gate. The high bit closes admission and the
    # remaining bits count external scheduler borrowers.
    schedulerBorrowState: Atomic[uint]
    # Wake calls use a distinct lifetime gate because worker-owned loops are
    # retired before the scheduler publication gate closes.
    wakeBorrowState: Atomic[uint]

  RuntimeHandle* = object
    ## Borrowed lightweight runtime reference (Tokio-like Handle).
    ## The runtime remains valid until its explicit shutdown.
    runtime* {.cursor.}: CpsRuntime

  RuntimeGuard* = object
    ## Scoped enter guard restoring prior runtime context.
    prev* {.cursor.}: CpsRuntime
    active*: bool

  DispatcherBorrowKind = enum
    ## Scope protecting managed runtime dispatch fields from final teardown.
    dbRejected
    dbLocal
    dbExternal
    dbNested

  DispatcherBorrow = object
    kind: DispatcherBorrowKind
    previousRuntime: pointer
    previousDepth: int
    activeDepth: int

  DispatcherActivation = object
    previousRuntime: pointer
    previousDepth: int

  RuntimeAffinityError* = object of CatchableError
    ## Raised when a future/resource cannot move across runtimes.

  Trampoline* = object
    ## Drives a continuation chain to completion without stack growth.
    current: Continuation

  LocalCallbackThunk = object
    cb: proc() {.closure.}
    targetRuntime {.cursor.}: CpsRuntime

  CallbackNode = object
    next: pointer
    task: OwnedClosureTask
    targetRuntime: pointer
    targetWorker: int16
    tracked, indexed: bool

  WaitCallbackNode = object
    base: CallbackNode
    newer: ptr CallbackNode

  # Pack two nonconcurrent flags so the overlap hint fits without
  # growing the common future headers, including byte-valued futures.
  FutureFlag = enum lastCallbackAlways, forwardedSource

  CpsFuture*[T] {.cpsMtAcyclic.} = ref object
    ## A future value produced by a CPS computation.
    ## Uses atomic state + lock-free callback stack.
    perfMode: FuturePerfMode
    flags: set[FutureFlag]
    inlineTargetWorker: int16
    runtimePinned: Atomic[bool]
    localState: uint8
    ioCancelPosted: Atomic[bool]
    value: T
    error: ref CatchableError
    atomicState: Atomic[int]  # FutureState*, published with release ordering
    callbackHead: Atomic[pointer]
    inlineCallback: proc() {.closure.}
    localLastCallback: proc() {.closure.}
    inlineTargetRuntime {.cursor.}: CpsRuntime
    localOwnerThreadToken: pointer
    localOwnerSchedulerPtr: pointer
    localOwnerWorkerId: int
    localCallbacks: seq[LocalCallbackThunk]
    ownerRuntime* {.cursor.}: CpsRuntime
    rootContinuationPtr: pointer
    cancelSource: CpsFuture[T]  # immutable owning link for timeout wrappers
    # Forwarding a completed value keeps the original result, never a
    # pointer into the forwarding callback or a chain of intermediate wrappers.
    valueOwner: CpsFuture[T]

  CpsVoidFuture* {.cpsMtAcyclic.} = ref object
    ## A future for void-returning CPS computations.
    ## Uses atomic state + lock-free callback stack.
    # Group the small fields so the cleanup slot fits in the same footprint.
    perfMode: FuturePerfMode
    flags: set[FutureFlag]
    inlineTargetWorker: int16
    runtimePinned: Atomic[bool]
    permitTaken: Atomic[bool]
    localState: uint8
    ioCancelPosted: Atomic[bool]
    # Reading an owner-local completion checks the state and its
    # affinity together. Keep the queue and callback owners separate.
    localOwnerThreadToken: pointer
    localOwnerSchedulerPtr: pointer
    localOwnerWorkerId: int
    error: ref CatchableError
    atomicState: Atomic[int]  # FutureState*, published with release ordering
    callbackHead: Atomic[pointer]
    inlineCallback: proc() {.closure.}
    localLastCallback: proc() {.closure.}
    inlineTargetRuntime {.cursor.}: CpsRuntime
    localCallbacks: seq[LocalCallbackThunk]
    ownerRuntime* {.cursor.}: CpsRuntime
    rootContinuationPtr: pointer
    cancelSource: CpsVoidFuture
    permit: PermitSource

const
  # Bit 0 is set only once the result or cancellation is visible.
  # A writer in the middle of completion still owns a nonterminal state.
  TerminalBit = 1
  FutureStatePending = 0
  FutureStateCompleting = 2
  FutureStateCancelling = 4
  # During a shared I/O attempt a cancellation may replace InIo with the
  # rooted source itself or a stack of linked requests. All three are
  # nonterminal. Only the owner exchanges out and consumes these roots.
  FutureStateInIo = 6
  # Only the owner's byte uses this marker. A promoted future uses
  # atomicState thereafter, including on the worker that shared it.
  UseSharedState = 8'u8
  FutureStateDone = FutureStateCompleting or TerminalBit
  FutureStateCancelled = FutureStateCancelling or TerminalBit
  CallbackClosed = cast[pointer](1)
  CallbackInline = cast[pointer](2)
  CallbackInlineInit = cast[pointer](3)
  ## Callback affinity sentinel for work that must resume on the main reactor.
  MainReactorCallbackWorker* = -2
  DefaultSchedulerQueueCap = 65536
  DefaultBlockingQueueCap = 65536

type
  RuntimeStats* = object
    completions*: int
    failures*: int
    cancellations*: int
    callbacksRegistered*: int
    callbacksFired*: int
    callbackErrors*: int
    callbackNodesAllocated*: int
    callbackNodesFreed*: int
    runCpsWaits*: int
    runCpsWakeSignals*: int

proc isTerminalFutureState(state: int | uint8): bool {.inline.} =
  (state and TerminalBit) != 0

proc ensureLocalAffinity[T](fut: CpsFuture[T], opName: string) {.inline.}
proc ensureLocalAffinity(fut: CpsVoidFuture, opName: string) {.inline.}
## Promote the future to shared-safe state before it crosses a thread boundary.
proc ensureShared*[T](fut: CpsFuture[T])
## Promote the future to shared-safe state before it crosses a thread boundary.
proc ensureShared*(fut: CpsVoidFuture)
## Complete the future and notify its waiters. A last use transfers the
## value. The caller can keep using a copyable argument after completion.
proc complete*[T](fut: CpsFuture[T], val: sink T) {.nodestroy.}
## Complete the future and notify its waiters.
proc complete*(fut: CpsVoidFuture)
## Move a worker-owned value into a shared future without foreign RC traffic.
proc completeTransferred*[T](fut: CpsFuture[T], valArg: sink T) {.nodestroy.}
## Fail the future and notify its waiters.
proc fail*[T](fut: CpsFuture[T], err: sink ref CatchableError)
## Fail the future and notify its waiters.
proc fail*(fut: CpsVoidFuture, err: sink ref CatchableError)
## Move a worker-owned error into a shared future without foreign RC traffic.
proc failTransferred*[T](fut: CpsFuture[T], errArg: sink ref CatchableError)
## Move a worker-owned error into a shared void future without foreign RC traffic.
proc failTransferred*(fut: CpsVoidFuture, errArg: sink ref CatchableError)

var rtCompletions: Atomic[int]
var rtFailures: Atomic[int]
var rtCancellations: Atomic[int]
var rtCallbacksRegistered: Atomic[int]
var rtCallbacksFired: Atomic[int]
var rtCallbackErrors: Atomic[int]
var rtCallbackNodesAllocated: Atomic[int]
var rtCallbackNodesFreed: Atomic[int]
var rtRunCpsWaits: Atomic[int]
var rtRunCpsWakeSignals: Atomic[int]

const RuntimeStatsEnabled = defined(cpsRuntimeStats)

template statInc(counter: untyped) =
  when RuntimeStatsEnabled:
    discard counter.fetchAdd(1, moRelaxed)

proc getRuntimeStats*(): RuntimeStats =
  ## Return a snapshot of runtime counters and queue depth.
  RuntimeStats(
    completions: rtCompletions.load(moRelaxed),
    failures: rtFailures.load(moRelaxed),
    cancellations: rtCancellations.load(moRelaxed),
    callbacksRegistered: rtCallbacksRegistered.load(moRelaxed),
    callbacksFired: rtCallbacksFired.load(moRelaxed),
    callbackErrors: rtCallbackErrors.load(moRelaxed),
    callbackNodesAllocated: rtCallbackNodesAllocated.load(moRelaxed),
    callbackNodesFreed: rtCallbackNodesFreed.load(moRelaxed),
    runCpsWaits: rtRunCpsWaits.load(moRelaxed),
    runCpsWakeSignals: rtRunCpsWakeSignals.load(moRelaxed)
  )

proc resetRuntimeStats*() =
  ## Reset runtime stats to its initial state.
  rtCompletions.store(0, moRelaxed)
  rtFailures.store(0, moRelaxed)
  rtCancellations.store(0, moRelaxed)
  rtCallbacksRegistered.store(0, moRelaxed)
  rtCallbacksFired.store(0, moRelaxed)
  rtCallbackErrors.store(0, moRelaxed)
  rtCallbackNodesAllocated.store(0, moRelaxed)
  rtCallbackNodesFreed.store(0, moRelaxed)
  rtRunCpsWaits.store(0, moRelaxed)
  rtRunCpsWakeSignals.store(0, moRelaxed)

# ============================================================
# Runtime context + compatibility globals
# ============================================================

type
  MtRuntimeFactoryProc = proc(config: RuntimeConfig): CpsRuntime {.nimcall.}

var gRuntimeLock: Lock
var gRuntimeLockInit: Atomic[int]  ## 0=uninit, 1=initializing, 2=ready
var gMainRuntimeRoot: pointer
var gMainRuntimeFast: Atomic[pointer]
var gMainRuntimeCallbacksInlineFast: Atomic[int]
var gNextRuntimeId: Atomic[int64]
var gMtRuntimeFactory: MtRuntimeFactoryProc = nil

var currentRuntimeCtx {.threadvar.}: pointer
var localFutureDefault {.threadvar.}: bool
var currentSchedulerPtr* {.threadvar.}: pointer
var currentEventLoopPtr* {.threadvar.}: pointer
var currentEventLoopRuntimePtr* {.threadvar.}: pointer
var currentIoShardId* {.threadvar.}: int
var dispatcherBorrowRuntime {.threadvar.}: pointer
var dispatcherBorrowDepth {.threadvar.}: int

var mtModeEnabled* {.threadvar.}: bool
var mtDispatcher* {.threadvar.}: proc(c: sink Continuation) {.nimcall, gcsafe.}
var mtCallbackDispatcher* {.threadvar.}: proc(cb: sink proc() {.closure.}) {.closure, gcsafe.}
var mtYieldDispatcher* {.threadvar.}: proc(cb: sink proc() {.closure, gcsafe.}) {.closure, gcsafe.}
var mtWakeReactor* {.threadvar.}: proc() {.closure, gcsafe.}
var isSchedulerWorker* {.threadvar.}: bool
var currentWorkerId* {.threadvar.}: int
var isReactorThread* {.threadvar.}: bool

proc currentThreadIdentity*(): pointer {.inline.} =
  ## Return a stable identity for the calling thread.
  cast[pointer](addr currentRuntimeCtx)

proc bindCurrentEventLoop*(rt: CpsRuntime, loopPtr: pointer,
                           shardId: int) {.inline.} =
  ## Bind a worker-owned event loop to the calling thread.
  currentEventLoopRuntimePtr = cast[pointer](rt)
  currentEventLoopPtr = loopPtr
  currentIoShardId = shardId

proc clearCurrentEventLoop*() {.inline.} =
  ## Clear the worker-owned event-loop binding on the calling thread.
  currentEventLoopRuntimePtr = nil
  currentEventLoopPtr = nil
  currentIoShardId = -1

proc ensureRuntimeLockReady() {.inline.} =
  if gRuntimeLockInit.load(moAcquire) == 2:
    return
  var expected = 0
  if gRuntimeLockInit.compareExchange(expected, 1, moAcquireRelease, moAcquire):
    initLock(gRuntimeLock)
    gRuntimeLockInit.store(2, moRelease)
  else:
    while gRuntimeLockInit.load(moAcquire) != 2:
      cpuRelax()

proc loadMainRuntimeFast(): pointer {.inline.} =
  gMainRuntimeFast.load(moAcquire)

proc storeMainRuntimeFast(rt: CpsRuntime) {.inline.} =
  gMainRuntimeFast.store(cast[pointer](rt), moRelease)
  if rt == nil or (rt.flavor == rfCurrentThread and rt.callbackDispatcher == nil):
    gMainRuntimeCallbacksInlineFast.store(1, moRelease)
  else:
    gMainRuntimeCallbacksInlineFast.store(0, moRelease)

proc nextRuntimeId(): int64 {.inline.} =
  gNextRuntimeId.fetchAdd(1'i64, moAcquireRelease) + 1'i64

proc applyCompatMtHooks(rt: CpsRuntime) {.inline.} =
  # Runtime dispatch now reads the active runtime directly. Keeping duplicate
  # managed closures in threadvars created cross-thread aliases under ARC/ORC
  # and paid three ref-count operations on every runtime switch.
  mtModeEnabled = rt != nil and rt.flavor == rfMultiThread
  mtCallbackDispatcher = nil
  mtYieldDispatcher = nil
  mtWakeReactor = nil

proc defaultRuntimeConfig*(): RuntimeConfig =
  ## Return the default runtime config.
  RuntimeConfig(
    flavor: rfCurrentThread,
    numWorkers: 0,
    pinWorkers: false,
    numBlockingThreads: 0,
    maxSchedulerQueue: DefaultSchedulerQueueCap,
    maxBlockingQueue: DefaultBlockingQueueCap
  )

proc toHandle*(rt: CpsRuntime): RuntimeHandle {.inline.} =
  ## Return a runtime handle for the supplied runtime.
  RuntimeHandle(runtime: rt)

proc isNil*(h: RuntimeHandle): bool {.inline.} =
  ## Return whether the runtime handle has no runtime attached.
  h.runtime.isNil

proc runtimeId*(h: RuntimeHandle): int64 {.inline.} =
  ## Return the stable identifier of the referenced runtime.
  if h.runtime.isNil: 0 else: h.runtime.id

proc runtimeFlavor*(h: RuntimeHandle): RuntimeFlavor {.inline.} =
  ## Return the execution model used by the referenced runtime.
  if h.runtime.isNil: rfCurrentThread else: h.runtime.flavor

proc setCurrentRuntime*(rt: CpsRuntime) =
  ## Bind the supplied runtime to the current thread.
  currentRuntimeCtx = cast[pointer](rt)
  if isSchedulerWorker:
    # Workers use the runtime's direct dispatch fields. Copying those closure
    # values into threadvars adds ref-count traffic and gives ORC closure roots
    # another cross-thread lifetime to track.
    mtModeEnabled = rt != nil and rt.flavor == rfMultiThread
    mtCallbackDispatcher = nil
    mtYieldDispatcher = nil
    mtWakeReactor = nil
  else:
    currentWorkerId = -1
    applyCompatMtHooks(rt)

proc setCurrentRuntimeBorrowed*(rt: CpsRuntime) {.inline.} =
  ## Bind a runtime pointer on an auxiliary worker without copying its managed
  ## compatibility dispatch closures into that worker's ARC/ORC heap.
  currentRuntimeCtx = cast[pointer](rt)
  mtModeEnabled = rt != nil and rt.flavor == rfMultiThread
  currentWorkerId = -1

proc tryCurrentRuntime*(): RuntimeHandle =
  ## Return the runtime bound to this thread without creating one.
  toHandle(cast[CpsRuntime](currentRuntimeCtx))

const SchedulerBorrowClosed = 1'u shl (sizeof(uint) * 8 - 1)

when defined(cpsDispatchBorrowProbe):
  ## Diagnostic barrier after an external dispatcher borrow is admitted and
  ## before its managed field is read. The separate closer signal lets a test
  ## release the publisher while shutdown is waiting for that borrow.
  var
    dispatchBorrowProbeTarget*: Atomic[pointer]
    dispatchBorrowProbeSecondTarget*: Atomic[pointer]
    dispatchBorrowProbeEntered*: Atomic[int]
    dispatchBorrowProbeClosing*: Atomic[int]
    dispatchBorrowProbeRelease*: Atomic[int]

  proc pauseDispatchBorrowProbe(rt: CpsRuntime) {.inline.} =
    if dispatchBorrowProbeTarget.load(moAcquire) == cast[pointer](rt):
      dispatchBorrowProbeEntered.store(1, moRelease)
      while dispatchBorrowProbeRelease.load(moAcquire) == 0:
        cpuRelax()

  proc dispatchBorrowProbeClean*(): bool {.inline.} =
    ## Test whether this thread restored its dispatcher state after a probe.
    dispatcherBorrowRuntime == nil and dispatcherBorrowDepth == 0

proc beginSchedulerBorrow(rt: CpsRuntime): bool {.inline.} =
  ## Protect an external scheduler submission from final retirement. The
  ## closed bit and borrower count share one atomic modification order, so a
  ## publisher cannot enter after shutdown has observed the last borrower.
  if rt == nil: return false
  var state = rt.schedulerBorrowState.load(moAcquire)
  while (state and SchedulerBorrowClosed) == 0:
    doAssert state < SchedulerBorrowClosed - 1
    if rt.schedulerBorrowState.compareExchange(
        state, state + 1'u, moAcquireRelease, moAcquire):
      return true

proc endSchedulerBorrow(rt: CpsRuntime) {.inline.} =
  ## Release one successful beginSchedulerBorrow after the submission ends.
  doAssert rt != nil
  let prior = rt.schedulerBorrowState.fetchSub(1'u, moAcquireRelease)
  doAssert (prior and not SchedulerBorrowClosed) != 0

proc localDispatcherBorrow(): DispatcherBorrow {.inline.} =
  # A worker cannot outlive its join. No external admission is needed.
  DispatcherBorrow(kind: dbLocal, activeDepth: 1)

proc beginDispatcherBorrow(rt: CpsRuntime): DispatcherBorrow {.inline.} =
  ## Read managed dispatcher fields only while final teardown cannot clear
  ## their closure environments. The runtime's own scheduler workers cannot
  ## outlive their join, so their ordinary path needs no atomic operation.
  if rt == nil:
    return DispatcherBorrow(kind: dbRejected)
  if dispatcherBorrowRuntime == cast[pointer](rt) and
      dispatcherBorrowDepth > 0:
    inc dispatcherBorrowDepth
    return DispatcherBorrow(kind: dbNested,
      activeDepth: dispatcherBorrowDepth)
  if rt.flavor != rfMultiThread or
      (isSchedulerWorker and currentEventLoopRuntimePtr == cast[pointer](rt)):
    return localDispatcherBorrow()
  if not rt.beginSchedulerBorrow():
    return DispatcherBorrow(kind: dbRejected)
  result = DispatcherBorrow(kind: dbExternal,
    previousRuntime: dispatcherBorrowRuntime,
    previousDepth: dispatcherBorrowDepth,
    activeDepth: 1)
  dispatcherBorrowRuntime = cast[pointer](rt)
  dispatcherBorrowDepth = 1

proc endDispatcherBorrow(rt: CpsRuntime, borrow: DispatcherBorrow) {.inline.} =
  ## Finish a matching beginDispatcherBorrow on the same thread. Release
  ## nested borrows first. Local and rejected borrows need no cleanup.
  case borrow.kind
  of dbNested:
    doAssert dispatcherBorrowRuntime == cast[pointer](rt) and
      dispatcherBorrowDepth > 1
    dec dispatcherBorrowDepth
  of dbExternal:
    doAssert dispatcherBorrowRuntime == cast[pointer](rt) and
      dispatcherBorrowDepth == 1
    dispatcherBorrowRuntime = borrow.previousRuntime
    dispatcherBorrowDepth = borrow.previousDepth
    rt.endSchedulerBorrow()
  else:
    discard

proc dispatcherBorrowAccepted(borrow: DispatcherBorrow): bool {.inline.} =
  ## Return whether the caller may access the dispatcher during this borrow.
  borrow.kind != dbRejected

proc dispatcherBorrowActive(rt: CpsRuntime): bool {.inline.} =
  ## Return whether this thread currently tracks a borrow for this runtime.
  ## Worker-local access can succeed without installing a tracked borrow.
  rt != nil and dispatcherBorrowDepth > 0 and
    dispatcherBorrowRuntime == cast[pointer](rt)

proc activateDispatcherBorrow(rt: CpsRuntime,
                              borrow: DispatcherBorrow): DispatcherActivation {.inline.} =
  ## A publication cohort can hold raw borrows for several runtimes. Make the
  ## selected runtime visible to its nested native dispatcher without changing
  ## any borrow count, then restore the acquisition stack after this node.
  doAssert borrow.dispatcherBorrowAccepted()
  result = DispatcherActivation(previousRuntime: dispatcherBorrowRuntime,
    previousDepth: dispatcherBorrowDepth)
  dispatcherBorrowRuntime = cast[pointer](rt)
  dispatcherBorrowDepth = max(1, borrow.activeDepth)

proc deactivateDispatcherBorrow(activation: DispatcherActivation) {.inline.} =
  dispatcherBorrowRuntime = activation.previousRuntime
  dispatcherBorrowDepth = activation.previousDepth

proc retainRejectedCallback[T](cb: var T) {.inline.} =
  ## No owner remains after the dispatcher gate closes. Refcount atomics do
  ## not make an arbitrary captured destructor owner-agnostic, so keep the raw
  ## closure pair inert under every memory mode.
  discard takeClosureTask(cb)

proc retainRejectedContinuation(c: var Continuation) {.inline.} =
  ## Transfer the caller's existing reference into an inert root without any
  ## refcount operation on the publishing thread. The recorded owner has
  ## stopped, so neither execution nor destruction is valid here.
  wasMoved(c)

proc closeSchedulerBorrows(rt: CpsRuntime) =
  ## Reject new external submissions and wait for admitted publishers.
  ## Workers can still run callbacks during this wait. The scheduler checks
  ## the queues again before allowing any worker to retire.
  if rt == nil: return
  discard rt.schedulerBorrowState.fetchOr(
    SchedulerBorrowClosed, moAcquireRelease)
  when defined(cpsDispatchBorrowProbe):
    var closing = 0
    if dispatchBorrowProbeTarget.load(moAcquire) == cast[pointer](rt):
      closing = closing or 1
    if dispatchBorrowProbeSecondTarget.load(moAcquire) == cast[pointer](rt):
      closing = closing or 2
    if closing != 0:
      discard dispatchBorrowProbeClosing.fetchOr(closing, moAcquireRelease)
  var spins = 0
  while (rt.schedulerBorrowState.load(moAcquire) and
      not SchedulerBorrowClosed) != 0:
    inc spins
    if spins < 64:
      cpuRelax()
    else:
      sleep(0)
      spins = 0

proc beginWakeBorrow(rt: CpsRuntime): bool {.inline.} =
  ## Protect a foreign-thread selector wake from loop retirement. The closed
  ## bit and borrower count share one atomic order, matching scheduler borrows.
  if rt == nil: return false
  var state = rt.wakeBorrowState.load(moAcquire)
  while (state and SchedulerBorrowClosed) == 0:
    doAssert state < SchedulerBorrowClosed - 1
    if rt.wakeBorrowState.compareExchange(
        state, state + 1'u, moAcquireRelease, moAcquire):
      return true

proc endWakeBorrow(rt: CpsRuntime) {.inline.} =
  ## Release one successful beginWakeBorrow after the last access to the
  ## target loop. Shutdown waits for these wake operations to finish.
  doAssert rt != nil
  let prior = rt.wakeBorrowState.fetchSub(1'u, moAcquireRelease)
  doAssert (prior and not SchedulerBorrowClosed) != 0

proc closeWakeBorrows(rt: CpsRuntime) =
  ## Close foreign wake admission before any worker-owned loop can retire.
  if rt == nil: return
  discard rt.wakeBorrowState.fetchOr(
    SchedulerBorrowClosed, moAcquireRelease)
  var spins = 0
  while (rt.wakeBorrowState.load(moAcquire) and
      not SchedulerBorrowClosed) != 0:
    inc spins
    if spins < 64:
      cpuRelax()
    else:
      sleep(0)
      spins = 0

proc newCurrentThreadRuntime*(): CpsRuntime =
  ## Create a new current thread runtime.
  result = CpsRuntime()
  result.id = nextRuntimeId()
  result.flavor = rfCurrentThread
  result.eventLoopPtr = nil
  result.ioShardSetPtr = nil
  result.ioShardCount = 0
  result.schedulerPtr = nil
  result.schedulerBorrowState.store(0'u, moRelaxed)
  result.wakeBorrowState.store(0'u, moRelaxed)
  result.blockingPoolPtr = nil
  result.blockingThreadCount = 0
  result.maxBlockingQueue = DefaultBlockingQueueCap
  result.continuationDispatcher = nil
  result.callbackDispatcher = nil
  result.pinnedCallbackDispatcher = nil
  result.admittedCancellationDispatcher = nil
  result.closureReleaseDispatcher = nil
  result.ownedClosureDispatcher = nil
  result.yieldDispatcher = nil
  result.wakeReactor = nil
  result.wakeIoShard = nil
  result.waitInitState.store(0, moRelaxed)
  result.waiters.store(0, moRelaxed)
  result.waitWakeSeq.store(0'u64, moRelaxed)
  result.mtActive = false

proc registerMtRuntimeFactory*(factory: MtRuntimeFactoryProc) =
  ## Register the factory used to construct multithreaded runtimes.
  gMtRuntimeFactory = factory

proc newMultiThreadRuntime*(numWorkers: int = 0,
                            numBlockingThreads: int = 0,
                            maxSchedulerQueue: int = DefaultSchedulerQueueCap,
                            maxBlockingQueue: int = DefaultBlockingQueueCap,
                            pinWorkers: bool = false): CpsRuntime =
  ## Create a multi-threaded runtime. Workers inherit the caller's CPU
  ## affinity by default. On Linux, set `pinWorkers` for per-worker binding.
  if gMtRuntimeFactory == nil:
    raise newException(ValueError, "MT runtime factory not registered; import cps/mt first")
  let cfg = RuntimeConfig(
    flavor: rfMultiThread,
    numWorkers: numWorkers,
    pinWorkers: pinWorkers,
    numBlockingThreads: numBlockingThreads,
    maxSchedulerQueue: maxSchedulerQueue,
    maxBlockingQueue: maxBlockingQueue
  )
  result = gMtRuntimeFactory(cfg)

proc newRuntime*(config: RuntimeConfig): CpsRuntime =
  ## Create a new runtime.
  case config.flavor
  of rfCurrentThread:
    result = newCurrentThreadRuntime()
  of rfMultiThread:
    result = newMultiThreadRuntime(
      numWorkers = config.numWorkers,
      pinWorkers = config.pinWorkers,
      numBlockingThreads = config.numBlockingThreads,
      maxSchedulerQueue = config.maxSchedulerQueue,
      maxBlockingQueue = config.maxBlockingQueue
    )

proc ensureMainRuntime(): CpsRuntime =
  let fast = loadMainRuntimeFast()
  if fast != nil:
    return cast[CpsRuntime](fast)
  ensureRuntimeLockReady()
  acquire(gRuntimeLock)
  if gMainRuntimeRoot == nil:
    let created = newCurrentThreadRuntime()
    # The final process-wide runtime deliberately keeps one manual root. Nim
    # must not also keep a managed global reference: replacing that reference
    # and releasing the manual root performs two decrements around a runtime
    # graph whose cross-thread cursors deliberately contribute no count.
    GC_ref(created)
    gMainRuntimeRoot = cast[pointer](created)
    storeMainRuntimeFast(created)
  result = cast[CpsRuntime](gMainRuntimeRoot)
  release(gRuntimeLock)

proc setMainRuntime*(rt: CpsRuntime) =
  ## Replace the process-wide main runtime binding.
  var oldRoot: pointer
  ensureRuntimeLockReady()
  acquire(gRuntimeLock)
  if cast[pointer](rt) != gMainRuntimeRoot:
    if rt != nil:
      GC_ref(rt)
    oldRoot = gMainRuntimeRoot
    gMainRuntimeRoot = cast[pointer](rt)
  storeMainRuntimeFast(rt)
  release(gRuntimeLock)
  if oldRoot != nil:
    GC_unref(cast[CpsRuntime](oldRoot))

proc mainRuntime*(): RuntimeHandle =
  ## Return the process-wide main runtime handle.
  toHandle(ensureMainRuntime())

proc currentRuntime*(): RuntimeHandle =
  ## Return the runtime bound to this thread, creating the main runtime when needed.
  if currentRuntimeCtx != nil:
    toHandle(cast[CpsRuntime](currentRuntimeCtx))
  else:
    let fast = loadMainRuntimeFast()
    if fast != nil:
      toHandle(cast[CpsRuntime](fast))
    else:
      mainRuntime()

proc initializeMainRuntimePointer(): pointer {.noinline.} =
  # Balance the owned result after taking its address. The process root
  # retains this runtime until the application replaces it.
  let rt = ensureMainRuntime()
  result = cast[pointer](rt)

proc currentRuntimePointer*(): pointer {.inline.} =
  ## Borrow the current runtime without reference-count traffic. Internal
  ## reactor code uses this while the active runtime is retained by its owner.
  if currentRuntimeCtx != nil:
    return currentRuntimeCtx
  let fast = gMainRuntimeFast.load(moAcquire)
  if fast != nil:
    return fast
  initializeMainRuntimePointer()

proc ownsWorker(rt: CpsRuntime): bool {.inline.} =
  # Worker numbers are scoped to a pool. Entering a different runtime
  # changes currentRuntimeCtx while the physical reactor binding stays put.
  rt != nil and isSchedulerWorker and currentEventLoopRuntimePtr == cast[pointer](rt)

proc deferCurrentWorker*(cbArg: sink proc() {.closure.}): bool {.inline.} =
  ## Defer `cbArg` onto the current multithreaded-runtime worker.
  ##
  ## This is the allocation-light primitive for batching owner-local work: the
  ## callback stays on the worker that owns its ARC/ORC graph and enters that
  ## worker's bounded pinned inbox. Callers can provide their event-loop
  ## fallback when no multithreaded worker is active.
  let rt {.cursor.} = cast[CpsRuntime](currentRuntimeCtx)
  if not rt.ownsWorker() or rt.flavor != rfMultiThread or
      rt.pinnedCallbackDispatcher == nil:
    return false
  {.cast(gcsafe).}:
    result = rt.pinnedCallbackDispatcher(currentWorkerId, move(cbArg))

proc bindAdmittedCancellation(rt: CpsRuntime,
    dispatcher: sink typeof(rt.admittedCancellationDispatcher)) =
  # Only the native scheduler can return previously admitted cancellation
  # work to an owner after submissions close.
  rt.admittedCancellationDispatcher = move(dispatcher)

proc rememberWorkerDispatcher(rt: CpsRuntime, finish: typeof(rt.ownerCompletion)) =
  # Bind completion separately from new admissions. Only the original
  # dispatchers may use this route, even if a hook changes mid-wait.
  rt.ownerCompletion = finish
  rt.nativePinnedProc = rawProc(rt.pinnedCallbackDispatcher)
  rt.nativePinnedEnv = rawEnv(rt.pinnedCallbackDispatcher)
  rt.nativeCallbackProc = rawProc(rt.callbackDispatcher)
  rt.nativeCallbackEnv = rawEnv(rt.callbackDispatcher)

proc usesWorkerQueue(rt: CpsRuntime): bool {.inline.} =
  rt.nativePinnedProc == rawProc(rt.pinnedCallbackDispatcher) and
    rt.nativePinnedEnv == rawEnv(rt.pinnedCallbackDispatcher)

proc usesRuntimeQueue(rt: CpsRuntime): bool {.inline.} =
  rt.nativeCallbackProc == rawProc(rt.callbackDispatcher) and
    rt.nativeCallbackEnv == rawEnv(rt.callbackDispatcher)

proc singleDelivery(cb: sink proc() {.closure.}): proc() {.closure.} =
  ## A custom dispatcher may retain or serially replay a job.
  ## Consume its one registration before calling the reusable callback,
  ## including on nested delivery or when the callback raises.
  var pending = move(cb)
  result = proc() =
    if pending != nil:
      let run = move(pending)
      run()

proc deliverWorkerCompletion(cb: sink proc() {.closure.}) {.inline.} =
  # A reusable delivery slot can already serve a different wait when a
  # custom dispatcher replays a job or retains it and declines the enqueue.
  # Only external dispatchers need a separate one-shot closure.
  let rt {.cursor.} = cast[CpsRuntime](currentRuntimeCtx)
  if not rt.ownsWorker() or rt.flavor != rfMultiThread or
      rt.pinnedCallbackDispatcher == nil:
    cb()
  elif likely(rt.usesWorkerQueue()):
    if not rt.ownerCompletion(rt, currentWorkerId, cb) and not deferCurrentWorker(cb):
      cb()
  else:
    let once = singleDelivery(move(cb))
    if not deferCurrentWorker(once): once()

proc setLocalFutureDefault*(enabled: bool) {.inline.} =
  ## Select local-fast futures for constructors called on this thread.
  ## Isolated reactor threads use this because their continuations and I/O
  ## callbacks never cross a thread boundary. Shared and work-stealing
  ## runtimes leave it disabled.
  localFutureDefault = enabled

proc localFutureDefaultEnabled*(): bool {.inline.} =
  ## Return whether new futures use reactor-local storage by default.
  # A worker visiting another runtime has no local reactor in that pool.
  # Keep the requested policy for when it returns to its own runtime.
  localFutureDefault and (currentEventLoopRuntimePtr == currentRuntimeCtx or
    currentRuntimeCtx == nil or cast[CpsRuntime](currentRuntimeCtx).flavor != rfMultiThread)

proc enter*(handle: RuntimeHandle): RuntimeGuard =
  ## Enter the referenced runtime and retain the previous thread-local binding.
  if handle.runtime == nil:
    raise newException(ValueError, "Cannot enter a nil runtime handle")
  result.prev = cast[CpsRuntime](currentRuntimeCtx)
  result.active = true
  setCurrentRuntime(handle.runtime)

proc leave*(guard: var RuntimeGuard) =
  ## Restore the runtime binding retained by the guard.
  if not guard.active:
    return
  guard.active = false
  setCurrentRuntime(guard.prev)

template withRuntime*(handle: RuntimeHandle, body: untyped): untyped =
  ## Run a block with a temporary thread-local runtime binding.
  block:
    var guard = enter(handle)
    try:
      body
    finally:
      leave(guard)

proc ensureRuntimeWaitReady(rt: CpsRuntime) {.inline.} =
  if rt == nil:
    return
  if rt.waitInitState.load(moAcquire) == 2:
    return
  var expected = 0
  if rt.waitInitState.compareExchange(expected, 1, moAcquireRelease, moAcquire):
    rt.waitWakeSeq.store(0'u64, moRelaxed)
    rt.waitInitState.store(2, moRelease)
  else:
    while rt.waitInitState.load(moAcquire) != 2:
      cpuRelax()

proc runCpsWaitEnter*(rt: CpsRuntime) {.inline.} =
  ## Register a synchronous waiter with the runtime.
  ensureRuntimeWaitReady(rt)
  if rt != nil:
    discard rt.waiters.fetchAdd(1, moAcquireRelease)

const WaitBits = sizeof(uint) * 8

proc initRunCpsTargets(rt: CpsRuntime) =
  ## Set up the synchronous wait index before publishing the shards.
  let workers = rt.ioShardCount
  rt.shardWaits = newSeq[Atomic[pointer]](workers)
  # One bit per worker in a word. Hashing only selects candidates, so
  # collisions cannot send a wake to an unrelated driver.
  var buckets = 1
  while buckets < min(workers, WaitBits): buckets *= 2
  rt.waitBucketMask = buckets - 1
  rt.waitBuckets = newSeq[Atomic[uint]](
    buckets * ((workers + WaitBits - 1) div WaitBits))

proc waitBucket(rt: CpsRuntime, key: pointer): int {.inline.} =
  let p = cast[uint](key)
  int(((p shr 4) xor (p shr 12)) and uint(rt.waitBucketMask))

proc swapRunCpsTarget(rt: CpsRuntime, worker: int, key: pointer): pointer =
  if rt == nil or rt.flavor != rfMultiThread: return nil
  if worker < 0: return rt.primaryWait.exchange(key, moAcquireRelease)
  # The loop's own driver is the only writer of this slot, even when
  # nested. A different worker may change other bits of the same word.
  result = rt.shardWaits[worker].exchange(key, moAcquireRelease)
  if key == result: return
  let base = (worker div WaitBits) * (rt.waitBucketMask + 1)
  let bit = 1'u shl (worker mod WaitBits)
  if result != nil:
    discard rt.waitBuckets[base + rt.waitBucket(result)].fetchAnd(
      not bit, moAcquireRelease)
  if key != nil:
    discard rt.waitBuckets[base + rt.waitBucket(key)].fetchOr(
      bit, moAcquireRelease)
  if result == nil:
    discard rt.shardWaitCount.fetchAdd(1, moAcquireRelease)
  elif key == nil:
    discard rt.shardWaitCount.fetchSub(1, moAcquireRelease)

proc publishWait[F: CpsFuture | CpsVoidFuture](fut: F) =
  if fut.perfMode == fpLocalFast: return
  # Close the register-vs-sleep race. If the callback stack is closed,
  # its release already published the terminal state. Otherwise its
  # eventual closer must acquire our registration before looking for
  # waiters. Never overwrite an in-progress inline installation.
  var head = fut.callbackHead.load(moAcquire)
  while head != CallbackClosed:
    if head == CallbackInlineInit:
      cpuRelax()
      head = fut.callbackHead.load(moAcquire)
    else:
      let same = head
      if fut.callbackHead.compareExchange(head, same, moAcquireRelease, moAcquire):
        return

proc restoreRunCpsTarget(rt: CpsRuntime, worker: int, prior: pointer) {.inline.} =
  discard swapRunCpsTarget(rt, worker, prior)
  if prior != nil:
    # Order restoration against completion's sequence increment. An
    # earlier completion is now visible to the outer driver. A later
    # one will see its restored slot before choosing whom to wake.
    discard rt.waitWakeSeq.fetchAdd(0'u64, moAcquireRelease)

template withRunCpsWait(rt, shard, fut, body: untyped) =
  ## Scope synchronous wake routing to the loop driving this future.
  runCpsWaitEnter(rt)
  let worker = shard
  let prior = swapRunCpsTarget(rt, worker, cast[pointer](fut))
  try:
    if rt != nil and rt.flavor == rfMultiThread: publishWait(fut)
    body
  finally:
    restoreRunCpsTarget(rt, worker, prior)
    runCpsWaitLeave(rt)

proc runCpsWaitLeave*(rt: CpsRuntime) {.inline.} =
  ## Remove a synchronous waiter from the runtime.
  if rt != nil:
    discard rt.waiters.fetchSub(1, moAcquireRelease)

proc runCpsWaitEnter*() {.inline.} =
  ## Register a synchronous waiter with the runtime.
  let rt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
  runCpsWaitEnter(rt)

proc runCpsWaitLeave*() {.inline.} =
  ## Remove a synchronous waiter from the runtime.
  let rt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
  runCpsWaitLeave(rt)

proc waitRunCpsSignal*[T](rt: CpsRuntime, fut: CpsFuture[T]) =
  ## Wait until the future completes, fails, or is cancelled.
  if fut.perfMode == fpLocalFast:
    fut.ensureLocalAffinity("waitRunCpsSignal")
    return
  if rt == nil:
    return
  var seenSeq = rt.waitWakeSeq.load(moAcquire)
  if isTerminalFutureState(fut.atomicState.load(moAcquire)):
    return
  statInc(rtRunCpsWaits)
  var spins = 128
  while not isTerminalFutureState(fut.atomicState.load(moAcquire)):
    if rt.waitWakeSeq.load(moAcquire) != seenSeq:
      return
    if spins > 0:
      cpuRelax()
      dec spins
    else:
      sleep(0)
      spins = 32

proc waitRunCpsSignal*(rt: CpsRuntime, fut: CpsVoidFuture) =
  ## Wait until the future completes, fails, or is cancelled.
  if fut.perfMode == fpLocalFast:
    fut.ensureLocalAffinity("waitRunCpsSignal")
    return
  if rt == nil:
    return
  var seenSeq = rt.waitWakeSeq.load(moAcquire)
  if isTerminalFutureState(fut.atomicState.load(moAcquire)):
    return
  statInc(rtRunCpsWaits)
  var spins = 128
  while not isTerminalFutureState(fut.atomicState.load(moAcquire)):
    if rt.waitWakeSeq.load(moAcquire) != seenSeq:
      return
    if spins > 0:
      cpuRelax()
      dec spins
    else:
      sleep(0)
      spins = 32

proc waitRunCpsSignal*[T](fut: CpsFuture[T]) =
  ## Wait until the future completes, fails, or is cancelled.
  let rt {.cursor.} = if fut.ownerRuntime != nil: fut.ownerRuntime
    else: cast[CpsRuntime](currentRuntimePointer())
  waitRunCpsSignal(rt, fut)

proc waitRunCpsSignal*(fut: CpsVoidFuture) =
  ## Wait until the future completes, fails, or is cancelled.
  let rt {.cursor.} = if fut.ownerRuntime != nil: fut.ownerRuntime
    else: cast[CpsRuntime](currentRuntimePointer())
  waitRunCpsSignal(rt, fut)

# ============================================================
# Continuation lifecycle
# ============================================================

proc newContinuation*(T: typedesc[Continuation],
                      fn: proc(c: sink Continuation): Continuation {.nimcall.}): T =
  ## Create a new continuation.
  result = T()
  result.fn = fn
  result.state = csRunning
  result.runtimeOwner = cast[CpsRuntime](currentRuntimePointer())

proc pass*(c: sink Continuation): Continuation {.inline.} =
  ## Return the continuation as-is for the trampoline to execute next.
  result = move(c)

proc halt*(c: sink Continuation): Continuation {.inline.} =
  ## Mark the continuation as finished and stop the chain.
  c.state = csFinished
  c.fn = nil
  result = move(c)

proc suspend*(c: sink Continuation): Continuation {.inline.} =
  ## Suspend the continuation. It will be resumed by an external event.
  c.fn = nil
  c.state = csSuspended
  result = move(c)

proc fail*(c: sink Continuation, err: ref CatchableError): Continuation {.inline.} =
  ## Set the continuation into an error state.
  c.state = csError
  c.fn = nil
  result = move(c)

proc isRunning*(c: Continuation): bool {.inline.} =
  ## Return whether the future is currently running.
  c.fn != nil

proc isFinished*(c: Continuation): bool {.inline.} =
  ## Return whether the future has reached a terminal state.
  c.state in {csFinished, csError}

proc isSuspended*(c: Continuation): bool {.inline.} =
  ## Return whether the future is suspended.
  c.state == csSuspended

# ============================================================
# Trampoline - stack-safe execution
# ============================================================

proc initTrampoline*(c: sink Continuation): Trampoline {.inline.} =
  ## Initialize trampoline.
  Trampoline(current: move(c))

proc bounce*(t: var Trampoline): bool {.inline.} =
  ## Execute one step. Returns true if there are more steps.
  if t.current.isNil:
    return false
  let fn = t.current.fn
  if fn.isNil:
    return false
  # A caller can retry an explicit trampoline after its step raises.
  # Keep the old frame until the replacement returns successfully.
  t.current = fn(t.current)
  if t.current.isNil:
    return false
  result = not t.current.fn.isNil

proc localRuntimeOwner(targetRt: CpsRuntime): bool {.inline.} =
  targetRt == nil or
    (targetRt.flavor != rfMultiThread and
      isSchedulerWorker and currentRuntimeCtx == cast[pointer](targetRt)) or
    (isSchedulerWorker and currentEventLoopRuntimePtr == cast[pointer](targetRt))

proc canRunInline(targetRt: CpsRuntime): bool {.inline.} =
  ## Inspect an off-runtime dispatcher only while teardown cannot clear it.
  if targetRt.localRuntimeOwner():
    return true
  let borrow = targetRt.beginDispatcherBorrow()
  if not borrow.dispatcherBorrowAccepted():
    return false
  try:
    result = targetRt.continuationDispatcher == nil
  finally:
    targetRt.endDispatcherBorrow(borrow)

template withOwner(targetRt: CpsRuntime, body: untyped) =
  let prevRt {.cursor.} = cast[CpsRuntime](currentRuntimeCtx)
  if targetRt != nil and targetRt != prevRt:
    setCurrentRuntime(targetRt)
  try:
    body
  finally:
    if targetRt != nil and targetRt != prevRt:
      setCurrentRuntime(prevRt)

template runBound(c: Continuation, targetRt: CpsRuntime) =
  withOwner(targetRt):
    result = move(c)
    while not result.isNil:
      let fn = result.fn
      if fn.isNil:
        break
      result = fn(move(result))

template runInlineIfLocal*(frame: Continuation, body: untyped) =
  ## Run the first step of a typed poll only when run() would enter it
  ## here. An unbound caller must still enter the main runtime or dispatch
  ## through its owner. Restore the original binding on all exits.
  block:
    let targetRt {.cursor.} = frame.runtimeOwner
    if targetRt.canRunInline() and mtDispatcher == nil:
      withOwner(targetRt):
        body

proc run*(c: sink Continuation): Continuation {.discardable.} =
  ## Run a continuation chain to completion or suspension via trampoline.
  ## Uses a direct while loop — no Trampoline struct overhead.
  ## The fn pointer is loaded exactly once per iteration to prevent
  ## TOCTOU races when another thread modifies the continuation.
  let targetRt {.cursor.} = if c != nil: c.runtimeOwner else: nil
  if not targetRt.localRuntimeOwner():
    let borrow = targetRt.beginDispatcherBorrow()
    if not borrow.dispatcherBorrowAccepted():
      retainRejectedContinuation(c)
      return nil
    try:
      if targetRt.continuationDispatcher != nil:
        targetRt.continuationDispatcher(move(c))
        return nil
    finally:
      targetRt.endDispatcherBorrow(borrow)
  # Compatibility hook for embedders using the original MT dispatcher API.
  if mtDispatcher != nil:
    mtDispatcher(move(c))
    return nil
  runBound(c, targetRt)

proc runUntilSuspend*(c: sink Continuation): Continuation =
  ## Run until the continuation suspends or finishes.
  ## Single-load fn to match run() TOCTOU fix.
  let targetRt {.cursor.} = if c != nil: c.runtimeOwner else: nil
  runBound(c, targetRt)

# ============================================================
# CpsFuture[T] operations
# ============================================================

const SharedFuturesOnly = defined(cpsSharedFuturesOnly)

proc currentThreadToken(): pointer {.inline.} =
  cast[pointer](addr currentRuntimeCtx)

proc captureLocalOwner[T](fut: CpsFuture[T]) {.inline.} =
  fut.localOwnerThreadToken = currentThreadToken()
  fut.localOwnerSchedulerPtr = currentSchedulerPtr
  fut.localOwnerWorkerId = if isSchedulerWorker: currentWorkerId else: -1

proc captureLocalOwner(fut: CpsVoidFuture) {.inline.} =
  fut.localOwnerThreadToken = currentThreadToken()
  fut.localOwnerSchedulerPtr = currentSchedulerPtr
  fut.localOwnerWorkerId = if isSchedulerWorker: currentWorkerId else: -1

proc localAffinityOk[F: CpsFuture | CpsVoidFuture](fut: F): bool {.inline.} =
  fut.localOwnerThreadToken == currentThreadToken() and
    (fut.localOwnerSchedulerPtr == nil or
     (isSchedulerWorker and currentSchedulerPtr == fut.localOwnerSchedulerPtr and
      currentWorkerId == fut.localOwnerWorkerId))

proc rootedOwnerOp[F: CpsFuture | CpsVoidFuture](
    fut: F, op: sink proc() {.closure.}): proc() {.closure.} =
  # A submission outside a borrowed scheduler callback needs its own
  # root. Publish just one, and relinquish the submitting frame's copy
  # of the closure before it can run on a different worker.
  let target = cast[pointer](fut)
  var action = move(op)
  result = proc() =
    try:
      action()
    finally:
      let held {.cursor.} = cast[F](target)
      GC_unref(held)

proc dispatchLocalOwnerOp(rt: CpsRuntime, owner: int,
                          op: sink proc() {.closure.},
                          acceptedCancellation: bool): bool {.inline.} =
  # Only the native scheduler knows that this work was already accepted.
  # A replacement pinned hook keeps its existing behavior and ownership.
  if acceptedCancellation and rt.usesWorkerQueue() and
      rt.admittedCancellationDispatcher != nil:
    return rt.admittedCancellationDispatcher(owner, move(op))
  rt.pinnedCallbackDispatcher(owner, move(op))

proc tryHopLocalOpToOwner[F: CpsFuture | CpsVoidFuture](
    fut: F, op: sink proc() {.closure.},
    acceptedCancellation = false): bool =
  let rt {.cursor.} = fut.ownerRuntime
  let owner = fut.localOwnerWorkerId
  if rt == nil or owner < 0:
    return false
  let dispatchBorrow = rt.beginDispatcherBorrow()
  if not dispatchBorrow.dispatcherBorrowAccepted():
    retainRejectedCallback(op)
    return false
  try:
    if rt.pinnedCallbackDispatcher == nil:
      return false
    if currentSchedulerPtr == fut.localOwnerSchedulerPtr and
        borrowUntilPinnedReturn(owner):
      # The scheduler will return the borrowed task to this same inbox
      # after the operation. Only the owner touches the future's ARC count.
      return rt.dispatchLocalOwnerOp(owner, move(op), acceptedCancellation)

    var rooted = rootedOwnerOp(fut, move(op))
    GC_ref(fut)
    result = rt.dispatchLocalOwnerOp(owner, move(rooted), acceptedCancellation)
    if not result:
      GC_unref(fut)
  finally:
    rt.endDispatcherBorrow(dispatchBorrow)

proc raiseLocalAffinityViolation(opName: string) {.noinline.} =
  let msg = "local-fast future " & opName &
    " on a foreign thread/worker; call ensureShared() before crossing runtime/thread boundaries"
  when defined(release):
    raise newException(RuntimeAffinityError, msg)
  else:
    raise newException(Defect, msg)

proc ensureLocalAffinity[T](fut: CpsFuture[T], opName: string) {.inline.} =
  if not fut.localAffinityOk():
    raiseLocalAffinityViolation(opName)

proc ensureLocalAffinity(fut: CpsVoidFuture, opName: string) {.inline.} =
  if not fut.localAffinityOk():
    raiseLocalAffinityViolation(opName)

proc isLocalFast*[T](fut: CpsFuture[T]): bool {.inline.} =
  ## Return whether the future uses reactor-local fast state.
  fut.perfMode == fpLocalFast

proc isLocalFast*(fut: CpsVoidFuture): bool {.inline.} =
  ## Return whether the future uses reactor-local fast state.
  fut.perfMode == fpLocalFast

proc isSharedSafe*[T](fut: CpsFuture[T]): bool {.inline.} =
  ## Return whether the future can cross thread boundaries.
  fut.perfMode == fpSharedSafe

proc isSharedSafe*(fut: CpsVoidFuture): bool {.inline.} =
  ## Return whether the future can cross thread boundaries.
  fut.perfMode == fpSharedSafe

proc newCpsFuture*[T](): CpsFuture[T] =
  ## Create a new CPS future.
  when not SharedFuturesOnly:
    if localFutureDefaultEnabled():
      result = CpsFuture[T]()
      result.perfMode = fpLocalFast
      result.localState = FutureStatePending
      result.captureLocalOwner()
      result.ownerRuntime = cast[CpsRuntime](currentRuntimeCtx)
      return
  result = CpsFuture[T]()
  # Atomic[int] zero-initializes to 0 (pending). No lock needed.
  result.perfMode = fpSharedSafe
  result.localState = FutureStatePending
  result.localOwnerThreadToken = currentThreadToken()
  result.localOwnerWorkerId = -1
  result.ownerRuntime = nil

proc newCpsVoidFuture*(): CpsVoidFuture =
  ## Create a new CPS void future.
  when not SharedFuturesOnly:
    if localFutureDefaultEnabled():
      result = CpsVoidFuture()
      result.perfMode = fpLocalFast
      result.localState = FutureStatePending
      result.captureLocalOwner()
      result.ownerRuntime = cast[CpsRuntime](currentRuntimeCtx)
      return
  result = CpsVoidFuture()
  # Atomic[int] zero-initializes to 0 (pending). No lock needed.
  result.perfMode = fpSharedSafe
  result.localState = FutureStatePending
  result.localOwnerThreadToken = currentThreadToken()
  result.localOwnerWorkerId = -1
  result.ownerRuntime = nil

proc newLocalCpsFuture*[T](): CpsFuture[T] =
  ## Create a new local CPS future.
  when SharedFuturesOnly:
    result = newCpsFuture[T]()
  else:
    let rt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
    if rt != nil and rt.flavor == rfMultiThread and not rt.ownsWorker():
      return newCpsFuture[T]()
    result = CpsFuture[T]()
    result.perfMode = fpLocalFast
    result.localState = FutureStatePending
    result.captureLocalOwner()
    result.ownerRuntime = rt

proc newLocalCpsVoidFuture*(): CpsVoidFuture =
  ## Create a new local CPS void future.
  when SharedFuturesOnly:
    result = newCpsVoidFuture()
  else:
    let rt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
    if rt != nil and rt.flavor == rfMultiThread and not rt.ownsWorker():
      return newCpsVoidFuture()
    result = CpsVoidFuture()
    result.perfMode = fpLocalFast
    result.localState = FutureStatePending
    result.captureLocalOwner()
    result.ownerRuntime = rt

# Nim may pass a large sink value by pointer to a literal. Move only
# from a mutable slot. Each nodestroy wrapper immediately passes its
# single incoming ownership to normal, destructor-managed code.
proc completedLocalFutureImpl[T](val: sink T): CpsFuture[T] {.inline.} =
  result = newLocalCpsFuture[T]()
  complete(result, move(val))

proc completedLocalFuture*[T](val: sink T): CpsFuture[T] {.nodestroy.} =
  ## Create an already-completed reactor-local future.
  var slot = val
  result = completedLocalFutureImpl(slot)

proc completedLocalVoidFuture*(): CpsVoidFuture =
  ## Create an already-completed reactor-local void future.
  result = newLocalCpsVoidFuture()
  complete(result)

proc failedLocalFuture*[T](err: sink ref CatchableError): CpsFuture[T] =
  ## Create an already-failed reactor-local future.
  result = newLocalCpsFuture[T]()
  fail(result, move(err))

proc failedLocalVoidFuture*(err: sink ref CatchableError): CpsVoidFuture =
  ## Create an already-failed reactor-local void future.
  result = newLocalCpsVoidFuture()
  fail(result, move(err))

proc completedFutureOwnedImpl[T](val: sink T): CpsFuture[T] {.inline.} =
  when not SharedFuturesOnly:
    if localFutureDefaultEnabled():
      result = newCpsFuture[T]()
      system.swap(result.value, val)
      result.localState = FutureStateDone
      return
  result = CpsFuture[T](value: move(val), ownerRuntime: nil, perfMode: fpSharedSafe,
                        localState: FutureStateDone, localOwnerWorkerId: -1)
  result.atomicState.store(FutureStateDone, moRelaxed)
  result.callbackHead.store(CallbackClosed, moRelaxed)

proc completedFutureOwned*[T](val: sink T): CpsFuture[T] {.inline, nodestroy.} =
  ## Create a completed future, taking ownership of a temporary result.
  ## Uses relaxed store (no CAS needed since the future hasn't been shared yet).
  var slot = val
  result = completedFutureOwnedImpl(slot)

proc completedFuture*[T](val: sink T): CpsFuture[T] {.inline, nodestroy.} =
  ## Create a completed future. A last use transfers the value. Retained
  ## inputs have the same copy semantics as an ordinary assignment.
  var slot = val
  result = completedFutureOwnedImpl(slot)

proc initCompleted[F: CpsVoidFuture | CpsFuture[bool]](fut: F) {.inline.} =
  fut.localState = FutureStateDone
  when not SharedFuturesOnly:
    if localFutureDefaultEnabled():
      fut.perfMode = fpLocalFast
      fut.captureLocalOwner()
      fut.ownerRuntime = cast[CpsRuntime](currentRuntimeCtx)
      return
  fut.perfMode = fpSharedSafe
  fut.localOwnerWorkerId = -1
  fut.atomicState.store(FutureStateDone, moRelaxed)
  fut.callbackHead.store(CallbackClosed, moRelaxed)

proc completedVoidFuture*(): CpsVoidFuture {.inline.} =
  ## Create a void future that is already completed.
  result = CpsVoidFuture()
  result.initCompleted()

# Nim can retain temporary results to the end of a lexical scope.
# A short sequence of immediate operations should reuse storage even
# then. Each cache is bounded and created only on first use.
var
  completedWrites {.threadvar.}: array[4, CpsVoidFuture]
  completedReads {.threadvar.}: array[2, CpsFuture[bool]]
when declared(onThreadDestruction):
  var signalsReleased {.threadvar.}: bool
  proc dropCompletedSignals() {.gcsafe, raises: [].} =
    signalsReleased = true
    reset(completedWrites)
    reset(completedReads)

proc takeCompleted[F: CpsVoidFuture | CpsFuture[bool]](slots: var openArray[F]): F {.inline.} =
  # A wait can bind or pin even a completed result. Reset all metadata
  # once the previous caller has released it. Never touch a retained one.
  when declared(isUniqueRef):
    if slots[0] == nil:
      when declared(onThreadDestruction):
        if signalsReleased: return F()
        if completedWrites[0] == nil and completedReads[0] == nil:
          if not tryRegisterThreadCache(dropCompletedSignals):
            return F()
      for i in 0 ..< slots.len: slots[i] = F()
      return slots[0]
    for i in 0 ..< slots.len:
      if isUniqueRef(slots[i]):
        reset(slots[i][])
        return slots[i]
  F()

proc cachedCompletedVoidFuture*(): CpsVoidFuture {.inline.} =
  ## Return an independent, completed write result on this thread.
  result = takeCompleted(completedWrites)
  result.initCompleted()

proc cachedCompletedFuture*(value: bool): CpsFuture[bool] {.inline.} =
  ## Return an independent, completed read result on this thread.
  result = takeCompleted(completedReads)
  result.value = value
  result.initCompleted()

proc failedFuture*[T](err: sink ref CatchableError): CpsFuture[T] {.inline.} =
  ## Create a future that is already failed with an error.
  when not SharedFuturesOnly:
    if localFutureDefaultEnabled():
      result = newCpsFuture[T]()
      result.error = move(err)
      result.localState = FutureStateDone
      return
  result = CpsFuture[T](error: move(err), ownerRuntime: nil, perfMode: fpSharedSafe,
                        localState: FutureStateDone, localOwnerWorkerId: -1)
  result.atomicState.store(FutureStateDone, moRelaxed)
  result.callbackHead.store(CallbackClosed, moRelaxed)

proc failedVoidFuture*(err: sink ref CatchableError): CpsVoidFuture {.inline.} =
  ## Create a void future that is already failed with an error.
  when not SharedFuturesOnly:
    if localFutureDefaultEnabled():
      result = newCpsVoidFuture()
      result.error = move(err)
      result.localState = FutureStateDone
      return
  result = CpsVoidFuture(error: move(err), ownerRuntime: nil, perfMode: fpSharedSafe,
                         localState: FutureStateDone, localOwnerWorkerId: -1)
  result.atomicState.store(FutureStateDone, moRelaxed)
  result.callbackHead.store(CallbackClosed, moRelaxed)

type CpsPoll*[T] = object
  ## Optional result type for a typed CPS procedure. A nil future means
  ## the value is ready. Read the future instead when it is present, even
  ## if it is already finished. Use asFuture at an ordinary async boundary.
  future*: CpsFuture[T]
  value*: T

proc asFutureImpl[T](outcome: sink CpsPoll[T]): CpsFuture[T] {.inline.} =
  if outcome.future != nil: move(outcome.future)
  else: completedFutureOwnedImpl(move(outcome.value))

proc asFuture*[T](outcome: sink CpsPoll[T]): CpsFuture[T] {.inline, nodestroy.} =
  ## Return the original future if one exists. Otherwise create a completed
  ## future that owns the value. No extra callback is registered.
  var slot = outcome
  result = asFutureImpl(slot)

proc finished*[T](fut: CpsFuture[T]): bool {.inline.} =
  ## Check if the future has completed (successfully or with error).
  if fut.perfMode != fpLocalFast:
    return isTerminalFutureState(fut.atomicState.load(moAcquire))
  if likely(fut.localAffinityOk()): return isTerminalFutureState(fut.localState)
  raiseLocalAffinityViolation("finished")

proc finished*(fut: CpsVoidFuture): bool {.inline.} =
  ## Check if the void future has completed (successfully or with error).
  if fut.perfMode != fpLocalFast:
    return isTerminalFutureState(fut.atomicState.load(moAcquire))
  if likely(fut.localAffinityOk()): return isTerminalFutureState(fut.localState)
  raiseLocalAffinityViolation("finished")

proc checkedCompletion[F: CpsFuture | CpsVoidFuture](f: F): bool {.noinline.} =
  f.finished

template defineRunCheck*(name: untyped, output: typed) =
  ## One invocation holds the frame and its output. The frame can acquire
  ## an output on first suspension, but never replaces a published one.
  ## Use the pending state only on its owner. A transition, promotion or
  ## unverified entry always falls back to the full check in the step.
  var recheck {.noinit.}: uint8
  let signal =
    if output != nil and isLocalFast(output) and localAffinityOk(output): addr output.localState
    else:
      recheck = UseSharedState
      addr recheck
  template name(value: untyped, missing: untyped = nil): bool =
    (if likely(signal[] == FutureStatePending):
       false
     else:
       when missing is bool:
         if value == nil: missing
         else: checkedCompletion(value)
       else: checkedCompletion(value))

template ownerRuntimeRef(fut: typed): CpsRuntime =
  ## Borrow the future's cursor field directly at the call site. Returning it
  ## from a proc creates an owned temporary and races the shared runtime's
  ## non-atomic ARC/ORC count on every completion.
  fut.ownerRuntime

proc futureRuntime*[T](fut: CpsFuture[T]): RuntimeHandle {.inline.} =
  ## Return the runtime currently associated with the future.
  toHandle(ownerRuntimeRef(fut))

proc futureRuntime*(fut: CpsVoidFuture): RuntimeHandle {.inline.} =
  ## Return the runtime currently associated with the future.
  toHandle(ownerRuntimeRef(fut))

proc rebindOwner[F: CpsFuture | CpsVoidFuture](fut: F, rt: CpsRuntime) {.inline.} =
  if fut.ownerRuntime != rt:
    # A recorded wake index belongs to the old pool. An unbound waiter
    # can keep its index when first binding to its own worker's runtime.
    if fut.localOwnerWorkerId >= 0 and
        (fut.ownerRuntime != nil or not rt.ownsWorker()):
      fut.localOwnerWorkerId = -1
    fut.ownerRuntime = rt

proc bindFutureRuntime*[T](fut: CpsFuture[T], handle: RuntimeHandle) {.inline.} =
  ## Associate the future with the supplied runtime.
  if fut.perfMode == fpLocalFast:
    fut.ensureLocalAffinity("bindFutureRuntime")
    if handle.runtime != fut.ownerRuntime:
      fut.ensureShared()
  fut.rebindOwner(handle.runtime)

proc bindFutureRuntime*(fut: CpsVoidFuture, handle: RuntimeHandle) {.inline.} =
  ## Associate the future with the supplied runtime.
  if fut.perfMode == fpLocalFast:
    fut.ensureLocalAffinity("bindFutureRuntime")
    if handle.runtime != fut.ownerRuntime:
      fut.ensureShared()
  fut.rebindOwner(handle.runtime)

proc setFutureRootContinuation*[T](fut: CpsFuture[T], c: Continuation) {.inline.} =
  ## Set the future's root continuation for cancellation and migration.
  fut.rootContinuationPtr = cast[pointer](c)
  if c != nil and c.runtimeOwner != nil:
    fut.ownerRuntime = c.runtimeOwner

proc setFutureRootContinuation*(fut: CpsVoidFuture, c: Continuation) {.inline.} =
  ## Set the future's root continuation for cancellation and migration.
  fut.rootContinuationPtr = cast[pointer](c)
  if c != nil and c.runtimeOwner != nil:
    fut.ownerRuntime = c.runtimeOwner

proc pinFutureRuntime*[T](fut: CpsFuture[T]) {.inline.} =
  ## Pin the future and its root continuation to the supplied runtime.
  if fut.perfMode == fpLocalFast:
    fut.ensureLocalAffinity("pinFutureRuntime")
  if fut.ownerRuntime == nil:
    # Keep the borrowed binding out of the runtime's shared ARC/ORC count.
    fut.ownerRuntime = cast[CpsRuntime](currentRuntimePointer())
  fut.runtimePinned.store(true, moRelease)
  if fut.localOwnerWorkerId < 0 and fut.ownerRuntime.ownsWorker():
    fut.localOwnerWorkerId = currentWorkerId

proc pinFutureRuntime*(fut: CpsVoidFuture) {.inline.} =
  ## Pin the future and its root continuation to the supplied runtime.
  if fut.perfMode == fpLocalFast:
    fut.ensureLocalAffinity("pinFutureRuntime")
  if fut.ownerRuntime == nil:
    # Keep the borrowed binding out of the runtime's shared ARC/ORC count.
    fut.ownerRuntime = cast[CpsRuntime](currentRuntimePointer())
  fut.runtimePinned.store(true, moRelease)
  if fut.localOwnerWorkerId < 0 and fut.ownerRuntime.ownsWorker():
    fut.localOwnerWorkerId = currentWorkerId

proc isRuntimePinned*[T](fut: CpsFuture[T]): bool {.inline.} =
  ## Return whether the future is pinned to a runtime.
  fut.runtimePinned.load(moAcquire)

proc isRuntimePinned*(fut: CpsVoidFuture): bool {.inline.} =
  ## Return whether the future is pinned to a runtime.
  fut.runtimePinned.load(moAcquire)

proc rememberWaitWorker[F: CpsFuture | CpsVoidFuture](fut: F) {.inline.} =
  if fut.localOwnerWorkerId >= 0: return
  let rt {.cursor.} =
    if fut.ownerRuntime != nil: fut.ownerRuntime
    else: cast[CpsRuntime](currentRuntimeCtx)
  if rt.ownsWorker():
    fut.localOwnerWorkerId = currentWorkerId

proc pinFutureWaitWorker*[T](fut: CpsFuture[T]) {.inline.} =
  ## Record the scheduler worker whose nested ``runCps`` loop must be woken.
  fut.rememberWaitWorker()

proc pinFutureWaitWorker*(fut: CpsVoidFuture) {.inline.} =
  ## Record the scheduler worker whose nested ``runCps`` loop must be woken.
  fut.rememberWaitWorker()

proc tryMigrateTo*[T](fut: CpsFuture[T], handle: RuntimeHandle): bool =
  ## Attempt to move the future to another runtime without blocking.
  if fut.perfMode == fpLocalFast:
    fut.ensureShared()
  if handle.runtime == nil:
    return false
  if fut.isRuntimePinned():
    return false
  fut.rebindOwner(handle.runtime)
  let root = cast[Continuation](fut.rootContinuationPtr)
  if root != nil:
    root.runtimeOwner = handle.runtime
  result = true

proc tryMigrateTo*(fut: CpsVoidFuture, handle: RuntimeHandle): bool =
  ## Attempt to move the future to another runtime without blocking.
  if fut.perfMode == fpLocalFast:
    fut.ensureShared()
  if handle.runtime == nil:
    return false
  if fut.isRuntimePinned():
    return false
  fut.rebindOwner(handle.runtime)
  let root = cast[Continuation](fut.rootContinuationPtr)
  if root != nil:
    root.runtimeOwner = handle.runtime
  result = true

proc migrateTo*[T](fut: CpsFuture[T], handle: RuntimeHandle) =
  ## Move the future to another runtime.
  if not tryMigrateTo(fut, handle):
    raise newException(RuntimeAffinityError,
      "cannot migrate future to runtime " & $handle.runtimeId() &
      ": future is runtime-pinned")

proc migrateTo*(fut: CpsVoidFuture, handle: RuntimeHandle) =
  ## Move the future to another runtime.
  if not tryMigrateTo(fut, handle):
    raise newException(RuntimeAffinityError,
      "cannot migrate future to runtime " & $handle.runtimeId() &
      ": future is runtime-pinned")

proc dispatchCallback(rt: CpsRuntime, targetWorker: int,
                      cb: sink proc() {.closure.},
                      fromFuture: static bool = true) {.inline.} =
  ## Fire a single callback on the target runtime, dispatching to workers
  ## when the runtime has a scheduler dispatcher configured.
  # Direct worker turns share dispatcher semantics without registering a
  # future callback. Keep those turns out of the future counters.
  when fromFuture:
    statInc(rtCallbacksFired)
  if rt != nil:
    let dispatchBorrow = rt.beginDispatcherBorrow()
    if not dispatchBorrow.dispatcherBorrowAccepted():
      retainRejectedCallback(cb)
      return
    try:
      if targetWorker != -1 and rt.pinnedCallbackDispatcher != nil:
        {.cast(gcsafe).}:
          if likely(rt.usesWorkerQueue()):
            if not rt.ownerCompletion(rt, targetWorker, cb):
              discard rt.pinnedCallbackDispatcher(targetWorker, move(cb))
          else:
            discard rt.pinnedCallbackDispatcher(targetWorker,
              singleDelivery(move(cb)))
        return
      if rt.callbackDispatcher != nil:
        {.cast(gcsafe).}:
          # Decide at publication. The owner can install a dispatcher
          # after the same reusable callback was registered on a future.
          if unlikely(not rt.usesRuntimeQueue()):
            rt.callbackDispatcher(singleDelivery(move(cb)))
          elif not rt.ownsWorker() or
              not rt.ownerCompletion(rt, currentWorkerId, cb):
            rt.callbackDispatcher(move(cb))
        return

      let prevRt {.cursor.} = cast[CpsRuntime](currentRuntimeCtx)
      var mustEnter = rt != prevRt
      # ST fast path: if this callback targets the default current-thread
      # runtime and no explicit runtime is entered, avoid enter/leave churn.
      if mustEnter and prevRt == nil and rt.flavor == rfCurrentThread and
          cast[pointer](rt) == loadMainRuntimeFast():
        mustEnter = false
      if mustEnter:
        setCurrentRuntime(rt)
      try:
        try:
          cb()
        except CatchableError:
          statInc(rtCallbackErrors)
      finally:
        if mustEnter:
          setCurrentRuntime(prevRt)
    finally:
      rt.endDispatcherBorrow(dispatchBorrow)
  else:
    let prevRt {.cursor.} = cast[CpsRuntime](currentRuntimeCtx)
    try:
      try:
        cb()
      except CatchableError:
        statInc(rtCallbackErrors)
    finally:
      discard prevRt

# Callback nodes may outlive their registering OS thread. Nim 2.2's
# allocShared uses the thread allocator under ARC, and a later thread may
# reuse that allocator's address. Keep the unmanaged node and closure pair
# in one process-heap allocation. Closure ownership still follows its route.
proc allocCallbackStorage(size: csize_t): pointer {.
  importc: "malloc", header: "<stdlib.h>".}
proc freeCallbackStorage(p: pointer) {.
  importc: "free", header: "<stdlib.h>".}

proc allocCallbackNode(cb: sink proc() {.closure.}, targetRt: CpsRuntime,
                       targetWorker: int, tracked: bool = false): ptr CallbackNode {.inline.} =
  let size = if tracked: sizeof(WaitCallbackNode) else: sizeof(CallbackNode)
  result = cast[ptr CallbackNode](allocCallbackStorage(size.csize_t))
  if result == nil:
    raise newException(OutOfMemDefect, "Cannot allocate a CPS callback node")
  result.next = nil
  result.task = takeClosureTask(cb)
  result.targetRuntime = cast[pointer](targetRt)
  result.targetWorker = int16(targetWorker)
  result.tracked = tracked
  result.indexed = false
  statInc(rtCallbackNodesAllocated)

proc takeCallbackProc(node: ptr CallbackNode): proc() {.closure.} {.inline.} =
  copyMem(addr result, addr node.task, sizeof(result))
  wasMoved(node.task)

proc fireCallbackNode(node: ptr CallbackNode, admitted: bool) {.inline.} =
  var task = move(node.task)
  let targetRt {.cursor.} = cast[CpsRuntime](node.targetRuntime)
  let targetWorker = int(node.targetWorker)
  if targetRt != nil and targetWorker != -1:
    if not admitted:
      # The target owner has closed admission. Keep the raw owner-affine
      # capture inert under every memory mode.
      return
    when defined(cpsDispatchBorrowProbe):
      pauseDispatchBorrowProbe(targetRt)
    if targetRt.ownedClosureDispatcher != nil:
      {.cast(gcsafe).}:
        if targetRt.ownedClosureDispatcher(targetWorker, task):
          return
      # A rejected raw pair still belongs to the recorded owner. That owner is
      # unavailable, so no publishing thread may destroy the capture.
      return
  var cb: proc() {.closure.}
  copyMem(addr cb, addr task, sizeof(cb))
  wasMoved(task)
  if targetRt == nil:
    cb()
  else:
    dispatchCallback(targetRt, targetWorker, move(cb))

proc freeCallbackNode(node: ptr CallbackNode) {.inline.} =
  statInc(rtCallbackNodesFreed)
  freeCallbackStorage(node)

const InlineCallbackBorrowCapacity = 4

type CallbackBorrowEntry = object
  runtime: pointer
  borrow: DispatcherBorrow

proc fireCallbackStack(head: pointer) {.inline.} =
  ## One future completion publishes one detached observer cohort. Acquire at
  ## most one borrow per target runtime before transferring any callback, so
  ## gate closure cannot split observers of this completion for that runtime.
  ## Multiple runtimes linearize independently in first-observer order.
  var inlineBorrows: array[InlineCallbackBorrowCapacity, CallbackBorrowEntry]
  var inlineLen = 0
  var overflow: seq[CallbackBorrowEntry]

  var scan = head
  while scan != nil and scan != CallbackClosed:
    let node = cast[ptr CallbackNode](scan)
    let target = node.targetRuntime
    if target != nil:
      var known = false
      for i in 0 ..< inlineLen:
        if inlineBorrows[i].runtime == target:
          known = true
          break
      if not known:
        for entry in overflow:
          if entry.runtime == target:
            known = true
            break
      if not known:
        let rt {.cursor.} = cast[CpsRuntime](target)
        let entry = CallbackBorrowEntry(runtime: target,
          borrow: rt.beginDispatcherBorrow())
        if inlineLen < InlineCallbackBorrowCapacity:
          inlineBorrows[inlineLen] = entry
          inc inlineLen
        else:
          overflow.add(entry)
    scan = node.next

  try:
    var p = head
    while p != nil and p != CallbackClosed:
      let node = cast[ptr CallbackNode](p)
      p = node.next
      var selected: DispatcherBorrow
      var found = node.targetRuntime == nil
      if not found:
        for i in 0 ..< inlineLen:
          if inlineBorrows[i].runtime == node.targetRuntime:
            selected = inlineBorrows[i].borrow
            found = true
            break
        if not found:
          for entry in overflow:
            if entry.runtime == node.targetRuntime:
              selected = entry.borrow
              found = true
              break
      let admitted = node.targetRuntime == nil or
        (found and selected.dispatcherBorrowAccepted())
      try:
        if admitted and node.targetRuntime != nil:
          let rt {.cursor.} = cast[CpsRuntime](node.targetRuntime)
          let activation = rt.activateDispatcherBorrow(selected)
          try:
            fireCallbackNode(node, true)
          finally:
            deactivateDispatcherBorrow(activation)
        else:
          fireCallbackNode(node, admitted)
      except CatchableError:
        statInc(rtCallbackErrors)
      finally:
        freeCallbackNode(node)
  finally:
    if overflow.len > 0:
      for i in countdown(overflow.high, 0):
        let rt {.cursor.} = cast[CpsRuntime](overflow[i].runtime)
        rt.endDispatcherBorrow(overflow[i].borrow)
    if inlineLen > 0:
      for i in countdown(inlineLen - 1, 0):
        let rt {.cursor.} = cast[CpsRuntime](inlineBorrows[i].runtime)
        rt.endDispatcherBorrow(inlineBorrows[i].borrow)

proc closeAndTakeCallbackStack[T](fut: CpsFuture[T]): pointer {.inline.} =
  while true:
    let head = fut.callbackHead.load(moAcquire)
    if head == CallbackInlineInit:
      cpuRelax()
      continue
    var expected = head
    if fut.callbackHead.compareExchange(expected, CallbackClosed, moAcquireRelease, moAcquire):
      return head

proc closeAndTakeCallbackStack(fut: CpsVoidFuture): pointer {.inline.} =
  while true:
    let head = fut.callbackHead.load(moAcquire)
    if head == CallbackInlineInit:
      cpuRelax()
      continue
    var expected = head
    if fut.callbackHead.compareExchange(expected, CallbackClosed, moAcquireRelease, moAcquire):
      return head

proc fireCallbacks[T](fut: CpsFuture[T], head: pointer) {.inline.} =
  if head == CallbackInline:
    var cb = move(fut.inlineCallback)
    let rt {.cursor.} = fut.inlineTargetRuntime
    let worker = int(fut.inlineTargetWorker)
    fut.inlineTargetRuntime = nil
    if cb != nil:
      try:
        if rt == nil:
          cb()
        else:
          dispatchCallback(rt, worker, move(cb))
      except CatchableError:
        statInc(rtCallbackErrors)
    return
  fireCallbackStack(head)

proc fireCallbacks(fut: CpsVoidFuture, head: pointer) {.inline.} =
  if head == CallbackInline:
    var cb = move(fut.inlineCallback)
    let rt {.cursor.} = fut.inlineTargetRuntime
    let worker = int(fut.inlineTargetWorker)
    fut.inlineTargetRuntime = nil
    if cb != nil:
      try:
        if rt == nil:
          cb()
        else:
          dispatchCallback(rt, worker, move(cb))
      except CatchableError:
        statInc(rtCallbackErrors)
    return
  fireCallbackStack(head)

proc fireLocalCallback(workerId: int, targetRt: CpsRuntime,
                       cbArg: sink proc() {.closure.},
                       fromFuture: static bool = true) {.inline.} =
  var cb = move(cbArg)
  if cb == nil:
    return
  # A rejecting dispatcher must not interrupt later callbacks or waiters.
  try:
    if targetRt == nil:
      cb()
    else:
      dispatchCallback(targetRt, workerId, move(cb), fromFuture)
  except CatchableError:
    statInc(rtCallbackErrors)

proc callbackAffinity(targetRt: CpsRuntime,
                      cb: proc() {.closure.}): int {.inline.}

proc localObserverWorker(owner: pointer, worker: int, target: CpsRuntime,
                         cb: proc() {.closure.}): int {.inline.} =
  # addCallbackOn can point at a different pool. Keep the future local
  # but choose that pool's worker just as for a shared registration.
  if unlikely(owner != cast[pointer](target)) and target != nil and
      target.flavor == rfMultiThread:
    return callbackAffinity(target, cb)
  worker

proc fireLocalCallbacks[F: CpsFuture | CpsVoidFuture](fut: F) =
  # Detach the entire stack before the first callback. It may drop the
  # caller's last reference to the future, or promote it to shared mode.
  let workerId = fut.localOwnerWorkerId
  let owner = cast[pointer](fut.ownerRuntime)
  var first = move(fut.inlineCallback)
  let target {.cursor.} = fut.inlineTargetRuntime
  fut.inlineTargetRuntime = nil
  var last = move(fut.localLastCallback)
  let runLast = lastCallbackAlways in fut.flags or fut.error != nil
  template deliver(destination, callback: untyped) =
    block:
      let worker = localObserverWorker(owner, workerId, destination, callback)
      fireLocalCallback(worker, destination, move(callback))
  if fut.localCallbacks.len > 0:
    var pending = move(fut.localCallbacks)
    for i in countdown(pending.high, 0):
      deliver(pending[i].targetRuntime, pending[i].cb)
  if first != nil:
    deliver(target, first)
  # This is the oldest registration, possibly a failure-only observer.
  if runLast and last != nil:
    deliver(target, last)

proc wakeOtherWaiters(rt: CpsRuntime, owner: int, key: pointer) {.noinline.} =
  if rt.wakeIoShard == nil: return
  let width = rt.waitBucketMask + 1
  var base = 0
  var bucket = rt.waitBucket(key)
  while bucket < rt.waitBuckets.len:
    var candidates = rt.waitBuckets[bucket].load(moAcquire)
    while candidates != 0:
      let i = base + countTrailingZeroBits(candidates)
      candidates = candidates and (candidates - 1)
      if i != owner and rt.shardWaits[i].load(moAcquire) == key:
        rt.wakeIoShard(i)
    base += WaitBits
    bucket += width

proc wakeAfterCompletion(rt: CpsRuntime, workerId: int, key: pointer) {.inline.} =
  if rt == nil: return
  if rt.waiters.load(moAcquire) > 0:
    statInc(rtRunCpsWakeSignals)
    discard rt.waitWakeSeq.fetchAdd(1'u64, moAcquireRelease)
    if workerId >= 0 and rt.primaryWait.load(moAcquire) == key and
        rt.wakeReactor != nil and rt.wakeIoShard != nil:
      rt.wakeReactor()
    if rt.shardWaitCount.load(moAcquire) > 0:
      wakeOtherWaiters(rt, workerId, key)
  elif workerId >= 0 or (isReactorThread and not isSchedulerWorker and
                         currentRuntimeCtx == cast[pointer](rt)):
    return
  # A manual driver can be between checking the future and entering
  # tick(). A foreign completion must leave a coalesced wake pending.
  if workerId >= 0 and rt.wakeIoShard != nil:
    rt.wakeIoShard(workerId)
  elif rt.wakeReactor != nil:
    rt.wakeReactor()

template notifyCompletion(fut, callbacks: untyped) =
  # A callback may rebind the future or drop its last application
  # reference. Wake the runtime that was waiting when it finished.
  block:
    let owner {.cursor.} = ownerRuntimeRef(fut)
    let worker = fut.localOwnerWorkerId
    let key = cast[pointer](fut)
    callbacks
    wakeAfterCompletion(owner, worker, key)

proc publishLocalCompletion[F: CpsFuture | CpsVoidFuture](fut: F) {.inline.} =
  fut.localState = FutureStateDone
  fut.rootContinuationPtr = nil
  statInc(rtCompletions)
  notifyCompletion(fut):
    fut.fireLocalCallbacks()

proc publishSharedCompletion[F: CpsFuture | CpsVoidFuture](fut: F) {.inline.} =
  fut.atomicState.store(FutureStateDone, moRelease)
  fut.rootContinuationPtr = nil
  statInc(rtCompletions)
  notifyCompletion(fut):
    fireCallbacks(fut, closeAndTakeCallbackStack(fut))

proc tryClaimHandoff*[F: CpsFuture | CpsVoidFuture](fut: F): bool {.inline.} =
  ## Claim a queued waiter before transferring a permit or a value to it.
  ## This competes with cancellation without running any callbacks. On success
  ## call completeHandoff exactly once, after releasing the queue lock.
  if fut.perfMode == fpLocalFast:
    fut.ensureLocalAffinity("tryClaimHandoff")
    if fut.localState != FutureStatePending:
      return false
    fut.localState = FutureStateCompleting
    return true
  var expected = FutureStatePending
  fut.atomicState.compareExchange(expected, FutureStateCompleting,
                                  moAcquireRelease, moAcquire)

template publishHandoff(fut, writeValue: untyped) =
  if fut.perfMode == fpLocalFast:
    fut.ensureLocalAffinity("completeHandoff")
    assert fut.localState == FutureStateCompleting
    writeValue
    fut.publishLocalCompletion()
  else:
    assert fut.atomicState.load(moAcquire) == FutureStateCompleting
    writeValue
    fut.publishSharedCompletion()

proc completeHandoff*(fut: CpsVoidFuture) {.inline.} =
  ## Complete a permit or send waiter reserved with tryClaimHandoff.
  publishHandoff(fut):
    discard

proc grantPermit*(fut: CpsVoidFuture, source: PermitSource) {.inline.} =
  ## Attach the grant before publishing a queued waiter, or before returning
  ## a fresh, already completed acquisition. Never retain a source while its
  ## waiter is still in the source's queue.
  fut.permit = source

proc preparePermitResume*(c: Continuation, fut: CpsVoidFuture) {.inline.} =
  ## Only a successful acquisition needs a permit. An unclaimed grant stays
  ## on the frame until the first step of the critical section actually runs.
  var source {.cursor.} = fut
  while source.cancelSource != nil:
    source = source.cancelSource
  if source.permit != nil and not source.permitTaken.exchange(true, moAcquireRelease):
    c.resumePermit = source.permit

proc acceptResumePermit*(c: Continuation) {.inline.} =
  ## Transfer release responsibility to the resumed task.
  if c.resumePermit != nil: c.resumePermit = nil

var
  returningPermit {.threadvar.}: bool
  queuedReturns {.threadvar.}: seq[PermitSource]

proc returnUnacceptedPermit(source: sink PermitSource) =
  # In the current-thread runtime, unlocking can run the next waiter's
  # callback inline. A run of cancelled waiters must not recurse per grant.
  if returningPermit:
    queuedReturns.add(move source)
    return
  returningPermit = true
  try:
    source.returnPermit(source)
    while queuedReturns.len > 0:
      let next = queuedReturns.pop()
      next.returnPermit(next)
  finally:
    returningPermit = false

proc abandonResumePermit*(c: Continuation) {.inline.} =
  ## Restore a grant if cancellation skipped the step which would own it.
  if c.resumePermit != nil:
    returnUnacceptedPermit(move c.resumePermit)

proc completeHandoffImpl[T](fut: CpsFuture[T], val: sink T) {.inline.} =
  publishHandoff(fut):
    # The claimed destination is empty. Do not invoke a user-defined
    # assignment hook between reservation and terminal publication.
    system.swap(fut.value, val)

proc completeHandoff*[T](fut: CpsFuture[T], val: sink T) {.inline, nodestroy.} =
  ## Deliver a value to a receiver reserved with tryClaimHandoff.
  var slot = val
  completeHandoffImpl(fut, slot)

proc completeOnOwner[T](fut: CpsFuture[T], val: sink T) {.noinline.} =
  let target = cast[pointer](fut)
  # Transfer the payload before publishing the callback. A synchronous
  # owner can consume it while this submitting thread is still returning.
  var payload = move(val)
  if not fut.tryHopLocalOpToOwner(proc() {.closure.} =
    let local {.cursor.} = cast[CpsFuture[T]](target)
    complete(local, move(payload))
  ):
    raiseLocalAffinityViolation("complete")

proc completeOnOwner(fut: CpsVoidFuture) {.noinline.} =
  let target = cast[pointer](fut)
  if not fut.tryHopLocalOpToOwner(proc() {.closure.} =
    let local {.cursor.} = cast[CpsVoidFuture](target)
    complete(local)
  ):
    raiseLocalAffinityViolation("complete")

proc completeLocal[T](fut: sink CpsFuture[T], val: sink T) {.noinline.} =
  # Hold the last reference across inline callbacks, only on the owner.
  if fut.localState == FutureStatePending:
    system.swap(fut.value, val)
    fut.publishLocalCompletion()

proc completeLocal(fut: sink CpsVoidFuture) {.noinline.} =
  if fut.localState == FutureStatePending:
    fut.publishLocalCompletion()

proc completeImpl[T](fut: CpsFuture[T], val: sink T,
                     transferred: static bool = false) {.inline.} =
  when transferred:
    if fut.perfMode != fpSharedSafe:
      raise newException(RuntimeAffinityError,
        "completeTransferred requires a shared-safe future")
  else:
    if fut.perfMode == fpLocalFast:
      if fut.localAffinityOk():
        completeLocal(fut, move(val))
      else:
        completeOnOwner(fut, move(val))
      return
  # After claiming the empty slot, a throwing or reentrant assignment
  # hook must not interrupt publication. As for completeHandoff, swap
  # ownership directly. A losing writer destroys its own value on return.
  var expected = FutureStatePending
  if not fut.atomicState.compareExchange(expected, FutureStateCompleting, moAcquireRelease, moAcquire):
    return
  system.swap(fut.value, val)
  fut.publishSharedCompletion()

proc complete*[T](fut: CpsFuture[T], val: sink T) =
  ## Publish the value once and notify waiters. An already settled future
  ## discards the incoming value. A later read can still observe the winner.
  var slot = val
  completeImpl(fut, slot)

proc complete*(fut: CpsVoidFuture) =
  ## Complete the future and notify its waiters.
  if fut.perfMode == fpLocalFast:
    if fut.localAffinityOk():
      completeLocal(fut)
    else:
      completeOnOwner(fut)
    return
  ## Complete a void future. Lock-free.
  var expected = FutureStatePending
  if not fut.atomicState.compareExchange(expected, FutureStateCompleting, moAcquireRelease, moAcquire):
    return
  fut.publishSharedCompletion()

proc completeTransferred*[T](fut: CpsFuture[T], valArg: sink T) =
  ## Move a worker-owned value into a shared future without retaining and
  ## releasing that value on two ARC/ORC heaps.
  var slot = valArg
  completeImpl(fut, slot, transferred = true)

proc completeOwned*[T](fut: CpsFuture[T], val: sink T) {.inline, nodestroy.} =
  ## Complete a future using a temporary result. A foreign completion
  ## still hands the operation back to the owner of a local future.
  var slot = val
  completeImpl(fut, slot)

proc failOnOwner[F: CpsFuture | CpsVoidFuture](
    fut: F, errArg: sink ref CatchableError) {.noinline.} =
  # A sink parameter can still be a copy of a caller-owned lvalue. Moving
  # that copy would leave the same ORC exception on both workers' heaps.
  # Reject it before publishing an owner task. A fresh exception or an
  # explicitly moved, exclusively owned one is safe to hand over.
  when declared(isUniqueRef):
    if errArg != nil and not isUniqueRef(errArg):
      raise newException(RuntimeAffinityError,
        "foreign local-fast failure requires exclusive exception ownership; " &
        "pass a fresh exception or move an unaliased one")
  let target = cast[pointer](fut)
  # The producer's temporary error must have a single owner before the
  # pinned callback can run. Copying it here leaves an ARC/ORC reference
  # on each worker while the owner mutates its cycle metadata.
  var failure = move(errArg)
  if not fut.tryHopLocalOpToOwner(proc() {.closure.} =
    let local {.cursor.} = cast[F](target)
    fail(local, move(failure))
  ):
    raiseLocalAffinityViolation("fail")

proc failLocal[F: CpsFuture | CpsVoidFuture](
    fut: sink F, errArg: sink ref CatchableError) {.noinline.} =
  if fut.localState != FutureStatePending:
    return
  fut.error = move(errArg)
  fut.localState = FutureStateDone
  fut.rootContinuationPtr = nil
  statInc(rtFailures)
  deliverFailure(fut.error):
    notifyCompletion(fut):
      fut.fireLocalCallbacks()

proc publishSharedFailure[F: CpsFuture | CpsVoidFuture](fut: F) =
  fut.atomicState.store(FutureStateDone, moRelease)
  fut.rootContinuationPtr = nil
  statInc(rtFailures)
  deliverFailure(fut.error):
    notifyCompletion(fut):
      fireCallbacks(fut, closeAndTakeCallbackStack(fut))

proc fail*[T](fut: CpsFuture[T], err: sink ref CatchableError) =
  ## Fail the future and notify its waiters.
  if fut.perfMode == fpLocalFast:
    if fut.localAffinityOk():
      failLocal(fut, move(err))
    else:
      failOnOwner(fut, move(err))
    return
  ## Fail a typed future with an error. Lock-free.
  var expected = FutureStatePending
  if not fut.atomicState.compareExchange(expected, FutureStateCompleting, moAcquireRelease, moAcquire):
    return
  fut.error = move(err)
  publishSharedFailure(fut)

proc fail*(fut: CpsVoidFuture, err: sink ref CatchableError) =
  ## Fail the future and notify its waiters.
  if fut.perfMode == fpLocalFast:
    if fut.localAffinityOk():
      failLocal(fut, move(err))
    else:
      failOnOwner(fut, move(err))
    return
  ## Fail a void future with an error. Lock-free.
  var expected = FutureStatePending
  if not fut.atomicState.compareExchange(expected, FutureStateCompleting, moAcquireRelease, moAcquire):
    return
  fut.error = move(err)
  publishSharedFailure(fut)

proc failTransferred*[T](fut: CpsFuture[T],
                         errArg: sink ref CatchableError) =
  ## Move a worker-owned error into a shared future without retaining and
  ## releasing the exception on two ARC/ORC heaps.
  if fut.perfMode != fpSharedSafe:
    raise newException(RuntimeAffinityError,
      "failTransferred requires a shared-safe future")
  when declared(isUniqueRef):
    if errArg != nil and not isUniqueRef(errArg):
      raise newException(RuntimeAffinityError,
        "failTransferred requires exclusive exception ownership")
  var expected = FutureStatePending
  if not fut.atomicState.compareExchange(expected, FutureStateCompleting,
                                          moAcquireRelease, moAcquire):
    return
  fut.error = move(errArg)
  publishSharedFailure(fut)

proc failTransferred*(fut: CpsVoidFuture,
                      errArg: sink ref CatchableError) =
  ## Move a worker-owned error into a shared void future without retaining and
  ## releasing the exception on two ARC/ORC heaps.
  if fut.perfMode != fpSharedSafe:
    raise newException(RuntimeAffinityError,
      "failTransferred requires a shared-safe future")
  when declared(isUniqueRef):
    if errArg != nil and not isUniqueRef(errArg):
      raise newException(RuntimeAffinityError,
        "failTransferred requires exclusive exception ownership")
  var expected = FutureStatePending
  if not fut.atomicState.compareExchange(expected, FutureStateCompleting,
                                          moAcquireRelease, moAcquire):
    return
  fut.error = move(errArg)
  publishSharedFailure(fut)

proc cancellationError[F: CpsFuture | CpsVoidFuture](fut: F): ref CatchableError {.noinline.} =
  # The thread that cancels a shared future can finish before the
  # consumer observes it. Never retain an exception from that thread.
  # Only the creator accesses the cached exception on a cancelled future.
  if fut.localOwnerThreadToken != currentThreadToken():
    return newException(CancellationError, "cancelled")
  if fut.error == nil: fut.error = newException(CancellationError, "cancelled")
  fut.error

type AwaitStatus {.pure.} = enum pending, succeeded, failed

proc inspectAwait[F: CpsFuture | CpsVoidFuture](fut: F): AwaitStatus {.inline.} =
  # The generated await code consumes a successful observation immediately.
  # Do not inspect error or value storage before observing publication.
  var state: int
  if fut.perfMode == fpLocalFast:
    if unlikely(not fut.localAffinityOk()):
      raiseLocalAffinityViolation("finished")
    state = int(fut.localState)
  else:
    state = fut.atomicState.load(moAcquire)
  if not isTerminalFutureState(state):
    return AwaitStatus.pending
  # Shared cancellation creates its exception lazily in getError().
  if state == FutureStateCancelled or fut.error != nil: AwaitStatus.failed
  else: AwaitStatus.succeeded

template checkError(fut, operation: untyped): bool =
  if fut.perfMode == fpLocalFast:
    fut.ensureLocalAffinity(operation)
    fut.error != nil
  else:
    let state = fut.atomicState.load(moAcquire)
    state == FutureStateCancelled or (state == FutureStateDone and fut.error != nil)

template fetchError(fut: untyped): untyped =
  if fut.perfMode == fpLocalFast:
    fut.ensureLocalAffinity("getError")
    fut.error
  else:
    let state = fut.atomicState.load(moAcquire)
    if state == FutureStateCancelled: cancellationError(fut)
    elif state == FutureStateDone: fut.error
    else: nil

proc hasError*[T](fut: CpsFuture[T]): bool {.inline.} =
  ## Return whether the operation completed with an error.
  checkError(fut, "hasError")

proc hasError*(fut: CpsVoidFuture): bool {.inline.} =
  ## Return whether the operation completed with an error.
  checkError(fut, "hasError")

proc getError*[T](fut: CpsFuture[T]): ref CatchableError {.inline.} =
  ## Return the error that failed the future.
  fetchError(fut)

proc getError*(fut: CpsVoidFuture): ref CatchableError {.inline.} =
  ## Return the error that failed the future.
  fetchError(fut)

template checkRead(fut: untyped) =
  if fut.perfMode == fpLocalFast:
    fut.ensureLocalAffinity("read")
    assert isTerminalFutureState(fut.localState), "Future not yet completed"
  else:
    let state = fut.atomicState.load(moAcquire)
    assert isTerminalFutureState(state), "Future not yet completed"
    if state == FutureStateCancelled:
      raise cancellationError(fut)
  if fut.error != nil:
    raise fut.error

proc settledSlot[T](fut: CpsFuture[T]): lent T {.inline.} =
  when not supportsCopyMem(T):
    if forwardedSource in fut.flags:
      return fut.cancelSource.value
    if fut.valueOwner != nil:
      return fut.valueOwner.value
  result = fut.value

proc copyAwaitValue[T](fut: CpsFuture[T]): T {.inline.} =
  # Only called after inspectAwait succeeds, with the input owner still
  # retained. Returning T preserves read()'s independent copy semantics.
  result = settledSlot(fut)

proc readBorrowed*[T](fut: CpsFuture[T]): lent T {.inline.} =
  ## Inspect a completed value without copying its strings or sequences.
  ## Keep the future alive while using the result. Like read(), this
  ## raises the original error on failure or cancellation.
  checkRead(fut)
  result = settledSlot(fut)

proc read*[T](fut: CpsFuture[T]): T =
  ## Return the completed future's value or raise its terminal error.
  result = fut.readBorrowed()

proc read*[T](outcome: CpsPoll[T]): T {.inline.} =
  ## Read an inline value or check and read its completed future.
  ## Use await inside a CPS procedure when the call can still be pending.
  if outcome.future == nil: outcome.value
  else: outcome.future.read()

proc read*(fut: CpsVoidFuture) =
  ## Return the completed future's value or raise its terminal error.
  checkRead(fut)

proc fireTerminalCallback(targetRt: CpsRuntime, workerId: int,
                          error: ref CatchableError, cb: sink proc() {.closure.}) =
  # Completion can win the race with registration. A late listener
  # must get exactly the same exception context as an earlier one.
  if error == nil:
    fireLocalCallback(workerId, targetRt, move(cb))
  else:
    deliverFailure(error):
      fireLocalCallback(workerId, targetRt, move(cb))

proc defaultCallbackRuntimePtr(): pointer {.inline.} =
  if currentRuntimeCtx != nil:
    return currentRuntimeCtx
  if gMainRuntimeCallbacksInlineFast.load(moAcquire) != 0:
    return nil
  gMainRuntimeFast.load(moAcquire)

proc callbackAffinity(targetRt: CpsRuntime,
                      cb: proc() {.closure.}): int {.inline.} =
  ## Keep every alias of one closure environment on one worker. ORC cycle
  ## roots are thread-local, so allowing aliases to retire on different
  ## workers is unsafe even when the queue transfer itself is move-only.
  if targetRt == nil or targetRt.flavor != rfMultiThread: return -1
  let workers = targetRt.ioShardCount
  if workers <= 0: return -1
  if isReactorThread and not isSchedulerWorker and
     currentRuntimeCtx == cast[pointer](targetRt):
    return MainReactorCallbackWorker
  if targetRt.ownsWorker():
    return currentWorkerId
  var words: array[2, pointer]
  static: assert sizeof(cb) == sizeof(words)
  copyMem(addr words, unsafeAddr cb, sizeof(words))
  if words[1] == nil:
    return 0
  int((cast[uint](words[1]) shr 4) mod uint(workers))

proc addSharedCallback[F: CpsFuture | CpsVoidFuture](fut: F,
    targetRt: CpsRuntime, cbArg: sink proc() {.closure.},
    tracked: bool = false): uint {.noinline.} =
  # A completion can consume a node immediately after publication.
  # Capture its identity before publishing, and inspect only after a claim.
  var cb = move(cbArg)
  let targetWorker = callbackAffinity(targetRt, cb)
  statInc(rtCallbacksRegistered)
  while true:
    let head = fut.callbackHead.load(moAcquire)
    if head == CallbackClosed:
      fireTerminalCallback(targetRt, targetWorker, fut.getError(), move(cb))
      return

    if head == nil:
      var expectedNil = cast[pointer](nil)
      if fut.callbackHead.compareExchange(
        expectedNil,
        CallbackInlineInit,
        moAcquireRelease,
        moAcquire
      ):
        fut.inlineCallback = move(cb)
        fut.inlineTargetRuntime = targetRt
        fut.inlineTargetWorker = int16(targetWorker)
        fut.callbackHead.store(CallbackInline, moRelease)
        return cast[uint](CallbackInline)
      continue

    if head == CallbackInlineInit:
      cpuRelax()
      continue

    if head == CallbackInline:
      var expectedInline = CallbackInline
      if not fut.callbackHead.compareExchange(
        expectedInline,
        CallbackInlineInit,
        moAcquireRelease,
        moAcquire
      ):
        if expectedInline == CallbackClosed:
          fireTerminalCallback(targetRt, targetWorker, fut.getError(), move(cb))
          return
        if expectedInline == CallbackInlineInit:
          cpuRelax()
        continue

      var oldCb = move(fut.inlineCallback)
      let oldRt {.cursor.} = fut.inlineTargetRuntime
      let oldWorker = int(fut.inlineTargetWorker)
      if oldCb == nil:
        fut.inlineCallback = move(cb)
        fut.inlineTargetRuntime = targetRt
        fut.inlineTargetWorker = int16(targetWorker)
        fut.callbackHead.store(CallbackInline, moRelease)
        return cast[uint](CallbackInline)

      let oldNode = allocCallbackNode(move(oldCb), oldRt, oldWorker)
      let newNode = allocCallbackNode(move(cb), targetRt, targetWorker, tracked)
      newNode.next = cast[pointer](oldNode)
      fut.inlineCallback = nil
      fut.inlineTargetRuntime = nil
      let handle = cast[uint](newNode)
      fut.callbackHead.store(cast[pointer](newNode), moRelease)
      return handle

    let node = allocCallbackNode(move(cb), targetRt, targetWorker, tracked)
    let handle = cast[uint](node)
    var expected = head
    # Failed CAS refreshes the head. No reader can see this node until
    # our push wins, so ordinary publisher contention needs no reallocation.
    while true:
      node.next = expected
      if fut.callbackHead.compareExchange(expected, cast[pointer](node),
                                          moAcquireRelease, moAcquire):
        return handle
      if expected == CallbackClosed or expected == CallbackInlineInit or
          expected == nil or expected == CallbackInline:
        break
    cb = takeCallbackProc(node)
    freeCallbackNode(node)
    if expected == CallbackClosed:
      fireTerminalCallback(targetRt, targetWorker, fut.getError(), move(cb))
      return
    if expected == CallbackInlineInit:
      cpuRelax()

proc addCallbackOnRuntime[F: CpsFuture | CpsVoidFuture](fut: F,
    targetRt: CpsRuntime, cbArg: sink proc() {.closure.}) {.inline.} =
  var cb = move(cbArg)
  if cb == nil:
    return
  # An owner-local callback returns to the future's worker. A local
  # listener targeting a different pool resolves its worker at delivery.
  if fut.perfMode == fpLocalFast:
    fut.ensureLocalAffinity("addCallback")
    statInc(rtCallbacksRegistered)
    if isTerminalFutureState(fut.localState):
      let worker = localObserverWorker(cast[pointer](fut.ownerRuntime),
        fut.localOwnerWorkerId, targetRt, cb)
      fireTerminalCallback(targetRt, worker, fut.error, move(cb))
      return
    if fut.inlineCallback == nil and fut.localCallbacks.len == 0 and
        (fut.localLastCallback == nil or fut.inlineTargetRuntime == targetRt):
      fut.inlineCallback = move(cb)
      fut.inlineTargetRuntime = targetRt
      return
    if fut.localLastCallback == nil and fut.localCallbacks.len == 0 and
        fut.inlineTargetRuntime == targetRt:
      # Two listeners on one runtime can share the inline slots. Put
      # the older one last, just like pushing onto the callback stack.
      fut.localLastCallback = move(fut.inlineCallback)
      fut.flags.incl(lastCallbackAlways)
      fut.inlineCallback = move(cb)
      return
    fut.localCallbacks.add LocalCallbackThunk(cb: move(cb), targetRuntime: targetRt)
    return
  discard fut.addSharedCallback(targetRt, move(cb))

proc addCallbackOn*[T](fut: CpsFuture[T], rt: RuntimeHandle,
                       cb: sink proc() {.closure.}) {.inline.} =
  ## Register a callback on the future's owning runtime.
  addCallbackOnRuntime(fut, rt.runtime, move(cb))

proc addCallbackOn*(fut: CpsVoidFuture, rt: RuntimeHandle,
                    cb: sink proc() {.closure.}) {.inline.} =
  ## Register a callback on the future's owning runtime.
  addCallbackOnRuntime(fut, rt.runtime, move(cb))

proc addCallback*[T](fut: CpsFuture[T],
                     cb: sink proc() {.closure.}) {.inline.} =
  ## Register a callback to run when the future completes.
  addCallbackOnRuntime(fut,
    cast[CpsRuntime](defaultCallbackRuntimePtr()), move(cb))

proc addCallback*(fut: CpsVoidFuture,
                  cb: sink proc() {.closure.}) {.inline.} =
  ## Register a callback to run when the future completes.
  addCallbackOnRuntime(fut,
    cast[CpsRuntime](defaultCallbackRuntimePtr()), move(cb))

proc transferLocalCallback[F: CpsFuture | CpsVoidFuture](fut: F,
    previous, replacement: proc() {.closure.}): bool {.inline.} =
  if fut.perfMode == fpLocalFast:
    fut.ensureLocalAffinity("replaceLocalCallback")
    if previous != nil and replacement != nil and
        fut.localState == FutureStatePending and fut.localCallbacks.len == 0 and
        fut.inlineTargetRuntime == cast[CpsRuntime](defaultCallbackRuntimePtr()) and
        fut.inlineCallback == previous:
      fut.inlineCallback = replacement
      return true

proc replaceLocalCallback*[T](fut: CpsFuture[T],
                              previous, replacement: proc() {.closure.}): bool =
  ## Hand a pending local subscription to another callback on the same
  ## runtime, in place. Only the newest, exact inline registration can be
  ## transferred. A declined transfer leaves every callback untouched.
  fut.transferLocalCallback(previous, replacement)

proc replaceLocalCallback*(fut: CpsVoidFuture,
                           previous, replacement: proc() {.closure.}): bool =
  ## As with a value future, transfer only the exact latest subscription.
  fut.transferLocalCallback(previous, replacement)

proc watchSignal(signal: CpsVoidFuture, cb: sink proc() {.closure.}): uint =
  # Only the event loop creates these private, uniquely owned callbacks.
  assert signal.isSharedSafe
  addSharedCallback(signal, cast[CpsRuntime](defaultCallbackRuntimePtr()), move(cb), true)

proc waitPredecessor(node: ptr CallbackNode): var ptr CallbackNode {.inline.} =
  assert node.tracked
  cast[ptr WaitCallbackNode](node).newer

proc withdrawSignal(signal: CpsVoidFuture, handle: uint, cb: proc() {.closure.} = nil) =
  assert signal.isSharedSafe
  if cb == nil and handle == 0: return

  # The same transient marker used for inline-to-list promotion excludes
  # both publishers and completion. No one follows a shared link until
  # they have claimed the head. Release captured objects outside this span.
  var head: pointer
  while true:
    head = signal.callbackHead.load(moAcquire)
    if head == nil or head == CallbackClosed: return
    if head == CallbackInlineInit:
      cpuRelax()
      continue
    var expected = head
    if signal.callbackHead.compareExchange(expected, CallbackInlineInit,
                                           moAcquireRelease, moAcquire):
      break

  var storage: ptr CallbackNode
  var removed: proc() {.closure.}
  if head == CallbackInline:
    if handle != 0 or signal.inlineCallback == cb:
      removed = move(signal.inlineCallback)
      signal.inlineTargetRuntime = nil
      head = nil
  else:
    let first = cast[ptr CallbackNode](head)
    var node = first
    var previous: ptr CallbackNode
    if handle == 0:
      # Preserve exact, newest-first matching for public callback removal.
      while node != nil:
        if node.task.fn == rawProc(cb) and node.task.env == rawEnv(cb): break
        previous = node
        node = cast[ptr CallbackNode](node.next)
    else:
      # A promoted inline callback is always the oldest. All other waits
      # have a stable node. Only these waits need storage for a back link.
      let target = if handle == cast[uint](CallbackInline): nil
                   else: cast[ptr CallbackNode](handle)
      if target == nil or (target != first and
          (not target.indexed or waitPredecessor(target) == nil)):
        # Link just the prefix pushed since the previous withdrawal.
        # Only the original inline listener needs to walk to the tail.
        while node.next != nil:
          previous = node
          node = cast[ptr CallbackNode](node.next)
          if node.tracked: waitPredecessor(node) = previous
          if node.indexed and target != nil: break
          node.indexed = true
      if target != nil:
        node = target
        if node != first: previous = waitPredecessor(node)

    if node != nil:
      if previous == nil: head = node.next
      else: previous.next = node.next
      let older = cast[ptr CallbackNode](node.next)
      if older != nil and older.tracked and older.indexed:
        waitPredecessor(older) = previous
      removed = takeCallbackProc(node)
      storage = node
  signal.callbackHead.store(head, moRelease)
  if storage != nil: freeCallbackNode(storage)
  reset(removed)

proc detachSignalCallback*(signal: CpsVoidFuture, cb: proc() {.closure.}) =
  ## Withdraw an exact pending callback on a shared signal. If completion
  ## already claimed the callback stack it remains responsible for it.
  withdrawSignal(signal, 0, cb)

proc registerFailureCallback[F: CpsFuture | CpsVoidFuture](
    fut: F, rt: CpsRuntime, cb: sink proc() {.closure.}) =
  # Shared or already-published futures keep the normal registration race.
  var onFailure = move(cb)
  addCallbackOnRuntime(fut, rt, proc() =
    if fut.hasError: onFailure()
  )

proc addFailureCallback*[F: CpsFuture | CpsVoidFuture](
    fut: F, cb: sink proc() {.closure.}) =
  ## Run a callback only on failure or cancellation. Local operations
  ## can still register their first waiter without allocating a list.
  if cb == nil: return
  let rt {.cursor.} = cast[CpsRuntime](defaultCallbackRuntimePtr())
  if fut.perfMode == fpLocalFast:
    fut.ensureLocalAffinity("addFailureCallback")
    if fut.localState == FutureStatePending and rt == fut.ownerRuntime and
       fut.localLastCallback == nil and
       fut.inlineCallback == nil and fut.localCallbacks.len == 0:
      statInc(rtCallbacksRegistered)
      # Both inline slots use the registration runtime. A waiter targeting
      # another runtime uses the ordinary list and keeps its own target.
      fut.inlineTargetRuntime = rt
      fut.localLastCallback = move(cb)
      return
  registerFailureCallback(fut, rt, move(cb))

proc promoteLocal[F: CpsFuture | CpsVoidFuture](fut: F) =
  if fut.perfMode == fpSharedSafe:
    return
  fut.ensureLocalAffinity("ensureShared")
  if fut.cancelSource != nil:
    fut.cancelSource.ensureShared()
  when F is CpsFuture:
    if fut.valueOwner != nil:
      fut.valueOwner.ensureShared()
  let localState = int(fut.localState)
  var inlineCb = move(fut.inlineCallback)
  let inlineRt {.cursor.} = fut.inlineTargetRuntime
  var localCbs = move(fut.localCallbacks)

  # An uninterrupted run may still be watching localState. Leave a
  # non-pending marker to route its remaining checks to atomicState.
  fut.localState = UseSharedState
  fut.perfMode = fpSharedSafe
  fut.localOwnerSchedulerPtr = nil
  fut.localCallbacks.setLen(0)
  fut.inlineCallback = nil
  fut.inlineTargetRuntime = nil

  case localState
  of FutureStatePending, FutureStateCompleting, FutureStateCancelling:
    fut.atomicState.store(localState, moRelaxed)
    fut.callbackHead.store(nil, moRelaxed)
    if fut.localLastCallback != nil:
      # Rebuild the stack in registration order before sharing it.
      if lastCallbackAlways in fut.flags:
        addCallbackOnRuntime(fut, inlineRt, move(fut.localLastCallback))
      else:
        registerFailureCallback(fut, inlineRt, move(fut.localLastCallback))
    if inlineCb != nil:
      addCallbackOnRuntime(fut, inlineRt, move(inlineCb))
    if localCbs.len > 0:
      for thunk in mitems(localCbs):
        if thunk.cb != nil:
          addCallbackOnRuntime(fut, thunk.targetRuntime, move(thunk.cb))
  of FutureStateCancelled:
    fut.atomicState.store(FutureStateCancelled, moRelaxed)
    fut.callbackHead.store(CallbackClosed, moRelaxed)
  else:
    fut.atomicState.store(FutureStateDone, moRelaxed)
    fut.callbackHead.store(CallbackClosed, moRelaxed)

proc ensureShared*[T](fut: CpsFuture[T]) =
  ## Promote the future to shared-safe state before it crosses a thread boundary.
  fut.promoteLocal()

proc ensureShared*(fut: CpsVoidFuture) =
  ## Promote the future to shared-safe state before it crosses a thread boundary.
  fut.promoteLocal()

proc shareTaskState(fut: CpsVoidFuture): ptr Atomic[int] =
  # For idle socket probes only. The caller retains the task and serializes
  # retirement with every reader of this address.
  fut.ensureShared()
  addr fut.atomicState

# ============================================================
# Cancellation
# ============================================================

proc isCancelled*[T](fut: CpsFuture[T]): bool {.inline.} =
  ## Check if a future has been cancelled.
  if fut.perfMode == fpLocalFast:
    fut.ensureLocalAffinity("isCancelled")
    return fut.localState == FutureStateCancelled
  fut.atomicState.load(moAcquire) == FutureStateCancelled

proc isCancelled*(fut: CpsVoidFuture): bool {.inline.} =
  ## Check if a void future has been cancelled.
  if fut.perfMode == fpLocalFast:
    fut.ensureLocalAffinity("isCancelled")
    return fut.localState == FutureStateCancelled
  fut.atomicState.load(moAcquire) == FutureStateCancelled

proc linkCancellationSource*[F: CpsFuture | CpsVoidFuture](wrapper, source: F) =
  ## Link a fresh timeout wrapper to its operation before publishing it.
  ## The immutable reference keeps the operation alive during cancellation.
  assert wrapper != source and wrapper.cancelSource == nil
  if wrapper.isSharedSafe and source.isLocalFast:
    source.ensureShared()
  wrapper.cancelSource = source

proc publishCancellation[F: CpsFuture | CpsVoidFuture](fut: F) =
  if fut.perfMode == fpLocalFast:
    fut.error = newException(CancellationError, "cancelled")
  fut.rootContinuationPtr = nil
  statInc(rtCancellations)
  if fut.perfMode == fpLocalFast:
    fut.localState = FutureStateCancelled
  else:
    fut.atomicState.store(FutureStateCancelled, moRelease)
  notifyCompletion(fut):
    # Reserve the whole chain before publishing it. A synchronous callback on
    # either future can now observe cancellation on both source and wrapper.
    if fut.cancelSource != nil:
      publishCancellation(fut.cancelSource)
    if fut.perfMode == fpLocalFast:
      fut.fireLocalCallbacks()
    else:
      fireCallbacks(fut, closeAndTakeCallbackStack(fut))

type IoCancellation = object
  requested: pointer
  prior: ptr IoCancellation

when defined(cpsAttemptCounters):
  var ioCancellationNodes {.threadvar.}: int

proc deferIoCancellation[F: CpsFuture | CpsVoidFuture](fut, requested: F,
    expected: var int) {.noinline.} =
  # A direct request cannot be invalidated by a wrapper settling. Coalesce
  # further requests behind it, without allocating anything in this case.
  let direct = cast[int](fut)
  assert cast[uint](direct) > FutureStateInIo.uint and not isTerminalFutureState(direct)
  if expected == direct or requested.ioCancelPosted.load(moAcquire): return
  if expected == FutureStateInIo and requested == fut:
    GC_ref(fut)
    if fut.atomicState.compareExchange(expected, direct, moAcquireRelease, moAcquire):
      return
    GC_unref(fut)
    if expected == direct or cast[uint](expected) < FutureStateInIo.uint: return

  # A linked request may become ineffective before the owner can retry it.
  # Append competing requests without dereferencing any published node.
  let node = cast[ptr IoCancellation](allocCallbackStorage(sizeof(IoCancellation).csize_t))
  if node == nil: raise newException(OutOfMemDefect, "Cannot retain I/O cancellation")
  node.requested = cast[pointer](requested)
  GC_ref(requested)
  # A local wrapper has just one publisher. Mark it before transferring
  # its root, with no late store after the owner has taken the request.
  let local = requested.isLocalFast
  if local: requested.ioCancelPosted.store(true, moRelease)
  while expected != direct and cast[uint](expected) >= FutureStateInIo.uint:
    if not local and requested.ioCancelPosted.load(moAcquire): break
    node.prior = if expected == FutureStateInIo: nil else: cast[ptr IoCancellation](expected)
    if fut.atomicState.compareExchange(expected, cast[int](node), moAcquireRelease, moAcquire):
      # Shared callers may coalesce only after successful publication.
      # Never inspect the node again, even if a callback already ran.
      if not local: requested.ioCancelPosted.store(true, moRelease)
      when defined(cpsAttemptCounters): inc ioCancellationNodes
      return
  if local: requested.ioCancelPosted.store(false, moRelease)
  GC_unref(requested)
  freeCallbackStorage(node)

proc reserveCancellation[F: CpsFuture | CpsVoidFuture](fut, requested: F): bool =
  # The source arbitrates cancellation against handoff. Once a permit or a
  # value has been reserved, cancellation of its wrapper must also lose.
  if fut.cancelSource != nil:
    if fut.finished or not reserveCancellation(fut.cancelSource, requested):
      return false
  if fut.perfMode == fpLocalFast:
    if fut.localState == FutureStatePending:
      fut.localState = FutureStateCancelling
      return true
  else:
    var expected = FutureStatePending
    while true:
      if fut.atomicState.compareExchange(expected, FutureStateCancelling,
                                          moAcquireRelease, moAcquire):
        return true
      if cast[uint](expected) < FutureStateInIo.uint: break
      deferIoCancellation(fut, requested, expected)
      if cast[uint](expected) >= FutureStateInIo.uint: return false
      # An attempt which made no progress may already be pending again.
      if expected != FutureStatePending: break
  # A caller explicitly settled the wrapper during reservation. Never leave
  # a source that we successfully claimed in the intermediate state.
  if fut.cancelSource != nil:
    publishCancellation(fut.cancelSource)
  false

proc cancelHere[F: CpsFuture | CpsVoidFuture](fut: sink F) {.noinline.} =
  # A callback may release the last application reference to the source
  # or its timeout wrapper while publishing the cancellation chain.
  if reserveCancellation(fut, fut):
    publishCancellation(fut)

proc cancelOnOwner[F: CpsFuture | CpsVoidFuture](
    fut: F, acceptedCancellation = false) {.noinline.} =
  let target = cast[pointer](fut)
  var op = proc() {.closure.} =
    let local {.cursor.} = cast[F](target)
    cancelHere(local)
  if not fut.tryHopLocalOpToOwner(move(op), acceptedCancellation):
    raiseLocalAffinityViolation("cancel")

proc cancelAcceptedIoRequest[F: CpsFuture | CpsVoidFuture](fut: F) {.inline.} =
  # The source reserved this request before its I/O attempt completed.
  # Processing that reservation is not a new public cancellation request.
  if fut.perfMode == fpLocalFast and not fut.localAffinityOk():
    cancelOnOwner(fut, acceptedCancellation = true)
  else:
    cancelHere(fut)

proc cancel*[T](fut: CpsFuture[T]) =
  ## Cancel a pending operation and notify its waiters.
  if fut.perfMode == fpLocalFast and not fut.localAffinityOk():
    cancelOnOwner(fut)
  else:
    cancelHere(fut)

proc publishForwarded[T](dest: sink CpsFuture[T], source: CpsFuture[T]) =
  # Hold the last reference across inline callbacks, after checking affinity.
  if dest.tryClaimHandoff():
    publishHandoff(dest):
      if dest.cancelSource == source and forwardedSource notin source.flags and
          source.valueOwner == nil:
        dest.flags.incl(forwardedSource)
      elif source.valueOwner != nil:
        dest.valueOwner = source.valueOwner
      elif forwardedSource in source.flags:
        dest.valueOwner = source.cancelSource
      else:
        dest.valueOwner = source

proc completeFrom*[T](dest, source: CpsFuture[T]) =
  ## Forward an already finished future. The original failure or cancellation
  ## is preserved. Local results may share immutable storage until the
  ## last reader releases it. read() still gives the same independent value
  ## as on the original future. Both inputs must be valid on this thread.
  if not source.finished:
    raise newException(ValueError, "Cannot forward an unfinished future")
  if source.isCancelled:
    dest.cancel()
  elif source.hasError:
    dest.fail(source.getError())
  else:
    when supportsCopyMem(T):
      dest.complete(source.value)
    else:
      # An independent copy avoids retaining a thread-local owner through
      # a shared destination, or a reference borrowed from a remote worker.
      when compileOption("gc", "atomicArc"):
        let canRetain = not (dest.isSharedSafe and source.isLocalFast)
      else:
        let canRetain = dest.isLocalFast and source.isLocalFast
      let linked = dest.cancelSource == source and forwardedSource notin source.flags and
                   source.valueOwner == nil
      if (canRetain or linked) and (dest.isSharedSafe or dest.localAffinityOk()):
        dest.publishForwarded(source)
      else:
        # Materialize the independent value before entering the sink.
        dest.complete(source.read())

proc cancel*(fut: CpsVoidFuture) =
  ## Cancel a pending void operation and notify its waiters.
  if fut.perfMode == fpLocalFast and not fut.localAffinityOk():
    cancelOnOwner(fut)
  else:
    cancelHere(fut)

proc beginIoAttempt*[F: CpsFuture | CpsVoidFuture](fut: F): bool {.inline.} =
  ## Reserve a pending, nonblocking I/O retry before touching the buffer.
  ## On success call endIoAttempt before yielding or running user callbacks.
  ## Local cancellation is routed through this worker, so it cannot race.
  if fut.perfMode == fpLocalFast:
    return fut.tryClaimHandoff()
  var expected = FutureStatePending
  fut.atomicState.compareExchange(expected, FutureStateInIo, moAcquireRelease, moAcquire)

proc finishIoCancellations[F: CpsFuture | CpsVoidFuture](fut: F,
    previous: int, committed: bool) {.noinline.} =
  if previous == cast[int](fut):
    try:
      if not committed: fut.cancel()
    finally:
      GC_unref(fut)
    return
  # Only the owner can inspect this detached list. Honor the earliest
  # still effective request first, even if a callback runs synchronously.
  var head: ptr IoCancellation
  var node = cast[ptr IoCancellation](previous)
  while node != nil:
    let prior = node.prior
    node.prior = head
    head = node
    node = prior
  try:
    if not committed:
      var failure: ref CatchableError
      node = head
      while node != nil and not fut.finished:
        let requested {.cursor.} = cast[F](node.requested)
        # A foreign local wrapper queues the cancellation back to its own
        # worker. That worker can find the source inside a later attempt.
        # Release this attempt's hint before dispatching or entering it.
        if requested.isLocalFast:
          requested.ioCancelPosted.store(false, moRelease)
        try:
          requested.cancelAcceptedIoRequest()
        except CatchableError as err:
          # A rejected owner hop cannot consume another request.
          if failure == nil: failure = err
        node = node.prior
      if failure != nil: raise failure
  finally:
    while head != nil:
      let requested {.cursor.} = cast[F](head.requested)
      GC_unref(requested)
      node = head
      head = head.prior
      freeCallbackStorage(node)

proc endIoAttempt*[F: CpsFuture | CpsVoidFuture](fut: F, committed: bool) {.inline.} =
  ## Commit a successful transfer for completeHandoff. Otherwise restore a
  ## cancellable wait. A deferred cancellation can run inline on this path.
  if fut.perfMode == fpLocalFast:
    assert fut.localState == FutureStateCompleting
    if not committed: fut.localState = FutureStatePending
    return
  let next = if committed: FutureStateCompleting else: FutureStatePending
  let previous = fut.atomicState.exchange(next, moAcquireRelease)
  if unlikely(previous != FutureStateInIo):
    assert cast[uint](previous) > FutureStateInIo.uint and not isTerminalFutureState(previous)
    finishIoCancellations(fut, previous, committed)

# ============================================================
# Atomic counter for thread-safe waitAll / allTasks
# ============================================================

type
  AtomicCounter* = object
    value*: Atomic[int]
    failed*: Atomic[bool]

proc newAtomicCounter*(initial: int): ptr AtomicCounter =
  ## Create a new atomic counter.
  result = cast[ptr AtomicCounter](allocShared0(sizeof(AtomicCounter)))
  result.value.store(initial, moRelaxed)
  result.failed.store(false, moRelaxed)

proc freeAtomicCounter*(c: ptr AtomicCounter) =
  ## Release resources owned by atomic counter.
  deallocShared(c)

# ============================================================
# Typed environment helpers
# ============================================================

template setContinuation*(env: Continuation, nextFn: untyped) =
  ## Set the next step function on a continuation.
  env.fn = nextFn

# ============================================================
# Race / Select combinators
# ============================================================

type
  RaceFlag = ref object
    ## Atomic once-flag for race/raceCancel/select combinators.
    ## Uses Atomic[bool] with compareExchange for MT safety.
    value: Atomic[bool]

proc newRaceFlag(): RaceFlag =
  result = RaceFlag()
  result.value.store(false)

proc race*[T](futures: varargs[CpsFuture[T]]): CpsFuture[T] =
  ## Returns a future that completes with the value of the first
  ## input future to complete. If that future has an error, the
  ## error propagates. Non-winning futures are left running.
  let count = futures.len
  if count == 0:
    return failedFuture[T](newException(ValueError, "race called with no futures"))
  let resultFut = newCpsFuture[T]()
  # Check for already-completed futures first
  for i in 0 ..< count:
    let fut = futures[i]
    if fut.finished:
      if fut.hasError:
        fail(resultFut, fut.getError)
      else:
        complete(resultFut, fut.read)
      return resultFut
  let triggered = newRaceFlag()
  # Register callbacks via closure factory to avoid loop capture gotcha
  proc makeRaceCallback(fut: CpsFuture[T], resFut: CpsFuture[T],
                         flag: RaceFlag): proc() {.closure.} =
    result = proc() =
      var expected = false
      if flag.value.compareExchange(expected, true):
        if fut.hasError:
          fail(resFut, fut.getError)
        else:
          complete(resFut, fut.read)
  for i in 0 ..< count:
    let fut = futures[i]
    fut.addCallback(makeRaceCallback(fut, resultFut, triggered))
  result = resultFut

proc race*(futures: varargs[CpsVoidFuture]): CpsVoidFuture =
  ## Returns a void future that completes when the first input future
  ## completes. If that future has an error, the error propagates.
  let count = futures.len
  if count == 0:
    return failedVoidFuture(newException(ValueError, "race called with no futures"))
  let resultFut = newCpsVoidFuture()
  for i in 0 ..< count:
    let fut = futures[i]
    if fut.finished:
      if fut.hasError:
        fail(resultFut, fut.getError)
      else:
        complete(resultFut)
      return resultFut
  let triggered = newRaceFlag()
  proc makeRaceCallback(fut: CpsVoidFuture, resFut: CpsVoidFuture,
                         flag: RaceFlag): proc() {.closure.} =
    result = proc() =
      var expected = false
      if flag.value.compareExchange(expected, true):
        if fut.hasError:
          fail(resFut, fut.getError)
        else:
          complete(resFut)
  for i in 0 ..< count:
    let fut = futures[i]
    fut.addCallback(makeRaceCallback(fut, resultFut, triggered))
  result = resultFut

proc select*[T](futures: varargs[CpsFuture[T]]): CpsFuture[tuple[index: int, value: T]] =
  ## Returns a future that completes with (index, value) of the first
  ## input future to complete. The index indicates which future won.
  let count = futures.len
  if count == 0:
    return failedFuture[tuple[index: int, value: T]](newException(ValueError, "select called with no futures"))
  let resultFut = newCpsFuture[tuple[index: int, value: T]]()
  for i in 0 ..< count:
    let fut = futures[i]
    if fut.finished:
      if fut.hasError:
        fail(resultFut, fut.getError)
      else:
        complete(resultFut, (index: i, value: fut.read))
      return resultFut
  let triggered = newRaceFlag()
  proc makeSelectCallback(fut: CpsFuture[T],
                           resFut: CpsFuture[tuple[index: int, value: T]],
                           flag: RaceFlag, idx: int): proc() {.closure.} =
    result = proc() =
      var expected = false
      if flag.value.compareExchange(expected, true):
        if fut.hasError:
          fail(resFut, fut.getError)
        else:
          complete(resFut, (index: idx, value: fut.read))
  for i in 0 ..< count:
    let fut = futures[i]
    fut.addCallback(makeSelectCallback(fut, resultFut, triggered, i))
  result = resultFut

type CancelRace[F] = ref object
  claimed: Atomic[bool]
  inputs: seq[F]
  output: F

proc settleCancelRace[F](
    output: F, inputs: openArray[F], index: int) =
  let winner = inputs[index]
  if winner.hasError:
    fail(output, winner.getError)
  else:
    when F is CpsVoidFuture:
      complete(output)
    else:
      complete(output, winner.read)
  # A result callback can run synchronously. As before, publish before
  # cancelling other inputs, and cancel them in registration order.
  for i in 0 ..< inputs.len:
    if i != index:
      cancel(inputs[i])

proc cancelRaceCallback[F](
    group: CancelRace[F], index: int): proc() {.closure.} =
  result = proc() =
    var expected = false
    if group.claimed.compareExchange(expected, true):
      settleCancelRace(group.output, group.inputs, index)

proc startCancelRace[F](output: F, inputs: openArray[F]) =
  # Hold one immutable snapshot. Notifications can replace the caller's
  # input sequence even while we are cancelling an already-decided race.
  var snapshot = newSeq[F](inputs.len)
  for i in 0 ..< inputs.len:
    snapshot[i] = inputs[i]
  for i in 0 ..< snapshot.len:
    if snapshot[i].finished:
      settleCancelRace(output, snapshot, i)
      return

  # Capture only the shared owner and an index in each callback. Capturing
  # the sequence by value would copy every reference for every participant.
  let group = CancelRace[F](output: output, inputs: move(snapshot))
  group.claimed.store(false, moRelaxed)
  for i in 0 ..< group.inputs.len:
    group.inputs[i].addCallback(cancelRaceCallback(group, i))

proc raceCancel*[T](futures: varargs[CpsFuture[T]]): CpsFuture[T] =
  ## Like race, but cancels all non-winning futures after the winner
  ## is determined. Uses the existing cancel() which is a no-op on
  ## already-completed futures.
  if futures.len == 0:
    return failedFuture[T](newException(ValueError, "raceCancel called with no futures"))
  result = newCpsFuture[T]()
  startCancelRace(result, futures)

proc raceCancel*(futures: varargs[CpsVoidFuture]): CpsVoidFuture =
  ## Like race for void futures, but cancels all non-winning futures
  ## after the winner is determined.
  if futures.len == 0:
    return failedVoidFuture(newException(ValueError, "raceCancel called with no futures"))
  result = newCpsVoidFuture()
  startCancelRace(result, futures)

## CPS Multithreaded Runtime (Work-Stealing)
##
## Provides a Tokio-like multi-threaded runtime:
## - N worker threads: each owns an I/O selector and CPS task queues
## - Thread-affine I/O: readiness and continuations stay on their owning shard
## - Work-stealing: idle workers can still balance CPU continuations
## - Blocking thread pool: for spawnBlocking (separate from workers)

when not compileOption("gc", "atomicArc") and
     not compileOption("gc", "arc") and
     not compileOption("gc", "orc"):
  {.error: "newMultiThreadRuntime requires --mm:arc, --mm:orc, or --mm:atomicArc.".}

import std/[locks, atomics, sysatomics, os, cpuinfo]
import ../runtime
from ../runtime {.all.} as waitRuntime import
  initRunCpsTargets, rememberWorkerDispatcher, bindAdmittedCancellation,
  usesRuntimeQueue, usesWorkerQueue,
  beginSchedulerBorrow, endSchedulerBorrow, dispatcherBorrowActive,
  closeSchedulerBorrows, beginWakeBorrow, endWakeBorrow, closeWakeBorrows
import ../eventloop
from ../eventloop {.all.} as workerLoopParts import bindWorkerYield, bindWorkerStep, tickImpl
import ./threadpool
import ./scheduler
from ./scheduler {.all.} as workerParts import ownerHasLocalWork, serviceOwnerWait,
  queueOwnerCompletion, queueRegisteredCompletion, scheduleAcceptedPinned,
  shutdownWithRetirement
when defined(linux):
  import ../private/platform

export eventloop, threadpool, scheduler

when compileOption("gc", "orc"):
  {.pragma: cpsMtShardAcyclic, acyclic.}
else:
  {.pragma: cpsMtShardAcyclic.}

when defined(macosx):
  from std/posix import nil

  # An application can retire a full batch of tracker sockets in one
  # scheduler turn. Bound both descriptor retention and concurrent closes.
  const
    MaxRetiredSockets = 256
    MaxCloseWorkers = 8
  type SocketReleases = object
    job: RawPoolJobHeader
    fds: array[MaxRetiredSockets, cint]
    head, count, workers, closing, credits: int

type
  MtIoSetup* = proc(shardId: int) {.nimcall, gcsafe.}
    ## Initialize I/O resources owned by one MT scheduler worker.

  MtIoShardSet {.cpsMtShardAcyclic.} = ref object of RootObj
    runtime {.cursor.}: CpsRuntime
    blockingSubmissions: Atomic[int]  # pool acquisitions awaiting queue admission
    when defined(macosx):
      releases: SocketReleases
    # Each loop and its managed callbacks belong to its scheduler worker.
    # Other threads only need the raw address for atomic wake operations.
    loops: seq[pointer]

  MtIoStartState = object
    started: Atomic[int]
    failed: Atomic[bool]
    setup: MtIoSetup

  BlockingProc*[T] = proc(): T {.gcsafe.}
    ## Thread-pool work that returns a value without touching reactor state.
  BlockingVoidProc* = proc() {.gcsafe.}
    ## Thread-pool work that completes without returning a value.

  BlockingJob[T] = object
    header: RawPoolJobHeader
    runtime: pointer
    future: pointer
    ownerWorker: int
    body: OwnedClosureTask

  BlockingVoidJob = object
    header: RawPoolJobHeader
    runtime: pointer
    future: pointer
    ownerWorker: int
    body: OwnedClosureTask

  TransferredWorkerError {.cpsMtShardAcyclic.} = object of CatchableError

const MtIoDrainHandleThreshold = 16

var mtRuntimeLock: Lock
var mtRuntimeLockInit: Atomic[int]  ## 0=uninit, 1=initializing, 2=ready

proc ensureMtRuntimeLockReady() {.inline.} =
  if mtRuntimeLockInit.load(moAcquire) == 2:
    return
  var expected = 0
  if mtRuntimeLockInit.compareExchange(expected, 1, moAcquireRelease, moAcquire):
    initLock(mtRuntimeLock)
    mtRuntimeLockInit.store(2, moRelease)
  else:
    var spins = 0
    while mtRuntimeLockInit.load(moAcquire) != 2:
      inc spins
      if spins < 64:
        cpuRelax()
      else:
        sleep(0)  # yield CPU — init should complete quickly

template asScheduler(rt: CpsRuntime): Scheduler =
  cast[Scheduler](if rt == nil: nil else: cast[pointer](rt.schedulerPtr))

template withSchedulerBorrow(rt: CpsRuntime, body: untyped) =
  ## A same-runtime worker cannot outlive join. External and cross-runtime
  ## publishers acquire the per-runtime retirement gate before borrowing the
  ## type-erased scheduler pointer. No gate is taken on the owner hot path.
  if (isSchedulerWorker and currentEventLoopRuntimePtr == cast[pointer](rt)) or
      rt.dispatcherBorrowActive():
    body
  elif rt.beginSchedulerBorrow():
    try:
      body
    finally:
      rt.endSchedulerBorrow()

template blockingPoolPointer(rt: CpsRuntime): pointer =
  (if rt == nil: nil else: cast[pointer](rt.blockingPoolPtr))

template asEventLoop(rt: CpsRuntime): EventLoop =
  cast[EventLoop](if rt == nil: nil else: cast[pointer](rt.eventLoopPtr))

template asIoShardSet(rt: CpsRuntime): MtIoShardSet =
  cast[MtIoShardSet](if rt == nil: nil else: cast[pointer](rt.ioShardSetPtr))

proc ioShardSetup(ctx: pointer, workerId: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    let shards {.cursor.} = cast[MtIoShardSet](ctx)
    let loop = newEventLoop()
    loop.mtActive = true
    loop.ownerRuntime = shards.runtime
    loop.enableCrossThreadWake()
    GC_ref(loop)
    shards.loops[workerId] = cast[pointer](loop)
    bindCurrentEventLoop(shards.runtime, cast[pointer](loop), workerId)
    bindWorkerYield(shards.runtime)
    loop.bindWorkerStep(serviceOwnerWait)
    setLocalFutureDefault(true)
    isReactorThread = true

proc ioShardPoll(ctx: pointer, workerId: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    let shards {.cursor.} = cast[MtIoShardSet](ctx)
    let loop {.cursor.} = cast[EventLoop](shards.loops[workerId])
    discard loop.tickImpl(false, ownerHasLocalWork)

proc ioShardPollNow(ctx: pointer, workerId: int): bool {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    let shards {.cursor.} = cast[MtIoShardSet](ctx)
    let loop {.cursor.} = cast[EventLoop](shards.loops[workerId])
    if loop.hasUserIoWork():
      return loop.poll()
    false

proc ioShardShouldDrain(ctx: pointer, workerId: int): bool {.nimcall, gcsafe.} =
  ## Sparse selectors are cheaper to revisit through the normal blocking path;
  ## busy selectors benefit from draining locally before remote deque probes.
  {.cast(gcsafe).}:
    let shards {.cursor.} = cast[MtIoShardSet](ctx)
    let loop {.cursor.} = cast[EventLoop](shards.loops[workerId])
    loop.userIoHandleCount() >= MtIoDrainHandleThreshold

proc ioShardWake(ctx: pointer, workerId: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    let shards {.cursor.} = cast[MtIoShardSet](ctx)
    let loop {.cursor.} = cast[EventLoop](shards.loops[workerId])
    if loop != nil:
      loop.tryWakeSelector()

proc ioShardTeardown(ctx: pointer, workerId: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    let shards {.cursor.} = cast[MtIoShardSet](ctx)
    let loop {.cursor.} = cast[EventLoop](shards.loops[workerId])
    if loop != nil:
      # Destroy selector callbacks and the loop root on the worker whose ARC/
      # ORC allocator created them. Publishing nil first prevents late wakes
      # from observing a loop being dismantled.
      shards.loops[workerId] = nil
      loop.bindWorkerStep(nil)
      loop.disableCrossThreadWake()
      loop.ownerRuntime = nil
      bindWorkerYield(nil)
      clearCurrentEventLoop()
      GC_unref(loop)
    else:
      clearCurrentEventLoop()
    setLocalFutureDefault(false)
    isReactorThread = false

proc runMtIoSetup(ctx: pointer, workerId: int) {.nimcall, gcsafe.} =
  let state = cast[ptr MtIoStartState](ctx)
  try:
    state.setup(workerId)
  except CatchableError:
    state.failed.store(true, moRelease)
  finally:
    discard state.started.fetchAdd(1, moAcquireRelease)

proc setupBlockingWorker(ctx: pointer) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    setCurrentRuntimeBorrowed(cast[CpsRuntime](ctx))

proc acquireBlockingPool(rt: CpsRuntime): pointer =
  ## Serialize lazy pool creation and admission with shutdown. The submission
  ## count keeps the pool alive while a producer waits for queue space.
  ensureMtRuntimeLockReady()
  acquire(mtRuntimeLock)
  try:
    if not rt.mtActive:
      return nil
    result = blockingPoolPointer(rt)
    if result == nil:
      let rtPtr = cast[pointer](rt)
      let created = newThreadPool(rt.blockingThreadCount, setupBlockingWorker,
                                  rtPtr, rt.maxBlockingQueue)
      GC_ref(created)
      copyMem(addr rt.blockingPoolPtr, unsafeAddr created,
              sizeof(rt.blockingPoolPtr))
      result = cast[pointer](created)
    discard asIoShardSet(rt).blockingSubmissions.fetchAdd(1, moRelaxed)
  finally:
    release(mtRuntimeLock)

proc releaseBlockingPool(rt: CpsRuntime) {.inline.} =
  discard asIoShardSet(rt).blockingSubmissions.fetchSub(1, moRelease)

proc runtimeFromHandle(handle: RuntimeHandle): pointer {.inline.} =
  if handle.runtime != nil:
    return cast[pointer](handle.runtime)
  currentRuntimePointer()

proc captureWorkerError(e: ref CatchableError): ref CatchableError {.inline.}

proc cleanupBlockingJob[T](ctx: pointer,
                           workerId: int) {.nimcall, gcsafe.} =
  ## Retire the body and future root on their submitting scheduler worker.
  let job = cast[ptr BlockingJob[T]](ctx)
  releaseClosureTask(job.body, BlockingProc[T])
  {.cast(gcsafe).}:
    let fut {.cursor.} = cast[CpsFuture[T]](job.future)
    GC_unref(fut)
  deallocShared(job)

proc cleanupMainBlockingJob[T](ctx: pointer) {.nimcall, gcsafe.} =
  cleanupBlockingJob[T](ctx, MainReactorCallbackWorker)

proc cleanupBlockingVoidJob(ctx: pointer,
                            workerId: int) {.nimcall, gcsafe.} =
  ## Retire a void body and future root on their submitting scheduler worker.
  let job = cast[ptr BlockingVoidJob](ctx)
  releaseClosureTask(job.body, BlockingVoidProc)
  {.cast(gcsafe).}:
    let fut {.cursor.} = cast[CpsVoidFuture](job.future)
    GC_unref(fut)
  deallocShared(job)

proc cleanupMainBlockingVoidJob(ctx: pointer) {.nimcall, gcsafe.} =
  cleanupBlockingVoidJob(ctx, MainReactorCallbackWorker)

proc returnBlockingJob[T](job: ptr BlockingJob[T]) {.gcsafe.} =
  let rt {.cursor.} = cast[CpsRuntime](job.runtime)
  if job.ownerWorker >= 0:
    let sched {.cursor.} = asScheduler(rt)
    if sched != nil and sched.schedulePinnedCall(
        job.ownerWorker, cleanupBlockingJob[T], cast[pointer](job)):
      return
  else:
    let loop {.cursor.} = asEventLoop(rt)
    if loop != nil and loop.mtActive:
      loop.postRawToEventLoop(cleanupMainBlockingJob[T], cast[pointer](job))
      return
  when compileOption("gc", "atomicArc"):
    cleanupMainBlockingJob[T](cast[pointer](job))

proc returnBlockingVoidJob(job: ptr BlockingVoidJob) {.gcsafe.} =
  let rt {.cursor.} = cast[CpsRuntime](job.runtime)
  if job.ownerWorker >= 0:
    let sched {.cursor.} = asScheduler(rt)
    if sched != nil and sched.schedulePinnedCall(
        job.ownerWorker, cleanupBlockingVoidJob, cast[pointer](job)):
      return
  else:
    let loop {.cursor.} = asEventLoop(rt)
    if loop != nil and loop.mtActive:
      loop.postRawToEventLoop(cleanupMainBlockingVoidJob, cast[pointer](job))
      return
  when compileOption("gc", "atomicArc"):
    cleanupMainBlockingVoidJob(cast[pointer](job))

proc runBlockingJob[T](ctx: pointer) {.nimcall, gcsafe.} =
  let job = cast[ptr BlockingJob[T]](ctx)
  {.cast(gcsafe).}:
    let workerRt {.cursor.} = cast[CpsRuntime](job.runtime)
    let workerFut {.cursor.} = cast[CpsFuture[T]](job.future)
    setCurrentRuntimeBorrowed(workerRt)
  try:
    # Borrow the pair. Nim supplies any hidden result pointer *before* a
    # closure's environment, unlike a nimcall proc with an explicit env.
    # The originating worker still owns and releases the captured graph.
    let body = cast[ptr BlockingProc[T]](addr job.body)
    var val = body[]()
    {.cast(gcsafe).}:
      workerFut.completeTransferred(move(val))
  except CatchableError as e:
    {.cast(gcsafe).}:
      var copied = captureWorkerError(e)
      workerFut.failTransferred(move(copied))
  finally:
    returnBlockingJob(job)

proc runBlockingVoidJob(ctx: pointer) {.nimcall, gcsafe.} =
  let job = cast[ptr BlockingVoidJob](ctx)
  {.cast(gcsafe).}:
    let workerRt {.cursor.} = cast[CpsRuntime](job.runtime)
    let workerFut {.cursor.} = cast[CpsVoidFuture](job.future)
    setCurrentRuntimeBorrowed(workerRt)
  try:
    let body = cast[ptr BlockingVoidProc](addr job.body)
    body[]()
    {.cast(gcsafe).}:
      workerFut.complete()
  except CatchableError as e:
    {.cast(gcsafe).}:
      var copied = captureWorkerError(e)
      workerFut.failTransferred(move(copied))
  finally:
    returnBlockingVoidJob(job)

proc takeSchedulerTask[T](cb: var T): SchedulerTask {.inline.} =
  ## Transfer a compatible Nim closure pair without creating an RC edge.
  static: assert sizeof(T) == sizeof(SchedulerTask)
  copyMem(addr result, addr cb, sizeof(result))
  wasMoved(cb)

proc closureWorker[T](cb: var T, workerCount: int): int {.inline.} =
  ## Closures sharing an environment must be released on one ORC owner.
  ## Hashing the environment also distributes unrelated callbacks uniformly.
  var words: array[2, pointer]
  static: assert sizeof(T) == sizeof(words)
  copyMem(addr words, addr cb, sizeof(words))
  if words[1] == nil or workerCount <= 1:
    return 0
  int((cast[uint](words[1]) shr 4) mod uint(workerCount))

proc makeWakeDispatcher(rt: CpsRuntime): proc() {.closure, gcsafe.} =
  let rtPtr = cast[pointer](rt)
  result = proc() {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      let rt {.cursor.} = cast[CpsRuntime](rtPtr)
      # The primary loop is retired after worker join. A foreign completion
      # must finish reading and waking it before shutdown can release it.
      if rt.beginWakeBorrow():
        try:
          let loop {.cursor.} = asEventLoop(rt)
          if loop != nil:
            loop.tryWakeSelector()
        finally:
          rt.endWakeBorrow()

proc makeIoShardWakeDispatcher(rt: CpsRuntime):
    proc(workerId: int) {.closure, gcsafe.} =
  let rtPtr = cast[pointer](rt)
  result = proc(workerId: int) {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      let rt {.cursor.} = cast[CpsRuntime](rtPtr)
      template wakeShard() =
        let shards {.cursor.} = asIoShardSet(rt)
        if shards != nil and workerId >= 0 and workerId < shards.loops.len:
          let loop {.cursor.} = cast[EventLoop](shards.loops[workerId])
          if loop != nil:
            loop.tryWakeSelector()
      # A worker owns its own loop until it exits and needs no shared gate.
      # Cross-worker and foreign wakes can overlap that owner's teardown.
      if isSchedulerWorker and currentEventLoopRuntimePtr == rtPtr and
          currentWorkerId == workerId:
        wakeShard()
      elif rt.beginWakeBorrow():
        try:
          wakeShard()
        finally:
          rt.endWakeBorrow()

proc makeCallbackDispatcher(rt: CpsRuntime): proc(cb: sink proc() {.closure.}) {.closure, gcsafe.} =
  let rtPtr = cast[pointer](rt)
  result = proc(cb: sink proc() {.closure.}) {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      let rt {.cursor.} = cast[CpsRuntime](rtPtr)
      withSchedulerBorrow(rt):
        let sched {.cursor.} = asScheduler(rt)
        if sched != nil:
          let workerId =
            if isSchedulerWorker and currentEventLoopRuntimePtr == rtPtr:
              currentWorkerId
            else:
              closureWorker(cb, rt.ioShardCount)
          discard sched.schedulePinned(workerId, takeSchedulerTask(cb))

proc makeContinuationDispatcher(rt: CpsRuntime):
    proc(c: sink Continuation) {.closure, gcsafe.} =
  let rtPtr = cast[pointer](rt)
  result = proc(c: sink Continuation) {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      let rt {.cursor.} = cast[CpsRuntime](rtPtr)
      withSchedulerBorrow(rt):
        let sched {.cursor.} = asScheduler(rt)
        if sched == nil or c == nil:
          return
        sched.scheduleContinuation(move(c))

proc makePinnedCallbackDispatcher(rt: CpsRuntime): proc(workerId: int, cb: sink proc() {.closure.}): bool {.closure, gcsafe.} =
  let rtPtr = cast[pointer](rt)
  result = proc(workerId: int, cb: sink proc() {.closure.}): bool {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      let rt {.cursor.} = cast[CpsRuntime](rtPtr)
      if workerId == MainReactorCallbackWorker:
        withSchedulerBorrow(rt):
          let loop {.cursor.} = asEventLoop(rt)
          if loop == nil or not loop.mtActive:
            return false
          loop.postOwnedToEventLoop(takeClosureTask(cb))
          return true
        return false
      withSchedulerBorrow(rt):
        let sched {.cursor.} = asScheduler(rt)
        if sched == nil:
          return false
        return sched.schedulePinned(workerId, takeSchedulerTask(cb))

proc makeAdmittedCancellationDispatcher(rt: CpsRuntime): proc(workerId: int, cb: sink proc() {.closure.}): bool {.closure, gcsafe.} =
  let rtPtr = cast[pointer](rt)
  result = proc(workerId: int, cb: sink proc() {.closure.}): bool {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      let rt {.cursor.} = cast[CpsRuntime](rtPtr)
      withSchedulerBorrow(rt):
        let sched {.cursor.} = asScheduler(rt)
        if sched == nil: return false
        return sched.scheduleAcceptedPinned(workerId, takeSchedulerTask(cb))

proc makeClosureReleaseDispatcher(rt: CpsRuntime):
    proc(workerId: int, task: OwnedClosureTask): bool {.closure, gcsafe.} =
  let rtPtr = cast[pointer](rt)
  result = proc(workerId: int, task: OwnedClosureTask): bool {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      let rt {.cursor.} = cast[CpsRuntime](rtPtr)
      withSchedulerBorrow(rt):
        let sched {.cursor.} = asScheduler(rt)
        if sched == nil:
          return false
        return sched.scheduleClosureRelease(workerId, task)

proc makeOwnedClosureDispatcher(rt: CpsRuntime):
    proc(workerId: int, task: OwnedClosureTask): bool {.closure, gcsafe.} =
  let rtPtr = cast[pointer](rt)
  result = proc(workerId: int, task: OwnedClosureTask): bool {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      let rt {.cursor.} = cast[CpsRuntime](rtPtr)
      if workerId == MainReactorCallbackWorker:
        withSchedulerBorrow(rt):
          let loop {.cursor.} = asEventLoop(rt)
          if loop == nil or not loop.mtActive:
            return false
          loop.postOwnedToEventLoop(task)
          return true
        return false
      withSchedulerBorrow(rt):
        if rt.queueRegisteredCompletion(workerId, task): return true
        let sched {.cursor.} = asScheduler(rt)
        if sched == nil:
          return false
        return sched.scheduleOwnedClosure(workerId, task)

proc makeYieldDispatcher(rt: CpsRuntime): proc(cb: sink proc() {.closure, gcsafe.}) {.closure, gcsafe.} =
  let rtPtr = cast[pointer](rt)
  result = proc(cb: sink proc() {.closure, gcsafe.}) {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      let rt {.cursor.} = cast[CpsRuntime](rtPtr)
      withSchedulerBorrow(rt):
        let sched {.cursor.} = asScheduler(rt)
        if sched != nil:
          # Yielding is an owner-local scheduling point. Keep the completion on
          # the calling reactor shard instead of hashing its fresh closure onto
          # an unrelated worker and hopping the local future back afterwards.
          let workerId =
            if isSchedulerWorker and currentEventLoopRuntimePtr == rtPtr:
              currentWorkerId
            else:
              closureWorker(cb, rt.ioShardCount)
          if sched.schedulePinned(workerId, move(cb)): return
      # An unqueued yield has no other producer of its completion.
      raise newException(CancellationError, "worker stopped accepting yields")

proc createMtRuntime(config: RuntimeConfig): CpsRuntime {.nimcall.} =
  ## Factory used by runtime.newMultiThreadRuntime().
  ensureMtRuntimeLockReady()
  acquire(mtRuntimeLock)
  try:
    let rt = newCurrentThreadRuntime()
    rt.flavor = rfMultiThread
    rt.mtActive = true
    rt.blockingThreadCount = config.numBlockingThreads
    rt.maxBlockingQueue = config.maxBlockingQueue

    let loop = newEventLoop()
    loop.mtActive = true
    loop.ownerRuntime = rt
    loop.enableCrossThreadWake()
    GC_ref(loop)
    copyMem(addr rt.eventLoopPtr, unsafeAddr loop, sizeof(rt.eventLoopPtr))

    let detectedProcessors =
      when defined(linux):
        let allowed = platform.allowedCpuIds()
        if allowed.len > 0: allowed.len else: countProcessors()
      else:
        countProcessors()
    let workerCount = max(1,
      if config.numWorkers <= 0: detectedProcessors else: config.numWorkers)
    let shards = MtIoShardSet(runtime: rt,
                              loops: newSeq[pointer](workerCount))
    GC_ref(shards)
    copyMem(addr rt.ioShardSetPtr, unsafeAddr shards,
            sizeof(rt.ioShardSetPtr))
    rt.ioShardCount = workerCount
    rt.initRunCpsTargets()

    # Publish every runtime hook before workers start. workerMain binds the
    # runtime immediately, so installing these after newScheduler returned
    # allowed workers to read the CpsRuntime while this thread was mutating it.
    rt.continuationDispatcher = makeContinuationDispatcher(rt)
    rt.callbackDispatcher = makeCallbackDispatcher(rt)
    rt.pinnedCallbackDispatcher = makePinnedCallbackDispatcher(rt)
    rt.bindAdmittedCancellation(makeAdmittedCancellationDispatcher(rt))
    rememberWorkerDispatcher(rt, queueOwnerCompletion)
    rt.closureReleaseDispatcher = makeClosureReleaseDispatcher(rt)
    rt.ownedClosureDispatcher = makeOwnedClosureDispatcher(rt)
    rt.yieldDispatcher = makeYieldDispatcher(rt)
    rt.wakeReactor = makeWakeDispatcher(rt)
    rt.wakeIoShard = makeIoShardWakeDispatcher(rt)

    var sched: Scheduler
    try:
      sched = newScheduler(rt, workerCount, config.maxSchedulerQueue,
        pinWorkers = config.pinWorkers,
        reactorCtx = cast[pointer](shards),
        reactorSetup = ioShardSetup,
        reactorPoll = ioShardPoll,
        reactorPollNow = ioShardPollNow,
        reactorShouldDrain = ioShardShouldDrain,
        reactorWake = ioShardWake,
        reactorTeardown = ioShardTeardown,
        waitForSetup = true)
    except CatchableError:
      # No worker can still access these resources after failed launch.
      zeroMem(addr rt.ioShardSetPtr, sizeof(rt.ioShardSetPtr))
      GC_unref(shards)
      loop.disableCrossThreadWake()
      loop.ownerRuntime = nil
      zeroMem(addr rt.eventLoopPtr, sizeof(rt.eventLoopPtr))
      GC_unref(loop)
      raise
    GC_ref(sched)
    copyMem(addr rt.schedulerPtr, unsafeAddr sched, sizeof(rt.schedulerPtr))

    result = rt
  finally:
    release(mtRuntimeLock)

proc captureWorkerError(e: ref CatchableError): ref CatchableError {.inline.} =
  ## Reconstruct an exception as a value-safe copy for cross-thread transfer.
  let msg = $e.name & ": " & e.msg
  result = newException(TransferredWorkerError, msg)

proc initMtRuntime*(numWorkers: int = 0,
                    numBlockingThreads: int = 0,
                    maxSchedulerQueue: int = 65536,
                    maxBlockingQueue: int = 65536,
                    pinWorkers: bool = false): EventLoop =
  ## Create an MT runtime and install it as main/current. Workers inherit
  ## the caller's CPU mask unless Linux CPU pinning is requested.
  let rt = newMultiThreadRuntime(
    numWorkers = numWorkers,
    pinWorkers = pinWorkers,
    numBlockingThreads = numBlockingThreads,
    maxSchedulerQueue = maxSchedulerQueue,
    maxBlockingQueue = maxBlockingQueue
  )
  setMainRuntime(rt)
  setCurrentRuntime(rt)
  isReactorThread = true
  result = asEventLoop(rt)

proc ioShardCount*(rt: CpsRuntime): int {.inline.} =
  ## Return the number of worker-owned I/O reactor shards.
  if rt == nil: 0 else: rt.ioShardCount

proc ioShardLoop*(rt: CpsRuntime, shardId: int): EventLoop =
  ## Return the calling worker's I/O loop for diagnostics and tests.
  if not isSchedulerWorker or
      currentEventLoopRuntimePtr != cast[pointer](rt) or
      currentWorkerId != shardId:
    raise newException(ValueError,
      "I/O shard loops are only borrowable from their owning worker")
  # The runtime retains the set through worker join. Never change its
  # main-thread reference count on a scheduler worker.
  let shards {.cursor.} = asIoShardSet(rt)
  if shards == nil or shardId < 0 or shardId >= shards.loops.len:
    raise newException(IndexDefect, "I/O shard index out of bounds")
  cast[EventLoop](shards.loops[shardId])

proc startMtIoShards*(rt: CpsRuntime, setup: MtIoSetup,
                      numShards: int = 0) =
  ## Run ``setup`` on the requested scheduler workers and wait for initialization.
  ## Non-positive ``numShards`` initializes every worker-owned reactor.
  ## Each callback executes on the worker that owns the corresponding selector,
  ## so listeners, sockets, timers, and their continuations remain thread-local.
  if rt == nil or rt.flavor != rfMultiThread:
    raise newException(ValueError, "active MT runtime required")
  if setup == nil:
    raise newException(ValueError, "I/O shard setup callback required")
  ensureMtRuntimeLockReady()
  acquire(mtRuntimeLock)
  var borrowed = false
  try:
    if not rt.mtActive:
      raise newException(ValueError, "active MT runtime required")
    borrowed = rt.beginSchedulerBorrow()
  finally:
    release(mtRuntimeLock)
  if not borrowed:
    raise newException(ValueError, "MT runtime has no I/O shards")

  var setupCount: int
  var state: ptr MtIoStartState
  try:
    # The admission borrow above owns the lifetime through the last post.
    let sched {.cursor.} = asScheduler(rt)
    if sched == nil or rt.ioShardCount <= 0:
      raise newException(ValueError, "MT runtime has no I/O shards")

    setupCount =
      if numShards > 0: min(rt.ioShardCount, numShards)
      else: rt.ioShardCount

    state = cast[ptr MtIoStartState](allocShared0(sizeof(MtIoStartState)))
    state.started.store(0, moRelaxed)
    state.failed.store(false, moRelaxed)
    state.setup = setup

    for shardId in 0 ..< setupCount:
      if not sched.schedulePinnedCall(shardId, runMtIoSetup,
                                      cast[pointer](state)):
        state.failed.store(true, moRelease)
        discard state.started.fetchAdd(1, moAcquireRelease)
  finally:
    # The scheduler remains borrowed only through queue admission. Submitted
    # setup callbacks can finish while the caller waits below.
    rt.endSchedulerBorrow()

  while state.started.load(moAcquire) != setupCount:
    sleep(0)
  let failed = state.failed.load(moAcquire)
  deallocShared(state)
  if failed:
    raise newException(CatchableError, "one or more MT I/O shards failed to initialize")

proc startMtIoShards*(handle: RuntimeHandle, setup: MtIoSetup,
                      numShards: int = 0) {.inline.} =
  ## Initialize worker-owned I/O shards through a runtime handle.
  startMtIoShards(handle.runtime, setup, numShards)

proc startMtNetworkShards*(rt: CpsRuntime, setup: MtIoSetup,
                           numShards: int = 0) =
  ## Initialize network reactors without exceeding ingress queue parallelism.
  ## Additional scheduler workers remain available for CPU and blocking work.
  let networkShards =
    if numShards > 0:
      numShards
    else:
      when defined(linux):
        let rxQueues = platform.networkRxQueueCount()
        if rxQueues > 0: rxQueues
        elif rt != nil: rt.ioShardCount
        else: 0
      else:
        if rt != nil: rt.ioShardCount else: 0
  startMtIoShards(rt, setup, networkShards)

proc startMtNetworkShards*(handle: RuntimeHandle, setup: MtIoSetup,
                           numShards: int = 0) {.inline.} =
  ## Initialize receive-queue-aware network reactors through a runtime handle.
  startMtNetworkShards(handle.runtime, setup, numShards)

when defined(macosx):
  proc drainSocketReleases(ctx: pointer) {.nimcall, gcsafe, raises: [].} =
    # The job is embedded in the runtime's pinned shard set, which outlives
    # every worker. Never hold the admission lock across a kernel close.
    let q = cast[ptr SocketReleases](ctx)
    acquire(mtRuntimeLock)
    while q.count > 0:
      let fd = q.fds[q.head]
      q.head = (q.head + 1) mod MaxRetiredSockets
      dec q.count
      inc q.closing
      release(mtRuntimeLock)
      discard posix.close(fd)
      acquire(mtRuntimeLock)
      dec q.closing
    dec q.workers
    release(mtRuntimeLock)

  proc socketReleaseLimit(rt: CpsRuntime): int {.inline.} =
    if rt.maxBlockingQueue > 0: min(MaxRetiredSockets, rt.maxBlockingQueue)
    else: MaxRetiredSockets

  proc socketReleaseLoad*(loop: EventLoop): tuple[pending, credits, capacity: int] =
    ## Count outstanding deferred descriptors, including those in close(2),
    ## and the credits held by cooperating producers across all I/O shards.
    ## Capacity is the pending queue limit. Returns zeros off the owner
    ## thread, outside an MT runtime, or after shutdown.
    if loop == nil or not loop.isCurrentThreadOwner(): return
    let rt {.cursor.} = loop.ownerRuntime
    if rt == nil or rt.flavor != rfMultiThread: return
    acquire(mtRuntimeLock)
    defer: release(mtRuntimeLock)
    if rt.mtActive:
      let q = addr asIoShardSet(rt).releases
      result = (q.count + q.closing, q.credits, rt.socketReleaseLimit())

  proc tryAcquireSocketCredit*(loop: EventLoop, maxOutstanding,
                               maxPending: Positive): bool =
    ## Pace short-lived sockets before opening a descriptor on macOS.
    ## A credit covers one live socket. Return it on the owning loop after
    ## retiring the descriptor or after a failed open. Pending closes stay
    ## charged until close(2) returns. Both limits are shared across shards.
    ## Other users can still submit closes without acquiring a credit.
    if loop == nil or not loop.isCurrentThreadOwner(): return false
    let rt {.cursor.} = loop.ownerRuntime
    if rt == nil or rt.flavor != rfMultiThread: return false
    acquire(mtRuntimeLock)
    defer: release(mtRuntimeLock)
    if not rt.mtActive: return false
    let q = addr asIoShardSet(rt).releases
    let pending = q.count + q.closing
    let limit = min(int(maxOutstanding), rt.socketReleaseLimit())
    if pending >= maxPending or pending + q.credits >= limit: return false
    inc q.credits
    result = true

  proc releaseSocketCredit*(loop: EventLoop) =
    ## Balance a successful tryAcquireSocketCredit on this runtime.
    ## A late release during shutdown cannot admit more work.
    doAssert loop != nil and loop.isCurrentThreadOwner()
    let rt {.cursor.} = loop.ownerRuntime
    if rt == nil or rt.flavor != rfMultiThread: return
    acquire(mtRuntimeLock)
    defer: release(mtRuntimeLock)
    if not rt.mtActive: return
    let q = addr asIoShardSet(rt).releases
    doAssert q.credits > 0, "unbalanced socket credit release"
    dec q.credits

  proc tryDeferSocketRelease*(loop: EventLoop, fd: cint): bool =
    ## Transfer an already unregistered socket to the owning macOS runtime.
    ## The caller must close it on false. Only use this for ephemeral ports
    ## that need no synchronous rebind. Shutdown joins all accepted closes.
    if fd < 0 or loop == nil or not loop.isCurrentThreadOwner(): return false
    let rt {.cursor.} = loop.ownerRuntime
    if rt == nil or rt.flavor != rfMultiThread: return false
    let poolPtr = acquireBlockingPool(rt)
    if poolPtr == nil: return false
    defer: releaseBlockingPool(rt)
    let pool {.cursor.} = cast[ThreadPool](poolPtr)
    let q = addr asIoShardSet(rt).releases
    let budget = min(MaxCloseWorkers, max(1, pool.len - 1))
    acquire(mtRuntimeLock)
    defer: release(mtRuntimeLock)
    if q.count >= rt.socketReleaseLimit(): return false
    if q.workers < budget:
      if q.workers == 0: q.job.run = drainSocketReleases
      if pool.trySubmitRawJob(addr q.job): inc q.workers
    if q.workers == 0: return false
    q.fds[(q.head + q.count) mod MaxRetiredSockets] = fd
    inc q.count
    result = true

proc spawnBlockingOn*[T](handle: RuntimeHandle,
                         bodyArg: sink BlockingProc[T]): CpsFuture[T] =
  ## Offload blocking work to a runtime's blocking pool.
  let rt {.cursor.} = cast[CpsRuntime](runtimeFromHandle(handle))
  if rt == nil or rt.flavor != rfMultiThread:
    raise newException(ValueError, "MT runtime not initialized for this handle")
  if isSchedulerWorker and currentEventLoopRuntimePtr != cast[pointer](rt):
    raise newException(ValueError, "blocking work must return to its owning runtime")
  let poolPtr = acquireBlockingPool(rt)
  if poolPtr == nil:
    raise newException(ValueError, "MT runtime is shutting down")
  defer: releaseBlockingPool(rt)
  let pool {.cursor.} = cast[ThreadPool](poolPtr)

  var fut = newCpsFuture[T]()
  fut.bindFutureRuntime(toHandle(rt))
  fut.ensureShared()
  GC_ref(fut)
  let job = cast[ptr BlockingJob[T]](allocShared0(sizeof(BlockingJob[T])))
  job.header.run = runBlockingJob[T]
  job.runtime = cast[pointer](rt)
  job.future = cast[pointer](fut)
  job.ownerWorker = if isSchedulerWorker: currentWorkerId else: -1
  job.body = takeClosureTask(bodyArg)
  if not pool.submitRawJob(cast[pointer](job)):
    fut.fail(newException(CatchableError, "blocking pool is shutting down"))
    if job.ownerWorker >= 0:
      cleanupBlockingJob[T](cast[pointer](job), job.ownerWorker)
    else:
      cleanupMainBlockingJob[T](cast[pointer](job))
  # The job holds a separate root until owner-side cleanup.
  result = move(fut)

proc spawnBlockingOn*(handle: RuntimeHandle,
                      bodyArg: sink BlockingVoidProc): CpsVoidFuture =
  ## Offload blocking void work to a runtime's blocking pool.
  let rt {.cursor.} = cast[CpsRuntime](runtimeFromHandle(handle))
  if rt == nil or rt.flavor != rfMultiThread:
    raise newException(ValueError, "MT runtime not initialized for this handle")
  if isSchedulerWorker and currentEventLoopRuntimePtr != cast[pointer](rt):
    raise newException(ValueError, "blocking work must return to its owning runtime")
  let poolPtr = acquireBlockingPool(rt)
  if poolPtr == nil:
    raise newException(ValueError, "MT runtime is shutting down")
  defer: releaseBlockingPool(rt)
  let pool {.cursor.} = cast[ThreadPool](poolPtr)

  var fut = newCpsVoidFuture()
  fut.bindFutureRuntime(toHandle(rt))
  fut.ensureShared()
  GC_ref(fut)
  let job = cast[ptr BlockingVoidJob](allocShared0(sizeof(BlockingVoidJob)))
  job.header.run = runBlockingVoidJob
  job.runtime = cast[pointer](rt)
  job.future = cast[pointer](fut)
  job.ownerWorker = if isSchedulerWorker: currentWorkerId else: -1
  job.body = takeClosureTask(bodyArg)
  if not pool.submitRawJob(cast[pointer](job)):
    fut.fail(newException(CatchableError, "blocking pool is shutting down"))
    if job.ownerWorker >= 0:
      cleanupBlockingVoidJob(cast[pointer](job), job.ownerWorker)
    else:
      cleanupMainBlockingVoidJob(cast[pointer](job))
  result = move(fut)

proc spawnBlocking*[T](body: sink BlockingProc[T]): CpsFuture[T] =
  ## Schedule blocking for asynchronous execution.
  spawnBlockingOn(currentRuntime(), move(body))

proc spawnBlocking*(body: sink BlockingVoidProc): CpsVoidFuture =
  ## Schedule blocking for asynchronous execution.
  spawnBlockingOn(currentRuntime(), move(body))

proc retireSchedulerBorrowers(ctx: pointer) {.nimcall, gcsafe.} =
  ## Close external dispatch while the workers can still deliver callbacks
  ## from publishers admitted before the first all-idle observation.
  cast[CpsRuntime](ctx).closeSchedulerBorrows()

proc shutdownMtRuntime*(rt: CpsRuntime) =
  ## Shut down one MT runtime instance.
  if rt == nil or rt.flavor != rfMultiThread:
    return

  ensureMtRuntimeLockReady()
  acquire(mtRuntimeLock)
  try:
    if not rt.mtActive:
      return
    rt.mtActive = false
  finally:
    release(mtRuntimeLock)

  # Never join workers under mtRuntimeLock. A callback already running on
  # one of those workers can still try to submit its first blocking job.
  block:
    # Keep typed roots alive while their type-erased runtime slots are cleared.
    # Event-loop unregister releases callbacks that can recursively drop their
    # owner, so shutdown deliberately pays one RC pair outside the hot path.
    let shards = asIoShardSet(rt)
    let sched = asScheduler(rt)
    let pool {.cursor.} = cast[ThreadPool](blockingPoolPointer(rt))

    # Blocking jobs may complete futures by dispatching callbacks to scheduler
    # workers, and the pool may have been lazily allocated by one of those
    # workers. Drain and release it before joining the scheduler threads.
    if pool != nil:
      while shards.blockingSubmissions.load(moAcquire) != 0:
        sleep(0)
      pool.shutdown()
      zeroMem(addr rt.blockingPoolPtr, sizeof(rt.blockingPoolPtr))
      GC_unref(pool)

    let loop = asEventLoop(rt)
    if loop != nil and loop.isCurrentThreadOwner():
      # Pool workers return their manual future roots through this queue.
      # Joining the pool first guarantees that every cleanup is now visible.
      loop.drainCrossThreadQueue()

    # Selector wake calls have a shorter lifetime than scheduler publication.
    # Close them immediately before scheduler shutdown can retire a worker's
    # owner-local loop. The shutdown wake below releases every blocked worker.
    rt.closeWakeBorrows()

    if sched != nil:
      shutdownWithRetirement(sched, cast[pointer](rt), retireSchedulerBorrowers)
      zeroMem(addr rt.schedulerPtr, sizeof(rt.schedulerPtr))
      GC_unref(sched)

    # Scheduler retirement closed external publication and waited for every
    # borrower. A main-reactor callback admitted during worker join may have
    # arrived after the first drain. Run it on its owner before loop teardown.
    # drainCrossThreadQueue also consumes finite posts made by these callbacks.
    if loop != nil and loop.isCurrentThreadOwner():
      loop.drainCrossThreadQueue()

    if shards != nil:
      # ioShardTeardown released every managed loop on its owning worker.
      zeroMem(addr rt.ioShardSetPtr, sizeof(rt.ioShardSetPtr))
      rt.ioShardCount = 0
      GC_unref(shards)

    if loop != nil:
      loop.disableCrossThreadWake()
      loop.ownerRuntime = nil
      zeroMem(addr rt.eventLoopPtr, sizeof(rt.eventLoopPtr))
      GC_unref(loop)

    rt.continuationDispatcher = nil
    # A submitter holding the runtime may reach either native field after
    # the last worker has retired. The closed admission gate rejects the
    # call. Clearing the closure first would race its load on that thread.
    # Custom dispatchers are detached after their producers have stopped.
    if not rt.usesRuntimeQueue(): rt.callbackDispatcher = nil
    if not rt.usesWorkerQueue(): rt.pinnedCallbackDispatcher = nil
    rt.bindAdmittedCancellation(nil)
    rt.closureReleaseDispatcher = nil
    rt.ownedClosureDispatcher = nil
    rt.yieldDispatcher = nil
    # Wake closures capture only the raw runtime address. Keep their fields
    # stable for overlapping publishers; the closed wake gate makes every
    # later invocation a no-op until the runtime object itself is released.

    if cast[CpsRuntime](currentRuntimePointer()) == rt:
      let replacement = newCurrentThreadRuntime()
      setMainRuntime(replacement)
      setCurrentRuntime(replacement)
      isReactorThread = false

proc shutdownMtRuntime*(loop: EventLoop) =
  ## Compatibility wrapper for existing call sites.
  let curRt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
  if curRt != nil and asEventLoop(curRt) == loop:
    shutdownMtRuntime(curRt)
    return

  let mainHandle = mainRuntime()
  let mainRt {.cursor.} = mainHandle.runtime
  if mainRt != nil and asEventLoop(mainRt) == loop:
    shutdownMtRuntime(mainRt)

registerMtRuntimeFactory(createMtRuntime)

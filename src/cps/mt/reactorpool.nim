## Sharded reactor pool.
##
## Each thread owns its runtime, selector, callbacks, and connections. This
## keeps the normal I/O path thread-local while allowing a process to scale
## across cores. A minimal wake descriptor is used only to stop each shard;
## the data path never touches the MT callback queue.
##
## Reactor pools support regular ARC and ORC because managed values never
## cross reactor threads. The memory manager is still selected for the whole
## executable; do not combine a non-atomic reactor-pool build with the shared
## work-stealing MT runtime.
##
## Futures constructed on a shard default to local-fast state. Applications
## must keep futures and GC-managed shard state on their owning reactor thread;
## use the work-stealing MT runtime when tasks need to cross threads.

import std/[atomics, cpuinfo]
import ../private/atomic_parker
import ../private/worker_caches
import ../runtime
import ../eventloop
import ../private/platform

type
  ReactorSetup* = proc(shardId: int) {.nimcall, gcsafe.}
    ## Setup must construct shard-owned state and must not capture GC-managed
    ## values. This permits isolated reactor pools to use ARC safely.

  ReactorPoolState = object
    stopping: Atomic[bool]
    started: Atomic[int]
    startup: AtomicParker
    failed: Atomic[bool]
    wakeFds: ptr UncheckedArray[SocketHandle]

  ReactorThreadArg = object
    shardId: int
    cpuId: int
    state: ptr ReactorPoolState
    setup: ReactorSetup

  ReactorPool* = ref object
    state: ptr ReactorPoolState
    threads: seq[Thread[ReactorThreadArg]]
    joined: bool

## Shut down reactorpool and release its runtime resources.
proc shutdown*(pool: ReactorPool)

proc runReactor(arg: ReactorThreadArg) {.gcsafe.} =
  isReactorThread = true
  when defined(linux):
    if arg.cpuId >= 0:
      discard platform.pinCurrentThreadToCpu(arg.cpuId)
  # Both the thread binding and loop.ownerRuntime borrow this reference.
  # Keep the owning variable in scope through setup, every tick and teardown.
  var runtimeOwner: CpsRuntime
  var loop: EventLoop
  var running = true
  var wakeRead, wakeWrite: SocketHandle = SocketHandle(-1)
  var initialized = false
  try:
    try:
      (wakeRead, wakeWrite) = platform.createWakePipe()
      {.cast(gcsafe).}:
        runtimeOwner = newCurrentThreadRuntime()
        setCurrentRuntime(runtimeOwner)
        setLocalFutureDefault(true)
        loop = getEventLoop()
        loop.registerOwnedRead(wakeRead, proc() =
          platform.wakePipeDrain(wakeRead)
          running = false
        )
      arg.setup(arg.shardId)
      arg.state.wakeFds[arg.shardId] = wakeWrite
      initialized = true
    except CatchableError:
      arg.state.failed.store(true, moRelease)
    finally:
      # Report every startup result, including failure to open the pipe,
      # so the parent never waits for a shard that has already exited.
      discard arg.state.started.fetchAdd(1, moAcquireRelease)
      arg.state.startup.notifyOne()
    while initialized and running:
      {.cast(gcsafe).}:
        loop.tick()
  finally:
    {.cast(gcsafe).}:
      if loop != nil: loop.unregister(wakeRead)
    if wakeRead != SocketHandle(-1): platform.closePipeFd(wakeRead)
    if wakeWrite != SocketHandle(-1): platform.closePipeFd(wakeWrite)
    isReactorThread = false
    {.cast(gcsafe).}:
      setLocalFutureDefault(false)
      setCurrentRuntime(nil)
      if loop != nil: loop.ownerRuntime = nil
      runtimeOwner = nil

proc reactorMain(arg: ReactorThreadArg) {.thread.} =
  beginWorkerCaches()
  defer: endWorkerCaches()
  when compileOption("gc", "orc"):
    # Release the thread-local cycle root table after the shard's last
    # callback and its owning runtime have left scope, even on failed setup.
    defer: GC_fullCollect()
  runReactor(arg)

proc waitForShards(pool: ReactorPool) =
  while true:
    let epoch = pool.state.startup.prepareWait()
    if pool.state.started.load(moAcquire) == pool.threads.len: return
    pool.state.startup.wait(epoch)

proc startReactorPool*(setup: ReactorSetup,
                       numReactors: int = 0,
                       pinReactors: bool = true): ReactorPool =
  ## Start one independent event-loop thread per requested reactor.
  if setup == nil:
    raise newException(ValueError, "reactor pool requires a setup callback")
  when defined(linux):
    let allowedCpus = platform.allowedCpuIds()
  let detectedProcessors =
    when defined(linux):
      if allowedCpus.len > 0: allowedCpus.len else: countProcessors()
    else:
      countProcessors()
  let n = if numReactors <= 0: detectedProcessors else: numReactors
  if n <= 0:
    raise newException(ValueError, "reactor pool requires at least one reactor")
  result = ReactorPool()
  result.state = cast[ptr ReactorPoolState](allocShared0(sizeof(ReactorPoolState)))
  result.state.wakeFds = cast[ptr UncheckedArray[SocketHandle]](
    allocShared0(sizeof(SocketHandle) * n))
  result.state.stopping.store(false, moRelaxed)
  result.state.started.store(0, moRelaxed)
  initAtomicParker(result.state.startup)
  result.state.failed.store(false, moRelaxed)
  result.threads = newSeq[Thread[ReactorThreadArg]](n)
  for shardId in 0 ..< n:
    let cpuId =
      when defined(linux):
        if pinReactors and allowedCpus.len > 0:
          allowedCpus[shardId mod allowedCpus.len]
        else:
          -1
      else:
        -1
    result.state.wakeFds[shardId] = SocketHandle(-1)
    try:
      createThread(result.threads[shardId], reactorMain,
        ReactorThreadArg(shardId: shardId, cpuId: cpuId,
                         state: result.state, setup: setup))
    except ResourceExhaustedError:
      result.threads.setLen(shardId)
      result.waitForShards()
      result.shutdown()
      raise
  result.waitForShards()
  if result.state.failed.load(moAcquire):
    result.shutdown()
    raise newException(CatchableError, "reactor pool setup failed")

proc stop*(pool: ReactorPool) =
  ## Request stop and wake every selector so its thread observes the request.
  if pool == nil or pool.state == nil:
    return
  if pool.state.stopping.exchange(true, moAcquireRelease):
    return
  for i in 0 ..< pool.threads.len:
    let fd = pool.state.wakeFds[i]
    if fd != SocketHandle(-1): platform.wakePipeSignal(fd)

proc join*(pool: ReactorPool) =
  ## Wait for every reactor thread to exit.
  if pool == nil or pool.state == nil or pool.joined:
    return
  for i in 0 ..< pool.threads.len:
    joinThread(pool.threads[i])
  pool.joined = true
  deallocShared(pool.state.wakeFds)
  deallocShared(pool.state)
  pool.state = nil

proc shutdown*(pool: ReactorPool) =
  ## Shut down reactorpool and release its runtime resources.
  pool.stop()
  pool.join()

proc runReactorPool*(setup: ReactorSetup, numReactors: int = 0,
                     pinReactors: bool = true) =
  ## Start and join a long-running sharded reactor service.
  let pool = startReactorPool(setup, numReactors, pinReactors)
  pool.join()

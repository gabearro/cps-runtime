## Thread exit for bounded caches used by immediate CPS operations.
## No references, callbacks or cache cells move to another worker.
type
  DropCache = proc() {.nimcall, gcsafe, raises: [].}
  Phase = enum external, running, stopped

var
  phase {.threadvar.}: Phase
  # Two runtime caches and four optional HTTP caches. If all slots
  # are occupied, the caller must use an uncached value.
  cleanup {.threadvar.}: array[8, DropCache]

proc beginWorkerCaches*() =
  ## Called once at entry to a thread created by CPS, before any setup hook.
  doAssert phase == external
  phase = running

proc tryRegisterThreadCache*(drop: DropCache): bool =
  ## Called on first use only. On application threads the runtime does
  ## not own the thread entry point, so keep the native exit hook.
  ## If registration fails, the caller must not populate the cache.
  if drop == nil: return false
  case phase
  of external:
    when declared(onThreadDestruction):
      onThreadDestruction(drop)
      return true
  of running:
    for cell in cleanup.mitems:
      if cell == drop: return true
      if cell == nil:
        cell = drop
        return true
  of stopped:
    # A late application exit hook may be the first user of this cache.
    discard
  false

proc endWorkerCaches*() {.gcsafe, raises: [].} =
  ## The worker owns these slots even when startup fails. Clear them
  ## before returning from its thread proc, without a heap-backed hook
  ## sequence or a forced cycle collection.
  phase = stopped
  for i in countdown(cleanup.high, 0):
    let drop = cleanup[i]
    if drop != nil:
      cleanup[i] = nil
      drop()

## Shared futures borrow the runtime held by the creating thread. Checking
## the refcount indirectly via an attachment also covers the first lookup.
import std/[atomics, os]
import cps/runtime

const Workers = 4
type
  Attachment = object of RootObj
    marker: int
  Attached = ref Attachment

var ready, retired: Atomic[int]

proc `=destroy`(a: var Attachment) {.raises: [].} =
  if a.marker != 0:
    discard retired.fetchAdd(1, moRelease)
    a.marker = 0

proc checkBindings(p: pointer) =
  let value = newCpsFuture[int]()
  let event = newCpsVoidFuture()
  doAssert value.isSharedSafe and event.isSharedSafe
  value.pinFutureRuntime()
  event.pinFutureRuntime()
  let expected = if p == nil: currentRuntimePointer() else: p
  doAssert expected != nil
  doAssert value.isRuntimePinned and event.isRuntimePinned
  doAssert cast[pointer](value.ownerRuntime) == expected
  doAssert cast[pointer](event.ownerRuntime) == expected

proc worker(p: pointer) {.thread.} =
  setCurrentRuntimeBorrowed(cast[CpsRuntime](p))
  defer: setCurrentRuntimeBorrowed(nil)
  discard ready.fetchAdd(1, moAcquireRelease)
  while ready.load(moAcquire) < Workers:
    sleep(1)
  for _ in 0 ..< 4096:
    checkBindings(p)

proc concurrent() {.noinline.} =
  ## No dispatch hooks or scheduler threads are needed to pin a future.
  let owner = newCurrentThreadRuntime()
  owner.eventLoopPtr = Attached(marker: 1)
  var pool: array[Workers, Thread[pointer]]
  for t in pool.mitems:
    createThread(t, worker, cast[pointer](owner))
  joinThreads(pool)
  doAssert owner.eventLoopPtr != nil and retired.load(moAcquire) == 0

concurrent()
doAssert retired.load(moAcquire) == 1

proc processRoot() {.noinline.} =
  # The first binding creates the main runtime. The second uses its fast path.
  setMainRuntime(nil)
  checkBindings(nil)
  let main {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
  main.eventLoopPtr = Attached(marker: 1)
  checkBindings(nil)
  let other = newCurrentThreadRuntime()
  let pinned = newCpsFuture[int]()
  pinned.bindFutureRuntime(other.toHandle())
  pinned.pinFutureRuntime()
  doAssert pinned.ownerRuntime == other

processRoot()
setMainRuntime(nil)
doAssert retired.load(moAcquire) == 2
echo "PASS shared futures keep the original binding and release each runtime once"

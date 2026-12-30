## Real scheduler and worker-owned reactor. A and C use normal APIs. Only
## producer B is split, after reservation and before publication. No timing
## assertions. A nested poll and an exception exercise the managed post.
import std/[atomics, importutils]
import cps/[runtime, eventloop]
import cps/mt/scheduler {.all.}
from cps/eventloop {.all.} as loopInternals import PostedCallback, RawPostedCallback
import cps/private/[cache_layout, cross_thread_closure, mpsc_queue]

type
  OldLayout[T] = object
    stub: MpscNode[T]
    # Compare both designs at the configured target spacing.
    tail {.align(CpsCacheLineBytes).}: Atomic[pointer]
  Pause[T] = object
    predecessor: ptr Atomic[pointer]
    node: ptr MpscNode[T]
  Route = object
    retains, releases, drops: int
    returned: OwnedClosureTask
  Capture = object
    route: ptr Route
    creator: int
  Report = object
    pinned, posted, nested: int
    errors, wakes: int64
    pendingOnly: bool

var
  opened: Channel[pointer]
  proceed: Channel[bool]
  snapshots: Channel[Report]
  reactor {.threadvar.}: EventLoop
  stage {.threadvar.}: int
  observed {.threadvar.}: Report

proc reserve[T](queue: var MpscQueue[T], item: var T): Pause[T] =
  privateAccess(MpscQueue)
  result.node = allocNode(item)
  privateAccess(MpscNode)
  result.predecessor = cast[ptr Atomic[pointer]](
    queue.tail.exchange(cast[pointer](addr result.node.next), moAcquireRelease))

proc publish[T](gap: Pause[T]) =
  gap.predecessor[].store(cast[pointer](gap.node), moRelease)

proc retainRoute(ctx: pointer) {.nimcall, gcsafe.} =
  inc cast[ptr Route](ctx).retains

proc giveBack(ctx: pointer, owner: int, task: OwnedClosureTask) {.nimcall, gcsafe.} =
  let r = cast[ptr Route](ctx)
  doAssert owner == 7 and r.releases == 0
  inc r.releases
  r.returned = task

proc postFromOwner(loop: EventLoop, route: ptr Route, cb: sink CrossThreadCallback) =
  let old = currentClosureReturnRoute()
  bindClosureReturnRoute(ClosureReturnRoute(ctx: route, owner: 7,
    retain: retainRoute, release: giveBack))
  try:
    loop.postToEventLoop(move(cb))
  finally:
    bindClosureReturnRoute(old)

proc `=destroy`(c: Capture) =
  if c.route != nil:
    when not compileOption("gc", "atomicArc"):
      doAssert getThreadId() == c.creator
    inc c.route.drops

proc head(route: ptr Route): CrossThreadCallback =
  let cap = Capture(route: route, creator: getThreadId())
  result = proc() {.gcsafe.} =
    {.cast(gcsafe).}:
      doAssert cap.route != nil and currentWorkerId == 0
      doAssert observed.posted == 0
      observed.posted = 1
      inc observed.nested
      discard reactor.poll()
      doAssert observed.posted == 1
      raise newException(ValueError, "intentional post error")

proc raw(ctx: pointer) {.nimcall, gcsafe.} =
  doAssert currentWorkerId == 0
  observed.posted = observed.posted * 10 + cast[int](ctx)

proc pinned(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  doAssert worker == 0 and currentWorkerId == 0
  observed.pinned = observed.pinned * 10 + cast[int](ctx)

proc setup(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    reactor = newEventLoop()
    reactor.enableCrossThreadWake()

proc teardown(ctx: pointer, worker: int) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    reactor.disableCrossThreadWake()
    reactor = nil

proc inspect(ctx: pointer, worker: int): bool {.nimcall, gcsafe.} =
  # This hook runs only after a scheduler scan finds no eligible task.
  {.cast(gcsafe).}:
    inc stage
    case stage
    of 1:
      opened.send(cast[pointer](reactor))
      doAssert proceed.recv()
    of 2, 3:
      discard reactor.poll()
      let before = observed.posted
      observed.pendingOnly = reactor.poll()
      doAssert observed.posted == before
      observed.errors = reactor.getStats().callbackErrors
      observed.wakes = reactor.getStats().wakeSignalsSent
      snapshots.send(observed)
      doAssert proceed.recv()
    else: discard
  false

proc exercise() =
  privateAccess(Scheduler)
  privateAccess(SchedulerObj)
  privateAccess(WorkerState)
  privateAccess(PinnedItem)
  privateAccess(PostedCallback)
  var route: Route
  let rt = newCurrentThreadRuntime()
  let sched = newScheduler(rt, 1, reactorSetup = setup, reactorPollNow = inspect,
    reactorTeardown = teardown, waitForSetup = true)
  let loop {.cursor.} = cast[EventLoop](opened.recv())
  doAssert sched.schedulePinnedCall(0, pinned, cast[pointer](1))
  loop.postFromOwner(addr route, head(addr route))
  var midPinned = PinnedItem(raw: true,
    task: OwnedClosureTask(fn: cast[pointer](pinned), env: cast[pointer](2)))
  var midPost = PostedCallback(sourceWorker: RawPostedCallback,
    task: OwnedClosureTask(fn: cast[pointer](raw), env: cast[pointer](2)))
  let blockedPin = reserve(sched.obj.workers[0].pinnedQueue, midPinned)
  let blockedPost = reserve(loop.crossThreadQueue, midPost)
  doAssert sched.schedulePinnedCall(0, pinned, cast[pointer](3))
  loop.postRawToEventLoop(raw, cast[pointer](3))
  proceed.send(true)
  let early = snapshots.recv()
  # Worker is gated. Its borrowed callback has been returned, and the
  # allocating thread can retire it before producer B publishes its link.
  when not compileOption("gc", "atomicArc"):
    if route.releases != 0:
      releaseClosureTask(route.returned, CrossThreadCallback)
  let droppedEarly = route.drops
  publish(blockedPin)
  sched.obj.wakeWorkerIfParked(0)
  publish(blockedPost)
  loop.tryWakeSelector()
  proceed.send(true)
  let late = snapshots.recv()
  when not compileOption("gc", "atomicArc"):
    if route.returned.fn != nil:
      releaseClosureTask(route.returned, CrossThreadCallback)
  proceed.send(true)
  sched.shutdownScheduler()
  echo "published prefix pinned=", early.pinned, " posted=", early.posted,
    " drops=", droppedEarly, " pending_only_poll=", early.pendingOnly
  echo "after link pinned=", late.pinned, " posted=", late.posted,
    " drops=", route.drops, " wakes=", late.wakes, " errors=", late.errors
  doAssert early.pinned == 1 and early.posted == 1 and early.wakes == 1
  doAssert early.errors == 1 and early.nested == 1 and droppedEarly == 1
  doAssert late.pinned == 123 and late.posted == 123 and late.wakes == 2
  doAssert late.errors == 1 and late.nested == 1 and not late.pendingOnly
  doAssert route.drops == 1
  when not compileOption("gc", "atomicArc"):
    doAssert route.retains == 1 and route.releases == 1

proc nilRoute() =
  let loop = newEventLoop()
  loop.enableCrossThreadWake()
  var route: Route
  loop.postFromOwner(addr route, nil)
  discard loop.poll()
  loop.disableCrossThreadWake()
  echo "nil post retains=", route.retains, " releases=", route.releases
  doAssert route.retains == route.releases

static:
  doAssert sizeof(MpscQueue[PinnedItem]) <= sizeof(OldLayout[PinnedItem])
  doAssert sizeof(MpscQueue[PostedCallback]) <= sizeof(OldLayout[PostedCallback])

opened.open()
proceed.open()
snapshots.open()
nilRoute()
exercise()
snapshots.close()
proceed.close()
opened.close()

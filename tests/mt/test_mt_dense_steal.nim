## A worker can have a permanently busy I/O loop and no local CPU work.
## An occupied producer has queued ordinary CPU tasks. Keep it occupied
## until the other worker has claimed them. No task is pinned to a thief.
import std/[atomics, os, monotimes, times]
import cps/mt
when defined(posix):
  from std/nativesockets import setBlocking, SocketHandle
  from std/posix import socketpair, AF_UNIX, SOCK_STREAM, write, read, close

const
  Jobs = 3
  Dense = 16
  ProbeInterval = 8
  GiveUp = 4096

type Harness = object
  owner, consumer: int
  scheduler: pointer
  interruptEvery, posted, handled, lastPost: int
  published, release: Atomic[bool]
  done, turns: Atomic[int]
  at: array[Jobs, int]

template gate(condition: untyped) =
  block:
    let limit = getMonoTime() + initDuration(seconds = 10)
    while not (condition) and getMonoTime() < limit: sleep(1)
    doAssert condition

var
  localState {.threadvar.}: ptr Harness
  calls {.threadvar.}: int

when defined(posix):
  var
    localLoop {.threadvar.}: EventLoop
    sockets {.threadvar.}: array[Dense, array[2, cint]]

  proc observe() = inc calls

proc setup(ctx: pointer, id: int) {.nimcall, gcsafe.} =
  let h = cast[ptr Harness](ctx)
  localState = h
  if id == h.consumer:
    gate h.published.load(moAcquire)
    when defined(posix):
      {.cast(gcsafe).}:
        localLoop = newEventLoop()
        localLoop.enableCrossThreadWake()
        for pair in sockets.mitems:
          doAssert socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0
          setBlocking(SocketHandle(pair[0]), false)
          localLoop.armReadWatch(SocketHandle(pair[0]), observe)
          var marker = 'M'
          doAssert write(pair[1], addr marker, 1) == 1
  elif id != h.owner:
    gate h.release.load(moAcquire)

proc dense(ctx: pointer, id: int): bool {.nimcall, gcsafe.} =
  if id != cast[ptr Harness](ctx).consumer: return false
  when defined(posix):
    {.cast(gcsafe).}: return localLoop.userIoHandleCount() >= Dense
  else: return true

proc localTask(ctx: pointer, id: int) {.nimcall, gcsafe.} =
  let h = cast[ptr Harness](ctx)
  doAssert id == h.consumer and h.handled + 1 == h.posted
  inc h.handled

proc ready(ctx: pointer, id: int): bool {.nimcall, gcsafe.} =
  let h = cast[ptr Harness](ctx)
  if id != h.consumer or h.done.load(moAcquire) == Jobs: return false
  doAssert h.handled == h.posted
  let turn = h.turns.load(moRelaxed) + 1
  # The old policy only steals on an empty turn. Allow a finite exit
  # and check the observed opportunity count after joining every worker.
  if turn > GiveUp:
    h.turns.store(turn, moRelease)
    return false
  when defined(posix):
    {.cast(gcsafe).}:
      let before = calls
      doAssert localLoop.poll()
      doAssert calls > before
  if h.interruptEvery > 0 and turn mod h.interruptEvery == 0 and h.lastPost != turn:
    # Exclude this poll from the bound. The owner now has local CPU work.
    # Dropping the peer countdown or rank when we leave the drain loop
    # would let repeated interruptions starve the same producer again.
    h.lastPost = turn
    inc h.posted
    {.cast(gcsafe).}:
      let sched {.cursor.} = cast[Scheduler](h.scheduler)
      doAssert sched.schedulePinnedCall(id, localTask, ctx)
  else:
    h.turns.store(turn, moRelease)
  result = true

proc finish(ctx: pointer, id: int) {.nimcall, gcsafe.} =
  when defined(posix):
    if id == cast[ptr Harness](ctx).consumer:
      {.cast(gcsafe).}:
        for pair in sockets:
          localLoop.unregister(pair[0].int)
          var marker: char
          doAssert read(pair[0], addr marker, 1) == 1 and marker == 'M'
          for f in pair: doAssert close(f) == 0
        localLoop.disableCrossThreadWake()
        localLoop = nil
  localState = nil

proc step() {.gcsafe.} =
  let h = localState
  doAssert currentWorkerId == h.consumer and h.handled == h.posted
  let n = h.done.load(moRelaxed)
  doAssert n < Jobs
  h.at[n] = h.turns.load(moRelaxed)
  h.done.store(n+1, moRelease)

proc publish(ctx: pointer, id: int) {.nimcall, gcsafe.} =
  let h = localState
  doAssert id == h.owner
  {.cast(gcsafe).}:
    let sched {.cursor.} = cast[Scheduler](ctx)
    for i in 0 ..< Jobs: sched.schedule(step)
  h.scheduler = ctx
  h.published.store(true, moRelease)
  gate h.done.load(moAcquire) == Jobs

proc run(n, owner, consumer: int, interruptEvery = 0) =
  var state = Harness(owner: owner, consumer: consumer, interruptEvery: interruptEvery)
  let rt = newCurrentThreadRuntime()
  let sched = newScheduler(rt, n, reactorCtx = addr state, reactorSetup = setup,
    reactorShouldDrain = dense, reactorPollNow = ready, reactorTeardown = finish,
    pinWorkers = false)
  doAssert sched.schedulePinnedCall(owner, publish, cast[pointer](sched))
  gate state.done.load(moAcquire) == Jobs
  state.release.store(true, moRelease)
  sched.shutdownScheduler()
  echo "workers=", n, " owner=", owner, " consumer=", consumer, " turns=", state.at
  if interruptEvery > 0:
    doAssert state.posted > 0 and state.posted == state.handled
    echo "pinned interruptions=", state.handled
  var previous = 0
  for turn in state.at:
    doAssert turn in previous .. previous + ProbeInterval * (n - 1),
      "a busy reactor must still consider stealable peer work"
    previous = turn

run(2, 0, 1)
run(3, 2, 0)
run(4, 1, 2)
run(7, 5, 6)
run(4, 0, 1, 3)
run(3, 1, 2, 1)
echo "Dense peer progress passed"

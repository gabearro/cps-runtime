## An idle handoff transfers a new descriptor for the same socket. It never
## transfers a stream, closure, timer, request buffer or continuation. Each
## owner keeps its own Nim references. The shared table contains only native
## descriptors, integers, locks and atomics.
import std/[atomics, locks, monotimes, nativesockets]
from std/posix import TPollfd, Tnfds, poll, POLLIN, POLLERR, POLLHUP, POLLNVAL
from ./platform import duplicateSocket
when defined(linux) and not defined(android):
  from std/posix import errno, EINTR
  from ./platform import createWakePipe, closePipeFd, wakePipeSignal, wakePipeDrain
  import ./idle_wait
import ../runtime
from ../runtime {.all.} as taskState import FutureStatePending, shareTaskState
import ../io/streams

const ProbeCount = 32
const CanWaitForPeers = defined(linux) and not defined(android)
const NeedsHint = high(uint64) - 1

type
  Slot = object
    # 0 = claimed by a peer. An even nonzero generation belongs to the
    # original worker. An odd generation is offered for exactly one wait.
    generation: Atomic[uint64]
    deadline: Atomic[int64]
    taskState: ptr Atomic[int]
    fd: SocketHandle
    domain: Domain
    next, previous: int
    when CanWaitForPeers:
      key: uint64
  Lane = object
    lock: Lock             # protects fd lifetime, membership and scan cursor
    heartbeat: Atomic[int64]
    moved: Atomic[bool]
    slots: ptr UncheckedArray[Slot]
    highWater, free, cursor, firstMoved, lastMoved: int
    attached, accepting: bool
    when CanWaitForPeers:
      queue: cint
      wakeRead, wakeWrite: SocketHandle
      identity: uint64
  Shared = object
    users: Atomic[int]
    lanes: ptr UncheckedArray[Lane]
    count, capacity: int
    delayNs: int64
    readySharing: bool
  IdleTcpGroup* = object
    ## Copyable handle to a single service's shared descriptor table.
    impl: ptr Shared
  IdleEndpoint* = ref object
    ## One reactor's local references. Never access these from a peer.
    group: IdleTcpGroup
    number, peer: int
    lane: ptr Lane
    clients*: seq[AsyncStream]
    stopped*: bool
  IdleTicket* = ref object
    endpoint: IdleEndpoint
    index: int
    slot: ptr Slot
    generation: uint64
    task: CpsVoidFuture
    when CanWaitForPeers:
      watched: bool

proc release(p: ptr Shared) =
  if p == nil or p.users.fetchSub(1, moAcquireRelease) != 1: return
  for i in 0 ..< p.count:
    when CanWaitForPeers:
      if p.readySharing:
        let lane = addr p.lanes[i]
        if lane.queue >= 0: closePipeFd(SocketHandle(lane.queue))
        if lane.wakeRead != osInvalidSocket: closePipeFd(lane.wakeRead)
        if lane.wakeWrite != osInvalidSocket: closePipeFd(lane.wakeWrite)
    deinitLock(p.lanes[i].lock)
    deallocShared(p.lanes[i].slots)
  deallocShared(p.lanes)
  deallocShared(p)

proc `=destroy`(group: IdleTcpGroup) =
  release(group.impl)

proc `=copy`(dest: var IdleTcpGroup, src: IdleTcpGroup) =
  if dest.impl == src.impl: return
  if src.impl != nil: discard src.impl.users.fetchAdd(1, moRelaxed)
  release(dest.impl)
  dest.impl = src.impl

proc newGroup(workers, slotsPerWorker: int, sharing: bool): IdleTcpGroup =
  if workers < 2 or workers > high(int) div sizeof(Lane) or
      slotsPerWorker < 1 or slotsPerWorker > high(int) div sizeof(Slot):
    raise newException(ValueError, "Invalid idle TCP group limits")
  let p = cast[ptr Shared](allocShared0(sizeof(Shared)))
  p.users.store(1, moRelaxed)
  p.capacity = slotsPerWorker
  p.readySharing = sharing
  p.lanes = cast[ptr UncheckedArray[Lane]](allocShared0(workers * sizeof(Lane)))
  # Retain the partially initialized table locally until all queue and
  # wake descriptors have been created. On failure release every lane.
  var pending = IdleTcpGroup(impl: p)
  for i in 0 ..< workers:
    let lane = addr p.lanes[i]
    lane.slots = cast[ptr UncheckedArray[Slot]](
      allocShared0(slotsPerWorker * sizeof(Slot)))
    lane.free = -1
    lane.firstMoved = -1
    lane.lastMoved = -1
    initLock(lane.lock)
    inc p.count
    when CanWaitForPeers:
      if sharing:
        lane.queue = -1
        lane.wakeRead = osInvalidSocket
        lane.wakeWrite = osInvalidSocket
        lane.queue = newHintQueue()
        (lane.wakeRead, lane.wakeWrite) = createWakePipe()
  result = move(pending)

proc newIdleTcpGroup*(workers: int, slotsPerWorker = 1024,
                      stallMs = 12): IdleTcpGroup =
  ## Create a bounded table before starting the workers of one service.
  ## Only a worker missing its heartbeat for stallMs may lose idle sockets.
  if stallMs < 1 or stallMs.int64 > high(int64) div 1_000_000:
    raise newException(ValueError, "Invalid idle TCP group limits")
  result = newGroup(workers, slotsPerWorker, false)
  result.impl.delayNs = stallMs.int64 * 1_000_000

when CanWaitForPeers:
  type ReadyTcpGroup* = object
    ## A service whose parked workers wait on peer input alongside local I/O.
    base: IdleTcpGroup

  proc newReadyTcpGroup*(workers: int, slotsPerWorker = 1024): ReadyTcpGroup =
    ## Create worker-local input queues. There is no sampling timer or
    ## estimate of the other worker's progress.
    result.base = newGroup(workers, slotsPerWorker, true)

proc attachIdleEndpoint*(group: IdleTcpGroup, number: int): IdleEndpoint =
  ## Reserve one worker index. A group can be shared only by equivalent
  ## listeners and handlers implementing the same protocol.
  let p = group.impl
  if p == nil or number < 0 or number >= p.count:
    raise newException(ValueError, "Invalid idle TCP worker")
  let lane = addr p.lanes[number]
  result = IdleEndpoint(group: group, number: number, lane: lane,
    peer: (number + 1) mod p.count, clients: newSeq[AsyncStream](p.capacity))
  withLock lane.lock:
    if lane.attached:
      raise newException(ValueError, "Idle TCP worker already attached")
    lane.attached = true
    lane.accepting = true
    if not p.readySharing: lane.heartbeat.store(getMonoTime().ticks, moRelease)

when CanWaitForPeers:
  proc attachIdleEndpoint*(group: ReadyTcpGroup, number: int): IdleEndpoint =
    ## Attach this reactor once, using the service's opaque group handle.
    group.base.attachIdleEndpoint(number)

  proc sharing*(ep: IdleEndpoint): bool {.inline.} =
    ## True if the endpoint uses input notifications instead of heartbeats.
    ep.group.impl.readySharing

  proc peerWait*(ep: IdleEndpoint): PeerWait =
    ## Prepare the worker's own poll array. Other reactors lend only
    ## immutable native queue handles to this array.
    if not ep.sharing():
      raise newException(ValueError, "Ready TCP sharing requires a ready group")
    let p = ep.group.impl
    result = PeerWait(own: ep.number, cursor: ep.peer, handles: newSeq[TPollfd](p.count))
    for i in 0 ..< p.count:
      result.handles[i] = TPollfd(fd: p.lanes[i].queue, events: POLLIN)

  proc retirementFd*(ep: IdleEndpoint): SocketHandle =
    ## Borrow the read end of the lane's retirement notification pipe.
    ep.lane.wakeRead

  proc drainRetirements*(ep: IdleEndpoint) =
    ## Acknowledge notifications before consuming queued transfers.
    wakePipeDrain(ep.lane.wakeRead)

  proc continueRetirements*(ep: IdleEndpoint) =
    ## Leave work for a later turn if cleanup exhausted its budget.
    if ep.lane.moved.load(moAcquire): wakePipeSignal(ep.lane.wakeWrite)

proc enroll*(ep: IdleEndpoint, client: AsyncStream, fd: SocketHandle,
             domain: Domain): IdleTicket =
  ## Reserve a slot while the fd is still exclusively local. A full table
  ## leaves the socket on the ordinary owner-only path.
  if ep.stopped: return
  let lane = ep.lane
  var index: int
  withLock lane.lock:
    when CanWaitForPeers:
      if ep.sharing() and lane.identity > high(uint64) - ep.clients.len.uint64:
        return
    index = lane.free
    if index >= 0:
      lane.free = lane.slots[index].next
    else:
      if lane.highWater == ep.clients.len: return
      index = lane.highWater
      inc lane.highWater
    let slot = addr lane.slots[index]
    slot.fd = fd
    slot.domain = domain
    when CanWaitForPeers:
      if ep.sharing():
        # A slot reused with the same numeric descriptor still has a new
        # kernel key. The slot index can be recovered without a map.
        slot.key = lane.identity + index.uint64
        lane.identity += ep.clients.len.uint64
    slot.generation.store(if ep.group.impl.readySharing: NeedsHint else: 2'u64, moRelease)
  ep.clients[index] = client
  result = IdleTicket(endpoint: ep, index: index,
                      slot: addr lane.slots[index], generation: 2)

proc bindTask*(t: IdleTicket, task: CpsVoidFuture) =
  ## A cancelled output may still have its withdrawal callback queued on
  ## the paused worker. A peer can read only the promoted atomic state.
  ## Keep the owner reference until no probe can use its address.
  if t.task == task: return
  let state = task.shareTaskState()
  let prior = move(t.task)
  withLock t.endpoint.lane.lock:
    t.task = task
    t.slot.taskState = state
  discard prior

when CanWaitForPeers:
  proc armHint(t: IdleTicket, version: uint64) {.noinline.} =
    let slot = t.slot
    if watchInput(t.endpoint.lane.queue, slot.fd, slot.key, t.watched):
      t.watched = true
    else:
      # Sharing is optional. The normal read was successfully installed
      # before offer(). Leave service here and retry on the next offer.
      var expected = version
      discard slot.generation.compareExchange(expected, NeedsHint, moAcquireRelease, moAcquire)

proc offer*(t: IdleTicket, deadline: int64) {.inline.} =
  ## Publish only after a successful arm at a clean message boundary.
  ## Never wrap into a generation still visible to a delayed probe.
  if t.endpoint.stopped or t.generation > high(uint64) - 3: return
  let version = t.generation + 1
  t.generation += 2
  t.slot.deadline.store(deadline, moRelaxed)
  when CanWaitForPeers:
    if t.endpoint.sharing():
      # An idle helper can consume a hint while the owner is processing
      # the preceding request. Its suppression and this publication must
      # be ordered. The winner of the race determines who rearms.
      if t.slot.generation.exchange(version, moAcquireRelease) == NeedsHint:
        t.armHint(version)
      return
  t.slot.generation.store(version, moRelease)

proc retainHere*(t: IdleTicket): bool {.inline.} =
  ## Compete with a peer before any local service, timeout or withdrawal.
  ## A claimed entry stays claimed until the original fd is retired.
  t.slot.generation.fetchAnd(not 1'u64, moAcquireRelease) != 0

proc enqueueMoved(lane: ptr Lane, index: int, sharing: bool) =
  # Intrusive queue under the lane lock. A primary read callback can
  # retire its own duplicate before the wake arrives, in any order.
  let slot = addr lane.slots[index]
  slot.previous = lane.lastMoved
  slot.next = -1
  if lane.lastMoved >= 0:
    lane.slots[lane.lastMoved].next = index
    lane.lastMoved = index
    return
  lane.firstMoved = index
  lane.lastMoved = index
  lane.moved.store(true, moRelease)
  when CanWaitForPeers:
    if sharing: wakePipeSignal(lane.wakeWrite)

proc unlinkMoved(lane: ptr Lane, slot: ptr Slot) =
  if slot.previous < 0: lane.firstMoved = slot.next
  else: lane.slots[slot.previous].next = slot.next
  if slot.next < 0: lane.lastMoved = slot.previous
  else: lane.slots[slot.next].previous = slot.previous
  if lane.firstMoved < 0: lane.moved.store(false, moRelease)

proc retire*(ticket: var IdleTicket): bool =
  ## Unpublish before close. On true, close only this descriptor without
  ## shutdown or drain, since both would affect the new worker's socket.
  let t = move(ticket)
  if t == nil: return false
  let ep = t.endpoint
  let lane = ep.lane
  withLock lane.lock:
    result = t.slot.generation.exchange(0, moAcquireRelease) == 0
    if result: lane.unlinkMoved(t.slot)
    when CanWaitForPeers:
      if t.watched: forgetInput(lane.queue, t.slot.fd)
    t.slot.taskState = nil
    t.slot.fd = osInvalidSocket
    t.slot.next = lane.free
    lane.free = t.index
  ep.clients[t.index] = nil

proc stopOffering*(ep: IdleEndpoint) =
  ## Block new transfers before detaching the owner's live registrations.
  ep.stopped = true
  withLock ep.lane.lock:
    ep.lane.accepting = false
    ep.lane.heartbeat.store(0, moRelease)

proc detach*(ep: IdleEndpoint) =
  ## Release the worker index after detaching every client.
  withLock ep.lane.lock:
    ep.lane.attached = false

proc heartbeat*(ep: IdleEndpoint) =
  ## Timed compatibility mode only. A ready group never needs a heartbeat.
  if not ep.group.impl.readySharing:
    ep.lane.heartbeat.store(getMonoTime().ticks, moRelease)

proc nextMoved*(ep: IdleEndpoint): int =
  ## Only the owner removes entries. Release the lock before running any
  ## close callback, including those that can synchronously re-enter us.
  if not ep.lane.moved.load(moAcquire): return -1
  withLock ep.lane.lock:
    result = ep.lane.firstMoved

proc transferred*(t: IdleTicket): bool {.inline.} =
  ## Only the original worker can observe and retire this local ticket.
  t != nil and t.slot.generation.load(moAcquire) == 0

proc overdue(lane: ptr Lane, now, delay: int64): bool {.inline.} =
  let last = lane.heartbeat.load(moAcquire)
  last != 0 and now - last >= delay

proc nextPeer*(ep: IdleEndpoint): int {.inline.} =
  ## Rotate once per available turn, regardless of the number of transfers.
  let p = ep.group.impl
  result = ep.peer
  ep.peer = (ep.peer + 1) mod p.count
  if ep.peer == ep.number: ep.peer = (ep.peer + 1) mod p.count

proc claim(p: ptr Shared, other: ptr Lane, index: int, version: uint64,
           domain: var Domain): SocketHandle =
  # The lane lock stabilizes membership, the fd and the task-state pointer.
  # It does *not* prevent the owner from starting another request.
  let slot = addr other.slots[index]
  let fd = duplicateSocket(slot.fd, 0)
  if fd < 0: return osInvalidSocket
  let due = slot.deadline.load(moAcquire)
  let now = if due != 0 or not p.readySharing: getMonoTime().ticks else: 0'i64
  var expected = version
  if (due == 0 or now < due) and (p.readySharing or other.overdue(now, p.delayNs)) and
      slot.taskState != nil and slot.taskState[].load(moAcquire) == FutureStatePending and
      slot.generation.compareExchange(expected, 0, moAcquireRelease, moAcquire):
    other.enqueueMoved(index, p.readySharing)
    domain = slot.domain
    return SocketHandle(fd)
  SocketHandle(fd).close()
  osInvalidSocket

when CanWaitForPeers:
  proc renewHint(other: ptr Lane, slot: ptr Slot) =
    # This helper consumed the one-shot notification and holds the lane
    # lock. No other helper can claim and the owner cannot retire the slot.
    # On a failed MOD there is no watch for *any* intervening generation.
    # Leave the current wait local and make the next offer retry. A CAS on
    # a sampled version could lose the retry to an owner rearming now.
    if not watchInput(other.queue, slot.fd, slot.key, true):
      assert slot.generation.load(moAcquire) != 0
      slot.generation.store(NeedsHint, moRelease)

  proc takeReady(p: ptr Shared, other: ptr Lane, domain: var Domain): SocketHandle =
    result = osInvalidSocket
    if not tryAcquire(other.lock): return
    defer: release(other.lock)
    var key: uint64
    if not nextHint(other.queue, key): return
    if not other.accepting: return
    let index = int(key mod p.capacity.uint64)
    let slot = addr other.slots[index]
    if slot.key != key: return
    var version = slot.generation.load(moAcquire)
    if version == 0: return
    if (version and 1) != 0:
      # The owner may have consumed the original bytes and rearmed before
      # we read the generation. Verify readiness *after* taking the version.
      var probe = TPollfd(fd: slot.fd.cint, events: POLLIN)
      let ready = poll(addr probe, Tnfds(1), 0)
      if ready == 0 or (ready < 0 and errno == EINTR):
        other.renewHint(slot)
        return
      # On a hard poll error leave this wait to the ordinary selector.
      # An immediate rearm on a readable socket would wake peers in a loop.
      if ready > 0 and (probe.revents and POLLIN) != 0 and
          (probe.revents and (POLLERR or POLLHUP or POLLNVAL)) == 0:
        result = p.claim(other, index, version, domain)
        if result != osInvalidSocket: return
    # A pending writer, active request, expired deadline or cancellation
    # must not keep waking every idle worker. Mark exactly this generation.
    # If the owner has advanced already, restore the watch ourselves. MOD
    # also observes bytes that arrived during the interval without a watch.
    if not slot.generation.compareExchange(version, NeedsHint, moAcquireRelease, moAcquire):
      other.renewHint(slot)

proc tryTake*(ep: IdleEndpoint, source: int, domain: var Domain): SocketHandle =
  ## Probe at most 32 entries of one peer without waiting for its lock.
  ## No slot address, version or poll result survives the unlock. A callback
  ## can retire and re-enroll the same slot before the next attempt.
  result = osInvalidSocket
  if ep.stopped: return
  let p = ep.group.impl
  let other = addr p.lanes[source]
  when CanWaitForPeers:
    if p.readySharing: return p.takeReady(other, domain)
  if not other.overdue(getMonoTime().ticks, p.delayNs) or
      not tryAcquire(other.lock): return
  defer: release(other.lock)
  if other.highWater == 0 or not other.overdue(getMonoTime().ticks, p.delayNs):
    return
  var probes: array[ProbeCount, TPollfd]
  var versions: array[ProbeCount, uint64]
  var indexes: array[ProbeCount, int]
  var n = 0
  for _ in 0 ..< min(ProbeCount, other.highWater):
    let index = other.cursor
    let slot = addr other.slots[index]
    other.cursor = (other.cursor + 1) mod other.highWater
    let v = slot.generation.load(moAcquire)
    if (v and 1) == 0: continue
    probes[n] = TPollfd(fd: slot.fd.cint, events: POLLIN)
    versions[n] = v
    indexes[n] = index
    inc n
  if n == 0 or poll(addr probes[0], Tnfds(n), 0) <= 0: return
  for i in 0 ..< n:
    let flags = probes[i].revents
    if (flags and POLLIN) == 0 or
        (flags and (POLLERR or POLLHUP or POLLNVAL)) != 0: continue
    result = p.claim(other, indexes[i], versions[i], domain)
    if result != osInvalidSocket:
      # Resume after the actual winner, not the end of the poll batch.
      # A replaced hot first slot must not hide another ready member.
      other.cursor = (indexes[i] + 1) mod other.highWater
      return

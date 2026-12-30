## An idle handoff transfers a new descriptor for the same socket. It never
## transfers a stream, closure, timer, request buffer or continuation. Each
## owner keeps its own Nim references. The shared table contains only native
## descriptors, integers, locks and atomics.
import std/[atomics, locks, monotimes, nativesockets]
from std/posix import TPollfd, Tnfds, poll, POLLIN, POLLERR, POLLHUP, POLLNVAL
from ./platform import duplicateSocket
import ../runtime
from ../runtime {.all.} as taskState import FutureStatePending, shareTaskState
import ../io/streams

const ProbeCount = 32

type
  Slot = object
    # 0 = claimed by a peer. An even nonzero generation belongs to the
    # original worker. An odd generation is offered for exactly one wait.
    generation: Atomic[uint64]
    deadline: Atomic[int64]
    taskState: ptr Atomic[int]
    fd: SocketHandle
    domain: Domain
    next: int
  Lane = object
    lock: Lock             # protects fd lifetime, membership and scan cursor
    heartbeat: Atomic[int64]
    moved: Atomic[bool]
    slots: ptr UncheckedArray[Slot]
    highWater, free, cursor: int
    attached: bool
  Shared = object
    users: Atomic[int]
    lanes: ptr UncheckedArray[Lane]
    count, capacity: int
    delayNs: int64
  IdleTcpGroup* = object
    ## Copyable handle to a single service's shared descriptor table.
    impl: ptr Shared
  IdleEndpoint* = ref object
    ## One reactor's local references. Never access these from a peer.
    group: IdleTcpGroup
    number, peer: int
    lane: ptr Lane
    remaining, nextRetire: int
    clients*: seq[AsyncStream]
    stopped*: bool
  IdleTicket* = ref object
    endpoint: IdleEndpoint
    index: int
    slot: ptr Slot
    generation: uint64
    task: CpsVoidFuture

proc release(p: ptr Shared) =
  if p == nil or p.users.fetchSub(1, moAcquireRelease) != 1: return
  for i in 0 ..< p.count:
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

proc newIdleTcpGroup*(workers: int, slotsPerWorker = 1024,
                      stallMs = 12): IdleTcpGroup =
  ## Create a bounded table before starting the workers of one service.
  ## Only a worker missing its heartbeat for stallMs may lose idle sockets.
  if workers < 2 or workers > high(int) div sizeof(Lane) or
      slotsPerWorker < 1 or slotsPerWorker > high(int) div sizeof(Slot) or
      stallMs < 1 or stallMs.int64 > high(int64) div 1_000_000:
    raise newException(ValueError, "Invalid idle TCP group limits")
  let p = cast[ptr Shared](allocShared0(sizeof(Shared)))
  p.users.store(1, moRelaxed)
  p.capacity = slotsPerWorker
  p.delayNs = stallMs.int64 * 1_000_000
  p.lanes = cast[ptr UncheckedArray[Lane]](allocShared0(workers * sizeof(Lane)))
  result.impl = p
  for i in 0 ..< workers:
    let lane = addr p.lanes[i]
    lane.slots = cast[ptr UncheckedArray[Slot]](
      allocShared0(slotsPerWorker * sizeof(Slot)))
    lane.free = -1
    initLock(lane.lock)
    inc p.count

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
    lane.heartbeat.store(getMonoTime().ticks, moRelease)

proc enroll*(ep: IdleEndpoint, client: AsyncStream, fd: SocketHandle,
             domain: Domain): IdleTicket =
  ## Reserve a slot while the fd is still exclusively local. A full table
  ## leaves the socket on the ordinary owner-only path.
  if ep.stopped: return
  let lane = ep.lane
  var index: int
  withLock lane.lock:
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
    slot.generation.store(2, moRelease)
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

proc offer*(t: IdleTicket, deadline: int64) {.inline.} =
  ## Publish only after a successful arm at a clean message boundary.
  ## Never wrap into a generation still visible to a delayed probe.
  if t.endpoint.stopped or t.generation > high(uint64) - 3: return
  let version = t.generation + 1
  t.generation += 2
  t.slot.deadline.store(deadline, moRelaxed)
  t.slot.generation.store(version, moRelease)

proc retainHere*(t: IdleTicket): bool {.inline.} =
  ## Compete with a peer before any local service, timeout or withdrawal.
  ## A claimed entry stays claimed until the original fd is retired.
  t.slot.generation.fetchAnd(not 1'u64, moAcquireRelease) != 0

proc retire*(ticket: var IdleTicket): bool =
  ## Unpublish before close. On true, close only this descriptor without
  ## shutdown or drain, since both would affect the new worker's socket.
  let t = move(ticket)
  if t == nil: return false
  let ep = t.endpoint
  let lane = ep.lane
  withLock lane.lock:
    result = t.slot.generation.exchange(0, moAcquireRelease) == 0
    t.slot.taskState = nil
    t.slot.fd = osInvalidSocket
    t.slot.next = lane.free
    lane.free = t.index
  ep.clients[t.index] = nil

proc stopOffering*(ep: IdleEndpoint) =
  ## Block new transfers before detaching the owner's live registrations.
  ep.stopped = true
  withLock ep.lane.lock:
    ep.lane.heartbeat.store(0, moRelease)

proc detach*(ep: IdleEndpoint) =
  ## Release the worker index after detaching every client.
  withLock ep.lane.lock:
    ep.lane.attached = false

proc heartbeat*(ep: IdleEndpoint): Slice[int] =
  ## Publish owner progress and bound local cleanup after an interruption.
  ## Continue at the old cursor if more transfers arrived during a sweep.
  ep.lane.heartbeat.store(getMonoTime().ticks, moRelease)
  let count = ep.lane.highWater
  if ep.lane.moved.load(moAcquire) and ep.lane.moved.exchange(false, moAcquireRelease):
    ep.remaining = count
  let n = min(min(ProbeCount, ep.remaining), count - ep.nextRetire)
  result = ep.nextRetire ..< ep.nextRetire + n
  ep.remaining -= n
  ep.nextRetire += n
  if ep.nextRetire == count: ep.nextRetire = 0

proc transferred*(t: IdleTicket): bool {.inline.} =
  ## Only the original worker can observe and retire this local ticket.
  t != nil and t.slot.generation.load(moAcquire) == 0

proc overdue(lane: ptr Lane, now, delay: int64): bool {.inline.} =
  let last = lane.heartbeat.load(moAcquire)
  last != 0 and now - last >= delay

proc tryTake*(ep: IdleEndpoint, domain: var Domain): SocketHandle =
  ## Probe at most 32 entries of one peer without waiting for its lock.
  ## Return at most one duplicate. No managed callback runs under the lock.
  result = osInvalidSocket
  if ep.stopped: return
  let p = ep.group.impl
  let other = addr p.lanes[ep.peer]
  ep.peer = (ep.peer + 1) mod p.count
  if ep.peer == ep.number: ep.peer = (ep.peer + 1) mod p.count
  if not other.overdue(getMonoTime().ticks, p.delayNs) or
      not tryAcquire(other.lock): return
  defer: release(other.lock)
  if other.highWater == 0 or not other.overdue(getMonoTime().ticks, p.delayNs):
    return
  var probes: array[ProbeCount, TPollfd]
  var versions: array[ProbeCount, uint64]
  var candidates: array[ProbeCount, ptr Slot]
  var following: array[ProbeCount, int]
  var n = 0
  for _ in 0 ..< min(ProbeCount, other.highWater):
    let slot = addr other.slots[other.cursor]
    other.cursor = (other.cursor + 1) mod other.highWater
    let v = slot.generation.load(moAcquire)
    if (v and 1) == 0: continue
    probes[n] = TPollfd(fd: slot.fd.cint, events: POLLIN)
    versions[n] = v
    candidates[n] = slot
    following[n] = other.cursor
    inc n
  if n == 0 or poll(addr probes[0], Tnfds(n), 0) <= 0: return
  for i in 0 ..< n:
    let flags = probes[i].revents
    if (flags and POLLIN) == 0 or
        (flags and (POLLERR or POLLHUP or POLLNVAL)) != 0: continue
    let slot = candidates[i]
    let fd = duplicateSocket(slot.fd, 0)
    if fd < 0: return
    let now = getMonoTime().ticks
    let due = slot.deadline.load(moAcquire)
    # This pending observation can authorize only this exact generation.
    # A local withdrawal or a new message invalidates the subsequent CAS.
    if (due == 0 or now < due) and other.overdue(now, p.delayNs) and
        slot.taskState != nil and slot.taskState[].load(moAcquire) == FutureStatePending and
        slot.generation.compareExchange(versions[i], 0, moAcquireRelease, moAcquire):
      # Resume after the actual winner, not the end of the poll batch.
      # A replaced hot first slot must not hide another ready member.
      other.cursor = following[i]
      other.moved.store(true, moRelease)
      domain = slot.domain
      return SocketHandle(fd)
    SocketHandle(fd).close()

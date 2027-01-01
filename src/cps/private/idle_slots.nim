## Migration transfers a duplicate. An execution lease borrows the original
## descriptor until the helper ends service. Neither exposes a stream,
## callback, buffer or continuation from another reactor.
import std/[atomics, locks, monotimes, nativesockets]
from std/posix import TPollfd, Tnfds, poll, POLLIN, POLLERR, POLLHUP, POLLNVAL
from ./platform import duplicateSocket, prepareTcpClose
import ./lease_progress
when defined(linux) and not defined(android):
  from std/posix import errno, EINTR
  from ./platform import createWakePipe, closePipeFd, wakePipeSignal, wakePipeDrain
  import ./idle_wait
  import ./lease_retry
import ../runtime
from ../runtime {.all.} as taskState import FutureStatePending, shareTaskState
import ../io/streams

const ProbeCount = 32
const CanWaitForPeers = defined(linux) and not defined(android)
const NeedsHint = high(uint64) - 1
const LeaseClaimed = NeedsHint - 2
const LeaseClosing = NeedsHint - 4
const LeaseOrphan = NeedsHint - 6
const LeaseEnded = NeedsHint - 8

type
  LeaseInfo = object
    # Protected by the offering lane's lock. Only lease groups allocate
    # this table. One enrollment may have many successive claimants.
    version: uint64
    duration: int64
    worker: int
    queued, read, alarm, recheck, graceful, witnessed: bool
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
    when CanWaitForPeers:
      # Keep the per-dispatch publication near this lane's lock. Putting
      # it at the end can share a cache line with the next worker's lock.
      progress: ReactorProgress
      retries: LaneRetries
    moved: Atomic[bool]
    slots: ptr UncheckedArray[Slot]
    highWater, free, cursor, firstMoved, lastMoved: int
    attached, accepting: bool
    when CanWaitForPeers:
      leases: ptr UncheckedArray[LeaseInfo]
      revoked: Atomic[bool]
      queue: cint
      wakeRead, wakeWrite: SocketHandle
      identity: uint64
  Shared = object
    users: Atomic[int]
    lanes: ptr UncheckedArray[Lane]
    count, capacity: int
    delayNs: int64
    readySharing: bool
    leaseMode: bool
    progressAware: bool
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
  LeaseToken* = object
    # Peer-local value. The peer endpoint keeps the native table alive.
    source, index: int
    key, version: uint64
    fd: SocketHandle

# Only one local view can own a grant. Status checks borrow the token,
# while installation and release consume it. The lane still validates
# every key and version independently of this compile-time restriction.
proc `=copy`(dest: var LeaseToken, source: LeaseToken) {.error.}

proc unlockLane(lane: ptr Lane) {.inline.} =
  release(lane.lock)
  when CanWaitForPeers:
    lane.retries.afterRelease()

template withLane(l: ptr Lane, body: untyped) =
  let locked = l
  acquire(locked.lock)
  try:
    body
  finally:
    unlockLane(locked)

proc release(p: ptr Shared) =
  if p == nil or p.users.fetchSub(1, moAcquireRelease) != 1: return
  for i in 0 ..< p.count:
    when CanWaitForPeers:
      if p.readySharing:
        let lane = addr p.lanes[i]
        lane.retries.freeRetries()
        if lane.leases != nil: deallocShared(lane.leases)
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

proc newGroup(workers, slotsPerWorker: int, sharing: bool,
              lease = false): IdleTcpGroup =
  if workers < 2 or workers > high(int) div sizeof(Lane) or
      slotsPerWorker < 1 or slotsPerWorker > high(int) div sizeof(Slot):
    raise newException(ValueError, "Invalid idle TCP group limits")
  let p = cast[ptr Shared](allocShared0(sizeof(Shared)))
  p.users.store(1, moRelaxed)
  p.capacity = slotsPerWorker
  p.readySharing = sharing
  p.leaseMode = lease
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
        if lease:
          lane.leases = cast[ptr UncheckedArray[LeaseInfo]](
            allocShared0(slotsPerWorker * sizeof(LeaseInfo)))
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

  type LeaseTcpGroup* = object
    ## Experimental: the old reactor keeps descriptor lifetime while one
    ## peer-local handler borrows execution at a clean message boundary.
    base: IdleTcpGroup

  proc newLeaseTcpGroup*(workers: int, slotsPerWorker = 1024): LeaseTcpGroup =
    ## Create a bounded group of interchangeable reactors. Helpers borrow
    ## one socket at a time while the original reactor owns its lifetime.
    ## Install watchReadyTcp on every worker before offering or taking work.
    result.base = newGroup(workers, slotsPerWorker, true, true)

  proc newProgressTcpGroup*(workers: int, slotsPerWorker = 1024): LeaseTcpGroup =
    ## Experimental owner preference for execution leases. Leave a new
    ## readable wait to its owner unless a selected backlog persists.
    ## A second spare turn may take that same wait, even without a new
    ## packet or any progress from its owner. A batch limit above one
    ## lets the helper use only the remaining observed surplus.
    result.base = newGroup(workers, slotsPerWorker, true, true)
    result.base.impl.progressAware = true
    let p = result.base.impl
    for source in 0 ..< workers:
      let lane = addr p.lanes[source]
      lane.retries.initRetries(workers)
      for helper in 0 ..< workers:
        lane.retries.slots[helper].queue = lane.queue
        lane.retries.slots[helper].signal = p.lanes[helper].wakeWrite

proc attachIdleEndpoint*(group: IdleTcpGroup, number: int): IdleEndpoint =
  ## Reserve one worker index. A group can be shared only by equivalent
  ## listeners and handlers implementing the same protocol.
  let p = group.impl
  if p == nil or number < 0 or number >= p.count:
    raise newException(ValueError, "Invalid idle TCP worker")
  let lane = addr p.lanes[number]
  result = IdleEndpoint(group: group, number: number, lane: lane,
    peer: (number + 1) mod p.count, clients: newSeq[AsyncStream](p.capacity))
  withLane lane:
    if lane.attached:
      raise newException(ValueError, "Idle TCP worker already attached")
    lane.attached = true
    lane.accepting = true
    when CanWaitForPeers:
      if p.progressAware: lane.progress.resetProgress()
    if not p.readySharing: lane.heartbeat.store(getMonoTime().ticks, moRelease)

proc leasing*(ep: IdleEndpoint): bool {.inline.} =
  ## True when a successful claim grants exclusive use of the original fd.
  ep.group.impl.leaseMode

when CanWaitForPeers:
  proc attachIdleEndpoint*(group: ReadyTcpGroup, number: int): IdleEndpoint =
    ## Attach this reactor once, using the service's opaque group handle.
    group.base.attachIdleEndpoint(number)

  proc attachIdleEndpoint*(group: LeaseTcpGroup, number: int): IdleEndpoint =
    ## Reserve a worker index and its reactor-local references for this group.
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
    if p.progressAware:
      result.progress = addr ep.lane.progress
      result.retries = newSeq[ptr RetrySlot](p.count)
    for i in 0 ..< p.count:
      result.handles[i] = TPollfd(fd: p.lanes[i].queue, events: POLLIN)
      if p.progressAware: result.retries[i] = addr p.lanes[i].retries.slots[ep.number]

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
  withLane lane:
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
        if ep.leasing():
          lane.leases[index] = LeaseInfo(version: 1)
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
  withLane t.endpoint.lane:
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

when CanWaitForPeers:
  proc offerLease(t: IdleTicket, deadline, duration: int64) =
    let lane = t.endpoint.lane
    withLane lane:
      let info = addr lane.leases[t.index]
      let prior = t.slot.generation.load(moAcquire)
      if (prior and 1) != 0 or (prior >= LeaseEnded and prior != NeedsHint) or
          info.version >= LeaseEnded - 2: return
      info.version += 2
      info.duration = duration
      info.recheck = false
      info.witnessed = false
      t.slot.deadline.store(deadline, moRelaxed)
      if t.slot.generation.exchange(info.version, moAcquireRelease) == NeedsHint:
        t.armHint(info.version)

proc offer*(t: IdleTicket, deadline: int64, duration = 0'i64) {.inline.} =
  ## Publish only after a successful arm at a clean message boundary.
  ## Never wrap into a generation still visible to a delayed probe.
  if t.endpoint.stopped or t.generation > high(uint64) - 11: return
  when CanWaitForPeers:
    if t.endpoint.leasing():
      t.offerLease(deadline, duration)
      return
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
  ## Only a withdrawn or local generation permits local I/O.
  let prior = t.slot.generation.fetchAnd(not 1'u64, moAcquireRelease)
  prior != 0 and (prior < LeaseEnded or prior == NeedsHint)

type RetireDisposition* = enum
  normalRetire, transferredRetire, deferredLeaseRetire,
  gracefulLeaseRetire, immediateLeaseRetire

when CanWaitForPeers:
  type
    BoundaryAction* = enum serveLocal, deferToPeer, staleGrant, peerClosed
    LeaseRepair* = object
      close*, read*, alarm*: bool
      deadline*: int64

  proc leasing*(t: IdleTicket): bool {.inline.} =
    ## Check whether the enrolled stream participates in execution leases.
    t != nil and t.endpoint.leasing()

  proc leaseRead*(t: IdleTicket): BoundaryAction =
    ## Decide whether the owner can consume a read grant. If a peer is
    ## active, record the missing registration before releasing the lock.
    let lane = t.endpoint.lane
    withLane lane:
      let slot = t.slot
      let info = addr lane.leases[t.index]
      let prior = slot.generation.load(moAcquire)
      if prior == LeaseClaimed:
        info.read = true
        return deferToPeer
      if prior in [LeaseEnded, LeaseClosing, LeaseOrphan]: return peerClosed
      if info.recheck:
        # A saved selector entry can survive several complete peer turns.
        # Probe under the same lock used for granting execution.
        var probe = TPollfd(fd: slot.fd.cint, events: POLLIN)
        let n = poll(addr probe, Tnfds(1), 0)
        if n == 0 or (n < 0 and errno == EINTR): return staleGrant
        info.recheck = false
      info.read = false
      info.alarm = false
      # trace: owner after preference
      discard slot.generation.fetchAnd(not 1'u64, moAcquireRelease)
      return serveLocal

  proc leaseTimeout*(t: IdleTicket, now: int64): int64 =
    ## An active borrower consumed the old idle deadline. The wake on
    ## release repairs a missing alarm. Otherwise honor the renewed deadline.
    let lane = t.endpoint.lane
    withLane lane:
      let prior = t.slot.generation.load(moAcquire)
      if prior == LeaseClaimed:
        lane.leases[t.index].alarm = true
        return -1
      if prior in [LeaseEnded, LeaseClosing, LeaseOrphan]: return -2
      let due = t.slot.deadline.load(moRelaxed)
      if due > now: return due
      discard t.slot.generation.fetchAnd(not 1'u64, moAcquireRelease)
      return 0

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

proc freeSlot(lane: ptr Lane, index: int) =
  # The owner and every borrower have relinquished this descriptor.
  let slot = addr lane.slots[index]
  slot.generation.store(0, moRelease)
  slot.taskState = nil
  slot.fd = osInvalidSocket
  slot.next = lane.free
  lane.free = index

proc retire*(ticket: var IdleTicket, graceful = false): RetireDisposition =
  ## Withdraw an enrollment. A live lease must keep the original file
  ## open until both selectors have released their interests.
  ## The first close request fixes whether the final worker must drain.
  if ticket == nil: return normalRetire
  let lane = ticket.endpoint.lane
  withLane lane:
    # Deferred retirement still needs the ticket for ownerUnregistered.
    # Borrow it under the lane lock until the disposition is final.
    let t {.cursor.} = ticket
    let slot = t.slot
    let state = slot.generation.load(moAcquire)
    when CanWaitForPeers:
      let ep {.cursor.} = t.endpoint
      if t.watched: forgetInput(lane.queue, slot.fd)
      if ep.leasing():
        let info = addr lane.leases[t.index]
        if info.queued:
          lane.unlinkMoved(slot)
          info.queued = false
        if state == LeaseClaimed:
          # trace: lease owner closing
          info.graceful = graceful
          slot.generation.store(LeaseClosing, moRelease)
          slot.taskState = nil
          let worker = addr ep.group.impl.lanes[info.worker]
          if not worker.revoked.exchange(true, moAcquireRelease):
            wakePipeSignal(worker.wakeWrite)
          return deferredLeaseRetire
        if state == LeaseClosing: return deferredLeaseRetire
        if state == LeaseEnded:
          # A helper made the close decision. An owner read, timer or
          # retirement wake can arrive first. All must apply that decision.
          result = if info.graceful: gracefulLeaseRetire else: immediateLeaseRetire
    if state == 0:
      result = transferredRetire
      lane.unlinkMoved(slot)
    lane.freeSlot(t.index)
  let retired = move(ticket)
  retired.endpoint.clients[retired.index] = nil

when CanWaitForPeers:
  proc ownerUnregistered*(ticket: var IdleTicket) =
    ## Complete a deferred retirement after removing primary interest.
    ## The last worker to detach performs the physical socket close.
    let t = move(ticket)
    let ep = t.endpoint
    let lane = ep.lane
    var closeHere = osInvalidSocket
    var drain = false
    withLane lane:
      if t.slot.generation.load(moAcquire) == LeaseClosing:
        t.slot.generation.store(LeaseOrphan, moRelease)
      else:
        assert t.slot.generation.load(moAcquire) == LeaseEnded
        closeHere = t.slot.fd
        drain = lane.leases[t.index].graceful
        lane.freeSlot(t.index)
    ep.clients[t.index] = nil
    if drain: closeHere.prepareTcpClose()
    if closeHere != osInvalidSocket: closeHere.close()

  proc checkRevocations*(ep: IdleEndpoint): bool =
    ## Consume a coalesced wake before checking active helper views.
    ep.lane.revoked.exchange(false, moAcquireRelease)

  proc needsLeaseClose*(t: IdleTicket): bool =
    ## Identify a live or terminal lease that prevents a local detach.
    t != nil and t.slot.generation.load(moAcquire) in
      [LeaseClaimed, LeaseClosing, LeaseEnded]

  proc repairLease*(t: IdleTicket): LeaseRepair =
    ## Take the owner's pending registration and deadline repairs. If a
    ## peer holds the next generation, its return queues a fresh wake.
    let lane = t.endpoint.lane
    withLane lane:
      let slot = t.slot
      let info = addr lane.leases[t.index]
      if info.queued:
        lane.unlinkMoved(slot)
        info.queued = false
      let state = slot.generation.load(moAcquire)
      if state == LeaseClaimed: return
      result.close = state == LeaseEnded
      result.read = info.read or (t.endpoint.stopped and info.recheck)
      result.alarm = info.alarm
      result.deadline = slot.deadline.load(moRelaxed)
      info.read = false
      info.alarm = false

proc stopOffering*(ep: IdleEndpoint) =
  ## Block new transfers before detaching the owner's live registrations.
  ep.stopped = true
  withLane ep.lane:
    ep.lane.accepting = false
    ep.lane.heartbeat.store(0, moRelease)

proc detach*(ep: IdleEndpoint) =
  ## Release the worker index after detaching every client.
  withLane ep.lane:
    ep.lane.attached = false

proc heartbeat*(ep: IdleEndpoint) =
  ## Timed compatibility mode only. A ready group never needs a heartbeat.
  if not ep.group.impl.readySharing:
    ep.lane.heartbeat.store(getMonoTime().ticks, moRelease)

proc nextMoved*(ep: IdleEndpoint): int =
  ## Only the owner removes entries. Release the lock before running any
  ## close callback, including those that can synchronously re-enter us.
  if not ep.lane.moved.load(moAcquire): return -1
  withLane ep.lane:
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

proc claim(p: ptr Shared, other: ptr Lane, source, index, helper: int,
           version: uint64, domain: var Domain, lease: var LeaseToken): SocketHandle =
  # One lane lock protects descriptor and completion-state lifetime. No
  # application code runs under it. A migrating owner can still win the CAS.
  let slot = addr other.slots[index]
  let fd = if p.leaseMode: slot.fd.cint else: duplicateSocket(slot.fd, 0)
  if fd < 0: return osInvalidSocket
  let due = slot.deadline.load(moAcquire)
  let now = if due != 0 or not p.readySharing: getMonoTime().ticks else: 0'i64
  var expected = version
  let target = if p.leaseMode: LeaseClaimed else: 0'u64
  # trace: lease checking
  if (due == 0 or now < due) and (p.readySharing or other.overdue(now, p.delayNs)) and
      slot.taskState != nil and slot.taskState[].load(moAcquire) == FutureStatePending and
      slot.generation.compareExchange(expected, target, moAcquireRelease, moAcquire):
    when CanWaitForPeers:
      if p.leaseMode:
        # trace: lease claimed
        other.leases[index].worker = helper
        lease = LeaseToken(source: source, index: index, version: version,
                           key: slot.key, fd: slot.fd)
    if not p.leaseMode: other.enqueueMoved(index, p.readySharing)
    domain = slot.domain
    return SocketHandle(fd)
  if not p.leaseMode: SocketHandle(fd).close()
  osInvalidSocket

when CanWaitForPeers:
  proc borrowed*(token: LeaseToken): bool {.inline.} =
    ## True for a lease token issued by a successful peer claim.
    token.version != 0

  proc stopped*(ep: IdleEndpoint, token: LeaseToken): bool =
    ## Check identity, revocation and the owner's shared task state before
    ## starting another operation on the helper.
    if ep.stopped or not token.borrowed(): return true
    let lane = addr ep.group.impl.lanes[token.source]
    withLane lane:
      let slot = addr lane.slots[token.index]
      let info = addr lane.leases[token.index]
      result = slot.key != token.key or info.version != token.version or
        info.worker != ep.number or slot.generation.load(moAcquire) != LeaseClaimed or
        slot.taskState == nil or slot.taskState[].load(moAcquire) != FutureStatePending

  proc finish*(ep: IdleEndpoint, token: sink LeaseToken, closeConnection, graceful: bool) =
    ## The helper has released all local interests and buffers. Restore
    ## eligibility without requiring the original worker to run first.
    ## A close request keeps its mode until the final selector detaches.
    let source = token.source
    let index = token.index
    let version = token.version
    let fd = token.fd
    let lane = addr ep.group.impl.lanes[source]
    var closeOrphan, drain: bool
    defer:
      if closeOrphan:
        # Both selectors are detached. Do not drain input under the lane lock.
        if drain: fd.prepareTcpClose()
        fd.close()
    withLane lane:
      let slot = addr lane.slots[index]
      let info = addr lane.leases[index]
      let state = slot.generation.load(moAcquire)
      if slot.key != token.key or slot.fd != fd or info.version != version or
          info.worker != ep.number or
          state notin [LeaseClaimed, LeaseClosing, LeaseOrphan]:
        return
      # trace: lease released
      if state == LeaseOrphan:
        # trace: lease orphan close
        closeOrphan = true
        drain = info.graceful
        lane.freeSlot(index)
        return
      if state == LeaseClosing:
        # Owner is still removing its selector registration.
        slot.generation.store(LeaseEnded, moRelease)
        return
      let ending = closeConnection or ep.stopped or slot.taskState == nil or
        slot.taskState[].load(moAcquire) != FutureStatePending
      if ending:
        info.graceful = closeConnection and graceful
        slot.generation.store(LeaseEnded, moRelease)
      else:
        info.recheck = true
        let due = if info.duration == 0: 0'i64 else: getMonoTime().ticks + info.duration
        slot.deadline.store(due, moRelaxed)
        if lane.accepting and version < LeaseEnded - 2 and
            watchInput(lane.queue, fd, slot.key, true):
          info.version = version + 2
          info.witnessed = false
          slot.generation.store(info.version, moRelease)
        else:
          # The primary selector is independent of the auxiliary hint.
          slot.generation.store(NeedsHint, moRelease)
      if not info.queued and (ending or info.read or info.alarm):
        info.queued = true
        lane.enqueueMoved(index, true)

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

  proc takeReady(p: ptr Shared, other: ptr Lane, source, helper: int,
                 domain: var Domain, lease: var LeaseToken,
                 turn: var SpareTurn): SocketHandle =
    result = osInvalidSocket
    if not tryAcquire(other.lock):
      # trace: lane contention
      if not p.progressAware or not other.retries.subscribe(helper): return
      if not tryAcquire(other.lock):
        other.retries.waitForRelease(helper)
        # trace: locked again
        return
      # trace: retry acquired
    defer: other.unlockLane()
    # Sample once, before taking a hint. An extra probe that loses its
    # surplus leaves the next hint untouched. Other helpers cannot change
    # the observation or spend credits while we hold this lock.
    let state = if p.progressAware: other.progress.snapshot() else: 0'u64
    if p.progressAware and not other.progress.stillExcess(turn, state): return
    var key: uint64
    if not nextHint(other.queue, key): return
    if not other.accepting: return
    let index = int(key mod p.capacity.uint64)
    let slot = addr other.slots[index]
    if slot.key != key: return
    var version = slot.generation.load(moAcquire)
    if version == 0 or version >= LeaseEnded: return
    if (version and 1) != 0:
      # The owner may have consumed the original bytes and rearmed before
      # we read the generation. Verify readiness *after* taking the version.
      var probe = TPollfd(fd: slot.fd.cint, events: POLLIN)
      let ready = poll(addr probe, Tnfds(1), 0)
      if ready == 0 or (ready < 0 and errno == EINTR):
        if p.progressAware and ready == 0: other.leases[index].witnessed = false
        other.renewHint(slot)
        return
      # On a hard poll error leave this wait to the ordinary selector.
      # An immediate rearm on a readable socket would wake peers in a loop.
      if ready > 0 and (probe.revents and POLLIN) != 0 and
          (probe.revents and (POLLERR or POLLHUP or POLLNVAL)) == 0:
        if p.progressAware:
          # A stale auxiliary event by itself is not evidence that this
          # generation has input. Record the wait only after poll above.
          let info = addr other.leases[index]
          assert info.version == version
          let decision = other.progress.consider(turn, info.witnessed, state)
          if decision == preferOwner:
            # A deferral ends this turn. Rearm the consumed one-shot
            # under the enrollment lock. Unread data makes it visible
            # to any spare reactor, even if this helper stops running.
            info.witnessed = true
            # trace: prefer owner
            # trace: deferred ticket
            other.renewHint(slot)
            return
          # trace: confirmed admission
        result = p.claim(other, source, index, helper, version, domain, lease)
        if result != osInvalidSocket:
          if p.progressAware: other.progress.debit(turn, state)
          return
    # A pending writer, active request, expired deadline or cancellation
    # must not keep waking every idle worker. Mark exactly this generation.
    # If the owner has advanced already, restore the watch ourselves. MOD
    # also observes bytes that arrived during the interval without a watch.
    if not slot.generation.compareExchange(version, NeedsHint, moAcquireRelease, moAcquire):
      other.renewHint(slot)

proc tryTake*(ep: IdleEndpoint, source: int, domain: var Domain,
              lease: var LeaseToken, turn: var SpareTurn): SocketHandle =
  ## Probe at most 32 entries of one peer without waiting for its lock.
  ## No slot address, version or poll result survives the unlock. A callback
  ## can retire and re-enroll the same slot before the next attempt.
  result = osInvalidSocket
  if ep.stopped: return
  let p = ep.group.impl
  let other = addr p.lanes[source]
  when CanWaitForPeers:
    if p.readySharing: return p.takeReady(other, source, ep.number, domain, lease, turn)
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
    result = p.claim(other, source, indexes[i], ep.number, versions[i], domain, lease)
    if result != osInvalidSocket:
      # Resume after the actual winner, not the end of the poll batch.
      # A replaced hot first slot must not hide another ready member.
      other.cursor = (indexes[i] + 1) mod other.highWater
      return

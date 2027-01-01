## CPS Broadcast and Watch Channels
##
## Broadcast channels provide one-to-many message distribution: every
## subscriber receives a copy of each sent message. Each receiver has its
## own per-receiver ring buffer so slow consumers don't block the sender
## or other receivers. When a receiver's buffer overflows, the oldest
## messages are dropped (lagging receiver).
##
## Watch channels hold a single "current value" that receivers can read
## at any time without blocking (borrow). Receivers can also wait for
## the value to change (recv). Every receiver sees the latest value
## regardless of how many updates they missed.
##
## Thread safety: when the MT runtime is active, channel state is protected
## by a CAS-based SpinLock (not pthread_mutex) to ensure the reactor thread
## is never blocked by a syscall. Future completions happen outside all
## locks to avoid deadlocks.
##
## Lock ordering: channel lock is always acquired before receiver locks.

import std/[options, deques]
import ../runtime
import ../private/spinlock

proc runtimeMtEnabled(): bool {.inline.} =
  let rt {.cursor.} = cast[CpsRuntime](currentRuntimePointer())
  rt != nil and rt.flavor == rfMultiThread

template withLock(lock: var SpinLock, mt: bool, body: untyped) =
  ## Execute body with conditional spinlock protection.
  ## When mt is true, acquires the lock and guarantees release via
  ## try/finally (exception-safe). When false, executes body directly.
  if mt:
    withSpinLock(lock):
      body
  else:
    body

type
  BroadcastClosed* = object of CatchableError
    ## Raised when operating on a closed broadcast or watch channel.

  ReceiverLagged* = object of CatchableError
    ## Raised when a receiver missed messages due to buffer overflow.

  ReceiverWaiters[T] = object
    first: CpsFuture[T]
    more: Deque[CpsFuture[T]]

  BroadcastReceiver*[T] = ref object
    ## Per-subscriber receiver with its own ring buffer.
    buffer: seq[T]
    head, tail, count: int
    slot: int  # Immutable once published. Zero means never registered.
    waiters: ReceiverWaiters[T]
    closed: bool
    lock: SpinLock
    mtEnabled: bool

  BroadcastSlot[T] = object
    # Links are one-based so zero is the default empty list. A free slot
    # has no receiver and uses only its next link.
    receiver: BroadcastReceiver[T]
    previous, next: int

  BroadcastChannel*[T] = ref object
    ## A broadcast channel. Messages sent are delivered to all subscribers.
    slots: seq[BroadcastSlot[T]]
    first, last, free: int
    closed: bool
    lock: SpinLock
    mtEnabled: bool
    capacity: int

  WatchReceiver*[T] = ref object
    ## A watch channel receiver. Tracks the last version seen.
    lastVersion: int
    channel: WatchChannel[T]
    waiters: Deque[CpsFuture[T]]
    lock: SpinLock
    mtEnabled: bool

  WatchChannel*[T] = ref object
    ## A watch channel holding a single current value.
    value: T
    version: int
    receivers: seq[WatchReceiver[T]]
    closed: bool
    lock: SpinLock
    mtEnabled: bool

# ============================================================
# Ring buffer helpers
# ============================================================

proc addLast[T](q: var ReceiverWaiters[T], f: sink CpsFuture[T]) {.inline.} =
  if q.first == nil: q.first = move(f)
  else: q.more.addLast(move(f))

proc popFirst[T](q: var ReceiverWaiters[T]): CpsFuture[T] {.inline.} =
  result = move(q.first)
  if q.more.len != 0:
    q.first = q.more.popFirst()

template waiting[T](q: ReceiverWaiters[T]): bool = q.first != nil
template waiting[T](q: Deque[CpsFuture[T]]): bool = q.len != 0

proc ringPush[T](rx: BroadcastReceiver[T], value: T) {.inline.} =
  ## Push value into ring buffer. Drops oldest if full.
  rx.buffer[rx.tail] = value
  inc rx.tail
  if rx.tail == rx.buffer.len: rx.tail = 0
  if rx.count == rx.buffer.len:
    # Full implies the old tail was also the old head.
    rx.head = rx.tail
  else:
    inc rx.count

proc ringPop[T](rx: BroadcastReceiver[T]): T {.inline.} =
  ## Pop oldest value from ring buffer. Caller must ensure count > 0.
  result = move rx.buffer[rx.head]
  inc rx.head
  if rx.head == rx.buffer.len: rx.head = 0
  dec rx.count

# ============================================================
# Broadcast Channel
# ============================================================

proc newBroadcast*[T](capacity: int = 16): BroadcastChannel[T] =
  ## Create a new broadcast channel. Each subscriber will have a
  ## ring buffer of the given capacity. When a receiver's buffer is
  ## full, the oldest message is dropped.
  assert capacity >= 1, "Broadcast capacity must be >= 1"
  result = BroadcastChannel[T](capacity: capacity)
  if runtimeMtEnabled():
    result.mtEnabled = true
    initSpinLock(result.lock)

proc subscribe*[T](ch: BroadcastChannel[T]): BroadcastReceiver[T] =
  ## Create a new receiver for this broadcast channel. The receiver
  ## will receive all future messages (not past ones).
  let rx = BroadcastReceiver[T](
    buffer: newSeq[T](ch.capacity),
    head: 0, tail: 0, count: 0,
    closed: false,
  )
  if ch.mtEnabled or runtimeMtEnabled():
    rx.mtEnabled = true
    initSpinLock(rx.lock)
  withLock(ch.lock, ch.mtEnabled):
    if ch.closed:
      rx.closed = true
    else:
      # Physical slots can be recycled in any order. Delivery always
      # follows registration order, including after a hole is reused.
      let id = ch.free
      if id == 0:
        ch.slots.add(BroadcastSlot[T](receiver: rx, previous: ch.last))
        rx.slot = ch.slots.len
      else:
        ch.free = ch.slots[id - 1].next
        ch.slots[id - 1] = BroadcastSlot[T](receiver: rx, previous: ch.last)
        rx.slot = id
      if ch.last == 0:
        ch.first = rx.slot
      else:
        ch.slots[ch.last - 1].next = rx.slot
      ch.last = rx.slot
  result = rx

proc finishClosed[T](rx: BroadcastReceiver[T], err: var ref BroadcastClosed,
                     message: string) =
  # The channel detached this receiver and published closed under its
  # lock. No sender can select it and no recv can append a new waiter.
  # Buffered reads remain independent of this now-private FIFO.
  var pending = move(rx.waiters)
  while waiting(pending):
    let f = pending.popFirst()
    if err == nil:
      if f.finished: continue
      err = newException(BroadcastClosed, message)
    f.fail(err)

proc unsubscribe*[T](ch: BroadcastChannel[T], rx: BroadcastReceiver[T]) =
  ## Remove a receiver from this channel. Ignore stale or foreign handles.
  if rx.isNil: return
  var removed: BroadcastReceiver[T]
  withLock(ch.lock, ch.mtEnabled):
    let id = rx.slot
    if id == 0 or id > ch.slots.len or
        cast[pointer](ch.slots[id - 1].receiver) != cast[pointer](rx):
      return
    let previous = ch.slots[id - 1].previous
    let following = ch.slots[id - 1].next
    if previous == 0: ch.first = following
    else: ch.slots[previous - 1].next = following
    if following == 0: ch.last = previous
    else: ch.slots[following - 1].previous = previous
    removed = move(ch.slots[id - 1].receiver)
    ch.slots[id - 1].previous = 0
    ch.slots[id - 1].next = ch.free
    ch.free = id
    withLock(removed.lock, removed.mtEnabled):
      removed.closed = true
  var err: ref BroadcastClosed
  removed.finishClosed(err, "Receiver unsubscribed")

type Delivery[T] = tuple[fut: CpsFuture[T], val: T]

type DeliveryBatch[T; N: static[int]] = object
  items: array[N, Delivery[T]]
  used: int
  overflow: seq[Delivery[T]]
  reserve: int

proc add[T; N: static[int]](batch: var DeliveryBatch[T, N],
                             item: sink Delivery[T]) {.inline.} =
  if batch.used < N:
    # The waiter is already claimed. Exchange with the untouched slot
    # without invoking a payload assignment hook under the channel lock.
    system.swap(batch.items[batch.used], item)
    inc batch.used
  else:
    if batch.overflow.len == 0:
      batch.overflow = newSeqOfCap[Delivery[T]](batch.reserve)
    batch.overflow.add(move(item))

proc offer[T, Q, D](waiters: var Q, value: T,
              deliveries: var D): bool {.inline.} =
  # Reserve a particular live receiver before the message or watch
  # version is consumed. A cancelled head cannot consume either.
  if not waiting(waiters): return false
  # The source still belongs to the publisher or the watch. Copy
  # before claiming, then transfer just this subscriber's snapshot.
  var snapshot = value
  while waiting(waiters):
    var waiter = waiters.popFirst()
    if waiter.tryClaimHandoff():
      deliveries.add((fut: move(waiter), val: move(snapshot)))
      return true

proc publish[T](deliveries: var seq[Delivery[T]]) =
  # The subscriber may call back into the same channel or send another
  # value. Each prior delivery owns its snapshot until publication.
  for d in deliveries.mitems:
    d.fut.completeHandoff(move(d.val))

proc publish[T; N: static[int]](batch: var DeliveryBatch[T, N]) =
  # Every selected future stays owned through the final callback.
  for i in 0 ..< batch.used:
    batch.items[i].fut.completeHandoff(move(batch.items[i].val))
  if batch.overflow.len != 0: publish(batch.overflow)

proc sendReserved[T](ch: BroadcastChannel[T], value: T, start: int) {.noinline.} =
  # Keep a bounded prefix in this call's frame. Reentrant sends have
  # independent storage. A large value uses the ordinary dynamic path.
  const count = 256 div sizeof(Delivery[T])
  when count > 0:
    var deliveries: DeliveryBatch[T, count]
  else:
    var deliveries: seq[Delivery[T]]
  try:
    withLock(ch.lock, ch.mtEnabled):
      if ch.closed:
        raise newException(BroadcastClosed, "Cannot send on closed broadcast channel")
      when count > 0:
        deliveries.reserve = max(1, min(1024 div sizeof(Delivery[T]), ch.slots.len - count))
      var id = if start != 0: start else: ch.first
      while id != 0:
        let rx {.cursor.} = ch.slots[id - 1].receiver
        withLock(rx.lock, rx.mtEnabled):
          if not offer(rx.waiters, value, deliveries):
            rx.ringPush(value)
        id = ch.slots[id - 1].next
  finally:
    publish(deliveries)

proc send*[T](ch: BroadcastChannel[T], value: T) =
  ## Send a value to all receivers in subscription order.
  # MT traversal must select every recipient under one channel lock.
  if ch.mtEnabled:
    sendReserved(ch, value, 0)
    return
  if ch.closed:
    raise newException(BroadcastClosed, "Cannot send on closed broadcast channel")
  # A current-thread publisher can buffer a prefix without preparing
  # delivery storage. Finish from the first waiting or locked receiver.
  var id = ch.first
  while id != 0:
    let rx {.cursor.} = ch.slots[id - 1].receiver
    if rx.mtEnabled or waiting(rx.waiters):
      sendReserved(ch, value, id)
      return
    rx.ringPush(value)
    id = ch.slots[id - 1].next

proc recv*[T](rx: BroadcastReceiver[T]): CpsFuture[T] =
  ## Receive the next message from the broadcast channel.
  ## If the receiver's buffer is empty, the returned future suspends
  ## until a message arrives. If the receiver is closed, fails with
  ## BroadcastClosed.
  let fut = newCpsFuture[T]()
  var fastVal: T
  var gotVal = false
  var isClosed = false
  withLock(rx.lock, rx.mtEnabled):
    if rx.count > 0:
      fastVal = rx.ringPop()
      gotVal = true
    elif rx.closed:
      isClosed = true
    else:
      if rx.mtEnabled: fut.ensureShared()
      rx.waiters.addLast(fut)
  if gotVal:
    fut.completeOwned(move fastVal)
  elif isClosed:
    fut.fail(newException(BroadcastClosed, "Broadcast channel is closed"))
  return fut

proc tryRecv*[T](rx: BroadcastReceiver[T]): Option[T] =
  ## Try to receive without blocking. Returns none if no data is buffered.
  withLock(rx.lock, rx.mtEnabled):
    if rx.count > 0:
      result = some(rx.ringPop())
    else:
      result = none(T)

proc len*[T](rx: BroadcastReceiver[T]): int =
  ## Number of items currently buffered in this receiver.
  withLock(rx.lock, rx.mtEnabled):
    result = rx.count

proc close*[T](ch: BroadcastChannel[T]) =
  ## Close the broadcast channel. All receivers are closed and
  ## their pending waiters are failed with BroadcastClosed.
  var slots: seq[BroadcastSlot[T]]
  var first: int
  withLock(ch.lock, ch.mtEnabled):
    if ch.closed: return
    ch.closed = true
    first = ch.first
    slots = move(ch.slots)
    ch.first = 0
    ch.last = 0
    ch.free = 0
    # Close every member before running the first callback. A callback
    # may try another recv or unsubscribe an as-yet-unvisited receiver.
    var id = first
    while id != 0:
      let rx {.cursor.} = slots[id - 1].receiver
      withLock(rx.lock, rx.mtEnabled):
        rx.closed = true
      id = slots[id - 1].next
  var err: ref BroadcastClosed
  var id = first
  while id != 0:
    slots[id - 1].receiver.finishClosed(err, "Broadcast channel is closed")
    id = slots[id - 1].next

# ============================================================
# Watch Channel
# ============================================================

proc newWatch*[T](initial: T): WatchChannel[T] =
  ## Create a new watch channel with an initial value.
  result = WatchChannel[T](
    value: initial,
    version: 1,  # Start at version 1 so receivers at version 0 see initial
    receivers: @[],
    closed: false,
  )
  if runtimeMtEnabled():
    result.mtEnabled = true
    initSpinLock(result.lock)

proc subscribe*[T](ch: WatchChannel[T]): WatchReceiver[T] =
  ## Create a new receiver for this watch channel.
  ## The receiver starts at version 0 so the first borrow/recv sees
  ## the initial value. Use borrow() to read immediately.
  result = WatchReceiver[T](
    lastVersion: 0,
    channel: ch,
  )
  if ch.mtEnabled:
    result.mtEnabled = true
    initSpinLock(result.lock)
  withLock(ch.lock, ch.mtEnabled):
    # A subscriber created after close can still observe the last value.
    if not ch.closed: ch.receivers.add(result)

proc send*[T](ch: WatchChannel[T], value: T) =
  ## Update the watch channel's value and wake all waiting receivers.
  var deliveries: seq[Delivery[T]]
  try:
    withLock(ch.lock, ch.mtEnabled):
      if ch.closed:
        raise newException(BroadcastClosed, "Cannot send on closed watch channel")
      ch.value = value
      inc ch.version
      for rx in ch.receivers:
        withLock(rx.lock, rx.mtEnabled):
          if offer(rx.waiters, ch.value, deliveries):
            rx.lastVersion = ch.version
  finally:
    publish(deliveries)

proc borrow*[T](rx: WatchReceiver[T]): T =
  ## Read the current value without blocking. Does not update the
  ## receiver's version tracking, so hasChanged() is not affected.
  let ch = rx.channel
  withLock(ch.lock, ch.mtEnabled):
    result = ch.value

proc hasChanged*[T](rx: WatchReceiver[T]): bool =
  ## Check if the watch channel's value has changed since the last
  ## recv() call on this receiver.
  let ch = rx.channel
  withLock(ch.lock, ch.mtEnabled):
    result = ch.version > rx.lastVersion

proc recv*[T](rx: WatchReceiver[T]): CpsFuture[T] =
  ## Wait until the watch channel's value changes, then return
  ## the new value. If the value has already changed since the
  ## last recv, returns immediately with the current value.
  let fut = newCpsFuture[T]()
  let ch = rx.channel
  var fastVal: T
  var gotVal = false
  var isClosed = false
  withLock(ch.lock, ch.mtEnabled):
    if ch.version > rx.lastVersion:
      # Value has changed since we last looked.
      fastVal = ch.value
      rx.lastVersion = ch.version
      gotVal = true
    elif ch.closed:
      isClosed = true
    else:
      withLock(rx.lock, rx.mtEnabled):
        if rx.mtEnabled: fut.ensureShared()
        rx.waiters.addLast(fut)
  if gotVal:
    fut.completeOwned(move fastVal)
  elif isClosed:
    fut.fail(newException(BroadcastClosed, "Watch channel is closed"))
  return fut

proc close*[T](ch: WatchChannel[T]) =
  ## Close the watch channel. All waiting receivers are woken
  ## with a BroadcastClosed error.
  var receivers: seq[WatchReceiver[T]]
  withLock(ch.lock, ch.mtEnabled):
    ch.closed = true
    receivers = move(ch.receivers)
  # No send or wait may enqueue after the close flag is published.
  # Detach each FIFO, then fail it outside both locks. Live receivers
  # still own their channel and can read a previously unseen value.
  var err: ref BroadcastClosed
  for rx in receivers:
    var pending: Deque[CpsFuture[T]]
    withLock(rx.lock, rx.mtEnabled):
      pending = move(rx.waiters)
    while pending.len > 0:
      let f = pending.popFirst()
      if not f.finished:
        if err == nil: err = newException(BroadcastClosed, "Watch channel is closed")
        f.fail(err)

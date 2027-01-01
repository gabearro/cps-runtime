## Bounded lock-free MPSC ring queue.
##
## Multiple producers reserve slots through one enqueue cursor. The single
## consumer owns the dequeue cursor, so consuming an item needs no CAS. Slot
## sequence numbers distinguish empty, published, and recycled generations.

import std/[atomics, math]
import ./cache_layout

type
  RingSlot[T] = object
    sequence: Atomic[int]
    value: T

  MpscRingQueue*[T] = object
    slots: ptr UncheckedArray[RingSlot[T]]
    capacity: int
    mask: int
    enqueuePos: Atomic[int]
    dequeuePos {.align(CpsCacheLineBytes).}: int

proc initMpscRingQueue*[T](q: var MpscRingQueue[T],
                           requestedCapacity: int) =
  ## Initialize a bounded queue, rounding capacity up to a power of two.
  let cap = nextPowerOfTwo(max(requestedCapacity, 2))
  q.slots = cast[ptr UncheckedArray[RingSlot[T]]](
    allocShared0(sizeof(RingSlot[T]) * cap))
  q.capacity = cap
  q.mask = cap - 1
  q.dequeuePos = 0
  q.enqueuePos.store(0, moRelaxed)
  for i in 0 ..< cap:
    q.slots[i].sequence.store(i, moRelaxed)

proc tryEnqueue*[T](q: var MpscRingQueue[T], value: var T): bool {.inline.} =
  ## Move one item into the ring, leaving ``value`` unchanged when full.
  var pos = q.enqueuePos.load(moRelaxed)
  while true:
    let slot = addr q.slots[pos and q.mask]
    let sequence = slot.sequence.load(moAcquire)
    # Compare generation distances modulo a machine word. The maximum
    # number of active slots is much smaller than the signed half-range.
    let difference = sequence -% pos
    if difference == 0:
      var expected = pos
      if q.enqueuePos.compareExchange(expected, pos +% 1,
                                      moAcquireRelease, moRelaxed):
        # No user sink may throw after reservation but before publication.
        system.swap(slot.value, value)
        slot.sequence.store(pos +% 1, moRelease)
        return true
      pos = expected
    elif difference < 0:
      return false
    else:
      pos = q.enqueuePos.load(moRelaxed)

proc tryDequeue*[T](q: var MpscRingQueue[T], value: var T): bool {.inline.} =
  ## Consume one item. This operation must only be called by the owning worker.
  let pos = q.dequeuePos
  let slot = addr q.slots[pos and q.mask]
  if slot.sequence.load(moAcquire) != pos +% 1:
    return false
  var taken: T
  q.dequeuePos = pos +% 1
  system.swap(taken, slot.value)
  slot.sequence.store(pos +% q.capacity, moRelease)
  # Finish recycling the slot before retiring any previous output.
  system.swap(value, taken)
  true

proc isEmpty*[T](q: var MpscRingQueue[T]): bool {.inline.} =
  ## Return whether the next consumer-owned slot has not been published.
  let pos = q.dequeuePos
  q.slots[pos and q.mask].sequence.load(moAcquire) != pos +% 1

proc canPark*[T](q: var MpscRingQueue[T]): bool {.inline.} =
  ## After announcing sleep, join the same modification order as the
  ## producer reservation. A reserved but unpublished slot counts as work.
  ## Only the consumer may call this, or a peer after all consumers stop.
  var expected = q.dequeuePos
  q.enqueuePos.compareExchange(expected, q.dequeuePos, moAcquireRelease, moRelaxed)

proc deinitMpscRingQueue*[T](q: var MpscRingQueue[T]) =
  ## Drain and release queue storage after all producers have stopped.
  if q.slots == nil:
    return
  var value: T
  while q.tryDequeue(value):
    discard
  deallocShared(q.slots)
  q.slots = nil
  q.capacity = 0
  q.mask = 0
  q.dequeuePos = 0
  q.enqueuePos.store(0, moRelaxed)

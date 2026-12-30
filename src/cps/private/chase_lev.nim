## Chase-Lev Work-Stealing Deque
##
## Lock-free deque for work-stealing schedulers. The owner thread pushes
## and pops from the bottom (LIFO, cache-friendly). Thief threads steal
## from the top (FIFO, fair distribution).
##
## Based on "Dynamic Circular Work-Stealing Deque" by Chase & Lev (SPAA 2005).
## Uses a fixed-size circular buffer.
##
## Memory ordering:
## - push: release fence before bottom store (makes item visible to stealers)
## - pop: seq-cst fence between bottom store and top load (linearization point)
## - steal: acquire loads + seq-cst CAS on top (linearization point)
##
## Only the winning consumer may touch the item. A thief can be delayed
## after advancing top, so the owner checks the slot itself before reuse.
## The per-slot flag publishes completion of the move back to the owner.
##
## Cache lines: `top` and `bottom` are padded to separate cache lines to
## avoid false sharing between the owner (writes `bottom`) and thieves
## (CAS on `top`).

import std/atomics
import ./cache_layout

const
  ChaseLevCapacity* = 8192  ## Fixed buffer size (power of 2)
  ChaseLevMask = ChaseLevCapacity - 1

type
  DequeStorage[T] = object
    items: array[ChaseLevCapacity, T]
    occupied: array[ChaseLevCapacity, Atomic[bool]]

  ChaseLevDeque*[T] = object
    buffer: ptr DequeStorage[T]
    top: Atomic[int64]  ## Thieves CAS here
    bottom {.align(CpsCacheLineBytes).}: Atomic[int64]  ## Owner pushes/pops here

proc initChaseLevDeque*[T](d: var ChaseLevDeque[T]) =
  ## Initialize the deque. Allocates a zero-initialized shared buffer.
  d.buffer = cast[ptr DequeStorage[T]](allocShared0(sizeof(DequeStorage[T])))
  d.top.store(0, moRelaxed)
  d.bottom.store(0, moRelaxed)

proc destroyChaseLevDeque*[T](d: var ChaseLevDeque[T]) =
  ## Free the buffer. Caller must drain all live items first (see scheduler
  ## shutdown) so no ref-counted values are leaked.
  if d.buffer != nil:
    deallocShared(d.buffer)
    d.buffer = nil

proc push*[T](d: var ChaseLevDeque[T], item: var T): bool {.inline, discardable.} =
  ## Owner: move an item to the bottom, leaving it unchanged when full.
  let b = d.bottom.load(moRelaxed)
  let slot = b and ChaseLevMask
  # The next slot is busy when full, or when a thief claimed the old
  # value but has not yet finished taking it. Never wait for a thief.
  if d.buffer.occupied[slot].load(moAcquire): return false
  d.buffer.items[slot] = move(item)
  d.buffer.occupied[slot].store(true, moRelaxed)
  fence(moRelease)
  d.bottom.store(b + 1, moRelaxed)
  result = true

proc takeSlot[T](d: var ChaseLevDeque[T], index: int64): T {.inline.} =
  let slot = index and ChaseLevMask
  result = move(d.buffer.items[slot])
  d.buffer.occupied[slot].store(false, moRelease)

proc pop*[T](d: var ChaseLevDeque[T]): T {.inline.} =
  ## Owner: pop from the bottom. Returns default(T) if empty.
  # Only this thread can add work. An empty owner snapshot needs no
  # bottom write or fence. Keep the full protocol for any possible item.
  let endPos = d.bottom.load(moRelaxed)
  if endPos == d.top.load(moRelaxed): return default(T)
  let b = endPos - 1
  d.bottom.store(b, moRelaxed)
  fence(moSequentiallyConsistent)
  let t = d.top.load(moRelaxed)
  if t >= b:
    # Empty, or racing with thieves for the last item.
    d.bottom.store(b + 1, moRelaxed)
    if t > b: return default(T)
    var expected = t
    if not d.top.compareExchange(expected, t + 1, moSequentiallyConsistent, moRelaxed):
      return default(T)
  result = d.takeSlot(b)

proc steal*[T](d: var ChaseLevDeque[T]): T {.inline.} =
  ## Thief: steal from the top. Returns default(T) if empty or lost CAS race.
  let t = d.top.load(moAcquire)
  if t >= d.bottom.load(moAcquire): return default(T)
  fence(moSequentiallyConsistent)
  let b = d.bottom.load(moAcquire)
  if t < b:
    var expected = t
    if d.top.compareExchange(expected, t + 1, moSequentiallyConsistent, moRelaxed):
      result = d.takeSlot(t)

proc claimOldest*[T](d: var ChaseLevDeque[T]): T {.inline.} =
  ## FIFO discipline for a producer that appends while all consumers,
  ## including the owner, claim the oldest entry. Do not mix with pop()
  ## until all consumers have stopped. The published end then only grows.
  ## The acquire reads the producer's release publication. The CAS
  ## selects one reader and takeSlot releases the storage for reuse.
  let t = d.top.load(moRelaxed)
  if t >= d.bottom.load(moAcquire): return default(T)
  var expected = t
  if d.top.compareExchange(expected, t + 1, moRelaxed, moRelaxed):
    result = d.takeSlot(t)

proc drainAll*[T](d: var ChaseLevDeque[T]) =
  ## Owner: pop and destroy all remaining items. Call during shutdown
  ## after all thieves have stopped, to properly release ref counts
  ## for any items left in the buffer.
  # No thieves remain. Use the indices, since default(T) can be a
  # queued value. Retire each slot before running its destructor.
  while true:
    let bottom = d.bottom.load(moRelaxed)
    if bottom <= d.top.load(moRelaxed): break
    d.bottom.store(bottom - 1, moRelaxed)
    discard d.takeSlot(bottom - 1)

proc isEmpty*[T](d: var ChaseLevDeque[T]): bool {.inline.} =
  ## Approximate emptiness check (may be stale immediately).
  d.bottom.load(moRelaxed) <= d.top.load(moRelaxed)

proc len*[T](d: var ChaseLevDeque[T]): int {.inline.} =
  ## Approximate length (may be stale immediately).
  let b = d.bottom.load(moRelaxed)
  let t = d.top.load(moRelaxed)
  result = max(0, int(b - t))

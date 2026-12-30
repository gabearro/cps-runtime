## Park a helper that found a readable auxiliary queue locked. The hint
## remains in the kernel. A worker can still poll its own selector and
## the other queues. All records and wake pipes live as long as the group.
import std/[atomics, nativesockets]
from ./platform import wakePipeSignal

const
  Clear = 0'u8
  Checking = 1'u8
  Waiting = 2'u8

type
  RetrySlot* = object
    state: Atomic[uint8]
    signal*: SocketHandle
    queue*: cint
  LaneRetries* = object
    requested: Atomic[bool]
    count: int
    slots*: ptr UncheckedArray[RetrySlot]

proc initRetries*(r: var LaneRetries, workers: int) =
  ## Allocate one native subscription per helper before opening the group.
  r.count = workers
  r.slots = cast[ptr UncheckedArray[RetrySlot]](allocShared0(workers * sizeof(RetrySlot)))

proc freeRetries*(r: var LaneRetries) =
  ## Release the subscriptions after the last group handle is gone.
  if r.slots != nil: deallocShared(r.slots)

proc input*(slot: ptr RetrySlot): cint {.inline.} =
  ## Omit only the busy source from the helper's next poll.
  if slot.state.load(moAcquire) == Waiting: -1.cint else: slot.queue

proc subscribe*(r: var LaneRetries, helper: int): bool {.inline.} =
  ## A helper only registers itself. Never replace a pending wake.
  let s = addr r.slots[helper]
  if s.state.load(moAcquire) != Clear: return false
  s.state.store(Checking, moRelease)
  # This exchange and the one AFTER unlock order publication with
  # release even when there was no waiter in the preceding turn. If the
  # release won, the mandatory second try sees it or a later lock holder.
  discard r.requested.exchange(true, moAcquireRelease)
  true

proc waitForRelease*(r: var LaneRetries, helper: int) {.inline.} =
  ## If the unlock cleared Checking first, the reactor remains eligible
  ## for another turn and there is no wake to wait for.
  var checking = Checking
  discard r.slots[helper].state.compareExchange(checking, Waiting, moAcquireRelease, moAcquire)

proc notify(r: var LaneRetries) {.noinline.} =
  for i in 0 ..< r.count:
    let s = addr r.slots[i]
    if s.state.load(moAcquire) != Clear and
        s.state.exchange(Clear, moAcquireRelease) == Waiting:
      # trace: notify retry
      wakePipeSignal(s.signal)

proc afterRelease*(r: var LaneRetries) {.inline.} =
  ## Only the progress policy allocates slots. Scan on contention only.
  ## The lane is unlocked before touching any pipe.
  if r.slots != nil and r.requested.exchange(false, moAcquireRelease):
    r.notify()

## Simulate two producers interrupted between reservation and publication.
## The queue must preserve FIFO and the original nodes in either link order.
import std/[atomics, importutils]
import cps/private/[mpsc_queue, mpsc_ring]

type
  Queue = MpscQueue[int]
  Node = ptr MpscNode[int]

proc reserve(q: var Queue, item: Node): Node =
  # Split the two operations in enqueue without runtime test hooks.
  privateAccess(MpscQueue)
  cast[Node](q.tail.exchange(cast[pointer](item), moAcquireRelease))

proc publish(previous, item: Node) =
  privateAccess(MpscNode)
  previous.next.store(cast[pointer](item), moRelease)

proc gap(prefix, reverse: bool) =
  var q: Queue
  q.initMpscQueue()
  var items: array[4, Node]
  let first = if prefix: 0 else: 1
  for i in first .. items.high:
    var payload = i
    items[i] = allocNode(payload)
  if prefix: q.enqueue(items[0])
  let a = q.reserve(items[1])
  let b = q.reserve(items[2])
  doAssert not q.canPark()
  q.enqueue(items[3])
  doAssert q.hasPending() and q.dequeue() == nil
  if reverse: publish(b, items[2])
  else: publish(a, items[1])
  if prefix and not reverse:
    # Only the node preceding the published link is safe to reuse.
    let item = q.dequeue()
    doAssert item == items[0] and takePayload(item) == 0
    freeNode(item)
  doAssert q.hasPending() and q.dequeue() == nil
  if reverse: publish(a, items[1])
  else: publish(b, items[2])
  for i in (if prefix and reverse: 0 else: 1) .. items.high:
    let item = q.dequeue()
    doAssert item == items[i] and takePayload(item) == i
    freeNode(item)
  doAssert q.isEmpty() and not q.hasPending() and q.dequeue() == nil
  doAssert q.canPark()

for prefix in [false, true]:
  for reverse in [false, true]:
    gap(prefix, reverse)
echo "PASS: simultaneous MPSC reservations preserve FIFO across publication gaps"

block reservedRingSlot:
  privateAccess(MpscRingQueue)
  var ring: MpscRingQueue[int]
  ring.initMpscRingQueue(2)
  doAssert ring.canPark()
  # Interrupt a producer after taking the slot, before writing the value.
  var expected = 0
  doAssert ring.enqueuePos.compareExchange(expected, 1, moAcquireRelease, moRelaxed)
  doAssert ring.isEmpty() and not ring.canPark()
  privateAccess(typeof(ring.slots[0]))
  ring.slots[0].value = 7
  ring.slots[0].sequence.store(1, moRelease)
  doAssert not ring.canPark()
  var item: int
  doAssert ring.tryDequeue(item) and item == 7
  doAssert ring.canPark()
  ring.deinitMpscRingQueue()

const Rounds = 4096
type Race = object
  queue: Queue
  ring: MpscRingQueue[int]
  node: MpscNode[int]
  start, done: Atomic[int]
  parked: Atomic[bool]
  notified: bool

proc post(r: ptr Race) {.thread.} =
  for i in 1 .. Rounds:
    while r.start.load(moAcquire) < i: discard
    if (i and 1) == 0:
      r.queue.enqueue(addr r.node)
    else:
      var value = i
      doAssert r.ring.tryEnqueue(value)
    r.notified = r.parked.load(moAcquire)
    r.done.store(i, moRelease)

block eitherSeesWorkOrGetsWoken:
  var r: Race
  r.queue.initMpscQueue()
  r.ring.initMpscRingQueue(2)
  var producer: Thread[ptr Race]
  createThread(producer, post, addr r)
  for i in 1 .. Rounds:
    r.parked.store(false, moRelease)
    r.start.store(i, moRelease)
    r.parked.store(true, moRelease)
    let sleepAllowed = r.ring.canPark() and r.queue.canPark()
    while r.done.load(moAcquire) < i: discard
    doAssert not sleepAllowed or r.notified
    if (i and 1) == 0:
      doAssert r.queue.dequeue() == addr r.node
    else:
      var got: int
      doAssert r.ring.tryDequeue(got) and got == i
  joinThread(producer)
  r.ring.deinitMpscRingQueue()
echo "PASS queue reservations and worker park handoff"

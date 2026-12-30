## Simulate two producers interrupted between reservation and publication.
## The queue must preserve FIFO and the original nodes in either link order.
import std/[atomics, importutils]
import cps/private/[mpsc_queue, mpsc_ring]

type
  Queue = MpscQueue[int]
  Node = ptr MpscNode[int]

proc reserve(q: var Queue, item: Node): ptr Atomic[pointer] =
  # Split the two operations in enqueue without runtime test hooks.
  privateAccess(MpscQueue)
  privateAccess(MpscNode)
  cast[ptr Atomic[pointer]](q.tail.exchange(cast[pointer](addr item.next), moAcquireRelease))

proc publish(previous: ptr Atomic[pointer], item: Node) =
  previous[].store(cast[pointer](item), moRelease)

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

proc publishedPrefix(count: int, intrusive: bool) =
  var q: MpscQueue[int]
  q.initMpscQueue()
  for i in 1 .. count:
    var j = i
    q.enqueue(allocNode(j))

  var x = count + 1
  var y = count + 2
  let next = allocNode(x)
  let final = allocNode(y)
  let waiting = q.reserve(next)
  # Delay a second publication too. Exercise consecutive publishing gaps.
  let last = q.reserve(final)
  var ticket = 0
  for i in 1 .. count:
    doAssert not q.isEmpty() and q.hasPending() and not q.canPark()
    doAssert q.tryTake(ticket) and ticket == i
  doAssert not q.tryTake(ticket) and q.isEmpty()
  doAssert q.hasPending() and not q.canPark()
  publish(waiting, next)
  doAssert not q.isEmpty() and q.tryTake(ticket) and ticket == count + 1
  doAssert q.isEmpty() and not q.tryTake(ticket) and not q.canPark()
  publish(last, final)
  doAssert q.canDequeue()
  if intrusive:
    let n = q.dequeue()
    doAssert n == final and takePayload(n) == count + 2
    freeNode(n)
  else:
    doAssert q.tryTake(ticket) and ticket == count + 2
  doAssert q.isEmpty() and not q.hasPending() and q.canPark()
  doAssert not q.tryTake(ticket) and q.dequeue() == nil
  # The same queue must be reusable after returning to rest.
  for i in 1 .. 4:
    var j = i
    q.enqueue(allocNode(j))
    doAssert q.tryTake(ticket) and ticket == i and q.canPark()

for n in [1, 2, 31, 32, 63, 64, 65, 1024]:
  for intrusive in [true, false]: publishedPrefix(n, intrusive)
echo "PASS: published prefixes survive two younger reservation gaps"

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

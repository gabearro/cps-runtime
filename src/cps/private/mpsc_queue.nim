## Intrusive multi-producer, single-consumer queue.
##
## Producers reserve their position with a single tail exchange and
## publish their link with a release store, as in Vyukov's MPSC queue.
## https://www.1024cores.net/home/lock-free-algorithms/queues/intrusive-mpsc-node-based-queue
##
## Only the consumer may remove nodes. It keeps the oldest reachable
## node in the sentinel link. The sentinel is never appended behind a producer.
## Node removal waits for any producer that still needs to link it.
## Payload delivery can proceed as soon as the head is published.
## Never move the initialized queue or enqueue a node twice.
##
## Nodes use the process heap. Their owners must preserve the lifetime
## and release affinity of managed payloads across the handoff.

import std/atomics
import ./cache_layout

type
  CrossThreadCallback* = proc() {.closure, gcsafe.}

  MpscNode*[T] = object
    next: Atomic[pointer]     ## ptr MpscNode[T] (or nil)
    payload*: T

  MpscQueue*[T] = object
    # Tail points at the link a producer must fill. The sentinel needs
    # only a link, never a payload. Keep both consumer fields together.
    stub: Atomic[pointer]
    linkOnly: bool  # consumer only, head payload already delivered
    tail {.align(CpsCacheLineBytes).}: Atomic[pointer]

# -- Private atomic helpers (reduce cast noise) --

proc loadNext[T](node: ptr MpscNode[T]): ptr MpscNode[T] {.inline.} =
  cast[ptr MpscNode[T]](node.next.load(moAcquire))

proc loadHead[T](q: var MpscQueue[T]): ptr MpscNode[T] {.inline.} =
  cast[ptr MpscNode[T]](q.stub.load(moAcquire))

proc storeHead[T](q: var MpscQueue[T], node: ptr MpscNode[T]) {.inline.} =
  q.stub.store(cast[pointer](node), moRelease)

proc loadTail[T](q: var MpscQueue[T]): pointer {.inline.} =
  q.tail.load(moAcquire)

# -- Public API --

proc initMpscQueue*[T](q: var MpscQueue[T]) =
  ## The queue must be at its final address before initialization.
  q.linkOnly = false
  q.stub.store(nil, moRelaxed)
  q.tail.store(cast[pointer](addr q.stub), moRelaxed)

proc isInitialized*[T](q: var MpscQueue[T]): bool {.inline.} =
  ## May be called by a producer. Only the atomic tail is shared here.
  q.tail.load(moRelaxed) != nil

proc enqueue*[T](q: var MpscQueue[T], node: ptr MpscNode[T]) =
  ## Producer: enqueue a node. Lock-free, wait-free for producers.
  node.next.store(nil, moRelaxed)
  let previous = cast[ptr Atomic[pointer]](
    q.tail.exchange(cast[pointer](addr node.next), moAcquireRelease))
  previous[].store(cast[pointer](node), moRelease)

# Producers may exit before the receiver drains the queue. As with the
# runtime's callback nodes, use storage independent of thread allocators.
proc allocStorage(count, size: csize_t): pointer {.importc: "calloc", header: "<stdlib.h>".}
proc freeStorage(p: pointer) {.importc: "free", header: "<stdlib.h>".}

proc allocMessage*[T](_: typedesc[T]): ptr T {.inline.} =
  ## Allocate zeroed, unmanaged message storage. A sender can exit as
  ## soon as the receiver owns the message.
  result = cast[ptr T](allocStorage(1, sizeof(T).csize_t))
  if result == nil:
    raise newException(OutOfMemDefect, "Cannot allocate a CPS queue message")

proc freeMessage*[T](p: ptr T) {.inline.} =
  ## The consumer must first move or release any managed payload.
  freeStorage(p)

proc allocNode*[T](val: var T): ptr MpscNode[T] =
  ## Allocate and initialize a queue node with the given payload.
  result = allocMessage(MpscNode[T])
  result.next.store(nil, moRelaxed)
  result.payload = move(val)

proc takePayload*[T](node: ptr MpscNode[T]): T {.inline.} =
  ## Move the payload out before releasing the raw shared node.
  result = move(node.payload)

proc freeNode*[T](node: ptr MpscNode[T]) =
  ## Free a dequeued node. Must be called after extracting the payload.
  freeMessage(node)

proc detachLast[T](q: var MpscQueue[T], head: ptr MpscNode[T]): ptr MpscNode[T] {.noinline.} =
  # The consumer cannot detach a node still needed by a producer.
  # Avoid writing the tail at all while a successor is being linked.
  if loadTail(q) != cast[pointer](addr head.next): return nil
  # Clear the slot before a producer can acquire the sentinel. On
  # success a new producer can link immediately, even before our return.
  q.stub.store(nil, moRelaxed)
  var expected = cast[pointer](addr head.next)
  if q.tail.compareExchange(expected, cast[pointer](addr q.stub),
                            moAcquireRelease, moRelaxed):
    return head
  # A producer reserved a successor. Only this consumer can reset the
  # tail to the sentinel, so restoring the first link is still safe.
  let following = loadNext(head)
  if following == nil:
    q.storeHead(head)
    return nil
  q.storeHead(following)
  return head

proc front[T](q: var MpscQueue[T]): ptr MpscNode[T] {.inline.} =
  result = q.loadHead()
  if result != nil and unlikely(q.linkOnly):
    let retired = result
    result = loadNext(retired)
    if result != nil:
      # The producer's release store was its last access to retired.
      # Only tryTake can leave an allocated node in this state.
      q.storeHead(result)
      q.linkOnly = false
      freeNode(retired)

proc detachHead[T](q: var MpscQueue[T], head: ptr MpscNode[T]): ptr MpscNode[T] {.inline.} =
  let following = loadNext(head)
  if following == nil: return detachLast(q, head)
  q.storeHead(following)
  return head

proc dequeue*[T](q: var MpscQueue[T]): ptr MpscNode[T] {.inline.} =
  ## Return the original node only after no producer can still link it.
  ## Nil means empty or an outstanding link. The consumer may retry later.
  let head = q.front()
  if head != nil: result = q.detachHead(head)

proc tryTake*[T](q: var MpscQueue[T], value: var T): bool {.inline.} =
  ## Consume a payload from a queue of allocNode messages. The queue
  ## frees the storage. The next producer touches only the link, so its
  ## reservation cannot hold up an older, fully published message.
  let head = q.front()
  if head == nil: return false
  if unlikely(q.detachHead(head) == nil):
    # A younger producer reserved the tail. Leave the node alive until
    # its link is published. There can be at most one such node.
    q.linkOnly = true
    value = takePayload(head)
  else:
    value = takePayload(head)
    freeNode(head)
  true

proc availableHead[T](q: var MpscQueue[T]): ptr MpscNode[T] {.inline.} =
  result = q.loadHead()
  if result != nil and unlikely(q.linkOnly): result = loadNext(result)

proc isEmpty*[T](q: var MpscQueue[T]): bool {.inline.} =
  ## Advisory consumer probe. A first producer may still be linking.
  q.availableHead() == nil

proc canDequeue*[T](q: var MpscQueue[T]): bool {.inline.} =
  ## Owner-only hint for node removal. A producer which already
  ## reserved the next link can still be writing into the first node.
  ## A worker must use canPark before sleeping. Use hasPending to
  ## include incomplete reservations when checking for outstanding work.
  let head = q.availableHead()
  head != nil and (loadNext(head) != nil or loadTail(q) == cast[pointer](addr head.next))

proc canPark*[T](q: var MpscQueue[T]): bool {.inline.} =
  ## Publish the preceding park announcement to the next producer exchange.
  ## Fail if a reservation already moved the tail, even before its link.
  let sentinel = cast[pointer](addr q.stub)
  var expected = sentinel
  q.tail.compareExchange(expected, sentinel, moAcquireRelease, moRelaxed)

proc hasPending*[T](q: var MpscQueue[T]): bool {.inline.} =
  ## Includes a producer that reserved a position but has yet to link it.
  ## Only a successful singleton detach can reset the tail to the stub.
  loadTail(q) != cast[pointer](addr q.stub)

proc discardAll*[T](q: var MpscQueue[T]) =
  ## Drain and free all pending nodes without processing payloads.
  while true:
    let node = dequeue(q)
    if node == nil: break
    var payload {.used.} = takePayload(node)
    freeNode(node)

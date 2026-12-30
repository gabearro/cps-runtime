# Idle TCP handoff

A busy or descheduled worker can leave many ready sockets waiting while
its peers make progress. Services that can start a fresh handler between
messages can give peers a way to serve the next request. The normal TCP
API keeps sockets on their original reactor.

## When to enable it

Use one group for one plain TCP service with interchangeable workers.
Each worker must be able to handle the next message using only the
socket, the new request and its own service configuration. The service
must own the socket exclusively and close it through the stream API.
Keep TLS sessions, connection-bound authentication, streaming sessions
and protocols with connection-local state on their original worker.
Transfer is opt-in and requires POSIX.

Each enrolled socket uses a shared slot and promotes its waiting task to
shared completion state. The original owner and a helper compete for one
version of the wait. A permanent transfer needs a spare descriptor and
starts a fresh handler. An execution lease keeps the original descriptor
and lets a helper work on it temporarily. Measure the costs of auxiliary
notifications, ownership checks and handler setup on your workload.

## Sharing on readiness

On Linux with the native epoll selector, construct one
`newReadyTcpGroup(workers, slotsPerWorker = 1024)` for the whole service.
Use at least two workers. On each MT I/O shard open its own
`let worker = group.openIdleTcpWorker(index)`. Configure that handle once.

```nim
worker.watchReadyTcp(
  maxBatch = 1,
  available = proc(): bool = hasRoom(),
  accept = proc(client: TcpStream) =
    discard worker.enrollIdleTcp(client)
    startClient(client)
)
```

Install the watch on **every** participating reactor. Even a worker
that only offers sockets needs the watch to close its old descriptors
after a peer has consumed the input. It can always return false from
`hasRoom`. Changes in capacity do not require reinstalling the watch.

Here `hasRoom` is a nonthrowing read of local capacity. The application
provides `startClient`, which takes responsibility for the stream and
its task. Enroll ordinary accepted streams the same way. An enrollment
that returns false leaves the stream on this reactor. Await
`client.waitAtMessageBoundary()` only at a clean protocol boundary.
Close the worker on this reactor before teardown. Stop every shard.

One service per MT reactor can extend the blocking wait. When the worker
is about to park, the scheduler waits on its own selector and the other
lanes' read queues together. Local I/O, posted work, due timers and nested
synchronous waits take priority. Among ready lanes the worker rotates its
starting position. The recipient checks capacity before each claim and
calls the handler outside the lock. A turn ends on a miss, exhaustion of
the selected budget (1 through 16), the end of the time slice or shutdown.
The existing reactor time slice bounds additional work between callbacks.
No elapsed time, timer or owner heartbeat triggers a transfer. The owner
can be healthy, busy, or paused before or after selecting the socket.

Each lane keeps one auxiliary epoll queue and a nonblocking wake pipe
until the group is released. Each socket gets a one-shot read hint with
an enrollment key. A helper checks the key, snapshots the wait version,
then verifies current input before claiming it. If the owner already
started work, the helper suppresses further hints for that wait. Either
the next offer or the racing helper restores the watch. The ordinary
selector remains armed on the owner. A failed duplicate leaves this wait
local. The original worker is notified of successful claims even if the
new handler consumes all the input before the original worker wakes.
Retirement is bounded and coalesced.

Embedders with their own polling policy may use `takeIdleTcpBatch` to
inspect a single peer per call and start each returned stream before
requesting another. Without a watch, arrange to poll every endpoint,
including workers that only offer sockets. A zero budget performs only
local cleanup. Repeat on later turns to drain a backlog. A sleeping
owner cannot rely on its original read callback when a peer has already
consumed the bytes.

## Execution leases

On Linux with native epoll, use `newLeaseTcpGroup(workers, slotsPerWorker)`
in place of `newReadyTcpGroup` to lend execution to a peer. This mode is
experimental. Install `watchReadyTcp` on every worker before enrolling
any stream. The watch delivers revocation even when the worker cannot
accept more clients. An unwatched helper cannot receive a lease.

For each socket accepted normally, enroll it and run its usual local
handler. The worker's `accept` callback receives a temporary `TcpStream`
view for a successful peer claim. Keep the view and all its callbacks
on that helper. Use the helper's parser and application state. Neither
the original task nor any of its managed objects moves between reactors,
including with AtomicARC. Never close the borrowed descriptor directly,
replace its registration, or enroll the view again.

Keep the issuing event loop bound for the entire operation. A nested
runtime on the same thread can have a different selector. Lease checks,
cancellation registration, return and close reject a different bound
loop. These checks do not make a view safe to pass across threads.

* If the handler finishes inline, check `client.leaseStopped()` before
  sending output. Call `client.returnLease()` only at an empty message
  boundary after every write has completed. The view then stays closed.
  A subsequent message can reach a helper while the owner is still paused.
* If parsing, application work or a write suspends, keep the view on
  this helper until service finishes. Install a local cancellation hook
  with `client.setLeaseCancellation`. It can run during registration
  if cancellation has already arrived. Keep any borrowed buffers alive
  until the underlying operation settles. Do not retain request data
  in an unowned pointer across callbacks.
* To end the connection, call `client.close()` or
  `client.closeImmediately()` instead of returning the lease. A stopped
  owner or helper revokes any active loans. The last participant releases
  the descriptor after both reactors remove their interests.

The primary read watch remains on the owner. If a selected read fires
during a lease, the owner defers and restores its own interest after
the helper finishes. A delayed notification must still have current
input before it can enter the handler. An idle deadline stops applying
when the helper claims the message. Returning the lease renews it.
The helper is responsible for any timeouts inside the message.

A helper discovers input through the auxiliary queue. It cannot run the
owner's pending callbacks. Owner cleanup, application cancellation that
has not reached the helper, and recovery after an unsuccessful rearm
can all require another owner turn. Backpressure can still require a
separate write descriptor. See the [slot model and tests](../verification/placement/IdleLease.md)
for the progress assumptions.

### Preferring the owner

Use `newProgressTcpGroup(workers, slotsPerWorker)` in place of
`newLeaseTcpGroup` to try owner preference. Both return a
`LeaseTcpGroup` and use the same stream lifetime and cancellation rules.
The eager policy tries to serve eligible input on first observation.
The progress policy normally leaves it to the owner for one spare turn.

Each reactor publishes its selected batch number, remaining entry count
and whether it is dispatching an entry. A spare reactor can proceed if
two separate turns saw the same sample with more entries than the owner
and the helpers have already accounted for. The count includes the
current entry. It can include unrelated work, stale notifications and
local I/O. It cannot tell whether the worker is running on a CPU.

Even a worker with no published batch may be delayed. On the first
deferral, the helper records that this exact clean wait had input,
rearms the auxiliary one-shot and ends its turn. Another spare turn
can claim the same still-readable wait even if other sockets have made
progress. The kernel can deliver the rearmed hint to any helper without
another packet. A failed renewal leaves the primary registration in
place. The owner must then service the socket and offer it again.

If a ready queue's lock is busy, the helper subscribes to an unlock
and retries once. On another miss the helper omits that queue from
its next wait. Local events and other peers remain visible. Unlocking
restores the queue and signals a helper that could already be waiting.
An interrupted holder must still complete the unlock and wake. This
policy uses one extra native record per worker pair and an atomic
exchange on each lane unlock. It reuses the existing wake pipes.

Choose `maxBatch = 1` for one claim per turn. With a larger limit,
extra claims require a persistent selected backlog. Helpers share the
allowance and reserve one selected entry for its owner. After each
callback they check capacity, local work, due timers, selector input,
the existing reactor time slice and the latest observation. The batch
limit is a ceiling. No delay or heartbeat decides when to intervene.
Manual polling still requires the caller to check capacity and break
the iterator for other work. See the [progress model](../verification/placement/LeaseProgress.md)
for assumptions and regression tests.

## Periodic compatibility API

1. Import `cps/io/tcp` and construct `newIdleTcpGroup(workers)` once
   before launching the workers. Use at least two workers. By default
   the group reserves 1,024 slots per worker and uses a 12 ms heartbeat
   threshold. Keep the handle stable while the workers join.
2. On each reactor call `group.openIdleTcpWorker(index)` with a distinct
   zero-based index. Keep this worker handle on that reactor.
3. Call `worker.enrollIdleTcp(client)` when accepting a fresh stream.
   A false result leaves it on the ordinary path. Only a void CPS task
   awaiting `client.waitAtMessageBoundary(timeoutMs)` or a participating
   protocol driver can offer the stream. An ordinary wait, partial input,
   handler suspension or write wait never offers it.
4. Call `worker.takeIdleTcp(accept = hasCapacity)` periodically from each
   reactor. Use an interval shorter than the threshold. This reports local
   progress and retires old descriptors even if capacity is exhausted.
   On a non-nil result the caller owns a new stream. Handle it as a new
   connection, including enrollment if another transfer is desired.
5. On shutdown call `worker.close()` on its own reactor before closing
   the event loop. Drain or cancel the live tasks on **every** worker.
   Each successfully transferred socket now belongs to its recipient.

Declare a message boundary only after all request bytes have been consumed,
the previous response has finished writing, and the input buffer is empty.
Do not access the stream during this wait. A successful transfer closes the
original stream and its waiter sees `ConnectionClosedError`. End that task.
The new worker owns all subsequent messages on the connection. Cancelling
the old task after the transfer cannot cancel the new worker's task.

## How ownership changes

The owner publishes a fresh generation after arming a clean wait. Before
local service it withdraws that generation. A late writer also withdraws
the offer or fails if a peer has won. In periodic mode a peer probes up to
32 slots on one overdue worker and `takeIdleTcp` takes at most one readable
socket. In both modes the peer duplicates the descriptor with close-on-exec
and checks the deadline, task state and generation. A failed duplicate leaves the original
registration untouched. The slot lock protects descriptor and completion
state lifetimes. No application callback runs under it.

Only the winner of the generation change can begin service. Prior
cancellation is visible from the task's atomic state even while its cleanup
callback is queued. A concurrent cancellation can overlap a successful
claim. The original owner unregisters the old descriptor and closes it
without draining or shutting down the shared socket. No managed reference
or continuation moves to the peer.

If a whole host pauses, the only eligible worker is at capacity, or a worker
blocks inside the current handler, this facility provides no time bound.
See the [checked model and native tests](../verification/README.md#an-interrupted-owner).

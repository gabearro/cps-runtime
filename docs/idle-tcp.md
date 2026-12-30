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

The trade-off is periodic probes, one shared slot per enrolled socket,
promotion of its waiting task to shared completion state and an atomic
operation when the owner resumes service. A successful transfer needs a
spare descriptor and starts a fresh handler. A healthy but temporarily
late worker can also miss a heartbeat. Choose the stall threshold and
probe interval based on measurements for the service.

## Lifecycle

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
the offer or fails if a peer has won. A peer can probe up to 32 slots
on one overdue worker and take at most one readable socket per call. The
peer duplicates the descriptor with close-on-exec and checks the deadline,
heartbeat, task state and generation. A failed duplicate leaves the original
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

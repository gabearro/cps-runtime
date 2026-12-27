# Runtime developer guide

The runtime is small on purpose. Continuations carry control flow, futures carry
completion, and an event loop decides when suspended work runs again. The
multi-threaded layers build on those pieces instead of introducing a second
async model.

## Source layout

| Path | Responsibility |
| --- | --- |
| `cps/runtime` | Continuations, futures, runtime handles, cancellation, callbacks |
| `cps/transform` | Compile-time CPS transformation and `await` lowering |
| `cps/eventloop` | Ready queue, timers, selector registration, synchronous runner |
| `cps/reactorpool` | Isolated event-loop threads for shard-owned services |
| `cps/mt` | Work-stealing runtime and blocking-task integration |
| `cps/concurrency` | Channels, task groups, synchronization, and signals |
| `cps/io` | TCP, UDP, Unix sockets, files, DNS, buffering, and timeouts |
| `cps/private` | Platform adapters and internal concurrent data structures |

## Execution model

A `{.cps.}` procedure with suspension points becomes a continuation state
machine. When a future is ready, `await` reads it in the current step. A
pending future gets a callback that retains the frame and resumes it on
completion. The compiler builds that closure only when the step suspends.

The generated dispatcher follows local branches in a loop. Each entry
checks the output's owner. Each step still observes completion, including
promotion to shared mode and cancellation by the preceding step. The
compiler only emits permit acceptance at possible destinations of an await.

For a longer sequence of steps, the dispatcher checks ownership once
per activation. While the output remains local and pending, a step
needs just its state byte. Sharing the output changes this byte before
publishing the shared state. Every subsequent step checks the shared
result. A new activation always resolves ownership again.

A private wait marks the frame suspended before registering it. Registration
may run the callback immediately. On acceptance the callback owns the next
step, even if another dispatcher already queued it. On a declined wait or
a registration error, control stays with the registering step. Cancellation
after a grant returns the unused permit when the queued step runs. If a
cancellation observer already ran the defers, that step clears its entry
and stops without running the body or cleanup a second time.

An ordinary call to a procedure returning `CpsFuture[T]` or
`CpsVoidFuture` always returns a future. When `await` calls an eligible
CPS procedure directly, the compiler can deliver the result in the
caller's frame. The first suspension publishes a future. Keeping the
result of the call in a variable first preserves its identity for sharing,
cancellation or repeated reads.

The frame owns any local callback that it keeps through a suspension.
When a stored lambda captures a mutable local, the generated code
shares that binding with the callback. A callback returned to a caller
can still read the binding after the frame has been released.

An adapter can use `CpsPoll[T]` explicitly. A nil `future` means the
result is in `value`. Otherwise the future carries the result or error,
even when it has already finished. Use `asFuture()` at a boundary that
requires a future. An inline result alone says nothing about whether
the caller was cancelled during the call.

The current-thread runtime owns one event loop. The MT runtime gives every
worker its own selector and keeps resumed CPS, futures, and I/O callbacks on
that owner worker. Its CPU deque can still steal scheduled closure work; a
thief invokes the raw two-word closure and sends destruction back to the source
worker. Reactor pools remain fully isolated runtimes. Both designs support
regular ARC and ORC, with AtomicARC available for application-managed sharing.

## Scheduling under load

A worker checks its pinned inbox, local callbacks and continuations,
stealable CPU jobs and external injection queue in rotation. It gives
each source up to four consecutive turns while several are ready. Empty
sources cost no turns. A local callback that schedules more work cannot
monopolize the next pass. Workers check for pending submissions after
announcing that they intend to park, including work reserved by a
producer that has yet to publish its queue entry.

Worker reactors give posted callbacks, the ready queue, timers and
socket events a turn under sustained load. A worker processes up to
64 posted callbacks, ready callbacks or due timers per batch. A selector
batch holds up to 32 events. Each batch also has a soft time budget of
150 µs. During an I/O batch, the loop can yield between socket callbacks
when a timer becomes due or the tick still has an unused turn for posted
or ready work. A nested poll uses its own clock sample. The scheduler
checks elapsed time every eight tasks by default, including stolen jobs,
so a long chain of callbacks can yield to I/O early.
A running callback always runs to its next yield or return. Put blocking
work in the blocking pool.

If a worker yields during a selector batch, the loop saves the
remaining events. Each native event identifies the descriptor and the
registration that produced it. The loop checks both before it looks up
the callback. A wait armed during or after a poll cannot inherit one of
that poll's events. Nested polls have their own batches. Explicit queue
drains and shutdown still run to completion.

When a thief claims a slot on the CPU deque, the owner can keep
working while the thief moves the task. The slot stays occupied until
the move finishes. A push that would reuse it takes the usual overflow
path and leaves the task intact for the caller to enqueue elsewhere.

An isolated reactor keeps its runtime while it runs setup, handles
callbacks and closes its wake pipe. Every shard reports its startup
result. If a shard cannot start, the parent signals the active shards
and joins all created threads before reporting the error. The MT
runtime also waits for its workers to initialize their reactors.
Standalone schedulers can opt into this barrier with `waitForSetup`.

## Invariants

- A local-fast future stays on its owning reactor thread.
- GC-managed reactor-pool state never crosses a reactor thread boundary.
- Promote a future with `ensureShared` before it crosses a thread boundary.
- A selector and its registered descriptors are owned by one event-loop thread.
- Completion is terminal. A future cannot complete, fail, or cancel twice.
- Cancellation is observable through the future and propagated through task
  groups; it does not silently discard owned resources.
- Runtime callbacks must not retain stack addresses or borrowed buffers after
  the call returns.
- Blocking system calls belong in the blocking pool, not on a reactor thread.

## Reading a completed future

Use `fut.read()` when the caller needs its own value. To inspect a result
in place, use `fut.readBorrowed()`. It returns a read-only `lent T`. Both
operations require completion, observe the same terminal error, and respect
the local future's thread affinity.

Keep the future alive while you use the borrowed result. For example,
`let data {.cursor.} = fut.readBorrowed()` can inspect a string in a
short synchronous scope. Take an ordinary copy before retaining the data
past the owner's lifetime. A buffered reader can copy directly from the
completed string into its own buffer.

Use `dest.completeFrom(source)` to forward a finished result to another
typed future. It propagates success, failure and cancellation. An
unfinished source raises `ValueError`. Both futures must be usable on
the calling thread. Forwarding can keep the original result alive through
the destination. Taking a normal `read()` still copies strings and
sequences. Reference values keep their usual reference semantics.

## Timer lifetimes

Cancel an unused timer through its handle. The loop releases cancelled
entries at the ends of the timer heap as it polls. A timer that remains
inside the heap can stay there until it reaches the root or the heap is
compacted. The compaction threshold decreases again after a burst.

## Socket waits and writes

A pending read owns its readiness registration. Register cleanup with
`addFailureCallback` when only failure and cancellation need it. Normal
callbacks run in reverse registration order on the owner. The first
failure callback on a pending pinned local future leaves the inline
callback slot available for the reader.

`TcpStream.waitReadable(timeoutMs)` waits for socket readiness without
consuming bytes. A positive timeout sets a deadline. If it expires, the
wait fails with `TimeoutError`. After a successful wait, read the socket
to distinguish data from EOF. A cancelled wait cannot remove the next
registration for that socket.

On Linux and macOS, the default selector registers sockets directly with
epoll or kqueue. It waits for the remaining time until the next deadline,
including fractions of a millisecond when the kernel supports them.
Linux falls back to a rounded-up millisecond timeout when a precise
wait is unavailable. The loop checks for expired timers again after the
wait. A peer can finish sending and still be reading a response. On
Linux, the peer closing its sending side alone does not wake a blocked
writer. The writer waits for space, an error or a full hangup.

On Linux and macOS, an owner-local read can keep its selector interest
between a notification and its immediate rearm. If a reader suspends
with unread bytes, its socket can keep reporting readiness. After 16
nonempty batches the loop removes at most one such stale interest per
batch. It removes all deferred interests before blocking. The owner
must unregister a descriptor before closing it or handing it to another
worker. Ordinary MT `disarm` removes the registration immediately.
A shared future or a registration made through another reactor keeps
the ordinary path.

For a single consumer, `await stream.waitReadableFrame(timeoutMs)` lets
the owning socket store the suspended continuation directly. A successful
readiness notification releases the slot before resuming the frame.
An immediate rearm can reuse the deadline registration. A handler that
suspends or waits for output leaves no active read timeout. Use the
ordinary `waitReadable` API to retain a separately cancellable future.

On a native selector, `disarmReadWatch` pauses delivery while the loop
still owns the callback. A recursive poll must skip that registration.
`armReadWatch` can reuse the callback only when its procedure and
closure environment both match. A replacement gets a new registration
stamp, even when it uses the same descriptor.

A socket read watch moves from idle to armed to queued for delivery.
The owner detaches the read before delivery and returns the watch to
idle before calling the continuation. A new read that arrives while a
delivery is queued gets an independent wait. Cancelling an armed frame
withdraws its own registration and timer. A cancellation from another
thread wakes the owner to do that work, even on a manual event loop.

On Linux, a worker starting a TCP listener asks for a free descriptor
in the range implied by the backlog, capped at 4096 slots and the
process limit. It closes the duplicate before listening. This moves
shared descriptor table growth off the accept path. The probe is
best effort and leaves occupied descriptors alone.

`acceptEach` stops watching a listener during descriptor or memory
pressure. It schedules a retry after 1 ms and doubles the delay up
to 64 ms on successive failures. Closing the listener cancels the
retry. A failed readiness registration completes the affected wait
with an error. It must never leave a future waiting for a callback
that cannot arrive.

String writes retain the input only when the socket applies backpressure.
For `writeBorrowed` and `writevBorrowed`, keep the spans alive and unchanged
until the returned future finishes. This includes the unsent part of a
partially written span. `pollWritevBorrowed` has the same lifetime rule
and returns nil if all bytes were sent immediately.

`startWritevBorrowed` takes an empty future slot. It leaves the slot
empty on synchronous success and fills it for a pending or failed write.
Keep both buffers unchanged until that operation settles. Passing an
occupied slot raises `ValueError` before writing any bytes.

Socket reads and writes retry interrupted calls up to eight attempts
per turn. A short stream write resumes at its first unsent byte.
When the operation must wait, the reactor owns its next attempt.
Selector waits that return early give timers a turn before the next
deadline is calculated.

UDP receives consume one datagram at a time, including empty packets.
Use either `recvFrom` or a persistent receive callback on each socket.
A blocked send retains the whole datagram. The first writer can wait
on a duplicate descriptor. A concurrent send or a second blocked
attempt uses a 1 ms timer. Cancellation removes that operation's
pending wait. Closing the socket completes outstanding operations.

When a header delimiter spans two reads, resume
`searchHeaderEndOffset(start)` at `max(0, available - 3)`, using the
number of unread bytes from before the fill. The offset is relative to
the unread data and remains valid after buffer compaction.

## Cross-thread message ownership

A scheduler task moves as a pair of pointers. A worker puts its own
continuations and callbacks pinned to itself in one FIFO. Its first 16
entries fit inline. When it grows, older entries keep their position.
The owner releases spill buffers larger than 16 KiB before parking.
Submissions from outside the scheduler use bounded injection rings.

An awaited future can still alias a resumed continuation, so the owner keeps
that work local. A worker can put independent CPU jobs on its Chase-Lev
deque. Under ARC and ORC, a worker that steals one borrows the closure
environment and sends a release marker back to the source worker.
Callbacks pinned to another worker also return their captures to the owner.

A remotely invoked callback borrows its original captures until it returns.
When it completes, fails or cancels an owner-local future in those captures,
the scheduler posts the operation to the owner's pinned inbox and returns
the callback for release through that same queue. This keeps the future
alive until the owner processes the operation. For independent cross-thread
work, call `ensureShared` on the owner before publishing the future. Keep
the callback environment on its creator and use an atomic signal with a
stable lifetime when another thread needs to wait for the result.

The queue owns its internal message nodes. Application payloads still
follow the allocator and memory manager used by the application. In
particular, making a future shared does not extend the lifetime of a
producer's thread-local heap. Keep managed captures, result storage
and user-supplied exceptions valid until the last consumer releases them.
For a shared cancellation, consumers observe the same terminal state.
The creator can reuse its cancellation exception. Other threads create
their own when they read the error. Check `isCancelled` or the exception
type when comparing outcomes across threads.

Runtime references in continuations, futures, event loops and dispatch
closures belong to the active runtime's owner. CPS wrappers borrow the
thread-local pointer to avoid changing a shared reference count on every
invocation.

Blocking-pool workers bind a per-worker closure return route. A scheduler may
invoke a completion callback on its target reactor, but it returns the raw
two-word closure to the blocking worker for destruction. The return queues are
allocated only when the blocking pool is created; HTTP-only runtimes do not pay
their memory or dispatch cost.

## Hostname resolution

Use `cps/io/dns.resolve` for cached lookups and `asyncResolve` for a fresh
query. The resolver owns its sockets, pending transactions and cache on
the current thread and event loop. Cache settings and reset apply to that
context. Finish or cancel pending lookups before retiring a runtime. Call
`resetDnsResolver()` to close pending queries and invalidate the cache.

On macOS, `-d:cpsDnsSystemFallback` gives the CPS wire resolver 200 ms
before switching a stalled query to DNS-SD. The event loop waits for the
system service descriptor to become readable. A negative DNS response,
explicit cancellation or a reset does not trigger a retry. The native
lookup has a ten-second timeout. The loopback fixtures in
`tests/io/test_dns_ownership.nim` and `tests/io/test_dns_macos.nim` exercise
these paths without a public nameserver.

## Router discovery and port leases

Create one `cps/io/nat.newNatManager()` per group of shared listeners. The
manager reads the primary IPv4 router from SystemConfiguration on macOS and
selects the lowest-metric active default gateway on Linux. An explicit
gateway stays fixed. After failed discovery, a retry refreshes the source
address and any automatically selected gateway.

Await `discover()` to try PCP ANNOUNCE, the NAT-PMP external address request
and UPnP IGD discovery in order. Concurrent callers share the probe. Discovery
requests no mappings. Check `protocol` and `discoveryError` before calling
`addMapping` with the actual listener port. Use `probeProtocol` on a
diagnostic manager to check additional services, or set `onlyProtocol`
when creating a manager to pin discovery and grants to one service.

Each listener gets its own grant. A matched refusal lets that transport
try the next service. Inspect the returned mapping's `natProto` for its
owner. A timed-out PCP request can advance only after the router confirms
withdrawal with the original nonce. A lost NAT-PMP or UPnP reply leaves
the grant uncertain and prevents a second request for the same listener.

A private WAN address sets `doubleNat`. A manager can discover one more
gateway from the router's advertised WAN service if the route matches
its WAN IP and subnet. It never guesses an upstream address. A caller
can also supply a known `outerGatewayIp`. Check `upstreamNotice` for
carrier address space or an incomplete route. Both leases must be active
and the outer internal port must match the inner external port.

For IPv6, call `discoverIpv6Firewall()` separately. On macOS an automatic
manager also checks the system's scoped IPv6 gateway. Only request
`addPinhole` for the global address and actual port of an accepting
listener when the result is `ifsEnabled`. Retain the returned handle
for `checkPinhole` or `deletePinhole`. Router status is independent of
end-to-end reachability. No packets yet means unknown.

Use the returned `externalPort` while the lease `isActive`. Call
`startRenewal()` in the background and await `shutdown()` before retiring
the event loop. Shutdown interrupts discovery and renewal, tries to remove
each grant and closes the sockets. A router that stops responding can retain
a temporary lease until it expires. A temporary UPnP request fails if the
router only offers permanent leases. IPv6 pinholes share the renewal
and shutdown lifecycle. Inspect `shutdownError` for unconfirmed cleanup.

The `test_nat`, `test_nat_protocols`, `test_nat_http` and
`test_nat_lifecycle` programs in `tests/io` cover route selection, byte
formats, discovery, renewals, failures and cleanup. Network fixtures bind
ephemeral loopback ports. Running the tests requires no router changes.

## Extending the runtime

Keep the current-thread path allocation-light. Put cross-thread bookkeeping
behind the shared-safe path and measure it separately. When adding an I/O
primitive, define descriptor ownership first, register only the readiness that
can make progress, and unregister before closing the descriptor.

New exported callables need `##` developer documentation. Explain ownership,
thread affinity, terminal behavior, or wake-up semantics where those details
are not obvious from the signature. Do not document an implementation detail
as an API guarantee.

## Validation

```sh
nimble checkDocs
nimble docs
nimble test
nimble testReactorMms
nimble testMtMms
nimble testMms
nim c -r --mm:arc -d:release -d:nimAllocStats benchmarks/bench_reactor_paths.nim
nim c -r --mm:arc -d:release benchmarks/bench_reactor_fairness.nim 128 96 36557
benchmarks/bench_reactor_fairness 76 196 0 posted
```

The generated Nim API reference is committed under `docs/api`; open
`docs/api/theindex.html` to search exported symbols and their `##` docstrings.

To reproduce one CI job, set `CPS_TEST_MM` to `arc`, `orc` or `atomicArc`
when running `nimble testMms`. With it unset, the task runs all three.
The lock-free stress test runs on AtomicARC.

Run the MT and socket tests when changing runtime scheduling or I/O. Run
`testReactorMms` when changing reactor ownership or event-loop storage. Build
AtomicARC variants separately when changing shared future storage or thread
affinity.

On Linux with a GNU-compatible linker, `tests/io/test_io_syscalls.nim`
uses loopback sockets and injects specific syscall outcomes during the
tests. Run the entire suite or pass one case name after the file name,
for example `nim c -r tests/io/test_io_syscalls.nim poolStartup`.
The portable `tests/mt/test_mt_reactor_pool.nim` also covers a failed
setup followed by a fresh startup.

The reactor benchmark reports elapsed nanoseconds and allocations for
ready awaits, buffered reads, callbacks, timers and loopback TCP. Compare
the longer rows over repeated runs with the same compiler, build flags
and memory manager.

On POSIX, the fairness benchmark uses prefilled socket pairs and a
single worker. It reports timer lateness relative to the deadline and
task delay relative to the timer callback that queued it. Compare the
first read and the end of the burst as well as the per-socket interval.
A short interval between reads can hide a long wait before the first
one. A timer still overdue at the end contributes a separate lower
bound, outside the percentiles for completed callbacks.

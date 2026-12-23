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

The current-thread runtime owns one event loop. The MT runtime gives every
worker its own selector and keeps resumed CPS, futures, and I/O callbacks on
that owner worker. Its CPU deque can still steal scheduled closure work; a
thief invokes the raw two-word closure and sends destruction back to the source
worker. Reactor pools remain fully isolated runtimes. Both designs support
regular ARC and ORC, with AtomicARC available for application-managed sharing.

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

On Linux, an owner-local read may keep a descriptor in epoll between a
notification and its immediate rearm. The owner must unregister it before
closing the descriptor or handing it to another worker. Ordinary MT
`disarm` removes the registration immediately. A shared future or a
registration made through another reactor keeps the ordinary path.

String writes retain the input only when the socket applies backpressure.
For `writeBorrowed` and `writevBorrowed`, keep the spans alive and unchanged
until the returned future finishes. This includes the unsent part of a
partially written span.

When a header delimiter spans two reads, resume
`searchHeaderEndOffset(start)` at `max(0, available - 3)`, using the
number of unread bytes from before the fill. The offset is relative to
the unread data and remains valid after buffer compaction.

## Cross-thread message ownership

Scheduler messages are exactly two pointers and move-only. Resumed
continuations enter the bounded injection ring of their owner worker because an
awaited future can still alias that continuation. Worker-created closure tasks
may enter the Chase-Lev stealing deque, but the thief does not own the closure
environment: it invokes the raw pair and returns a release marker to the source
worker. Pinned callbacks follow the same rule.

A remotely invoked callback borrows its original captures until it returns.
When it completes, fails or cancels an owner-local future in those captures,
the scheduler posts the operation to the owner's pinned inbox and returns
the callback for release through that same queue. This keeps the future
alive until the owner processes the operation. For independent cross-thread
work, call `ensureShared` on the owner before publishing the future. Keep
the callback environment on its creator and use an atomic signal with a
stable lifetime when another thread needs to wait for the result.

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
`addMapping` with the actual listener port. A private WAN address sets
`doubleNat`. Supply `outerGatewayIp` to try a known upstream router.

Use the returned `externalPort` while the lease `isActive`. Call
`startRenewal()` in the background and await `shutdown()` before retiring
the event loop. Shutdown interrupts discovery and renewal, tries to remove
each grant and closes the sockets. A router that stops responding can retain
a temporary lease until it expires. A temporary UPnP request fails if the
router only offers permanent leases.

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
nim c -r --mm:arc -d:release -d:nimAllocStats benchmarks/bench_reactor_paths.nim
```

The generated Nim API reference is committed under `docs/api`; open
`docs/api/theindex.html` to search exported symbols and their `##` docstrings.

Run the MT and socket tests when changing runtime scheduling or I/O. Run
`testReactorMms` when changing reactor ownership or event-loop storage. Build
AtomicARC variants separately when changing shared future storage or thread
affinity.

The reactor benchmark reports elapsed nanoseconds and allocations for
ready awaits, buffered reads, callbacks, timers and loopback TCP. Compare
the longer rows over repeated runs with the same compiler, build flags
and memory manager.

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

On an eligible worker, a direct `await cpsYield()` queues the suspended
frame in a reusable slot. The worker still queues the yield and the
continuation separately. This preserves the order of callbacks already
waiting in either queue. A stored `cpsYield()` still creates its own
future. Shared-only builds and custom dispatchers use ordinary delivery.

An await inside an exception handler preserves its active exception
across a suspension. The next step restores the caller's exception
context before returning control. If cancellation or a failed accessor
prevents an accepted grant from reaching the next step, the runtime
returns the permit to the next waiter.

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

Linux schedules workers across the CPUs available to the calling thread.
Pass `pinWorkers = true` to `newMultiThreadRuntime`, `initMtRuntime` or
`newScheduler` to request a single allowed CPU per worker. The scheduler
assigns these CPUs in descending order and wraps when there are more
workers than CPUs. A worker keeps its I/O shard, callbacks and connections
when the kernel moves the thread between CPUs.

A worker checks its pinned inbox, local callbacks and continuations,
stealable CPU jobs and external injection queue in rotation. It gives
each source up to four consecutive turns while several are ready. Empty
sources cost no turns. A local callback that schedules more work cannot
monopolize the next pass. Workers check for pending submissions after
announcing that they intend to park, including work reserved by a
producer that has yet to publish its queue entry.

A worker stays with a productive local reactor while it has no published
CPU tasks. Every turn checks the four task sources and shutdown. A custom
poll policy can post owner work even when declining a poll. In that case
the worker rechecks local work without restarting its CPU budget. Empty
queue observations while running never authorize a worker to sleep.

A reactor that keeps finding I/O can still help a busy producer on
another worker. After eight productive nonblocking polls without local
CPU work, the worker tries the public end of one peer's CPU deque. It
advances a rotating cursor even if the deque is empty or another worker
wins a race. With N workers, at most 8(N−1) such polls separate attempts
on a given peer. The [rotation proof](../verification/turn/PeerService.lean)
counts attempts. It assumes the polling worker keeps making progress.
Pinned callbacks and connections stay on the original worker.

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

Each loop owns one ready array and a cursor. The loop claims a token
before entering a callback. Yielding leaves the rest in place. A nested
POSIX poll rechecks the first eligible socket with a zero timeout. If
that socket is dry, the loop checks all remaining candidates in one call
and takes the first ready entry. An interrupted or empty search preserves
the original cursor. A fresh nonempty selection replaces the suffix.
Outer dispatch stops when its batch has changed.

Native events carry a descriptor and registration generation. An arm
epoch also rejects readiness observed before the current wait. Renewals
that precede service keep their place in a FIFO on the registrations.
Replacing a callback can run a destructor that itself polls the loop.
The native selector holds the old position until the matching install
finishes. Closing the registration or installing a different one ends
that reservation. The loop probes at most 64 positions per check and
returns to native selection after a productive check.

The [service contracts](../verification/README.md) describe what progress
requires. A continuously ready admitted socket with `r` older tokens
needs at most `r + 1` enabled attempts under the
[batch model](../verification/batch/README.md). Time waiting for selector
admission, callback completion, CPU time or TCP recovery is outside that bound.

### Worker storage

The scheduler allocates one aligned block for all workers. The heads and
tails updated by different threads occupy separate regions, as do the
parking state and the owner's active task cursor. The block stays alive
through the final worker join, including a failed startup. The default
spacing is 64 bytes. A build targeting a different cache line size can set
`-d:CpsCacheLineBytes=128`, for example. Rebuild all runtime consumers
together when changing this setting. It changes the type layout. Queue
correctness still relies on publication and atomic ordering.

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

### Finishing cross-thread work

Stop producers before shutting down a runtime. An external publisher
that obtained a dispatcher borrow before the admission gate closed
can still send its callbacks to the registered owners. A worker
can return to the shutdown barrier between two callbacks of one
completion. Workers wait until all admitted publishers have returned,
then check for queued work again before retiring.
The [shutdown model](../verification/resume/Shutdown.lean)
and [two-worker test](../tests/mt/test_mt_repeated_drain.nim) cover
that interleaving.

For a direct submission that overlaps retirement, keep the runtime alive
through the call. Its built-in `pinnedCallbackDispatcher` returns false
after retirement and `callbackDispatcher` drops late submissions. Neither
field becomes nil. The closures borrow the runtime address, so keeping a
closure alone does not extend the runtime lifetime. Stop producers before
replacing a hook or shutting down a runtime that uses custom dispatchers.

A late submission whose owner has retired cannot run there. Destroying
its captures on the submitting thread can violate their affinity.
Such rejected captures may remain allocated indefinitely. The drain
assumes callbacks return and the amount of further work is finite.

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

## Value ownership

Version 3 changes the last parameter of the following procedures. Code
that names their full procedure types must use the corresponding sink type.
Direct calls retain their argument names. Void success has no payload.

| Procedures | Last parameter |
| --- | --- |
| Typed `complete`, `completedFuture`, `completedLocalFuture` | `val: sink T` |
| Typed and void future `fail`, `failedFuture`, `failedVoidFuture`, `failedLocalFuture`, `failedLocalVoidFuture` | `err: sink ref CatchableError` |

A temporary or a last use may transfer directly. A value the caller keeps
using needs a copy. For a move-only payload, pass a fresh value or explicitly
`move` an owned variable. Treat it as consumed even if the future was already
settled, the send was cancelled or the channel rejected the value.
Use `readBorrowed()` to inspect a move-only result while the future is alive.
`completeOwned` and `completedFutureOwned` remain available.

A directly awaited child can return a sink parameter through the caller's
inline slot when its frame is unique after unwinding. A captured binding,
deferred action or suspended call may require a separate value. Never take
an input away from a cleanup action or a retained reader. Do not move from
a literal passed by address. The small `nodestroy` wrappers transfer their
one argument through writable storage into normal destructor-managed code.

In a generic CPS procedure, give the inferred local an explicit type if an
unqualified `move(value)` names a user-defined overload with a different
result type. The type-only pass otherwise treats that call as
`system.move(value)`. Concrete CPS procedures resolve the overload normally.

Moving a reference does not make its target thread-safe. Follow
[cross-thread message ownership](#cross-thread-message-ownership) when
publishing to a worker or completing a future from another thread.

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

A timer handle and its queue entry independently own the same cancellation
state. The state uses a shared allocation and an atomic count even under
ARC and ORC. Moving a queue entry through the inbox or heap transfers its
handle. Copying a handle retains the state. Replacement can reuse a retired
state only on the reactor when the caller holds its last handle. Earlier
copies stay cancelled. Heap cleanup detaches entries before releasing
callbacks whose destructors can schedule new work.

Use Nim's generic `deepCopy` on a fresh aggregate of timer handles.
For a populated sequence, clear or destroy its old contents first. The
Nim 2.4.4 generic deep-copy routine overwrites that destination without
destroying its earlier sequence storage or timer handles. Direct
`deepCopy(destinationHandle, sourceHandle)` uses the handle's overload
and releases the old state.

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

Registration, replacement and removal submitted from another thread
are separate commands. Posting them in order preserves their order on
the reactor. A bounded poll can serve I/O between commands. To change
several registrations as a unit, post one callback that performs the
changes on the owning reactor. To observe removal from another thread,
wait for an acknowledgement from the owner before reusing a descriptor.

For a single consumer, `await stream.waitReadableFrame(timeoutMs)` lets
the owning socket store the suspended continuation directly. A successful
readiness notification releases the slot before resuming the frame.
An immediate rearm can reuse the deadline registration. A handler that
suspends or waits for output leaves no active read timeout. Use the
ordinary `waitReadable` API to retain a separately cancellable future.

A read driver may process a complete turn on the owner while its
continuation stays parked. The socket releases its read slot before
calling the driver. Returning true requests a fresh wait. The runtime
checks the task, socket, reactor and current hooks again before
renewing interest. Returning false hands control back to the frame.
Record any pending operation and keep its inputs alive before returning.
A recursive poll, a different reader or a replaced descriptor can
invalidate the original registration.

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

### Transferring a pending callback

Use `replaceLocalCallback` to transfer the sole inline registration of a
pending local future on its owner. The old callback must match both
the procedure and its environment. The replacement must target the
same runtime and preserve any resources held by the original callback.
If the transfer returns false, all registrations stay in place. The
caller can register a separate completion callback as usual.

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

A foreign worker can fail an owner-local future with a fresh exception,
such as `fut.fail(newException(IOError, "failed"))`, or with an explicitly
moved exception that has no other references. Passing an exception also
retained by the caller raises `RuntimeAffinityError`. ORC reference and
cycle bookkeeping cannot safely release that exception on two workers.
`failTransferred` has the same exclusive ownership requirement for a
shared-safe future.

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
nim c -r --mm:arc -d:release -d:nimAllocStats benchmarks/bench_ownership.nim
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

The ownership benchmark counts payload copy hooks and Nim allocations.
Compare the 4,096-iteration rows with the same compiler and memory manager.
Retained inputs and independent reads serve as positive controls. The
counts include construction of the payload and the receiving objects.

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

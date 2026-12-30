# CPS service contracts

A service contract describes what an observer should see. It makes no choice of selector, data structure, worker count, CPU architecture or generated code. For each optimization, specify the unit of useful work and the information available to the scheduler. Establish the best possible result for that budget. Then compare observations of a real program with that result.

## Check the contracts

Use Lean 4.24.0 with its bundled Std library. From the repository root run

```sh
nimble verifyContracts        # or bash verification/check.sh
nimble replayContracts        # or bash verification/check.sh --native
```

The first command needs only Bash and Lean when run directly. It compiles into a fresh temporary directory, treats Lean warnings as errors and prints axiom dependencies of the main results. The second also builds three Linux programs with Nim and runs their observations through Lean. It needs Linux epoll and enough descriptors for 129 socket pairs plus the loop. It uses ARC by default. To check a different memory manager, set `CPS_TEST_MM=orc` or `CPS_TEST_MM=atomicArc`. Neither command downloads packages. The ordinary Nim tests run without Lean.

## A concrete optimization goal

Take N eligible clients, each owed one byte of service. One opportunity can serve at most one client. Each client remains eligible until paid. No external consumer, priority constraint or cancellation removes that obligation. The lower bound is N opportunities, even for a scheduler that knows all future demand. Serving the cohort once in any permutation attains the bound. If a turn supplies k positive opportunities, the optimal first coverage needs ⌈N/k⌉ full turns, allowing the last turn to be partial. A **maximum** capacity k alone gives only a lower bound.

For a fixed set of continuously eligible clients the stronger objective is coverage in **every sliding window** of N grants. A periodic service order attains it. The model accepts any implementation satisfying the observations. With changing membership or competing priority work, define the affected cohort and service budget afresh. A FIFO of completion callbacks is one possible policy, with no automatic guarantee about distribution of service to clients.

The [continuous client fixture](round/test_client_service.nim) starts each socket with enough bytes to last the entire run. A service counts at a successful read. Each callback may reenter polling before enqueuing a marker. The trace contains client counts, nesting limits, actual end offsets of turns and successful client IDs. [Compare](round/Compare.lean) checks first coverage and scans all overlapping windows in 96 schedules. A separate [finite fixture](deep/deep_read.nim) checks 160 combinations including withdrawals, replacement, repeated delivery, nested work and marker callbacks. [Service](deep/Service.lean) checks the observable byte, registration and callback obligations. The [mixed source fixture](fair/classes.nim) continuously offers work to a socket alongside local callbacks, timers and optional posts in 171 schedules. [ClassWindows](fair/ClassWindows.lean) measures trailing, leading and interior gaps. It reports the one-turn target separately from a four-turn regression limit. A real time slice may expire without a class getting service. The four-turn limit is a finite test guardrail and is separate from the grant theorem.

No trace reader inspects queue positions, kernel event order or memory addresses.

## An interrupted owner

[PausedOwner](placement/PausedOwner.lean) gives every peer unlimited
progress. A callback requiring the paused worker still cannot run.
[The native baseline](../tests/mt/test_mt_paused_owner.nim) holds one
worker behind a gate with 32 continuously ready socket pairs. More workers
reduce the number waiting on this owner in that fixture.

[IdleHandoff](placement/IdleHandoff.lean) models the original worker and a
peer competing for one offered wait. It checks both claim orders, stale
generations, expiry, cancellation and the rule against shutting down a
transferred socket. The negative example shows why observing only a queued
cleanup callback can lose a prior cancellation.

[IdleBatch](placement/IdleBatch.lean) checks the readiness-driven
alternative. Its counterexample shows how a blind suppression after a
concurrent rearm can lose the new offer. An exact generation check gives
one side responsibility for restoring the consumed hint. A failed
restoration is different. No watch remains, so the helper records that
the next offer must retry, even if the owner changed its generation.
The model checks that intervening withdrawals preserve this obligation.
A stale enrollment key cannot grant service. A successful claim excludes
local service and a second successful claim.

With `p` peer lanes, `a` lanes before the target in cyclic order and `q`
earlier hints in its queue, the model reaches the target in at most
`q * p + a + 1` eligible spare turns. It admits arbitrary earlier peer
readiness and permits a yield after the first hint on any turn. It assumes
that a spare worker makes progress, a continuously ready target is visible
to the poll, new hints enter behind it, and each target-lane visit can lock
the lane and consume its head. Cancellation, deadline expiry, resource
failure or lack of spare capacity invalidate this progress argument. The
model does not verify the Linux implementation of epoll, Nim code
generation, or elapsed time. The native tests separately check
[parked helpers](../tests/mt/test_mt_idle_ready.nim),
[nested waits and saved events](../tests/mt/test_mt_idle_priority.nim),
[rearming and bounded claims](../tests/mt/test_mt_idle_batch.nim)
and [failed kernel operations and descriptor reuse](../tests/io/test_io_syscalls.nim).
The [wait failure test](../tests/mt/test_mt_idle_wait.nim) interrupts and
rejects the helper's sleep, wakes it through the ordinary local selector,
and checks that an exception in one handler leaves the next claim usable.

For the periodic algorithm, with the target initially d positions from the scan
cursor, the peer reaches the target within d + 1 eligible scans. Each
scan starts after the last processed slot. Earlier slots can change their
readiness arbitrarily. This requires a continuously eligible target, a
paused owner, available capacity, a functioning readiness poll, successful
duplication and peers that continue to acquire the slot lock. Failed probes
and time spent off CPU are outside this bound. The proof models serialized
slot identity and atomic claims. It does not verify generated C, memory
ordering, kernel readiness or elapsed time.

[The handoff regression](../tests/mt/test_mt_idle_handoff.nim) uses real
socket pairs. Two competing peers must each win at least one socket and
serve all 40 offers exactly once before the gate opens. It checks ordinary
reads, writes started before and after the offer, cancellation before and
after transfer, deadline expiry, capacity exhaustion and bidirectional
traffic after descriptor retirement.

### Temporary execution on a peer

[IdleLease](placement/IdleLease.lean) keeps the primary socket on the
original worker. A peer can serve it for one lease at a time. Returning
the lease must make the next offer available without requiring an
owner turn. The [mapping and counterexample](placement/IdleLease.md)
explain why an owner-only return queue can strand a second message.
The model checks exclusive grants, rejection of consumed versions and
deferred disposal. Its service bound assumes a fair ready queue, spare
worker turns and completion of callbacks. Linux scheduling, native
descriptor operations and managed object lifetimes are outside the model.

The native regressions cover [two competing helpers and stale input](../tests/mt/test_mt_idle_lease.nim),
[foreign cancellation](../tests/mt/test_mt_idle_lease_cancel.nim),
[close ordering](../tests/mt/test_mt_idle_lease_close.nim),
[idle deadline renewal](../tests/mt/test_mt_idle_lease_deadline.nim),
[failed and interrupted hint renewal](../tests/mt/test_mt_idle_lease_hint.nim),
[descriptor and slot reuse](../tests/mt/test_mt_idle_lease_lifetime.nim)
and [pending writes](../tests/mt/test_mt_idle_lease_write.nim).

[LeaseProgress](placement/LeaseProgress.lean) adds optional owner
preference and a shared allowance for a selected batch. The
[mapping](placement/LeaseProgress.md) describes the two-visit bound,
a lost-hint counterexample, and the tests for competing helpers and
an owner that resumes while two leases are active.

## From a class to a job

[ServiceBound](fair/ServiceBound.lean) connects two kinds of progress. Suppose a class gets a productive grant at least once every b grants when continuously eligible. Count r eligible jobs through a particular job in that class. A later arrival cannot add to this count. Each grant to the class reduces it while the target is owed, and older jobs may withdraw. Then service is complete within b × r grants. No FIFO representation is required. A policy which repeatedly serves newer jobs can give the class every grant and still fail the job bound.

The theorem concerns grants. A class grant can contain a finite batch. Equating a single callback, an outer poll and a grant would require additional facts about how work is batched. Likewise, a servicing opportunity that yielded to an elapsed-time deadline before doing work is not a productive grant.

[Batched service](fair/BatchBound.lean) gives a sharper bound when the service policy fills every available slot from the oldest eligible prefix. With *a* older unit obligations, k positive slots per class grant and no withdrawals, at least ⌊a/k⌋ + 1 grants to this class are necessary. The witness attains that count. For n continuously demanding classes, the best possible worst completion across equally deep targets is exactly n × (⌊a/k⌋ + 1) grants. A class with a gap bound b gives an upper bound of b × (⌊a/k⌋ + 1). The counterexample proves that capacity alone is insufficient. Verify actual prefix service before applying the bound.

The [renewal test](../tests/core/test_renewed_service.nim) distinguishes an outstanding output obligation from individual registrations. A reader can renew a writable watch many times while the output stays eligible. A renewal must not be credited as a transfer. After an explicit withdrawal, the replacement needs new readiness evidence. The test also reuses a descriptor for an unrelated stream. These are finite service checks. Arbitrary withdrawals, an unfair readiness provider or a blocked worker preclude a general numeric bound.

## Scope of the proofs

| Contract | Objective and assumptions | Runtime check |
| --- | --- | --- |
| [Shared ready batch](batch/README.md) | Every enabled attempt either serves an eligible admitted token or reduces the number of older slots. A nested poll uses the same cursor. | [Nested polls](../tests/core/test_nested_fairness.nim), [replacement](../tests/core/test_nested_replacement.nim) |
| [Renewed registrations](batch/Renewals.md) | Preserve the position of a held interest across nested probes and transfer it only to its matching replacement. | [Nested replacement](../tests/core/test_nested_replacement.nim), [shared cursor](../tests/core/test_shared_cursor.nim) |
| [Clients](round/ClientService.lean) and [repeated coverage](round/Repeated.lean) | Minimize the worst number of opportunities to cover all eligible clients. Distinguish repeated from first coverage. | Continuous client replay, [nested readiness](../tests/core/test_nested_fairness.nim) |
| [Competing work](fair/Fair.lean) | Minimize the maximum wait in finite service quanta for any class continuously eligible under changing demand. At most n grants including its own are necessary and sufficient for n classes. | Mixed source replay, [CPU resubmission](../tests/mt/test_mt_scheduler_progress.nim), [nested waits](../tests/mt/test_mt_owner_wait.nim) |
| [Finite work](deep/FiniteService.lean) | Conserve obligations and drain a finite workload after arrivals stop, given service in each occupied window. | Finite replay |
| [Due service](turn/DueService.lean) and [chronology](turn/Chronology.lean) | Serve an uncancelled due cohort before renewals. Distinct deadlines within each cohort retain their order. A bound in turns needs a lower bound on grants while work remains. | [Renewing timers](../tests/core/test_timer_cohorts.nim) |
| [Publication](publication/Published.lean) | Maximize service of the published FIFO prefix within budget. A later reservation cannot withhold earlier service. | [Delayed publisher](../tests/mt/test_mt_published_work.nim) |
| [Wake](park/WakeIdeal.lean) | Preserve committed sleep notifications while minimizing necessary signals for the modeled owner. Only a published head is eligible. | [Work during park](../tests/io/test_worker_wait.nim) |
| [Resumption](resume/Resume.lean) | Deliver a logical wait once. For implementations satisfying refinement, count necessary user resumption entries, including reentrant inputs. | [Generated state machine](../tests/core/test_cps_delivery_order.nim) |
| [Cancellation](attempt/Attempt.lean) and [linked demands](attempt/AttemptLinks.lean) | Keep committed I/O results. At retry, honor a pending request through a still-live path even when another wrapper has settled. | [Concurrent I/O attempts](../tests/mt/test_mt_io_attempt.nim) |
| [Admitted observers](resume/Observers.lean) | Preserve each owner's terminal receipt when admissions close or a new observer joins. A batch of n live registrations needs exactly n callback slots. | [One worker](../tests/mt/test_owner_yield_observers.nim), [peer delivery](../tests/mt/test_peer_yield_observers.nim) |
| [Shutdown](resume/Shutdown.lean) | The last all-idle check can retire owners only after admitted publishers return and every queued callback finishes. | [Two observers separated by a second barrier](../tests/mt/test_mt_repeated_drain.nim) |
| [Peer rotation](turn/PeerService.lean) | In a scheduler with N workers a worker tries every other public CPU deque within 8(N−1) productive I/O turns with no local CPU work. This bounds attempts only. | [Occupied producer and busy consumer](../tests/mt/test_mt_dense_steal.nim) |
| [Ordered writes](write/OrderedWrite.lean) and [progress](write/Progress.lean) | Conserve the accepted byte sequence across partial grants. Complete when service suffices. Aborting must preserve the prefix already written. | [Competing writes](../tests/io/test_socket_write.nim) |

The [renewed service regression](../tests/core/test_renewed_service.nim) exercises the contract against native socket readiness. A busy read callback renews itself ahead of a continuously writable peer. Another case pauses a ready reader while a separate socket is ready. Both require bounded progress with current registrations. These tests check observed callbacks and socket bytes, independent of the selector queue layout.

Several negative controls demonstrate traces that appear productive or give the correct final value while breaking the stronger contract. For example, a scheduler can cover every client in its first round and spend every subsequent grant on a single client.

## Progress when a worker only has I/O

The [drain loop](../src/cps/mt/scheduler.nim) counts a turn when the nonblocking reactor reports progress, the worker still has no published CPU task, shutdown has not interrupted the drain and there is a peer. The private countdown and next peer rank survive intervening task work. The model represents these fields as `Cursor.left` and `Cursor.rank`. The rank omits the polling worker. A probe attempts to claim work at the other deque’s public end. The same cursor update applies to success, an empty deque or a lost race. Ordinary idle steals are additional opportunities.

The bound assumes these counted turns continue to occur. A permanently busy local CPU queue can prevent them. A probe does not guarantee that any task wins a race against another consumer. A task may already have been taken, and a pinned task remains with its owner.

## Repeated arrivals at shutdown

[Shutdown](resume/Shutdown.lean) starts with a fixed set of callbacks owed by admitted publishers. Posting, taking and finishing a callback transfer an obligation from one population to the next. The model assumes publishers post their obligations before returning and running callbacks keep workers out of the idle count. Its safety theorem allows any finite sequence of these operations. The retirement state requires the gate to have closed and an empty final rendezvous. Under those assumptions, retirement implies that the original callback count has been served.

The older rule treated starting to close and finishing the wait as the same state. The included replay shows how an owner could process one of two callbacks, reenter the barrier, and retire with the other callback outstanding. The [native regression](../tests/mt/test_mt_repeated_drain.nim) uses the same callback order, pausing the publisher with unbound observers. It checks thread identity and both receipts. This model counts obligations. It does not derive order, identity, atomic publication or eventual retirement from the count.

## What remains outside the proof

Lean checks the theorems under their stated hypotheses. Runtime checks are finite observations. The trace parsers, Nim compiler, OS selector, memory model, clock, worker scheduling and mapping from physical callbacks to logical grants remain outside the proof. A successful replay cannot prove all schedules correct. Progress requires scheduled workers, terminating callbacks, eventual visibility of publications and service opportunities from the underlying selector. A continuously ready socket must become observable. The readiness provider cannot withhold a specific descriptor indefinitely. A bound in useful grants does not bound wall time or TCP recovery.

When adding a case, keep the observable contract independent of private fields. Prefer a deterministic finite input and a failing control. Use internal access only to construct a difficult interleaving in a native test. Keep performance measurements and instrumentation out of the acceptance criterion.

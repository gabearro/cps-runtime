# Progress-aware execution leases

[LeaseProgress.lean](LeaseProgress.lean) adds an admission decision before
the [exclusive slot transition](IdleLease.md). The helper gets no right
to the descriptor until the ordinary versioned claim succeeds.

| Model | Runtime implementation |
| --- | --- |
| `Batch` | `dispatchIo` publishes the low 56 bits of the selected batch generation, its remaining count and a dispatch flag. The count includes the entry in progress. A yield publishes the saved suffix. |
| `Ledger` | The source lane lock protects the helpers' most recent sample and successful claim count. A change of batch resets the count on observation. |
| `visit` | `takeReady` checks the enrollment key, offered generation and current input. `consider` checks the shared sample and the witness. Deferral consumes a one-shot, rearms it and ends the current turn. |
| `seen` | A bit in the per-slot lease record belongs to the current enrollment and wait. Enrollment, owner publication and successful peer return all clear it. A negative readiness check also clears it. |
| `applyVisit` | `claim` rechecks cancellation, the deadline and the generation under the source lock. Closing a lane prevents further claims. |
| `extras` | `takeFrom` bounds the remaining probes. After each claim, `mayContinuePeerTurn`, the capacity callback and `stillExcess` can end the turn. No helper reserves a sequence of sockets. |
| `Watch` | A failed lane-lock probe publishes a retry request before checking the lock again. `waitForRelease` masks the queue only if `notify` has yet to clear the request. An already masked helper receives a byte on its ordinary wake pipe. |

## What the bound covers

A socket on an apparently idle worker can already be readable. The
first spare turn can defer it once. The second observation of that wait
permits an attempt even if other sockets made progress. The two
observations can come from different helpers. `lost_hint` exhibits the
failure when the consumed one-shot is never rearmed. A second example
exhibits starvation when unrelated changes erase the socket witness.

For each pass use `p` peer lanes, `a` lanes ahead in the rotation and
`q` earlier hints on the target lane. Under [IdleBatch.coverage](IdleBatch.lean),
each observation needs at most `q * p + a + 1` eligible spare turns.
`rotation_bound` composes those two bounds with fresh positions after
rearming. It assumes continuous readable input on the same eligible
offer, successful rearming, a spare worker making progress, terminating
callbacks, fair selection and successful lock acquisition on the
target visits. New arrivals cannot overtake the target indefinitely.
If another worker already wins, there is no need for the second
attempt. A failed auxiliary rearm instead requires owner progress.

`eligible_only`, `owner_first` and `peer_first` check the two orderings
of the race at the slot. The [lease accounting proof](IdleLease.lean)
applies to the resulting stream of actions. `reserve` bounds additional
grants given competing debits and a finite list of spare probes.
`reconsider` stops that batch on a changed sample or loss of local
capacity. A fresh observation on a later turn is independent.

## Contention and an interrupted unlock

The first failed lock attempt leaves kernel input untouched. The helper
publishes `Checking`, exchanges the source's request flag and retries
once. Every release in this policy exchanges the same flag **after**
unlock. If that exchange wins the race, the retry can acquire the free
lane or encounter a later holder. If registration wins, an unlock takes
responsibility for scanning the registered helpers. Multiple releases
can share this responsibility. The group holds one native slot per
source and helper, with no new descriptors.

`retry_wake` checks the slot after publication for arbitrary sequences
of a failed retry, poll preparation, notification, write and wake
handling. An omitted queue must still have a waiting subscriber, a
signal in flight or a signalled pipe. `retry_order` checks an early
clear and a late signal. The example shows a missed wake if a releaser
simply clears the slot after the poll array has been prepared.

These results assume the atomic exchanges order publication and release,
all holders eventually complete unlock and notification, the pipe remains
usable and the same helper serializes its local polls. A stopped holder
can still delay service of that source. Other queues and local events
stay visible. Liveness does not assume another application packet.

A sample can be stale. After a generation wrap or a dispatch outside the
socket service it can overstate or understate demand. The proof assumes
the advisory values it is given and makes no inference about OS
scheduling, elapsed delay, TCP recovery, exact readiness of other
entries, the native memory model or the accuracy of the performance
heuristic. The separate enrollment and wait identities used for
exclusion do not wrap.

## Native regressions

Run `bash verification/check.sh --native` on Linux. It compares all
800 lines from [the runtime primitives](lease_replay.nim) with an
independently generated [Lean table](LeaseReplay.lean). The 560
admission cases vary depth, previous grants, progress and the wait
witness. The other 240 cases inject peer grants, changed samples,
batch replacement or lost capacity at different points in a turn.
This tests the decision procedures separately from epoll and the
public API.

* [Owner preference and rearming](../../tests/mt/test_mt_idle_lease_progress.nim)
  covers fresh waits, unrelated progress, one packet, interrupted and
  failed rearming, suppression while the owner holds the lane lock,
  release notification and resumption while a lease is held.
* [Selected backlog](../../tests/mt/test_mt_idle_lease_backlog.nim)
  stops the owner in a selected callback. A posted task, timer, capacity
  change and local I/O each interrupt a helper batch. Two helpers
  remain in service while the original reactor resumes.
* Run the existing lease suite with `-d:TestProgressBatch=1` and
  `-d:TestProgressBatch=16` to cover the same cancellation, write
  and retirement races under both settings. The default tests retain
  eager admission. Use `bash verification/check.sh` for Lean.

# One ready batch per owner

[ReadyBatch.lean](ReadyBatch.lean) is a standalone executable Lean 4.24.0 model using the bundled Std library. From this directory, with that toolchain selected, run

```sh
lean -DwarningAsError=true ReadyBatch.lean
```

The examples are checked propositions. The trace display uses descriptor numbers for readability. The proofs use the full key.

## What goes wrong

The negative control has four persistent, continuously readable watches. The selector alternately offers **A B** and **C D**. A invokes a nested poll. The old policy installs C D, invokes C, and yields. The next poll resumes D. The displaced B never runs. The selector included B in every rotation. `displaced` proves the omission for arbitrarily many rotations, starting at any batch epoch. This models the vulnerable transition in isolation. It omits recovery measures such as temporary single-event polling.

The revised policy consumes B directly from A's suffix, suppressing the nested selection. The two printed traces use the same *potential* selector answers at each action. An ignored answer does not imply the kernel dequeued the events. In particular, the third action has an empty potential answer. That synthetic comparison demonstrates preservation of B and does not measure throughput or selector fairness.

| Three rotations | First | Second | Third |
| --- | --- | --- | --- |
| Displacing policy | A C D | A C D | A C D |
| Shared cursor | A B idle | A B idle | A B idle |

## What the proof covers

The batch holds an epoch and a list representing the unconsumed portion of a bounded array. A poll claims a slot before invoking its callback. A nested poll scans from that cursor, validating each registration and probing its current readiness. It claims at most one sibling and retires the scanned prefix. Only an exhausted search can consult the selector. A nonempty answer then replaces the old batch. An empty answer leaves the entire older suffix intact. Ordinary dispatch trusts the prior readiness observation but still checks registration validity. A pause preserves the cursor. A returning frame with a changed epoch stops without touching the replacement.

The intended mapping is the **native socket** path in [the event loop](../../src/cps/eventloop.nim). The epoch represents `ioBatch`. The suffix begins at `nextReady` and spans `pendingEvents`. The model's `seek` chooses the earliest positive observation during `findSibling`. The first eligible key is checked alone. A second nonblocking call checks every later eligible key only if the first is dry. Treat both probes as one search, using each key’s state at its own probe. An interruption of either call leaves the original suffix intact. The selector answer in `refill` stands for `fillReady`, and `claim` represents one slot of `dispatchIo`. A fallback path that can replace an unexamined suffix lacks the search premise. The proof does not cover that path.

| Result | Meaning |
| --- | --- |
| `quiescence` | Clearing a manual loop with no remaining handles retires only invalid keys and leaves the epoch unchanged. |
| `reactor_bound` | The turn bound also holds when the model allows that manual-loop shortcut. The observed empty-selector flag must imply that no registration is active. |
| `bounded` | Each transition preserves the capacity limit, including a replacement. |
| `stale_frame_stops`, `dry_probe_preserves` | Neither a displaced return nor an unsuccessful nested probe can modify the batch. |
| `probe_refines` | With a single set of observations the two-stage search returns exactly the same key and suffix as a scan of all eligible keys. |
| `probe_hit` | With independent observations at the two probes, a key that would pass either one cannot be skipped. Other peers can change readiness between probes. This proves the search step with an unchanged registration table. |
| `seek_hit` | A scan that would accept the target must find it or an earlier sibling. It cannot reach the refill branch. |
| `service` | With **r** older slots, **r + 1** enabled attempts suffice to enter the target callback. The proof derives rank decrease even when an older slot retires without invoking anything. |
| `turn_bound` | Partition the trace into **r + 1** blocks. With at least one enabled I/O action in each block of at most **d** scheduler actions, the callback is entered within **d × (r + 1)** actions. For an admitted batch of capacity **W**, this is at most **d × W**. |

An action is one attempt, nested entry, return to a cursor, or pause. Several actions can occur during one Nim poll. A poll or nested entry is enabled. A return is enabled only for the original epoch. Pauses and stale returns do not count as attempts. These tags are independent of which key gets service. The bound assumes no particular callback order, no service of a particular key within any predefined window, and no fixed recursion depth. It does require progress of the owner.

## Assumptions and limits

- The target is already in the suffix, remains eligible, and is observed ready whenever probed. The finite theorem supplies these observations over the chosen trace. Inputs after the first successful entry are irrelevant to that entry. A selector that never admits a ready socket defeats any bound from the time it became ready. Eventual admission needs selector fairness and continued selection. A numerical pre-admission bound needs a separate bound on observation.
- A single owner serializes cursor changes, registration lookup and callback entry. Kernel identity distinguishes descriptor reuse. The arming epoch invalidates stale notifications on a reused watch, even with unchanged identity. Epochs do not wrap. Withdrawal, replacement or disarming of the target ends its obligation. Other watches may change freely.
- Callback execution, including recursive work, must permit further scheduler progress. A blocked owner, indefinitely interrupted probe or infinite chain of non-I/O work can violate the block premise. Treat an interrupted probe with unchanged state as a pause. The model assigns no upper bound to callback duration.
- A successful entry means control transfers to the registered callback. It does not imply a successful byte transfer, completion of a future or unique service of a logical operation across renewals. A persistent watch may appear in a later selection. The overlap example checks that two nested calls share the cursor and ignore competing selector answers while a sibling is eligible.
- Lean checks the transition model. It does not establish that the generated Nim code implements these transitions, that a frame is valid in memory, that the kernel reports every eligible key, or that a real scheduler satisfies any particular **d**. Native regressions should replay displacement, overlapping reads, a dry prefix, an empty probe, same-filter rearm, descriptor reuse and stale frame return. Wall-clock pauses from scheduling or TCP recovery are outside this bound.

## Native correspondence

[Finite shared-cursor traces](../../tests/core/test_shared_cursor.nim) observe the real suffix after admission. The [renewal model](Renewals.md) covers a separate ordering obligation.

| Lean operation | Runtime observation |
| --- | --- |
| `refill` | `fillReady` advances `ioBatch` and resets the head only after a nonempty selection. |
| `claim` | On callback entry the observed suffix already excludes the current key. |
| `seek` on a nested entry | `findSibling` skips dry, cancelled and rearmed keys to reach the next eligible peer. An unproductive nested poll leaves live evidence intact. |
| `valid` | X remains readable on its retained filter. Only an admission in a newer epoch can deliver the replacement callback. |
| `pause` and `resume` | Queued work forces a worker yield. Matching frames consume the same suffix. Returning frames from an older epoch leave its replacement untouched. |

## Three traces

1. The first cohort is **A, dry peers, B, X, Y, C, D, E, U, T**. A drains
   the dry peers. B rearms X with a fresh byte and unregisters Y. Releasing
   Y's final capture enters the loop inside B. C and D each enter once more.
   The observed callback order must be **A B C D E U T**, with a maximum
   depth of five. From B onward the ranks ending in T must be **7, 4, 3,
   2, 1, 0**, with the exact original suffix in the original epoch. Y's
   original byte remains unread. Only after T may the rearmed X run. Worker
   and manual modes exercise 0, 1, 7 and 23 dry peers. The manual mode also
   exercises 55, filling all 64 slots.
2. **A B C** nest. C drains the last peer, polls without new input, checks
   exact cursor preservation, then admits three new peers. The first new
   callback yields. Each returning old frame must still see the two new
   pending keys. Two subsequent worker turns claim them in order. The dry
   peer receives a fresh byte and runs once.
3. In a manual loop with no wake handle, the first callback unregisters
   the whole cohort then polls. The runtime drops every retired token
   without advancing the epoch. This is the `quiescent` example of
   `reactorStep`. A dry socket that remains registered must instead keep
   its suffix. An interrupted sibling probe is a pause in this model.
   The [interruption tests](../../tests/io/test_io_syscalls.nim) inject
   two consecutive interrupts into each kind of auxiliary poll.

The claims start at admission. A single public poll can make several Lean
steps, including ordinary same-epoch resumes. These traces check concrete
entry order and progress, without deriving a bound on native selection,
thread scheduling, wall time or concurrent cancellation. Destructive
cancellation here means owner-side unregister releasing a captured object.

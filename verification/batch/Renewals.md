# Renewed watches across a nested poll

[Renewals.lean](Renewals.lean) models the native [socket selector](../../src/cps/private/socket_selector.nim) and the conflict check in [registerHandleSafe](../../src/cps/eventloop.nim).

| Model | Runtime correspondence |
| --- | --- |
| `Store.fifo`, `enqueue`, `unlink` | Follow `first` and `later` in order. A queued fd appears once. Rearming an already queued watch leaves its position unchanged. An unqueued active slot is unserved or delivered. |
| `reserve`, `forget` | `unregisterForReplacement` marks an undelivered slot as replacing while releasing its callback. A successful DEL retains the generation as a ticket. Explicit removal, a failed DEL or an already delivered grant clears the position. |
| `inspect`, `scan` | `recheck` visits at most 64 positions. A hold counts against that limit and produces no token. A dry or invalid live probe retires the position. A ready probe emits a generation-tagged token and leaves the position for the callback to claim. |
| `current`, `claim`, `renew` | `registration` rejects held and superseded tokens. `claimGrant` unlinks immediately before callback entry. The first rearm after delivery resets the grant. An unserved renewal enters the FIFO. |
| `install` | A matching reservation transfers priority on successful ADD. A failed ADD drops it. A conflicting nested install starts fresh and the outer live-slot check rejects the old caller. Reusing an explicitly withdrawn number cannot revive its grant. |

**Counterexample.** In the previous implementation, a nested recheck could pop fd 1 while its generation was temporarily zero. The outer install restored a nonzero queue ID. Later renewals saw the ID and skipped enqueueing. With fd 2 subsequently renewed, the old FIFO contained only **[2]**. The revised trace retains **[1, 2]**. This demonstrates lost priority, even though a later native event could still recover service. See the [nested replacement fixture](../../tests/core/test_nested_replacement.nim).

**Claim.** `eligible` restricts emitted tokens to ready generations. `nested_order` preserves the projected sequence and slots of any marked cohort through finite nested probes, peer callbacks and peer renewals. A marked slot must be held or observed ready and must receive no valid claim or rearm during that interval. Unmarked peers may run. `successful_del` and `restore` transfer a queued position to a fresh generation after a matching ADD. Old evidence becomes invalid.

The model assumes serialized owner operations, well-formed links and no generation aliasing. A [native comparison](../../tests/core/test_renewal_links.nim) checks the sequence against both directions of the intrusive list, queue membership and live counts across 8,192 deterministic transitions with 137 sockets. It also checks a held prefix longer than the 64-slot probe limit. Failed or interrupted probes that leave the queue untouched can be omitted. The model omits native selection order, event-loop epoch checks, handle repair, callback memory lifetime and pointer consistency. It gives no service bound under unbounded replacement or nested polling. The [ready-batch bound](README.md) starts after admission with a stable live registration.

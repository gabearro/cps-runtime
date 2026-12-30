# Exclusive TCP execution leases

[IdleLease.lean](IdleLease.lean) models one enrolled socket. Its owner keeps
the descriptor and its application state. Another worker can claim the next
message at an empty protocol boundary. The owner may run other callbacks
while the borrower is active.

## A second request during an owner pause

Start with an offered connection. A peer reads one message, sends its
response, and returns the lease. A second message arrives after the
return. The original owner remains paused throughout.

| Return policy | First message | Second message |
| --- | --- | --- |
| Queue the return for the owner | Served | Waits for owner progress |
| Renew the input hint and publish a fresh offer on the peer | Served | A peer can claim it |

The `owner_only_stall` theorem checks the first policy for any positive
number of eligible rounds. It always serves exactly one message. This
policy represents the initial lease prototype. The `peer_reoffer` theorem
checks the second policy with a single spare worker. It serves one
message per eligible round when each read succeeds, handlers finish,
no buffered input or pending write remains, service stays open, and the
next input hint can be armed.

The example models a fresh arrival after returning a lease. A pipeline
already in the borrower's buffer can finish without a second claim, so a
test that only sends a pipeline cannot distinguish the two policies.

## Mapping to the slot

The model uses one action for each synchronized slot decision. In
[idle_slots.nim](../../src/cps/private/idle_slots.nim), `Slot.key` identifies
the enrollment and `LeaseInfo.version` identifies the wait. Together
they correspond to a `Ticket`. A peer must also be the worker recorded
on the active lease. Reusing the same descriptor number requires a fresh
key. Each successful renewal advances the generation by two. The model
uses natural numbers. A bounded implementation must fall back before a
counter wraps.

The kernel hint carries the enrollment key. A peer then reads the live
version and checks for current input before claiming that version. A
delayed hint on the same enrollment can prompt a fresh probe. The
`no_replay` guarantee applies to the complete ticket observed by a probe.

| Action | Native decision |
| --- | --- |
| `probe` | `takeReady` and `claim` check the key, observed version, current readiness, task, deadline and admission before installing `LeaseClaimed`. |
| `owner` | `leaseRead` can defer to a borrower, reject stale input, report closure or authorize service. Only a local win counts as owner entry. |
| `publish` | `offerLease` advances the generation at a clean local boundary. |
| `finish` | `finish` verifies the original key, descriptor, version and worker. A successful auxiliary watch renewal allows immediate publication of the next odd generation. |
| `stop` | `retire` marks an active borrower for closure. Physical release waits for both parties to relinquish their interests. |
| `dispose` and `reuse` | Final disposal and a later enrollment with a larger key are separate model actions. |

`retiring` covers both `LeaseClosing` and `LeaseOrphan`. The two native
states distinguish which reactor still needs to finish cleanup. If the
borrower finishes first, `LeaseEnded` records a pending close and the
owner disposes of the socket after unregistering. If the owner unregisters
first, the borrower performs the final close. These last two logical
actions, `finish` and `dispose`, can share one native critical section.

An otherwise clean return can fail to renew its hint or find the
offering lane closed to further sharing. The owner takes responsibility
for this wait. In the model this is `keepOpen = true` and `rearmed = false`.
Revocation of an active lease, a stopped borrower or another terminal
close uses `stop` or `keepOpen = false`.
Partial input, handler suspension and blocked output retain the execution
right until the borrower finishes or cleans up. The abstraction assumes
that a caller only signals a clean return after reaching such a boundary.

## Safety and progress

`accounting` counts grants and accepted returns separately from the slot
phase over arbitrary finite histories. `exclusive` bounds their difference
between zero and one from any initial state without a borrower. `held`
prevents owner entry, a second grant and physical disposal during a lease,
including while the socket is retiring. `deferred_close` checks that the
matching return permits final disposal after a close request.

`eligibility`, `stale_return`, `wrong_peer` and `repeated_return` check
the identities on both sides of a claim. `no_replay` checks that an accepted
return permanently consumes that ticket. After any finite sequence of
events, a probe for that ticket cannot claim the socket and a delayed
return cannot end a later lease. This includes failed renewals that
leave the old generation in storage. `fallback` checks that the owner can
resume in this case.

An owner that has consumed its primary read notification or idle timer
needs a chance to restore it. The separate `Notice` model combines
`LeaseInfo.read` and `LeaseInfo.alarm` into one repair obligation.
`LeaseInfo.queued` coalesces repeated notifications into one outstanding
entry. If `repairLease` drains that entry during another lease, the next
return must make repair possible again. A repair entry grants no right to
service the socket.

`reoffer_bound` applies [IdleBatch.coverage](IdleBatch.lean) to a fresh
offer. For `p` peer lanes, `a` lanes ahead in the rotation and `q` earlier
hints in the target queue, a peer can claim the next ready message in
at most `q * p + a + 1` eligible spare turns. A spare worker must make
progress, the ready hint must stay visible, new hints must enter behind
it, and target-lane visits must acquire the lock and consume the head.
The socket must remain eligible, with no competing service consuming
the target first. The proof does not give a time bound for Linux
scheduling, TCP recovery or a suspended handler.

The proof checks the model. It assumes serialization at the shared slot
and does not verify selector internals, generated C, memory ordering or
the lifetime of managed references. The
[native regression](../../tests/mt/test_mt_idle_lease.nim) exercises 17
leases on three descriptors. The owner resumes with two leases active
and a saved readiness event for a third socket whose input has already
been consumed. The test checks the original descriptor numbers, exclusive
reads and the owner's ability to process fresh input.

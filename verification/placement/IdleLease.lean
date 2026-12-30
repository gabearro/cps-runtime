import IdleBatch

/-!
One enrolled plain TCP socket. An owner entry competes with a peer claim.
The winning peer alone can use the native descriptor until it returns.
An owner may still request closure while the peer is executing. Actions
below represent decisions at the slot, after synchronization. No step
executes a Nim callback or moves managed state between reactors.
-/
namespace IdleLease

structure Ticket where
  key : Nat
  generation : Nat
  deriving DecidableEq, Repr

-- Successful renewals advance the odd wait generation by two. At
-- exhaustion the implementation must decline renewal instead of wrapping.
def Ticket.fresh (t : Ticket) : Ticket := ⟨t.key, t.generation + 2⟩

inductive Phase where
  | localOnly
  | offered
  | leased (worker : Nat)
  | retiring (worker : Nat)
  | waitOwner
  | closePending
  | closed
  deriving DecidableEq, Repr

structure Slot where
  ticket : Ticket
  phase : Phase
  deriving DecidableEq, Repr

structure Probe where
  seen : Ticket
  readable : Bool
  pending : Bool
  beforeDeadline : Bool
  accepting : Bool
  deriving DecidableEq, Repr

inductive Policy where
  | ownerOnly
  | peerRearm
  deriving DecidableEq, Repr

/- A suspension, partially parsed message, or pending write has no clean
   return action. It retains the execution right until cleanup or completion.
   The stop action requests terminal closure. A successful owner publication
   follows one local turn at a clean boundary. -/
inductive Action where
  | probe (worker : Nat) (p : Probe)
  | owner
  | publish
  | stop
  | finish (worker : Nat) (token : Ticket) (keepOpen rearmed : Bool)
  | dispose
  | reuse (newKey : Nat)
  deriving Repr

-- Record observable actions separately from the slot's phase.
structure Result where
  after : Slot
  grants : Nat := 0
  returns : Nat := 0
  ownerRan : Bool := false
  released : Bool := false
  deriving DecidableEq, Repr

def unchanged (s : Slot) : Result := { after := s }

def step (policy : Policy) (s : Slot) : Action → Result
  | .probe worker p =>
      if s.phase = .offered ∧ p.seen = s.ticket ∧ p.readable = true ∧
          p.pending = true ∧ p.beforeDeadline = true ∧ p.accepting = true then
        { after := ⟨s.ticket, .leased worker⟩, grants := 1 }
      else unchanged s
  | .owner =>
      if s.phase = .offered ∨ s.phase = .waitOwner then
        { after := ⟨s.ticket, .localOnly⟩, ownerRan := true }
      else unchanged s
  | .publish =>
      if s.phase = .localOnly then unchanged ⟨s.ticket.fresh, .offered⟩
      else unchanged s
  | .stop =>
      match s.phase with
      | .leased w | .retiring w => unchanged ⟨s.ticket, .retiring w⟩
      | .closed => unchanged s
      | _ => unchanged ⟨s.ticket, .closePending⟩
  | .finish worker token keepOpen rearmed =>
      if token = s.ticket ∧ (s.phase = .leased worker ∨ s.phase = .retiring worker) then
        if s.phase = .retiring worker ∨ keepOpen = false then
          { after := ⟨s.ticket, .closePending⟩, returns := 1 }
        else if policy = .peerRearm ∧ rearmed = true then
          { after := ⟨s.ticket.fresh, .offered⟩, returns := 1 }
        else
          { after := ⟨s.ticket, .waitOwner⟩, returns := 1 }
      else unchanged s
  | .dispose =>
      if s.phase = .closePending then
        { after := ⟨s.ticket, .closed⟩, released := true }
      else unchanged s
  | .reuse nextKey =>
      if s.phase = .closed ∧ s.ticket.key < nextKey then
        unchanged ⟨⟨nextKey, 1⟩, .localOnly⟩
      else unchanged s

def outstanding : Phase → Nat
  | .leased _ | .retiring _ => 1
  | _ => 0

private theorem balance (rule : Policy) (s : Slot) (a : Action) :
    outstanding s.phase + (step rule s a).grants =
    outstanding (step rule s a).after.phase + (step rule s a).returns := by
  rcases s with ⟨t, phase⟩
  cases a <;> cases phase <;> simp [step, unchanged]
  all_goals (repeat' split) <;> rfl

-- Count successful claims and matching returns over arbitrary histories.
-- Duplicate returns and repeated close requests are permitted inputs.
def run (rule : Policy) : Slot → List Action → Result
  | s, [] => unchanged s
  | s, a :: rest =>
      let first := step rule s a
      let tail := run rule first.after rest
      { after := tail.after, grants := first.grants + tail.grants,
        returns := first.returns + tail.returns,
        ownerRan := first.ownerRan || tail.ownerRan,
        released := first.released || tail.released }

theorem accounting (rule : Policy) (s : Slot) (actions : List Action) :
    outstanding s.phase + (run rule s actions).grants =
    outstanding (run rule s actions).after.phase + (run rule s actions).returns := by
  induction actions generalizing s with
  | nil => simp [run, unchanged]
  | cons a rest ih =>
    have first := balance rule s a
    have tail := ih (step rule s a).after
    simp only [run]
    omega

theorem exclusive (rule : Policy) (s : Slot) (actions : List Action)
    (initial : outstanding s.phase = 0) :
    (run rule s actions).returns ≤ (run rule s actions).grants ∧
    (run rule s actions).grants ≤ (run rule s actions).returns + 1 := by
  have inv := accounting rule s actions
  have cap : ∀ p : Phase, outstanding p ≤ 1 := by
    intro p
    cases p <;> simp [outstanding]
  have bound := cap (run rule s actions).after.phase
  omega

-- This applies also to a stale readiness callback, a second helper, a
-- timer requesting closure, and an attempt to recycle a descriptor.
theorem held (rule : Policy) (s : Slot) (a : Action)
    (occupied : outstanding s.phase = 1) :
    (step rule s a).grants = 0 ∧ (step rule s a).ownerRan = false ∧
    (step rule s a).released = false := by
  rcases s with ⟨t, phase⟩
  cases phase <;> simp [outstanding] at occupied
  all_goals cases a <;> simp [step, unchanged]
  all_goals (repeat' split) <;> simp

theorem eligibility (rule : Policy) (s : Slot) (w : Nat) (p : Probe)
    (won : (step rule s (.probe w p)).grants = 1) :
    s.phase = .offered ∧ p.seen = s.ticket ∧ p.readable = true ∧
    p.pending = true ∧ p.beforeDeadline = true ∧ p.accepting = true := by
  simp only [step] at won
  split at won
  · assumption
  · simp [unchanged] at won

theorem stale_return (rule : Policy) (s : Slot) (w : Nat) (old : Ticket) (keep armed : Bool)
    (stale : old.key ≠ s.ticket.key ∨ old.generation ≠ s.ticket.generation) :
    step rule s (.finish w old keep armed) = unchanged s := by
  have changed : old ≠ s.ticket := by
    intro h
    rw [h] at stale
    simp at stale
  simp [step, changed]

theorem wrong_peer (rule : Policy) (t : Ticket) (w other : Nat) (keep armed : Bool)
    (different : w ≠ other) :
    step rule ⟨t, .leased w⟩ (.finish other t keep armed) = unchanged ⟨t, .leased w⟩ ∧
    step rule ⟨t, .retiring w⟩ (.finish other t keep armed) = unchanged ⟨t, .retiring w⟩ := by
  simp [step, different]

-- The original worker may close while a peer is active. Until the peer
-- returns, even a second disposal attempt cannot free the descriptor.
theorem deferred_close (rule : Policy) (t : Ticket) (w : Nat) (keep armed : Bool) :
    let s : Slot := ⟨t, .leased w⟩
    let closing := (step rule s .stop).after
    let back := (step rule closing (.finish w t keep armed)).after
    outstanding closing.phase = 1 ∧ (step rule closing .dispose).released = false ∧
    back.phase = .closePending ∧ (step rule back .dispose).released = true := by
  simp [step, outstanding, unchanged]

def eligible (t : Ticket) : Probe := ⟨t, true, true, true, true⟩

theorem fallback (t : Ticket) (w other : Nat) :
    let back := step .peerRearm ⟨t, .leased w⟩ (.finish w t true false)
    (step .peerRearm back.after (.probe other (eligible t))).grants = 0 ∧
    (step .peerRearm back.after .owner).ownerRan = true := by
  simp [step, unchanged]

-- A repeated return from the same worker cannot release its next claim,
-- even when both claims used the same slot and numeric descriptor.
theorem repeated_return (t : Ticket) (w : Nat) :
    let back := step .peerRearm ⟨t, .leased w⟩ (.finish w t true true)
    let next := step .peerRearm back.after (.probe w (eligible t.fresh))
    next.after = ⟨t.fresh, .leased w⟩ ∧
    step .peerRearm next.after (.finish w t true true) = unchanged next.after := by
  have different : t ≠ t.fresh := by
    intro same
    have impossible := congrArg Ticket.generation same
    simp [Ticket.fresh] at impossible
  simp [step, eligible, different]

/- A failed rearm can leave the old generation in storage even though
   the corresponding grant is spent. Order a local or terminal phase
   just after that generation, before the next odd offer. A new enrollment
   advances the key and may restart its generation from the beginning. -/
private def spent : Phase → Nat
  | .offered | .leased _ | .retiring _ => 0
  | _ => 1

private def past (old : Ticket) (s : Slot) : Prop :=
  old.key < s.ticket.key ∨
  (old.key = s.ticket.key ∧ old.generation < s.ticket.generation + spent s.phase)

private theorem stay_past (rule : Policy) (t : Ticket) (s : Slot) (a : Action)
    (done : past t s) : past t (step rule s a).after := by
  rcases s with ⟨ticket, phase⟩
  cases a <;> cases phase <;> simp [step, unchanged]
  all_goals (repeat' split) <;> simp [past, spent, Ticket.fresh] at * <;> omega

private theorem later (rule : Policy) (t : Ticket) (s : Slot) (rest : List Action)
    (done : past t s) : past t (run rule s rest).after := by
  induction rest generalizing s with
  | nil => exact done
  | cons a rest ih => exact ih _ (stay_past rule t s a done)

private theorem relinquished (rule : Policy) (s : Slot) (w : Nat) (t : Ticket)
    (keep armed : Bool) (accepted : (step rule s (.finish w t keep armed)).returns = 1) :
    past t (step rule s (.finish w t keep armed)).after := by
  simp only [step] at accepted ⊢
  split
  · rename_i h
    rw [h.1]
    (repeat' split) <;> simp [past, spent, Ticket.fresh] <;> omega
  · rename_i h
    simp [h, unchanged] at accepted

-- A consumed offer can never be claimed or returned again, even after
-- arbitrarily many successful claims, failed rearms and re-enrollments.
theorem no_replay (rule : Policy) (s : Slot) (t : Ticket) (w other : Nat)
    (keep armed keepAgain armedAgain : Bool) (rest : List Action)
    (accepted : (step rule s (.finish w t keep armed)).returns = 1) :
    let returned := (step rule s (.finish w t keep armed)).after
    let future := (run rule returned rest).after
    step rule future (.finish other t keepAgain armedAgain) = unchanged future ∧
      (step rule future (.probe other (eligible t))).grants = 0 := by
  let returned := (step rule s (.finish w t keep armed)).after
  let future := (run rule returned rest).after
  have done : past t future :=
    later rule t returned rest (relinquished rule s w t keep armed accepted)
  have wrong : ¬ (t = future.ticket ∧
      (future.phase = .leased other ∨ future.phase = .retiring other)) := by
    rintro ⟨eq, h | h⟩ <;> simp [past, eq, h, spent] at done
  constructor
  · change step rule future (.finish other t keepAgain armedAgain) = unchanged future
    simp only [step, if_neg wrong]
  · change (step rule future (.probe other (eligible t))).grants = 0
    simp only [step, eligible]
    split
    · rename_i h
      simp [past, h.1, h.2.1, spent] at done
    · rfl

-- One spare worker attempts one fresh read per round. It handles one
-- complete message and hands back an empty connection on each win.
-- The original owner takes no steps.
def replies (rule : Policy) : Slot → Nat → Nat
  | _, 0 => 0
  | s, rounds + 1 =>
      let winner := step rule s (.probe 1 (eligible s.ticket))
      if winner.grants = 0 then replies rule s rounds
      else (replies rule (step rule winner.after (.finish 1 s.ticket true true)).after rounds) + 1

private theorem blocked (t : Ticket) (rounds : Nat) :
    replies .ownerOnly ⟨t, .waitOwner⟩ rounds = 0 := by
  induction rounds with
  | zero => rfl
  | succ n ih => simp [replies, step, unchanged, ih]

theorem owner_only_stall (t : Ticket) (rounds : Nat) :
    replies .ownerOnly ⟨t, .offered⟩ (rounds + 1) = 1 := by
  simp [replies, step, eligible, blocked]

theorem peer_reoffer (t : Ticket) (rounds : Nat) :
    replies .peerRearm ⟨t, .offered⟩ rounds = rounds := by
  induction rounds generalizing t with
  | zero => rfl
  | succ n ih => simp [replies, step, eligible, ih]

example : replies .ownerOnly ⟨⟨4, 3⟩, .offered⟩ 2 = 1 := by decide
example : replies .peerRearm ⟨⟨4, 3⟩, .offered⟩ 2 = 2 := by decide

-- When the previous borrower is done, a revised hint joins the same
-- rotation as any other ready boundary. Use the existing spare-turn
-- bound. The probe still must refer to this new generation.
def nextGrant (t : Ticket) (oldPeer nextPeer : Nat)
    (other : Nat → Nat → Bool) (extra : Nat → Nat)
    (peers cap turns ahead queued : Nat) : Nat :=
  let back := step .peerRearm ⟨t, .leased oldPeer⟩ (.finish oldPeer t true true)
  if IdleBatch.served other extra peers cap turns ahead queued then
    (step .peerRearm back.after (.probe nextPeer (eligible t.fresh))).grants
  else 0

theorem reoffer_bound (t : Ticket) (oldPeer nextPeer : Nat)
    (other : Nat → Nat → Bool) (extra : Nat → Nat)
    (peers cap turns ahead queued : Nat) (positive : 0 < peers)
    (budget : queued * peers + ahead < turns) :
    nextGrant t oldPeer nextPeer other extra peers cap turns ahead queued = 1 := by
  have served := IdleBatch.coverage other extra peers cap turns ahead queued positive budget
  simp [nextGrant, served, step, eligible]

/- Keep the obligation to repair the owner's selector separate from the
   authorization to serve. Coalescing counts enqueued entries, independent
   of the number of bytes written to a wake pipe. -/
inductive Notice where
  | none
  | observed
  | queued
  deriving DecidableEq, Repr

def observe : Notice → Notice
  | .queued => .queued
  | _ => .observed

def notify : Notice → Notice × Nat
  | .observed => (.queued, 1)
  | s => (s, 0)

def repair (busy : Bool) : Notice → Notice
  | .queued => if busy then .observed else .none
  | n => n

theorem coalesced (n : Notice) :
    let first := notify (observe n)
    first.1 = .queued ∧ first.2 + (if n = .queued then 1 else 0) = 1 ∧
    notify first.1 = (.queued, 0) := by
  cases n <;> decide

-- Draining a repair notice can race with the next grant. If a peer is
-- busy again, a further return must discharge the new repair obligation.
theorem repair_during_lease :
    notify (repair true .queued) = (.queued, 1) ∧
    notify (repair false .queued) = (.none, 0) := by decide

end IdleLease

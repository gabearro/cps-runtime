import IdleLease

/-!
Each visit is an independent opportunity at the source lane lock. A
failed acquisition is outside the progress bound. A single turn stops
on deferral. No clock or worker heartbeat is an input to admission.
-/
namespace LeaseProgress

open IdleLease

structure Batch where
  generation : Nat
  selected : Nat
  executing : Bool
  deriving DecidableEq, Repr

structure Ledger where
  previous : Batch
  spent : Nat
  deriving DecidableEq, Repr

def debit (l : Ledger) (s : Batch) : Nat :=
  if l.previous.generation = s.generation then l.spent else 0

def surplus (l : Ledger) (s : Batch) : Bool :=
  decide (l.previous = s ∧ debit l s + 1 < s.selected)

inductive Visit where
  | missed
  | defer (ticket : Ticket) (armed : Bool)
  | attempt (worker : Nat)
  deriving DecidableEq, Repr

-- A witness belongs to one enrollment and one clean-boundary wait.
-- "visible" includes a successful poll for input on that wait. An
-- attempt still needs the ordinary synchronized slot transition.
def visit (t : Ticket) (seen : Option Ticket) (w : Nat) (l : Ledger)
    (s : Batch) (visible rearmed : Bool) : Visit :=
  if visible then
    if surplus l s || decide (seen = some t) then .attempt w
    else .defer t rearmed
  else .missed

theorem preference (t : Ticket) (w : Nat) (l : Ledger) (s : Batch)
    (progress : l.previous ≠ s) (armed : Bool) :
    visit t none w l s true armed = .defer t armed := by
  simp [visit, surplus, progress]

theorem replacement (t old : Ticket) (changed : old ≠ t)
    (w : Nat) (l : Ledger) (s : Batch) (quiet : surplus l s = false) :
    visit t (some old) w l s true true = .defer t true := by
  simp [visit, changed, quiet]

theorem second (t : Ticket) (w : Nat) (l : Ledger) (s : Batch) :
    visit t (some t) w l s true true = .attempt w := by
  simp [visit]

-- spareA and spareB can be different workers. All owner observations can
-- change between them, even if they saw no publication at all at first.
def pair (t : Ticket) (spareA spareB : Nat) (l k : Ledger) (s r : Batch)
    (first secondVisible rearm : Bool) : Visit :=
  match visit t none spareA l s first rearm with
  | .defer seen armed =>
      visit t (some seen) spareB k r (armed && secondVisible) true
  | answer => answer

theorem two_visits (t : Ticket) (a b : Nat) (l k : Ledger) (s r : Batch) :
    pair t a b l k s r true true true = .attempt a ∨
    pair t a b l k s r true true true = .attempt b := by
  cases h : surplus l s <;> simp [pair, visit, h]

-- "attempt" can be stale by the time the slot is checked. Neither the
-- hint nor any progress reading can bypass the lease eligibility check.
def applyVisit (x : Slot) (p : Probe) : Visit → Result
  | .attempt w => step .peerRearm x (.probe w p)
  | _ => unchanged x

theorem eligible_only (x : Slot) (p : Probe) (v : Visit)
    (won : (applyVisit x p v).grants = 1) :
    x.phase = .offered ∧ p.seen = x.ticket ∧ p.readable = true ∧
    p.pending = true ∧ p.beforeDeadline = true ∧ p.accepting = true := by
  cases v with
  | attempt w => exact eligibility .peerRearm x w p won
  | _ => simp [applyVisit, unchanged] at won

theorem owner_first (t : Ticket) (p : Probe) (v : Visit) :
    let here := step .peerRearm ⟨t, .offered⟩ .owner
    here.ownerRan = true ∧ (applyVisit here.after p v).grants = 0 := by
  cases v <;> simp [step, applyVisit, unchanged]

theorem peer_first (t : Ticket) (a : Nat) (p : Probe) (v : Visit) :
    let here := applyVisit ⟨t, .offered⟩ (eligible t) (.attempt a)
    here.grants = 1 ∧ (applyVisit here.after p v).grants = 0 ∧
    (step .peerRearm here.after .owner).ownerRan = false := by
  cases v <;> simp [applyVisit, step, eligible, unchanged]

-- Each round includes an independently bounded number of earlier hints.
-- The rearmed entry can join behind new arrivals. It need not keep its
-- previous position. See IdleBatch.coverage for the queue assumptions.
def rescue (t : Ticket) (a b : Nat) (l k : Ledger) (s r : Batch)
    (first secondVisible rearm : Bool) : Nat :=
  let v := pair t a b l k s r first secondVisible rearm
  (applyVisit ⟨t, .offered⟩ (eligible t) v).grants

theorem rotation_bound (t : Ticket) (a b : Nat) (l k : Ledger) (s r : Batch)
    (otherA otherB : Nat → Nat → Bool) (extraA extraB : Nat → Nat)
    (peers cap turnsA aheadA queuedA turnsB aheadB queuedB : Nat)
    (positive : 0 < peers)
    (budgetA : queuedA * peers + aheadA < turnsA)
    (budgetB : queuedB * peers + aheadB < turnsB) :
    rescue t a b l k s r
      (IdleBatch.served otherA extraA peers cap turnsA aheadA queuedA)
      (IdleBatch.served otherB extraB peers cap turnsB aheadB queuedB) true = 1 := by
  rw [IdleBatch.coverage otherA extraA peers cap turnsA aheadA queuedA positive budgetA,
      IdleBatch.coverage otherB extraB peers cap turnsB aheadB queuedB positive budgetB]
  rcases two_visits t a b l k s r with h | h <;>
    simp [rescue, h, applyVisit, step, eligible]

-- Counterexample. Consuming a one-shot without rearming it can strand
-- a single ready socket even with unlimited spare turns and a free lane.
def silent : Batch := ⟨0, 0, false⟩
def emptyLedger : Ledger := ⟨silent, 0⟩

theorem lost_hint (t : Ticket) (a b : Nat) (l : Ledger) (s : Batch)
    (next : Bool) :
    rescue t a b emptyLedger l silent s true next false = 0 := by
  simp [rescue, pair, visit, surplus, emptyLedger, silent, applyVisit, unchanged]

-- Discarding the socket witness whenever an unrelated batch changes can
-- indefinitely renew preference. Two successive changes already differ
-- from the correct policy, even for one readable ticket.
example :
    let t : Ticket := ⟨9, 3⟩
    let x : Batch := ⟨1, 1, true⟩
    let y : Batch := ⟨2, 1, true⟩
    visit t none 1 emptyLedger x true true = .defer t true ∧
    visit t none 2 ⟨x, 0⟩ y true true = .defer t true ∧
    rescue t 1 2 emptyLedger ⟨x, 0⟩ x y true true true = 1 := by decide

-- A list supplies at most the remaining bounded probes. Every item has
-- a fresh snapshot, the last sample under the lock, any intervening
-- successful grants from other helpers, and local availability.
structure Check where
  current : Batch
  previous : Batch
  others : Nat
  spare : Bool
  deriving Repr

def extras (anchor : Batch) : Nat → List Check → Nat
  | _, [] => 0
  | spent, c :: cs =>
      if c.spare = true ∧ c.current = anchor ∧ c.previous = anchor ∧
          spent + c.others + 1 < anchor.selected then
        1 + extras anchor (spent + c.others + 1) cs
      else 0

theorem reserve (s : Batch) (spent : Nat) (checks : List Check) :
    extras s spent checks ≤ checks.length ∧
    extras s spent checks ≤ s.selected - (spent + 1) := by
  induction checks generalizing spent with
  | nil => simp [extras]
  | cons c cs ih =>
    rw [extras, List.length_cons]
    split
    · rename_i h
      obtain ⟨_, _, _, enough⟩ := h
      have limits := ih (spent + c.others + 1)
      omega
    · omega

theorem reconsider (s : Batch) (spent : Nat) (c : Check) (cs : List Check)
    (change : c.spare = false ∨ c.current ≠ s ∨ c.previous ≠ s) :
    extras s spent (c :: cs) = 0 := by
  rcases change with h | h | h <;> simp [extras, h]

-- Two more grants fit after the initial grant from a four-entry batch.
-- A competing helper can use one of those places.
example :
    let s : Batch := ⟨42, 4, true⟩
    let c : Check := ⟨s, s, 0, true⟩
    extras s 1 [c, c, c] = 2 ∧
    extras s 1 [⟨s, s, 1, true⟩, c, c] = 1 := by decide

/- One subscription and one lock retry. Start when the helper has
   published its interest. If the second try finds the lock busy, a
   succeeding unlock must service this subscription, unless an earlier
   unlock already picked it up. Multiple releases may coalesce.
   The "omitted" bit models a ppoll array that may have been prepared
   before the wake byte arrives. -/
inductive Subscription where
  | checking | waiting | clear | sending | signalled
  deriving DecidableEq, Repr

structure Watch where
  phase : Subscription
  omitted : Bool
  deriving DecidableEq, Repr

inductive RaceStep where
  | busy | preparePoll | notify | signal | handleWake
  deriving DecidableEq, Repr

def retryStep (x : Watch) : RaceStep → Watch
  | .busy =>
    if x.phase = .checking then { x with phase := .waiting } else x
  | .preparePoll => { x with omitted := decide (x.phase = .waiting) }
  | .notify =>
    match x.phase with
    | .waiting => { x with phase := .sending }
    | .checking => { x with phase := .clear }
    | _ => x
  | .signal =>
    if x.phase = .sending then { x with phase := .signalled } else x
  | .handleWake =>
    if x.phase = .signalled then ⟨.clear, false⟩ else x

def protectedPoll (x : Watch) : Bool :=
  !x.omitted || x.phase == .waiting || x.phase == .sending || x.phase == .signalled

private theorem retainWake (x : Watch) (a : RaceStep) :
    protectedPoll x = true → protectedPoll (retryStep x a) = true := by
  rcases x with ⟨phase, omitted⟩
  cases phase <;> cases omitted <;> cases a <;> decide

theorem retry_wake (actions : List RaceStep) :
    protectedPoll (actions.foldl retryStep ⟨.checking, false⟩) = true := by
  suffices ∀ x : Watch, protectedPoll x = true →
      protectedPoll (actions.foldl retryStep x) = true from this _ rfl
  induction actions with
  | nil => exact fun _ h => h
  | cons a rest ih =>
    intro x h
    exact ih _ (retainWake x a h)

theorem retry_order :
    let start : Watch := ⟨.checking, false⟩
    let early : List RaceStep := [.notify, .busy, .preparePoll]
    let late : List RaceStep := [.busy, .preparePoll, .notify, .signal]
    early.foldl retryStep start = ⟨.clear, false⟩ ∧
    late.foldl retryStep start = ⟨.signalled, true⟩ := by decide

-- Clearing the ticket without notifying a helper that has already
-- prepared its poll would leave it waiting for an unrelated event.
example :
    let before : Watch := [.busy, .preparePoll].foldl retryStep ⟨.checking, false⟩
    protectedPoll { before with phase := .clear } = false := by decide

end LeaseProgress

import Std

/-!
Specification of service for a due cohort. No queue or heap is assumed.

At the observation boundary a live registration is due, with `peers`
other live registrations in the current cohort. Later arrivals never
join the current cohort, even with an earlier requested timestamp. The
service bound permits any order inside the cohort. Chronology separately
checks deadline order. Renewal and replacement both create new arrivals. Peers may
cancel. The tracked timer is never cancelled or reset. All callbacks
return. Deadline classes, wall time and runtime data structures are not
part of this contract.
-/
namespace DueService

structure Due where
  peers : Nat
  waiting : Bool
  later : Nat

inductive Service where
  | idle
  | tracked
  | other

def count (q : Due) : Nat :=
  q.peers + q.later + (if q.waiting then 1 else 0)

-- A choice, not a prescribed ordering. Once the cohort is empty, the
-- next service opportunity can immediately admit the waiting arrivals.
def serve : Due → Bool → Service × Due
  | ⟨0, false, 0⟩, _ => (.idle, ⟨0, false, 0⟩)
  | ⟨0, false, n + 1⟩, _ => (.other, ⟨n, false, 0⟩)
  | ⟨0, true, n⟩, _ => (.tracked, ⟨0, false, n⟩)
  | ⟨k + 1, true, n⟩, true => (.tracked, ⟨k + 1, false, n⟩)
  | ⟨k + 1, true, n⟩, false => (.other, ⟨k, true, n⟩)
  | ⟨k + 1, false, n⟩, _ => (.other, ⟨k, false, n⟩)

-- No idle service while due work exists, exactly one live registration
-- discharged per busy opportunity, and no loss of the tracked registration.
theorem workConserving (q : Due) (choice : Bool) :
    ((serve q choice).1 = .idle ↔ count q = 0) ∧
    count (serve q choice).2 = count q - 1 ∧
    ((serve q choice).2.waiting = true ↔
      q.waiting = true ∧ (serve q choice).1 ≠ .tracked) := by
  rcases q with ⟨k, w, n⟩
  cases k <;> cases w <;> cases n <;> cases choice <;>
    simp [serve, count] <;> omega

def debt (q : Due) : Nat := if q.waiting then q.peers + 1 else 0

theorem serveProgress (q : Due) (choice : Bool) :
    debt (serve q choice).2 ≤ debt q - 1 := by
  rcases q with ⟨k, w, n⟩
  cases k <;> cases w <;> cases n <;> cases choice <;>
    simp [serve, debt] <;> omega

structure Opportunity where
  cancelledPeers : Nat
  chooseTracked : Bool
  arrivals : Nat

def beforeService (q : Due) (a : Opportunity) : Due :=
  { q with peers := q.peers - a.cancelledPeers }

def step (q : Due) (a : Opportunity) : Due :=
  let rest := (serve (beforeService q a) a.chooseTracked).2
  { rest with later := rest.later + a.arrivals }

theorem progress (q : Due) (a : Opportunity) :
    debt (step q a) ≤ debt q - 1 := by
  change debt (serve (beforeService q a) a.chooseTracked).2 ≤ debt q - 1
  have h := serveProgress (beforeService q a) a.chooseTracked
  have shrink : debt (beforeService q a) ≤ debt q := by
    unfold debt beforeService
    cases q.waiting <;> simp <;> omega
  omega

def run (q : Due) : List Opportunity → Due
  | [] => q
  | a :: xs => run (step q a) xs

theorem remaining (q : Due) (xs : List Opportunity) :
    debt (run q xs) ≤ debt q - xs.length := by
  induction xs generalizing q with
  | nil => simp [run]
  | cons a xs ih =>
    simp only [run, List.length_cons]
    have h := ih (step q a)
    have h' := progress q a
    omega

-- Sharp service cost: with N initially due, no more than N timer
-- opportunities, independent of the number of renewals or cancellations.
theorem boundedService (k later : Nat) (xs : List Opportunity)
    (enough : k + 1 ≤ xs.length) :
    (run ⟨k, true, later⟩ xs).waiting = false := by
  have h := remaining ⟨k, true, later⟩ xs
  have zero : debt (run ⟨k, true, later⟩ xs) = 0 := by
    have start : debt ⟨k, true, later⟩ = k + 1 := rfl
    omega
  unfold debt at zero
  cases hw : (run ⟨k, true, later⟩ xs).waiting <;> simp [hw] at zero ⊢

-- A completed service turn with all four classes runnable grants at
-- least one opportunity to each. Any extra ready, post or I/O work
-- interleaved before or after a timer does not count as a timer service.
structure Turn where
  timer : Opportunity
  extraTimers : List Opportunity
  extraReady : Nat
  extraPosts : Nat
  extraIo : Nat

def timerGrants : List Turn → List Opportunity
  | [] => []
  | t :: ts => t.timer :: (t.extraTimers ++ timerGrants ts)

theorem atLeastOne (ts : List Turn) : ts.length ≤ (timerGrants ts).length := by
  induction ts with
  | nil => simp [timerGrants]
  | cons t ts ih =>
    simp only [timerGrants, List.length_cons, List.length_append]
    omega

theorem boundedTurns (k later : Nat) (ts : List Turn) (enough : k + 1 ≤ ts.length) :
    (run ⟨k, true, later⟩ (timerGrants ts)).waiting = false :=
  boundedService k later _ (Nat.le_trans enough (atLeastOne ts))

-- With two peers first, even an arbitrarily replenished later cohort
-- leaves a third service slot for the tracked timer.
def renewal : Opportunity := ⟨0, false, 1⟩
example : (run ⟨2, true, 0⟩ [renewal, renewal]).waiting = true := by decide
example : (run ⟨2, true, 0⟩ [renewal, renewal, renewal]).waiting = false := by decide
example : (run ⟨2, true, 0⟩ [⟨1, false, 100⟩, renewal]).waiting = false := by decide

end DueService

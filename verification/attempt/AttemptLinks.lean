import Attempt

/-!
An independent contract for arbitrary immutable chains of linked wrappers.
A request names every wrapper on its path to the common underlying transfer.
The source itself has an empty path. A path is live exactly when none of its
wrappers has independently settled. Settlement is fixed at the retry boundary.
This models the decision before result forwarding and callbacks.
-/
namespace AttemptLinks
open Attempt

abbrev Path := List Nat

def live (settled : List Nat) (path : Path) : Bool :=
  path.all (fun n => !(settled.contains n))

/-- Request order breaks ties between still-eligible paths. -/
def winner (settled : List Nat) (requests : List Path) : Option Path :=
  requests.find? (live settled)

def decision (settled : List Nat) (requests : List Path) : Option Nat → Outcome
  | some n => .value n
  | none => if (winner settled requests).isSome then .cancelled else .pending

theorem liveRequestForcesCancellation (settled : List Nat) (p : Path)
    (valid : live settled p = true) (earlier later : List Path) :
    decision settled (earlier ++ p :: later) none = .cancelled := by
  induction earlier with
  | nil => simp [decision, winner, valid]
  | cons a rest ih =>
    cases h : live settled a with
    | true => simp [decision, winner, h]
    | false => simpa [decision, winner, List.find?, h] using ih

theorem directSurvivesAnySettlements (settled : List Nat) (earlier later : List Path) :
    decision settled (earlier ++ [] :: later) none = .cancelled :=
  liveRequestForcesCancellation settled [] rfl earlier later

theorem allSettledAllowsRetry (settled : List Nat) (requests : List Path)
    (inactive : ∀ p ∈ requests, live settled p = false) :
    decision settled requests none = .pending := by
  induction requests with
  | nil => rfl
  | cons p ps ih =>
    have h := inactive p (by simp)
    have rest := ih (fun q hq => inactive q (List.mem_cons_of_mem _ hq))
    simpa [decision, winner, List.find?, h] using rest

-- The sibling exercise uses 1 -> 2 -> source and 3 -> source.
theorem siblingControls :
    winner [] [[1, 2], [3]] = some [1, 2] ∧
    winner [1] [[1, 2], [3]] = some [3] ∧
    winner [2] [[1, 2], [3]] = some [3] ∧
    winner [1, 3] [[1, 2], [3]] = none := by
  decide

end AttemptLinks

import Std

/-!
Observable contract for a single source, its linked wrapper and an outstanding
transfer. A caller may settle the wrapper independently. During a lease the
source remains unavailable. A commit is irrevocable, including when a caller
asked to cancel while waiting. After an incomplete transfer a direct request
is binding even if the wrapper has already settled.

An episode covers requests which have returned before the owner reports the
transfer result. There is no competing source publisher *after* that report.
The history has no callbacks, implementation states, tokens or atomic fields.
-/
namespace Attempt

inductive Request where
  | cancelSource
  | cancelWrapper
  | settleWrapper (value : Nat)
  | offerSource (value : Nat)
  deriving DecidableEq, Repr

inductive Outcome where
  | pending
  | cancelled
  | value (n : Nat)
  deriving DecidableEq, Repr

def firstSettlement : List Request → Option Nat
  | [] => none
  | .settleWrapper n :: _ => some n
  | _ :: xs => firstSettlement xs

/-- Give a linked cancellation effect while the wrapper is still waiting.
An independently settled wrapper cannot waive a direct request. -/
def owed (xs : List Request) : Bool :=
  if Request.cancelSource ∈ xs then true
  else if Request.cancelWrapper ∈ xs then (firstSettlement xs).isNone
  else false

def observe (xs : List Request) (source : Outcome) : Outcome × Outcome :=
  (source, match firstSettlement xs with
           | some n => .value n
           | none => source)

def borrowed (xs : List Request) := observe xs .pending

structure Episode where
  requests : List Request
  committed : Option Nat  -- none includes a short transfer with a suffix
  deriving Repr

/-- Only an incomplete, uncancelled attempt authorizes a retry. -/
def sourceResult : List Episode → Outcome
  | [] => .pending
  | ⟨_, some n⟩ :: _ => .value n
  | ⟨xs, none⟩ :: rest => if owed xs then .cancelled else sourceResult rest

theorem noEarlyPublication (xs : List Request) :
    (borrowed xs).1 = .pending := rfl

theorem committedAlwaysWins (xs : List Request) (n : Nat) (later : List Episode) :
    sourceResult (⟨xs, some n⟩ :: later) = .value n := rfl

theorem directCancellationSticks (before after : List Request) (later : List Episode) :
    sourceResult (⟨before ++ Request.cancelSource :: after, none⟩ :: later) =
      .cancelled := by
  simp [sourceResult, owed]

theorem wrapperIndependent (xs : List Request) (source : Outcome) (n : Nat)
    (h : firstSettlement xs = some n) :
    observe xs source = (source, .value n) := by
  simp [observe, h]

/-- Any number of authorized retries can precede either terminal outcome. -/
theorem retryPrefix (prior later : List Episode)
    (quiet : ∀ a ∈ prior, a.committed = none ∧ owed a.requests = false) :
    sourceResult (prior ++ later) = sourceResult later := by
  induction prior with
  | nil => rfl
  | cons a rest ih =>
    obtain ⟨xs, result⟩ := a
    have first := quiet ⟨xs, result⟩ (by simp)
    change result = none ∧ owed xs = false at first
    have tail := ih (fun a ha => quiet a (List.mem_cons_of_mem _ ha))
    rw [first.1]
    simp [sourceResult, first.2, tail]

end Attempt

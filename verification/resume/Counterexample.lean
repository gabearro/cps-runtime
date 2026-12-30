import Resume

/-! Deliberately bad policies. These examples test the strength of the
    contract. They are not claims about any particular runtime version. -/
namespace Resume.Negative

def policy (act : View → Input → Effect View) : Machine View :=
  ⟨initial, fun _ => True, id, act⟩

/-- A reusable callback looks only at whether some task is parked. -/
def reused (s : View) (e : Input) : Effect View :=
  match e with
  | .deliver k =>
    if s.phase = .waiting then ⟨⟨s.frontier + 1, .running⟩, [k], 1⟩
    else ⟨s, [], 0⟩
  | _ => ideal s e

def stale : List Input := [.deliver 0, .park, .delay, .deliver 0]

theorem stale_steals_successor :
    (walk ideal initial stale).entries = [0] ∧
    (walk ideal initial stale).state = ⟨1, .waiting⟩ ∧
    (walk reused initial stale).entries = [0, 0] ∧
    (walk reused initial stale).state = ⟨2, .running⟩ := by decide

theorem rejected_by_contract : ¬ Refines (policy reused) := by
  intro h
  have mismatch : (walk reused initial stale).entries ≠
                  (walk ideal initial stale).entries := by decide
  exact mismatch (simulation h _ h.init stale).2

/-- Retirement after the user's accessor returns leaves the registration
    available for a nested invocation within that accessor. -/
def late (s : View) (e : Input) : Effect View :=
  match e with
  | .deliver k =>
    if s.phase = .running ∧ k + 1 = s.frontier then ⟨s, [k], 1⟩
    else ideal s e
  | _ => ideal s e

def nested : List Input := [.deliver 0, .deliver 0]

theorem nested_double_entry :
    (walk ideal initial nested).entries = [0] ∧
    (walk late initial nested).entries = [0, 0] := by decide

/-- A different flaw preserves outputs but needlessly calls a user
    accessor on each rejected delivery before noticing the stale ticket. -/
def needless (s : View) (e : Input) : Effect View :=
  let out := ideal s e
  let penalty : Nat := match e with
    | .deliver _ => if out.entries.isEmpty then 1 else 0
    | _ => 0
  { out with work := out.entries.length + penalty }

theorem preserves_results : Refines (policy needless) := by
  constructor
  · trivial
  · rfl
  · intros; trivial
  · intros; rfl
  · intros; rfl

theorem extra_work :
    (walk needless initial stale).work = 2 ∧
    (walk ideal initial stale).work = 1 := by decide

theorem not_tight : ¬ Tight (policy needless) := by
  intro h
  have mismatch : (walk needless initial stale).work ≠
                  (walk ideal initial stale).work := by decide
  exact mismatch (tight_attains_bound preserves_results h _ preserves_results.init stale)

end Resume.Negative

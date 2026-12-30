import Std

/-!
One task, beginning at its first suspension. A ticket identifies a *logical*
wait, even if the implementation reuses storage. The next input may arrive
before the caller of the previous operation returns. Thus delivery linearizes
at entry, before a status accessor or the continuation can issue another input.

A unit of work is an entry into user resumption logic, including a status
probe. The measure intentionally excludes the dispatcher's own bookkeeping,
the code already executing on a task, cancellation cleanup and CPU time.
-/
namespace Resume

inductive Phase where
  | waiting | running | terminal
  deriving DecidableEq, Repr

structure View where
  frontier : Nat
  phase : Phase
  deriving DecidableEq, Repr

inductive Input where
  | deliver (ticket : Nat)
  | park
  | finish
  | cancel
  | delay
  deriving DecidableEq, Repr

structure Effect (α : Type) where
  state : α
  entries : List Nat
  work : Nat
  deriving Repr

def initial : View := ⟨0, .waiting⟩

/-- External contract. The first valid delivery starts exactly one activation.
    An activation either publishes its next wait, finishes (success or error),
    or is cancelled. Idle time and out-of-order attempts expose no transition. -/
def ideal (v : View) : Input → Effect View
  | .deliver n =>
      if v.phase = .waiting ∧ n = v.frontier then
        ⟨⟨v.frontier + 1, .running⟩, [n], 1⟩
      else ⟨v, [], 0⟩
  | .park =>
      if v.phase = .running then ⟨⟨v.frontier, .waiting⟩, [], 0⟩
      else ⟨v, [], 0⟩
  | .finish =>
      if v.phase = .running then ⟨⟨v.frontier, .terminal⟩, [], 0⟩
      else ⟨v, [], 0⟩
  | .cancel => ⟨⟨v.frontier, .terminal⟩, [], 0⟩
  | .delay => ⟨v, [], 0⟩

/-- A representation may have arbitrary internal states and internal work.
    Only admissible states and observations at the boundary matter. -/
structure Machine (α : Type) where
  start : α
  admissible : α → Prop
  view : α → View
  step : α → Input → Effect α

variable {α : Type}

structure Refines (m : Machine α) : Prop where
  init : m.admissible m.start
  origin : m.view m.start = initial
  closed : ∀ s e, m.admissible s → m.admissible (m.step s e).state
  visible : ∀ s e, m.admissible s →
    m.view (m.step s e).state = (ideal (m.view s) e).state
  output : ∀ s e, m.admissible s →
    (m.step s e).entries = (ideal (m.view s) e).entries

/-- A machine cannot have entered fewer times than it reports. -/
def Charged (m : Machine α) : Prop :=
  ∀ s e, m.admissible s → (m.step s e).entries.length ≤ (m.step s e).work

/-- A tight machine also has no extra, unproductive activation. -/
def Tight (m : Machine α) : Prop :=
  ∀ s e, m.admissible s → (m.step s e).work = (m.step s e).entries.length

def walk (step : α → Input → Effect α) (s : α) : List Input → Effect α
  | [] => ⟨s, [], 0⟩
  | e :: es =>
      let a := step s e
      let b := walk step a.state es
      ⟨b.state, a.entries ++ b.entries, a.work + b.work⟩

theorem progress {m : Machine α} (h : Refines m) (s : α) (n : Nat)
    (ok : m.admissible s) (ready : m.view s = ⟨n, .waiting⟩) :
    (m.step s (.deliver n)).entries = [n] ∧
    m.view (m.step s (.deliver n)).state = ⟨n + 1, .running⟩ := by
  rw [h.output s _ ok, h.visible s _ ok, ready]
  simp [ideal]

theorem no_extra_entry {m : Machine α} (h : Refines m) (tight : Tight m)
    (s : α) (n : Nat) (ok : m.admissible s)
    (denied : ¬ ((m.view s).phase = .waiting ∧ n = (m.view s).frontier)) :
    m.view (m.step s (.deliver n)).state = m.view s ∧
    (m.step s (.deliver n)).entries = [] ∧ (m.step s (.deliver n)).work = 0 := by
  rw [tight s _ ok, h.output s _ ok, h.visible s _ ok]
  simp [ideal, denied]

private theorem extend (v : View) (e : Input) :
    List.range v.frontier ++ (ideal v e).entries =
      List.range (ideal v e).state.frontier := by
  cases e with
  | deliver n =>
    by_cases h : v.phase = .waiting ∧ n = v.frontier
    · rw [ideal, if_pos h]
      simp [h.2, List.range_succ]
    · simp [ideal, h]
  | park => by_cases h : v.phase = .running <;> simp [ideal, h]
  | finish => by_cases h : v.phase = .running <;> simp [ideal, h]
  | cancel => simp [ideal]
  | delay => simp [ideal]

/-- Every finite interleaving refines the same visible run, irrespective of
    whether callbacks were invoked on the current stack or after a delay. -/
theorem simulation {m : Machine α} (h : Refines m) (s : α)
    (ok : m.admissible s) (xs : List Input) :
    m.view (walk m.step s xs).state = (walk ideal (m.view s) xs).state ∧
    (walk m.step s xs).entries = (walk ideal (m.view s) xs).entries := by
  induction xs generalizing s with
  | nil => exact ⟨rfl, rfl⟩
  | cons e es ih =>
    have tail := ih (m.step s e).state (h.closed s e ok)
    rw [h.visible s e ok] at tail
    simp only [walk]
    constructor
    · exact tail.1
    · rw [h.output s e ok, tail.2]

private theorem ordered (v : View) (xs : List Input) :
    List.range v.frontier ++ (walk ideal v xs).entries =
      List.range (walk ideal v xs).state.frontier := by
  induction xs generalizing v with
  | nil => simp [walk]
  | cons e es ih =>
    simp only [walk]
    rw [← List.append_assoc, extend]
    exact ih _

theorem at_most_once {m : Machine α} (h : Refines m) (xs : List Input) :
    (walk m.step m.start xs).entries.Nodup := by
  rw [(simulation h _ h.init xs).2, h.origin]
  have order := ordered initial xs
  simp only [initial, List.range_zero, List.nil_append] at order
  unfold initial
  rw [order]
  exact List.nodup_range

theorem ideal_work (v : View) (xs : List Input) :
    (walk ideal v xs).work = (walk ideal v xs).entries.length := by
  induction xs generalizing v with
  | nil => rfl
  | cons e es ih =>
    have unit : (ideal v e).work = (ideal v e).entries.length := by
      cases e with
      | deliver n =>
        by_cases h : v.phase = .waiting ∧ n = v.frontier <;> simp [ideal, h]
      | park => by_cases h : v.phase = .running <;> simp [ideal, h]
      | finish => by_cases h : v.phase = .running <;> simp [ideal, h]
      | cancel => rfl
      | delay => rfl
    simp only [walk, List.length_append, unit, ih]

theorem lower_bound {m : Machine α} (h : Refines m) (paid : Charged m)
    (s : α) (ok : m.admissible s) (xs : List Input) :
    (walk ideal (m.view s) xs).work ≤ (walk m.step s xs).work := by
  rw [ideal_work, ← (simulation h s ok xs).2]
  induction xs generalizing s with
  | nil => exact Nat.le_refl _
  | cons e es ih =>
    simp only [walk, List.length_append]
    exact Nat.add_le_add (paid s e ok) (ih _ (h.closed s e ok))

theorem tight_attains_bound {m : Machine α} (h : Refines m) (tight : Tight m)
    (s : α) (ok : m.admissible s) (xs : List Input) :
    (walk m.step s xs).work = (walk ideal (m.view s) xs).work := by
  rw [ideal_work, ← (simulation h s ok xs).2]
  induction xs generalizing s with
  | nil => rfl
  | cons e es ih =>
    simp only [walk, List.length_append]
    rw [tight s e ok, ih _ (h.closed s e ok)]

end Resume

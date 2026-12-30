import Std

/-!
Earlier obligations have priority over arrivals during their service.
Within a cohort, a smaller requested deadline has priority. The arithmetic
values below are ranks among timestamps and can represent overdue input.
Duplicate ranks are allowed. The identity of each client and withdrawal
are checked separately. No property of a particular timer queue is used.
-/
namespace Chronology

abbrev Dates := List Nat

def InOrder (ds : Dates) := ds.Pairwise (· ≤ ·)

def Admissible (old fresh : Dates) (out : List (Bool × Nat)) : Prop :=
  ∃ first later : Dates, first.Perm old ∧ later.Perm fresh ∧
    InOrder first ∧ InOrder later ∧
    out = first.map (Prod.mk false) ++ later.map (Prod.mk true)

/-- Sorting a finite reference trace gives an existence witness. No code
    that schedules an event is required to sort the whole input at once. -/
def sorted (ds : Dates) := ds.mergeSort (· ≤ ·)

theorem ordered (ds : Dates) : InOrder (sorted ds) := by
  unfold InOrder sorted
  have p := List.sorted_mergeSort (le := fun a b : Nat => decide (a ≤ b))
    (by intro a b c h h'; simp at h h' ⊢ <;> omega)
    (by intro a b; simp <;> omega) ds
  simpa using p

def witness (old fresh : Dates) : List (Bool × Nat) :=
  (sorted old).map (Prod.mk false) ++ (sorted fresh).map (Prod.mk true)

theorem compatible (old fresh : Dates) : Admissible old fresh (witness old fresh) := by
  exact ⟨sorted old, sorted fresh, List.mergeSort_perm _ _,
    List.mergeSort_perm _ _, ordered old, ordered fresh, rfl⟩

theorem paidPrefix {old fresh : Dates} {out : List (Bool × Nat)}
    (ok : Admissible old fresh out) :
    ((out.take old.length).map Prod.snd).Perm old := by
  obtain ⟨a, b, pa, _, _, _, rfl⟩ := ok
  have len : (a.map (Prod.mk false)).length = old.length := by simpa using pa.length_eq
  rw [← len, List.take_left]
  simpa [List.map_map, Function.comp_def] using pa

-- A common time of eligibility must not erase the requested order.
example : ¬ InOrder [30, 20, 10] := by simp [InOrder]
example : Admissible [100] [30, 10, 20]
    [(false,100), (true,10), (true,20), (true,30)] := by
  refine ⟨[100], [10,20,30], List.Perm.refl _, ?_, ?_, ?_, rfl⟩
  · exact (List.Perm.cons 10 (List.Perm.swap 30 20 [])).trans (List.Perm.swap 30 10 [20])
  · simp [InOrder]
  · simp [InOrder]

end Chronology

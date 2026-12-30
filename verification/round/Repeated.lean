import ClientService

/-!
Repeated fairness for a **closed** cohort. Every client is still eligible
after consuming one credit. With extra outside obligations, the bound must
be recomputed or some slots explicitly assigned to that outside work.
This is stronger than optimal first coverage.
-/
namespace ClientService

def EveryWindow (x : Trace) (n b : Nat) : Prop :=
  ∀ s, Covered (fun j => x (s+j)) n b

def periodic (n : Nat) : Trace := fun j => some (j % n)

theorem covers_from (n b : Nat) (room : n ≤ b) :
    EveryWindow (periodic n) n b := by
  intro s i hi
  have pos : 0 < n := by omega
  have r := Nat.mod_lt s pos
  have red (j : Nat) : (s+j) % n = (s % n + j) % n :=
    (Nat.mod_add_mod s n j).symm
  by_cases earlier : s % n ≤ i
  · refine ⟨i - s % n, by omega, ?_⟩
    change some ((s + (i - s % n)) % n) = some i
    rw [red, Nat.add_sub_of_le earlier, Nat.mod_eq_of_lt hi]
  · refine ⟨n + i - s % n, by omega, ?_⟩
    change some ((s + (n + i - s % n)) % n) = some i
    have wrap : s % n + (n + i - s % n) = i + n := by omega
    rw [red, wrap, Nat.add_mod_right, Nat.mod_eq_of_lt hi]

theorem repeated_minimax (n b : Nat) :
    (∃ x, EveryWindow x n b) ↔ n ≤ b := by
  constructor
  · rintro ⟨x, every⟩
    exact capacity _ _ _ (every 0)
  · exact fun room => ⟨periodic n, covers_from n b room⟩

-- Cover the first round, then let one client take all future slots.
def firstOnly : Trace := roundFirst 2 id hot

theorem fails_after_first : Covered firstOnly 2 2 ∧ ¬ EveryWindow firstOnly 2 2 := by
  constructor
  · exact (monitor firstOnly 2 2).1 (by decide)
  · intro every
    have h := (monitor _ _ _).2 (every 2)
    revert h
    decide

end ClientService

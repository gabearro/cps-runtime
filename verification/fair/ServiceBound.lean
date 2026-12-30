import Fair

/-!
One target, starting at boundary s. Rank is observed immediately before
each grant. While unpaid it counts the target plus older eligible work
ahead of it. Zero means the target has received service. The target does
not withdraw. Withdrawals of older work can only improve its rank.
-/
namespace FairService

variable {n : Nat}

/-- New arrivals cannot add work ahead. Each grant to this class removes
    at least one unit of outstanding rank while the target is owed. -/
structure Tracked (d : Demand n) (g : Grants n) (c : Fin n)
    (s : Nat) (rank : Nat → Nat) : Prop where
  eligible : ∀ t, s ≤ t → 0 < rank t → d t c
  monotone : ∀ i j, s ≤ i → i ≤ j → rank j ≤ rank i
  discharge : ∀ i, s ≤ i → 0 < rank i → g i = c → rank (i + 1) < rank i

/-- At most b*r grants, including the grant serving the target. -/
theorem service_bound {d : Demand n} {g : Grants n} {c : Fin n}
    {s b : Nat} {rank : Nat → Nat} (fair : Within d g b)
    (job : Tracked d g c s rank) (r : Nat) :
    ∀ t, s ≤ t → rank t ≤ r → rank (t + b * r) = 0 := by
  induction r with
  | zero =>
    intro t _ h
    simp only [Nat.mul_zero, Nat.add_zero]
    omega
  | succ r ih =>
    intro t ht h
    have span : t + b * Nat.succ r = t + b + b * r := by
      rw [Nat.mul_succ]
      omega
    rw [span]
    apply ih (t + b) (by omega)
    by_cases live : 0 < rank (t + b)
    · have owed (i : Nat) (lo : t ≤ i) (hi : i < t + b) : 0 < rank i :=
        Nat.lt_of_lt_of_le live (job.monotone i (t + b) (by omega) (by omega))
      obtain ⟨i, lo, hi, hit⟩ := fair t c
        (fun j l u => job.eligible j (by omega) (owed j l u))
      have before := job.monotone t i ht lo
      have drop := job.discharge i (by omega) (owed i lo hi) hit
      have rest := job.monotone (i + 1) (t + b) (by omega) (by omega)
      omega
    · omega

/-- A single class wins every grant. Job zero remains eligible at rank
    one, but a newly arrived job t+1 takes grant t. Only discharge fails. -/
theorem bypass :
    let g : Grants 1 := fun _ => 0
    let served : Nat → Nat := Nat.succ
    let rank : Nat → Nat := fun _ => 1
    Productive (saturated 1) g ∧ Within (saturated 1) g 1 ∧
    (∀ t, g t = 0 ∧ served t ≠ 0 ∧ rank t = 1) ∧
    ¬ Tracked (saturated 1) g 0 0 rank := by
  refine ⟨fun _ => trivial, ?_, fun t => ⟨rfl, Nat.succ_ne_zero t, rfl⟩, ?_⟩
  · intro t c _
    refine ⟨t, Nat.le_refl _, Nat.lt_succ_self _, ?_⟩
    apply Fin.ext
    have hc := c.isLt
    change 0 = c.val
    omega
  · intro h
    exact (Nat.lt_irrefl 1) (h.discharge 0 (Nat.le_refl 0) (by decide) rfl)

end FairService

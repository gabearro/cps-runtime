import Std

/-! One worker, n classes, one nonempty finite quantum per service grant.
    Number only grants made while there is eligible work. Every grant must
    return, and grants must continue while work persists. A class can become
    eligible or withdraw at any boundary. Neither priority within a class nor
    elapsed time is modeled. The objective is the smallest uniform maximum
    delay, in grants, for a continuously eligible class. -/
namespace FairService

abbrev Demand (n : Nat) := Nat → Fin n → Prop
abbrev Grants (n : Nat) := Nat → Fin n
variable {n : Nat}

def Productive (d : Demand n) (g : Grants n) : Prop := ∀ t, d t (g t)

/-- Every sliding window of b grants serves each class eligible throughout. -/
def Within (d : Demand n) (g : Grants n) (b : Nat) : Prop :=
  ∀ s c, (∀ t, s ≤ t → t < s + b → d t c) →
    ∃ t, s ≤ t ∧ t < s + b ∧ g t = c

private theorem residue (hn : 0 < n) (s : Nat) (c : Fin n) :
    ∃ t, s ≤ t ∧ t < s + n ∧ t % n = c.val := by
  have div := Nat.mod_add_div s n
  have rem := Nat.mod_lt s hn
  have small := c.isLt
  by_cases h : s % n ≤ c.val
  · refine ⟨c.val + n * (s / n), by omega, by omega, ?_⟩
    rw [Nat.add_mul_mod_self_left, Nat.mod_eq_of_lt small]
  · refine ⟨c.val + n * (s / n) + n, by omega, by omega, ?_⟩
    rw [Nat.add_mod_right, Nat.add_mul_mod_self_left, Nat.mod_eq_of_lt small]

/-- Attainability witness, independent of queues. A class gets its reserved
    opportunity if eligible. Otherwise any eligible class can use it. -/
theorem attainable (hn : 0 < n) (d : Demand n) (busy : ∀ t, ∃ c, d t c) :
    ∃ g, Productive d g ∧ Within d g n := by
  classical
  let slot (t : Nat) : Fin n := ⟨t % n, Nat.mod_lt t hn⟩
  let g (t : Nat) := if d t (slot t) then slot t else Classical.choose (busy t)
  refine ⟨g, ?_, ?_⟩
  · intro t
    by_cases h : d t (slot t)
    · simpa only [g, if_pos h] using h
    · simpa only [g, if_neg h] using Classical.choose_spec (busy t)
  · intro s c held
    obtain ⟨t, lo, hi, r⟩ := residue hn s c
    have eq : slot t = c := Fin.ext r
    exact ⟨t, lo, hi, by simp only [g, eq, if_pos (held t lo hi)]⟩

theorem no_starvation {d : Demand n} {g : Grants n} {b : Nat}
    (h : Within d g b) (c : Fin n) (since : Nat)
    (held : ∀ t, since ≤ t → d t c) (after : Nat) :
    ∃ t, after ≤ t ∧ g t = c := by
  obtain ⟨t, lo, _, hit⟩ := h (max since after) c
    (fun i l _ => held i (by omega))
  exact ⟨t, by omega, hit⟩

private theorem capacity (k : Nat) (xs : List Nat)
    (covers : ∀ i, i < k → i ∈ xs) : k ≤ xs.length := by
  induction k generalizing xs with
  | zero => exact Nat.zero_le _
  | succ k ih =>
    have hk := covers k (Nat.lt_succ_self k)
    have rest := ih (xs.erase k) (fun i l =>
      (List.mem_erase_of_ne (Nat.ne_of_lt l)).mpr (covers i (by omega)))
    have pos := List.length_pos_of_mem hk
    rw [List.length_erase_of_mem hk] at rest
    omega

def saturated (k : Nat) : Demand k := fun _ _ => True

/-- Sharp lower bound. If all classes are eligible, b grants cannot cover
    more than b distinct classes, even with full knowledge of the future. -/
theorem necessary {b : Nat} {g : Grants n} (h : Within (saturated n) g b) :
    n ≤ b := by
  let xs := (List.range b).map (fun i => (g i).val)
  have covers : ∀ i, i < n → i ∈ xs := by
    intro i hi
    obtain ⟨t, _, before, hit⟩ := h 0 ⟨i, hi⟩ (fun _ _ _ => trivial)
    exact List.mem_map.mpr ⟨t, List.mem_range.mpr (by omega), congrArg Fin.val hit⟩
  simpa [xs] using capacity n xs covers

/-- 0 sockets, 1 timers, 2 posts, 3 runnable tasks. This trace is optimal
    with sockets alone and productive at saturation, yet never serves a
    due timer. Equal total grants can conceal unbounded class delay. -/
def socketOnly : Demand 4 := fun _ c => c = 0
def flood : Grants 4 := fun _ => 0

theorem throughput_is_insufficient :
    Productive socketOnly flood ∧ Within socketOnly flood 1 ∧
    Productive (saturated 4) flood ∧ ∀ b, ¬ Within (saturated 4) flood b := by
  refine ⟨fun _ => rfl, ?_, fun _ => trivial, ?_⟩
  · intro s c held
    have eq : c = 0 := held s (by omega) (by omega)
    exact ⟨s, by omega, by omega, eq.symm⟩
  · intro b h
    obtain ⟨t, _, _, hit⟩ := h 0 1 (fun _ _ _ => trivial)
    exact (by decide : (0 : Fin 4) ≠ 1) hit

end FairService

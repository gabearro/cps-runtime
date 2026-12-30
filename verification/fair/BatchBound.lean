import ServiceBound

/-!
Start immediately before a grant, with a older unit obligations and one
continuously owed target in a class. A grant serves one class and at most
k of its obligations. The oldest-first witness spends all available slots
on that fixed prefix before later arrivals. No withdrawal or bypass is
allowed for the lower bound. We compare service in grants, not wall time.
-/
namespace FairService.Batch

variable {n : Nat}

/-- Class opportunities in the first t grants. -/
def visits (g : Grants n) (c : Nat) : Nat → Nat
  | 0 => 0
  | t + 1 => visits g c t + if (g t).val = c then 1 else 0

def need (a k : Nat) := a / k + 1

/-- Prefix completions for the full, oldest-first policy. -/
def paid (g : Grants n) (c : Fin n) (a k t : Nat) :=
  min (a + 1) (visits g c.val t * k)

/-- The witness is feasible one grant at a time, with no future knowledge. -/
theorem paid_step (g : Grants n) (c : Fin n) (a k t : Nat) :
    paid g c a k (t+1) =
      if g t = c then min (a+1) (paid g c a k t + k) else paid g c a k t := by
  by_cases hit : g t = c
  · simp [paid, visits, hit, Nat.add_mul]
    omega
  · have miss : (g t).val ≠ c.val := fun h => hit (Fin.ext h)
    simp [paid, visits, hit, miss]

/-- Every policy respecting the capacity needs this many class visits to
    finish the prefix. The premise p counts observed completions. -/
theorem required {a k p v : Nat} (hk : 0 < k) (cap : p ≤ v * k) (done : a < p) :
    need a k ≤ v :=
  (Nat.div_lt_iff_lt_mul hk).mpr (Nat.lt_of_lt_of_le done cap)

theorem earliest {g : Grants n} {c : Fin n} {a k p t : Nat}
    (hk : 0 < k) (cap : p ≤ visits g c.val t * k) (done : a < p) :
    need a k ≤ t := by
  have count : ∀ j, visits g c.val j ≤ j := by
    intro j
    induction j with
    | zero => exact Nat.le_refl _
    | succ j ih =>
      rw [visits]
      split <;> omega
  exact Nat.le_trans (required hk cap done) (count t)

private theorem grows (g : Grants n) (c i j : Nat) (h : i ≤ j) :
    visits g c i ≤ visits g c j := by
  induction h with
  | refl => exact Nat.le_refl _
  | step _ ih => exact Nat.le_trans ih (Nat.le_add_right _ _)

/-- Instantiate ServiceBound with outstanding *opportunities*, proving the
    rank decrease from the observable grant trace, not from target service. -/
theorem service_by {d : Demand n} {g : Grants n} {c : Fin n} {b k : Nat}
    (fair : Within d g b) (hk : 0 < k) (a : Nat)
    (held : ∀ t, paid g c a k t ≤ a → d t c) :
    a < paid g c a k (b * need a k) := by
  let q := need a k
  let rank := fun t => q - visits g c.val t
  have tracked : Tracked d g c 0 rank := by
    constructor
    · intro i _ live
      change 0 < (a / k + 1) - visits g c.val i at live
      have small : visits g c.val i ≤ a / k := by omega
      have slots := (Nat.le_div_iff_mul_le hk).mp small
      apply held
      unfold paid
      omega
    · exact fun i j _ h => Nat.sub_le_sub_left (grows g c.val i j h) q
    · intro i _ live hit
      change 0 < q - visits g c.val i at live
      change q - visits g c.val (i + 1) < q - visits g c.val i
      rw [visits, hit, if_pos rfl]
      omega
  have empty := service_bound fair tracked q 0 (Nat.le_refl 0) (by simp [rank, visits])
  simp only [rank, Nat.zero_add] at empty
  have enough : a / k < visits g c.val (b * q) := Nat.le_of_sub_eq_zero empty
  have slots := (Nat.div_lt_iff_lt_mul hk).mp enough
  change a < min (a + 1) (visits g c.val (b * q) * k)
  omega

/-- Count grants to the first j classes. Each new grant adds at most one. -/
private def total (g : Grants n) (t : Nat) : Nat → Nat
  | 0 => 0
  | j + 1 => total g t j + visits g j t

private theorem total_step (g : Grants n) (t j : Nat) :
    total g (t+1) j = total g t j + if (g t).val < j then 1 else 0 := by
  induction j with
  | zero => simp [total]
  | succ j ih =>
    simp only [total, visits, ih]
    by_cases h : (g t).val < j
    · have h' : (g t).val < j + 1 := by omega
      simp only [if_pos h, if_neg (Nat.ne_of_lt h), if_pos h']
      omega
    · by_cases e : (g t).val = j
      · simp [e, Nat.add_assoc]
      · have h' : ¬ (g t).val < j + 1 := by omega
        simp only [if_neg h, if_neg e, if_neg h', Nat.add_zero]

private theorem conservation (g : Grants n) (t : Nat) : total g t n = t := by
  induction t with
  | zero =>
    suffices ∀ j, total g 0 j = 0 from this n
    intro j
    induction j with
    | zero => rfl
    | succ j ih => simp [total, visits, ih]
  | succ t ih => rw [total_step, if_pos (g t).isLt, ih]

/-- If every class has an equally deep target, no schedule can finish all
    of them sooner. This applies even to a schedule with perfect foresight. -/
theorem worst_case_lower {a k t : Nat} (g : Grants n) (hk : 0 < k)
    (p : Fin n → Nat) (cap : ∀ c, p c ≤ visits g c.val t * k)
    (done : ∀ c, a < p c) : n * need a k ≤ t := by
  have bound : ∀ j, j ≤ n → j * need a k ≤ total g t j := by
    intro j
    induction j with
    | zero => simp [total]
    | succ j ih =>
      intro hj
      let c : Fin n := ⟨j, hj⟩
      rw [Nat.succ_mul, total]
      exact Nat.add_le_add (ih (by omega)) (required hk (cap c) (done c))
  have all := bound n (Nat.le_refl _)
  rw [conservation] at all
  exact all

/-- Matching upper bound. The witness chooses classes independently of
    the target identity. Each class can use the local rule paid_step. -/
theorem worst_case_attained (hn : 0 < n) {k : Nat} (hk : 0 < k) (a : Nat) :
    ∃ g, Productive (saturated n) g ∧ Within (saturated n) g n ∧
      ∀ c, a < paid g c a k (n * need a k) := by
  obtain ⟨g, active, fair⟩ :=
    attainable hn (saturated n) (fun _ => ⟨⟨0, hn⟩, trivial⟩)
  exact ⟨g, active, fair, fun c => service_by (c := c) fair hk a (fun _ _ => trivial)⟩

/-- Capacity alone is insufficient. One older job, two available slots,
    one class served every grant, but only one useful completion per grant.
    Ordinary progress holds and the accelerated deadline is still missed. -/
theorem underfilled :
    let g : Grants 1 := fun _ => 0
    let rank := fun t : Nat => 2 - t
    Within (saturated 1) g 1 ∧ Tracked (saturated 1) g 0 0 rank ∧
    rank (need 1 2) = 1 ∧ paid g 0 1 2 (need 1 2) = 2 := by
  refine ⟨?_, ?_, by decide, by decide⟩
  · intro t c _
    refine ⟨t, Nat.le_refl _, Nat.lt_succ_self _, ?_⟩
    apply Fin.ext
    have hc := c.isLt
    change 0 = c.val
    omega
  · constructor
    · exact fun _ _ _ => trivial
    · exact fun _ _ _ h => Nat.sub_le_sub_left h 2
    · intro i _ live _
      change 0 < 2 - i at live
      change 2 - (i+1) < 2 - i
      omega

end FairService.Batch

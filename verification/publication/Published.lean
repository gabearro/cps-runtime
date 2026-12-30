import Std

/-!
A ready FIFO prefix remains available when younger arrivals are delayed.
Each item identifies one accepted job. None denotes a reservation whose
contents are still unknown. One grant permits up to k units of service.
Assume a single owner and no withdrawal of already published work during
a grant. The storage and publication algorithm are unconstrained.
-/
namespace Published

abbrev Jobs := List Nat
abbrev Demand := List (Option Nat)

def available : Demand → Jobs
  | [] => []
  | none :: _ => []
  | some a :: rest => a :: available rest

/-- The order, budget and work conservation requirements have observable
    witnesses. They can be used without choosing a queue representation. -/
def Allowed (input : Demand) (k : Nat) (output : Jobs) : Prop :=
  (∃ extra, output ++ extra = available input) ∧ output.length ≤ k

def Optimal (input : Demand) (k : Nat) (output : Jobs) : Prop :=
  Allowed input k output ∧
  ∀ other, Allowed input k other → other.length ≤ output.length

def grant (input : Demand) (k : Nat) : Jobs := (available input).take k

theorem upper_bound {xs : Demand} {k : Nat} {ys : Jobs} (h : Allowed xs k ys) :
    ys.length ≤ min k (available xs).length := by
  obtain ⟨⟨tail, ht⟩, cap⟩ := h
  have count := congrArg List.length ht
  simp only [List.length_append] at count
  omega

theorem attains (xs : Demand) (k : Nat) : Optimal xs k (grant xs k) := by
  constructor
  · constructor
    · exact ⟨(available xs).drop k, List.take_append_drop k _⟩
    · simp only [grant, List.length_take]
      exact Nat.min_le_left _ _
  · intro other ok
    simpa [grant] using upper_bound ok

theorem unique {xs : Demand} {k : Nat} {ys : Jobs} (h : Optimal xs k ys) :
    ys = grant xs k := by
  have full := h.2 _ (attains xs k).1
  have cap := upper_bound h.1
  have size : ys.length = min k (available xs).length := by
    simp only [grant, List.length_take] at full
    omega
  obtain ⟨extra, eq⟩ := h.1.1
  have formed : (available xs).take ys.length = ys := by
    rw [← eq]
    simp
  rw [← formed, size]
  simp [grant]

def published (xs : Jobs) : Demand := xs.map some

theorem no_delay (older : Jobs) (younger : Demand) :
    available (published older ++ none :: younger) = older := by
  induction older with
  | nil => rfl
  | cons a xs ih =>
    change a :: available (published xs ++ none :: younger) = a :: xs
    rw [ih]

/-- Every optimal implementation can serve the entire earlier prefix with
    a sufficient grant, regardless of how late the younger publication is. -/
theorem published_progress {older : Jobs} {younger : Demand}
    {out : Jobs} {k : Nat} (room : older.length ≤ k)
    (ok : Optimal (published older ++ none :: younger) k out) : out = older := by
  rw [unique ok, grant, no_delay]
  exact List.take_of_length_le room

theorem reservation_is_irrelevant (older : Jobs) (younger : Demand) (k : Nat) :
    grant (published older ++ none :: younger) k = older.take k := by
  rw [grant, no_delay]

example : ¬ Optimal [some 1, none] 1 [] := by
  intro ok
  have contra := ok.2 [1] ⟨⟨[], rfl⟩, by decide⟩
  simp at contra

end Published

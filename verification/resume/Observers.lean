import Std

/-!
One published result, a finite batch of distinct live IDs, and a fixed
owner per ID. The list enumerates the batch in any chosen service order.
One slot permits at most one callback invocation. The witness needs the
chosen owners to remain available and their callbacks to return. No ID is
withdrawn. Slots exclude unrelated work and give no wall-clock bound.
-/
namespace Observers

inductive Terminal where
  | value (n : Nat)
  | failure (code : Nat)
  | cancelled
  deriving DecidableEq

structure Receipt where
  reg : Nat
  owner : Nat
  result : Terminal

/-- Observable history for an ID, including duplicates or a wrong owner. -/
def view (k : Nat) : List Receipt → List (Nat × Terminal)
  | [] => []
  | e :: es => if k = e.reg then (e.owner, e.result) :: view k es else view k es

variable (home : Nat → Nat) (r : Terminal)

/-- Spend one slot on one outstanding registration and remove it. -/
def serve : Nat → List Nat → List Receipt
  | 0, _ => []
  | _ + 1, [] => []
  | n + 1, i :: rest => ⟨i, home i, r⟩ :: serve n rest

theorem work (slots : Nat) (ids : List Nat) :
    (serve home r slots ids).length = min slots ids.length := by
  induction slots generalizing ids with
  | zero => simp [serve]
  | succ n ih =>
    cases ids with
    | nil => simp [serve]
    | cons i rest =>
      simp only [serve, List.length_cons, ih]
      omega

/-- No spurious delivery. Every live observer gets exactly the published
    result on its own worker, even if more slots follow. -/
theorem exactly_once (k : Nat) (ids : List Nat) (distinct : ids.Nodup)
    {slots : Nat} (enough : ids.length ≤ slots) :
    view k (serve home r slots ids) =
      if k ∈ ids then [(home k, r)] else [] := by
  induction ids generalizing slots with
  | nil => cases slots <;> simp [serve, view]
  | cons i rest ih =>
    obtain ⟨fresh, unique⟩ := List.nodup_cons.mp distinct
    cases slots with
    | zero => simp at enough
    | succ n =>
      have tail := ih (slots := n) unique (by simpa using enough)
      by_cases hit : k = i
      · subst k
        simp [serve, view, tail, fresh]
      · simp [serve, view, tail, hit]

/-- Even if all new arrivals would be served first, closing admissions
    changes eligibility only for those arrivals. -/
def trial (closed : Bool) (live arrivals : List Nat) :=
  let batch := if closed then live else arrivals ++ live
  serve home r batch.length batch

theorem closing (live arrivals : List Nat) (k : Nat) (old : k ∈ live)
    (d : live.Nodup) (all : (arrivals ++ live).Nodup) :
    view k (trial home r true live arrivals) =
    view k (trial home r false live arrivals) := by
  change view k (serve home r live.length live) =
    view k (serve home r (arrivals ++ live).length (arrivals ++ live))
  rw [exactly_once home r k live d (Nat.le_refl _),
      exactly_once home r k _ all (Nat.le_refl _)]
  simp [old]

theorem adding (live : List Nat) (k j : Nat) (old : k ∈ live)
    (d : live.Nodup) (fresh : j ∉ live) :
    view k (trial home r false live [j]) = view k (trial home r false live []) :=
  (closing home r live [j] k old d (List.nodup_cons.mpr ⟨fresh, d⟩)).symm

/- A competing policy may reorder, duplicate or misroute. Even the weaker
   requirement of covering each ID needs a full batch's worth of slots. -/
private theorem count_ids (live emitted : List Nat) (d : live.Nodup)
    (hit : ∀ i ∈ live, i ∈ emitted) : live.length ≤ emitted.length := by
  induction live generalizing emitted with
  | nil => simp
  | cons i rest ih =>
    obtain ⟨fresh, unique⟩ := List.nodup_cons.mp d
    obtain ⟨a, b, eq⟩ := List.append_of_mem (hit i (by simp))
    subst emitted
    have cover : ∀ j ∈ rest, j ∈ a ++ b := by
      intro j hj
      have ne : j ≠ i := fun e => fresh (e ▸ hj)
      simpa [ne] using hit j (List.mem_cons_of_mem _ hj)
    have smaller := ih (emitted := a ++ b) unique cover
    simp only [List.length_append, List.length_cons] at smaller ⊢
    omega

theorem lower_bound (live : List Nat) (trace : List Receipt) (slots : Nat)
    (d : live.Nodup) (cap : trace.length ≤ slots)
    (cover : ∀ k ∈ live, k ∈ trace.map Receipt.reg) : live.length ≤ slots := by
  have h := count_ids live _ d cover
  rw [List.length_map] at h
  exact Nat.le_trans h cap

/- Negative control. The source has already published in every case.
   The faulty policy drops multi-observer deliveries during drain. -/
private def faulty (closed : Bool) (ids : List Nat) : List Receipt :=
  if closed = true ∧ 1 < ids.length then []
  else serve (fun _ => 0) (.value 7) ids.length ids

theorem lost_observer :
    view 1 (faulty true [1]) = [(0, .value 7)] ∧
    view 1 (faulty false [2, 1]) = [(0, .value 7)] ∧
    view 1 (faulty true [2, 1]) = [] ∧ view 2 (faulty true [2, 1]) = [] := by
  decide

end Observers

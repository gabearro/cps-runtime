import OrderedWrite

/- An unconditional finite-service bound. A sink which never makes
   progress cannot satisfy this property by merely never reporting done. -/
namespace OrderedWrite

def budget : List Nat → Nat
  | [] => 0
  | n :: ns => n + budget ns

theorem outstanding_after_grant (s : Sink) (n : Nat) :
    (due (grant s n).owner).length = (due s.owner).length - n := by
  obtain ⟨w, a⟩ := s
  cases a with
  | none => exact (Nat.zero_sub n).symm
  | some j =>
    change (due (reserve j.ticket (j.due.drop n))).length = j.due.length - n
    rw [due_reserve, List.length_drop]

theorem outstanding_after_trace (offers : List Nat) (s : Sink) :
    (due (serve offers s).owner).length = (due s.owner).length - budget offers := by
  induction offers generalizing s with
  | nil => rfl
  | cons n ns ih =>
    rw [serve, ih, outstanding_after_grant, budget]
    omega

-- Capacity here counts confirmed opportunities for this uninterrupted
-- owner. No assumption is made about how much time a real peer needs.
theorem sufficient_service (wire header body : Bytes) (id : Nat) (offers : List Nat)
    (enough : (header ++ body).length ≤ budget offers) :
    (serve offers (submit ⟨wire, none⟩ id header body)).wire = wire ++ (header ++ body) := by
  let s := submit ⟨wire, none⟩ id header body
  have initial : due s.owner = header ++ body := due_reserve id (header ++ body)
  have d := outstanding_after_trace offers s
  rw [initial, Nat.sub_eq_zero_of_le enough] at d
  have empty : due (serve offers s).owner = [] := by
    cases e : due (serve offers s).owner with
    | nil => rfl
    | cons x xs => simp [e] at d
  have h := ordered_trace offers s
  unfold promised at h
  rw [empty, List.append_nil, initial] at h
  exact h

end OrderedWrite

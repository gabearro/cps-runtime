import Std

/- A specification for a work-conserving serial byte sink.
   One ticket names one request. A fresh request owns its bytes until
   accepted or aborted. A grant is the amount the sink can accept now.
   A zero grant suspends progress. An abort cannot retract committed bytes.
   No syscall, queue, descriptor, future, or representation is assumed. -/
namespace OrderedWrite

abbrev Bytes := List UInt8

structure Lease where
  ticket : Nat
  due : Bytes
  deriving DecidableEq, Repr

structure Sink where
  wire : Bytes
  owner : Option Lease
  deriving DecidableEq, Repr

def reserve (id : Nat) : Bytes → Option Lease
  | [] => none
  | x :: xs => some ⟨id, x :: xs⟩

def due : Option Lease → Bytes
  | none => []
  | some a => a.due

@[simp] theorem due_reserve (id : Nat) (data : Bytes) :
    due (reserve id data) = data := by
  cases data <;> rfl

def submit (s : Sink) (id : Nat) (header body : Bytes) : Sink :=
  match s.owner with
  | some _ => s
  | none => ⟨s.wire, reserve id (header ++ body)⟩

def grant (s : Sink) (capacity : Nat) : Sink :=
  match s.owner with
  | none => s
  | some a => ⟨s.wire ++ a.due.take capacity, reserve a.ticket (a.due.drop capacity)⟩

def abort (s : Sink) (id : Nat) : Sink :=
  match s.owner with
  | none => s
  | some a => if id = a.ticket then ⟨s.wire, none⟩ else s

def promised (s : Sink) : Bytes := s.wire ++ due s.owner

-- Any other feasible, ordered acceptance is a prefix of this choice.
theorem maximal (data alternative : Bytes) (capacity : Nat)
    (fits : alternative.length ≤ capacity)
    (ordered : ∃ tail : Bytes, data = alternative ++ tail) :
    ∃ tail : Bytes, data.take capacity = alternative ++ tail := by
  obtain ⟨more, rfl⟩ := ordered
  induction alternative generalizing capacity with
  | nil => exact ⟨_, rfl⟩
  | cons x xs ih =>
    cases capacity with
    | zero => simp at fits
    | succ k =>
      have fits' : xs.length ≤ k := by simpa using fits
      obtain ⟨extra, h⟩ := ih k fits'
      exact ⟨extra, by simp [h]⟩

theorem no_displacement (wire header body : Bytes) (active : Lease) (other : Nat) :
    submit ⟨wire, some active⟩ other header body = ⟨wire, some active⟩ := rfl

theorem suspended (wire rest : Bytes) (id : Nat) (x : UInt8) :
    grant ⟨wire, some ⟨id, x :: rest⟩⟩ 0 = ⟨wire, some ⟨id, x :: rest⟩⟩ := by
  simp [grant, reserve]

theorem partial_owner (wire rest : Bytes) (a : Lease) (n : Nat) (x : UInt8)
    (left : a.due.drop n = x :: rest) :
    (grant ⟨wire, some a⟩ n).owner = some ⟨a.ticket, x :: rest⟩ := by
  simp [grant, left, reserve]

theorem conserved (s : Sink) (n : Nat) : promised (grant s n) = promised s := by
  obtain ⟨w, a⟩ := s
  cases a with
  | none => rfl
  | some j =>
    change (w ++ j.due.take n) ++ due (reserve j.ticket (j.due.drop n)) = w ++ j.due
    rw [due_reserve, List.append_assoc, List.take_append_drop]

def serve : List Nat → Sink → Sink
  | [], s => s
  | n :: ns, s => serve ns (grant s n)

theorem ordered_trace (offers : List Nat) (s : Sink) :
    promised (serve offers s) = promised s := by
  induction offers generalizing s with
  | nil => rfl
  | cons n ns ih => exact (ih (grant s n)).trans (conserved s n)

-- Successful completion after any finite sequence of grants and stalls
-- delivers the exact ordered concatenation, including the span boundary.
theorem exact_completion (wire header body : Bytes) (id : Nat) (offers : List Nat)
    (done : (serve offers (submit ⟨wire, none⟩ id header body)).owner = none) :
    (serve offers (submit ⟨wire, none⟩ id header body)).wire = wire ++ (header ++ body) := by
  have h := ordered_trace offers (submit ⟨wire, none⟩ id header body)
  unfold promised at h
  rw [done] at h
  change (serve offers (submit ⟨wire, none⟩ id header body)).wire ++ [] =
    wire ++ due (reserve id (header ++ body)) at h
  rw [List.append_nil, due_reserve] at h
  exact h

theorem abort_keeps_prefix (s : Sink) (id : Nat) : (abort s id).wire = s.wire := by
  obtain ⟨w, a⟩ := s
  cases a with
  | none => rfl
  | some j =>
    by_cases h : id = j.ticket <;> simp [abort, h]

theorem stale_cleanup (wire : Bytes) (fresh : Lease) (old : Nat)
    (different : old ≠ fresh.ticket) :
    abort ⟨wire, some fresh⟩ old = ⟨wire, some fresh⟩ := by
  simp [abort, different]

-- Header of four bytes. A single grant may reach either side of the join.
example : serve [3, 0, 2, 0, 3] (submit ⟨[], none⟩ 1 [1,2,3,4] [5,6,7,8])
    = ⟨[1,2,3,4,5,6,7,8], none⟩ := by decide

end OrderedWrite

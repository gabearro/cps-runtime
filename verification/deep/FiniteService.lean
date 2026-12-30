import Std

/-!
Implementation-independent service obligations.

A turn is one externally requested opportunity to run work. A nested call
is part of that turn. A credit is an observable operation due to the user:
one supplied byte consumed by its current handler, or one queued marker run.
Queues, call order, registration tokens, clocks and poll sizes
play no part. An attempt, an empty callback or stale retirement earns no
credit. A new handler inheriting unread data does not create new credit.

Number the turns 0,1,... . 'due t' is the balance at entry, 'added t' and
'paid t' count arrivals and successful completions during that turn. Initial
input belongs to 'due 0'. Additional input at a boundary belongs to the
preceding turn. All counts are natural numbers. Cancellations, external
consumers and unreported arrivals are excluded. Handler identity and
one-time completion have to be checked by the observer before aggregation.

No bound on queue capacity, individual burst size, callbacks per turn,
elapsed time or implementation details is assumed. The results are about
completed turns. They assume the caller keeps granting opportunities.
-/
namespace FiniteService

structure Flow where
  due : Nat → Nat
  added : Nat → Nat
  paid : Nat → Nat

def Balanced (f : Flow) : Prop :=
  ∀ t, f.due (t + 1) + f.paid t = f.due t + f.added t

def Productive (f : Flow) : Prop :=
  ∀ t, 0 < f.due t → 0 < f.paid t

def total (quantity : Nat → Nat) : Nat → Nat
  | 0 => 0
  | n + 1 => total quantity n + quantity n

def occupied (f : Flow) (t : Nat) : Nat := if 0 < f.due t then 1 else 0

theorem conservation (f : Flow) (balance : Balanced f) (n : Nat) :
    f.due n + total f.paid n = f.due 0 + total f.added n := by
  induction n with
  | zero => simp [total]
  | succ n ih =>
    have step := balance n
    simp only [total]
    omega

-- Arbitrary arrivals. Even if all productive work is spent on the same
-- hot peer, a finite supply cannot sustain more occupied turns than this.
theorem occupied_bound (f : Flow) (balance : Balanced f)
    (work : Productive f) (n : Nat) :
    total (occupied f) n ≤ f.due 0 + total f.added n := by
  have count : total (occupied f) n ≤ total f.paid n := by
    induction n with
    | zero => simp [total]
    | succ n ih =>
      have one : occupied f n ≤ f.paid n := by
        unfold occupied
        split
        · exact work n (by assumption)
        · exact Nat.zero_le _
      simp only [total]
      omega
  have eq := conservation f balance n
  omega

-- The weaker ideal allows gaps, provided a payment is observed in every
-- width-turn interval beginning with a positive balance. For width 1 this
-- is exactly the no-empty-occupied-turn contract after 'start'.
def Window (f : Flow) (start width : Nat) : Prop :=
  0 < width ∧ ∀ t, 0 < f.due (start + t) →
    ∃ offset, offset < width ∧ 0 < f.paid (start + t + offset)

def Closed (f : Flow) (start : Nat) : Prop :=
  ∀ t, f.added (start + t) = 0

theorem every_turn (f : Flow) (work : Productive f) (start : Nat) :
    Window f start 1 := by
  refine ⟨by decide, ?_⟩
  intro t pending
  exact ⟨0, by decide, by simpa using work (start + t) pending⟩

theorem nonincreasing (f : Flow) (balance : Balanced f) (start : Nat)
    (closed : Closed f start) (t span : Nat) :
    f.due (start + t + span) ≤ f.due (start + t) := by
  induction span with
  | zero => simp
  | succ span ih =>
    have step := balance (start + t + span)
    have noneAdded := closed (t + span)
    rw [← Nat.add_assoc] at noneAdded
    change f.due (start + t + span + 1) ≤ f.due (start + t)
    omega

theorem drop_in_window (f : Flow) (balance : Balanced f) (start width : Nat)
    (closed : Closed f start) (service : Window f start width) (t : Nat) :
    f.due (start + t + width) ≤ f.due (start + t) - 1 := by
  by_cases pending : 0 < f.due (start + t)
  · obtain ⟨k, inside, paid⟩ := service.2 t pending
    have before := nonincreasing f balance start closed t k
    have step := balance (start + t + k)
    have noneAdded := closed (t + k)
    rw [← Nat.add_assoc] at noneAdded
    have later := nonincreasing f balance start closed (t + k + 1) (width - (k + 1))
    have endEq : start + (t + k + 1) + (width - (k + 1)) = start + t + width := by omega
    have paidEq : start + (t + k + 1) = start + t + k + 1 := by omega
    rw [endEq, paidEq] at later
    omega
  · have all := nonincreasing f balance start closed t width
    omega

theorem after_windows (f : Flow) (balance : Balanced f) (start width : Nat)
    (closed : Closed f start) (service : Window f start width) (n : Nat) :
    f.due (start + n * width) ≤ f.due start - n := by
  induction n with
  | zero => simp
  | succ n ih =>
    have step := drop_in_window f balance start width closed service (n * width)
    rw [Nat.succ_mul, ← Nat.add_assoc]
    omega

-- After the last arrival, b remaining credits take at most b * width turns.
theorem drains (f : Flow) (balance : Balanced f) (start width : Nat)
    (closed : Closed f start) (service : Window f start width) :
    f.due (start + f.due start * width) = 0 := by
  have bound := after_windows f balance start width closed service (f.due start)
  omega

theorem drains_productive (f : Flow) (balance : Balanced f)
    (work : Productive f) (start : Nat) (closed : Closed f start) :
    f.due (start + f.due start) = 0 := by
  simpa using drains f balance start 1 closed (every_turn f work start)

-- Aggregate productivity does not grant fairness to each peer under
-- infinite replenishment. Two outstanding credits may persist forever.
def replenished : Flow := ⟨fun _ => 2, fun _ => 1, fun _ => 1⟩

example : Balanced replenished ∧ Productive replenished ∧
    (∀ n, replenished.due n = 2) := by
  simp [Balanced, Productive, replenished]

end FiniteService

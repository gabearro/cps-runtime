import Std

/- The shutdown barrier, after the last external cohort is admitted.
Each outstanding callback belongs to one of four disjoint populations.
A publisher hands its callbacks to an owner before releasing its borrow.
An owner completes a callback before counting as idle again.

`allIdle` abstracts a successful rendezvous under the drain lock. A
worker waiting for publishers counts toward that rendezvous, so this
event can repeat while the gate is closing. This model allows arbitrary
interleavings and stuttering. It makes no progress assumption. -/
namespace Shutdown

inductive Gate
  | openDoor | closing | sealed | retired
  deriving DecidableEq, Repr

structure State where
  gate : Gate
  outstanding : Nat
  queued : Nat
  running : Nat
  served : Nat
  deriving DecidableEq, Repr

def initial (n : Nat) : State := ⟨.openDoor, n, 0, 0, 0⟩

inductive Event
  | allIdle | post | start | finish | publishersReturned
  deriving Repr

inductive Rule
  | early | wait
  deriving DecidableEq

def step (rule : Rule) (s : State) : Event → State
  | .post =>
      if s.gate ≠ .retired ∧ s.outstanding > 0 then
        { s with outstanding := s.outstanding - 1, queued := s.queued + 1 }
      else s
  | .start =>
      if s.queued > 0 then
        { s with queued := s.queued - 1, running := s.running + 1 }
      else s
  | .finish =>
      if s.running > 0 then
        { s with running := s.running - 1, served := s.served + 1 }
      else s
  | .publishersReturned =>
      if s.gate = .closing ∧ s.outstanding = 0 then
        { s with gate := .sealed }
      else s
  | .allIdle =>
      if s.running = 0 ∧ s.gate = .openDoor then
        { s with gate := .closing }
      else if s.running = 0 ∧ s.queued = 0 ∧
          (s.gate = .sealed ∨ (rule = .early ∧ s.gate = .closing)) then
        { s with gate := .retired }
      else s

def run (rule : Rule) (n : Nat) (events : List Event) : State :=
  events.foldl (step rule) (initial n)

def Safe (n : Nat) (s : State) : Prop :=
  s.outstanding + s.queued + s.running + s.served = n ∧
  (s.gate = .sealed → s.outstanding = 0) ∧
  (s.gate = .retired → s.served = n)

theorem preserve (n : Nat) (s : State) (e : Event) (h : Safe n s) :
    Safe n (step .wait s e) := by
  rcases s with ⟨g, a, b, c, d⟩
  cases e <;> simp only [step] <;> (repeat' split)
  all_goals cases g <;> simp [Safe] at * <;> omega

private theorem sequence_safe (n : Nat) (events : List Event)
    (s : State) (h : Safe n s) :
    Safe n (events.foldl (step .wait) s) := by
  induction events generalizing s with
  | nil => exact h
  | cons e es ih => exact ih _ (preserve n s e h)

/-- Even many intermediate all-idle observations cannot retire an owner
with unpaid obligations. This does not claim that shutdown terminates. -/
theorem complete_before_retirement (n : Nat) (events : List Event)
    (done : (run .wait n events).gate = .retired) :
    (run .wait n events).served = n := by
  have inv := sequence_safe n events (initial n) (by simp [initial, Safe])
  exact inv.2.2 done

/-- The gate can actually close once the final publisher returns and
the last worker reaches an empty barrier. -/
theorem can_retire (s : State) (g : s.gate = .closing)
    (a : s.outstanding = 0) (b : s.queued = 0) (c : s.running = 0) :
    (step .wait (step .wait s .publishersReturned) .allIdle).gate = .retired := by
  simp [step, g, a, b, c]

-- One publisher, two observers. The first causes an owner to leave
-- and reenter the barrier before the publisher transfers its second.
def replay : List Event :=
  [.allIdle, .post, .start, .finish, .allIdle, .post,
   .publishersReturned, .start, .finish, .allIdle]

theorem early_retires : run .early 2 replay = ⟨.retired, 1, 0, 0, 1⟩ := by decide
theorem repeated_idle : run .wait 2 replay = ⟨.retired, 0, 0, 0, 2⟩ := by decide

end Shutdown

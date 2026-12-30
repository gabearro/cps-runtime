import Std

/- The slot lock serializes membership, fd retirement and peer probes.
Within one registration the owner can still enter the driver concurrently.
An offer is the fresh, odd generation of one particular clean wait.
Pending is observed on the task itself, independently of callback delivery.
The model covers a successful duplicate and one atomic claim attempt. -/
namespace IdleHandoff

inductive Slot where
  | localOnly
  | offered (generation : Nat)
  | transferred
  | retired
  deriving Repr, DecidableEq

structure Probe where
  version : Nat
  ready : Bool
  pending : Bool
  beforeDeadline : Bool
  stalled : Bool
  deriving Repr

def available (p : Probe) : Bool :=
  p.ready && p.pending && p.beforeDeadline && p.stalled

def peer (p : Probe) (s : Slot) : Slot × Bool :=
  if available p && decide (s = .offered p.version) then (.transferred, true)
  else (s, false)

def owner : Slot → Slot × Bool
  | .offered _ | .localOnly => (.localOnly, true)
  | s => (s, false)

def shutdown : Slot → Slot × Bool
  | .transferred | .retired => (.retired, false)
  | _ => (.retired, true)

theorem exclusive (p : Probe) (s : Slot) (won : (peer p s).2 = true)
    (q : Probe) :
    (owner (peer p s).1).2 = false ∧
    (peer q (peer p s).1).2 = false ∧
    (shutdown (peer p s).1).2 = false := by
  unfold peer at won ⊢
  split <;> simp_all [owner, shutdown]

theorem owner_first (p : Probe) (s : Slot) :
    (peer p (owner s).1).2 = false := by
  cases s <;> simp [peer, owner]

theorem replacement (p : Probe) (fresh : Nat) (later : fresh ≠ p.version) :
    peer p (.offered fresh) = (.offered fresh, false) := by
  simp [peer, later]

theorem cancelled (p : Probe) (s : Slot) (cancel : p.pending = false) :
    peer p s = (s, false) := by
  simp [peer, available, cancel]

theorem expired (p : Probe) (s : Slot) (late : p.beforeDeadline = false) :
    peer p s = (s, false) := by
  simp [peer, available, late]

-- A cleanup callback queued behind a blocked owner gives a wrong answer.
def queuedOnly (p : Probe) (s : Slot) : Slot × Bool :=
  peer { p with pending := true } s

def stopped : Probe := ⟨7, true, false, true, true⟩

example : (queuedOnly stopped (.offered 7)).2 = true := by decide
example : (peer stopped (.offered 7)).2 = false := by decide

/- The target is continuously readable, offered and uncancelled before
its deadline. All duplication attempts succeed and the paused worker
does not touch its slot. Enumerate the slots from the shared scan cursor
to the target. An arbitrary earlier slot may win at any visit. A scan
advances through its first winner or through its entire bounded batch.
The next scan starts immediately after the processed prefix. -/

def scan (others : Nat → Bool) : Nat → Nat → Nat
  | 0, _ => 0
  | _ + 1, 0 => 1
  | room + 1, ahead + 1 =>
    if others (ahead + 1) then 1 else 1 + scan others room ahead

theorem prefix_progress (others : Nat → Bool) (room ahead : Nat) :
    1 ≤ scan others (room+1) ahead ∧ scan others (room+1) ahead ≤ ahead+1 := by
  induction room generalizing ahead with
  | zero =>
    cases ahead <;> simp [scan]
  | succ k ih =>
    cases ahead with
    | zero => simp [scan]
    | succ d =>
      have prev := ih d
      rw [scan]
      split <;> omega

def served (earlier : Nat → Nat → Bool) (width : Nat) : Nat → Nat → Bool
  | 0, _ => false
  | fuel + 1, ahead =>
    let consumed := scan (earlier fuel) width ahead
    if consumed > ahead then true else served earlier width fuel (ahead - consumed)

theorem coverage (earlier : Nat → Nat → Bool) (room visits ahead : Nat)
    (budget : ahead < visits) :
    served earlier (room + 1) visits ahead = true := by
  induction visits generalizing ahead with
  | zero => omega
  | succ k ih =>
    rw [served]
    split
    · rfl
    · have h := prefix_progress (earlier k) room ahead
      apply ih
      omega

example : served (fun _ _ => true) 32 40 39 = true := by decide
example : served (fun _ _ => true) 32 39 39 = false := by decide
example : served (fun _ _ => false) 32 2 39 = true := by decide

end IdleHandoff

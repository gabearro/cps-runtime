import Std

/-!
# Ideal wake contract for a single-owner FIFO

This specification has no queue pointers, memory orders, epoch fields or
kernel calls. Reservations establish FIFO order. Only the oldest outstanding
job must be published before it becomes serviceable. A pending younger job
cannot revoke that property. After committing to sleep, the owner needs a
durable wake as soon as the front is ready, even before physically blocking.
-/
namespace WakeIdeal

inductive Owner where
  | active | deciding | committed | sleeping
  deriving Repr, DecidableEq

inductive Event where
  | reserve
  | publish (offset : Nat)
  | prepare | commit | block | resume | serve
  deriving Repr

structure View where
  owner : Owner := .active
  fifo : List Bool := []
  deriving Repr

def ready : List Bool → Bool
  | true :: _ => true
  | _ => false

/-- Offset is relative to the oldest outstanding reservation. -/
def publishAt : Nat → List Bool → List Bool
  | _, [] => []
  | 0, _ :: rest => true :: rest
  | i+1, x :: rest => x :: publishAt i rest

def advance (v : View) : Event → View
  | .reserve => { v with fifo := v.fifo ++ [false] }
  | .publish i => { v with fifo := publishAt i v.fifo }
  | .prepare =>
      if v.owner = .active then { v with owner := .deciding } else v
  | .commit =>
      if v.owner = .deciding then
        { v with owner := if ready v.fifo then .active else .committed }
      else v
  | .block =>
      if v.owner = .committed then
        { v with owner := if ready v.fifo then .active else .sleeping }
      else v
  | .resume =>
      if v.owner = .sleeping ∧ ready v.fifo = true then
        { v with owner := .active }
      else v
  | .serve =>
      if v.owner = .active ∧ ready v.fifo = true then
        { v with fifo := v.fifo.drop 1 }
      else v

theorem older_ready (tail : List Bool) (who : Owner) :
    ready (advance ⟨who, true :: tail⟩ .reserve).fifo = true := by rfl

theorem refuse_sleep (tail : List Bool) :
    (advance ⟨.deciding, true :: tail⟩ .commit).owner = .active := by rfl

theorem early_wake (tail : List Bool) :
    (advance ⟨.committed, true :: tail⟩ .block).owner = .active := by rfl

def demand (v : View) : Bool :=
  match v.owner with
  | .committed | .sleeping => ready v.fifo
  | _ => false

def timeline (v : View) : List Event → List Bool
  | [] => []
  | e :: es =>
      let next := advance v e
      demand next :: timeline next es

/-! A policy pays one unit per emitted notification. Persistent notification
    credit can be issued in advance and survives until the outstanding
    service demand ends. Correct policies cover every demanded boundary. -/

def issue (old new : Bool) := !old && new

def ideal (old : Bool) : List Bool → List Bool
  | [] => []
  | new :: rest => issue old new :: ideal new rest

def bank (old new held send : Bool) := (held || send) && (!old || new)

def Covers (old held : Bool) : List Bool → List Bool → Prop
  | [], [] => True
  | new :: rest, send :: sends =>
      (new = true → bank old new held send = true) ∧
      Covers new (bank old new held send) rest sends
  | _, _ => False

def coin (b : Bool) : Nat := if b then 1 else 0

def cost : List Bool → Nat
  | [] => 0
  | b :: bs => coin b + cost bs

def spare (old held : Bool) := coin (!old && held)

theorem bank_ideal (old new : Bool) :
    bank old new old (issue old new) = new := by
  cases old <;> cases new <;> decide

/-- Every finite demand trace has a covering policy with one notification
    on each transition from no wake obligation to a wake obligation. -/
theorem safe (old : Bool) (ds : List Bool) : Covers old old ds (ideal old ds) := by
  induction ds generalizing old with
  | nil => exact True.intro
  | cons new ds ih =>
      simp only [ideal, Covers, bank_ideal]
      exact ⟨fun h => h, ih new⟩

theorem one_lower_bound (old new held send : Bool) :
    (new = true → bank old new held send = true) →
    coin (issue old new) + spare new (bank old new held send) ≤
      coin send + spare old held := by
  cases old <;> cases new <;> cases held <;> cases send <;> decide

theorem lower_bound (old held : Bool) (ds sends : List Bool)
    (ok : Covers old held ds sends) :
    cost (ideal old ds) ≤ cost sends + spare old held := by
  induction ds generalizing old held sends with
  | nil => simp [ideal, cost]
  | cons new ds ih =>
      cases sends with
      | nil => exact False.elim ok
      | cons send rest =>
          simp only [Covers] at ok
          have first := one_lower_bound old new held send ok.1
          have next := ih new (bank old new held send) rest ok.2
          simp only [ideal, cost]
          omega

/-- Minimality holds even against speculative policies on the same trace.
    No initial wake credit is available, and one notification can cover
    arbitrarily many additional publications in the same blocked episode. -/
theorem optimal (events : List Event) (sends : List Bool)
    (ok : Covers false false (timeline {} events) sends) :
    cost (ideal false (timeline {} events)) ≤ cost sends := by
  simpa [spare, coin] using lower_bound false false _ _ ok

def signals (events : List Event) := ideal false (timeline {} events)

def beforeCommit : List Event := [.prepare, .reserve, .publish 0, .commit, .serve]
def beforeBlock : List Event := [.prepare, .commit, .reserve, .publish 0, .block, .serve]
def burst : List Event := [.prepare, .commit, .block, .reserve, .publish 0,
  .reserve, .publish 1, .resume, .serve, .serve]
def reversed : List Event := [.reserve, .reserve, .prepare, .commit, .block,
  .publish 1, .publish 0, .resume, .serve, .serve]

example : cost (signals beforeCommit) = 0 := by decide
example : signals beforeBlock = [false, false, false, true, false, false] := by decide
example : cost (signals burst) = 1 := by decide
example : signals reversed =
    [false, false, false, false, false, false, true, false, false, false] := by decide

end WakeIdeal

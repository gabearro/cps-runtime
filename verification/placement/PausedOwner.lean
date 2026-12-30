/- A socket can enter its callback only on the worker that owns its reactor.
   This model deliberately grants every other worker unlimited progress. -/
namespace PausedOwner

def entered (owner paused : Nat) : Nat → Bool
  | 0 => false
  | turns + 1 => owner != paused || entered owner paused turns

theorem stalled_never_enters (owner turns : Nat) :
    entered owner owner turns = false := by
  induction turns with
  | zero => rfl
  | succ turns ih => simp [entered, ih]

def owners (shards : Nat) : List Nat :=
  (List.range 32).map (fun socket => socket % shards)

def delayed (shards paused : Nat) : Nat :=
  ((owners shards).filter (· == paused)).length

def productivePeers (shards paused : Nat) : Nat :=
  ((owners shards).filter (· != paused)).length

example : delayed 4 0 = 8 := by decide
example : productivePeers 4 0 = 24 := by decide
example : delayed 8 0 = 4 := by decide
example : productivePeers 8 0 = 28 := by decide

end PausedOwner

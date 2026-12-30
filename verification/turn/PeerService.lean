import Std

/- A reactor opportunity below is one completed productive nonblocking
poll by the drain loop with no CPU work published on the polling worker.
All other scheduler activity is outside this clock and leaves this cursor
unchanged. A probe offers the peer's public deque one claim attempt.
It does not move jobs from another worker's pinned queue. -/
namespace PeerService

structure Cursor where
  left : Nat
  rank : Nat
  deriving Repr

-- Encode only the other workers, without a gap for the polling worker.
def peer (owner rank : Nat) : Nat := if rank < owner then rank else rank+1
def index (owner worker : Nat) : Nat := if worker < owner then worker else worker-1
def advance (peers rank : Nat) : Nat := if rank+1 = peers then 0 else rank+1

def visits (owner peers interval : Nat) : Nat → Cursor → List Nat
  | 0, _ => []
  | budget+1, c =>
    if c.left = 1 then
      peer owner c.rank :: visits owner peers interval budget
        ⟨interval, advance peers c.rank⟩
    else
      visits owner peers interval budget ⟨c.left-1, c.rank⟩

theorem excludes_owner (owner peers r : Nat)
    (live : r < peers) : peer owner r ≠ owner ∧ peer owner r ≤ peers := by
  unfold peer
  split <;> omega

theorem invert (owner peers worker : Nat)
    (ok : owner ≤ peers) (live : worker ≤ peers) (other : worker ≠ owner) :
    index owner worker < peers ∧ peer owner (index owner worker) = worker := by
  unfold peer index
  split
  · omega
  · split <;> omega

-- Number of unsuccessful probes strictly before this target.
private def skips (peers rank target : Nat) : Nat :=
  if rank ≤ target then target-rank else peers-rank+target

private theorem finite (peers r t : Nat) (a : r < peers) (b : t < peers) :
    skips peers r t < peers := by
  unfold skips
  split <;> omega

private theorem progress (peers r t : Nat) (a : r < peers)
    (b : t < peers) (different : r ≠ t) :
    advance peers r < peers ∧ skips peers r t = skips peers (advance peers r) t + 1 := by
  unfold advance skips
  split <;> split <;> split <;> omega

private theorem reached (owner peers interval t : Nat) (pos : 0 < interval)
    (valid : t < peers) (budget : Nat) (c : Cursor)
    (r : c.rank < peers) (pending : 1 ≤ c.left)
    (room : c.left + interval * skips peers c.rank t ≤ budget) :
    peer owner t ∈ visits owner peers interval budget c := by
  induction budget generalizing c with
  | zero => omega
  | succ k ih =>
    rw [visits]
    split
    next now =>
      by_cases matchRank : c.rank = t
      · exact List.mem_cons.mpr (Or.inl (by rw [matchRank]))
      · obtain ⟨alive, eq⟩ := progress peers c.rank t r valid matchRank
        apply List.mem_cons.mpr
        right
        apply ih ⟨interval, advance peers c.rank⟩ alive pos
        rw [eq, Nat.mul_succ] at room
        dsimp
        omega
    next later =>
      apply ih ⟨c.left-1, c.rank⟩ r
      · dsimp
        omega
      · dsimp
        omega

/-- Count actual chances to try peer work, never assuming a steal or
a successful claim. N workers have exactly N-1 peer indices. -/
theorem rotation_bound (owner peers interval worker : Nat) (c : Cursor)
    (ok : owner ≤ peers) (live : worker ≤ peers) (other : worker ≠ owner)
    (r : c.rank < peers) (pending : 1 ≤ c.left) (timely : c.left ≤ interval) :
    worker ∈ visits owner peers interval (interval * peers) c := by
  obtain ⟨valid, identity⟩ := invert owner peers worker ok live other
  have within := finite peers _ _ r valid
  have budget := Nat.mul_le_mul_left interval (Nat.succ_le_of_lt within)
  rw [Nat.mul_succ] at budget
  have goal := reached owner peers interval (index owner worker) (by omega)
    valid (interval * peers) c r pending (by omega)
  rw [identity] at goal
  exact goal

example : visits 2 3 8 24 ⟨8,2⟩ = [3,0,1] := by decide
example : visits 2 3 8 23 ⟨8,2⟩ = [3,0] := by decide

end PeerService

import IdleHandoff

/- Linux ready sharing uses one-shot hints. The primary owner selector is
   independent. An observation can refer to an active request when a new
   boundary is published. Only the lane lock holder consumes a hint. The
   owner can renew during that critical section. -/
namespace IdleBatch

inductive Stamp where
  | local (version : Nat)
  | offered (version : Nat)
  | needsHint
  deriving DecidableEq, Repr

-- A true bit is the obligation to restore the consumed kernel watch.
def publish (before : Stamp) (fresh : Nat) : Stamp × Bool :=
  (.offered fresh, decide (before = .needsHint))

def suppress (observed live : Stamp) : Stamp × Bool :=
  if observed = live then (.needsHint, false) else (live, true)

-- A failed CAS must not overwrite an intervening publication. The owner
-- and helper cannot both delegate this rearm to the other.
theorem rearm (old : Stamp) (fresh : Nat) (changed : old ≠ .offered fresh) :
    let helperFirst := suppress old old
    let later := publish helperFirst.1 fresh
    let ownerFirst := publish old fresh
    let last := suppress old ownerFirst.1
    later = (.offered fresh, true) ∧ helperFirst.2 = false ∧
      last = (.offered fresh, true) := by
  simp [publish, suppress, changed]

-- A blind store issued after the owner published drops the new offer.
def blindSuppress (_live : Stamp) : Stamp × Bool := (.needsHint, false)
example : (publish (.local 6) 7).2 = false ∧
    blindSuppress (publish (.local 6) 7).1 = (.needsHint, false) := by decide
example : suppress (.local 6) (publish (.local 6) 7).1 = (.offered 7, true) := by decide

/- A failed kernel renewal has already consumed the hint. The lane
   lock excludes retirement and other claimants. The local worker can
   still withdraw a wait, finish a request and publish another. Updating
   just a sampled stamp can leave the slot without any future retry. -/
inductive OwnerStep where
  | withdraw
  | publishWait (version : Nat)

def unoffer : Stamp → Stamp
  | .offered n => .local n
  | s => s

def retries (s : Stamp) : List OwnerStep → Bool
  | [] => false
  | .withdraw :: rest => retries (unoffer s) rest
  | .publishWait n :: rest =>
    let update := publish s n
    update.2 || retries update.1 rest

-- A generation mismatch while handling the failure. No helper is left
-- to act on the returned obligation, and two later offers miss the retry.
example : retries (suppress (.local 6) (.offered 7)).1
    [.withdraw, .publishWait 9, .withdraw, .publishWait 11] = false := by decide

def publishes : List OwnerStep → Bool
  | [] => false
  | .withdraw :: rest => publishes rest
  | .publishWait _ :: _ => true

-- Record the missing watch under the lock, independently of the stamp.
-- Every owner history that gets as far as a new offer retries the watch.
theorem retry (actions : List OwnerStep) :
    retries .needsHint actions = publishes actions := by
  induction actions with
  | nil => rfl
  | cons step rest ih =>
    cases step <;> simp [retries, publishes, unoffer, publish, ih]

/- A kernel key identifies one enrollment. Even if a numeric fd and wait
   generation have been reused, an older registration cannot claim it.
   No observation carries the original owner's progress or elapsed time. -/
structure Hint where
  key : Nat
  version : Nat
  readable : Bool
  pending : Bool
  unexpired : Bool

def grant (h : Hint) (key : Nat) (live : IdleHandoff.Slot) :
    IdleHandoff.Slot × Bool :=
  if h.key = key ∧ h.readable = true ∧ h.pending = true ∧
      h.unexpired = true ∧ live = .offered h.version then
    (.transferred, true)
  else (live, false)

theorem identity (h : Hint) (previous : IdleHandoff.Slot) (key : Nat)
    (changed : h.key ≠ key) : grant h key previous = (previous, false) := by
  simp [grant, changed]

theorem exclusive (h k : Hint) (previous : IdleHandoff.Slot) (key : Nat)
    (won : (grant h key previous).2 = true) :
    (grant h key previous).1 = .transferred ∧
    (grant k key (grant h key previous).1).2 = false ∧
    (IdleHandoff.owner (grant h key previous).1).2 = false ∧
    h.readable = true ∧ h.pending = true ∧ h.unexpired = true ∧
    previous = .offered h.version := by
  unfold grant at won
  split at won
  · rename_i facts
    rcases facts with ⟨eq, read, pending, valid, offered⟩
    simp [grant, eq, read, pending, valid, offered, IdleHandoff.owner]
  · simp at won

/- Count only spare turns, after local selection, runnable work, timers
   and capacity have been checked. The target peer remains in the poll
   result. Earlier peer wakeups may be arbitrary. The ring skips self.
   When this peer wins, its queue is FIFO with finitely many earlier
   entries and later arrivals behind the target. Each such visit gets
   the lane lock and consumes at least the head even if it is stale.
   The target is continuously offered, readable, pending and unexpired.
   Kernel operations succeed. Intervening callbacks terminate. No other
   peer can remove the target without serving it. These are assumptions
   about progress and selection, not an operating-system time bound. -/

-- cap is the additional budget beyond the first poll. A failed transfer,
-- capacity change or yield may end the turn immediately after any entry.
def probes (cap extra : Nat) : Nat := min cap extra + 1

theorem bounds (cap extra : Nat) :
    1 ≤ probes cap extra ∧ probes cap extra ≤ cap + 1 := by
  unfold probes
  omega

-- peers = number of other lanes. ahead counts lanes before the target in
-- cyclic order. queued counts earlier hints on the target's queue.
def served (other : Nat → Nat → Bool) (extra : Nat → Nat)
    (peers cap : Nat) : Nat → Nat → Nat → Bool
  | 0, _, _ => false
  | visits + 1, ahead, queued =>
    let seen := IdleHandoff.scan (other visits) (ahead + 1) ahead
    if seen > ahead then
      let n := probes cap (extra visits)
      if n > queued then true
      else served other extra peers cap visits (peers-1) (queued-n)
    else served other extra peers cap visits (ahead-seen) queued

theorem coverage (other : Nat → Nat → Bool) (extra : Nat → Nat)
    (peers cap visits ahead queued : Nat) (positive : 0 < peers)
    (budget : queued * peers + ahead < visits) :
    served other extra peers cap visits ahead queued = true := by
  induction visits generalizing ahead queued with
  | zero => omega
  | succ v ih =>
    have step := IdleHandoff.prefix_progress (other v) ahead ahead
    have progress := (bounds cap (extra v)).1
    rw [served]
    dsimp only
    split
    · split
      · rfl
      · apply ih
        have less : queued - probes cap (extra v) + 1 ≤ queued := by omega
        have reduced := Nat.mul_le_mul_right peers less
        rw [Nat.add_mul, Nat.one_mul] at reduced
        omega
    · apply ih
      omega

-- Three peer lanes continuously ready. Missing both a heartbeat and the
-- original owner's next turn is harmless for these 32 queued sockets.
example : served (fun _ _ => true) (fun _ => 0) 3 0 96 2 31 = true := by decide
example : served (fun _ _ => true) (fun _ => 0) 3 0 95 2 31 = false := by decide
example : served (fun _ _ => true) (fun _ => 7) 3 7 12 2 31 = true := by decide
example : served (fun _ _ => true) (fun _ => 7) 3 7 11 2 31 = false := by decide
example : served (fun _ _ => false) (fun _ => 7) 3 7 4 2 31 = true := by decide

end IdleBatch

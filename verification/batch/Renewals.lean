import Std

/- The list is the order obtained by following the intrusive links. An
   active, undelivered slot is queued exactly when its fd is in this list.
   The owner can run arbitrary nested probes between reserve and install. -/
namespace Renewals

structure Key where
  fd : Nat
  generation : Nat
  deriving DecidableEq, Repr

inductive Slot where
  | vacant
  | held (marker : Nat)
  | active (generation : Nat) (delivered : Bool)
  deriving DecidableEq, Repr

structure Store where
  slot : Nat → Slot
  fifo : List Nat

def put (s : Store) (fd : Nat) (v : Slot) (q : List Nat) : Store :=
  ⟨fun i => if i = fd then v else s.slot i, q⟩

def unlink (q : List Nat) (fd : Nat) := q.filter (fun i => i != fd)
def enqueue (q : List Nat) (fd : Nat) := if fd ∈ q then q else q ++ [fd]
def forget (s : Store) (fd : Nat) := put s fd .vacant (unlink s.fifo fd)

def reserve (s : Store) (fd : Nat) (delOK : Bool) : Store × Option Nat :=
  match s.slot fd, delOK with
  | .active g false, true => (put s fd (.held g) s.fifo, some g)
  | _, _ => (forget s fd, none)

/-- Includes the live-slot conflict check made by the event-loop owner. -/
def install (s : Store) (fd next : Nat) (ticket : Option Nat)
    (addOK : Bool) : Store × Bool :=
  match s.slot fd with
  | .active _ _ => (s, false)
  | other =>
    if addOK then
      let preserve := match other with
        | .held g => ticket == some g
        | _ => false
      let q := if preserve then enqueue s.fifo fd else unlink s.fifo fd
      (put s fd (.active next false) q, true)
    else (forget s fd, false)

def renew (s : Store) (fd next : Nat) : Store :=
  match s.slot fd with
  | .active _ done => put s fd (.active next false)
      (if done then s.fifo else enqueue s.fifo fd)
  | _ => s

def current (s : Store) (k : Key) : Bool :=
  match s.slot k.fd with
  | .active g _ => g == k.generation
  | _ => false

def claim (s : Store) (k : Key) : Store :=
  if current s k then
    put s k.fd (.active k.generation true) (unlink s.fifo k.fd)
  else s

inductive Visit where
  | skip
  | dry
  | ready (generation : Nat)
  deriving DecidableEq

structure Probe where
  limit : Nat
  room : Nat
  fresh : Nat → Bool

def inspect (s : Store) (p : Probe) (fd : Nat) : Visit :=
  match s.slot fd with
  | .held _ => .skip
  | .active g _ => if p.fresh fd then .ready g else .dry
  | .vacant => .dry

/-- Held entries consume prefix space, but no output space. After the last
    output, dry entries still retire up to the next ready position. -/
def scan (v : Nat → Visit) : Nat → Nat → List Nat → List Nat × List Key
  | 0, _, q => (q, [])
  | _ + 1, _, [] => ([], [])
  | n + 1, room, f :: fs =>
    match v f with
    | .skip =>
      let r := scan v n room fs
      (f :: r.1, r.2)
    | .dry => scan v n room fs
    | .ready g =>
      match room with
      | 0 => (f :: fs, [])
      | m + 1 =>
        let r := scan v n m fs
        (f :: r.1, ⟨f,g⟩ :: r.2)

def recheck (s : Store) (p : Probe) := scan (inspect s p) p.limit p.room s.fifo

/-- No held slot can produce a token, even when its socket has bytes. -/
theorem eligible (v : Nat → Visit) (n room : Nat) (q : List Nat) :
    ∀ k ∈ (scan v n room q).2, v k.fd = .ready k.generation := by
  induction n generalizing room q with
  | zero => simp [scan]
  | succ n ih =>
    cases q with
    | nil => simp [scan]
    | cons f fs =>
      cases h : v f with
      | skip => simpa only [scan, h] using ih room fs
      | dry => simpa only [scan, h] using ih room fs
      | ready g =>
        cases room with
        | zero => simp [scan, h]
        | succ m =>
          simp only [scan, h, List.mem_cons]
          intro k hit
          rcases hit with rfl | tail
          · exact h
          · exact ih m fs k tail

private theorem scan_order (keep : Nat → Bool) (v : Nat → Visit)
    (safe : ∀ f, v f = .dry → keep f = false) (n room : Nat) (q : List Nat) :
    (scan v n room q).1.filter keep = q.filter keep := by
  induction n generalizing room q with
  | zero => rfl
  | succ n ih =>
    cases q with
    | nil => rfl
    | cons f fs =>
      cases h : v f with
      | skip => simp only [scan, h, List.filter_cons, ih]
      | dry => simp [scan, h, safe f h, ih]
      | ready g =>
        cases room with
        | zero => simp only [scan, h]
        | succ m => simp only [scan, h, List.filter_cons, ih]

inductive Action where
  | probe (p : Probe)
  | callback (k : Key)
  | rearm (fd next : Nat)

def step (s : Store) : Action → Store
  | .probe p => { s with fifo := (recheck s p).1 }
  | .callback k => claim s k
  | .rearm f g => renew s f g

def run : Store → List Action → Store
  | s, [] => s
  | s, a :: rest => run (step s a) rest

/-- Protect any selected cohort of held positions and continuously ready
    unclaimed peers. A stale callback for a held fd is allowed. -/
def permitted (keep : Nat → Bool) (s : Store) : Action → Prop
  | .probe p => ∀ f, inspect s p f = .dry → keep f = false
  | .callback k => current s k = true → keep k.fd = false
  | .rearm f _ => keep f = false

def allowed (keep : Nat → Bool) : Store → List Action → Prop
  | _, [] => True
  | s, a :: rest => permitted keep s a ∧ allowed keep (step s a) rest

def preserved (keep : Nat → Bool) (s t : Store) : Prop :=
  t.fifo.filter keep = s.fifo.filter keep ∧
  ∀ i, keep i = true → t.slot i = s.slot i

private theorem other (keep : Nat → Bool) (s : Store) (f : Nat) (v : Slot)
    (q : List Nat) (unmarked : keep f = false)
    (unchanged : q.filter keep = s.fifo.filter keep) :
    preserved keep s (put s f v q) := by
  refine ⟨unchanged, ?_⟩
  intro i hi
  have different : i ≠ f := by
    intro eq
    subst i
    simp [unmarked] at hi
  simp [put, different]

private theorem one (keep : Nat → Bool) (s : Store) (a : Action)
    (ok : permitted keep s a) : preserved keep s (step s a) := by
  cases a with
  | probe p => exact ⟨scan_order keep (inspect s p) ok p.limit p.room s.fifo,
      fun _ _ => rfl⟩
  | callback k =>
    change current s k = true → keep k.fd = false at ok
    change preserved keep s (claim s k)
    unfold claim
    split
    · rename_i h
      apply other _ _ _ _ _ (ok h)
      rw [unlink, List.filter_filter]
      congr 1
      funext i
      by_cases eq : i = k.fd
      · simp [eq, ok h]
      · simp [eq]
    · exact ⟨rfl, fun _ _ => rfl⟩
  | rearm f g =>
    change keep f = false at ok
    change preserved keep s (renew s f g)
    unfold renew
    cases s.slot f with
    | vacant | held _ => exact ⟨rfl, fun _ _ => rfl⟩
    | active old done =>
      apply other _ _ _ _ _ ok
      cases done with
      | true => rfl
      | false =>
        change (enqueue s.fifo f).filter keep = _
        unfold enqueue
        split
        · rfl
        · simp [ok]

/-- Arbitrary finite nesting preserves the exact projection, including
    order and multiplicity. Unmarked peers may be dropped, claimed or renewed. -/
theorem nested_order (keep : Nat → Bool) (s : Store) (acts : List Action)
    (ok : allowed keep s acts) : preserved keep s (run s acts) := by
  induction acts generalizing s with
  | nil => exact ⟨rfl, fun _ _ => rfl⟩
  | cons a rest ih =>
    rw [allowed] at ok
    obtain ⟨q₁, v₁⟩ := one keep s a ok.1
    obtain ⟨q₂, v₂⟩ := ih (step s a) ok.2
    exact ⟨q₂.trans q₁, fun i h => (v₂ i h).trans (v₁ i h)⟩

theorem successful_del (s : Store) (f g : Nat) (live : s.slot f = .active g false) :
    reserve s f true = (put s f (.held g) s.fifo, some g) := by
  simp [reserve, live]

/-- An undelivered queued watch keeps its place across DEL, nested work
    and a successful matching ADD. Only the new generation is eligible. -/
theorem restore (keep : Nat → Bool) (s : Store) (f old next : Nat)
    (acts : List Action) (holding : s.slot f = .held old) (queued : f ∈ s.fifo)
    (marked : keep f = true) (fresh : next ≠ old) (ok : allowed keep s acts) :
    let result := install (run s acts) f next (some old) true
    result.2 = true ∧ result.1.fifo.filter keep = s.fifo.filter keep ∧
    current result.1 ⟨f,old⟩ = false ∧ current result.1 ⟨f,next⟩ = true := by
  obtain ⟨order, slots⟩ := nested_order keep s acts ok
  generalize run s acts = t at *
  have held := (slots f marked).trans holding
  have still : f ∈ t.fifo := by
    have mem : f ∈ t.fifo.filter keep := by
      rw [order]
      exact List.mem_filter.mpr ⟨queued, marked⟩
    exact (List.mem_filter.mp mem).1
  simp [install, held, enqueue, still, current, put, fresh, order]

/- Negative control for the earlier queue-ID design. A nested probe popped
   the front entry because its generation temporarily read zero. Restoring
   its nonzero ID then suppressed all subsequent attempts to enqueue it. -/
def legacyRenew (q : List Nat) (fd id : Nat) :=
  if id = 0 then enqueue q fd else q

def lost : List Nat :=
  let popped := [1].dropWhile (fun f : Nat => f == 1)
  let restored := legacyRenew popped 1 7
  legacyRenew (legacyRenew restored 2 0) 1 7

def start : Store := ⟨fun f => if f = 1 then .active 7 false else
    if f = 2 then .active 8 false else .vacant, [1]⟩
def held : Store := (reserve start 1 true).1
def dry : Probe := ⟨64, 32, fun _ => false⟩
def wet : Probe := ⟨64, 32, fun _ => true⟩
def restored : Store := (install (step held (.probe dry)) 1 9 (some 7) true).1
def recovered : Store := renew (renew restored 2 10) 1 11

example : lost = [2] ∧ recovered.fifo = [1,2] ∧
    (recheck recovered wet).2 = [⟨1,11⟩, ⟨2,10⟩] := by decide

-- A ready sibling can run past a hold. Stale data for fd 1 is ignored.
def both : Store := renew held 2 10
example : recheck both wet = ([1,2], [⟨2,10⟩]) ∧
    recheck both dry = ([1], []) ∧
    recheck both { wet with limit := 1 } = ([1,2], []) ∧
    (run both [.probe wet, .callback ⟨1,7⟩, .callback ⟨2,10⟩]).fifo = [1] := by decide

-- A fresh socket at the same fd starts behind its peer. Failed removal
-- or ADD likewise cancels the reservation. No priority transfers.
def reused := (install (forget both 1) 1 12 (some 7) true).1
example : (renew reused 1 13).fifo = [2,1] ∧ current reused ⟨1,7⟩ = false ∧
    (reserve start 1 false).1.fifo = [] ∧
    (install both 1 9 (some 7) false).1.fifo = [2] := by decide

-- A conflicting nested installation supersedes the caller's ticket.
def winner := (install both 1 12 none true).1
example : (install winner 1 13 (some 7) true).2 = false ∧
    current (install winner 1 13 (some 7) true).1 ⟨1,12⟩ = true ∧
    winner.fifo = [2] := by decide

#eval (lost, recovered.fifo, (recheck recovered wet).2)
end Renewals

#print axioms Renewals.eligible
#print axioms Renewals.nested_order
#print axioms Renewals.successful_del
#print axioms Renewals.restore

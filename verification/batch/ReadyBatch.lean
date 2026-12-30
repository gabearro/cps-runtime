import Std

/- One reactor owner. Each input names a scheduler action and the observation
   available at that action. A callback can issue the very next input before
   its caller resumes. Only the owner holds the remaining readiness tokens. -/
namespace ReadyBatch

structure Key where
  fd : Nat
  identity : Nat
  deriving DecidableEq, Repr

structure Watch where
  identity : Nat
  armedAt : Nat
  active : Bool

structure Batch where
  epoch : Nat
  pending : List Key
  deriving DecidableEq, Repr

inductive Entry where
  | poll
  | nested
  | resume (savedEpoch : Nat)
  | pause
  deriving DecidableEq

structure Input where
  entry : Entry
  lookup : Nat → Watch
  ready : Key → Bool
  selected : List Key
  emptyPoll : Bool

abbrev Reply := Batch × Option Key

def enabled (e : Input) (g : Nat) : Bool :=
  match e.entry with
  | .pause => false
  | .resume saved => saved == g
  | _ => true

/-- The kernel identity can survive a same-filter rearm. Check both clocks. -/
def valid (e : Input) (g : Nat) (k : Key) : Bool :=
  let w := e.lookup k.fd
  w.active && (w.identity == k.identity) && decide (w.armedAt < g)

/-- A nested caller must revalidate old evidence. Ordinary dispatch spends
    one slot even if the registration has retired and no callback runs. -/
def pick (e : Input) (g : Nat) (k : Key) : Bool :=
  e.entry != .nested || (valid e g k && e.ready k)

def seek (p : Key → Bool) : List Key → Option (Key × List Key)
  | [] => none
  | k :: ks => if p k then some (k, ks) else seek p ks

/-- Consume before callback entry. The callback sees only the suffix. -/
def claim (g : Nat) (e : Input) (k : Key) (ks : List Key) : Reply :=
  (⟨g, ks⟩, if valid e g k then some k else none)

def refill (width : Nat) (s : Batch) (e : Input) : Reply :=
  match e.selected.take width with
  | [] => (s, none)
  | k :: ks => claim (s.epoch + 1) e k ks

def step (width : Nat) (s : Batch) (e : Input) : Reply :=
  if enabled e s.epoch then
    match seek (pick e s.epoch) s.pending with
    | some (k, ks) => claim s.epoch e k ks
    | none =>
      match e.entry with
      | .resume _ => (s, none)
      | _ => refill width s e
  else (s, none)

def run (tick : Batch → Input → Reply) : Batch → List Input → List (Option Key)
  | _, [] => []
  | s, e :: es => (tick s e).2 :: run tick (tick s e).1 es

theorem stale_frame_stops (width : Nat) (s : Batch) (e : Input) (g : Nat)
    (resume : e.entry = .resume g) (changed : g ≠ s.epoch) :
    step width s e = (s, none) := by
  simp [step, enabled, resume, changed]

theorem dry_probe_preserves (width : Nat) (s : Batch) (e : Input)
    (nested : e.entry = .nested)
    (dry : seek (pick e s.epoch) s.pending = none) (empty : e.selected = []) :
    step width s e = (s, none) := by
  simp [step, dry, enabled, nested, refill, empty]

private theorem seek_shrinks (p : Key → Bool) (xs : List Key) (k : Key)
    (ys : List Key) (found : seek p xs = some (k, ys)) :
    ys.length < xs.length := by
  induction xs with
  | nil => simp [seek] at found
  | cons a rest ih =>
    rw [seek] at found
    split at found
    · cases found
      simp
    · exact Nat.lt_succ_of_lt (ih found)

theorem bounded (width : Nat) (s : Batch) (e : Input)
    (fits : s.pending.length ≤ width) :
    (step width s e).1.pending.length ≤ width := by
  have fitsNew : (refill width s e).1.pending.length ≤ width := by
    have h : (e.selected.take width).length ≤ width := by
      rw [List.length_take]
      exact Nat.min_le_left _ _
    unfold refill
    cases hs : e.selected.take width with
    | nil => exact fits
    | cons k ks =>
      rw [hs, List.length_cons] at h
      change ks.length ≤ width
      omega
  unfold step
  split
  · cases hs : seek (pick e s.epoch) s.pending with
    | none => cases e.entry <;> first | exact fits | exact fitsNew
    | some pair =>
      obtain ⟨k, ks⟩ := pair
      exact Nat.le_trans (Nat.le_of_lt (seek_shrinks _ _ _ _ hs)) fits
  · exact fits

/-- If x passes the probe, the search cannot reach the refill branch or
    pass x. A successful older sibling strictly reduces the older prefix. -/
private theorem seek_hit (p : Key → Bool) (x : Key) (ok : p x = true)
    (older later : List Key) :
    seek p (older ++ x :: later) = some (x, later) ∨
    ∃ (k : Key) (ys : List Key), ys.length < older.length ∧
      seek p (older ++ x :: later) = some (k, ys ++ x :: later) := by
  induction older with
  | nil => exact Or.inl (by simp [seek, ok])
  | cons a rest ih =>
    simp only [List.cons_append, List.length_cons, seek]
    split
    · exact Or.inr ⟨a, rest, Nat.lt_succ_self _, rfl⟩
    · rcases ih with hit | ⟨k, ys, lt, eq⟩
      · exact Or.inl hit
      · exact Or.inr ⟨k, ys, Nat.lt_succ_of_lt lt, eq⟩

/-- A nested owner first tests the first eligible key by itself. A dry
    result permits one probe of the remaining eligible keys. Searching
    cannot mutate the cursor. The caller commits only a successful hit. -/
def probeFirst (active early late : Key → Bool) (xs : List Key) :
    Option (Key × List Key) :=
  match seek active xs with
  | none => none
  | some (k, ks) =>
      if early k then some (k, ks) else seek (fun t => active t && late t) ks

/-- With one set of observations this is the same search as the batch
    model, even if the unexamined suffix contains duplicate keys. -/
theorem probe_refines (active ready : Key → Bool) (xs : List Key) :
    probeFirst active ready ready xs = seek (fun t => active t && ready t) xs := by
  induction xs with
  | nil => rfl
  | cons a rest ih =>
    cases ok : active a with
    | false => simpa [probeFirst, seek, ok] using ih
    | true => simp [probeFirst, seek, ok]

/-- The two kernel calls need not agree on any peer. If x itself would
    pass either probe, a successful search cannot skip it or refill.
    Preserve the exact suffix, including later invalid keys. -/
theorem probe_hit (active early late : Key → Bool) (x : Key)
    (live : active x = true) (now : early x = true) (laterOn : late x = true)
    (older later : List Key) :
    probeFirst active early late (older ++ x :: later) = some (x, later) ∨
    ∃ (k : Key) (ys : List Key), ys.length < older.length ∧
      probeFirst active early late (older ++ x :: later) = some (k, ys ++ x :: later) := by
  rcases seek_hit active x live older later with hit | ⟨k, ys, lt, eq⟩
  · exact Or.inl (by simp [probeFirst, hit, now])
  · cases e : early k with
    | true => exact Or.inr ⟨k, ys, lt, by simp [probeFirst, eq, e]⟩
    | false =>
      have ok : (active x && late x) = true := by simp [live, laterOn]
      rcases seek_hit (fun t => active t && late t) x ok ys later with
          hit2 | ⟨u, zs, smaller, next⟩
      · exact Or.inl (by simp [probeFirst, eq, e, hit2])
      · exact Or.inr ⟨u, zs, Nat.lt_trans smaller lt, by simp [probeFirst, eq, e, next]⟩

def attempts (g : Nat) : List Input → Nat
  | [] => 0
  | e :: es => (if enabled e g then 1 else 0) + attempts g es

/-- The trace can interleave arbitrary recursive entries, stale returns,
    changed registrations of peers and yields. Count entry opportunities
    from frame tags alone, independently of any callback outcome. -/
theorem service (width g : Nat) (x : Key) (older later : List Key)
    (es : List Input)
    (live : ∀ e ∈ es, valid e g x = true ∧ e.ready x = true)
    (enough : older.length < attempts g es) :
    some x ∈ run (step width) ⟨g, older ++ x :: later⟩ es := by
  induction es generalizing older with
  | nil => simp [attempts] at enough
  | cons e es ih =>
    obtain ⟨current, ready⟩ := live e (by simp)
    have tail : ∀ z ∈ es, valid z g x = true ∧ z.ready x = true :=
      fun z hz => live z (List.mem_cons_of_mem _ hz)
    rw [run, List.mem_cons]
    rw [attempts] at enough
    by_cases on : enabled e g = true
    · rw [if_pos on] at enough
      have ok : pick e g x = true := by simp [pick, current, ready]
      rcases seek_hit (pick e g) x ok older later with hit | ⟨k, ys, lt, eq⟩
      · left
        simp [step, on, hit, claim, current]
      · right
        have next : (step width ⟨g, older ++ x :: later⟩ e).1 =
            ⟨g, ys ++ x :: later⟩ := by simp [step, on, eq, claim]
        rw [next]
        exact ih ys tail (by omega)
    · rw [if_neg on] at enough
      right
      have same : (step width ⟨g, older ++ x :: later⟩ e).1 =
          ⟨g, older ++ x :: later⟩ := by simp [step, on]
      rw [same]
      exact ih older tail (by omega)

private theorem attempts_append (g : Nat) (xs ys : List Input) :
    attempts g (xs ++ ys) = attempts g xs + attempts g ys := by
  induction xs with
  | nil => simp [attempts]
  | cons x xs ih => simp [attempts, ih, Nat.add_assoc]

/-- One enabled I/O action per block of at most d scheduler turns. -/
theorem turn_bound (width g d : Nat) (x : Key) (older later : List Key)
    (blocks : List (List Input))
    (count : blocks.length = older.length + 1)
    (progress : ∀ b ∈ blocks, b.length ≤ d ∧ 0 < attempts g b)
    (live : ∀ e ∈ blocks.flatten, valid e g x = true ∧ e.ready x = true) :
    blocks.flatten.length ≤ d * (older.length + 1) ∧
    some x ∈ run (step width) ⟨g, older ++ x :: later⟩ blocks.flatten := by
  have bounds : ∀ bs : List (List Input),
      (∀ b ∈ bs, b.length ≤ d ∧ 0 < attempts g b) →
      bs.flatten.length ≤ d * bs.length ∧ bs.length ≤ attempts g bs.flatten := by
    intro bs
    induction bs with
    | nil => simp [attempts]
    | cons b bs ih =>
      intro h
      have firstBlock := h b (by simp)
      have rest := ih (fun z hz => h z (List.mem_cons_of_mem _ hz))
      simp only [List.flatten_cons, List.length_append, List.length_cons,
        attempts_append, Nat.mul_succ]
      omega
  obtain ⟨size, visits⟩ := bounds blocks progress
  rw [count] at size visits
  exact ⟨size, service width g x older later blocks.flatten live (by omega)⟩

/- A manual loop may lose its final registration inside a callback. The
   empty selector has no user or wake handle. Clearing its retired suffix
   is a poll outcome, not the result of probing a dry but live socket. -/
def consistent (e : Input) : Prop :=
  e.emptyPoll = true →
    (e.entry = .poll ∨ e.entry = .nested) ∧ e.selected = [] ∧
    ∀ fd, (e.lookup fd).active = false

def reactorStep (width : Nat) (s : Batch) (e : Input) : Reply :=
  if e.emptyPoll then (⟨s.epoch, []⟩, none) else step width s e

theorem quiescence (width : Nat) (s : Batch) (e : Input)
    (ok : consistent e) (empty : e.emptyPoll = true) :
    reactorStep width s e = (⟨s.epoch, []⟩, none) ∧
    ∀ k ∈ s.pending, valid e s.epoch k = false := by
  refine ⟨by simp [reactorStep, empty], ?_⟩
  intro k _
  have retired := (ok empty).2.2 k.fd
  simp [valid, retired]

theorem live_run (width g : Nat) (x : Key) (es : List Input) (s : Batch)
    (ok : ∀ e ∈ es, consistent e)
    (live : ∀ e ∈ es, valid e g x = true) :
    run (reactorStep width) s es = run (step width) s es := by
  induction es generalizing s with
  | nil => rfl
  | cons e es ih =>
    have active : e.emptyPoll = false := by
      cases h : e.emptyPoll with
      | false => rfl
      | true =>
        have retired := (ok e (by simp) h).2.2 x.fd
        have good := live e (by simp)
        simp [valid, retired] at good
    have same : reactorStep width s e = step width s e := by
      simp [reactorStep, active]
    simp only [run, same]
    have tailOk : ∀ t ∈ es, consistent t :=
      fun t ht => ok t (List.mem_cons_of_mem _ ht)
    have tailLive : ∀ t ∈ es, valid t g x = true :=
      fun t ht => live t (List.mem_cons_of_mem _ ht)
    rw [ih _ tailOk tailLive]

theorem reactor_bound (width g d : Nat) (x : Key) (older later : List Key)
    (blocks : List (List Input))
    (count : blocks.length = older.length + 1)
    (progress : ∀ b ∈ blocks, b.length ≤ d ∧ 0 < attempts g b)
    (ok : ∀ e ∈ blocks.flatten, consistent e)
    (live : ∀ e ∈ blocks.flatten, valid e g x = true ∧ e.ready x = true) :
    blocks.flatten.length ≤ d * (older.length + 1) ∧
    some x ∈ run (reactorStep width) ⟨g, older ++ x :: later⟩ blocks.flatten := by
  rw [live_run width g x blocks.flatten _ ok (fun e h => (live e h).1)]
  exact turn_bound width g d x older later blocks count progress live

/- Negative control. A recursive selection displaces its caller's suffix.
   The selector visits both pairs on every rotation. The dispatch policy
   repeatedly gives the nested batch priority over the second token. -/
def a : Key := ⟨1, 0⟩
def b : Key := ⟨2, 0⟩
def c : Key := ⟨3, 0⟩
def d : Key := ⟨4, 0⟩
def event (entry : Entry) (selected : List Key := []) : Input :=
  ⟨entry, fun _ => ⟨0, 0, true⟩, fun _ => true, selected, false⟩

def old (s : Batch) (e : Input) : Reply :=
  if e.entry == .nested then refill 2 s e else step 2 s e

def rotations : Nat → List Input
  | 0 => []
  | n + 1 => event .poll [a,b] :: event .nested [c,d] :: event .poll [] :: rotations n

theorem displaced (n g : Nat) :
    some b ∉ run old ⟨g, []⟩ (rotations n) := by
  induction n generalizing g with
  | zero => simp [rotations, run]
  | succ n ih =>
    have once : run old ⟨g, []⟩ (rotations (n + 1)) =
        some a :: some c :: some d :: run old ⟨g + 2, []⟩ (rotations n) := by
      simp [rotations, run, old, step, enabled, event, seek, pick, refill, claim,
        valid, a, c, d]
    rw [once]
    simp only [List.mem_cons, show some b ≠ some a by decide,
      show some b ≠ some c by decide, show some b ≠ some d by decide, false_or]
    exact ih (g + 2)

def trace (tick : Batch → Input → Reply) (es : List Input) : List (Option Nat) :=
  (run tick ⟨0, []⟩ es).map (fun out => out.map Key.fd)

#eval trace old (rotations 3)
#eval trace (step 2) (rotations 3)

-- A paused outer frame and two nested calls share one cursor.
example : trace (step 4) [event .poll [a,b,c,d], event .nested [b,c],
    event .nested [b,c], event .pause, event (.resume 1)] =
    [some 1, some 2, some 3, none, some 4] := by decide

-- A dry prefix cannot obscure a fresh sibling or force a fresh selection.
def onlyC : Input := { event .nested [a] with ready := fun k => k == c }
example : step 4 ⟨1,[b,c,d]⟩ onlyC = (⟨1,[d]⟩, some c) := by decide

-- Empty nested probe preserves even a dry, still registered watch.
def dry : Input := { event .nested with ready := fun _ => false }
example : step 4 ⟨1,[b]⟩ dry = (⟨1,[b]⟩, none) := by decide

-- New evidence after a dry scan replaces the old batch. A stale outer
-- return cannot dispatch from the replacement. Its next poll can.
example : trace (step 4) [event .poll [a,b], { onlyC with selected := [c,d] },
    event (.resume 1), event .poll] = [some 1, some 3, none, some 4] := by decide

-- Same filter, same selector identity, later registration stamp.
def rearm : Input := { event .poll with lookup := fun _ => ⟨0, 1, true⟩ }
example : step 2 ⟨1,[b]⟩ rearm = (⟨1,[]⟩, none) ∧
    step 2 ⟨1,[]⟩ { rearm with selected := [b] } = (⟨2,[]⟩, some b) := by decide

-- Recycled fd with a different selector identity.
example : step 2 ⟨3,[b]⟩ { rearm with lookup := fun _ => ⟨1, 1, true⟩ } =
    (⟨3,[]⟩, none) := by decide

-- Manual nested poll after the callback removed the entire cohort.
def quiescent : Input :=
  { event .nested with emptyPoll := true, lookup := fun _ => ⟨0, 0, false⟩ }
example : consistent quiescent := by simp [consistent, quiescent, event]
example : reactorStep 4 ⟨1, [b, c, d]⟩ quiescent = (⟨1, []⟩, none) := by decide

end ReadyBatch

#print axioms ReadyBatch.probe_refines
#print axioms ReadyBatch.probe_hit
#print axioms ReadyBatch.reactor_bound
#print axioms ReadyBatch.quiescence
#print axioms ReadyBatch.bounded
#print axioms ReadyBatch.stale_frame_stops
#print axioms ReadyBatch.dry_probe_preserves
#print axioms ReadyBatch.displaced
#print axioms ReadyBatch.turn_bound

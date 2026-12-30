import Std

/-!
Black-box service windows. One row is one completed outer opportunity.
The only inputs are actual service counts. Every offered class is expected
to have service available during each turn. The two directions of one
application socket constitute a single I/O class. Directional gaps are
reported separately, counting only turns when the socket made progress.

The checked ideal is parameterized by the caller: every full window of W
consecutive turns must contain a completion for each offered class. A run
of W zeros in one class is exactly a violating window. This test makes no
claim about infinite executions or the elapsed time between completions.
-/
namespace Windows

structure Run where
  length : Nat := 0
  gap : Nat := 0
  peak : Nat := 0
  first : Nat := 0
  total : Nat := 0
  deriving Inhabited

def Run.observe (r : Run) (count : Nat) : Run :=
  let now := r.length + 1
  let missed := if count == 0 then r.gap + 1 else 0
  { length := now
    gap := missed
    peak := max missed r.peak
    first := if r.first == 0 && count != 0 then now else r.first
    total := r.total + count }

def Run.covers (r : Run) (width : Nat) : Bool :=
  decide (0 < width ∧ width ≤ r.length ∧ r.peak < width)

-- Count leading and trailing gaps exactly as interior gaps.
def checked (counts : List Nat) (width : Nat) : Bool :=
  ((counts.foldl Run.observe {}).covers width)

example : checked [0, 0, 1] 2 = false := by decide
example : checked [1, 0, 0] 2 = false := by decide
example : checked [1, 0, 1] 2 = true := by decide
example : checked [1, 0, 1] 1 = false := by decide

structure Sample where
  name : String
  size : Nat
  posts : Bool
  receive : Bool
  send : Bool
  timer : Run := {}
  localWork : Run := {}
  posted : Run := {}
  io : Run := {}
  rx : Run := {}
  tx : Run := {}
  ioWhileOthersRan : Run := {}

def Sample.record (s : Sample) (t l p r w : Nat) : Sample :=
  let peers := t != 0 && l != 0 && (!s.posts || p != 0)
  let progress := r + w
  { s with
    timer := s.timer.observe t
    localWork := s.localWork.observe l
    posted := s.posted.observe p
    io := s.io.observe progress
    rx := if progress == 0 then s.rx else s.rx.observe r
    tx := if progress == 0 then s.tx else s.tx.observe w
    ioWhileOthersRan := s.ioWhileOthersRan.observe (if peers then progress else 1) }

def Sample.ok (s : Sample) (width : Nat) : Bool :=
  s.timer.covers width && s.localWork.covers width &&
  (!s.posts || s.posted.covers width) && s.io.covers width

def Sample.report (s : Sample) (width : Nat) : String :=
  let verdict := if s.ok width then "OK" else "MISS"
  let postGap := if s.posts then toString s.posted.peak else "-"
  let onlyRx := if s.receive && s.send then toString s.tx.peak else "-"
  let onlyTx := if s.receive && s.send then toString s.rx.peak else "-"
  s!"{s.name} {verdict} turns={s.size} timerGap={s.timer.peak} localGap={s.localWork.peak} " ++
  s!"postGap={postGap} ioGap={s.io.peak} peersOnly={s.ioWhileOthersRan.peak} " ++
  s!"firstIO={s.io.first} rxOnly={onlyRx} txOnly={onlyTx} " ++
  s!"timer={s.timer.total} local={s.localWork.total} posted={s.posted.total} " ++
  s!"read={s.rx.total} written={s.tx.total}"

def unsigned (word : String) : IO Nat := do
  let some n := word.toNat? | throw (IO.userError s!"bad count {word}")
  return n

def flag (word : String) : IO Bool := do
  if word == "1" then return true
  if word == "0" then return false
  throw (IO.userError s!"bad flag {word}")

end Windows
open Windows

def main (args : List String) : IO UInt32 := do
  let [file, span] := args | throw (IO.userError "usage: lean --run ClassWindows.lean FILE W")
  let width ← unsigned span
  let mut active : Option Sample := none
  let mut count := 0
  let mut failures := 0
  for line in (← IO.FS.readFile file).splitOn "\n" do
    let tokens := (line.splitOn " ").filter (fun word => !word.isEmpty)
    if tokens.isEmpty then continue
    match active, tokens with
    | none, ["case", name, size, p, rx, tx] =>
      let n ← unsigned size
      if width == 0 || decide (n < width) then throw (IO.userError "invalid window")
      let postEnabled ← flag p
      let readEnabled ← flag rx
      let writeEnabled ← flag tx
      if !readEnabled && !writeEnabled then throw (IO.userError "no socket offered")
      active := some { name := name, size := n, posts := postEnabled,
                       receive := readEnabled, send := writeEnabled }
    | some s, [t, l, p, r, w] =>
      let nt ← unsigned t
      let nl ← unsigned l
      let np ← unsigned p
      let nr ← unsigned r
      let nw ← unsigned w
      if (!s.posts && np != 0) || (!s.receive && nr != 0) || (!s.send && nw != 0) then
        throw (IO.userError "service for an unoffered class")
      active := some (s.record nt nl np nr nw)
    | some s, ["done"] =>
      if s.io.length != s.size then throw (IO.userError s!"wrong length for {s.name}")
      IO.println (s.report width)
      if !s.ok width then failures := failures + 1
      count := count + 1
      active := none
    | _, _ => throw (IO.userError s!"bad row {line}")
  if active.isSome || count == 0 then throw (IO.userError "empty or truncated trace")
  IO.println s!"trials={count} width={width} missed={failures}"
  return if failures == 0 then 0 else 1

import Std

/-!
Semantic monitor for a controlled, single-owner socket experiment.

The inputs are application observations. A grant is one externally supplied
byte. The fixture controls every reader. No signals, changing peer state,
unreported work, budget-expiring callbacks or external posts are assumed.

A finite trial can refute the strict per-turn service ideal. It cannot
establish or refute eventual service from a single delayed turn. Report
outstanding obligations and longest unproductive run separately.
-/
namespace Service

structure Account where
  revision : Nat := 0
  credit : Nat := 0
  served : Nat := 0
  deriving Inhabited

structure Trial where
  name : String
  users : Array Account := #[]
  posted : Nat := 0
  completed : Nat := 0
  successful : Nat := 0
  previous : Nat := 0
  idle : Nat := 0
  occupied : Nat := 0
  runLength : Nat := 0
  peak : Nat := 0
  retired : Nat := 0
  empty : Nat := 0
  uncovered : Nat := 0

def debt (s : Trial) : Nat :=
  s.users.foldl (fun n a => n + a.credit) (s.posted - s.completed)

def progress (s : Trial) : Nat := s.successful + s.completed

-- Outstanding useful work must advance within a service opportunity.
-- A batch may do any amount of useful work, in any order.
def turn (s : Trial) : Trial :=
  let miss := decide (debt s > 0) && progress s == s.previous
  let length := if miss then s.runLength + 1 else 0
  { s with
    previous := progress s
    occupied := s.occupied + (if miss then 1 else 0)
    runLength := length
    peak := max s.peak length }

-- Only obligations on a finite trace. 'coverage' is an optional,
-- caller-declared checkpoint for continuously supplied peers.
def accepts (s : Trial) : Bool :=
  s.idle == 0 && s.occupied == 0 && s.retired == 0 &&
  s.empty == 0 && s.uncovered == 0 && debt s == 0

def number (text : String) : Except String Nat :=
  match text.toNat? with
  | none => .error s!"expected unsigned integer, got {text}"
  | some n => .ok n

def user (s : Trial) (i : Nat) : Except String Account :=
  match s.users[i]? with
  | some a => .ok a
  | none => .error s!"unregistered reader {i}"

def step (s : Trial) (words : List String) : Except String Trial := do
  match words with
  | ["arm", x, ver] =>
    let i ← number x
    let rev ← number ver
    if i == s.users.size && decide (rev > 0) then
      return { s with users := s.users.push { revision := rev } }
    let a ← user s i
    if rev ≤ a.revision then throw "logical revision did not advance"
    return { s with users := s.users.set! i { a with revision := rev } }
  | ["give", x, amount] =>
    let i ← number x
    let n ← number amount
    let a ← user s i
    return { s with users := s.users.set! i { a with credit := a.credit + n } }
  | ["take", x, ver, ok] =>
    let i ← number x
    let rev ← number ver
    let result ← number ok
    if result > 1 then throw "each read must consume zero or one byte"
    let a ← user s i
    let invalid := rev != a.revision
    let dry := result == 0 || a.credit == 0
    let good := if invalid || dry then 0 else 1
    let updated := { a with credit := a.credit - result, served := a.served + good }
    return { s with
      users := s.users.set! i updated
      successful := s.successful + good
      retired := s.retired + (if invalid then 1 else 0)
      empty := s.empty + (if dry then 1 else 0) }
  | ["post"] => return { s with posted := s.posted + 1 }
  | ["run"] =>
    if s.completed ≥ s.posted then throw "marker executed without a matching post"
    return { s with completed := s.completed + 1 }
  | ["idle", amount] =>
    let n ← number amount
    if debt s != 0 then throw "idle observation with outstanding work"
    -- Consecutive silent returns from a blocking operation with no event.
    return { s with idle := s.idle + n }
  | ["turn"] => return turn s
  | ["coverage"] =>
    let waiting := s.users.filter (fun a => decide (a.credit > 0) && a.served == 0)
    return { s with uncovered := s.uncovered + waiting.size }
  | _ => throw s!"unknown event {words}"

-- Examples of the independent contract. No native trace is baked in.
example : accepts { name := "quiet" } = true := by decide
example : accepts { name := "spurious", idle := 1 } = false := by decide
example : (turn { name := "owed", posted := 1 }).occupied = 1 := by decide
example : (turn { name := "moved", posted := 2, completed := 1 }).occupied = 0 := by decide

def summary (s : Trial) : String :=
  let verdict := if accepts s then "OK" else "COUNTEREXAMPLE"
  s!"{s.name} {verdict} idle={s.idle} occupied={s.occupied} longest={s.peak} " ++
  s!"unserved={debt s} retired={s.retired} empty={s.empty} uncovered={s.uncovered} " ++
  s!"reads={s.successful} markers={s.completed}/{s.posted}"

end Service

open Service

def main (args : List String) : IO UInt32 := do
  let [file] := args | throw (IO.userError "usage: lean --run Service.lean FILE")
  let mut active : Option Trial := none
  let mut count := 0
  let mut failures := 0
  for line in (← IO.FS.readFile file).splitOn "\n" do
    let tokens := (line.splitOn " ").filter (fun word => !word.isEmpty)
    if tokens.isEmpty then continue
    match active, tokens with
    | none, ["begin", name] => active := some { name := name }
    | some s, ["done"] =>
      IO.println (summary s)
      if !accepts s then failures := failures + 1
      count := count + 1
      active := none
    | some s, words =>
      match step s words with
      | .ok next => active := some next
      | .error msg => throw (IO.userError s!"{s.name}: {line}: {msg}")
    | _, _ => throw (IO.userError s!"expected a new trial at {line}")
  if active.isSome || count == 0 then throw (IO.userError "truncated or empty trace")
  IO.println s!"trials={count} rejected={failures}"
  return if failures == 0 then 0 else 1

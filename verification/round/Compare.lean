import ClientService

/-!
Project successful client identifiers from a live run onto the minimax
monitor. No selector, batch order, or implementation state is observed.
The diagnostic counts *successful callbacks*. A stalled turn could provide
fewer opportunities than k, so report how many calls were actually full.
-/
open ClientService

private def numbers (s : String) : IO (Array Nat) := do
  let mut answer := #[]
  for word in s.splitOn "," do
    let some v := word.toNat? | throw (IO.userError "bad sequence")
    answer := answer.push v
  return answer

private def visit (line : String) : IO (Bool × Bool) := do
  let [nText, depth, boundaries, payments] := line.splitOn " "
    | throw (IO.userError "missing trial columns")
  let some n := nText.toNat? | throw (IO.userError "missing cohort")
  let some d := depth.toNat? | throw (IO.userError "bad depth")
  let ends ← numbers boundaries
  let paid ← numbers payments
  if n == 0 || ends.isEmpty || ends.back? != some paid.size || paid.size < n then
    throw (IO.userError "incomplete trial")
  let mut last := 0
  let mut full := true
  for stop in ends do
    if stop ≤ last || stop > last + d + 1 then throw (IO.userError "bad turn")
    if stop != last + d + 1 then full := false
    last := stop
  let mut receipts := Array.replicate n 0
  let mut count := 0
  let mut first := 0
  let mut missed := 0
  for j in [:paid.size] do
    let client := paid[j]!
    if client ≥ n then throw (IO.userError "unknown client")
    if j ≥ n then
      let expired := paid[j-n]!
      receipts := receipts.modify expired (· - 1)
      if receipts[expired]! == 0 then count := count - 1
    if receipts[client]! == 0 then count := count + 1
    receipts := receipts.modify client (· + 1)
    if j + 1 == n then first := count
    if j + 1 ≥ n && count < n then missed := missed + 1
  let paidAt : Trace := fun j => paid[j]?
  let good := check paidAt n n
  if good != (first == n) then throw (IO.userError "monitor disagrees")
  let mut earliest := 0
  let mut observed := Array.replicate n false
  let mut distinct := 0
  for j in [:paid.size] do
    let client := paid[j]!
    if !observed[client]! then
      observed := observed.set! client true
      distinct := distinct + 1
      if distinct == n then earliest := j + 1
  let turn := if earliest == 0 then 0 else (ends.takeWhile (· < earliest)).size + 1
  IO.println s!"{n},{d},{d+1},{full},{first},{earliest},{turn},{optimum n (d+1)},{missed},{paid.size+1-n}"
  return (good, missed == 0)

def main (args : List String) : IO UInt32 := do
  let [file] := args | throw (IO.userError "usage: lean --run Compare.lean TRACE")
  let mut trials := 0
  let mut early := 0
  let mut late := 0
  IO.println "clients,depth,maximumCredits,allFull,firstN,firstCoverage,firstTurn,idealFullTurn,missedWindows,totalWindows"
  for line in (← IO.FS.readFile file).splitOn "\n" do
    if line.isEmpty then continue
    let (a,b) ← visit line
    trials := trials + 1
    if a then early := early + 1
    if b then late := late + 1
  if trials == 0 then throw (IO.userError "empty trace")
  IO.eprintln s!"trials={trials} firstN={early} allSlidingWindows={late}"
  return if early == trials && late == trials then 0 else 1

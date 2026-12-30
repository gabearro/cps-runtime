import LeaseProgress

/- The native probe drives the runtime state machine. This table uses
   the logical batch, admission and bound functions independently. -/
open IdleLease LeaseProgress

private def gate (depth spent change witness : Nat) : IO Unit := do
  let old : Batch := ⟨1, depth, true⟩
  let current : Batch := match change with
    | 1 => ⟨2, depth, true⟩
    | 2 => ⟨1, depth - 1, true⟩
    | 3 => ⟨1, depth, false⟩
    | _ => old
  let l : Ledger := ⟨old, spent⟩
  let t : Ticket := ⟨1, 3⟩
  let seen := if witness = 1 then some t else none
  let v := visit t seen 1 l current true true
  let count := (applyVisit ⟨t, .offered⟩ (eligible t) v).grants
  let first := if surplus l current then 2 else count
  let later : Ledger := ⟨current, debit l current + count⟩
  let second := if surplus later current then 2 else 0
  let more := if first = 2 ∧ second = 2 then 1 else 0
  IO.println s!"gate {depth} {spent} {change} {witness} {first} {second} {more}"

private def probe (anchor : Batch) (variation cut i : Nat) : Check :=
  let normal : Check := ⟨anchor, anchor, 0, true⟩
  if i ≠ cut then normal else
    match variation with
    | 1 => { normal with others := 1 }
    | 2 => { normal with current := ⟨7, anchor.selected - 1, true⟩ }
    | 3 => { normal with current := ⟨8, anchor.selected, true⟩ }
    | 4 => { normal with previous := ⟨7, anchor.selected, false⟩ }
    | 5 => { normal with spare := false }
    | _ => normal

def main : IO Unit := do
  for depth in [0, 1, 2, 3, 4, 16, 31, 32, 63, 64] do
    for spent in [0, 1, 2, 15, 31, 63, 127] do
      for change in [:4] do
        for witness in [:2] do
          gate depth spent change witness
    let anchor : Batch := ⟨7, depth, true⟩
    for variation in [:6] do
      for cut in [0, 1, 7, 14] do
        let checks := (List.range 15).map (probe anchor variation cut)
        let grants := extras anchor 1 checks
        IO.println s!"batch {depth} {variation} {cut} {grants}"

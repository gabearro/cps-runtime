## Emit deterministic decisions from the runtime primitives. Compare
## with the independently generated LeaseReplay.lean table in check.sh.
import cps/private/lease_progress

const Depths = [0, 1, 2, 3, 4, 16, 31, 32, 63, 64]

proc sample(p: var ReactorProgress, batch: uint64, depth: int,
            executing = true): uint64 =
  (addr p).publish(batch, depth, executing)
  p.snapshot()

proc gate(depth, spent, change, witness: int) =
  var p: ReactorProgress
  let old = p.sample(1, depth)
  var first: SpareTurn
  doAssert p.consider(first, false, old) == preferOwner
  for i in 0 ..< spent:
    var peer: SpareTurn
    doAssert p.consider(peer, true, old) != preferOwner
    p.debit(peer, old)
  let current = case change
    of 1: p.sample(2, depth)
    of 2: p.sample(1, max(depth - 1, 0))
    of 3: p.sample(1, depth, false)
    else: p.snapshot()
  var here, next: SpareTurn
  let result1 = p.consider(here, witness == 1, current)
  var more = false
  if result1 != preferOwner:
    p.debit(here, current)
    more = not here.stop and p.stillExcess(here, p.snapshot())
  let result2 = p.consider(next, false, p.snapshot())
  echo "gate ", depth, " ", spent, " ", change, " ", witness, " ",
       ord(result1), " ", ord(result2), " ", ord(more)

proc batch(depth, variation, cut: int) =
  var p: ReactorProgress
  let old = p.sample(7, depth)
  var initial, helper: SpareTurn
  doAssert p.consider(initial, false, old) == preferOwner
  doAssert p.consider(helper, true, old) != preferOwner
  p.debit(helper, old)
  var grants = 0
  for i in 0 ..< 15:
    if helper.stop: break
    if i == cut:
      var other: SpareTurn
      case variation
      of 1:
        doAssert p.consider(other, true, old) != preferOwner
        p.debit(other, old)
      of 2: discard p.sample(7, max(depth - 1, 0))
      of 3: discard p.sample(8, depth)
      of 4:
        discard p.consider(other, false, p.sample(7, depth, false))
        discard p.sample(7, depth)
      of 5: break
      else: discard
    let current = p.snapshot()
    if not p.stillExcess(helper, current): break
    doAssert p.consider(helper, false, current) == excessWork
    p.debit(helper, current)
    inc grants
  echo "batch ", depth, " ", variation, " ", cut, " ", grants

for depth in Depths:
  for spent in [0, 1, 2, 15, 31, 63, 127]:
    for change in 0 .. 3:
      for witness in 0 .. 1:
        gate(depth, spent, change, witness)
  for variation in 0 .. 5:
    for cut in [0, 1, 7, 14]:
      batch(depth, variation, cut)

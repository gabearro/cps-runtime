import WakeIdeal

/-! Deliberately bad policies. Neither is asserted to describe the runtime. -/
namespace WakeControl
open WakeIdeal

/-- This policy notices the sleeper too late. Work can arrive between
    commitment and actual blocking, when the owner cannot recheck work. -/
def sleepingOnly (v : View) : List Event → List Bool
  | [] => []
  | e :: es =>
      let next := advance v e
      let send := match e with
        | .publish _ => v.owner == .sleeping
        | _ => false
      send :: sleepingOnly next es

theorem loses_early_wake :
    ¬ Covers false false (timeline {} beforeBlock) (sleepingOnly {} beforeBlock) := by
  intro covered
  have impossible : false = true := covered.2.2.2.1 rfl
  cases impossible

/-- A second publication while the first wake is outstanding is redundant. -/
example : cost (sleepingOnly {} burst) = 2 ∧ cost (signals burst) = 1 := by decide

end WakeControl

import Attempt

/-!
Mutation check only. This deliberately bad policy ignores all cancellation
requests after the first. The proof below exhibits an observable difference
without assuming the runtime implements this policy.
-/
namespace AttemptControl
open Attempt

def badRetry : List Request → Outcome
  | [] => .pending
  | .cancelSource :: _ => .cancelled
  | .cancelWrapper :: rest =>
      if (firstSettlement rest).isSome then .pending else .cancelled
  | _ :: rest => badRetry rest

-- This is the settled case in test_io_attempt.nim. Offer 0 stands for
-- an unrelated, losing completion. Its payload cannot be observed.
def conflict : List Request :=
  [.cancelWrapper, .settleWrapper 41, .cancelSource, .offerSource 0]

theorem distinguishesBadRetry :
    observe conflict (sourceResult [⟨conflict, none⟩]) = (.cancelled, .value 41) ∧
    observe conflict (badRetry conflict) = (.pending, .value 41) := by
  decide

theorem sameHistoryWithCommit :
    observe conflict (sourceResult [⟨conflict, some 73⟩]) = (.value 73, .value 41) := by
  decide

theorem ordinaryCasesWouldMissIt :
    badRetry [.cancelSource] = sourceResult [⟨[.cancelSource], none⟩] ∧
    badRetry [.cancelWrapper, .cancelSource] =
      sourceResult [⟨[.cancelWrapper, .cancelSource], none⟩] := by
  decide

end AttemptControl

import OrderedWrite

/- Sensitivity check only. This artificial policy admits a second request
   despite outstanding work. It does not assert anything about a runtime. -/
namespace BadAdmission
open OrderedWrite

def replaceAlways (s : Sink) (id : Nat) (header body : Bytes) : Sink :=
  submit ⟨s.wire, none⟩ id header body

def waiting : Sink :=
  serve [5, 0] (submit ⟨[], none⟩ 1 [1,2,3,4] [5,6,7,8])

example : waiting = ⟨[1,2,3,4,5], some ⟨1, [6,7,8]⟩⟩ := by decide

theorem control_rejects_replacement :
    submit waiting 2 [9] [10] = waiting := by decide

theorem lost_obligation :
    promised (replaceAlways waiting 2 [9] [10]) ≠ promised waiting := by decide

theorem bad_wire :
    (grant (replaceAlways waiting 2 [9] [10]) 3).wire ≠
    (grant (submit waiting 2 [9] [10]) 3).wire := by decide

end BadAdmission

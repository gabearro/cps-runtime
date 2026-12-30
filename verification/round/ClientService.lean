import Std

/-!
Worst first service for a fixed cohort, independent of any implementation.

At the boundary clients 0,...,N-1 each have one eligible obligation. They
remain eligible until paid. One opportunity can pay at most one client.
Some i means a successful service for logical client i. None is a wasted
opportunity. Further services of i are allowed but cannot cover a peer.
Later clients have fresh identities. No cancellation, external consumer,
mandatory priority or deadline prevents serving any original client.

Slots are numbered from zero. A budget b covers slots [0,b). The worst
first-service cost is at most b exactly when all N clients are covered.
This predicate also handles schedules that never serve some clients.
-/
namespace ClientService

abbrev Trace := Nat → Option Nat

def Paid (x : Trace) (i b : Nat) : Prop :=
  ∃ j, j < b ∧ x j = some i

def Covered (x : Trace) (n b : Nat) : Prop :=
  ∀ i, i < n → Paid x i b

-- This lower bound quantifies over *every* trace, even one selected with
-- perfect knowledge of future demand. No productivity assumption is used.
-- Delete the last opportunity. If it was needed to pay i < n, relabel
-- earlier services of client n as i. The smaller problem has n clients.
theorem capacity (x : Trace) (n b : Nat) (allPaid : Covered x n b) :
    n ≤ b := by
  induction b generalizing x n with
  | zero =>
    by_cases h : n = 0
    · omega
    · obtain ⟨j, hj, _⟩ := allPaid 0 (by omega)
      omega
  | succ b ih =>
    cases n with
    | zero => exact Nat.zero_le _
    | succ n =>
      let shorter : Trace := fun j => if x j = some n then x b else x j
      have reduced : Covered shorter n b := by
        intro i hi
        by_cases last : x b = some i
        · obtain ⟨j, hj, paid⟩ := allPaid n (by omega)
          have earlier : j < b := by
            by_cases eq : j = b
            · subst j
              rw [paid] at last
              have impossible := Option.some.inj last
              omega
            · omega
          exact ⟨j, earlier, by simp [shorter, paid, last]⟩
        · obtain ⟨j, hj, paid⟩ := allPaid i (by omega)
          have earlier : j < b := by
            by_cases eq : j = b
            · subst j
              exact False.elim (last paid)
            · omega
          exact ⟨j, earlier, by simp [shorter, paid, Nat.ne_of_lt hi]⟩
      exact Nat.succ_le_succ (ih shorter n reduced)

-- A turn makes k opportunities available. Unused slots still count.
-- No claim is made that an arbitrary runtime tick supplies k slots.
def optimum : Nat → Nat → Nat
  | 0, _ => 0
  | n + 1, k => n / k + 1

theorem ceiling (n k t : Nat) (positive : 0 < k) :
    optimum n k ≤ t ↔ n ≤ t * k := by
  cases n with
  | zero => simp [optimum]
  | succ n =>
    change n / k < t ↔ n < t * k
    exact Nat.div_lt_iff_lt_mul positive

theorem lower (x : Trace) (n k t : Nat) (positive : 0 < k)
    (done : Covered x n (t * k)) : optimum n k ≤ t :=
  (ceiling n k t positive).2 (capacity x n _ done)

-- Any ordering of the original cohort works. The continuation represents
-- any feasible sequence of later services, including infinitely many new
-- clients and renewals. It can start after this finite prefix. The witness
-- never inspects the continuation to choose an original client.
def Order (n : Nat) (order : Nat → Nat) : Prop :=
  ∀ i, i < n → ∃ j, j < n ∧ order j = i

def roundFirst (n : Nat) (order : Nat → Nat) (more : Trace) : Trace :=
  fun j => if j < n then some (order j) else more (j - n)

theorem preserves (n : Nat) (order : Nat → Nat) (more : Trace) (j : Nat) :
    roundFirst n order more (n + j) = more j := by
  have enough : ¬ n + j < n := by omega
  have offset : n + j - n = j := by omega
  simp [roundFirst, enough, offset]

theorem attain (n b : Nat) (order : Nat → Nat) (valid : Order n order)
    (more : Trace) (budget : n ≤ b) : Covered (roundFirst n order more) n b := by
  intro i hi
  obtain ⟨j, hj, receipt⟩ := valid i hi
  exact ⟨j, by omega, by simp [roundFirst, hj, receipt]⟩

-- Minimax: the smallest uniform worst-client guarantee is ceil(N/k).
-- Every continuation is allowed. The witness also preserves it in full.
theorem minimax (n k t : Nat) (positive : 0 < k) :
    (∃ rule : Trace → Trace,
      (∀ more, Covered (rule more) n (t * k)) ∧
      (∀ more j, rule more (n + j) = more j)) ↔ optimum n k ≤ t := by
  constructor
  · intro witness
    obtain ⟨rule, bound, _⟩ := witness
    exact lower _ n k t positive (bound (fun _ => some 0))
  · intro enough
    have valid : Order n id := fun i hi => ⟨i, hi, rfl⟩
    refine ⟨roundFirst n id, ?_, preserves n id⟩
    intro more
    exact attain n _ id valid more ((ceiling n k t positive).1 enough)

-- A finite monitor for a trace with a known opportunity budget. Check
-- logical identities and successful service before constructing the trace.
def check (x : Trace) (n b : Nat) : Bool :=
  (List.range n).all fun i => (List.range b).any fun j => x j == some i

theorem monitor (x : Trace) (n b : Nat) :
    check x n b = true ↔ Covered x n b := by
  simp [check, Covered, Paid, List.all_eq_true, List.any_eq_true, List.mem_range]

-- Negative example. After each completion client 0 has a fresh renewal.
-- All opportunities deliver useful work. Client 1 is continuously owed.
def hot : Trace := fun _ => some 0

theorem productiveButUnfair :
    (∀ j, (hot j).isSome = true) ∧ (∀ b, ¬ Paid hot 1 b) := by
  simp [hot, Paid]

#guard (List.range 4).all (fun j => (hot j).isSome)
#guard !(check hot 2 4)
#guard check (roundFirst 2 id hot) 2 2
#guard optimum 0 3 == 0
#guard optimum 5 2 == 3
#guard !(check (roundFirst 5 id hot) 5 (2 * 2))
#guard check (roundFirst 5 id hot) 5 (3 * 2)

end ClientService

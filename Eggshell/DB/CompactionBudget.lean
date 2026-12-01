module
public import Std
@[expose] public section
namespace Eggshell.DB.CompactionBudget

/-- A completed evacuation retains `base` physical bytes. Charge the next
whole retained range to subsequent appends, not to every changed root. The
constant is a work/space policy, not a total database or client limit. -/
def due (base appended : Nat) : Bool := decide (0 < appended ∧ base ≤ 4 * appended)

theorem no_writes_no_scan (base : Nat) : due base 0 = false := by simp [due]

theorem below_budget (h : 4 * appended < base) : due base appended = false := by
  simp [due]; omega

theorem admitted_cost (accepted : due base appended = true) :
    base + appended ≤ 5 * appended := by
  simp only [due, decide_eq_true_eq] at accepted
  omega

/-- The runtime's accounting refinement must bound the captured sealed range
by the previous retained bytes plus subsequent appended bytes. Recovery of
unpublished allocations is explicitly outside the ordinary pacing policy. -/
theorem captured_range_charged (accepted : due base appended = true)
    (accounted : captured ≤ base + appended) : captured ≤ 5 * appended := by
  have := admitted_cost accepted
  omega

theorem due_after_more_writes (accepted : due base appended = true) (extra : Nat) :
    due base (appended + extra) = true := by
  simp only [due, decide_eq_true_eq] at *
  omega

/-- Applying the gate repeatedly does not hide a scan proportional to all
history. Each cycle must charge a disjoint post-completion append interval. -/
theorem cycles_charged (cycles : List (Nat × Nat))
    (accepted : ∀ cycle ∈ cycles, due cycle.1 cycle.2 = true) :
    (cycles.map (fun cycle => cycle.1 + cycle.2)).sum ≤
      5 * (cycles.map Prod.snd).sum := by
  induction cycles with
  | nil => simp
  | cons cycle rest ih =>
    have first := admitted_cost (accepted cycle (by simp))
    have remaining := ih (fun item member => accepted item (by simp [member]))
    simp only [List.map_cons, List.sum_cons, Nat.mul_add]
    omega

end Eggshell.DB.CompactionBudget

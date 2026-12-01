module

public import Eggshell.Evidence

@[expose] public section

namespace Eggshell.Validity

inductive Upstream where
  | current
  | relocated
  | changed
  | missing
  | ambiguous
  | unknown
  deriving Repr, DecidableEq

namespace Upstream

def reusable : Upstream → Bool
  | .current | .relocated => true
  | .changed | .missing | .ambiguous | .unknown => false

end Upstream

structure Check where
  scopeCompatible : Bool
  evidence : Evidence.Receipt
  snapshot : Evidence.Snapshot
  upstream : List Upstream

inductive Decision where
  | completed
  | advisory
  deriving Repr, DecidableEq

/-- Similarity is absent by construction: only scope, evidence, and upstream facts decide. -/
def decide (check : Check) : Decision :=
  if check.scopeCompatible && check.evidence.current check.snapshot &&
      check.upstream.all Upstream.reusable then .completed else .advisory

theorem completed_requires_scope_evidence_and_upstream {check : Check}
    (completed : decide check = .completed) :
    check.scopeCompatible = true ∧
      check.evidence.current check.snapshot = true ∧
      check.upstream.all Upstream.reusable = true := by
  simp [decide] at completed
  exact ⟨completed.1, completed.2.1,
    List.all_eq_true.mpr completed.2.2⟩

theorem unknown_upstream_never_completes {check : Check}
    (unknown : .unknown ∈ check.upstream) : decide check = .advisory := by
  unfold decide
  have rejected : check.upstream.all Upstream.reusable = false := by
    rw [List.all_eq_false]
    exact ⟨.unknown, unknown, by simp [Upstream.reusable]⟩
  simp [rejected]

theorem ambiguous_upstream_never_completes {check : Check}
    (ambiguous : .ambiguous ∈ check.upstream) : decide check = .advisory := by
  unfold decide
  have rejected : check.upstream.all Upstream.reusable = false := by
    rw [List.all_eq_false]
    exact ⟨.ambiguous, ambiguous, by simp [Upstream.reusable]⟩
  simp [rejected]

end Eggshell.Validity

module

public import Eggshell.Matcher

@[expose] public section
namespace Eggshell.Matcher.Completion

/-- A kernel certificate concerns the model's equality and observation chain.
It does not certify the truth of an Outcome's prose or external freshness. -/
structure Certificate (discovery : Discovery) (matched : Match) : Type where
  intrinsic : matched.retrieved = false
  completed : matched.judgment.delivery = .completed
  equality : Equivalent discovery.generators
    matched.work.currentFragment matched.work.pastFragment
  observation : matched.projectedEdge = matched.edge ∨
    matched.edge.relation ∈ matched.projectedEdge.observations

/-- Recheck equality in the final generated quotient. A remembered Boolean
alignment, retrieval nomination, or merely Exact-safe partition is insufficient.
All proof fields erase from the executable certification gate. -/
def certify? (discovery : Discovery) (matched : Match) :
    Option (Certificate discovery matched) :=
  if intrinsic : matched.retrieved = false then
    if completed : matched.judgment.delivery = .completed then
      if same : discovery.view.quotient.toEquality.same
          matched.work.currentFragment matched.work.pastFragment = true then
        some ⟨intrinsic, completed, discovery.generated _ _ same,
          matched.projectedEdge_has_owner_provenance⟩
      else none
    else none
  else none

theorem retrieved_rejected (discovery : Discovery) (matched : Match)
    (retrieved : matched.retrieved = true) : certify? discovery matched = none := by
  simp [certify?, retrieved]

theorem unsupported_equality_rejected (discovery : Discovery) (matched : Match)
    (unsupported : ¬ Equivalent discovery.generators
      matched.work.currentFragment matched.work.pastFragment) :
    certify? discovery matched = none := by
  have different : discovery.view.quotient.toEquality.same
      matched.work.currentFragment matched.work.pastFragment ≠ true := by
    intro same
    exact unsupported (discovery.generated _ _ same)
  simp [certify?, different]

/-- Theorem 1's kernel boundary: accepted completed reuse has a current
Union/congruence derivation, preserves Exact authority, and retains the original
Outcome relation either literally or as Exact observation provenance. -/
theorem certified_completion (discovery : Discovery) (matched : Match)
    (accepted : (certify? discovery matched).isSome = true) :
    matched.retrieved = false ∧ matched.judgment.delivery = .completed ∧
      Equivalent discovery.generators matched.work.currentFragment matched.work.pastFragment ∧
      Value.SameExactFootprint matched.work.currentFragment matched.work.pastFragment ∧
      (matched.projectedEdge = matched.edge ∨
        matched.edge.relation ∈ matched.projectedEdge.observations) := by
  cases found : certify? discovery matched with
  | none => simp [found] at accepted
  | some certificate =>
    exact ⟨certificate.intrinsic, certificate.completed, certificate.equality,
      certificate.equality.exactAuthority, certificate.observation⟩

end Eggshell.Matcher.Completion

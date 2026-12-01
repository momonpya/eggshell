module

public import Eggshell.DB.NativeSource
public import Eggshell.DB.IndexedWork

@[expose] public section
namespace Eggshell.DB.IndexedSource
open Matcher IndexedWork

/-- Source policy for the body-free matching path. Unresolved projections
retain their original state; they are neither dropped as empty context nor
promoted to completed matches. Rejected sources require no projection. -/
def applyMatch (source : NativeSource.Assessment) (hit : ResolvedMatch) : Option ResolvedMatch :=
  if !source.accepts then none else
  match hit.context with
  | .overBudget => some hit
  | .complete context =>
    if source.certifies || Match.automaticWith hit.aligned.work context hit.aligned.retrieved then
      some {hit with aligned := {hit.aligned with retrieved := hit.aligned.retrieved || !source.certifies}}
    else none

def apply (source : NativeSource.Assessment) (hits : List ResolvedMatch) : List ResolvedMatch :=
  hits.filterMap (applyMatch source)

/-- Erasing the full owner does not erase any input to the delivery gate. -/
def fromMatch (hit : Match) : ResolvedMatch :=
  ⟨⟨hit.work, hit.retrieved⟩, .complete hit.context⟩

theorem rejected_empty (source : NativeSource.Assessment) (hits : List ResolvedMatch)
    (rejected : source.accepts = false) : apply source hits = [] := by
  simp [apply, applyMatch, rejected]

theorem unresolved_preserved (source : NativeSource.Assessment) (hit : ResolvedMatch)
    (accepted : source.accepts = true) (unresolved : hit.context = .overBudget) :
    applyMatch source hit = some hit := by simp [applyMatch, accepted, unresolved]

theorem applyMatch_exact (policy : SourcePolicy) (hit : Match) :
    applyMatch ⟨policy.accepts hit.edge, policy.certifies hit.edge⟩ (fromMatch hit) =
      ((policy.apply [hit]).head?).map fromMatch := by
  cases accepts : policy.accepts hit.edge <;> cases certifies : policy.certifies hit.edge <;>
    simp [applyMatch, fromMatch, SourcePolicy.apply, Match.automatic, accepts, certifies]

/-- Full source-policy refinement, including filtering, advisory marking,
order and multiplicity. All hits here belong to the admitted owner whose
metadata supplied the assessment. -/
theorem apply_exact (policy : SourcePolicy) (source : NativeSource.Assessment)
    (hits : List Match)
    (accepts : ∀ hit ∈ hits, policy.accepts hit.edge = source.accepts)
    (certifies : ∀ hit ∈ hits, policy.certifies hit.edge = source.certifies) :
    apply source (hits.map fromMatch) = (policy.apply hits).map fromMatch := by
  induction hits with
  | nil => rfl
  | cons hit rest ih =>
    have one := applyMatch_exact policy hit
    rw [accepts hit (by simp), certifies hit (by simp)] at one
    have tail := ih (fun hit member => accepts hit (by simp [member]))
      (fun hit member => certifies hit (by simp [member]))
    simp only [apply, List.map_cons, List.filterMap_cons] at *
    rw [one, tail]
    by_cases allowed : (policy.accepts hit.edge && (policy.certifies hit.edge || hit.automatic)) = true <;>
      simp only [SourcePolicy.apply, List.filterMap_cons, List.filterMap_nil,
        allowed, Bool.false_eq_true, ↓reduceIte, List.head?_cons, List.head?_nil, Option.map_some,
        Option.map_none, List.map_cons]

theorem uncertified_is_advisory (source : NativeSource.Assessment) (hit kept : ResolvedMatch)
    (retained : applyMatch source hit = some kept)
    (resolved : ∃ context, hit.context = .complete context)
    (stale : source.certifies = false) : kept.aligned.retrieved = true := by
  obtain ⟨context, resolved⟩ := resolved
  simp only [applyMatch, resolved, stale] at retained
  split at retained
  · contradiction
  · split at retained
    · cases Option.some.inj retained
      simp
    · contradiction

end Eggshell.DB.IndexedSource

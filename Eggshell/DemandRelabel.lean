module

public import Eggshell.DemandSimulation

@[expose] public section
namespace Eggshell.DemandSolver

/-- Interpret one outcome at the builder boundary. Accumulator and solution
types are unchanged; sources may keep their opaque owner representation. -/
def Builder.relabel [Monad m] (interpret : α → β)
    (builder : Builder m w β d s a c) : Builder m w α d s a c where
  emptyOutcomes := builder.emptyOutcomes
  pushOutcome state edge := builder.pushOutcome state (interpret edge)
  emptyChildren := builder.emptyChildren
  pushChild := builder.pushChild
  residual := builder.residual
  observed := builder.observed
  decomposed := builder.decomposed
  better := builder.better

namespace Relabel

theorem collect (interpret : α → β) (builder : Builder Id w β d s a c)
    (classify : β → Applicability) (items : List α) :
    DemandSolver.collect (builder.relabel interpret) (classify ∘ interpret) (.ofList items) =
      DemandSolver.collect builder classify (.ofList (items.map interpret)) := by
  simp only [DemandSolver.collect, Stream.ofList_foldAll]
  change items.foldlM (collectStep (builder.relabel interpret) (classify ∘ interpret))
      ⟨builder.emptyOutcomes, builder.emptyOutcomes, false⟩ =
    (items.map interpret).foldlM (collectStep builder classify)
      ⟨builder.emptyOutcomes, builder.emptyOutcomes, false⟩
  rw [List.foldlM_map]
  rfl

theorem children (interpret : α → β) (builder : Builder Id w β d s a c)
    (visit : w → Option s) (items : List w) :
    collectChildren (builder.relabel interpret) visit (.ofList items) =
      collectChildren builder visit (.ofList items) := rfl

theorem alternative (interpret : α → β) (builder : Builder Id w β d s a c)
    (outcomes : w → List α) (decompositions : w → List d) (children : d → List w)
    (classify : w → β → Applicability) (visit : w → Option s)
    (work : w) (observed : Collected a) (best : Option s) (edge : d) :
    DemandSolver.alternative
        (listProvider outcomes decompositions children (fun work => classify work ∘ interpret))
        (builder.relabel interpret) visit work observed best edge =
      DemandSolver.alternative
        (listProvider (fun work => (outcomes work).map interpret) decompositions children classify)
        builder visit work observed best edge := rfl

/-- The executed streaming solver is invariant under owner relabelling for
every fuel, cycle state and classification. No final-result equality premise. -/
theorem solve [BEq w] (interpret : α → β) (builder : Builder Id w β d s a c)
    (outcomes : w → List α) (decompositions : w → List d) (children : d → List w)
    (classify : w → β → Applicability) (fuel : Nat) (active : List w) (work : w) :
    DemandSolver.solve
        (listProvider outcomes decompositions children (fun work => classify work ∘ interpret))
        (builder.relabel interpret) fuel active work =
      DemandSolver.solve
        (listProvider (fun work => (outcomes work).map interpret) decompositions children classify)
        builder fuel active work := by
  induction fuel generalizing active work with
  | zero => rfl
  | succ fuel ih =>
    simp only [DemandSolver.solve]
    by_cases cycle : active.contains work = true
    · simp only [cycle, ↓reduceIte]
    · simp only [cycle, Bool.false_eq_true, ↓reduceIte]
      have visit : DemandSolver.solve
          (listProvider outcomes decompositions children (fun work => classify work ∘ interpret))
          (builder.relabel interpret) fuel (work :: active) =
        DemandSolver.solve
          (listProvider (fun work => (outcomes work).map interpret) decompositions children classify)
          builder fuel (work :: active) := funext (ih (work :: active))
      rw [visit]
      simp only [listProvider]
      rw [collect interpret builder (classify work) (outcomes work)]
      rfl

end Relabel
end Eggshell.DemandSolver

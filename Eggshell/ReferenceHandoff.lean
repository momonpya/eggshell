module

public import Eggshell.Handoff
public import Eggshell.ReferenceDiscovery

@[expose] public section
namespace Eggshell.Plugin.ReferenceHandoff
open Matcher

structure Chosen (owner : Type) where
  applicability : Applicability
  matched : Match owner

def Chosen.resident (interpret : α → OutcomeEdge) (chosen : Chosen α) : Selected :=
  {applicability := chosen.applicability, matched := chosen.matched.mapOwner interpret}

private theorem filterMapM_id (f : α → Id (Option β)) (items : List α) :
    (items.filterMapM f).run = items.filterMap (fun item => (f item).run) := by
  induction items with
  | nil => rfl
  | cons head tail ih =>
      simp only [List.filterMapM_cons, List.filterMap_cons]
      cases f head with
      | none => exact ih
      | some value => exact congrArg (List.cons value) ih

private theorem anyM_id (f : α → Id Bool) (items : List α) :
    items.anyM f = items.any f := by
  exact List.anyM_pure

/-- Selection membership is decided before any owner is restored. Complete
evidence has the same priority as the resident presentation; visible tool
results and nonautomatic matches cannot enter the transport selection. -/
def chooseM [Monad m] (same : β → β → m Bool) (project : Match α → m β)
    (selection : Selection β AllEdge) (hits : List (Match α)) : m (List (Chosen α)) :=
  hits.filterMapM fun matched => do
    if !matched.automatic || matched.context.any (·.alreadyVisible) then return none
    let owner ← project matched
    if ← selection.completedEdges.anyM (fun selected => same owner selected) then
      return some ⟨.completed, matched⟩
    if ← selection.advisoryEdges.anyM (fun selected => same owner selected) then
      return some ⟨.advisory, matched⟩
    pure none

theorem project_reference (interpret : α → OutcomeEdge) (matched : Match α) :
    (matched.projectWithM (m := Id) (fun owner => (interpret owner).work)
      (fun owner value => pure (value == (interpret owner).outcome))).resolve interpret =
      (matched.mapOwner interpret).projectedEdge := by
  simp only [Match.projectedEdge, Match.projectWithM_mapOwner, Functor.map]
  exact (Match.ProjectedOwner.resolve_map interpret id _).symm

/-- Pure interpretation gives the existing handoff's full ordered match
list. The premises specify individual source/projection operations, never
equality of already-computed selections or handoffs. -/
theorem chooseM_reference (interpret : α → OutcomeEdge) (resolve : β → OutcomeEdge)
    (project : Match α → Id β)
    (projection : ∀ matched, resolve (project matched) = (matched.mapOwner interpret).projectedEdge)
    (selection : Selection β AllEdge) (discovery : Discovery)
    (hits : List (Match α)) (sameHits : discovery.hits = hits.map (Match.mapOwner interpret)) :
    ((chooseM (m := Id) (fun a b => pure ((resolve a).relation == (resolve b).relation))
      project selection hits).run).map (Chosen.resident interpret) =
      selectedMatches discovery (Extraction.fromSelection discovery.current (selection.mapEdges resolve id)) := by
  have completed : (Extraction.fromSelection discovery.current (selection.mapEdges resolve id)).selection.completedEdges =
      selection.completedEdges.map resolve := by
    simp only [Extraction.fromSelection, Selection.completedEdges, Selection.completedUses,
      Selection.usesFor, Extraction.finalize_outcomeUses]
    exact Selection.mapEdges_completedEdges resolve id selection
  have advisory : (Extraction.fromSelection discovery.current (selection.mapEdges resolve id)).selection.advisoryEdges =
      selection.advisoryEdges.map resolve := by
    simp only [Extraction.fromSelection, Selection.advisoryEdges, Selection.advisoryUses,
      Selection.usesFor, Extraction.finalize_outcomeUses]
    exact Selection.mapEdges_advisoryEdges resolve id selection
  simp only [chooseM, selectedMatches, completed, advisory, sameHits, List.map_map,
    List.filterMap_map, List.map_filterMap, filterMapM_id]
  congr 1
  funext matched
  have automatic : (matched.mapOwner interpret).automatic = matched.automatic := rfl
  have context : (matched.mapOwner interpret).context = matched.context := rfl
  simp only [Id.run, bind, pure, projection, automatic, context,
    List.contains_eq_any_beq, List.any_map, Function.comp_def]
  simp only [anyM_id]
  by_cases available : matched.automatic = true
  · by_cases visible : matched.context.any (·.alreadyVisible) = true
    · simp [available, visible]
    · simp only [available, visible, Bool.not_true, Bool.false_or, Bool.false_eq_true,
        ↓reduceIte]
      split
      · rfl
      · split <;> rfl
  · simp [available]

theorem choose_projected_reference (interpret : α → OutcomeEdge)
    (original : ∀ owner, ProjectionGraph.Original (interpret owner))
    (selection : Selection (Match.ProjectedOwner α) AllEdge) (discovery : Discovery)
    (hits : List (Match α)) (sameHits : discovery.hits = hits.map (Match.mapOwner interpret)) :
    ((chooseM (m := Id)
      (ProjectionGraph.sameM (fun a b => pure ((interpret a).relation == (interpret b).relation))
        (fun owner value => pure (value == (interpret owner).outcome)))
      (fun matched => matched.projectWithM (fun owner => (interpret owner).work)
        (fun owner value => pure (value == (interpret owner).outcome))) selection hits).run).map
        (Chosen.resident interpret) =
      selectedMatches discovery (Extraction.fromSelection discovery.current
        (selection.mapEdges (Match.ProjectedOwner.resolve interpret) id)) := by
  have same : ProjectionGraph.sameM (m := Id)
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      (fun owner value => pure (value == (interpret owner).outcome)) =
      fun a b => pure ((a.resolve interpret).relation == (b.resolve interpret).relation) := by
    funext a b
    exact ProjectionGraph.sameM_reference interpret original a b
  rw [same]
  exact chooseM_reference interpret (Match.ProjectedOwner.resolve interpret) _
    (project_reference interpret) selection discovery hits sameHits

end Eggshell.Plugin.ReferenceHandoff

module

public import Eggshell.Handoff
public import Eggshell.DemandRefinement

@[expose] public section
namespace Eggshell.Matcher

def emptyDiscovery (outcomes : List OutcomeEdge) (currentText : String)
    (sourcePolicy : SourcePolicy) : Discovery := {
  view := ⟨{outcomes}, Quotient.literal, []⟩
  hits := []
  current := .text currentText
  passes := 0
  sourcePolicy
  sources := by simp [SourcePolicy.Valid] }

theorem initial_demands (outcomes : List OutcomeEdge) (currentText : String) :
    ((RunView.mk {outcomes} Quotient.literal []).extractWith (.admitted [])
      (.text currentText)).discovery.filter (fun task =>
        !HandoffRemainder.isValue task && freshDemand (.text currentText) [] task) =
      initialTasks currentText := by
  simp only [RunView.extractWith, Extract.runCertified_reference, Extract.run_without_admissions]
  simp [Extraction.fromSelection, Extraction.finalize, Selection.openWork,
    freshDemand, initialTasks]
  rfl

theorem checked_nil (policy : SourcePolicy α) : (policy.check []).hits = [] := rfl

theorem checked_empty_eq {policy : SourcePolicy α} (checked : policy.Checked)
    (empty : checked.hits = []) : checked = policy.check [] := by
  cases checked with
  | mk hits valid =>
    dsimp only at empty
    subst hits
    rfl

theorem merge_checked_nil [Monad m] [LawfulMonad m] (policy : SourcePolicy α)
    (sameOwner : α → α → m Bool) (before : policy.Checked) :
    before.mergeWithM sameOwner (policy.check []) = pure before := by
  simp [SourcePolicy.Checked.mergeWithM, SourcePolicy.check, SourcePolicy.apply]

theorem project_nil [Monad m] (interpret : α → OutcomeEdge) (ownerWork : α → Value)
    (sameOutcome : α → Value → m Bool) :
    projectedMatchesWithM interpret ownerWork sameOutcome [] = pure [] := rfl

theorem view_without_unions (graph : WorkGraph) (roots : List Value) :
    RunView.make? graph roots [] [] = some ⟨graph, Quotient.literal, []⟩ := rfl

theorem continuation_nil (graph : WorkGraph) (equality : Equality)
    (current : Value) (currentText : String) :
    rootContinuation? graph equality current currentText ([] : List (Match α)) = none := by
  simp [rootContinuation?, continuation?, hashDistinct]

theorem initial_no_checked_matches [Monad m] [LawfulMonad m]
    (interpret : α → OutcomeEdge) (sameOwner : α → α → m Bool) (inquiry : Value)
    (storedValues : List Value) (outcomes : List OutcomeEdge) (currentText : String)
    (localUnion : Bool) (policy : SourcePolicy)
    (findMatches : RunView → List Value → m (List (Match α)))
    (sameOutcome : α → Value → m Bool)
    (gate : {gate : SourcePolicy α // gate = policy.pullback interpret})
    (firstHits : List (Match α))
    (found : findMatches ⟨{outcomes}, Quotient.literal, []⟩ (initialTasks currentText) = pure firstHits)
    (empty : (gate.val.checkPass localUnion firstHits).hits = []) :
    discoverOwnersWithM interpret sameOwner inquiry storedValues [] {outcomes} currentText
      localUnion policy findMatches sameOutcome gate =
      pure (some (emptyDiscovery outcomes currentText policy)) := by
  simp only [discoverOwnersWithM, DeferredIteration.start, discoveryStepWithM, discoveryStepResultWithM,
    discoveryStepCoreM,
    assembleProjectionsM, List.filter_nil]
  simp only [checked_nil, project_nil, pure_bind,
    graphFromProjections, List.foldl_nil, List.nil_append, view_without_unions,
    List.map_nil, RunView.demandWith_reference, initial_demands, found]
  rw [checked_empty_eq _ empty]
  cases localUnion <;>
    simp [merge_checked_nil, checked_nil, newLocalUnions, extendLocalUnions,
      continuation_nil, addContinuations, project_nil, emptyDiscovery]

theorem initial_no_matches [Monad m] [LawfulMonad m]
    (interpret : α → OutcomeEdge) (sameOwner : α → α → m Bool) (inquiry : Value)
    (storedValues : List Value) (outcomes : List OutcomeEdge) (currentText : String)
    (localUnion : Bool) (policy : SourcePolicy)
    (findMatches : RunView → List Value → m (List (Match α)))
    (sameOutcome : α → Value → m Bool)
    (gate : {gate : SourcePolicy α // gate = policy.pullback interpret})
    (empty : findMatches ⟨{outcomes}, Quotient.literal, []⟩ (initialTasks currentText) = pure []) :
    discoverOwnersWithM interpret sameOwner inquiry storedValues [] {outcomes} currentText
      localUnion policy findMatches sameOutcome gate =
      pure (some (emptyDiscovery outcomes currentText policy)) :=
  initial_no_checked_matches interpret sameOwner inquiry storedValues outcomes currentText
    localUnion policy findMatches sameOutcome gate [] empty (by cases localUnion <;> rfl)

/-- Positive matches can finish too: when the checked first pass creates no
Union and no bridge to another Work subtree, neither the remaining fuel nor
another matcher pass is needed. Premises concern the individual admission,
merge and relation decisions, not equality of completed discoveries. -/
theorem initial_stable_independent [Monad m] [LawfulMonad m]
    (interpret : α → OutcomeEdge) (sameOwner : α → α → m Bool) (inquiry : Value)
    (storedValues : List Value) (outcomes : List OutcomeEdge) (currentText : String)
    (localUnion : Bool) (policy : SourcePolicy)
    (findMatches : RunView → List Value → m (List (Match α)))
    (sameOutcome : α → Value → m Bool)
    (gate : {gate : SourcePolicy α // gate = policy.pullback interpret})
    (firstHits : List (Match α)) (accumulated : gate.val.Checked)
    (found : findMatches ⟨{outcomes}, Quotient.literal, []⟩ (initialTasks currentText) = pure firstHits)
    (merged : (gate.val.check []).mergeWithM sameOwner (gate.val.checkPass localUnion firstHits) =
      pure accumulated)
    (noUnions : (if localUnion then newLocalUnions ⟨{outcomes}, Quotient.literal, []⟩ inquiry
      (gate.val.checkPass localUnion firstHits).hits else []) = [])
    (noBridges : ((rootContinuation? {outcomes} Quotient.literal.toEquality
      (.text currentText) currentText accumulated.hits).toList.filter
        (fun edge => edge.children.length > 1)) = [])
    (first second : DiscoveryState gate.val → m (Option Discovery)) :
    discoveryStepWithM interpret sameOwner inquiry storedValues [] {outcomes} currentText
      localUnion policy findMatches sameOutcome gate first {accumulated := gate.val.check []} =
    discoveryStepWithM interpret sameOwner inquiry storedValues [] {outcomes} currentText
      localUnion policy findMatches sameOutcome gate second {accumulated := gate.val.check []} := by
  simp only [discoveryStepWithM, discoveryStepResultWithM, discoveryStepCoreM,
    assembleProjectionsM, checked_nil, project_nil, pure_bind,
    graphFromProjections, List.foldl_nil, List.nil_append, view_without_unions,
    List.map_nil, RunView.demandWith_reference, initial_demands, found, merged, noUnions, noBridges]
  simp [addContinuations]

/-- In that actual stable production step, an arbitrary fuel provider has no
effects. In particular, a failing provider cannot prevent positive handoff. -/
theorem initial_stable_without_bound [Monad m] [LawfulMonad m]
    (interpret : α → OutcomeEdge) (sameOwner : α → α → m Bool) (inquiry : Value)
    (storedValues : List Value) (outcomes : List OutcomeEdge) (currentText : String)
    (localUnion : Bool) (policy : SourcePolicy)
    (findMatches : RunView → List Value → m (List (Match α)))
    (sameOutcome : α → Value → m Bool)
    (gate : {gate : SourcePolicy α // gate = policy.pullback interpret})
    (firstHits : List (Match α)) (accumulated : gate.val.Checked)
    (found : findMatches ⟨{outcomes}, Quotient.literal, []⟩ (initialTasks currentText) = pure firstHits)
    (merged : (gate.val.check []).mergeWithM sameOwner (gate.val.checkPass localUnion firstHits) =
      pure accumulated)
    (noUnions : (if localUnion then newLocalUnions ⟨{outcomes}, Quotient.literal, []⟩ inquiry
      (gate.val.checkPass localUnion firstHits).hits else []) = [])
    (noBridges : ((rootContinuation? {outcomes} Quotient.literal.toEquality
      (.text currentText) currentText accumulated.hits).toList.filter
        (fun edge => edge.children.length > 1)) = [])
    (remaining : Unit → m Nat) :
    DeferredIteration.start none
      (discoveryStepWithM interpret sameOwner inquiry storedValues [] {outcomes} currentText
        localUnion policy findMatches sameOutcome gate) remaining
      {accumulated := gate.val.check []} =
    discoverOwnersWithM interpret sameOwner inquiry storedValues [] {outcomes} currentText
      localUnion policy findMatches sameOutcome gate := by
  unfold discoverOwnersWithM DeferredIteration.start
  exact initial_stable_independent interpret sameOwner inquiry storedValues outcomes currentText
    localUnion policy findMatches sameOutcome gate firstHits accumulated found merged noUnions noBridges _ _

end Eggshell.Matcher

namespace Eggshell.Plugin

/-- With no admitted matches, transport, checkpoint and validity notices are
all empty. The renderer does not need to reconstruct the graph to decide this. -/
theorem prepare_no_matches (staged : List Value) (budget : Nat) (current : String)
    (delivered : List String) (enforce stagedVisible : Bool)
    (discovery : Matcher.Discovery) (validity : List DeliveryValidity.Notice)
    (empty : discovery.hits = []) :
    prepareAutomatic staged budget current delivered enforce stagedVisible discovery validity = none := by
  simp [prepareAutomatic, prepareAutomaticFrom, prepareSelected, HandoffPresentation.resident,
    selectedMatches, boundaryMatches, supportFirst, empty,
    fitWholeSlices]

theorem render_no_matches [Monad m] (fit : Nat → List (String × List Selected) → m (List TransportSlice))
    (staged : List Value) (budget : Nat) (current : String) (delivered : List String)
    (enforce stagedVisible : Bool) (discovery : Matcher.Discovery)
    (validity : List DeliveryValidity.Notice) (empty : discovery.hits = []) :
    renderAutomaticWithM fit staged budget current delivered enforce stagedVisible discovery validity =
      pure none := by
  simp only [renderAutomaticWithM, prepare_no_matches _ _ _ _ _ _ _ _ empty, renderPrepared_none]

end Eggshell.Plugin

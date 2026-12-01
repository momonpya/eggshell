module

public import Eggshell.Extract

@[expose] public section
namespace Eggshell.Extract
open DemandSolver

theorem native_outcomes (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy) (work : Value) :
    (nativeProvider graph equality policy).outcomes work = .ofList (graph.outcomesFor equality work) := rfl

theorem native_decompositions (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy) (work : Value) :
    (nativeProvider graph equality policy).decompositions work = .ofList (graph.decompositionsFor equality work) := rfl

theorem native_children (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy) (edge : AllEdge) :
    (nativeProvider graph equality policy).children edge = .ofList (graph.childrenFor equality edge) := rfl

theorem native_classify (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy) (work : Value) :
    (nativeProvider graph equality policy).classify work = policy.classify work := rfl

theorem collectStep_native (classify : OutcomeEdge → Applicability)
    (state : Collected (List OutcomeEdge)) (edge : OutcomeEdge) :
    (collectStep nativeBuilder classify state edge).run =
      match classify edge with
      | .completed => ⟨edge :: state.completed, state.advisory, true⟩
      | .advisory => ⟨state.completed, edge :: state.advisory, state.hasCompleted⟩
      | .irrelevant => state := by
  simp only [collectStep]
  cases classify edge <;> rfl

theorem collect_native_fold (classify : OutcomeEdge → Applicability) (edges : List OutcomeEdge)
    (initial : Collected (List OutcomeEdge)) :
    edges.foldl (fun state edge => (collectStep nativeBuilder classify state edge).run) initial =
      ⟨(edges.filter (fun edge => classify edge == .completed)).reverse ++ initial.completed,
       (edges.filter (fun edge => classify edge == .advisory)).reverse ++ initial.advisory,
       initial.hasCompleted || edges.any (fun edge => classify edge == .completed)⟩ := by
  induction edges generalizing initial with
  | nil => simp
  | cons edge rest ih =>
    rw [List.foldl_cons, ih]
    rw [collectStep_native]
    cases classified : classify edge <;>
      simp [classified, List.reverse_cons, List.append_assoc] <;> rfl

theorem collect_native (classify : OutcomeEdge → Applicability) (edges : List OutcomeEdge) :
    (collect nativeBuilder classify (.ofList edges)).run =
      ⟨(edges.filter (fun edge => classify edge == .completed)).reverse,
       (edges.filter (fun edge => classify edge == .advisory)).reverse,
       edges.any (fun edge => classify edge == .completed)⟩ := by
  change ((Stream.ofList (m := Id) edges).foldAll ⟨[], [], false⟩ (collectStep nativeBuilder classify)).run = _
  rw [Stream.ofList_foldAll]
  change Id.run (edges.foldlM (collectStep nativeBuilder classify) ⟨[], [], false⟩) = _
  rw [List.idRun_foldlM]
  simpa using collect_native_fold classify edges ⟨[], [], false⟩

theorem children_native_fold (visit : Value → Option Solution) (items : List Value)
    (initial : List Solution) :
    ((Stream.ofList (m := Id) items).fold (some initial) (childrenStep nativeBuilder visit)).run =
      (items.mapM visit).map (fun children => children.reverse ++ initial) := by
  induction items generalizing initial with
  | nil => rfl
  | cons child rest ih =>
    simp only [Stream.ofList, List.forIn_cons]
    cases visited : visit child with
    | none =>
      simp [childrenStep, visited]
      rfl
    | some result =>
      simp only [childrenStep, visited]
      dsimp [nativeBuilder, measuredBuilder]
      change ((Stream.ofList (m := Id) rest).fold (some (result :: initial))
        (childrenStep nativeBuilder visit)).run = _
      rw [ih]
      cases tailVisited : rest.mapM visit <;>
        simp [visited, tailVisited, List.reverse_cons, List.append_assoc]

theorem children_native (visit : Value → Option Solution) (items : List Value) :
    (collectChildren nativeBuilder visit (.ofList items)).run = (items.mapM visit).map List.reverse := by
  change ((Stream.ofList (m := Id) items).fold (some []) (childrenStep nativeBuilder visit)).run = _
  simpa only [List.append_nil] using children_native_fold visit items []

theorem alternative_native (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (visit : Value → Option Solution) (work : Value) (observed : Collected (List OutcomeEdge))
    (best : Option Solution) (edge : AllEdge) :
    (alternative (nativeProvider graph equality policy) nativeBuilder visit work observed best edge).run =
      mergeChoice best ((graph.childrenFor equality edge).mapM visit |>.map
        (Solution.combine work edge observed.completed.reverse observed.advisory.reverse)) := by
  simp only [alternative, Id.run_bind]
  rw [native_children]
  rw [children_native]
  cases found : (graph.childrenFor equality edge).mapM visit <;>
    cases best <;> simp [mergeChoice, addChoice, nativeBuilder, measuredBuilder, List.reverse_reverse] <;> rfl

theorem chooseBest_filterMap_fold (items : List α) (candidate : α → Option Solution)
    (initial : Option Solution) :
    items.foldl (fun best item => mergeChoice best (candidate item)) initial =
      mergeChoice initial (chooseBest (items.filterMap candidate)) := by
  induction items generalizing initial with
  | nil => cases initial <;> rfl
  | cons head tail ih =>
    rw [List.foldl_cons, ih, List.filterMap_cons]
    cases found : candidate head with
    | none => cases initial <;> simp [mergeChoice]
    | some result => simp only [chooseBest_cons, mergeChoice_assoc]

theorem alternatives_native (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (visit : Value → Option Solution) (work : Value) (observed : Collected (List OutcomeEdge))
    (edges : List AllEdge) :
    ((Stream.ofList (m := Id) edges).foldAll none
      (alternative (nativeProvider graph equality policy) nativeBuilder visit work observed)).run =
      chooseBest (edges.filterMap fun edge =>
        (graph.childrenFor equality edge).mapM visit |>.map
          (Solution.combine work edge observed.completed.reverse observed.advisory.reverse)) := by
  rw [Stream.ofList_foldAll, List.idRun_foldlM]
  simp only [alternative_native]
  rw [chooseBest_filterMap_fold]
  rfl

theorem demand_reference (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (fuel : Nat) (active : List Value) (work : Value) :
    (DemandSolver.solve (nativeProvider graph equality policy) nativeBuilder fuel active work).run =
      referenceSolve graph equality policy fuel active work := by
  induction fuel generalizing active work with
  | zero => rfl
  | succ fuel ih =>
    simp only [DemandSolver.solve, referenceSolve]
    by_cases cycle : active.contains work
    · simp only [cycle, ↓reduceIte, Id.run_pure]
    · simp only [cycle, Bool.false_eq_true, ↓reduceIte, Id.run_bind]
      have visits : DemandSolver.solve (nativeProvider graph equality policy) nativeBuilder fuel (work :: active) =
          referenceSolve graph equality policy fuel (work :: active) := by
        funext child
        simpa only [Id.run] using ih (work :: active) child
      rw [visits]
      simp only [native_outcomes, native_classify, native_decompositions,
        collect_native, alternatives_native, List.reverse_reverse]
      split
      · rename_i selected found
        simp only [found, Id.run_pure]
      · rename_i absent
        simp only [absent]
        have empty : ∀ (items : List OutcomeEdge) (p : OutcomeEdge → Bool),
            (items.filter p).isEmpty = !items.any p := by
          intro items p
          induction items with
          | nil => rfl
          | cons head tail ih => cases hit : p head <;> simp [hit, ih]
        rw [empty]
        cases present : (graph.outcomesFor equality work).any
            (fun edge => policy.classify work edge == .completed) <;>
          simp [nativeBuilder, measuredBuilder, List.reverse_reverse] <;> rfl

/-- The runtime extractor returns exactly the old full-list result for every
graph, policy, fuel, active path and requested Work. No output-equivalence
assumption or candidate-completeness premise is required. -/
theorem solve_reference (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (fuel : Nat) (active : List Value) (work : Value) :
    solve graph equality policy fuel active work = referenceSolve graph equality policy fuel active work := by
  simpa only [solve, Id.run] using demand_reference graph equality policy fuel active work

/-- Before discovery has admitted any match, Outcome rows cannot discharge
work. This holds for arbitrary saved bodies and does not inspect their cost. -/
theorem solve_without_admissions (outcomes : List OutcomeEdge) (equality : Equality)
    (fuel : Nat) (work : Value) :
    solve {outcomes} equality (.admitted []) fuel [] work =
      some (Solution.residual work) := by
  rw [solve_reference]
  cases fuel with
  | zero => rfl
  | succ fuel =>
    simp [referenceSolve, WorkGraph.outcomesFor, WorkGraph.decompositionsFor,
      OutcomePolicy.admitted, chooseBest,
      show (Applicability.irrelevant == Applicability.advisory) = false from rfl]
    rw [List.filter_eq_nil_iff.mpr (by simp)]

theorem run_without_admissions (outcomes : List OutcomeEdge) (equality : Equality)
    (work : Value) :
    runWithPolicy {outcomes} equality (.admitted []) work =
      Extraction.fromSelection work (.residual work []) := by
  simp only [runWithPolicy, solve_without_admissions]
  split <;> rfl

end Eggshell.Extract

module

public import Eggshell.ProjectionGraph
public import Eggshell.DemandRelabel
public import Eggshell.DemandFrontier
public import Eggshell.SelectionPlan

@[expose] public section
namespace Eggshell.Matcher.ProjectedSelection
open DemandSolver

/-- The earliest matching admission owns the decision, including an advisory
downgrade. Comparison errors/pending IO propagate before another row is tried. -/
def classifyM [Monad m] (same : α → α → m Bool)
    (rows : List (ProjectedMatch α)) (work : Value) (owner : α) : m Applicability :=
  match rows with
  | [] => pure .irrelevant
  | row :: rest => do
    if row.demand == work then
      if ← same row.edge owner then return row.judgment.delivery
    classifyM same rest work owner

theorem classifyM_reference (interpret : α → OutcomeEdge)
    (rows : List (ProjectedMatch α)) (work : Value) (owner : α) :
    (classifyM (m := Id) (fun a b => pure ((interpret a).relation == (interpret b).relation))
      rows work owner).run =
    (OutcomePolicy.admitted ((rows.map (ProjectedMatch.mapOwner interpret)).map
      ProjectedMatch.admission)).classify work (interpret owner) := by
  induction rows with
  | nil => rfl
  | cons row rest ih =>
    simp only [classifyM, List.map_cons, OutcomePolicy.admitted, List.find?_cons]
    cases demand : row.demand == work <;>
      cases relation : (interpret row.edge).relation == (interpret owner).relation <;>
      simp [ProjectedMatch.mapOwner, ProjectedMatch.admission, demand, relation,
        OutcomePolicy.admitted] at ih ⊢
    all_goals exact ih

/-- Demand and projected-relation hashes route policy lookups. Exact demand
and owner comparison remain authoritative inside every collision bucket. -/
def classificationHash (work : Value) (owner : UInt64) : UInt64 :=
  ValueHash.arrayHash [ValueHash.tag "classification", ValueHash.value work, owner]

theorem classificationHash_congr {leftWork rightWork : Value}
    {leftOwner rightOwner : UInt64} (work : leftWork = rightWork)
    (owner : leftOwner = rightOwner) :
    classificationHash leftWork leftOwner = classificationHash rightWork rightOwner := by
  simp [classificationHash, work, owner]

structure ClassificationIndex (α : Type) where
  buckets : Std.HashMap UInt64 (Array (ProjectedMatch α)) := {}

def ClassificationIndex.insertM [Monad m] (ownerKey : α → m UInt64)
    (index : ClassificationIndex α) (row : ProjectedMatch α) :
    m (ClassificationIndex α) := do
  let hash := classificationHash row.demand (← ownerKey row.edge)
  let bucket := index.buckets[hash]?.getD #[]
  pure ⟨index.buckets.insert hash (bucket.push row)⟩

def ClassificationIndex.buildM [Monad m] (ownerKey : α → m UInt64)
    (rows : List (ProjectedMatch α)) : m (ClassificationIndex α) :=
  rows.foldlM (ClassificationIndex.insertM ownerKey) {}

def ClassificationIndex.Valid (ownerKey : α → UInt64)
    (index : ClassificationIndex α) (rows : List (ProjectedMatch α)) : Prop :=
  ∀ hash, (index.buckets[hash]?.getD #[]).toList =
    rows.filter fun row => classificationHash row.demand (ownerKey row.edge) == hash

theorem ClassificationIndex.empty_valid (ownerKey : α → UInt64) :
    ClassificationIndex.Valid ownerKey ({} : ClassificationIndex α) [] := by
  intro hash
  simp

theorem ClassificationIndex.insertM_valid (ownerKey : α → UInt64)
    (index : ClassificationIndex α) (rows : List (ProjectedMatch α))
    (valid : ClassificationIndex.Valid ownerKey index rows)
    (row : ProjectedMatch α) :
    ClassificationIndex.Valid ownerKey
      ((index.insertM (m := Id) (fun owner => pure (ownerKey owner)) row).run)
      (rows ++ [row]) := by
  intro query
  unfold ClassificationIndex.insertM
  simp only [Id.run_bind, Id.run_pure]
  rw [Std.HashMap.getElem?_insert]
  split
  · rename_i equal
    have same : classificationHash row.demand (ownerKey row.edge) = query := by
      simpa only [beq_iff_eq] using equal
    subst query
    simp only [Option.getD_some]
    rw [Array.toList_push,
      valid (classificationHash row.demand (ownerKey row.edge))]
    simp
  · rename_i different
    rw [valid]
    have rejected :
        (classificationHash row.demand (ownerKey row.edge) == query) = false := by
      simpa only [Bool.not_eq_true] using different
    simp [List.filter_append, rejected]

theorem ClassificationIndex.foldM_valid (ownerKey : α → UInt64)
    (index : ClassificationIndex α) (seen rows : List (ProjectedMatch α))
    (valid : ClassificationIndex.Valid ownerKey index seen) :
    ClassificationIndex.Valid ownerKey
      ((rows.foldlM (m := Id)
        (ClassificationIndex.insertM fun owner => pure (ownerKey owner)) index).run)
      (seen ++ rows) := by
  induction rows generalizing index seen with
  | nil => simpa using valid
  | cons row rest ih =>
    simp only [List.foldlM_cons, Id.run_bind]
    simpa [List.append_assoc] using
      ih _ _ (ClassificationIndex.insertM_valid ownerKey index seen valid row)

theorem ClassificationIndex.buildM_valid (ownerKey : α → UInt64)
    (rows : List (ProjectedMatch α)) :
    ClassificationIndex.Valid ownerKey
      ((ClassificationIndex.buildM (m := Id)
        (fun owner => pure (ownerKey owner)) rows).run) rows := by
  unfold ClassificationIndex.buildM
  simpa using ClassificationIndex.foldM_valid ownerKey
    ({} : ClassificationIndex α) [] rows
    (ClassificationIndex.empty_valid ownerKey)

/-- Array iteration stops at the first exact admission just like `classifyM`.
No later collision can override an earlier advisory decision. -/
def classifyBucketM [Monad m] (same : α → α → m Bool)
    (bucket : Array (ProjectedMatch α)) (work : Value) (owner : α) :
    m Applicability := do
  let found ← forIn bucket none fun row _ => do
    if row.demand == work then
      if ← same row.edge owner then return .done (some row.judgment.delivery)
    pure (.yield none)
  pure (found.getD .irrelevant)

def ClassificationIndex.classifyM [Monad m] (ownerKey : α → m UInt64)
    (same : α → α → m Bool) (index : ClassificationIndex α)
    (work : Value) (owner : α) : m Applicability := do
  let hash := classificationHash work (← ownerKey owner)
  classifyBucketM same (index.buckets[hash]?.getD #[]) work owner

theorem classifyBucketM_reference (same : α → α → Bool)
    (bucket : Array (ProjectedMatch α)) (work : Value) (owner : α) :
    (classifyBucketM (m := Id) (fun a b => pure (same a b))
      bucket work owner).run =
    (classifyM (m := Id) (fun a b => pure (same a b))
      bucket.toList work owner).run := by
  have loop (rows : List (ProjectedMatch α)) :
      (do
        let found ← forIn rows none fun row _ => do
          if row.demand == work then
            if same row.edge owner then return .done (some row.judgment.delivery)
          pure (.yield none)
        pure (found.getD .irrelevant) : Id Applicability) =
      classifyM (m := Id) (fun a b => pure (same a b)) rows work owner := by
    induction rows with
    | nil => rfl
    | cons row rest ih =>
      simp only [List.forIn_cons]
      cases demand : row.demand == work with
      | false => simpa only [demand, Bool.false_eq_true, ↓reduceIte,
          classifyM, Id.run_bind, Id.run_pure, pure_bind] using ih
      | true =>
        cases equal : same row.edge owner with
        | false => simpa only [demand, equal, Bool.false_eq_true, ↓reduceIte,
            classifyM, Id.run_bind, Id.run_pure, pure_bind] using ih
        | true => simp [demand, equal, classifyM]
  unfold classifyBucketM
  change (do
    let found ← forIn bucket none fun row _ =>
      if row.demand == work then
        if same row.edge owner then pure (.done (some row.judgment.delivery))
        else pure (.yield none)
      else pure (.yield none)
    pure (found.getD .irrelevant) : Id Applicability) = _
  rw [← Array.forIn_toList]
  exact loop bucket.toList

/-- Removing rows from other hash buckets cannot remove an exact match when
exact matches are known to hash to the query bucket. -/
theorem classifyM_filterHash (ownerKey : α → UInt64) (same : α → α → Bool)
    (rows : List (ProjectedMatch α)) (work : Value) (owner : α)
    (sound : ∀ row ∈ rows,
      row.demand = work → same row.edge owner = true →
        classificationHash row.demand (ownerKey row.edge) =
          classificationHash work (ownerKey owner)) :
    (classifyM (m := Id) (fun a b => pure (same a b))
      (rows.filter fun row => classificationHash row.demand (ownerKey row.edge) ==
        classificationHash work (ownerKey owner)) work owner).run =
    (classifyM (m := Id) (fun a b => pure (same a b)) rows work owner).run := by
  induction rows with
  | nil => rfl
  | cons row rest ih =>
    have tailSound : ∀ candidate ∈ rest,
        candidate.demand = work → same candidate.edge owner = true →
          classificationHash candidate.demand (ownerKey candidate.edge) =
            classificationHash work (ownerKey owner) := by
      intro candidate member
      exact sound candidate (by simp [member])
    have tail := ih tailSound
    cases demand : row.demand == work <;> cases equal : same row.edge owner
    · cases hashed : classificationHash row.demand (ownerKey row.edge) ==
          classificationHash work (ownerKey owner) <;>
        simp [classifyM, demand, hashed, tail]
    · cases hashed : classificationHash row.demand (ownerKey row.edge) ==
          classificationHash work (ownerKey owner) <;>
        simp [classifyM, demand, hashed, tail]
    · cases hashed : classificationHash row.demand (ownerKey row.edge) ==
          classificationHash work (ownerKey owner) <;>
        simp [classifyM, demand, equal, hashed, tail]
    · have hashed := sound row (by simp) (beq_iff_eq.mp demand) equal
      have hashedBool : (classificationHash row.demand (ownerKey row.edge) ==
          classificationHash work (ownerKey owner)) = true := beq_iff_eq.mpr hashed
      simp [classifyM, demand, equal, hashedBool]

theorem ClassificationIndex.classifyM_reference
    (ownerKey : α → UInt64) (same : α → α → Bool)
    (ownerCongruent : ∀ left right, same left right = true →
      ownerKey left = ownerKey right)
    (index : ClassificationIndex α) (rows : List (ProjectedMatch α))
    (valid : ClassificationIndex.Valid ownerKey index rows)
    (work : Value) (owner : α) :
    (index.classifyM (m := Id) (fun item => pure (ownerKey item))
      (fun a b => pure (same a b)) work owner).run =
    (Eggshell.Matcher.ProjectedSelection.classifyM (m := Id)
      (fun a b => pure (same a b)) rows work owner).run := by
  unfold ClassificationIndex.classifyM
  simp only [Id.run_bind, Id.run_pure]
  rw [classifyBucketM_reference, valid]
  apply classifyM_filterHash ownerKey same rows work owner
  intro row _ demand exactOwner
  exact classificationHash_congr demand
    (ownerCongruent row.edge owner exactOwner)

/-- Only Work, scalar sizes and source comparison enter extraction. Neither
the candidate body nor an interpreted resident Outcome occurs in this API. -/
def provider [Monad m] (ownerWork : α → Value) (same : α → α → m Bool)
    (owners : List α) (all : List AllEdge) (rows : List (ProjectedMatch α))
    (equality : Equality) : Provider m Value α AllEdge where
  outcomes work := (Stream.ofList owners).filter fun owner => equality.same (ownerWork owner) work
  decompositions work := (Stream.ofList all).filter fun edge => equality.same edge.parent work
  children edge := .ofList (WorkGraph.distinct equality edge.children)
  classify := classifyM same rows

def indexedProvider [Monad m] (ownerWork : α → Value)
    (ownerKey : α → m UInt64) (same : α → α → m Bool)
    (owners : List α) (all : List AllEdge) (classes : ClassificationIndex α)
    (equality : Equality) : Provider m Value α AllEdge where
  outcomes work := (Stream.ofList owners).filter fun owner => equality.same (ownerWork owner) work
  decompositions work := (Stream.ofList all).filter fun edge => equality.same edge.parent work
  children edge := .ofList (WorkGraph.distinct equality edge.children)
  classify := classes.classifyM ownerKey same

/-- Lazy provider routing has exactly the old list-provider meaning.  The
runtime avoids each filtered allocation; the proof target can therefore stay
the existing certified resident selector. -/
theorem provider_reference (ownerWork : α → Value) (same : α → α → Id Bool)
    (owners : List α) (all : List AllEdge) (rows : List (ProjectedMatch α))
    (equality : Equality) :
    provider ownerWork same owners all rows equality =
      listProvider
        (fun work => owners.filter fun owner => equality.same (ownerWork owner) work)
        (fun work => all.filter fun edge => equality.same edge.parent work)
        (fun edge => WorkGraph.distinct equality edge.children)
        (classifyM same rows) := by
  unfold provider listProvider
  congr 1
  · funext work
    exact Stream.filter_ofList _ _
  · funext work
    exact Stream.filter_ofList _ _

def frontierM [Monad m] (ownerWork : α → Value) (size : α → m Nat)
    (same : α → α → m Bool) (owners : List α) (all : List AllEdge)
    (rows : List (ProjectedMatch α)) (equality : Equality) (root : Value) : m (List Value) := do
  let found ← solve (provider ownerWork same owners all rows equality)
    (Extract.Frontier.builderWithM size (·.structuralSize)) (all.length + owners.length + 1) [] root
  pure (Extract.Frontier.demands root
    (found.getD (Extract.Frontier.residual root {})).pending)

def solutionM [Monad m] (ownerWork : α → Value) (size : α → m Nat)
    (same : α → α → m Bool) (owners : List α) (all : List AllEdge)
    (rows : List (ProjectedMatch α)) (equality : Equality)
    (fuel : Nat) (active : List Value) (root : Value) :
    m (Option (Extract.SelectionPlan.Result α AllEdge)) :=
  solve (provider ownerWork same owners all rows equality)
    (Extract.SelectionPlan.builderM size (·.structuralSize)) fuel active root

def selectM [Monad m] (ownerWork : α → Value) (size : α → m Nat)
    (same : α → α → m Bool) (owners : List α) (all : List AllEdge)
    (rows : List (ProjectedMatch α)) (equality : Equality) (root : Value) :
    m (Selection α AllEdge) := do
  let found ← solutionM ownerWork size same owners all rows equality
    (all.length + owners.length + 1) [] root
  pure (found.getD (Extract.SelectionPlan.residual root {})).selection

def indexedFrontierM [Monad m] (ownerWork : α → Value)
    (ownerKey : α → m UInt64) (size : α → m Nat)
    (same : α → α → m Bool) (owners : List α) (all : List AllEdge)
    (classes : ClassificationIndex α) (equality : Equality) (root : Value) :
    m (List Value) := do
  let found ← solve (indexedProvider ownerWork ownerKey same owners all classes equality)
    (Extract.Frontier.builderWithM size (·.structuralSize))
    (all.length + owners.length + 1) [] root
  pure (Extract.Frontier.demands root
    (found.getD (Extract.Frontier.residual root {})).pending)

def indexedSolutionM [Monad m] (ownerWork : α → Value)
    (ownerKey : α → m UInt64) (size : α → m Nat)
    (same : α → α → m Bool) (owners : List α) (all : List AllEdge)
    (classes : ClassificationIndex α) (equality : Equality)
    (fuel : Nat) (active : List Value) (root : Value) :
    m (Option (Extract.SelectionPlan.Result α AllEdge)) :=
  solve (indexedProvider ownerWork ownerKey same owners all classes equality)
    (Extract.SelectionPlan.builderM size (·.structuralSize)) fuel active root

def indexedSelectM [Monad m] (ownerWork : α → Value)
    (ownerKey : α → m UInt64) (size : α → m Nat)
    (same : α → α → m Bool) (owners : List α) (all : List AllEdge)
    (classes : ClassificationIndex α) (equality : Equality) (root : Value) :
    m (Selection α AllEdge) := do
  let found ← indexedSolutionM ownerWork ownerKey size same owners all classes equality
    (all.length + owners.length + 1) [] root
  pure (found.getD (Extract.SelectionPlan.residual root {})).selection

/-- Exact full selection and cost, for arbitrary fuel/cycle states. Owner
interpretation occurs only in this semantic statement, not in the IO selector. -/
theorem solutionM_reference (interpret : α → OutcomeEdge)
    (ownerWork : α → Value) (workExact : ∀ owner, ownerWork owner = (interpret owner).work)
    (size : α → Nat) (sizeExact : ∀ owner, size owner = (interpret owner).structuralSize)
    (owners : List α) (all : List AllEdge) (rows : List (ProjectedMatch α))
    (equality : Equality) (fuel : Nat) (active : List Value) (root : Value) :
    ((solutionM (m := Id) ownerWork (fun owner => pure (size owner))
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      owners all rows equality fuel active root).run).map (Extract.SelectionPlan.Result.mapOwner interpret) =
    (Extract.solve {outcomes := owners.map interpret, all} equality
      (OutcomePolicy.admitted ((rows.map (ProjectedMatch.mapOwner interpret)).map
        ProjectedMatch.admission)) fuel active root).map Extract.SelectionPlan.project := by
  have works : ownerWork = fun owner => (interpret owner).work := funext workExact
  have sizes : size = fun owner => (interpret owner).structuralSize := funext sizeExact
  let policy := OutcomePolicy.admitted ((rows.map (ProjectedMatch.mapOwner interpret)).map
    ProjectedMatch.admission)
  have classes : classifyM (m := Id)
      (fun a b => pure ((interpret a).relation == (interpret b).relation)) rows =
      fun work => policy.classify work ∘ interpret := by
    funext work owner
    exact classifyM_reference interpret rows work owner
  simp only [solutionM, sizes]
  rw [provider_reference, classes]
  change (solve (listProvider
      (fun work => owners.filter fun owner => equality.same (ownerWork owner) work)
      (fun work => all.filter fun edge => equality.same edge.parent work)
      (fun edge => WorkGraph.distinct equality edge.children)
      (fun work => policy.classify work ∘ interpret))
      (Extract.SelectionPlan.builderM (fun owner => pure (interpret owner).structuralSize)
        (fun edge : AllEdge => edge.structuralSize)) fuel active root).map _ = _
  have mapped := (Extract.SelectionPlan.relabelSimulation interpret (·.structuralSize)
    (fun edge : AllEdge => edge.structuralSize)).solve_map
      (fun work => owners.filter fun owner => equality.same (ownerWork owner) work)
      (fun work => all.filter fun edge => equality.same edge.parent work)
      (fun edge => WorkGraph.distinct equality edge.children)
      (fun work => policy.classify work ∘ interpret) fuel active root
  dsimp only [Extract.SelectionPlan.relabelSimulation] at mapped
  rw [mapped, Relabel.solve]
  rw [← Extract.SelectionPlan.solve_reference]
  simp only [Extract.nativeProvider, WorkGraph.outcomesFor, WorkGraph.decompositionsFor,
    WorkGraph.childrenFor, List.filter_map, works, Function.comp_def]
  rfl

theorem selectM_reference (interpret : α → OutcomeEdge)
    (ownerWork : α → Value) (workExact : ∀ owner, ownerWork owner = (interpret owner).work)
    (size : α → Nat) (sizeExact : ∀ owner, size owner = (interpret owner).structuralSize)
    (owners : List α) (all : List AllEdge) (rows : List (ProjectedMatch α))
    (equality : Equality) (root : Value) :
    ((selectM (m := Id) ownerWork (fun owner => pure (size owner))
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      owners all rows equality root).run).mapEdges interpret id =
    (Extract.selectCertified {outcomes := owners.map interpret, all} equality
      (OutcomePolicy.admitted ((rows.map (ProjectedMatch.mapOwner interpret)).map
        ProjectedMatch.admission)) root).val := by
  have same := congrArg (fun result : Option (Extract.SelectionPlan.Result OutcomeEdge AllEdge) =>
      (result.getD (Extract.SelectionPlan.residual root {})).selection)
    (solutionM_reference interpret ownerWork workExact size sizeExact owners all rows equality
      (all.length + owners.length + 1) [] root)
  have mappedDefault (result : Option (Extract.SelectionPlan.Result α AllEdge)) :
      ((result.map (Extract.SelectionPlan.Result.mapOwner interpret)).getD
        (Extract.SelectionPlan.residual root {})).selection =
      ((result.getD (Extract.SelectionPlan.residual root {})).selection.mapEdges interpret id) := by
    cases result
    · simp [Extract.SelectionPlan.residual, Selection.mapEdges]
    · rfl
  have projectedDefault (result : Option Extract.Solution) :
      ((result.map Extract.SelectionPlan.project).getD
        (Extract.SelectionPlan.residual root {})).selection =
      (result.getD (Extract.Solution.residual root [])).selection := by
    cases result <;> rfl
  rw [mappedDefault, projectedDefault] at same
  simpa only [selectM, Id.run_bind, Id.run_pure, Extract.selectCertified, List.length_map] using same

theorem frontier_builder_relabel (interpret : α → OutcomeEdge) (size : α → Nat)
    (exact : ∀ owner, size owner = (interpret owner).structuralSize) :
    Extract.Frontier.builderWithM (m := Id) (fun owner => pure (size owner)) (fun edge : AllEdge => edge.structuralSize) =
      (Extract.Frontier.builder (m := Id) .native).relabel interpret := by
  have sizes : size = fun owner => (interpret owner).structuralSize := funext exact
  subst size
  rfl

/-- This is the same complete demand frontier as resident extraction, at its
original fuel and with the same source-order/first-admission decisions. -/
theorem frontierM_reference (interpret : α → OutcomeEdge)
    (ownerWork : α → Value) (workExact : ∀ owner, ownerWork owner = (interpret owner).work)
    (size : α → Nat) (sizeExact : ∀ owner, size owner = (interpret owner).structuralSize)
    (owners : List α) (all : List AllEdge) (rows : List (ProjectedMatch α))
    (equality : Equality) (root : Value) :
    (frontierM (m := Id) ownerWork (fun owner => pure (size owner))
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      owners all rows equality root).run =
    Extract.Frontier.run {outcomes := owners.map interpret, all} equality
      (OutcomePolicy.admitted ((rows.map (ProjectedMatch.mapOwner interpret)).map
        ProjectedMatch.admission)) root := by
  have works : ownerWork = fun owner => (interpret owner).work := funext workExact
  let policy := OutcomePolicy.admitted ((rows.map (ProjectedMatch.mapOwner interpret)).map
    ProjectedMatch.admission)
  have classes : classifyM (m := Id)
      (fun a b => pure ((interpret a).relation == (interpret b).relation)) rows =
      fun work => policy.classify work ∘ interpret := by
    funext work owner
    exact classifyM_reference interpret rows work owner
  simp only [frontierM, frontier_builder_relabel interpret size sizeExact]
  rw [provider_reference, classes]
  change Extract.Frontier.demands root
    ((solve (listProvider
      (fun work => owners.filter fun owner => equality.same (ownerWork owner) work)
      (fun work => all.filter fun edge => equality.same edge.parent work)
      (fun edge => WorkGraph.distinct equality edge.children)
      (fun work => policy.classify work ∘ interpret))
      ((Extract.Frontier.builder .native).relabel interpret)
      (all.length + owners.length + 1) [] root).getD (Extract.Frontier.residual root {})).pending = _
  rw [Relabel.solve]
  simp only [Extract.Frontier.run, Extract.Frontier.solve, Extract.nativeProvider,
    WorkGraph.outcomesFor, WorkGraph.decompositionsFor, WorkGraph.childrenFor,
    List.length_map, List.filter_map, works, Function.comp_def]
  rfl

/-- One production frame captures exactly the plans it assembled. Discovery
executes its reference-only frontier before making the next matcher request. -/
def assembleM [Monad m] (interpret : α → OutcomeEdge)
    (ownerWork : α → Value) (ownerSize outcomeSize : α → m Nat)
    (sameOwner : α → α → m Bool) (sameOutcome : α → Value → m Bool)
    (owners : List (Match.ProjectedOwner α)) (all : List AllEdge)
    (rows : List (ProjectedMatch (Match.ProjectedOwner α))) : m (DiscoveryGraph m) := do
  let same := ProjectionGraph.sameM sameOwner sameOutcome
  let retained ← ProjectionGraph.ownersM same owners rows
  let resolve := Match.ProjectedOwner.resolve interpret
  pure {
    graph := {outcomes := retained.map resolve, all}
    projected := rows.map (ProjectedMatch.mapOwner resolve)
    frontier := some fun view root =>
      frontierM (Match.ProjectedOwner.workWith ownerWork)
        (Match.ProjectedOwner.structuralSizeM ownerSize outcomeSize) same
        retained all rows view.quotient.toEquality root
    extract := some fun view root => do
      let selected ← selectM (Match.ProjectedOwner.workWith ownerWork)
        (Match.ProjectedOwner.structuralSizeM ownerSize outcomeSize) same
        retained all rows view.quotient.toEquality root
      pure (Extraction.fromSelection root (selected.mapEdges resolve id)) }

/-- The callback installed in the actual assembled frame refines that same
frame's resident extractor. No graph-result or frontier-equality assumption. -/
theorem assembled_frontier_reference (interpret : α → OutcomeEdge)
    (original : ∀ owner, ProjectionGraph.Original (interpret owner))
    (ownerWork : α → Value) (workExact : ∀ owner, ownerWork owner = (interpret owner).work)
    (ownerSize outcomeSize : α → Nat)
    (ownerExact : ∀ owner, ownerSize owner = (interpret owner).relation.structuralSize)
    (outcomeExact : ∀ owner, outcomeSize owner = (interpret owner).outcome.structuralSize)
    (owners : List (Match.ProjectedOwner α)) (all : List AllEdge)
    (rows : List (ProjectedMatch (Match.ProjectedOwner α))) (view : RunView) (root : Value) :
    let frame := (assembleM (m := Id) interpret ownerWork
      (fun owner => pure (ownerSize owner)) (fun owner => pure (outcomeSize owner))
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      (fun owner value => pure (value == (interpret owner).outcome)) owners all rows).run
    frame.frontier.map (fun demand => (demand view root).run) =
      some (Extract.Frontier.run frame.graph view.quotient.toEquality
        (OutcomePolicy.admitted (frame.projected.map ProjectedMatch.admission)) root) := by
  have same : ProjectionGraph.sameM (m := Id)
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      (fun owner value => pure (value == (interpret owner).outcome)) =
      fun a b => pure (((a.resolve interpret).relation) == (b.resolve interpret).relation) := by
    funext a b
    exact ProjectionGraph.sameM_reference interpret original a b
  dsimp only
  simp only [assembleM, same, Id.run_bind, Id.run_pure, Option.map_some]
  have sizes : Match.ProjectedOwner.structuralSizeM (m := Id)
      (fun owner => pure (ownerSize owner)) (fun owner => pure (outcomeSize owner)) =
      fun owner => pure (owner.structuralSize ownerSize outcomeSize) := by
    funext owner
    exact Match.ProjectedOwner.structuralSizeM_pure ownerSize outcomeSize owner
  rw [sizes]
  apply congrArg some
  exact frontierM_reference (Match.ProjectedOwner.resolve interpret)
    (Match.ProjectedOwner.workWith ownerWork)
    (Match.ProjectedOwner.workWith_exact interpret ownerWork workExact)
    (Match.ProjectedOwner.structuralSize ownerSize outcomeSize)
    (fun owner => (Match.ProjectedOwner.structuralSize_exact interpret ownerSize outcomeSize
      ownerExact outcomeExact owner).trans (owner.resolve interpret).structuralSize_eq.symm)
    _ all rows view.quotient.toEquality root

/-- Final extraction has the same ordered tree, cost-based choices, support
and residual as the certified resident extractor of this exact frame. -/
theorem assembled_selection_reference (interpret : α → OutcomeEdge)
    (original : ∀ owner, ProjectionGraph.Original (interpret owner))
    (ownerWork : α → Value) (workExact : ∀ owner, ownerWork owner = (interpret owner).work)
    (ownerSize outcomeSize : α → Nat)
    (ownerExact : ∀ owner, ownerSize owner = (interpret owner).relation.structuralSize)
    (outcomeExact : ∀ owner, outcomeSize owner = (interpret owner).outcome.structuralSize)
    (owners : List (Match.ProjectedOwner α)) (all : List AllEdge)
    (rows : List (ProjectedMatch (Match.ProjectedOwner α))) (view : RunView) (root : Value) :
    let frame := (assembleM (m := Id) interpret ownerWork
      (fun owner => pure (ownerSize owner)) (fun owner => pure (outcomeSize owner))
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      (fun owner value => pure (value == (interpret owner).outcome)) owners all rows).run
    frame.extract.map (fun extract => (extract view root).run) =
      some (Extract.runCertified frame.graph view.quotient.toEquality
        (OutcomePolicy.admitted (frame.projected.map ProjectedMatch.admission)) root) := by
  have same : ProjectionGraph.sameM (m := Id)
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      (fun owner value => pure (value == (interpret owner).outcome)) =
      fun a b => pure (((a.resolve interpret).relation) == (b.resolve interpret).relation) := by
    funext a b
    exact ProjectionGraph.sameM_reference interpret original a b
  dsimp only
  simp only [assembleM, same, Id.run_bind, Id.run_pure, Option.map_some, Extract.runCertified]
  have sizes : Match.ProjectedOwner.structuralSizeM (m := Id)
      (fun owner => pure (ownerSize owner)) (fun owner => pure (outcomeSize owner)) =
      fun owner => pure (owner.structuralSize ownerSize outcomeSize) := by
    funext owner
    exact Match.ProjectedOwner.structuralSizeM_pure ownerSize outcomeSize owner
  rw [sizes]
  apply congrArg some
  apply congrArg (Extraction.fromSelection root)
  simpa only [Extract.selectCertified, same] using
    (selectM_reference (Match.ProjectedOwner.resolve interpret)
    (Match.ProjectedOwner.workWith ownerWork)
    (Match.ProjectedOwner.workWith_exact interpret ownerWork workExact)
    (Match.ProjectedOwner.structuralSize ownerSize outcomeSize)
    (fun owner => (Match.ProjectedOwner.structuralSize_exact interpret ownerSize outcomeSize
      ownerExact outcomeExact owner).trans (owner.resolve interpret).structuralSize_eq.symm)
    (ProjectionGraph.ownersM (m := Id)
      (fun a b => pure ((a.resolve interpret).relation == (b.resolve interpret).relation))
      owners rows).run all rows view.quotient.toEquality root)

end Eggshell.Matcher.ProjectedSelection

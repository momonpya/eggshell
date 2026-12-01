module

public import Eggshell.SourceBoundary
public import Eggshell.ProjectionMemo
public import Eggshell.ReferenceDistinct

@[expose] public section
namespace Eggshell.Matcher.ProjectionGraph
open Match

/-- Original admitted owners cite occurrences. A derived projection instead
cites an Outcome relation, so these two constructors cannot alias. -/
def Occurrence (value : Value) : Prop := ∃ args, value = .apply .occurrence args

def Original (edge : OutcomeEdge) : Prop :=
  ∀ observation ∈ edge.observations, Occurrence observation

theorem nonoccurrence_metadata (edge : OutcomeEdge) (observation : Value)
    (other : ¬Occurrence observation) :
    Plugin.SourceBoundary.nativeCwd edge observation = none ∧
      Plugin.SourceBoundary.parentCwd edge observation = none := by
  cases observation with
  | atom => exact ⟨rfl, rfl⟩
  | apply operator args =>
    cases operator <;> try exact ⟨rfl, rfl⟩
    exact False.elim (other ⟨args, rfl⟩)

/-- The actual source gate supplies the original/derived separation used by
reference comparison. It applies to native and free-text requests alike. -/
theorem accepted_original (cwd current : String) (native : Bool)
    (verification : Option Freshness.Certificate) (edge : OutcomeEdge)
    (accepted : (Plugin.SourceBoundary.policy cwd current native verification).accepts edge = true) :
    Original edge := by
  intro observation member
  apply Classical.byContradiction
  intro other
  obtain ⟨noNative, noParent⟩ := nonoccurrence_metadata edge observation other
  have source : (Plugin.SourceBoundary.nativeBindings edge).all
      (Plugin.SourceBoundary.same (Plugin.SourceBoundary.binding cwd current)) = false := by
    simp only [Plugin.SourceBoundary.nativeBindings, List.all_map]
    apply List.all_eq_false.mpr
    refine ⟨observation, member, ?_⟩
    simp [noNative, Plugin.SourceBoundary.same]
  have fresh : edge.observations.all (fun item =>
      Freshness.agrees (Plugin.SourceBoundary.recordedFreshness edge item) verification) = false := by
    apply List.all_eq_false.mpr
    exact ⟨observation, member, by
      simp [Plugin.SourceBoundary.recordedFreshness, noNative, Freshness.agrees]⟩
  have directory : edge.observations.all (fun item =>
      (Plugin.SourceBoundary.nativeCwd edge item <|> Plugin.SourceBoundary.parentCwd edge item) == some cwd) = false := by
    apply List.all_eq_false.mpr
    exact ⟨observation, member, by simp [noNative, noParent]⟩
  cases native with
  | false =>
    change ((System.FilePath.mk cwd).isAbsolute && !edge.observations.isEmpty &&
      edge.observations.all (fun item =>
        (Plugin.SourceBoundary.nativeCwd edge item <|> Plugin.SourceBoundary.parentCwd edge item) == some cwd)) = true at accepted
    rw [directory] at accepted
    simp at accepted
  | true =>
    change ((!edge.observations.isEmpty &&
      (Plugin.SourceBoundary.nativeBindings edge).all
        (Plugin.SourceBoundary.same (Plugin.SourceBoundary.binding cwd current))) ||
      (!edge.observations.isEmpty && edge.observations.all (fun item =>
        Freshness.agrees (Plugin.SourceBoundary.recordedFreshness edge item) verification))) = true at accepted
    rw [source, fresh] at accepted
    simp at accepted

theorem relation_parts (left right : OutcomeEdge) (same : left.relation = right.relation) :
    left.work = right.work ∧ left.outcome = right.outcome ∧ left.observations = right.observations := by
  rw [left.relation_eq, right.relation_eq] at same
  simp only [Value.applyList, Refs.ofList] at same
  have first := Refs.semantic.inj (Value.apply.inj same).2
  have second := Refs.semantic.inj first.2
  have tail := congrArg Refs.toList second.2
  simp only [Refs.toList_ofList] at tail
  have values := congrArg (List.map Prod.snd) tail
  exact ⟨first.1, second.1, by simpa [List.map_map, Function.comp_def, Ref.exact] using values⟩

theorem original_ne_derived (left right : OutcomeEdge) (original : Original left)
    (work outcome : Value) : left.relation ≠ (right.project work outcome).relation := by
  intro same
  have observations := (relation_parts left (right.project work outcome) same).2.2
  have member : right.relation ∈ left.observations := by rw [observations]; simp [OutcomeEdge.project]
  obtain ⟨args, shape⟩ := original right.relation member
  rw [right.relation_eq] at shape
  cases shape

theorem project_relation_eq (left right : OutcomeEdge) (lw lo rw ro : Value) :
    (left.project lw lo).relation = (right.project rw ro).relation ↔
      lw = rw ∧ lo = ro ∧ left.relation = right.relation := by
  simp [OutcomeEdge.project, Value.applyList, Refs.ofList]

/-- Equality for projected owners keeps exact provenance and compares only
the components required by their constructors. An unresolved source/body
comparison propagates in the caller's monad; it is never a negative answer. -/
def sameM [Monad m] (sameOwner : α → α → m Bool)
    (sameOutcome : α → Value → m Bool) : ProjectedOwner α → ProjectedOwner α → m Bool
  | .original left, .original right => sameOwner left right
  | .original _, .derived .. | .derived .., .original _ => pure false
  | .derived lw lo left, .derived rw ro right => do
    if lw != rw then return false
    if !(← sameOwner left right) then return false
    match lo, ro with
    | .owner, .owner => pure true
    | .owner, .fragment value => sameOutcome left value
    | .fragment value, .owner => sameOutcome right value
    | .fragment a, .fragment b => pure (a == b)

theorem sameM_reference (interpret : α → OutcomeEdge)
    (original : ∀ owner, Original (interpret owner)) (left right : ProjectedOwner α) :
    (sameM (m := Id) (fun a b => pure ((interpret a).relation == (interpret b).relation))
      (fun owner value => pure (value == (interpret owner).outcome)) left right).run =
      ((left.resolve interpret).relation == (right.resolve interpret).relation) := by
  cases left with
  | original left =>
    cases right with
    | original right => rfl
    | derived work outcome right =>
      simp [sameM, ProjectedOwner.resolve, original_ne_derived _ _ (original left)]
  | derived lw lo left =>
    cases right with
    | original right =>
      have distinct := (original_ne_derived (interpret right) (interpret left) (original right) lw
        (lo.resolve (interpret left).outcome id)).symm
      simp [sameM, ProjectedOwner.resolve, distinct]
    | derived rw ro right =>
      have equality :
          (((interpret left).project lw (lo.resolve (interpret left).outcome id)).relation ==
            ((interpret right).project rw (ro.resolve (interpret right).outcome id)).relation) =
          (lw == rw && lo.resolve (interpret left).outcome id == ro.resolve (interpret right).outcome id &&
            (interpret left).relation == (interpret right).relation) := by
        apply Bool.eq_iff_iff.mpr
        simp only [Bool.and_eq_true, beq_iff_eq, project_relation_eq, and_assoc]
      rw [ProjectedOwner.resolve, ProjectedOwner.resolve, equality]
      by_cases works : lw = rw
      · subst rw
        by_cases sources : (interpret left).relation = (interpret right).relation
        · have outcomes := (relation_parts _ _ sources).2.1
          cases lo <;> cases ro <;>
            simp [sameM, sources, outcomes, OutcomeProjection.resolve]
          apply Bool.eq_iff_iff.mpr
          simp only [beq_iff_eq]
          exact eq_comm
        · cases lo <;> cases ro <;> simp [sameM, sources]
      · simp [sameM, works]

/-- Preserve every base row (including duplicates) and append only genuinely
new projected relations in first-occurrence order. The Array is an execution
detail: it keeps the old comparison order while making an accepted append
amortized constant time instead of copying the whole owner list. -/
def ownersArrayM [Monad m] (same : α → α → m Bool) :
    Array α → List (ProjectedMatch α) → m (Array α)
  | owners, [] => pure owners
  | owners, row :: rest => do
    let present ← owners.anyM (fun owner => same owner row.edge)
    ownersArrayM same (if present then owners else owners.push row.edge) rest

def ownersM [Monad m] (same : α → α → m Bool)
    (owners : List α) (rows : List (ProjectedMatch α)) : m (List α) := do
  pure (← ownersArrayM same owners.toArray rows).toList

/-- The append-efficient scan keeps the exact first handle chosen by the
reference list algorithm, not merely an extensionally equal relation. -/
theorem ownersArrayM_order [BEq β] [LawfulBEq β]
    (interpret : α → β) (owners : Array α)
    (rows : List (ProjectedMatch α)) :
    ((ownersArrayM (m := Id)
      (fun a b => pure (interpret a == interpret b)) owners rows).run).toList =
    rows.foldl (fun kept row =>
      if (kept.map interpret).contains (interpret row.edge)
      then kept else kept ++ [row.edge]) owners.toList := by
  induction rows generalizing owners with
  | nil => rfl
  | cons row rest ih =>
    simp only [ownersArrayM, Array.anyM_pure, Id.run_bind, Id.run_pure,
      List.foldl_cons]
    rw [ih]
    have same :
        (owners.toList.map interpret).contains (interpret row.edge) =
          owners.any (fun owner => interpret owner == interpret row.edge) := by
      rw [← Array.any_toList]
      apply Bool.eq_iff_iff.mpr
      simp only [List.contains_iff_mem, List.mem_map, List.any_eq_true,
        beq_iff_eq]
    rw [same]
    cases present : owners.any (fun owner => interpret owner == interpret row.edge) <;>
      simp [Array.toList_push]

/-- A hash chooses only the comparison bucket. `distinct` still runs the
caller's complete equality inside that bucket; `ordered` retains the exact
first-occurrence order required by extraction. -/
structure OwnerIndex (α : Type) where
  distinct : ReferenceDistinct.State α := {}
  ordered : Array α := #[]

def OwnerIndex.seedM [Monad m] (key : α → m UInt64) (same : α → α → m Bool)
    (owners : List α) : m (OwnerIndex α) :=
  owners.foldlM (fun state owner => do
    let distinct ← ReferenceDistinct.insertM key same state.distinct owner
    pure ⟨distinct, state.ordered.push owner⟩) {}

def OwnerIndex.insertM [Monad m] (key : α → m UInt64) (same : α → α → m Bool)
    (state : OwnerIndex α) (owner : α) : m (OwnerIndex α) := do
  let distinct ← ReferenceDistinct.insertM key same state.distinct owner
  pure ⟨distinct, if distinct.count == state.distinct.count then state.ordered
    else state.ordered.push owner⟩

def ownersIndexedM [Monad m] (key : α → m UInt64) (same : α → α → m Bool)
    (owners : List α) (rows : List (ProjectedMatch α)) : m (List α) := do
  let initial ← OwnerIndex.seedM key same owners
  let result ← rows.foldlM (fun state row => state.insertM key same row.edge) initial
  pure result.ordered.toList

def OwnerIndex.Valid [BEq β] (interpret : α → β) (key : β → UInt64)
    (state : OwnerIndex α) (seen : List β) : Prop :=
  ReferenceDistinct.Valid interpret key state.distinct seen ∧
    state.ordered.toList.map interpret = seen.reverse

theorem OwnerIndex.empty_valid [BEq β] (interpret : α → β) (key : β → UInt64) :
    OwnerIndex.Valid interpret key ({} : OwnerIndex α) [] :=
  ⟨ReferenceDistinct.empty_valid interpret key, rfl⟩

/-- The indexed append preserves both the exact hash-bucket meaning and the
oldest-first owner order. A duplicate changes neither sequence; a new owner
appears once at the end. -/
theorem OwnerIndex.insertM_valid [BEq β] [LawfulBEq β]
    (interpret : α → β) (key : β → UInt64)
    (state : OwnerIndex α) (seen : List β)
    (valid : OwnerIndex.Valid interpret key state seen) (owner : α) :
    OwnerIndex.Valid interpret key
      ((state.insertM (m := Id) (fun item => pure (key (interpret item)))
        (fun a b => pure (interpret a == interpret b)) owner).run)
      (if seen.contains (interpret owner) then seen else interpret owner :: seen) := by
  let next := (ReferenceDistinct.insertM (m := Id)
    (fun item => pure (key (interpret item)))
    (fun a b => pure (interpret a == interpret b)) state.distinct owner).run
  have nextValid := ReferenceDistinct.insertM_valid interpret key
    state.distinct seen valid.1 owner
  unfold OwnerIndex.insertM
  simp only [Id.run_bind, Id.run_pure]
  change OwnerIndex.Valid interpret key
    ⟨next, if next.count == state.distinct.count then state.ordered else state.ordered.push owner⟩ _
  constructor
  · exact nextValid
  · cases present : seen.contains (interpret owner)
    · have notmem : interpret owner ∉ seen := by
        intro member
        have found := List.contains_iff_mem.mpr member
        rw [present] at found
        contradiction
      have oldCount : state.distinct.count = seen.length := valid.1.1
      have newCount : next.count = seen.length + 1 := by
        simpa [next, notmem] using nextValid.1
      have changed : (next.count == state.distinct.count) = false := by
        simp only [beq_eq_false_iff_ne]
        omega
      simp only [Bool.false_eq_true, ↓reduceIte, changed, Array.toList_push,
        List.map_append, List.map_cons, List.map_nil, List.reverse_cons]
      exact congrArg (· ++ [interpret owner]) valid.2
    · have member : interpret owner ∈ seen := List.contains_iff_mem.mp present
      have oldCount : state.distinct.count = seen.length := valid.1.1
      have newCount : next.count = seen.length := by
        simpa [next, member] using nextValid.1
      have unchanged : (next.count == state.distinct.count) = true := by
        simp [newCount, oldCount]
      simpa [present, unchanged] using valid.2

theorem OwnerIndex.insertM_order [BEq β] [LawfulBEq β]
    (interpret : α → β) (key : β → UInt64)
    (state : OwnerIndex α) (seen : List β)
    (valid : OwnerIndex.Valid interpret key state seen) (owner : α) :
    let result := (state.insertM (m := Id)
      (fun item => pure (key (interpret item)))
      (fun a b => pure (interpret a == interpret b)) owner).run
    result.ordered.toList =
      if (state.ordered.toList.map interpret).contains (interpret owner)
      then state.ordered.toList else state.ordered.toList ++ [owner] := by
  let next := (ReferenceDistinct.insertM (m := Id)
    (fun item => pure (key (interpret item)))
    (fun a b => pure (interpret a == interpret b)) state.distinct owner).run
  have nextValid := ReferenceDistinct.insertM_valid interpret key
    state.distinct seen valid.1 owner
  have membership :
      (state.ordered.toList.map interpret).contains (interpret owner) =
        seen.contains (interpret owner) := by
    rw [valid.2, List.contains_reverse]
  unfold OwnerIndex.insertM
  simp only [Id.run_bind, Id.run_pure]
  change (if next.count == state.distinct.count then state.ordered
    else state.ordered.push owner).toList = _
  rw [membership]
  cases present : seen.contains (interpret owner)
  · have notmem : interpret owner ∉ seen := by
      intro member
      have found := List.contains_iff_mem.mpr member
      rw [present] at found
      contradiction
    have oldCount : state.distinct.count = seen.length := valid.1.1
    have newCount : next.count = seen.length + 1 := by
      simpa [next, notmem] using nextValid.1
    have changed : (next.count == state.distinct.count) = false := by
      simp only [beq_eq_false_iff_ne]
      omega
    simp [changed, Array.toList_push]
  · have member : interpret owner ∈ seen := List.contains_iff_mem.mp present
    have oldCount : state.distinct.count = seen.length := valid.1.1
    have newCount : next.count = seen.length := by
      simpa [next, member] using nextValid.1
    have unchanged : (next.count == state.distinct.count) = true := by
      simp [newCount, oldCount]
    simp [unchanged]

theorem OwnerIndex.foldM_order [BEq β] [LawfulBEq β]
    (interpret : α → β) (key : β → UInt64)
    (state : OwnerIndex α) (seen : List β)
    (valid : OwnerIndex.Valid interpret key state seen)
    (rows : List (ProjectedMatch α)) :
    let result := (rows.foldlM (m := Id) (fun state row =>
      state.insertM (fun item => pure (key (interpret item)))
        (fun a b => pure (interpret a == interpret b)) row.edge) state).run
    result.ordered.toList =
      rows.foldl (fun kept row =>
        if (kept.map interpret).contains (interpret row.edge)
        then kept else kept ++ [row.edge]) state.ordered.toList := by
  induction rows generalizing state seen with
  | nil => rfl
  | cons row rest ih =>
    let next := (state.insertM (m := Id)
      (fun item => pure (key (interpret item)))
      (fun a b => pure (interpret a == interpret b)) row.edge).run
    let nextSeen := if seen.contains (interpret row.edge)
      then seen else interpret row.edge :: seen
    have nextValid : OwnerIndex.Valid interpret key next nextSeen := by
      exact OwnerIndex.insertM_valid interpret key state seen valid row.edge
    have tail := ih next nextSeen nextValid
    simp only [List.foldlM_cons, Id.run_bind, List.foldl_cons]
    change (rest.foldlM (m := Id) (fun state row =>
      state.insertM (fun item => pure (key (interpret item)))
        (fun a b => pure (interpret a == interpret b)) row.edge) next).run.ordered.toList = _
    rw [tail, OwnerIndex.insertM_order interpret key state seen valid row.edge]

/-- Starting from no resident owner, the hash-bucket implementation returns
the same owner handles in the same order as the complete linear scan. Hashes
route comparisons only, so this statement also covers arbitrary collisions. -/
theorem ownersIndexedM_empty_reference [BEq β] [LawfulBEq β]
    (interpret : α → β) (key : β → UInt64)
    (rows : List (ProjectedMatch α)) :
    (ownersIndexedM (m := Id)
      (fun item => pure (key (interpret item)))
      (fun a b => pure (interpret a == interpret b)) [] rows).run =
    (ownersM (m := Id) (fun a b => pure (interpret a == interpret b)) [] rows).run := by
  unfold ownersIndexedM OwnerIndex.seedM ownersM
  simp only [List.foldlM_nil, Id.run_pure, Id.run_bind]
  rw [OwnerIndex.foldM_order interpret key ({} : OwnerIndex α) []
    (OwnerIndex.empty_valid interpret key) rows]
  exact (ownersArrayM_order interpret #[] rows).symm

/-- The append-efficient implementation is exactly the original ordered
list fold. This includes base duplicates and first-occurrence order. -/
theorem ownersArrayM_fold (interpret : α → OutcomeEdge) (owners : Array α)
    (rows : List (ProjectedMatch α)) :
    ((ownersArrayM (m := Id)
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      owners rows).run).toList.map interpret =
    rows.foldl (fun kept row =>
      if kept.any (fun old => old.relation == (interpret row.edge).relation) then kept
      else kept ++ [interpret row.edge]) (owners.toList.map interpret) := by
  induction rows generalizing owners with
  | nil => rfl
  | cons row rest ih =>
    simp only [ownersArrayM, Array.anyM_pure, Id.run_bind, Id.run_pure,
      List.foldl_cons]
    rw [ih]
    simp only [List.any_map, Function.comp_def, Array.any_toList]
    cases present : owners.any
        (fun owner => (interpret owner).relation == (interpret row.edge).relation) <;>
      simp only [Bool.false_eq_true, ↓reduceIte, Array.toList_push,
        List.map_append, List.map_cons, List.map_nil]

theorem ownersM_fold (interpret : α → OutcomeEdge) (owners : List α)
    (rows : List (ProjectedMatch α)) :
    ((ownersM (m := Id) (fun a b => pure ((interpret a).relation == (interpret b).relation))
      owners rows).run).map interpret =
    rows.foldl (fun kept row =>
      if kept.any (fun old => old.relation == (interpret row.edge).relation) then kept
      else kept ++ [interpret row.edge]) (owners.map interpret) := by
  simp only [ownersM, Id.run_bind, Id.run_pure]
  exact ownersArrayM_fold interpret owners.toArray rows

/-- Complete ordered graph equality, including duplicate base observations.
Only per-owner structural comparison is assumed, not graph-output equality. -/
theorem ownersM_reference (interpret : α → OutcomeEdge) (owners : List α)
    (rows : List (ProjectedMatch α)) (all : List AllEdge) :
    {outcomes := ((ownersM (m := Id)
        (fun a b => pure ((interpret a).relation == (interpret b).relation)) owners rows).run).map interpret,
      all : WorkGraph} =
    graphFromProjections {outcomes := owners.map interpret, all}
      (rows.map (ProjectedMatch.mapOwner interpret)) := by
  rw [ownersM_fold]
  simp only [graphFromProjections, List.foldl_map, ProjectedMatch.mapOwner]
  rfl

theorem planned_graph_reference (interpret : α → OutcomeEdge)
    (original : ∀ owner, Original (interpret owner)) (owners : List (ProjectedOwner α))
    (rows : List (ProjectedMatch (ProjectedOwner α))) (all : List AllEdge) :
    {outcomes := ((ownersM (m := Id)
        (sameM (fun a b => pure ((interpret a).relation == (interpret b).relation))
          (fun owner value => pure (value == (interpret owner).outcome))) owners rows).run).map
        (ProjectedOwner.resolve interpret), all : WorkGraph} =
    graphFromProjections {outcomes := owners.map (ProjectedOwner.resolve interpret), all}
      (rows.map (ProjectedMatch.mapOwner (ProjectedOwner.resolve interpret))) := by
  have comparison : sameM (m := Id)
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      (fun owner value => pure (value == (interpret owner).outcome)) =
      (fun left right => pure (((left.resolve interpret).relation) == (right.resolve interpret).relation)) := by
    funext left right
    exact sameM_reference interpret original left right
  rw [comparison]
  exact ownersM_reference (ProjectedOwner.resolve interpret) owners rows all

/-- The production assembly boundary performs identity checks on plans, then
interprets only the retained graph. Rows preserve every current admission. -/
def assembleM [Monad m] (interpret : α → OutcomeEdge)
    (sameOwner : α → α → m Bool) (sameOutcome : α → Value → m Bool)
    (owners : List (ProjectedOwner α)) (all : List AllEdge)
    (rows : List (ProjectedMatch (ProjectedOwner α))) :
    m (WorkGraph × List ProjectedMatch) := do
  let retained ← ownersM (sameM sameOwner sameOutcome) owners rows
  let resolve := ProjectedOwner.resolve interpret
  pure ({outcomes := retained.map resolve, all}, rows.map (ProjectedMatch.mapOwner resolve))

theorem assembleM_reference (interpret : α → OutcomeEdge)
    (original : ∀ owner, Original (interpret owner)) (owners : List (ProjectedOwner α))
    (all : List AllEdge) (rows : List (ProjectedMatch (ProjectedOwner α))) :
    (assembleM (m := Id) interpret
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      (fun owner value => pure (value == (interpret owner).outcome)) owners all rows).run =
    (graphFromProjections {outcomes := owners.map (ProjectedOwner.resolve interpret), all}
      (rows.map (ProjectedMatch.mapOwner (ProjectedOwner.resolve interpret))),
      rows.map (ProjectedMatch.mapOwner (ProjectedOwner.resolve interpret))) := by
  apply Prod.ext
  · exact planned_graph_reference interpret original owners rows all
  · rfl

/-- Close the memo-to-graph boundary against the existing complete projection
algorithm. The assumptions concern immutable owners and individual memo entries;
the ordered graph and delivery admissions are conclusions. -/
theorem assembleM_memo_reference [BEq α] [LawfulBEq α] [Hashable α]
    (interpret : α → OutcomeEdge) (original : ∀ owner, Original (interpret owner))
    (ownerWork : α → Value) (workExact : ∀ owner, ownerWork owner = (interpret owner).work)
    (previous : ProjectionMemo.Cache α) (hits : List (Match α))
    (owners : List (ProjectedOwner α)) (all : List AllEdge)
    (valid : DemandMemo.Valid
      (fun key => (ProjectionMemo.evaluateM (m := Id)
        (fun owner value => pure (value == (interpret owner).outcome)) key).run) previous) :
    let plans := (ProjectionMemo.refreshPlansM (m := Id) ownerWork
      (fun owner value => pure (value == (interpret owner).outcome)) previous hits).run.1
    let result := (assembleM (m := Id) interpret
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      (fun owner value => pure (value == (interpret owner).outcome)) owners all plans).run
    result.1 = projectMatches
      {outcomes := owners.map (ProjectedOwner.resolve interpret), all}
      (hits.map (Match.mapOwner interpret)) ∧
      result.2.map ProjectedMatch.admission = admissions (hits.map (Match.mapOwner interpret)) := by
  dsimp only
  rw [assembleM_reference interpret original]
  have plans := (ProjectionMemo.refreshPlans_exact ownerWork
    (fun owner value => value == (interpret owner).outcome) previous hits valid).1
  have sameWork : ownerWork = fun owner => (interpret owner).work := funext workExact
  rw [sameWork] at plans
  rw [sameWork, plans]
  have resolved := projectedPlansWithM_resolve (m := Id) interpret
    (fun owner => (interpret owner).work)
    (fun owner value => pure (value == (interpret owner).outcome)) hits
  change List.map (ProjectedMatch.mapOwner (ProjectedOwner.resolve interpret))
      (projectedPlansWithM (m := Id) (fun owner => (interpret owner).work)
        (fun owner value => pure (value == (interpret owner).outcome)) hits).run = _ at resolved
  rw [resolved, projectedMatchesWithM_reference]
  exact ⟨graphFromProjections_reference _ _, projectedMatches_admissions _⟩

end Eggshell.Matcher.ProjectionGraph

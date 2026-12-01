module

public import Eggshell.Matcher
public import Eggshell.DemandMemo

@[expose] public section
namespace Eggshell.Matcher.ProjectionMemo

/-- A source-qualified immutable owner, both Work values used by planM, and
the exact grounded fragment (none means the whole owner). Ranking, frequency
and delivery judgments are deliberately recomputed from the current Match. -/
abbrev Key (α : Type) := α × Value × Value × Option Value

def input (ownerWork : α → Value) (matched : Match α) : Key α :=
  (matched.edge, matched.projectionWork, ownerWork matched.edge,
    match matched.outcomeProjection with | .owner => none | .fragment value => some value)

def evaluateM [Monad m] (sameOutcome : α → Value → m Bool) (key : Key α) :
    m (Match.ProjectedOwner α) :=
  Match.ProjectedOwner.planM key.1 (key.2.1 == key.2.2.1) (sameOutcome key.1) key.2.1
    (match key.2.2.2 with | none => .owner | some value => .fragment value)

theorem input_complete [Monad m] (ownerWork : α → Value)
    (sameOutcome : α → Value → m Bool) (matched : Match α) :
    evaluateM sameOutcome (input ownerWork matched) = matched.projectWithM ownerWork sameOutcome := by
  unfold evaluateM input Match.projectWithM
  cases matched.outcomeProjection <;> rfl

def planRows (hits : List (Match α)) (plans : List (Match.ProjectedOwner α)) :
    List (ProjectedMatch (Match.ProjectedOwner α)) :=
  hits.zipWith (fun hit plan => ⟨hit.projectionWork, plan, hit.judgment⟩) plans

def rows (interpret : α → OutcomeEdge) (hits : List (Match α))
    (plans : List (Match.ProjectedOwner α)) : List ProjectedMatch :=
  (planRows hits plans).map (ProjectedMatch.mapOwner (Match.ProjectedOwner.resolve interpret))

abbrev Cache (α : Type) [BEq α] [Hashable α] := DemandMemo.Cache (Key α) (Match.ProjectedOwner α)

/-- Cache only plans that are demanded now. The current Match supplies its
judgment even on a cache hit, so freshness downgrades and new ranking evidence
cannot revive an earlier completion classification. -/
def refreshPlansM [Monad m] [BEq α] [Hashable α]
    (ownerWork : α → Value)
    (sameOutcome : α → Value → m Bool) (previous : Cache α) (hits : List (Match α)) :
    m (List (ProjectedMatch (Match.ProjectedOwner α)) × Cache α) := do
  let automatic := hits.filter (·.automatic)
  let (plans, next) ← DemandMemo.refreshM (evaluateM sameOutcome) previous
    (automatic.map (input ownerWork))
  pure (planRows automatic plans, next)

def refreshM [Monad m] [BEq α] [Hashable α]
    (interpret : α → OutcomeEdge) (ownerWork : α → Value)
    (sameOutcome : α → Value → m Bool) (previous : Cache α) (hits : List (Match α)) :
    m (List ProjectedMatch × Cache α) := do
  let (plans, next) ← refreshPlansM ownerWork sameOutcome previous hits
  pure (plans.map (ProjectedMatch.mapOwner (Match.ProjectedOwner.resolve interpret)), next)

theorem planRows_reference (ownerWork : α → Value)
    (sameOutcome : α → Value → Bool) (hits : List (Match α)) :
    planRows (hits.filter (·.automatic))
      ((hits.filter (·.automatic)).map (fun hit =>
        (evaluateM (m := Id) (fun owner value => pure (sameOutcome owner value))
          (input ownerWork hit)).run)) =
    (projectedPlansWithM (m := Id) ownerWork
      (fun owner value => pure (sameOutcome owner value)) hits).run := by
  induction hits with
  | nil => rfl
  | cons hit rest ih =>
    cases accepted : hit.automatic <;>
      simp [planRows, projectedPlansWithM, List.filterMapM_cons, accepted,
        input_complete] at ih ⊢
    all_goals exact ih

theorem refreshPlans_exact [BEq α] [LawfulBEq α] [Hashable α]
    (ownerWork : α → Value) (sameOutcome : α → Value → Bool)
    (previous : Cache α) (hits : List (Match α))
    (valid : DemandMemo.Valid
      (fun key => (evaluateM (m := Id) (fun owner value => pure (sameOutcome owner value)) key).run) previous) :
    let result := (refreshPlansM (m := Id) ownerWork
      (fun owner value => pure (sameOutcome owner value)) previous hits).run
    result.1 = (projectedPlansWithM (m := Id) ownerWork
      (fun owner value => pure (sameOutcome owner value)) hits).run ∧
    DemandMemo.Valid
      (fun key => (evaluateM (m := Id) (fun owner value => pure (sameOutcome owner value)) key).run) result.2 := by
  have exact := DemandMemo.refresh_exact
    (fun key => (evaluateM (m := Id) (fun owner value => pure (sameOutcome owner value)) key).run)
    previous valid ((hits.filter (·.automatic)).map (input ownerWork))
  constructor
  · change planRows _ _ = _
    exact (congrArg (planRows (hits.filter (·.automatic))) exact.1).trans
      (by simpa only [List.map_map, Function.comp_def] using planRows_reference ownerWork sameOutcome hits)
  · exact exact.2

theorem rows_reference (interpret : α → OutcomeEdge) (ownerWork : α → Value)
    (sameOutcome : α → Value → Bool) (hits : List (Match α)) :
    rows interpret (hits.filter (·.automatic))
      ((hits.filter (·.automatic)).map (fun hit =>
        (evaluateM (m := Id) (fun owner value => pure (sameOutcome owner value))
          (input ownerWork hit)).run)) =
    (projectedMatchesWithM (m := Id) interpret ownerWork
      (fun owner value => pure (sameOutcome owner value)) hits).run := by
  induction hits with
  | nil => rfl
  | cons hit rest ih =>
    cases accepted : hit.automatic <;>
      simp [rows, planRows, ProjectedMatch.mapOwner, projectedMatchesWithM, List.filterMapM_cons, accepted,
        input_complete] at ih ⊢
    all_goals exact ih

/-- Every changed demand list, including new owners/fragments and changed
judgments, yields the same ordered projected graph rows as fresh computation.
The premise certifies individual memo entries, not the final search answer. -/
theorem refresh_exact [BEq α] [LawfulBEq α] [Hashable α]
    (interpret : α → OutcomeEdge) (ownerWork : α → Value)
    (sameOutcome : α → Value → Bool) (previous : Cache α) (hits : List (Match α))
    (valid : DemandMemo.Valid
      (fun key => (evaluateM (m := Id) (fun owner value => pure (sameOutcome owner value)) key).run)
      previous) :
    let result := (refreshM (m := Id) interpret ownerWork
      (fun owner value => pure (sameOutcome owner value)) previous hits).run
    result.1 = (projectedMatchesWithM (m := Id) interpret ownerWork
      (fun owner value => pure (sameOutcome owner value)) hits).run ∧
    DemandMemo.Valid
      (fun key => (evaluateM (m := Id) (fun owner value => pure (sameOutcome owner value)) key).run)
      result.2 := by
  have exact := DemandMemo.refresh_exact
    (fun key => (evaluateM (m := Id) (fun owner value => pure (sameOutcome owner value)) key).run)
    previous valid ((hits.filter (·.automatic)).map (input ownerWork))
  constructor
  · change rows interpret _ _ = _
    exact (congrArg (rows interpret (hits.filter (·.automatic))) exact.1).trans
      (by simpa only [List.map_map, Function.comp_def] using rows_reference interpret ownerWork sameOutcome hits)
  · exact exact.2

/-- The reference owner interpretation closes the proof through the actual
graph-construction and delivery-policy boundary. Base ordering, duplicates,
Exact provenance and current judgments are preserved, not just display text. -/
theorem refresh_graph [BEq α] [LawfulBEq α] [Hashable α]
    (interpret : α → OutcomeEdge) (ownerWork : α → Value)
    (workExact : ∀ owner, ownerWork owner = (interpret owner).work)
    (previous : Cache α) (hits : List (Match α)) (base : WorkGraph)
    (valid : DemandMemo.Valid
      (fun key => (evaluateM (m := Id)
        (fun owner value => pure (value == (interpret owner).outcome)) key).run) previous) :
    let result := (refreshM (m := Id) interpret ownerWork
      (fun owner value => pure (value == (interpret owner).outcome)) previous hits).run
    graphFromProjections base result.1 = projectMatches base (hits.map (Match.mapOwner interpret)) ∧
      result.1.map ProjectedMatch.admission = admissions (hits.map (Match.mapOwner interpret)) := by
  have sameRows := (refresh_exact interpret ownerWork
    (fun owner value => value == (interpret owner).outcome) previous hits valid).1
  have sameWork : ownerWork = fun owner => (interpret owner).work := funext workExact
  rw [sameWork, projectedMatchesWithM_reference] at sameRows
  rw [sameWork]
  constructor
  · exact (congrArg (graphFromProjections base) sameRows).trans (graphFromProjections_reference _ _)
  · exact (congrArg (List.map ProjectedMatch.admission) sameRows).trans (projectedMatches_admissions _)

/-- One cache belongs to one immutable admitted candidate vector and request.
It is not a process-global cache, nor a cross-request freshness decision.
Source validation before publication remains the caller's obligation. -/
def createPlans [BEq α] [Hashable α] (ownerWork : α → Value)
    (sameOutcome : α → Value → IO Bool) :
    IO (List (Match α) → IO (List (ProjectedMatch (Match.ProjectedOwner α)))) := do
  let cache ← IO.mkRef ({} : Cache α)
  pure fun hits => do
    let (projected, next) ← refreshPlansM ownerWork sameOutcome (← cache.get) hits
    cache.set next
    pure projected

def create [BEq α] [Hashable α] (interpret : α → OutcomeEdge) (ownerWork : α → Value)
    (sameOutcome : α → Value → IO Bool) : IO (List (Match α) → IO (List ProjectedMatch)) := do
  let cache ← IO.mkRef ({} : Cache α)
  pure fun hits => do
    let (projected, next) ← refreshM interpret ownerWork sameOutcome (← cache.get) hits
    cache.set next
    pure projected

end Eggshell.Matcher.ProjectionMemo

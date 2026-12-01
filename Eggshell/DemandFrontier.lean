module

public import Eggshell.SelectionSoundness
public import Eggshell.DemandSimulation

@[expose] public section
namespace Eggshell.Extract.Frontier
open DemandSolver

/-- Intermediate discovery needs an open frontier and the exact choice cost,
not a selected Outcome graph. No owner or decomposition is retained here. -/
structure Summary where
  pending : List Value
  cost : Cost
  deriving DecidableEq

theorem Summary.ext {left right : Summary} (pending : left.pending = right.pending)
    (cost : left.cost = right.cost) : left = right := by
  cases left; cases right; simp_all

structure Owners where
  bytes : Nat := 0
  count : Nat := 0
  deriving DecidableEq

def owners (measure : α → Nat) (items : List α) : Owners :=
  ⟨(items.map measure).sum, items.length⟩

def addOwner (measure : α → Nat) (state : Owners) (edge : α) : Owners :=
  ⟨measure edge + state.bytes, state.count + 1⟩

def localCost (work : Value) (completed advice : Owners) (edge : Option Nat) (openCount : Nat) : Cost :=
  ⟨openCount, work.structuralSize + edge.getD 0 + completed.bytes + advice.bytes,
    1 + (if edge.isSome then 1 else 0) + completed.count + advice.count⟩

def residual (work : Value) (advice : Owners) : Summary :=
  ⟨[work], localCost work {} advice none 1⟩

def observed (work : Value) (completed advice : Owners) : Summary :=
  ⟨[], localCost work completed advice none 0⟩

/-- Children accumulate their frontier in reverse order, so appending a child
does not repeatedly copy all prior open Work. The full child tree is discarded. -/
def addChild (state child : Summary) : Summary :=
  ⟨child.pending.reverse ++ state.pending, Cost.add child.cost state.cost⟩

def decomposed (measure : β → Nat) (work : Value) (edge : β)
    (completed advice : Owners) (children : Summary) : Summary :=
  ⟨children.pending.reverse,
    Cost.add (localCost work completed advice (some (measure edge)) 0) children.cost⟩

def better (first second : Summary) : Summary :=
  if first.cost.LE second.cost then first else second

def builderWithM [Monad m] (outcomeSize : α → m Nat) (allSize : β → Nat) :
    Builder m Value α β Summary Owners Summary where
  emptyOutcomes := pure {}
  pushOutcome state edge := do
    let bytes ← outcomeSize edge
    pure ⟨bytes + state.bytes, state.count + 1⟩
  emptyChildren := pure ⟨[], Cost.zero⟩
  pushChild state child := pure (addChild state child)
  residual work advice := pure (residual work advice)
  observed work completed advice := pure (observed work completed advice)
  decomposed work edge completed advice children :=
    pure (decomposed allSize work edge completed advice children)
  better first second := pure (better first second)

def builder [Monad m] (measure : Measurements α β) :
    Builder m Value α β Summary Owners Summary :=
  builderWithM (fun edge => pure (measure.outcome edge)) measure.all

variable {measure : Measurements α β}

def project (solution : MeasuredSolution measure) : Summary :=
  ⟨solution.selection.openWork, solution.cost⟩

def children (items : List (MeasuredSolution measure)) : Summary :=
  ⟨items.flatMap (fun child => child.selection.openWork.reverse),
    Cost.sum (items.map (·.cost))⟩

theorem owners_cons (measure : α → Nat) (edge : α) (items : List α) :
    owners measure (edge :: items) = addOwner measure (owners measure items) edge := by
  simp [owners, addOwner]

theorem owners_reverse (measure : α → Nat) (items : List α) :
    owners measure items.reverse = owners measure items := by
  simp [owners, List.map_reverse]

theorem sum_reverse (items : List Cost) : Cost.sum items.reverse = Cost.sum items := by
  have commute (a b : Cost) : Cost.add a b = Cost.add b a := by
    cases a; cases b; simp [Cost.add, Nat.add_comm]
  have append (first second : List Cost) : Cost.sum (first ++ second) =
      Cost.add (Cost.sum first) (Cost.sum second) := by
    simp only [Cost.sum, List.foldl_append]
    exact Cost.fold_add second _
  induction items with
  | nil => rfl
  | cons head tail ih =>
    rw [List.reverse_cons, append, ih]
    simpa only [Cost.sum_cons, show Cost.sum [] = Cost.zero from rfl, Cost.add_zero] using
      commute (Cost.sum tail) head

theorem children_cons (child : MeasuredSolution measure) (items : List (MeasuredSolution measure)) :
    children (child :: items) = addChild (children items) (project child) := by
  simp [children, addChild, project, Cost.sum_cons]

theorem children_reverse_pending (items : List (MeasuredSolution measure)) :
    (items.reverse.map (·.selection)).flatMap Selection.openWork = (children items).pending.reverse := by
  simp only [children, List.reverse_flatMap, List.flatMap_map, Function.comp_def, List.reverse_reverse]

theorem residual_project (measure : Measurements α β) (work : Value) (advice : List α) :
    project (MeasuredSolution.residual (measurements := measure) work advice.reverse) =
      residual work (owners measure.outcome advice) := by
  simp [project, MeasuredSolution.cost_exact, MeasuredSolution.residual,
    MeasuredSolution.measure, measuredCost, localMeasuredCost, Selection.openWork,
    residual, localCost, owners, List.map_reverse]

theorem observed_project (measure : Measurements α β) (work : Value) (completed advice : List α) :
    project (MeasuredSolution.outcomes (measurements := measure) work completed.reverse advice.reverse) =
      observed work (owners measure.outcome completed) (owners measure.outcome advice) := by
  simp [project, MeasuredSolution.cost_exact, MeasuredSolution.outcomes,
    MeasuredSolution.measure, measuredCost, localMeasuredCost, Selection.openWork,
    observed, localCost, owners, List.map_reverse, Nat.add_assoc]

theorem decomposed_project (measure : Measurements α β) (work : Value) (edge : β)
    (completed advice : List α) (descendants : List (MeasuredSolution measure)) :
    project (MeasuredSolution.combine work edge completed.reverse advice.reverse descendants.reverse) =
      decomposed measure.all work edge (owners measure.outcome completed)
        (owners measure.outcome advice) (children descendants) := by
  apply Summary.ext
  · simpa only [project, MeasuredSolution.combine, Selection.openWork, decomposed] using
      children_reverse_pending descendants
  · simp [project, MeasuredSolution.cost_exact, MeasuredSolution.combine, measuredCost,
      decomposed, localCost, localMeasuredCost, owners, children, List.map_reverse,
      sum_reverse, Nat.add_assoc, Function.comp_def]

theorem better_project (left right : MeasuredSolution measure) :
    project (chooseBetter left right) = better (project left) (project right) := by
  by_cases comparison : left.cost.LE right.cost <;>
    simp [chooseBetter, better, project, comparison]

def simulation (measure : Measurements α β) :
    BuilderMap (measuredBuilder (m := Id) measure) (builder measure) where
  solution := project
  owners := owners measure.outcome
  children := children
  emptyOwners := rfl
  pushOwner := fun state edge => owners_cons measure.outcome edge state
  emptyChildren := rfl
  pushChild := fun state child => children_cons child state
  residual := residual_project measure
  observed := observed_project measure
  decomposed := decomposed_project measure
  better := better_project

def solve (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (fuel : Nat) (active : List Value) (work : Value) : Option Summary :=
  DemandSolver.solve (nativeProvider graph equality policy) (builder .native) fuel active work

theorem solve_exact (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (fuel : Nat) (active : List Value) (work : Value) :
    solve graph equality policy fuel active work =
      (Extract.solve graph equality policy fuel active work).map project := by
  exact ((simulation .native).solve_map (graph.outcomesFor equality) (graph.decompositionsFor equality)
    (graph.childrenFor equality) policy.classify fuel active work).symm

def demands (root : Value) (pending : List Value) : List Value :=
  if pending.isEmpty then [root] else pending.eraseDups

def run (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy) (root : Value) : List Value :=
  let result := (solve graph equality policy (graph.all.length + graph.outcomes.length + 1) [] root).getD
    (residual root {})
  demands root result.pending

/-- Exact ordered demand equality, including cycles, fallback, empty-frontier
reopening and duplicates. Full prior/support serialization is never constructed. -/
theorem run_exact (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy) (root : Value) :
    run graph equality policy root = (runCertified graph equality policy root).discovery := by
  have pending (result : Option Solution) :
      ((result.map project).getD (residual root {})).pending =
        (result.getD (Solution.residual root)).selection.openWork := by
    cases result <;> simp [project, residual, Solution.residual, MeasuredSolution.residual,
      MeasuredSolution.measure, Selection.openWork]
  unfold run
  rw [solve_exact]
  exact congrArg (demands root) (pending _)

end Eggshell.Extract.Frontier

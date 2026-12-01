module

public import Eggshell.DemandFrontier
public import Eggshell.DemandRelabel

@[expose] public section
namespace Eggshell.Extract.SelectionPlan
open DemandSolver

private theorem id_pure (value : α) : (pure value : Id α) = value := rfl

/-- Final selection retains source handles and the already computed cost.
Scalar receipts may be obtained by IO without making bodies resident. -/
structure Result (α β : Type) where
  selection : Selection α β
  cost : Cost

structure Owners (α : Type) where
  edges : List α := []
  sizes : Frontier.Owners := {}

structure Children (α β : Type) where
  selections : List (Selection α β) := []
  cost : Cost := Cost.zero

theorem Result.ext {a b : Result α β} (selection : a.selection = b.selection)
    (cost : a.cost = b.cost) : a = b := by cases a; cases b; simp_all

theorem Owners.ext {a b : Owners α} (edges : a.edges = b.edges)
    (sizes : a.sizes = b.sizes) : a = b := by cases a; cases b; simp_all

theorem Children.ext {a b : Children α β} (selections : a.selections = b.selections)
    (cost : a.cost = b.cost) : a = b := by cases a; cases b; simp_all

def residual (work : Value) (advice : Owners α) : Result α β :=
  ⟨.residual work advice.edges.reverse, Frontier.localCost work {} advice.sizes none 1⟩

def observed (work : Value) (completed advice : Owners α) : Result α β :=
  ⟨.outcomes work completed.edges.reverse advice.edges.reverse,
    Frontier.localCost work completed.sizes advice.sizes none 0⟩

def decomposed (size : β → Nat) (work : Value) (edge : β)
    (completed advice : Owners α) (children : Children α β) : Result α β :=
  ⟨.decomposed work edge completed.edges.reverse advice.edges.reverse children.selections.reverse,
    Cost.add (Frontier.localCost work completed.sizes advice.sizes (some (size edge)) 0) children.cost⟩

def better (left right : Result α β) : Result α β :=
  if left.cost.LE right.cost then left else right

def builderM [Monad m] (ownerSize : α → m Nat) (allSize : β → Nat) :
    Builder m Value α β (Result α β) (Owners α) (Children α β) where
  emptyOutcomes := pure {}
  pushOutcome state edge := do
    let size ← ownerSize edge
    pure ⟨edge :: state.edges, ⟨size + state.sizes.bytes, state.sizes.count + 1⟩⟩
  emptyChildren := pure {}
  pushChild state child := pure ⟨child.selection :: state.selections, Cost.add child.cost state.cost⟩
  residual work advice := pure (residual work advice)
  observed work completed advice := pure (observed work completed advice)
  decomposed work edge completed advice children :=
    pure (decomposed allSize work edge completed advice children)
  better left right := pure (better left right)

variable {measure : Measurements α β}

def project (solution : MeasuredSolution measure) : Result α β :=
  ⟨solution.selection, solution.cost⟩

def projectOwners (size : α → Nat) (owners : List α) : Owners α :=
  ⟨owners, Frontier.owners size owners⟩

def projectChildren (children : List (MeasuredSolution measure)) : Children α β :=
  ⟨children.map (·.selection), Cost.sum (children.map (·.cost))⟩

/-- Arithmetic and complete ordered trees refine the existing certified-cost
builder. The old full cost is a conclusion, not an assumed successful output. -/
def simulation (measure : Measurements α β) :
    BuilderMap (measuredBuilder (m := Id) measure)
      (builderM (fun owner => pure (measure.outcome owner)) measure.all) where
  solution := project
  owners := projectOwners measure.outcome
  children := projectChildren
  emptyOwners := rfl
  pushOwner state edge := by
    apply Owners.ext
    · rfl
    · exact Frontier.owners_cons measure.outcome edge state
  emptyChildren := rfl
  pushChild state child := by
    apply Children.ext
    · rfl
    · simp [projectChildren, builderM, measuredBuilder, project, Cost.sum_cons, id_pure]
  residual work advice := by
    apply Result.ext
    · rfl
    · exact congrArg Frontier.Summary.cost (Frontier.residual_project measure work advice)
  observed work completed advice := by
    apply Result.ext
    · rfl
    · exact congrArg Frontier.Summary.cost (Frontier.observed_project measure work completed advice)
  decomposed work edge completed advice children := by
    apply Result.ext
    · simp only [project, measuredBuilder, MeasuredSolution.combine, builderM,
        decomposed, projectOwners, projectChildren, List.map_reverse, id_pure]
    · exact congrArg Frontier.Summary.cost
        (Frontier.decomposed_project measure work edge completed advice children)
  better left right := by
    by_cases choice : left.cost.LE right.cost <;>
      simp [measuredBuilder, builderM, chooseBetter, better, project, choice, id_pure]

def Result.mapOwner (interpret : α → γ) (result : Result α β) : Result γ β :=
  ⟨result.selection.mapEdges interpret id, result.cost⟩

def Owners.mapOwner (interpret : α → γ) (state : Owners α) : Owners γ :=
  ⟨state.edges.map interpret, state.sizes⟩

def Children.mapOwner (interpret : α → γ) (state : Children α β) : Children γ β :=
  ⟨state.selections.map (Selection.mapEdges interpret id), state.cost⟩

/-- Changing handles after reading exact scalar costs preserves all choices,
including ties, provenance multiplicities and the order of selected children. -/
def relabelSimulation (interpret : α → γ) (size : γ → Nat) (allSize : β → Nat) :
    BuilderMap (builderM (m := Id) (fun owner => pure (size (interpret owner))) allSize)
      ((builderM (m := Id) (fun owner => pure (size owner)) allSize).relabel interpret) where
  solution := Result.mapOwner interpret
  owners := Owners.mapOwner interpret
  children := Children.mapOwner interpret
  emptyOwners := rfl
  pushOwner := fun _ _ => rfl
  emptyChildren := rfl
  pushChild := fun _ _ => rfl
  residual work advice := by
    apply Result.ext
    · simp [builderM, Builder.relabel, Result.mapOwner, residual, Selection.mapEdges,
        Owners.mapOwner, List.map_reverse, id_pure]
    · rfl
  observed work completed advice := by
    apply Result.ext
    · simp [builderM, Builder.relabel, Result.mapOwner, observed, Selection.mapEdges,
        Owners.mapOwner, List.map_reverse, id_pure]
    · rfl
  decomposed work edge completed advice children := by
    apply Result.ext
    · simp [builderM, Builder.relabel, Result.mapOwner, decomposed, Selection.mapEdges,
        Owners.mapOwner, Children.mapOwner, List.map_reverse, id_pure]
    · rfl
  better left right := by
    by_cases choice : left.cost.LE right.cost <;>
      simp [builderM, Builder.relabel, Result.mapOwner, better, choice, id_pure]

theorem solve_reference (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (fuel : Nat) (active : List Value) (work : Value) :
    DemandSolver.solve (nativeProvider graph equality policy)
      (builderM (m := Id) (fun edge => pure edge.structuralSize)
        (fun edge : AllEdge => edge.structuralSize)) fuel active work =
    (Extract.solve graph equality policy fuel active work).map project :=
  ((simulation .native).solve_map (graph.outcomesFor equality) (graph.decompositionsFor equality)
    (graph.childrenFor equality) policy.classify fuel active work).symm

end Eggshell.Extract.SelectionPlan

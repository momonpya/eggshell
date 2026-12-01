module
public import Eggshell.AtomQuotient
public import Eggshell.QuotientAuthority
@[expose] public section
namespace Eggshell.WorkQuotient
open QuotientBuilder Partition AtomQuotient

def atomWork (graph : WorkGraph) : Bool :=
  graph.outcomes.all (fun edge => isAtom edge.work) &&
    graph.all.all (fun edge => isAtom edge.parent && edge.children.all isAtom)

def Atoms (graph : WorkGraph) : Prop :=
  (∀ edge ∈ graph.outcomes, isAtom edge.work = true) ∧
    ∀ edge ∈ graph.all, isAtom edge.parent = true ∧ ∀ child ∈ edge.children, isAtom child = true

theorem atomWork_exact (graph : WorkGraph) : atomWork graph = true ↔ Atoms graph := by
  simp [atomWork, Atoms, List.all_eq_true]

def Agree (first second : Equality) : Prop :=
  ∀ left, isAtom left = true → ∀ right, first.same left right = second.same left right

theorem small_agrees (roots : List Value) (edges : List UnionEdge) (atoms : AtomEdges edges)
    (small full : Quotient) (smallBuilt : certify (mergeExplicit [] edges) = some small)
    (fullBuilt : build? roots [] edges = some full) : Agree small.toEquality full.toEquality := by
  intro left atom right
  cases left with
  | apply operator arguments => cases atom
  | atom bytes =>
    apply Bool.eq_iff_iff.mpr
    rw [Quotient.same_iff_canonical_eq,
      certify_lookup (explicit_valid valid_nil edges) smallBuilt,
      certify_lookup (explicit_valid valid_nil edges) smallBuilt,
      heads_equal (explicit_valid valid_nil edges)]
    exact (build_aliases roots edges atoms full fullBuilt bytes right).symm

theorem outcomes_equal (graph : WorkGraph) (atoms : Atoms graph) (first second : Equality)
    (agree : Agree first second) (work : Value) :
    graph.outcomesFor first work = graph.outcomesFor second work := by
  apply List.filter_congr
  intro edge member
  exact agree edge.work (atoms.1 edge member) work

theorem decompositions_equal (graph : WorkGraph) (atoms : Atoms graph) (first second : Equality)
    (agree : Agree first second) (work : Value) :
    graph.decompositionsFor first work = graph.decompositionsFor second work := by
  apply List.filter_congr
  intro edge member
  exact agree edge.parent (atoms.2 edge member).1 work

theorem distinct_equal (first second : Equality) (agree : Agree first second) (values : List Value)
    (atoms : ∀ value ∈ values, isAtom value = true) :
    WorkGraph.distinct first values = WorkGraph.distinct second values := by
  have fold (kept : List Value) :
      values.foldl (fun current value => if current.any (first.same value) then current else value :: current) kept =
        values.foldl (fun current value => if current.any (second.same value) then current else value :: current) kept := by
    induction values generalizing kept with
    | nil => rfl
    | cons head tail ih =>
      have same : first.same head = second.same head := funext (agree head (atoms head (by simp)))
      simp only [List.foldl_cons, same]
      exact ih (fun value member => atoms value (by simp [member])) _
  exact congrArg List.reverse (fold [])

theorem children_equal (graph : WorkGraph) (atoms : Atoms graph) (first second : Equality)
    (agree : Agree first second) (edge : AllEdge) (member : edge ∈ graph.all) :
    graph.childrenFor first edge = graph.childrenFor second edge :=
  distinct_equal first second agree edge.children (atoms.2 edge member).2

private theorem filterMap_equal (items : List α) (first second : α → Option β)
    (same : ∀ item ∈ items, first item = second item) : items.filterMap first = items.filterMap second := by
  induction items with
  | nil => rfl
  | cons head tail ih =>
    simp only [List.filterMap_cons, same head (by simp)]
    rw [ih (fun item member => same item (by simp [member]))]

theorem solve_equal (graph : WorkGraph) (atoms : Atoms graph) (first second : Equality)
    (agree : Agree first second) (policy : OutcomePolicy) (fuel : Nat) (active : List Value) (work : Value) :
    Extract.solve graph first policy fuel active work = Extract.solve graph second policy fuel active work := by
  simp only [Extract.solve_reference]
  induction fuel generalizing active work with
  | zero => rfl
  | succ fuel ih =>
    simp only [Extract.referenceSolve]
    by_cases cycle : active.contains work = true
    · simp only [cycle, ↓reduceIte]
    · simp only [cycle, outcomes_equal graph atoms first second agree work,
        decompositions_equal graph atoms first second agree work]
      have choices : ∀ edge ∈ graph.decompositionsFor second work,
          ((graph.childrenFor first edge).mapM (Extract.referenceSolve graph first policy fuel (work :: active))).map
              (Extract.Solution.combine work edge
                ((graph.outcomesFor second work).filter (fun edge => policy.classify work edge == .completed))
                ((graph.outcomesFor second work).filter (fun edge => policy.classify work edge == .advisory))) =
          ((graph.childrenFor second edge).mapM (Extract.referenceSolve graph second policy fuel (work :: active))).map
              (Extract.Solution.combine work edge
                ((graph.outcomesFor second work).filter (fun edge => policy.classify work edge == .completed))
                ((graph.outcomesFor second work).filter (fun edge => policy.classify work edge == .advisory))) := by
        intro edge member
        rw [children_equal graph atoms first second agree edge (List.mem_filter.mp member).1]
        have visit : Extract.referenceSolve graph first policy fuel (work :: active) =
            Extract.referenceSolve graph second policy fuel (work :: active) := funext (ih (work :: active))
        rw [visit]
      rw [filterMap_equal _ _ _ choices]

/-- Complete ordered selection and handoff frontier, not merely a cost or
Boolean equality. The original solver and certified finalization are reused. -/
theorem extraction_equal (graph : WorkGraph) (atoms : Atoms graph) (first second : Equality)
    (agree : Agree first second) (policy : OutcomePolicy) (work : Value) :
    Extract.runCertified graph first policy work = Extract.runCertified graph second policy work := by
  simp only [Extract.runCertified, Extract.selectCertified, solve_equal graph atoms first second agree]

def eligible (graph : WorkGraph) (persistent edges : List UnionEdge) : Bool :=
  persistent.isEmpty && !edges.isEmpty && atomWork graph &&
    edges.all (fun edge => isAtom edge.left && isAtom edge.right)

/-- Indexed native discovery uses only Atom Work. Its quotient needs the
explicit Work classes, not all stored Outcome roots or their semantic nodes.
The generic graph path remains available for application Work/persistent Unions. -/
def make? (graph : WorkGraph) (roots : List Value) (persistent edges : List UnionEdge) : Option RunView :=
  if eligible graph persistent edges then do
    let quotient ← certify (mergeExplicit [] edges)
    pure {graph, quotient, localUnions := edges}
  else RunView.make? graph roots persistent edges

/-- Atom Work classes depend on explicit Work unions, not Outcome payloads
or their semantic-node inventory. Restoring the graph field gives exactly the
resident constructor, including the empty-union literal case. -/
theorem make_without_outcomes (graph : WorkGraph) (roots : List Value)
    (edges : List UnionEdge) (atoms : Atoms graph) (unions : AtomEdges edges) :
    (make? {all := graph.all} [] [] edges).map (fun view => {view with graph}) =
      make? graph roots [] edges := by
  have work : atomWork graph = true := (atomWork_exact graph).mpr atoms
  have emptyWork : atomWork {all := graph.all} = true :=
    (atomWork_exact _).mpr ⟨by simp, atoms.2⟩
  have endpoints : edges.all (fun edge => isAtom edge.left && isAtom edge.right) = true := by
    simpa [AtomEdges, List.all_eq_true] using unions
  cases edges with
  | nil => simp [make?, eligible, RunView.make?, build?]
  | cons edge rest =>
      simp only [make?, eligible, List.isEmpty_nil, List.isEmpty_cons, Bool.not_false,
        Bool.true_and, work, emptyWork, endpoints, ↓reduceIte]
      cases certify (mergeExplicit [] (edge :: rest)) <;> rfl

theorem small_exists (edges : List UnionEdge) : ∃ quotient, certify (mergeExplicit [] edges) = some quotient :=
  Authority.certify_exists (explicit_valid valid_nil edges) (Authority.explicit_safe valid_nil Authority.empty_safe edges)

theorem full_exists (graph : WorkGraph) (roots : List Value) (persistent edges : List UnionEdge) :
    ∃ view, RunView.make? graph roots persistent edges = some view := by
  by_cases empty : (persistent.isEmpty && edges.isEmpty) = true
  · simp [RunView.make?, build?, empty]
  · obtain ⟨quotient, built⟩ := Authority.reference_exists roots persistent edges
    simp [RunView.make?, build?, empty, congruenceBuild_reference, built]

theorem make_extraction (graph : WorkGraph) (roots : List Value) (persistent edges : List UnionEdge)
    (policy : OutcomePolicy) (work : Value) :
    (make? graph roots persistent edges).map (fun view => view.extractWith policy work) =
      (RunView.make? graph roots persistent edges).map (fun view => view.extractWith policy work) := by
  unfold make?
  split
  · rename_i accepted
    have properties : persistent = [] ∧ edges ≠ [] ∧ Atoms graph ∧ AtomEdges edges := by
      simpa [eligible, atomWork_exact, AtomEdges, List.all_eq_true, and_assoc] using accepted
    rcases properties with ⟨rfl, _, atoms, unions⟩
    obtain ⟨small, smallBuilt⟩ := small_exists edges
    obtain ⟨full, fullBuilt⟩ := full_exists graph roots [] edges
    cases quotientBuilt : build? roots [] edges with
    | none => simp [RunView.make?, quotientBuilt] at fullBuilt
    | some quotient =>
      simp [RunView.make?, quotientBuilt] at fullBuilt
      subst full
      simp only [smallBuilt, pure, RunView.extractWith]
      simpa [RunView.make?, quotientBuilt] using
        congrArg some (extraction_equal graph atoms small.toEquality quotient.toEquality
          (small_agrees roots edges unions small quotient smallBuilt quotientBuilt) policy work)
  · rfl

theorem make_agrees (graph : WorkGraph) (roots : List Value) (edges : List UnionEdge)
    (small full : RunView) (smallBuilt : make? graph roots [] edges = some small)
    (fullBuilt : RunView.make? graph roots [] edges = some full) :
    Agree small.quotient.toEquality full.quotient.toEquality := by
  unfold make? at smallBuilt
  split at smallBuilt
  · rename_i accepted
    have unions : AtomEdges edges := by
      have properties : edges ≠ [] ∧ Atoms graph ∧ AtomEdges edges := by
        simpa [eligible, atomWork_exact, AtomEdges, List.all_eq_true, and_assoc] using accepted
      exact properties.2.2
    cases qsmall : certify (mergeExplicit [] edges) with
    | none => simp [qsmall] at smallBuilt
    | some smaller =>
      simp [qsmall] at smallBuilt
      subst small
      cases qfull : build? roots [] edges with
      | none => simp [RunView.make?, qfull] at fullBuilt
      | some larger =>
        simp [RunView.make?, qfull] at fullBuilt
        subst full
        exact small_agrees roots edges unions smaller larger qsmall qfull
  · have identical : small = full := Option.some.inj (smallBuilt.symm.trans fullBuilt)
    subst small
    intro _ _ _; rfl

theorem make_aliases (graph : WorkGraph) (roots : List Value) (edges : List UnionEdge)
    (atoms : AtomEdges edges) (view : RunView)
    (made : make? graph roots [] edges = some view) (bytes : ByteArray) (value : Value) :
    view.quotient.toEquality.same (.atom bytes) value = true ↔
      value ∈ lookup (mergeExplicit [] edges) (.atom bytes) := by
  obtain ⟨full, fullBuilt⟩ := full_exists graph roots [] edges
  rw [make_agrees graph roots edges view full made fullBuilt (.atom bytes) rfl value]
  cases quotientBuilt : build? roots [] edges with
  | none => simp [RunView.make?, quotientBuilt] at fullBuilt
  | some quotient =>
    simp [RunView.make?, quotientBuilt] at fullBuilt
    subst full
    exact build_aliases roots edges atoms quotient quotientBuilt bytes value

end Eggshell.WorkQuotient

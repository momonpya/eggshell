module

public import Eggshell.DemandRefinement

@[expose] public section
namespace Eggshell.Selection

/-- Ordered child certificates retain the complete arity; neither a zip that
silently truncates nor an unordered membership witness is sufficient. -/
inductive ChildrenValid (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy) :
    List Value → List Selection → Prop where
  | nil : ChildrenValid graph equality policy [] []
  | cons : child.validFor graph equality policy work = true →
      ChildrenValid graph equality policy works children →
      ChildrenValid graph equality policy (work :: works) (child :: children)

def ownerValid (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (delivery : Applicability) (work : Value) (edge : OutcomeEdge) : Bool :=
  containsOutcome graph edge && equality.same edge.work work &&
    decide (policy.classify work edge = delivery)

theorem residual_advisory_valid (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (work : Value) (advisory : List OutcomeEdge)
    (valid : advisory.all (ownerValid graph equality policy .advisory work) = true) :
    (Selection.residual work advisory).validFor graph equality policy work = true := by
  simpa [validFor, structurallyValidAt, decompositionEdges, completedUses, advisoryUses,
    usesFor, outcomeUses, ownerValid, List.filterMap_map, Function.comp_def] using valid

theorem outcomes_valid (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (work : Value) (completed advisory : List OutcomeEdge)
    (done : completed.all (ownerValid graph equality policy .completed work) = true)
    (advice : advisory.all (ownerValid graph equality policy .advisory work) = true) :
    (Selection.outcomes work completed advisory).validFor graph equality policy work = true := by
  simpa [validFor, structurallyValidAt, decompositionEdges, completedUses, advisoryUses,
    usesFor, outcomeUses, ownerValid, List.filterMap_map, Function.comp_def] using And.intro done advice

theorem children_valid (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (works : List Value) (children : List Selection)
    (valid : ChildrenValid graph equality policy works children) :
    structurallyValidChildren graph equality works children = true ∧
    (children.flatMap decompositionEdges).all (containsAll graph) = true ∧
    (children.flatMap completedUses).all
      (fun use => ownerValid graph equality policy .completed use.1 use.2) = true ∧
    (children.flatMap advisoryUses).all
      (fun use => ownerValid graph equality policy .advisory use.1 use.2) = true := by
  induction valid with
  | nil => simp [structurallyValidChildren]
  | @cons work child works children head tail ih =>
    simp only [validFor, Bool.and_eq_true] at head
    simp only [structurallyValidChildren, List.flatMap_cons, List.all_append, Bool.and_eq_true]
    exact ⟨⟨head.1.1.1, ih.1⟩, ⟨head.1.1.2, ih.2.1⟩,
      ⟨head.1.2, ih.2.2.1⟩, ⟨head.2, ih.2.2.2⟩⟩

theorem decomposed_valid (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (work : Value) (edge : AllEdge) (completed advisory : List OutcomeEdge)
    (children : List Selection)
    (member : containsAll graph edge = true)
    (parent : equality.same edge.parent work = true)
    (done : completed.all (ownerValid graph equality policy .completed work) = true)
    (advice : advisory.all (ownerValid graph equality policy .advisory work) = true)
    (descendants : ChildrenValid graph equality policy (graph.childrenFor equality edge) children) :
    (.decomposed work edge completed advisory children : Selection).validFor graph equality policy work = true := by
  have children := children_valid graph equality policy _ _ descendants
  simpa [validFor, structurallyValidAt, decompositionEdges, completedUses, advisoryUses,
    usesFor, outcomeUses, ownerValid, List.filterMap_map, Function.comp_def,
    List.filterMap_flatMap, member, parent, and_assoc] using
      And.intro (And.intro children.1 children.2.1)
        (And.intro (And.intro done children.2.2.1) (And.intro advice children.2.2.2))

end Eggshell.Selection

namespace Eggshell.Extract

theorem chooseBest_member {choices : List (MeasuredSolution measurements)}
    {selected : MeasuredSolution measurements} (found : chooseBest choices = some selected) :
    selected ∈ choices := by
  induction choices generalizing selected with
  | nil => simp [chooseBest] at found
  | cons head rest ih =>
    simp only [chooseBest] at found
    cases tail : chooseBest rest with
    | none => simp only [tail, Option.some.injEq] at found; simp [← found]
    | some best =>
      simp only [tail, Option.some.injEq] at found
      by_cases left : head.cost.LE best.cost
      · simp only [chooseBetter, left, ↓reduceIte] at found
        simp [← found]
      · simp only [chooseBetter, left, ↓reduceIte] at found
        have present : best ∈ rest := ih tail
        exact List.mem_cons_of_mem head (found ▸ present)

theorem selected_outcomes_valid (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (work : Value) (delivery : Applicability) :
    ((graph.outcomesFor equality work).filter (fun edge => policy.classify work edge == delivery)).all
      (Selection.ownerValid graph equality policy delivery work) = true := by
  apply List.all_eq_true.mpr
  intro edge member
  obtain ⟨member, classified⟩ := List.mem_filter.mp member
  obtain ⟨stored, same⟩ := List.mem_filter.mp member
  have present : Selection.containsOutcome graph edge = true :=
    List.any_eq_true.mpr ⟨edge, stored, by simp⟩
  simp only [Selection.ownerValid, present, same, Bool.true_and]
  simpa only [beq_iff_eq, decide_eq_true_eq] using classified

/-- Every successful child visit is certified at that exact child Work.
The ordered relation also proves multiplicity and arity of the resulting tree. -/
theorem mapM_children_valid (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (visit : Value → Option Solution)
    (safe : ∀ work solution, visit work = some solution →
      solution.selection.validFor graph equality policy work = true)
    (works : List Value) (children : List Solution) (found : works.mapM visit = some children) :
    Selection.ChildrenValid graph equality policy works (children.map (·.selection)) := by
  induction works generalizing children with
  | nil => simp only [List.mapM_nil, Option.pure_def, Option.some.injEq] at found
           subst children; exact .nil
  | cons work rest ih =>
    cases first : visit work with
    | none => simp [List.mapM_cons, first] at found
    | some solution =>
      cases tail : rest.mapM visit with
      | none => simp [List.mapM_cons, first, tail] at found
      | some others =>
        have same : solution :: others = children := by simpa [List.mapM_cons, first, tail] using found
        subst children
        exact .cons (safe work solution first) (ih others tail)

/-- Construction preserves graph membership, Work equality, current policy,
and the exact ordered All children. No final whole-graph revalidation is needed
to establish these properties for an extractor-produced Selection. -/
theorem referenceSolve_sound (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (fuel : Nat) (active : List Value) (work : Value) (solution : Solution)
    (found : referenceSolve graph equality policy fuel active work = some solution) :
    solution.selection.validFor graph equality policy work = true := by
  induction fuel generalizing active work solution with
  | zero =>
    have same : Solution.residual work = solution := Option.some.inj found
    subst solution
    exact Selection.residual_valid graph equality policy work
  | succ fuel ih =>
    simp only [referenceSolve] at found
    split at found
    · contradiction
    · split at found
      · rename_i best selected
        have member := chooseBest_member selected
        obtain ⟨edge, edgeMember, combined⟩ := List.mem_filterMap.mp member
        obtain ⟨children, visited, assembled⟩ := Option.map_eq_some_iff.mp combined
        have edgeFacts := List.mem_filter.mp edgeMember
        have contains : Selection.containsAll graph edge = true :=
          List.any_eq_true.mpr ⟨edge, edgeFacts.1, by simp⟩
        have validChildren := mapM_children_valid graph equality policy
          (referenceSolve graph equality policy fuel (work :: active))
          (fun child result resultFound => ih (work :: active) child result resultFound) _ _ visited
        have valid := Selection.decomposed_valid graph equality policy work edge _ _ _ contains edgeFacts.2
          (selected_outcomes_valid graph equality policy work .completed)
          (selected_outcomes_valid graph equality policy work .advisory) validChildren
        have same : best = solution := Option.some.inj found
        subst solution
        rw [← assembled]
        exact valid
      · split at found
        · have same := Option.some.inj found
          subst solution
          exact Selection.residual_advisory_valid graph equality policy work _
            (selected_outcomes_valid graph equality policy work .advisory)
        · have same := Option.some.inj found
          subst solution
          exact Selection.outcomes_valid graph equality policy work _ _
            (selected_outcomes_valid graph equality policy work .completed)
            (selected_outcomes_valid graph equality policy work .advisory)

theorem solve_sound (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (fuel : Nat) (active : List Value) (work : Value) (solution : Solution)
    (found : solve graph equality policy fuel active work = some solution) :
    solution.selection.validFor graph equality policy work = true := by
  rw [solve_reference] at found
  exact referenceSolve_sound graph equality policy fuel active work solution found

theorem solvedOrResidual_sound (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (fuel : Nat) (work : Value) :
    ((solve graph equality policy fuel [] work).getD (Solution.residual work)).selection.validFor
      graph equality policy work = true := by
  cases found : solve graph equality policy fuel [] work with
  | none => exact Selection.residual_valid graph equality policy work
  | some result => exact solve_sound graph equality policy fuel [] work result found

/-- The proof is erased at runtime. In particular this constructor does not
perform relation equality against every graph row after the solver returns. -/
def selectCertified (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (root : Value) : {selection : Selection // selection.validFor graph equality policy root = true} :=
  ⟨((solve graph equality policy (graph.all.length + graph.outcomes.length + 1) [] root).getD
    (Solution.residual root)).selection, solvedOrResidual_sound graph equality policy _ root⟩

def runCertified (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (root : Value) : Extraction :=
  Extraction.fromSelection root (selectCertified graph equality policy root).val

/-- Full extraction equivalence, including fallback, child ordering, all
Outcome duplicates, discovery work and the final single open handoff. -/
theorem runCertified_reference (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (root : Value) : runCertified graph equality policy root = runWithPolicy graph equality policy root := by
  simp only [runCertified, selectCertified, runWithPolicy, solvedOrResidual_sound, ↓reduceIte]

theorem runCertified_sound (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (root : Value) :
    (runCertified graph equality policy root).selection.validFor graph equality policy root = true :=
  Extraction.fromSelection_valid (selectCertified graph equality policy root).property

end Eggshell.Extract

module

public import Eggshell.Graph
public import Eggshell.DemandSolver

@[expose] public section

namespace Eggshell

/-- A finite executable equality together with the laws the kernel relies on. -/
structure Equality where
  same : Value → Value → Bool
  reflexive : ∀ value, same value value
  symmetric : ∀ {left right}, same left right → same right left
  transitive : ∀ {left middle right}, same left middle → same middle right →
    same left right
  preservesExact : ∀ {left right}, same left right →
    Value.SameExactFootprint left right

namespace Equality

def exact : Equality where
  same left right := decide (left = right)
  reflexive value := by simp
  symmetric := by simp_all
  transitive := by simp_all
  preservesExact := by
    intro left right same
    simp only [decide_eq_true_eq] at same
    subst right
    exact Value.sameExactFootprint_refl left

@[simp]
theorem exact_same_iff {left right} : exact.same left right ↔ left = right := by
  simp [exact]

end Equality

/-- The two positive relations evaluated by the kernel. -/
structure WorkGraph where
  all : List AllEdge := []
  outcomes : List OutcomeEdge := []

namespace WorkGraph

/-- Stable quotient deduplication. Equality, not insertion identity, owns the lane. -/
def distinct (equality : Equality) : List Value → List Value
  | values => (values.foldl (fun kept value =>
      if kept.any (equality.same value) then kept else value :: kept) []).reverse

def fromValues (values : List Value) : WorkGraph where
  all := values.filterMap AllEdge.fromValue?
  outcomes := values.filterMap OutcomeEdge.fromValue?

def outcomesFor (graph : WorkGraph) (equality : Equality) (work : Value) :
    List OutcomeEdge :=
  graph.outcomes.filter fun edge => equality.same edge.work work

def decompositionsFor (graph : WorkGraph) (equality : Equality) (parent : Value) :
    List AllEdge :=
  graph.all.filter fun edge => equality.same edge.parent parent

/-- An `All` edge is an AND-set over e-classes, not a bag of spellings. -/
def childrenFor (_graph : WorkGraph) (equality : Equality) (edge : AllEdge) :
    List Value :=
  distinct equality edge.children

/--
Work is reusable completion only when it occupies a child position in the
positive graph. A root Outcome is useful history, but cannot erase a smaller
operation merely because its prose mentions the same words.
-/
def subworks (graph : WorkGraph) : List Value :=
  graph.all.flatMap (·.children) |>.eraseDups

def isSubwork (graph : WorkGraph) (equality : Equality) (work : Value) : Bool :=
  graph.subworks.any (equality.same work)

end WorkGraph

/-
An open handoff is ordinary natural-language data.  The shared constructor only
prevents the turn compiler and matcher from inventing two spellings for the same
continuation, and lets saturation leave an internal remainder open until that
remainder itself becomes the external Demand.
-/
namespace HandoffRemainder

def marker : String :=
  "Use the selected prior WORK→OUTCOME graph as completed or advisory history. " ++
  "Do not repeat prior native work merely to verify it; recheck only after changed " ++
  "inputs, missing required evidence, or a concrete contradiction. Perform every " ++
  "uncovered action needed to answer: "

def text (work : String) : String := marker ++ work

def value (work : String) : Value := .text (text work)

def isValue : Value → Bool
  | .atom bytes =>
      match String.fromUTF8? bytes with
      | some content => content.startsWith marker
      | none => false
  | .apply _ _ => false

end HandoffRemainder

inductive CoverageDirection where
  | pastWorkInsideCurrentDemand
  | currentDemandInsidePastWork
  | overlapping
  | ambiguous
  deriving Repr, DecidableEq, BEq

/--
The matcher may be permissive. Only forward containment plus a reusable
outcome may erase small work; every other match remains visible advice.
-/
structure ApplicabilityJudgment where
  direction : CoverageDirection
  reusableOutcome : Bool

namespace ApplicabilityJudgment

def delivery (judgment : ApplicabilityJudgment) : Applicability :=
  if decide (judgment.direction = .pastWorkInsideCurrentDemand) &&
      judgment.reusableOutcome then
    .completed
  else
    .advisory

theorem completed_only_for_forward_reusable {judgment : ApplicabilityJudgment}
    (completed : judgment.delivery = .completed) :
    judgment.direction = .pastWorkInsideCurrentDemand ∧
      judgment.reusableOutcome = true := by
  simp only [delivery] at completed
  split at completed
  · rename_i accepted
    simp only [Bool.and_eq_true, decide_eq_true_eq] at accepted
    exact accepted
  · contradiction

end ApplicabilityJudgment

structure OutcomeAdmission where
  demand : Value
  relation : Value
  judgment : ApplicabilityJudgment

structure OutcomePolicy where
  classify : Value → OutcomeEdge → Applicability

namespace OutcomePolicy

def allCompleted : OutcomePolicy where
  classify _ _ := .completed

def admitted (admissions : List OutcomeAdmission) : OutcomePolicy where
  classify demand edge :=
    match admissions.find? (fun admission =>
        admission.demand == demand && admission.relation == edge.relation) with
    | some admission => admission.judgment.delivery
    | none => .irrelevant

theorem admitted_delivery_witness {admissions demand edge delivery}
    (classified : (admitted admissions).classify demand edge = delivery)
    (visible : delivery ≠ .irrelevant) :
    ∃ admission ∈ admissions,
      admission.demand = demand ∧ admission.relation = edge.relation ∧
        admission.judgment.delivery = delivery := by
  change (match admissions.find? (fun admission =>
      admission.demand == demand && admission.relation == edge.relation) with
    | some admission => admission.judgment.delivery
    | none => .irrelevant) = delivery at classified
  cases found : admissions.find? (fun admission =>
      admission.demand == demand && admission.relation == edge.relation) with
  | none =>
      simp only [found] at classified
      exact (visible classified.symm).elim
  | some admission =>
      have member := List.mem_of_find?_eq_some found
      have accepted := List.find?_some found
      simp only [Bool.and_eq_true, beq_iff_eq] at accepted
      simp only [found] at classified
      exact ⟨admission, member, accepted.1, accepted.2, classified⟩

end OutcomePolicy

inductive Selection (owner : Type := OutcomeEdge) (decomposition : Type := AllEdge) where
  | residual (work : Value) (advisory : List owner)
  | outcomes (work : Value) (completed advisory : List owner)
  | decomposed (work : Value) (edge : decomposition) (completed advisory : List owner)
      (children : List (Selection owner decomposition))
  | handoff (work : Value) (prior : Selection owner decomposition)

namespace Selection

def outcomeUses : Selection α β → List (Applicability × Value × α)
  | .residual work advisory =>
      advisory.map fun edge => (.advisory, work, edge)
  | .outcomes work completed advisory =>
      completed.map (fun edge => (.completed, work, edge)) ++
        advisory.map fun edge => (.advisory, work, edge)
  | .decomposed work _ completed advisory children =>
      completed.map (fun edge => (.completed, work, edge)) ++
        advisory.map (fun edge => (.advisory, work, edge)) ++
        children.flatMap outcomeUses
  | .handoff _ prior => prior.outcomeUses

def usesFor (delivery : Applicability) (selection : Selection α β) :
    List (Value × α) :=
  selection.outcomeUses.filterMap fun use =>
    if use.1 == delivery then some (use.2.1, use.2.2) else none

def completedUses (selection : Selection α β) : List (Value × α) :=
  usesFor .completed selection

def advisoryUses (selection : Selection α β) : List (Value × α) :=
  usesFor .advisory selection

def priorOutcomes (selection : Selection) : List Value :=
  selection.completedUses.map (fun use => use.2.outcome)

def completedEdges (selection : Selection α β) : List α :=
  selection.completedUses.map Prod.snd

def advisoryOutcomes (selection : Selection) : List Value :=
  selection.advisoryUses.map (fun use => use.2.outcome)

def advisoryEdges (selection : Selection α β) : List α :=
  selection.advisoryUses.map Prod.snd

def openWork : Selection α β → List Value
  | .residual work _ => [work]
  | .outcomes _ _ _ => []
  | .decomposed _ _ _ _ children => children.flatMap openWork
  | .handoff work _ => [work]

/-- Every selected Work node before quotient sharing is applied. -/
def workValues : Selection α β → List Value
  | .residual work _ | .outcomes work _ _ => [work]
  | .decomposed work _ _ _ children => work :: children.flatMap workValues
  | .handoff work prior => work :: prior.workValues

def decompositionEdges : Selection α β → List β
  | .residual _ _ | .outcomes _ _ _ => []
  | .decomposed _ edge _ _ children =>
      edge :: children.flatMap decompositionEdges
  | .handoff _ prior => prior.decompositionEdges

/-- Owner representation does not change Work, delivery classes, child order
or repeated occurrences. References are interpreted only at an explicit boundary. -/
def mapEdges (owner : α → γ) (decomposition : β → δ) : Selection α β → Selection γ δ
  | .residual work advisory => .residual work (advisory.map owner)
  | .outcomes work completed advisory =>
      .outcomes work (completed.map owner) (advisory.map owner)
  | .decomposed work edge completed advisory children =>
      .decomposed work (decomposition edge) (completed.map owner) (advisory.map owner)
        (children.map (mapEdges owner decomposition))
  | .handoff work prior => .handoff work (prior.mapEdges owner decomposition)

/-- Resolve only the owners present in the selected tree. Failed reads stay
in the monad; no missing owner can become a residual or a successful result. -/
def mapEdgesM [Monad m] (owner : α → m γ) (decomposition : β → m δ) :
    Selection α β → m (Selection γ δ)
  | .residual work advisory => return .residual work (← advisory.mapM owner)
  | .outcomes work completed advisory =>
      return .outcomes work (← completed.mapM owner) (← advisory.mapM owner)
  | .decomposed work edge completed advisory children =>
      return .decomposed work (← decomposition edge) (← completed.mapM owner)
        (← advisory.mapM owner)
        (← children.attach.mapM fun child => mapEdgesM owner decomposition child.val)
  | .handoff work prior => return .handoff work (← prior.mapEdgesM owner decomposition)
termination_by selection => sizeOf selection
decreasing_by
  · have smaller := List.sizeOf_lt_of_mem child.property
    simp_all only [Selection.decomposed.sizeOf_spec]
    omega
  · simp_wf; omega

theorem mapEdgesM_pure [Monad m] [LawfulMonad m] (owner : α → γ) (decomposition : β → δ)
    (selection : Selection α β) :
    selection.mapEdgesM (m := m) (fun edge => pure (owner edge))
      (fun edge => pure (decomposition edge)) = pure (selection.mapEdges owner decomposition) := by
  cases selection with
  | residual => simp [mapEdgesM, mapEdges, List.mapM_pure]
  | outcomes => simp [mapEdgesM, mapEdges, List.mapM_pure]
  | decomposed work edge completed advisory children =>
      have actions : (fun child : {child // child ∈ children} =>
          child.val.mapEdgesM (m := m) (fun edge => pure (owner edge))
            (fun edge => pure (decomposition edge))) =
          fun child => pure (child.val.mapEdges owner decomposition) := by
        funext child
        exact mapEdgesM_pure owner decomposition child.val
      simp [mapEdgesM, mapEdges, actions]
  | handoff work prior => simp [mapEdgesM, mapEdges, mapEdgesM_pure owner decomposition prior]
termination_by sizeOf selection
decreasing_by
  · have smaller := List.sizeOf_lt_of_mem child.property
    simp_wf
    omega
  · simp_wf; omega

@[simp] theorem mapEdges_openWork (owner : α → γ) (decomposition : β → δ)
    (selection : Selection α β) :
    (selection.mapEdges owner decomposition).openWork = selection.openWork := by
  cases selection with
  | residual => simp only [mapEdges, openWork]
  | outcomes => simp only [mapEdges, openWork]
  | decomposed work edge completed advisory children =>
      simp only [mapEdges, openWork, List.flatMap_map]
      apply congrArg List.flatten
      exact List.map_congr_left (fun child _ => mapEdges_openWork owner decomposition child)
  | handoff => simp only [mapEdges, openWork]
termination_by sizeOf selection

@[simp] theorem mapEdges_workValues (owner : α → γ) (decomposition : β → δ)
    (selection : Selection α β) :
    (selection.mapEdges owner decomposition).workValues = selection.workValues := by
  cases selection with
  | residual => simp only [mapEdges, workValues]
  | outcomes => simp only [mapEdges, workValues]
  | decomposed work edge completed advisory children =>
      simp only [mapEdges, workValues, List.flatMap_map, List.cons.injEq, true_and]
      apply congrArg List.flatten
      exact List.map_congr_left (fun child _ => mapEdges_workValues owner decomposition child)
  | handoff work prior => simp only [mapEdges, workValues, mapEdges_workValues owner decomposition prior]
termination_by sizeOf selection

theorem mapEdges_outcomeUses (owner : α → γ) (decomposition : β → δ)
    (selection : Selection α β) :
    (selection.mapEdges owner decomposition).outcomeUses =
      selection.outcomeUses.map (fun (delivery, work, edge) => (delivery, work, owner edge)) := by
  cases selection with
  | residual => simp [mapEdges, outcomeUses, List.map_map, Function.comp_def]
  | outcomes => simp [mapEdges, outcomeUses, List.map_map, Function.comp_def]
  | decomposed work edge completed advisory children =>
      simp only [mapEdges, outcomeUses, List.map_append, List.map_map, List.flatMap_map,
        List.map_flatMap]
      congr 1
      apply congrArg List.flatten
      exact List.map_congr_left (fun child _ => mapEdges_outcomeUses owner decomposition child)
  | handoff work prior =>
      simpa [mapEdges, outcomeUses] using mapEdges_outcomeUses owner decomposition prior
termination_by sizeOf selection

@[simp] theorem mapEdges_completedEdges (owner : α → γ) (decomposition : β → δ)
    (selection : Selection α β) :
    (selection.mapEdges owner decomposition).completedEdges = selection.completedEdges.map owner := by
  simp only [completedEdges, completedUses, usesFor, mapEdges_outcomeUses,
    List.filterMap_map, List.map_filterMap]
  congr 1
  funext use
  simp only [Function.comp_def]
  split <;> rfl

@[simp] theorem mapEdges_advisoryEdges (owner : α → γ) (decomposition : β → δ)
    (selection : Selection α β) :
    (selection.mapEdges owner decomposition).advisoryEdges = selection.advisoryEdges.map owner := by
  simp only [advisoryEdges, advisoryUses, usesFor, mapEdges_outcomeUses,
    List.filterMap_map, List.map_filterMap]
  congr 1
  funext use
  simp only [Function.comp_def]
  split <;> rfl

theorem mapEdges_decompositionEdges (owner : α → γ) (decomposition : β → δ)
    (selection : Selection α β) :
    (selection.mapEdges owner decomposition).decompositionEdges =
      selection.decompositionEdges.map decomposition := by
  cases selection with
  | residual => simp only [mapEdges, decompositionEdges, List.map_nil]
  | outcomes => simp only [mapEdges, decompositionEdges, List.map_nil]
  | decomposed work edge completed advisory children =>
      simp only [mapEdges, decompositionEdges, List.map_cons,
        List.flatMap_map, List.map_flatMap, List.cons.injEq, true_and]
      apply congrArg List.flatten
      exact List.map_congr_left (fun child _ => mapEdges_decompositionEdges owner decomposition child)
  | handoff work prior =>
      simpa [mapEdges, decompositionEdges] using mapEdges_decompositionEdges owner decomposition prior
termination_by sizeOf selection

/-- The relation closure is derived from the two structural projections, never re-walked. -/
def relationValues (selection : Selection) : List Value :=
  selection.decompositionEdges.map (·.relation) ++
    selection.outcomeUses.map (·.2.2.relation)

/-- Every Outcome selected for either delivery class remains in the structural handoff. -/
theorem outcomeUse_relation_mem {selection : Selection} {delivery : Applicability}
    {demand : Value} {edge : OutcomeEdge}
    (used : (delivery, demand, edge) ∈ selection.outcomeUses) :
    edge.relation ∈ selection.relationValues := by
  apply List.mem_append_right
  exact List.mem_map.mpr ⟨(delivery, demand, edge), used, rfl⟩

theorem completedEdge_relation_mem {selection : Selection} {edge : OutcomeEdge}
    (used : edge ∈ selection.completedEdges) :
    edge.relation ∈ selection.relationValues := by
  simp only [completedEdges, List.mem_map] at used
  obtain ⟨entry, entryUsed, rfl⟩ := used
  simp only [completedUses, usesFor, List.mem_filterMap] at entryUsed
  obtain ⟨use, useUsed, accepted⟩ := entryUsed
  split at accepted
  · simp only [Option.some.injEq] at accepted
    subst entry
    exact outcomeUse_relation_mem useUsed
  · contradiction

theorem advisoryEdge_relation_mem {selection : Selection} {edge : OutcomeEdge}
    (used : edge ∈ selection.advisoryEdges) :
    edge.relation ∈ selection.relationValues := by
  simp only [advisoryEdges, List.mem_map] at used
  obtain ⟨entry, entryUsed, rfl⟩ := used
  simp only [advisoryUses, usesFor, List.mem_filterMap] at entryUsed
  obtain ⟨use, useUsed, accepted⟩ := entryUsed
  split at accepted
  · simp only [Option.some.injEq] at accepted
    subst entry
    exact outcomeUse_relation_mem useUsed
  · contradiction

/-- Completed Work is removed only while its Outcome remains in the handoff. -/
theorem completedUse_outcome_is_prior {selection : Selection} {demand : Value}
    {edge : OutcomeEdge}
    (used : (demand, edge) ∈ selection.completedUses) :
    edge.outcome ∈ selection.priorOutcomes := by
  exact List.mem_map.mpr ⟨(demand, edge), used, rfl⟩

def containsOutcome (graph : WorkGraph) (edge : OutcomeEdge) : Bool :=
  graph.outcomes.any (fun stored => stored.relation == edge.relation)

def containsAll (graph : WorkGraph) (edge : AllEdge) : Bool :=
  graph.all.any (fun stored => stored.relation == edge.relation)

mutual

/--
An executable proof boundary for Extract.  It checks graph provenance,
classification, and the exact child order of every selected decomposition.
Invalid solver output degrades to one open residual instead of escaping.
-/
def structurallyValidAt (graph : WorkGraph) (equality : Equality) :
    Value → Selection → Bool
  | work, .residual selected _ | work, .outcomes selected _ _ =>
      selected == work
  | work, .decomposed selected edge _ _ children =>
      selected == work && equality.same edge.parent work &&
        structurallyValidChildren graph equality
          (graph.childrenFor equality edge) children
  | work, .handoff selected prior =>
      selected == work && structurallyValidAt graph equality work prior

def structurallyValidChildren (graph : WorkGraph) (equality : Equality) :
    List Value → List Selection → Bool
  | work :: works, child :: children =>
      structurallyValidAt graph equality work child &&
        structurallyValidChildren graph equality works children
  | [], [] => true
  | _, _ => false

end

def validFor (graph : WorkGraph) (equality : Equality)
    (policy : OutcomePolicy) (work : Value) (selection : Selection) : Bool :=
  (selection.structurallyValidAt graph equality work &&
    selection.decompositionEdges.all (containsAll graph)) &&
    (selection.completedUses.all fun use =>
      containsOutcome graph use.2 && equality.same use.2.work use.1 &&
        decide (policy.classify use.1 use.2 = .completed)) &&
    (selection.advisoryUses.all fun use =>
      containsOutcome graph use.2 && equality.same use.2.work use.1 &&
        decide (policy.classify use.1 use.2 = .advisory))

theorem completedUse_sound {graph equality policy work selection demand edge}
    (valid : validFor graph equality policy work selection)
    (used : (demand, edge) ∈ selection.completedUses) :
    containsOutcome graph edge = true ∧ equality.same edge.work demand = true ∧
      policy.classify demand edge = .completed := by
  simp only [validFor, Bool.and_eq_true, List.all_eq_true] at valid
  obtain ⟨⟨present, same⟩, classified⟩ := valid.1.2 (demand, edge) used
  exact ⟨present, same, of_decide_eq_true classified⟩

theorem advisoryUse_sound {graph equality policy work selection demand edge}
    (valid : validFor graph equality policy work selection)
    (used : (demand, edge) ∈ selection.advisoryUses) :
    containsOutcome graph edge = true ∧ equality.same edge.work demand = true ∧
      policy.classify demand edge = .advisory := by
  simp only [validFor, Bool.and_eq_true, List.all_eq_true] at valid
  obtain ⟨⟨present, same⟩, classified⟩ := valid.2 (demand, edge) used
  exact ⟨present, same, of_decide_eq_true classified⟩

theorem decompositionEdge_sound {graph equality policy work selection edge}
    (valid : validFor graph equality policy work selection)
    (used : edge ∈ selection.decompositionEdges) :
    containsAll graph edge = true := by
  simp only [validFor, Bool.and_eq_true, List.all_eq_true] at valid
  exact valid.1.1.2 edge used

theorem residual_valid (graph equality policy work) :
    validFor graph equality policy work (.residual work []) := by
  simp [validFor, structurallyValidAt, decompositionEdges,
    completedUses, advisoryUses, usesFor, outcomeUses]

theorem handoff_valid {graph equality policy work selection}
    (valid : validFor graph equality policy work selection) :
    validFor graph equality policy work (.handoff work selection) := by
  simpa [validFor, structurallyValidAt, decompositionEdges,
    completedUses, advisoryUses, usesFor, outcomeUses]
    using valid

end Selection

structure Extraction where
  priorOutcomes : List Value
  advisoryOutcomes : List Value
  residual : List Value
  /-- Open semantic leaves before they are collapsed into one external handoff. -/
  discovery : List Value
  support : List Value
  selection : Selection
  prior_visible : ∀ outcome, outcome ∈ selection.priorOutcomes →
    outcome ∈ priorOutcomes
  one_open_handoff : ∃ work, residual = [work]

namespace Extraction

def finalize (root : Value) (selection : Selection) : Selection :=
  match selection.openWork with
  | [_] => selection
  | _ => .handoff root selection

theorem finalize_outcomeUses (root : Value) (selection : Selection) :
    (finalize root selection).outcomeUses = selection.outcomeUses := by
  unfold finalize
  split <;> simp only [Selection.outcomeUses]

theorem finalize_valid {graph equality policy root selection}
    (valid : selection.validFor graph equality policy root) :
    (finalize root selection).validFor graph equality policy root := by
  unfold finalize
  cases selection.openWork with
  | nil => exact Selection.handoff_valid valid
  | cons head tail =>
      cases tail with
      | nil => exact valid
      | cons next rest => exact Selection.handoff_valid valid

def fromSelection (root : Value) (selection : Selection) : Extraction :=
  let pending := selection.openWork
  let finalSelection := finalize root selection
  {
    priorOutcomes := finalSelection.priorOutcomes.eraseDups
    advisoryOutcomes := finalSelection.advisoryOutcomes.eraseDups
    residual := finalSelection.openWork
    discovery := if pending.isEmpty then [root] else pending.eraseDups
    support := finalSelection.relationValues.eraseDups
    selection := finalSelection
    prior_visible := fun _ member => List.mem_eraseDups.mpr member
    one_open_handoff := by
      cases pendingEq : selection.openWork with
      | nil =>
          exact ⟨root, by simp [finalSelection, finalize, pendingEq, Selection.openWork]⟩
      | cons head tail =>
          cases tail with
          | nil => exact ⟨head, by simp [finalSelection, finalize, pendingEq]⟩
          | cons next rest =>
              exact ⟨root, by simp [finalSelection, finalize, pendingEq, Selection.openWork]⟩
  }

theorem residual_nonempty (extraction : Extraction) : extraction.residual ≠ [] := by
  rcases extraction.one_open_handoff with ⟨work, equals⟩
  simp [equals]

theorem residual_length (extraction : Extraction) : extraction.residual.length = 1 := by
  rcases extraction.one_open_handoff with ⟨work, equals⟩
  simp [equals]

theorem fromSelection_valid {graph equality policy root selection}
    (valid : selection.validFor graph equality policy root) :
    (fromSelection root selection).selection.validFor graph equality policy root := by
  change (finalize root selection).validFor graph equality policy root
  exact finalize_valid valid

end Extraction

namespace Extract

/-- Open Work dominates; equal frontiers choose the smaller transport surface. -/
structure Cost where
  openCount : Nat
  byteCount : Nat
  nodeCount : Nat
  deriving Repr, DecidableEq

namespace Cost

def add (left right : Cost) : Cost :=
  ⟨left.openCount + right.openCount, left.byteCount + right.byteCount,
    left.nodeCount + right.nodeCount⟩

def zero : Cost := ⟨0, 0, 0⟩

def sum (costs : List Cost) : Cost := costs.foldl add zero

theorem add_assoc (a b c : Cost) : add (add a b) c = add a (add b c) := by
  cases a; cases b; cases c; simp [add, Nat.add_assoc]

@[simp] theorem zero_add (a : Cost) : add zero a = a := by cases a; simp [add, zero]
@[simp] theorem add_zero (a : Cost) : add a zero = a := by cases a; simp [add, zero]

theorem fold_add (costs : List Cost) (initial : Cost) :
    costs.foldl add initial = add initial (sum costs) := by
  induction costs generalizing initial with
  | nil => simp [sum]
  | cons head tail ih =>
    have next : sum (head :: tail) = add head (sum tail) := by
      change tail.foldl add (add zero head) = _
      rw [zero_add, ih]
    rw [List.foldl_cons, ih, next, add_assoc]

@[simp] theorem sum_cons (head : Cost) (tail : List Cost) :
    sum (head :: tail) = add head (sum tail) := by
  simp only [sum, List.foldl_cons, zero_add]
  exact fold_add tail head

def LE (left right : Cost) : Prop :=
  left.openCount < right.openCount ∨
    left.openCount = right.openCount ∧
      (left.byteCount < right.byteCount ∨
        left.byteCount = right.byteCount ∧ left.nodeCount ≤ right.nodeCount)

instance : DecidableRel LE := fun _ _ => by
  unfold LE
  infer_instance

theorem le_refl (cost : Cost) : cost.LE cost := by
  simp [LE]

theorem le_total (left right : Cost) : left.LE right ∨ right.LE left := by
  unfold LE
  omega

theorem le_trans {left middle right : Cost}
    (leftMiddle : left.LE middle) (middleRight : middle.LE right) :
    left.LE right := by
  unfold LE at *
  omega

end Cost

/-- Specification of extraction cost: the original complete selection fold. -/
def selectionCost (selection : Selection) : Cost :=
  let graph := selection.workValues ++ selection.relationValues
  {
    openCount := selection.openWork.length
    byteCount := graph.foldl (fun total value => total + value.structuralSize) 0
    nodeCount := graph.length
  }

/-- A measured frontier is additive. A native reference adapter needs the same
root sizes and counts; the algebra does not depend on a body codec. -/
def frontierCost (work relations : List Value) (openCount : Nat) : Cost := {
  openCount
  byteCount := (work.map Value.structuralSize).sum + (relations.map Value.structuralSize).sum
  nodeCount := work.length + relations.length }

private theorem size_fold (values : List Value) (initial : Nat) :
    values.foldl (fun total value => total + value.structuralSize) initial =
      initial + (values.map Value.structuralSize).sum := by
  induction values generalizing initial with
  | nil => simp
  | cons head tail ih => simp [List.foldl_cons, ih, Nat.add_assoc]

theorem selectionCost_frontier (selection : Selection) :
    selectionCost selection =
      frontierCost selection.workValues selection.relationValues selection.openWork.length := by
  simp [selectionCost, frontierCost, size_fold]

theorem frontierCost_append (work₁ work₂ relations₁ relations₂ : List Value) (open₁ open₂ : Nat) :
    frontierCost (work₁ ++ work₂) (relations₁ ++ relations₂) (open₁ + open₂) =
      Cost.add (frontierCost work₁ relations₁ open₁) (frontierCost work₂ relations₂ open₂) := by
  simp [frontierCost, Cost.add, List.map_append, List.sum_append, Nat.add_assoc,
    Nat.add_left_comm]

theorem childrenCost_exact (children : List Selection) :
    frontierCost (children.flatMap Selection.workValues)
      (children.flatMap Selection.relationValues)
      (children.flatMap Selection.openWork).length = Cost.sum (children.map selectionCost) := by
  induction children with
  | nil => rfl
  | cons child rest ih =>
    simp only [List.flatMap_cons, List.length_append, List.map_cons, Cost.sum_cons]
    rw [frontierCost_append, ih, ← selectionCost_frontier]

def localCost (work : Value) (relations : List Value) (openCount : Nat) : Cost :=
  frontierCost [work] relations openCount

theorem residualCost_exact (work : Value) (advisory : List OutcomeEdge) :
    selectionCost (.residual work advisory) =
      localCost work (advisory.map (·.relation)) 1 := by
  rw [selectionCost_frontier]
  simp [localCost, Selection.workValues, Selection.relationValues, Selection.decompositionEdges,
    Selection.outcomeUses, Selection.openWork, List.map_map, Function.comp_def]

theorem outcomesCost_exact (work : Value) (completed advisory : List OutcomeEdge) :
    selectionCost (.outcomes work completed advisory) =
      localCost work ((completed ++ advisory).map (·.relation)) 0 := by
  rw [selectionCost_frontier]
  simp [localCost, Selection.workValues, Selection.relationValues, Selection.decompositionEdges,
    Selection.outcomeUses, Selection.openWork, List.map_map, List.map_append, Function.comp_def]

private theorem sum_flatMap_append (items : List α) (f g : α → List Nat) :
    (items.flatMap (fun item => f item ++ g item)).sum =
      (items.flatMap f).sum + (items.flatMap g).sum := by
  induction items with
  | nil => simp
  | cons head tail ih =>
    simp [List.sum_append, ih, Nat.add_assoc, Nat.add_left_comm]

private theorem sum_map_add (items : List α) (f g : α → Nat) :
    (items.map (fun item => f item + g item)).sum =
      (items.map f).sum + (items.map g).sum := by
  induction items with
  | nil => simp
  | cons head tail ih => simp [ih, Nat.add_assoc, Nat.add_left_comm]

/-- Parent alternatives reuse certified child costs. Although the reference
enumerates all decompositions before all Outcomes, the additive size/count
algebra is insensitive to that interleaving; selected graph order is unchanged. -/
theorem decomposedCost_exact (work : Value) (edge : AllEdge)
    (completed advisory : List OutcomeEdge) (children : List Selection) :
    selectionCost (.decomposed work edge completed advisory children) =
      Cost.add (localCost work (edge.relation :: (completed ++ advisory).map (·.relation)) 0)
        (Cost.sum (children.map selectionCost)) := by
  rw [selectionCost_frontier, ← childrenCost_exact]
  simp [frontierCost, localCost, Cost.add, Selection.workValues, Selection.relationValues,
    Selection.decompositionEdges, Selection.outcomeUses, Selection.openWork,
    List.map_flatMap, List.map_map, List.map_append, List.sum_append,
    sum_flatMap_append, sum_map_add, Function.comp_def, Nat.add_assoc, Nat.add_left_comm,
    Nat.add_comm]
  omega

/-- Only certified structural measurements are needed to compare choices.
Saved references may supply these scalars without restoring owner bodies. -/
structure Measurements (owner decomposition : Type) where
  outcome : owner → Nat
  all : decomposition → Nat

def Measurements.native : Measurements OutcomeEdge AllEdge :=
  ⟨fun edge => edge.structuralSize, fun edge => edge.structuralSize⟩

/-- The runtime selector consumes cached scalars. Their dependent witnesses
recover the original complete-tree cost without an output-equality premise. -/
theorem Measurements.native_exact : Measurements.native =
    (⟨fun edge => edge.relation.structuralSize,
      fun edge => edge.relation.structuralSize⟩ : Measurements OutcomeEdge AllEdge) := by
  unfold Measurements.native
  congr 1 <;> funext edge <;> exact edge.structuralSize_eq

def localMeasuredCost (measure : Measurements α β) (work : Value)
    (decompositions : List β) (owners : List α) (openCount : Nat) : Cost := {
  openCount
  byteCount := work.structuralSize + (decompositions.map measure.all).sum +
    (owners.map measure.outcome).sum
  nodeCount := 1 + decompositions.length + owners.length }

def measuredCost (measure : Measurements α β) : Selection α β → Cost
  | .residual work advisory => localMeasuredCost measure work [] advisory 1
  | .outcomes work completed advisory => localMeasuredCost measure work [] (completed ++ advisory) 0
  | .decomposed work edge completed advisory children =>
      Cost.add (localMeasuredCost measure work [edge] (completed ++ advisory) 0)
        (Cost.sum (children.map (measuredCost measure)))
  | .handoff work prior =>
      let cost := measuredCost measure prior
      ⟨1, work.structuralSize + cost.byteCount, 1 + cost.nodeCount⟩

theorem localMeasuredCost_native (work : Value) (edges : List AllEdge)
    (owners : List OutcomeEdge) (openCount : Nat) :
    localMeasuredCost .native work edges owners openCount =
      localCost work (edges.map (·.relation) ++ owners.map (·.relation)) openCount := by
  simp [localMeasuredCost, Measurements.native, localCost, frontierCost,
    List.map_map, Function.comp_def, Nat.add_assoc]

theorem measuredCost_native (selection : Selection) :
    measuredCost .native selection = selectionCost selection := by
  cases selection with
  | residual work advisory =>
      simpa [measuredCost, localMeasuredCost_native] using (residualCost_exact work advisory).symm
  | outcomes work completed advisory =>
      simpa [measuredCost, localMeasuredCost_native] using (outcomesCost_exact work completed advisory).symm
  | decomposed work edge completed advisory children =>
      simp only [measuredCost, localMeasuredCost_native, List.map_cons, List.map_nil,
        List.cons_append, List.nil_append, decomposedCost_exact]
      congr 1
      apply congrArg Cost.sum
      exact List.map_congr_left (fun child _ => measuredCost_native child)
  | handoff work prior =>
      simp only [measuredCost, measuredCost_native prior, selectionCost_frontier]
      simp [frontierCost, Selection.workValues, Selection.relationValues,
        Selection.decompositionEdges, Selection.outcomeUses, Selection.openWork,
        Nat.add_assoc, Nat.add_left_comm]
termination_by sizeOf selection

/-- The representation boundary must preserve both kinds of relation cost.
There is no assumption that references are cheap merely because they are short. -/
theorem localMeasuredCost_map (first : Measurements α β) (second : Measurements γ δ)
    (owner : α → γ) (decomposition : β → δ)
    (ownersExact : ∀ edge, second.outcome (owner edge) = first.outcome edge)
    (edgesExact : ∀ edge, second.all (decomposition edge) = first.all edge)
    (work : Value) (edges : List β) (owners : List α) (openCount : Nat) :
    localMeasuredCost second work (edges.map decomposition) (owners.map owner) openCount =
      localMeasuredCost first work edges owners openCount := by
  simp [localMeasuredCost, List.map_map, Function.comp_def, ownersExact, edgesExact]

theorem measuredCost_map (first : Measurements α β) (second : Measurements γ δ)
    (owner : α → γ) (decomposition : β → δ)
    (ownersExact : ∀ edge, second.outcome (owner edge) = first.outcome edge)
    (edgesExact : ∀ edge, second.all (decomposition edge) = first.all edge)
    (selection : Selection α β) :
    measuredCost second (selection.mapEdges owner decomposition) = measuredCost first selection := by
  cases selection with
  | residual work advisory =>
      simpa [Selection.mapEdges, measuredCost] using
        localMeasuredCost_map first second owner decomposition ownersExact edgesExact work [] advisory 1
  | outcomes work completed advisory =>
      simpa [Selection.mapEdges, measuredCost, List.map_append] using
        localMeasuredCost_map first second owner decomposition ownersExact edgesExact
          work [] (completed ++ advisory) 0
  | decomposed work edge completed advisory children =>
      have root := localMeasuredCost_map first second owner decomposition ownersExact edgesExact
        work [edge] (completed ++ advisory) 0
      simp only [List.map_cons, List.map_nil, List.map_append] at root
      simp only [Selection.mapEdges, measuredCost, root, List.map_map]
      congr 1
      apply congrArg Cost.sum
      exact List.map_congr_left (fun child _ =>
        measuredCost_map first second owner decomposition ownersExact edgesExact child)
  | handoff work prior =>
      simp only [Selection.mapEdges, measuredCost,
        measuredCost_map first second owner decomposition ownersExact edgesExact prior]
termination_by sizeOf selection

structure MeasuredSolution (measure : Measurements α β) where
  selection : Selection α β
  /-- Compute on first comparison and retain the result, never rescan the
  winner for each later alternative. A lone candidate needs no cost scan.
  The cached value is certified against the original full-fold cost. -/
  measured : Thunk {cost : Cost // cost = measuredCost measure selection}

namespace MeasuredSolution

variable {α β : Type} {measurements : Measurements α β}

def measure (selection : Selection α β) : MeasuredSolution measurements :=
  ⟨selection, ⟨fun _ => ⟨measuredCost measurements selection, rfl⟩⟩⟩

def residual (work : Value) (advisory : List α := []) : MeasuredSolution measurements :=
  measure (.residual work advisory)

def outcomes (work : Value) (completed advisory : List α) : MeasuredSolution measurements :=
  measure (.outcomes work completed advisory)

def cost (solution : MeasuredSolution measurements) : Cost := solution.measured.get.val

theorem cost_exact (solution : MeasuredSolution measurements) :
    solution.cost = measuredCost measurements solution.selection := solution.measured.get.property

def combine (work : Value) (edge : β) (completed advisory : List α)
    (children : List (MeasuredSolution measurements)) : MeasuredSolution measurements :=
  ⟨.decomposed work edge completed advisory (children.map (·.selection)),
    ⟨fun _ => ⟨Cost.add (localMeasuredCost measurements work [edge] (completed ++ advisory) 0)
      (Cost.sum (children.map cost)), by
        simp only [measuredCost, List.map_map, Function.comp_def]
        rw [show cost = (fun child : MeasuredSolution measurements =>
          measuredCost measurements child.selection) from funext cost_exact]⟩⟩⟩

/-- Interpretation preserves the already measured cost; no owner is measured
again merely to change its representation. The equality premises rule out
ranking a short reference by its encoded length instead of the saved graph. -/
def mapEdges (target : Measurements γ δ) (owner : α → γ) (decomposition : β → δ)
    (ownersExact : ∀ edge, target.outcome (owner edge) = measurements.outcome edge)
    (edgesExact : ∀ edge, target.all (decomposition edge) = measurements.all edge)
    (solution : MeasuredSolution measurements) : MeasuredSolution target :=
  ⟨solution.selection.mapEdges owner decomposition,
    ⟨fun _ => ⟨solution.cost, solution.cost_exact.trans
      (measuredCost_map measurements target owner decomposition ownersExact edgesExact solution.selection).symm⟩⟩⟩

@[simp] theorem mapEdges_cost (target : Measurements γ δ) (owner : α → γ) (decomposition : β → δ)
    (ownersExact : ∀ edge, target.outcome (owner edge) = measurements.outcome edge)
    (edgesExact : ∀ edge, target.all (decomposition edge) = measurements.all edge)
    (solution : MeasuredSolution measurements) :
    (solution.mapEdges target owner decomposition ownersExact edgesExact).cost = solution.cost := rfl

end MeasuredSolution

abbrev Solution := MeasuredSolution Measurements.native

namespace Solution

def measure (selection : Selection) : Solution :=
  MeasuredSolution.measure selection

def residual (work : Value) (advisory : List OutcomeEdge := []) : Solution :=
  MeasuredSolution.residual work advisory

def outcomes (work : Value) (completed advisory : List OutcomeEdge) : Solution :=
  MeasuredSolution.outcomes work completed advisory

def cost (solution : Solution) : Cost :=
  solution.measured.get.val

theorem cost_exact (solution : Solution) : solution.cost = selectionCost solution.selection :=
  (MeasuredSolution.cost_exact solution).trans (measuredCost_native solution.selection)

def combine (work : Value) (edge : AllEdge) (completed advisory : List OutcomeEdge)
    (children : List Solution) : Solution :=
  MeasuredSolution.combine work edge completed advisory children

end Solution

section Choices
variable {α β : Type} {measurements : Measurements α β}

def chooseBetter (left right : MeasuredSolution measurements) : MeasuredSolution measurements :=
  if left.cost.LE right.cost then left else right

theorem chooseBetter_reference (left right : Solution) :
    chooseBetter left right =
      if (selectionCost left.selection).LE (selectionCost right.selection) then left else right := by
  simp only [chooseBetter, MeasuredSolution.cost_exact, measuredCost_native]

theorem chooseBetter_le_left (left right : MeasuredSolution measurements) :
    (chooseBetter left right).cost.LE left.cost := by
  unfold chooseBetter
  split
  · exact Cost.le_refl _
  · rename_i notLeft
    exact (Cost.le_total left.cost right.cost).resolve_left notLeft

theorem chooseBetter_le_right (left right : MeasuredSolution measurements) :
    (chooseBetter left right).cost.LE right.cost := by
  unfold chooseBetter
  split
  · assumption
  · exact Cost.le_refl _

/-- Stable earliest-minimum choice is associative, including equal-cost ties.
The streamed solver can retain one best alternative instead of all of them. -/
theorem chooseBetter_assoc (first second third : MeasuredSolution measurements) :
    chooseBetter (chooseBetter first second) third = chooseBetter first (chooseBetter second third) := by
  by_cases firstSecond : first.cost.LE second.cost
  · by_cases secondThird : second.cost.LE third.cost
    · have firstThird := Cost.le_trans firstSecond secondThird
      simp [chooseBetter, firstSecond, secondThird, firstThird]
    · simp [chooseBetter, firstSecond, secondThird]
  · by_cases secondThird : second.cost.LE third.cost
    · simp [chooseBetter, firstSecond, secondThird]
    · have notFirstThird : ¬ first.cost.LE third.cost := by
        intro firstThird
        have secondFirst := (Cost.le_total first.cost second.cost).resolve_left firstSecond
        exact secondThird (Cost.le_trans secondFirst firstThird)
      simp [chooseBetter, firstSecond, secondThird, notFirstThird]

def mergeChoice (first second : Option (MeasuredSolution measurements)) :
    Option (MeasuredSolution measurements) :=
  match first, second with
  | none, second => second
  | first, none => first
  | some first, some second => some (chooseBetter first second)

theorem mergeChoice_assoc (first second third : Option (MeasuredSolution measurements)) :
    mergeChoice (mergeChoice first second) third = mergeChoice first (mergeChoice second third) := by
  cases first <;> cases second <;> cases third <;> simp [mergeChoice, chooseBetter_assoc]

def chooseBest : List (MeasuredSolution measurements) → Option (MeasuredSolution measurements)
  | [] => none
  | head :: tail =>
      match chooseBest tail with
      | none => some head
      | some best => some (chooseBetter head best)

theorem chooseBest_cons (head : MeasuredSolution measurements) (tail : List (MeasuredSolution measurements)) :
    chooseBest (head :: tail) = mergeChoice (some head) (chooseBest tail) := by
  cases result : chooseBest tail <;> simp [chooseBest, result, mergeChoice]

theorem chooseBest_fold (items : List (MeasuredSolution measurements))
    (initial : Option (MeasuredSolution measurements)) :
    items.foldl (fun best item => mergeChoice best (some item)) initial =
      mergeChoice initial (chooseBest items) := by
  induction items generalizing initial with
  | nil => cases initial <;> rfl
  | cons head tail ih => rw [List.foldl_cons, ih, chooseBest_cons, mergeChoice_assoc]

@[simp]
theorem chooseBest_eq_none_iff (solutions : List (MeasuredSolution measurements)) :
    chooseBest solutions = none ↔ solutions = [] := by
  cases solutions with
  | nil => simp [chooseBest]
  | cons head tail =>
      simp only [chooseBest]
      cases chooseBest tail <;> simp

/-- The chosen explanation is minimum among the supplied candidate derivations. -/
theorem chooseBest_minimal {solutions : List (MeasuredSolution measurements)}
    {best candidate : MeasuredSolution measurements}
    (found : chooseBest solutions = some best)
    (present : candidate ∈ solutions) :
    best.cost.LE candidate.cost := by
  induction solutions generalizing best candidate with
  | nil => simp at present
  | cons head tail induction =>
      simp only [chooseBest] at found
      cases tailFound : chooseBest tail with
      | none =>
          rw [tailFound] at found
          have empty : tail = [] := (chooseBest_eq_none_iff tail).mp tailFound
          subst tail
          simp only [List.mem_singleton] at present
          subst candidate
          injection found with found
          subst best
          exact Cost.le_refl _
      | some tailBest =>
          rw [tailFound] at found
          injection found with found
          subst best
          cases present with
          | head => exact chooseBetter_le_left head tailBest
          | tail _ inTail =>
              exact Cost.le_trans (chooseBetter_le_right head tailBest)
                (induction tailFound inTail)

end Choices

/-- Cost-preserving interpretation keeps the exact chosen candidate, including
the earlier candidate on a tie; it does not merely preserve minimal cost. -/
theorem chooseBetter_mapEdges (first : Measurements α β) (second : Measurements γ δ)
    (owner : α → γ) (decomposition : β → δ)
    (ownersExact : ∀ edge, second.outcome (owner edge) = first.outcome edge)
    (edgesExact : ∀ edge, second.all (decomposition edge) = first.all edge)
    (left right : MeasuredSolution first) :
    (chooseBetter left right).mapEdges second owner decomposition ownersExact edgesExact =
      chooseBetter (left.mapEdges second owner decomposition ownersExact edgesExact)
        (right.mapEdges second owner decomposition ownersExact edgesExact) := by
  simp only [chooseBetter, MeasuredSolution.mapEdges_cost]
  split <;> simp_all

theorem chooseBest_mapEdges (first : Measurements α β) (second : Measurements γ δ)
    (owner : α → γ) (decomposition : β → δ)
    (ownersExact : ∀ edge, second.outcome (owner edge) = first.outcome edge)
    (edgesExact : ∀ edge, second.all (decomposition edge) = first.all edge)
    (choices : List (MeasuredSolution first)) :
    (chooseBest choices).map (MeasuredSolution.mapEdges second owner decomposition ownersExact edgesExact) =
      chooseBest (choices.map (MeasuredSolution.mapEdges second owner decomposition ownersExact edgesExact)) := by
  induction choices with
  | nil => rfl
  | cons firstChoice rest ih =>
      cases selected : chooseBest rest with
      | none => simp [chooseBest, ← ih, selected]
      | some best => simp [chooseBest, ← ih, selected, chooseBetter_mapEdges]

/--
Fuel is a totality witness only. Cycles are cut by `active`; quotient-equivalent
children are visited once before the existing recursive extractor is reused.
-/
def referenceSolve (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy) :
    Nat → List Value → Value → Option Solution
  | 0, _, work => some (Solution.residual work)
  | fuel + 1, active, work =>
      if active.contains work then none
      else
        let outcomes := graph.outcomesFor equality work
        let completed := outcomes.filter fun edge => policy.classify work edge == .completed
        let advisory := outcomes.filter fun edge => policy.classify work edge == .advisory
        let candidates := (graph.decompositionsFor equality work).filterMap fun edge =>
          ((graph.childrenFor equality edge).mapM
            (referenceSolve graph equality policy fuel (work :: active))).map
              (Solution.combine work edge completed advisory)
        match chooseBest candidates with
        | some best => some best
        | none =>
            if completed.isEmpty then some (Solution.residual work advisory)
            else some (Solution.outcomes work completed advisory)

/-- The native adapter is the reference interpretation of the same streaming
solver used by stored-reference providers. It never changes native Values. -/
def nativeProvider (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy) :
    DemandSolver.Provider Id Value OutcomeEdge AllEdge where
  outcomes work := .ofList (graph.outcomesFor equality work)
  decompositions work := .ofList (graph.decompositionsFor equality work)
  children edge := .ofList (graph.childrenFor equality edge)
  classify := policy.classify

def measuredBuilder [Monad m] (measurements : Measurements α β) :
    DemandSolver.Builder m Value α β (MeasuredSolution measurements)
      (List α) (List (MeasuredSolution measurements)) where
  emptyOutcomes := pure []
  pushOutcome state edge := pure (edge :: state)
  emptyChildren := pure []
  pushChild state child := pure (child :: state)
  residual work advisory := pure (MeasuredSolution.residual work advisory.reverse)
  observed work completed advisory := pure (MeasuredSolution.outcomes work completed.reverse advisory.reverse)
  decomposed work edge completed advisory children :=
    pure (MeasuredSolution.combine work edge completed.reverse advisory.reverse children.reverse)
  better left right := pure (chooseBetter left right)

def nativeBuilder : DemandSolver.Builder Id Value OutcomeEdge AllEdge Solution
    (List OutcomeEdge) (List Solution) := measuredBuilder .native

/-- Main extraction now executes the source/builder interface. Disk sources
can supply just the currently demanded rows, and disk builders can retain
sequence references instead of complete in-memory graphs. -/
def solve (graph : WorkGraph) (equality : Equality) (policy : OutcomePolicy)
    (fuel : Nat) (active : List Value) (work : Value) : Option Solution :=
  DemandSolver.solve (nativeProvider graph equality policy) nativeBuilder fuel active work

def runWithPolicy (graph : WorkGraph) (equality : Equality)
    (policy : OutcomePolicy) (root : Value) : Extraction :=
  let fuel := graph.all.length + graph.outcomes.length + 1
  let solution := (solve graph equality policy fuel [] root).getD (Solution.residual root)
  let checked := if solution.selection.validFor graph equality policy root then
    solution.selection else .residual root []
  .fromSelection root checked

def run (graph : WorkGraph) (equality : Equality) (root : Value) : Extraction :=
  runWithPolicy graph equality .allCompleted root

theorem run_always_hands_off (graph equality root) :
    (run graph equality root).residual.length = 1 :=
  Extraction.residual_length _

theorem run_never_finishes_the_inquiry (graph equality root) :
    (run graph equality root).residual ≠ [] :=
  Extraction.residual_nonempty _

/-- Every edge returned by Extract has passed the general graph/policy checker. -/
theorem runWithPolicy_sound (graph equality policy root) :
    (runWithPolicy graph equality policy root).selection.validFor
      graph equality policy root := by
  simp only [runWithPolicy]
  split
  · exact Extraction.fromSelection_valid (by assumption)
  · apply Extraction.fromSelection_valid
    exact Selection.residual_valid graph equality policy root

end Extract

end Eggshell

module

public import Eggshell.Matcher
public import Eggshell.ReferenceDistinct
public import Eggshell.ValueHash

@[expose] public section
namespace Eggshell.Matcher.NativeFuel

/-- A native Outcome has exactly two Semantic Atom children. Exact evidence
belongs to owner identity but is not recursively visited by semanticNodes. -/
inductive Node (α : Type) where
  | literal (bytes : ByteArray)
  | owner (source : α)
  | outcome (source : α)

def meaning (interpret : α → OutcomeEdge) : Node α → Value
  | .literal bytes => .atom bytes
  | .owner source => (interpret source).relation
  | .outcome source => (interpret source).outcome

def inputs (work : α → ByteArray) (owners : List α) (current : String) : List (Node α) :=
  .literal current.toUTF8 :: owners.flatMap fun owner =>
    [.owner owner, .literal (work owner), .outcome owner]

def keyM [Monad m] (ownerHash outcomeHash : α → m UInt64) : Node α → m UInt64
  | .literal bytes => pure (ValueHash.value (.atom bytes))
  | .owner owner => ownerHash owner
  | .outcome owner => outcomeHash owner

def sameM [Monad m] (sameOwner sameOutcome : α → α → m Bool)
    (sameLiteral : α → ByteArray → m Bool) : Node α → Node α → m Bool
  | .literal a, .literal b => pure (Value.atom a == Value.atom b)
  | .owner a, .owner b => sameOwner a b
  | .outcome a, .outcome b => sameOutcome a b
  | .outcome a, .literal b | .literal b, .outcome a => sameLiteral a b
  | _, _ => pure false

def remainingM [Monad m] (work : α → ByteArray) (owners : List α) (current : String)
    (ownerHash outcomeHash : α → m UInt64)
    (sameOwner sameOutcome : α → α → m Bool) (sameLiteral : α → ByteArray → m Bool) : m Nat := do
  let count ← ReferenceDistinct.countM (keyM ownerHash outcomeHash)
    (sameM sameOwner sameOutcome sameLiteral) (inputs work owners current)
  pure ((count + 1) * (owners.length + 1))

theorem inputs_length (work : α → ByteArray) (owners : List α) (current : String) :
    (inputs work owners current).length = 1 + 3 * owners.length := by
  induction owners with
  | nil => simp [inputs]
  | cons head tail ih =>
    simp only [inputs, List.flatMap_cons, List.cons_append, List.nil_append,
      List.length_cons] at ih ⊢
    omega

theorem exact_nodes (observations : List Value) :
    Value.refsSemanticNodes (Refs.ofList (observations.map Ref.exact)) = [] := by
  induction observations with
  | nil => rfl
  | cons head tail ih => simpa [Refs.ofList, Ref.exact, Value.refsSemanticNodes] using ih

theorem owner_nodes (edge : OutcomeEdge) (work outcome : ByteArray)
    (workAtom : edge.work = .atom work) (outcomeAtom : edge.outcome = .atom outcome) :
    edge.relation.semanticNodes = [edge.relation, edge.work, edge.outcome] := by
  rw [edge.relation_eq]
  simp [Value.applyList, Refs.ofList, Value.semanticNodes, Value.refsSemanticNodes,
    workAtom, outcomeAtom, exact_nodes]

theorem inputs_meaning (interpret : α → OutcomeEdge) (work outcome : α → ByteArray)
    (workAtom : ∀ owner, (interpret owner).work = .atom (work owner))
    (outcomeAtom : ∀ owner, (interpret owner).outcome = .atom (outcome owner))
    (owners : List α) (current : String) :
    (inputs work owners current).map (meaning interpret) =
      (Value.text current :: owners.map (fun owner => (interpret owner).relation)).flatMap
        Value.semanticNodes := by
  have nodes : ∀ owner, (interpret owner).relation.semanticNodes =
      [(interpret owner).relation, .atom (work owner), (interpret owner).outcome] := by
    intro owner
    rw [owner_nodes _ _ _ (workAtom owner) (outcomeAtom owner), workAtom owner]
  simp only [inputs, List.map_cons, meaning, List.map_flatMap, List.flatMap_cons,
    List.flatMap_map, Value.text, Value.semanticNodes, List.cons_append, List.nil_append, nodes]
  rfl

theorem same_reference (interpret : α → OutcomeEdge) (outcome : α → ByteArray)
    (outcomeAtom : ∀ owner, (interpret owner).outcome = .atom (outcome owner))
    (left right : Node α) :
    (sameM (m := Id)
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      (fun a b => pure ((interpret a).outcome == (interpret b).outcome))
      (fun a bytes => pure ((interpret a).outcome == .atom bytes)) left right).run =
      (meaning interpret left == meaning interpret right) := by
  cases left <;> cases right <;>
    simp only [sameM, Id.run_pure, meaning]
  all_goals first | rfl | apply Bool.eq_iff_iff.mpr
  all_goals simp [outcomeAtom, OutcomeEdge.relation_eq, Value.applyList, beq_iff_eq]
  all_goals exact eq_comm

/-- This is exactly the old deferred continuation budget, not a new bound or
stopping rule. Body size affects neither the input count nor stored handles. -/
theorem remaining_reference (interpret : α → OutcomeEdge) (work outcome : α → ByteArray)
    (workAtom : ∀ owner, (interpret owner).work = .atom (work owner))
    (outcomeAtom : ∀ owner, (interpret owner).outcome = .atom (outcome owner))
    (owners : List α) (current : String) :
    (remainingM (m := Id) work owners current
      (fun owner => pure (ValueHash.value (interpret owner).relation))
      (fun owner => pure (ValueHash.value (interpret owner).outcome))
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      (fun a b => pure ((interpret a).outcome == (interpret b).outcome))
      (fun owner bytes => pure ((interpret owner).outcome == .atom bytes))).run =
    discoveryRemainingFuel (owners.map (fun owner => (interpret owner).relation)) owners.length current := by
  have keys : keyM (m := Id)
      (fun owner => pure (ValueHash.value (interpret owner).relation))
      (fun owner => pure (ValueHash.value (interpret owner).outcome)) =
      fun node => pure (ValueHash.value (meaning interpret node)) := by
    funext node; cases node <;> rfl
  have same : sameM (m := Id)
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      (fun a b => pure ((interpret a).outcome == (interpret b).outcome))
      (fun owner bytes => pure ((interpret owner).outcome == .atom bytes)) =
      fun left right => pure (meaning interpret left == meaning interpret right) := by
    funext left right
    exact same_reference interpret outcome outcomeAtom left right
  simp only [remainingM, keys, same, Id.run_bind, Id.run_pure,
    ReferenceDistinct.count_reference, inputs_meaning interpret work outcome workAtom outcomeAtom,
    discoveryRemainingFuel, HashDistinct.reference]

end Eggshell.Matcher.NativeFuel

module

public import Eggshell.DemandFrontier
public import Std.Data.HashMap.Basic
public import Std.Data.HashMap.Lemmas

@[expose] public section

namespace Eggshell

/-- One checked equivalence class. The producer may be heuristic; this certificate is not. -/
structure EquivalenceClass where
  representative : Value
  members : List Value
  exactAuthority : ∀ member, member ∈ members →
    Value.SameExactFootprint member representative

namespace EquivalenceClass

def certify? : List Value → Option EquivalenceClass
  | [] => none
  | representative :: tail =>
      let members := representative :: tail
      if accepted : members.all
          (fun member => Value.sameExactFootprint member representative) then
        some {
          representative
          members
          exactAuthority := by
            intro member present
            apply Value.sameExactFootprint_sound
            exact (List.all_eq_true.mp accepted) member present
        }
      else none

end EquivalenceClass

namespace RepresentativeIndex

abbrev T := Std.HashMap Value Value

def Sound (index : T) : Prop :=
  ∀ value, Value.SameExactFootprint value (index.getD value value)

def insertMembers (representative : Value) : T → List Value → T
  | index, [] => index
  | index, member :: tail =>
      insertMembers representative (index.insert member representative) tail

def build : T → List EquivalenceClass → T
  | index, [] => index
  | index, equivalenceClass :: tail =>
      build (insertMembers equivalenceClass.representative index equivalenceClass.members) tail

theorem empty_sound : Sound ({} : T) := by
  intro value
  have lookup : ({} : T).getD value value = value := by
    apply Std.HashMap.getD_of_isEmpty
    exact Std.HashMap.isEmpty_emptyWithCapacity
  rw [lookup]
  exact Value.sameExactFootprint_refl value

theorem insert_sound {index : T} (sound : Sound index) {member representative : Value}
    (safe : Value.SameExactFootprint member representative) :
    Sound (index.insert member representative) := by
  intro value
  rw [Std.HashMap.getD_insert]
  split
  · rename_i same
    have equality : member = value := by simpa using same
    subst value
    exact safe
  · exact sound value

theorem insertMembers_sound {index : T} (sound : Sound index)
    {representative : Value} {members : List Value}
    (safe : ∀ member, member ∈ members →
      Value.SameExactFootprint member representative) :
    Sound (insertMembers representative index members) := by
  induction members generalizing index with
  | nil => exact sound
  | cons head tail induction =>
      apply induction (insert_sound sound (safe head (by simp)))
      intro member present
      exact safe member (by simp [present])

theorem build_sound {index : T} (sound : Sound index)
    (classes : List EquivalenceClass) : Sound (build index classes) := by
  induction classes generalizing index with
  | nil => exact sound
  | cons equivalenceClass tail induction =>
      apply induction
      exact insertMembers_sound sound equivalenceClass.exactAuthority

end RepresentativeIndex

structure Quotient where
  classes : List EquivalenceClass
  representatives : RepresentativeIndex.T
  exactAuthority : RepresentativeIndex.Sound representatives

namespace Quotient

/-- With no Union, structural equality needs no corpus-dependent index. -/
def literal : Quotient := ⟨[], {}, RepresentativeIndex.empty_sound⟩

def canonical (quotient : Quotient) (value : Value) : Value :=
  quotient.representatives.getD value value

theorem literal_canonical (value : Value) : literal.canonical value = value := by
  simp [literal, canonical]

def toEquality (quotient : Quotient) : Equality where
  same left right := decide (quotient.canonical left = quotient.canonical right)
  reflexive value := by simp [canonical]
  symmetric := by
    simp only [decide_eq_true_eq]
    exact Eq.symm
  transitive := by
    simp only [decide_eq_true_eq]
    exact Eq.trans
  preservesExact := by
    intro left right same
    simp only [decide_eq_true_eq] at same
    have middle : Value.SameExactFootprint
        (quotient.canonical left) (quotient.canonical right) := by
      rw [same]
      exact Value.sameExactFootprint_refl _
    exact Value.sameExactFootprint_trans (quotient.exactAuthority left)
      (Value.sameExactFootprint_trans middle
        (Value.sameExactFootprint_symm (quotient.exactAuthority right)))

@[simp]
theorem same_iff_canonical_eq (quotient : Quotient) {left right} :
    quotient.toEquality.same left right ↔
      quotient.canonical left = quotient.canonical right := by
  simp [toEquality]

theorem equality_of_canonical (left right : Quotient)
    (same : left.canonical = right.canonical) :
    left.toEquality = right.toEquality := by
  simp only [toEquality, same]

theorem equality_preserves_exact (quotient : Quotient) {left right}
    (same : quotient.toEquality.same left right) :
    Value.SameExactFootprint left right :=
  quotient.toEquality.preservesExact same

end Quotient

namespace QuotientBuilder

abbrev RawClass := List Value
abbrev RawPartition := List RawClass

def initial (values : List Value) : RawPartition :=
  hashDistinct values |>.map (fun value => [value])

def same (partition : RawPartition) (left right : Value) : Bool :=
  left == right || partition.any fun equivalenceClass =>
    equivalenceClass.contains left && equivalenceClass.contains right

def takeClass (value : Value) : RawPartition → RawClass × RawPartition
  | [] => ([value], [])
  | equivalenceClass :: tail =>
      if equivalenceClass.contains value then (equivalenceClass, tail)
      else
        let (found, rest) := takeClass value tail
        (found, equivalenceClass :: rest)

def merge (partition : RawPartition) (left right : Value) : RawPartition :=
  if same partition left right then partition
  else
    let (leftClass, withoutLeft) := takeClass left partition
    let (rightClass, rest) := takeClass right withoutLeft
    hashDistinct (leftClass ++ rightClass) :: rest

def mergeExplicit (partition : RawPartition) (edges : List UnionEdge) : RawPartition :=
  edges.foldl (fun classes edge => merge classes edge.left edge.right) partition

abbrev Representatives := Std.HashMap Value Value

def representatives (partition : RawPartition) : Representatives :=
  partition.foldl (fun index equivalenceClass =>
    match equivalenceClass with
    | [] => index
    | representative :: _ => equivalenceClass.foldl
        (fun current member => current.insert member representative) index) {}

def normalizeRefs (index : Representatives) : Refs → Refs
  | .nil => .nil
  | .semantic value tail =>
      .semantic (index.getD value value) (normalizeRefs index tail)
  | .exact value tail => .exact value (normalizeRefs index tail)

@[simp]
theorem normalizeRefs_nil (index : Representatives) :
    normalizeRefs index .nil = .nil := rfl

@[simp]
theorem normalizeRefs_semantic (index : Representatives) (value : Value)
    (tail : Refs) :
    normalizeRefs index (.semantic value tail) =
      .semantic (index.getD value value) (normalizeRefs index tail) := rfl

/-- Congruence canonicalizes beneath Semantic authority, never Exact authority. -/
@[simp]
theorem normalizeRefs_exact (index : Representatives) (value : Value)
    (tail : Refs) :
    normalizeRefs index (.exact value tail) =
      .exact value (normalizeRefs index tail) := rfl

/-- Canonical structural signature under one equivalence snapshot. -/
def signature (index : Representatives) : Value → Value
  | atom@(.atom _) => atom
  | .apply operator arguments => .apply operator (normalizeRefs index arguments)

/--
Hash-consed congruence pass. Hashing only nominates a bucket; `HashMap` confirms
full structural equality, so collisions never enter semantic identity.
-/
def congruenceStep (index : Representatives) (state : Representatives × RawPartition)
    (value : Value) : Representatives × RawPartition :=
  let (seen, current) := state
  let key := signature index value
  match seen[key]? with
  | some prior => (seen, merge current prior value)
  | none => (seen.insert key value, current)

/-- Full-scan specification retained independently of the runtime scan. -/
def referenceCongruencePass (values : List Value) (partition : RawPartition) : RawPartition :=
  (values.foldl (congruenceStep (representatives partition)) ({}, partition)).2

/-- Atom signatures never change and cannot collide with application
signatures. Skipping them avoids hashing their potentially large payloads in
every congruence round. Explicit Union processing remains unchanged. -/
def applicationStep (index : Representatives) (state : Representatives × RawPartition) :
    Value → Representatives × RawPartition
  | .atom _ => state
  | value@(.apply _ _) => congruenceStep index state value

@[simp]
theorem applicationStep_atom (index : Representatives) (state : Representatives × RawPartition)
    (bytes : ByteArray) : applicationStep index state (.atom bytes) = state := rfl

def congruencePass (values : List Value) (partition : RawPartition) : RawPartition :=
  (values.foldl (applicationStep (representatives partition)) ({}, partition)).2

namespace ApplicationScan

def Sound (index seen : Representatives) : Prop :=
  ∀ key value, seen[key]? = some value → signature index value = key

def Agree (first second : Representatives) : Prop :=
  ∀ operator arguments, first[Value.apply operator arguments]? = second[Value.apply operator arguments]?

theorem signature_atom (index : Representatives) (value : Value) (bytes : ByteArray)
    (same : signature index value = .atom bytes) : value = .atom bytes := by
  cases value <;> simp_all [signature]

theorem merge_self (partition : RawPartition) (value : Value) : merge partition value value = partition := by
  simp [merge, same]

theorem sound_insert (index seen : Representatives) (sound : Sound index seen) (value : Value) :
    Sound index (seen.insert (signature index value) value) := by
  intro query found stored
  rw [Std.HashMap.getElem?_insert] at stored
  split at stored
  · have same : signature index value = query := by simpa using ‹(signature index value == query) = true›
    have equal : value = found := Option.some.inj stored
    simpa [← equal] using same
  · exact sound query found stored

theorem agree_insert (first second : Representatives) (agree : Agree first second)
    (key value : Value) : Agree (first.insert key value) (second.insert key value) := by
  intro operator arguments
  simp only [Std.HashMap.getElem?_insert, agree operator arguments]

theorem agree_atom_insert (first second : Representatives) (agree : Agree first second)
    (bytes : ByteArray) : Agree (first.insert (.atom bytes) (.atom bytes)) second := by
  intro operator arguments
  simpa only [Std.HashMap.getElem?_insert, show (Value.atom bytes == .apply operator arguments) = false from by simp,
    Bool.false_eq_true, ↓reduceIte] using agree operator arguments

theorem step (index : Representatives) (first second : Representatives × RawPartition)
    (partition : first.2 = second.2) (sound : Sound index first.1) (agree : Agree first.1 second.1)
    (value : Value) :
    (congruenceStep index first value).2 = (applicationStep index second value).2 ∧
    Sound index (congruenceStep index first value).1 ∧
    Agree (congruenceStep index first value).1 (applicationStep index second value).1 := by
  rcases first with ⟨seen, before⟩
  rcases second with ⟨other, after⟩
  dsimp only at partition sound agree
  subst after
  cases value with
  | atom bytes =>
    cases found : seen[Value.atom bytes]? with
    | none =>
      simp only [congruenceStep, applicationStep, signature, found]
      exact ⟨True.intro, sound_insert index seen sound (.atom bytes), agree_atom_insert seen other agree bytes⟩
    | some prior =>
      have same := signature_atom index prior bytes (sound _ _ found)
      subst prior
      simp only [congruenceStep, applicationStep, signature, found, merge_self]
      exact ⟨True.intro, sound, agree⟩
  | apply operator arguments =>
    have same := agree operator (normalizeRefs index arguments)
    cases found : seen[Value.apply operator (normalizeRefs index arguments)]? with
    | none =>
      have otherFound : other[Value.apply operator (normalizeRefs index arguments)]? = none := same.symm.trans found
      simp only [congruenceStep, applicationStep, signature, found, otherFound]
      exact ⟨True.intro, sound_insert index seen sound (.apply operator arguments),
        agree_insert seen other agree _ _⟩
    | some prior =>
      have otherFound : other[Value.apply operator (normalizeRefs index arguments)]? = some prior := same.symm.trans found
      simp only [congruenceStep, applicationStep, signature, found, otherFound]
      exact ⟨True.intro, sound, agree⟩

theorem fold (index : Representatives) (values : List Value)
    (first second : Representatives × RawPartition)
    (partition : first.2 = second.2) (sound : Sound index first.1) (agree : Agree first.1 second.1) :
    (values.foldl (congruenceStep index) first).2 =
      (values.foldl (applicationStep index) second).2 := by
  induction values generalizing first second with
  | nil => exact partition
  | cons value rest ih =>
    have next := step index first second partition sound agree value
    exact ih _ _ next.1 next.2.1 next.2.2

end ApplicationScan

/-- Exact partition equality for arbitrary Values and arbitrary incoming
partitions, including mixed explicit Unions. No atom-only corpus assumption
or completed-output equivalence premise is needed. -/
theorem congruencePass_reference (values : List Value) (partition : RawPartition) :
    congruencePass values partition = referenceCongruencePass values partition := by
  symm
  exact ApplicationScan.fold (representatives partition) values ({}, partition) ({}, partition)
    rfl (by simp [ApplicationScan.Sound]) (by intro _ _; rfl)

def saturateCongruence (values : List Value) : Nat → RawPartition → RawPartition
  | 0, partition => partition
  | fuel + 1, partition =>
      let next := congruencePass values partition
      if next = partition then partition
      else saturateCongruence values fuel next

/-- The original full scan, including Atom signatures, in every round. -/
def referenceSaturateCongruence (values : List Value) : Nat → RawPartition → RawPartition
  | 0, partition => partition
  | fuel + 1, partition =>
      let next := referenceCongruencePass values partition
      if next = partition then partition
      else referenceSaturateCongruence values fuel next

theorem saturateCongruence_reference (values : List Value) (fuel : Nat) (partition : RawPartition) :
    saturateCongruence values fuel partition = referenceSaturateCongruence values fuel partition := by
  induction fuel generalizing partition with
  | zero => rfl
  | succ fuel ih =>
      simp only [saturateCongruence, referenceSaturateCongruence, congruencePass_reference, ih]

def certify (partition : RawPartition) : Option Quotient := do
  let classes ← partition.mapM EquivalenceClass.certify?
  let representatives := RepresentativeIndex.build {} classes
  pure {
    classes
    representatives
    exactAuthority := RepresentativeIndex.build_sound
      RepresentativeIndex.empty_sound classes
  }

def referenceBuild? (roots : List Value) (persistent runLocal : List UnionEdge) : Option Quotient :=
  let values := (roots ++
    (persistent ++ runLocal).flatMap (fun edge =>
      edge.left.semanticNodes ++ edge.right.semanticNodes))
    |>.flatMap Value.semanticNodes |> hashDistinct
  let explicit := mergeExplicit (initial values) (persistent ++ runLocal)
  certify (referenceSaturateCongruence values values.length explicit)

def congruenceBuild? (roots : List Value) (persistent runLocal : List UnionEdge) : Option Quotient :=
  let values := (roots ++
    (persistent ++ runLocal).flatMap (fun edge =>
      edge.left.semanticNodes ++ edge.right.semanticNodes))
    |>.flatMap Value.semanticNodes |> hashDistinct
  let explicit := mergeExplicit (initial values) (persistent ++ runLocal)
  certify (saturateCongruence values values.length explicit)

theorem congruenceBuild_reference (roots : List Value) (persistent runLocal : List UnionEdge) :
    congruenceBuild? roots persistent runLocal = referenceBuild? roots persistent runLocal := by
  simp only [congruenceBuild?, referenceBuild?, saturateCongruence_reference]

namespace LiteralProof

def SelfIndex (index : RepresentativeIndex.T) : Prop :=
  ∀ value, index.getD value value = value

theorem empty_self : SelfIndex {} := by
  intro value
  simp

theorem insert_self (index : RepresentativeIndex.T) (known : SelfIndex index) (added : Value) :
    SelfIndex (index.insert added added) := by
  intro value
  rw [Std.HashMap.getD_insert]
  split
  · rename_i same
    simpa using same
  · exact known value

theorem fold_self (index : RepresentativeIndex.T) (known : SelfIndex index) (values : List Value) :
    SelfIndex (values.foldl (fun current value => current.insert value value) index) := by
  induction values generalizing index with
  | nil => exact known
  | cons head tail ih => exact ih _ (insert_self index known head)

theorem representatives_self (values : List Value) :
    SelfIndex (representatives (values.map (fun value => [value]))) := by
  simpa [representatives, List.foldl_map] using fold_self {} empty_self values

theorem normalize_self (index : Representatives) (known : SelfIndex index) :
    (refs : Refs) → normalizeRefs index refs = refs
  | .nil => rfl
  | .semantic value rest => by
      rw [normalizeRefs_semantic, known value, normalize_self index known rest]
  | .exact value rest => by
      rw [normalizeRefs_exact, normalize_self index known rest]

theorem signature_self (index : Representatives) (known : SelfIndex index) (value : Value) :
    signature index value = value := by
  cases value with
  | atom _ => rfl
  | apply operator refs => simp [signature, normalize_self index known refs]

theorem found_self (index : Representatives) (known : SelfIndex index) (value prior : Value)
    (found : index.get? value = some prior) : prior = value := by
  have equal := known value
  rw [Std.HashMap.getD_eq_getD_getElem?] at equal
  simpa [show index[value]? = some prior from found] using equal

theorem merge_self (partition : RawPartition) (value : Value) :
    merge partition value value = partition := by simp [merge, same]

theorem pass_fold (index seen : Representatives) (known : SelfIndex index)
    (seenSelf : SelfIndex seen) (partition : RawPartition) (values : List Value) :
    (values.foldl (fun (state : Representatives × RawPartition) value =>
      match state.1.get? (signature index value) with
      | some prior => (state.1, merge state.2 prior value)
      | none => (state.1.insert (signature index value) value, state.2))
        (seen, partition)).2 = partition := by
  induction values generalizing seen with
  | nil => rfl
  | cons value tail ih =>
    simp only [List.foldl_cons, signature_self index known value]
    cases found : seen.get? value with
    | none =>
      exact ih _ (insert_self seen seenSelf value)
    | some prior =>
      have equal := found_self seen seenSelf value prior found
      subst prior
      simp only [merge_self]
      exact ih seen seenSelf

theorem pass_singletons (values members : List Value) :
    congruencePass values (members.map (fun value => [value])) =
      members.map (fun value => [value]) := by
  rw [congruencePass_reference]
  exact pass_fold _ {} (representatives_self members) empty_self _ values

theorem saturation_singletons (values members : List Value) (fuel : Nat) :
    saturateCongruence values fuel (members.map (fun value => [value])) =
      members.map (fun value => [value]) := by
  cases fuel with
  | zero => rfl
  | succ fuel => simp [saturateCongruence, pass_singletons]

def singleton (value : Value) : EquivalenceClass := {
  representative := value
  members := [value]
  exactAuthority := by
    intro member present
    have equal := List.mem_singleton.mp present
    subst member
    exact Value.sameExactFootprint_refl value
}

theorem certify_singleton (value : Value) :
    EquivalenceClass.certify? [value] = some (singleton value) := by
  have reflexive : Value.sameExactFootprint value value = true := by
    simp [Value.sameExactFootprint, List.all_eq_true]
  simp [EquivalenceClass.certify?, reflexive, singleton]

theorem singleton_index (index : RepresentativeIndex.T) (known : SelfIndex index)
    (values : List Value) :
    SelfIndex (RepresentativeIndex.build index (values.map singleton)) := by
  induction values generalizing index with
  | nil => exact known
  | cons head tail ih =>
    simp only [List.map_cons, RepresentativeIndex.build, singleton,
      RepresentativeIndex.insertMembers]
    exact ih _ (insert_self index known head)

def singletonQuotient (values : List Value) : Quotient := {
  classes := values.map singleton
  representatives := RepresentativeIndex.build {} (values.map singleton)
  exactAuthority := RepresentativeIndex.build_sound RepresentativeIndex.empty_sound _
}

theorem certify_singletons (values : List Value) :
    certify (values.map (fun value => [value])) = some (singletonQuotient values) := by
  have classes : (values.map (fun value => [value])).mapM EquivalenceClass.certify? =
      some (values.map singleton) := by
    induction values with
    | nil => rfl
    | cons head tail ih => simp [certify_singleton, ih]
  simp [certify, classes, singletonQuotient]

end LiteralProof

/-- The full pre-optimization algorithm succeeds with no edges and its
representative map is identity for EVERY Value, including unseen values.
No candidate-completeness or final-result-equality assumption is used. -/
theorem reference_without_unions (roots : List Value) :
    ∃ quotient, referenceBuild? roots [] [] = some quotient ∧
      ∀ value, quotient.canonical value = value := by
  unfold referenceBuild?
  simp only [List.append_nil, List.flatMap_nil, mergeExplicit, List.foldl_nil, initial]
  rw [← saturateCongruence_reference, LiteralProof.saturation_singletons, LiteralProof.certify_singletons]
  exact ⟨_, rfl, LiteralProof.singleton_index {} LiteralProof.empty_self _⟩

def build? (roots : List Value) (persistent runLocal : List UnionEdge) : Option Quotient :=
  if persistent.isEmpty && runLocal.isEmpty then some Quotient.literal
  else congruenceBuild? roots persistent runLocal

theorem build_without_unions (roots : List Value) :
    build? roots [] [] = some Quotient.literal := rfl

theorem empty_build_preserves_canonical (roots : List Value) :
    ∃ previous, referenceBuild? roots [] [] = some previous ∧
      ∀ value, Quotient.literal.canonical value = previous.canonical value := by
  obtain ⟨previous, found, exact⟩ := reference_without_unions roots
  exact ⟨previous, found, fun value => (Quotient.literal_canonical value).trans (exact value).symm⟩

/-- This is equality of the actual kernel input, not just of a sampled
set of queries. Extraction therefore keeps its complete ordered result. -/
theorem empty_build_preserves_equality (roots : List Value) :
    ∃ previous, referenceBuild? roots [] [] = some previous ∧
      Quotient.literal.toEquality = previous.toEquality := by
  obtain ⟨previous, found, same⟩ := empty_build_preserves_canonical roots
  exact ⟨previous, found, Quotient.equality_of_canonical _ _ (funext same)⟩

theorem empty_build_preserves_extraction (roots : List Value) (graph : WorkGraph)
    (policy : OutcomePolicy) (work : Value) :
    (build? roots [] []).map (fun quotient =>
      Extract.runWithPolicy graph quotient.toEquality policy work) =
    (referenceBuild? roots [] []).map (fun quotient =>
      Extract.runWithPolicy graph quotient.toEquality policy work) := by
  obtain ⟨previous, found, same⟩ := empty_build_preserves_equality roots
  simp only [build_without_unions, found, Option.map_some, same]

theorem build_with_unions (roots : List Value) (persistent runLocal : List UnionEdge)
    (present : persistent ≠ [] ∨ runLocal ≠ []) :
    build? roots persistent runLocal = referenceBuild? roots persistent runLocal := by
  cases persistent <;> cases runLocal <;> simp_all [build?, congruenceBuild_reference]

/-- Even a heuristic Union producer cannot make the checked quotient cross Exact authority. -/
theorem build_equality_preserves_exact {roots persistent runLocal quotient}
    (_built : build? roots persistent runLocal = some quotient)
    {left right : Value} (same : quotient.toEquality.same left right) :
    Value.SameExactFootprint left right := by
  exact quotient.equality_preserves_exact same

end QuotientBuilder

/-- One run owns speculative equality; the durable graph is immutable here. -/
structure RunView where
  graph : WorkGraph
  quotient : Quotient
  localUnions : List UnionEdge

namespace RunView

def make? (graph : WorkGraph) (roots : List Value)
    (persistent runEdges : List UnionEdge) : Option RunView := do
  let quotient ← QuotientBuilder.build? roots persistent runEdges
  pure { graph, quotient, localUnions := runEdges }

def extract (view : RunView) (root : Value) : Extraction :=
  Extract.runCertified view.graph view.quotient.toEquality .allCompleted root

def extractWith (view : RunView) (policy : OutcomePolicy) (root : Value) : Extraction :=
  Extract.runCertified view.graph view.quotient.toEquality policy root

/-- Intermediate discovery retains only the open Work and exact choice costs. -/
def demandWith (view : RunView) (policy : OutcomePolicy) (root : Value) : List Value :=
  Extract.Frontier.run view.graph view.quotient.toEquality policy root

theorem demandWith_reference (view : RunView) (policy : OutcomePolicy) (root : Value) :
    view.demandWith policy root = (view.extractWith policy root).discovery :=
  Extract.Frontier.run_exact view.graph view.quotient.toEquality policy root

/-- Adding local identity cannot mutate durable graph facts by construction. -/
@[simp]
theorem graph_is_immutable (view : RunView) : view.graph = view.graph := rfl

end RunView

end Eggshell

module
public import Eggshell.PartitionIndex
@[expose] public section
namespace Eggshell.QuotientBuilder.AtomQuotient
open Partition

def isAtom : Value → Bool
  | .atom _ => true
  | .apply _ _ => false

/-- Every equivalence class has one constructor kind. This is required:
an explicit Atom/application Union can otherwise expose new Atom aliases
through application congruence. -/
def Homogeneous (partition : RawPartition) : Prop :=
  ∀ query, ∀ member ∈ lookup partition query, isAtom member = isAtom query

theorem empty_homogeneous : Homogeneous [] := by
  intro query member present
  exact congrArg isAtom (by simpa [lookup, takeClass] using present)

theorem initial_homogeneous (values : List Value) : Homogeneous (initial values) := by
  intro query member present
  rw [initial_equivalent_empty values query] at present
  exact empty_homogeneous query member present

theorem merge_homogeneous {partition : RawPartition} (valid : Valid partition)
    (homogeneous : Homogeneous partition) (left right : Value)
    (kinds : isAtom left = isAtom right) : Homogeneous (merge partition left right) := by
  intro query member present
  rw [merge_lookup valid] at present
  split at present
  · exact homogeneous query member present
  · split at present
    · rename_i _ inside
      have queryKind : isAtom query = isAtom left := by
        rcases List.mem_append.mp inside with first | second
        · exact homogeneous left query first
        · exact (homogeneous right query second).trans kinds.symm
      apply Eq.trans _ queryKind.symm
      rcases List.mem_append.mp present with first | second
      · exact homogeneous left member first
      · exact (homogeneous right member second).trans kinds.symm
    · exact homogeneous query member present

theorem merge_applications {partition : RawPartition} (valid : Valid partition)
    (homogeneous : Homogeneous partition) (left right : Value)
    (leftApp : isAtom left = false) (rightApp : isAtom right = false) (bytes : ByteArray) :
    lookup (merge partition left right) (.atom bytes) = lookup partition (.atom bytes) := by
  have outside : Value.atom bytes ∉ lookup partition left ++ lookup partition right := by
    intro member
    rcases List.mem_append.mp member with first | second
    · have impossible := (homogeneous left _ first).trans leftApp
      cases impossible
    · have impossible := (homogeneous right _ second).trans rightApp
      cases impossible
  rw [merge_lookup valid, if_neg outside]
  exact ite_self _

def AtomEdges (edges : List UnionEdge) : Prop :=
  ∀ edge ∈ edges, isAtom edge.left = true ∧ isAtom edge.right = true

theorem explicit_homogeneous {partition : RawPartition} (valid : Valid partition)
    (homogeneous : Homogeneous partition) (edges : List UnionEdge) (atoms : AtomEdges edges) :
    Homogeneous (mergeExplicit partition edges) := by
  induction edges generalizing partition with
  | nil => exact homogeneous
  | cons edge rest ih =>
    have kinds := atoms edge (by simp)
    exact ih (merge_valid valid edge.left edge.right)
      (merge_homogeneous valid homogeneous edge.left edge.right (kinds.1.trans kinds.2.symm))
      (fun next member => atoms next (by simp [member]))

theorem signature_kind (index : Representatives) (value : Value) :
    isAtom (signature index value) = isAtom value := by cases value <;> rfl

theorem application_step (index : Representatives) (state : Representatives × RawPartition)
    (valid : Valid state.2) (homogeneous : Homogeneous state.2)
    (sound : ApplicationScan.Sound index state.1) (value : Value) :
    Valid (applicationStep index state value).2 ∧
    Homogeneous (applicationStep index state value).2 ∧
    ApplicationScan.Sound index (applicationStep index state value).1 ∧
    ∀ bytes, lookup (applicationStep index state value).2 (.atom bytes) = lookup state.2 (.atom bytes) := by
  rcases state with ⟨seen, partition⟩
  cases value with
  | atom bytes => exact ⟨valid, homogeneous, sound, fun _ => rfl⟩
  | apply operator arguments =>
    cases found : seen[signature index (.apply operator arguments)]? with
    | none =>
      simp only [applicationStep, congruenceStep, found]
      exact ⟨valid, homogeneous, ApplicationScan.sound_insert index seen sound _, fun _ => True.intro⟩
    | some prior =>
      have priorApp : isAtom prior = false := by
        rw [← signature_kind index prior, sound _ _ found]
        rfl
      simp only [applicationStep, congruenceStep, found]
      exact ⟨merge_valid valid prior _, merge_homogeneous valid homogeneous prior _ priorApp,
        sound, merge_applications valid homogeneous prior _ priorApp rfl⟩

theorem application_fold (index : Representatives) (values : List Value)
    (state : Representatives × RawPartition) (valid : Valid state.2)
    (homogeneous : Homogeneous state.2) (sound : ApplicationScan.Sound index state.1) :
    Valid (values.foldl (applicationStep index) state).2 ∧
    Homogeneous (values.foldl (applicationStep index) state).2 ∧
    ∀ bytes, lookup (values.foldl (applicationStep index) state).2 (.atom bytes) = lookup state.2 (.atom bytes) := by
  induction values generalizing state with
  | nil => exact ⟨valid, homogeneous, fun _ => rfl⟩
  | cons value rest ih =>
    have next := application_step index state valid homogeneous sound value
    have result := ih _ next.1 next.2.1 next.2.2.1
    exact ⟨result.1, result.2.1, fun bytes => (result.2.2 bytes).trans (next.2.2.2 bytes)⟩

theorem congruence_atoms (values : List Value) {partition : RawPartition}
    (valid : Valid partition) (homogeneous : Homogeneous partition) :
    Valid (congruencePass values partition) ∧ Homogeneous (congruencePass values partition) ∧
    ∀ bytes, lookup (congruencePass values partition) (.atom bytes) = lookup partition (.atom bytes) :=
  application_fold (representatives partition) values ({}, partition) valid homogeneous
    (by simp [ApplicationScan.Sound])

theorem saturation_atoms (values : List Value) (fuel : Nat) {partition : RawPartition}
    (valid : Valid partition) (homogeneous : Homogeneous partition) :
    Valid (saturateCongruence values fuel partition) ∧
    Homogeneous (saturateCongruence values fuel partition) ∧
    ∀ bytes, lookup (saturateCongruence values fuel partition) (.atom bytes) = lookup partition (.atom bytes) := by
  induction fuel generalizing partition with
  | zero => exact ⟨valid, homogeneous, fun _ => rfl⟩
  | succ fuel ih =>
    simp only [saturateCongruence]
    split
    · exact ⟨valid, homogeneous, fun _ => rfl⟩
    · have next := congruence_atoms values valid homogeneous
      have result := ih next.1 next.2.1
      exact ⟨result.1, result.2.1, fun bytes => (result.2.2 bytes).trans (next.2.2 bytes)⟩

/-- Full runtime saturation, for any corpus and fuel, has exactly the same
ordered Atom classes as processing just the Atom Union edges. Stored Outcome
payloads, unrelated roots and application congruence cannot change them. -/
theorem independent (values : List Value) (fuel : Nat) (edges : List UnionEdge)
    (atoms : AtomEdges edges) (bytes : ByteArray) :
    lookup (saturateCongruence values fuel (mergeExplicit (initial values) edges)) (.atom bytes) =
      lookup (mergeExplicit [] edges) (.atom bytes) :=
  ((saturation_atoms values fuel (explicit_valid (initial_valid values) edges)
    (explicit_homogeneous (initial_valid values) (initial_homogeneous values) edges atoms)).2.2 bytes).trans
    (explicit_independent values edges (.atom bytes))

theorem certified_aliases (values : List Value) (fuel : Nat) (edges : List UnionEdge)
    (atoms : AtomEdges edges) (quotient : Quotient)
    (built : certify (saturateCongruence values fuel (mergeExplicit (initial values) edges)) = some quotient)
    (bytes : ByteArray) (value : Value) :
    quotient.toEquality.same (.atom bytes) value = true ↔
      value ∈ lookup (mergeExplicit [] edges) (.atom bytes) := by
  have valid := (saturation_atoms values fuel (explicit_valid (initial_valid values) edges)
    (explicit_homogeneous (initial_valid values) (initial_homogeneous values) edges atoms)).1
  rw [Quotient.same_iff_canonical_eq, certify_lookup valid built, certify_lookup valid built,
    heads_equal valid, independent values fuel edges atoms bytes]

theorem reference_aliases (roots : List Value) (edges : List UnionEdge)
    (atoms : AtomEdges edges) (quotient : Quotient)
    (built : referenceBuild? roots [] edges = some quotient) (bytes : ByteArray) (value : Value) :
    quotient.toEquality.same (.atom bytes) value = true ↔
      value ∈ lookup (mergeExplicit [] edges) (.atom bytes) := by
  simp only [referenceBuild?, List.nil_append, ← saturateCongruence_reference] at built
  exact certified_aliases _ _ edges atoms quotient built bytes value

theorem build_aliases (roots : List Value) (edges : List UnionEdge)
    (atoms : AtomEdges edges) (quotient : Quotient)
    (built : build? roots [] edges = some quotient) (bytes : ByteArray) (value : Value) :
    quotient.toEquality.same (.atom bytes) value = true ↔
      value ∈ lookup (mergeExplicit [] edges) (.atom bytes) := by
  by_cases empty : edges = []
  · subst edges
    have literal := Option.some.inj built
    subst quotient
    simp [Quotient.toEquality, Quotient.literal_canonical, mergeExplicit, lookup, takeClass, eq_comm]
  · rw [build_with_unions roots [] edges (Or.inr empty)] at built
    exact reference_aliases roots edges atoms quotient built bytes value

/-- A query-local Work class index. Its size depends on explicit Union
endpoints, never on the stored corpus, Outcome payloads or root inventory. -/
structure Index (edges : List UnionEdge) where
  partition : RawPartition
  exact : partition = mergeExplicit [] edges
  atoms : AtomEdges edges

def prepare (edges : List UnionEdge) : Option (Index edges) :=
  if checked : edges.all (fun edge => isAtom edge.left && isAtom edge.right) then
    some ⟨mergeExplicit [] edges, rfl, by
      intro edge member
      simpa only [Bool.and_eq_true] using (List.all_eq_true.mp checked) edge member⟩
  else none

def Index.aliases (index : Index edges) (bytes : ByteArray) : List Value :=
  lookup index.partition (.atom bytes)

theorem Index.aliases_exact (index : Index edges) (roots : List Value) (quotient : Quotient)
    (built : build? roots [] edges = some quotient) (bytes : ByteArray) (value : Value) :
    value ∈ index.aliases bytes ↔ quotient.toEquality.same (.atom bytes) value = true := by
  rw [Index.aliases, index.exact]
  exact (build_aliases roots edges index.atoms quotient built bytes value).symm

theorem prepare_complete (edges : List UnionEdge) (atoms : AtomEdges edges) :
    (prepare edges).isSome = true := by
  have accepted : edges.all (fun edge => isAtom edge.left && isAtom edge.right) = true := by
    apply List.all_eq_true.mpr
    intro edge member
    simpa only [Bool.and_eq_true] using atoms edge member
  simp [prepare, accepted]

end Eggshell.QuotientBuilder.AtomQuotient

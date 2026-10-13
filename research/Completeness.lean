module

public import research.AllUnion

@[expose] public section

namespace Eggshell.Research.AllUnion.Completeness
open QuotientBuilder
open CongruenceComplete
open Partition

/-- Soundness of the same raw partition used by the runtime quotient. -/
theorem kernel_sound (roots : List Value) (updates : List UnionEdge) :
    CongruenceSound.Sound updates (kernelPartition roots updates) := by
  let values := kernelValues roots updates
  exact (CongruenceSound.saturation_sound updates values values.length
    (explicit_valid (initial_valid values) updates)
    (CongruenceSound.explicit_sound (initial_valid values)
      (CongruenceSound.initial_sound updates values) updates (fun _ member => member))).2

theorem model_edges (roots : List Value) (updates : List UnionEdge) :
    ∀ edge ∈ updates,
      evaluate (kernelAlgebra roots updates) edge.left =
        evaluate (kernelAlgebra roots updates) edge.right := by
  intro edge member
  let algebra := kernelAlgebra roots updates
  have endpoints := CongruenceFixed.kernel_endpoints roots updates edge member
  rw [evaluate_domain algebra edge.left endpoints.1, evaluate_domain algebra edge.right endpoints.2]
  exact congrArg ModelValue.identified (kernel_connected roots updates edge member)

/-- The finite quotient and the extensible proof model agree on every
included term. Derivations may traverse terms outside that finite domain. -/
theorem known_iff (checked : CongruenceSound.Checked roots [] updates)
    (left right : Value) (leftIn : left ∈ kernelValues roots updates)
    (rightIn : right ∈ kernelValues roots updates) :
    evaluate (kernelAlgebra roots updates) left = evaluate (kernelAlgebra roots updates) right ↔
      checked.quotient.toEquality.same left right = true := by
  let algebra := kernelAlgebra roots updates
  constructor
  · intro equal
    rw [evaluate_domain algebra left leftIn, evaluate_domain algebra right rightIn] at equal
    have canonicalEq := ModelValue.identified.inj equal
    have index := CongruenceSound.representatives_sound
      (kernel_domain roots updates).1 (kernel_sound roots updates)
    have leftGenerated := index left
    have rightGenerated := index right
    rw [representative_canonical _ (kernel_domain roots updates).1] at leftGenerated rightGenerated
    have derived : Equivalent updates left right :=
      .trans leftGenerated (canonicalEq ▸ rightGenerated.symm)
    exact checked.complete left (by simpa using leftIn) right (by simpa using rightIn)
      (by simpa using derived)
  · intro same
    exact evaluate_equivalent algebra updates (model_edges roots updates)
      (by simpa using checked.generated left right same)

/-- All inference respects every congruence model that contains its numeric
inputs and is closed under the complete original source child sets. -/
theorem respects {inquiry : Value} {seeds : List (WeightedUnion.Hypothesis inquiry)}
    {level : Nat} {sources : List AllEdge} {left right : Value} (algebra : Algebra)
    (inputs : ∀ hypothesis ∈ seeds, level ≤ hypothesis.strength.val →
      evaluate algebra hypothesis.left = evaluate algebra hypothesis.right)
    (sourceRule : ∀ a ∈ sources, ∀ b ∈ sources,
      Value.SameExactFootprint a.parent b.parent →
      (∀ child ∈ a.children, ∃ other ∈ b.children,
        evaluate algebra child = evaluate algebra other) →
      (∀ child ∈ b.children, ∃ other ∈ a.children,
        evaluate algebra child = evaluate algebra other) →
      evaluate algebra a.parent = evaluate algebra b.parent)
    (derived : Corresponds sources seeds level left right) :
    evaluate algebra left = evaluate algebra right := by
  induction derived with
  | input hypothesis original enough => exact inputs hypothesis original enough
  | closure updates supported derived ih =>
      exact evaluate_equivalent algebra updates ih derived
  | all a b originalA originalB same forward backward generated authority ih =>
      apply sourceRule a originalA b originalB authority
      · intro child member
        obtain ⟨other, original, matching⟩ := covers_sound forward child member
        exact ⟨other, original, ih child other matching⟩

      · intro child member
        obtain ⟨other, original, matching⟩ := covers_sound backward child member
        exact ⟨other, original, ih child other matching⟩

theorem pair_present (a b : AllEdge) (originalA : a ∈ sources) (originalB : b ∈ sources)
    (authority : Value.SameExactFootprint a.parent b.parent) :
    (⟨a, b, originalA, originalB, authority⟩ : Pair sources) ∈ pairs sources := by
  have safe : Value.sameExactFootprint a.parent b.parent = true := by
    simp only [Value.sameExactFootprint, Bool.and_eq_true, List.all_eq_true, List.contains_iff_mem]
    exact ⟨fun exact member => (authority exact).mp member,
      fun exact member => (authority exact).mpr member⟩
  apply List.mem_flatMap.mpr
  refine ⟨⟨a, originalA⟩, by simp, ?_⟩
  apply List.mem_filterMap.mpr
  refine ⟨⟨b, originalB⟩, by simp, ?_⟩
  simp [safe]

theorem weaken {inquiry : Value} {seeds : List (WeightedUnion.Hypothesis inquiry)}
    {sources : List AllEdge} {low high : Nat} (lower : low ≤ high)
    (derived : Corresponds sources seeds high left right) :
    Corresponds sources seeds low left right := by
  induction derived with
  | input hypothesis original enough =>
      exact .input hypothesis original (Nat.le_trans lower enough)
  | closure updates supported derived ih => exact .closure updates ih derived
  | all a b originalA originalB same forward backward generated authority ih =>
      exact .all a b originalA originalB same forward backward ih authority

/-- Exact source coverage of the root expression actually used by Provider.
Neither All parents nor an unmatched child can disappear from its domain. -/
theorem source_roots (query : Value) (documented : List Value) (sources : List AllEdge) :
    ∀ edge ∈ sources, edge.parent ∈
      query :: (documented ++ sources.flatMap (fun edge => edge.parent :: edge.children)).eraseDups ∧
      ∀ child ∈ edge.children, child ∈
        query :: (documented ++ sources.flatMap (fun edge => edge.parent :: edge.children)).eraseDups := by
  intro edge original
  constructor
  · simp only [List.mem_cons, List.mem_eraseDups, List.mem_append, List.mem_flatMap]
    exact Or.inr (Or.inr ⟨edge, original, by simp⟩)
  · intro child member
    simp only [List.mem_cons, List.mem_eraseDups, List.mem_append, List.mem_flatMap]
    exact Or.inr (Or.inr ⟨edge, original, Or.inr member⟩)

/-- Completeness against the conditional All/congruence semantics. The
producer cannot forget an input, an original source child, or a consequence
merely because its derivation uses an intermediate term outside the corpus. -/
theorem layer_complete (layer : Layer roots sources seeds)
    (sourceDomain : ∀ edge ∈ sources, edge.parent ∈ roots ∧
      ∀ child ∈ edge.children, child ∈ roots)
    (left right : Value) (leftIn : left ∈ roots) (rightIn : right ∈ roots)
    (derived : Corresponds sources seeds layer.level.val left right) :
    layer.checked.quotient.toEquality.same left right = true := by
  let updates := edges layer.supported
  let algebra := kernelAlgebra roots updates
  have included (value : Value) (original : value ∈ roots) : value ∈ algebra.values :=
    kernel_root roots updates value original
  have agreement (a b : Value) (aIn : a ∈ roots) (bIn : b ∈ roots) :
      evaluate algebra a = evaluate algebra b ↔ layer.checked.quotient.toEquality.same a b = true :=
    known_iff layer.checked a b (included a aIn) (included b bIn)
  apply (agreement left right leftIn rightIn).mp
  apply respects algebra (derived := derived)
  · intro hypothesis original enough
    have present : hypothesis.edge ∈ WeightedUnion.cut seeds layer.level.val := by
      apply List.mem_map.mpr
      exact ⟨hypothesis, List.mem_filter.mpr ⟨original, by simpa using enough⟩, rfl⟩
    exact model_edges roots updates hypothesis.edge (layer.inputs hypothesis.edge present)
  · intro a aIn b bIn authority forward backward
    have aDomain := sourceDomain a aIn
    have bDomain := sourceDomain b bIn
    have covered (first second : AllEdge)
        (firstDomain : ∀ child ∈ first.children, child ∈ roots)
        (secondDomain : ∀ child ∈ second.children, child ∈ roots)
        (known : ∀ child ∈ first.children, ∃ other ∈ second.children,
          evaluate algebra child = evaluate algebra other) :
        covers layer.checked.quotient.toEquality.same first.children second.children = true := by
      apply List.all_eq_true.mpr
      intro child member
      obtain ⟨other, otherIn, equal⟩ := known child member
      exact List.any_eq_true.mpr ⟨other, otherIn,
        (agreement child other (firstDomain child member) (secondDomain other otherIn)).mp equal⟩
    let pair : Pair sources := ⟨a, b, aIn, bIn, authority⟩
    have matching : compatible layer.checked.quotient.toEquality.same a b = true :=
      Bool.and_eq_true_iff.mpr ⟨covered a b aDomain.2 bDomain.2 forward,
        covered b a bDomain.2 aDomain.2 backward⟩
    exact (agreement a.parent b.parent aDomain.1 bDomain.1).mpr
      (layer.fixed pair (pair_present a b aIn bIn authority) matching)

end Eggshell.Research.AllUnion.Completeness

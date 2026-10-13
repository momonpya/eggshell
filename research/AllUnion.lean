module

public import research.WeightedUnion

@[expose] public section

namespace Eggshell.Research.AllUnion
open WeightedUnion

/-- Conditional approximate semantics. An embedding is an input hypothesis,
not a statement about the truth of an Outcome. All correspondence requires
coverage in BOTH directions, using the complete original child sets. -/
inductive Corresponds (sources : List AllEdge) (seeds : List (Hypothesis inquiry))
    (level : Nat) : Value → Value → Prop where
  | input (hypothesis : Hypothesis inquiry) (original : hypothesis ∈ seeds)
      (enough : level ≤ hypothesis.strength.val) :
      Corresponds sources seeds level hypothesis.left hypothesis.right
  | closure (edges : List UnionEdge)
      (supported : ∀ edge ∈ edges, Corresponds sources seeds level edge.left edge.right)
      (derived : Equivalent edges left right) : Corresponds sources seeds level left right
  | all (a b : AllEdge) (originalA : a ∈ sources) (originalB : b ∈ sources)
      (same : Value → Value → Bool)
      (forward : a.children.all (fun child => b.children.any (same child)) = true)
      (backward : b.children.all (fun child => a.children.any (same child)) = true)
      (generated : ∀ left right, same left right = true →
        Corresponds sources seeds level left right)
      (authority : Value.SameExactFootprint a.parent b.parent) :
      Corresponds sources seeds level a.parent b.parent

theorem preserves_exact (derived : Corresponds sources seeds level left right) :
    Value.SameExactFootprint left right := by
  cases derived with
  | input hypothesis _ _ => exact hypothesis.exactAuthority
  | closure _ _ derived => exact derived.exactAuthority
  | all _ _ _ _ _ _ _ _ authority => exact authority

structure Supported (sources : List AllEdge) (seeds : List (Hypothesis inquiry))
    (level : Nat) where
  hypothesis : Hypothesis inquiry
  derived : Corresponds sources seeds level hypothesis.left hypothesis.right

def edges (supported : List (Supported sources seeds level)) : List UnionEdge :=
  supported.map (·.hypothesis.edge)

theorem edge_supported (supported : List (Supported sources seeds level))
    (edge : UnionEdge) (member : edge ∈ edges supported) :
    Corresponds sources seeds level edge.left edge.right := by
  obtain ⟨input, _, rfl⟩ := List.mem_map.mp member
  exact input.derived

def covers (same : Value → Value → Bool) (a b : List Value) : Bool :=
  a.all fun child => b.any (same child)

def compatible (same : Value → Value → Bool) (a b : AllEdge) : Bool :=
  covers same a.children b.children && covers same b.children a.children

theorem covers_sound (covered : covers same a b = true) :
    ∀ child ∈ a, ∃ other ∈ b, same child other = true := by
  intro child member
  exact List.any_eq_true.mp ((List.all_eq_true.mp covered) child member)

/-- The original source relations accompany the inferred pair. No provider
can supply half a decomposition or hide an unmatched child in this rule. -/
structure Pair (sources : List AllEdge) where
  a : AllEdge
  b : AllEdge
  originalA : a ∈ sources
  originalB : b ∈ sources
  authority : Value.SameExactFootprint a.parent b.parent

def pairs (sources : List AllEdge) : List (Pair sources) :=
  sources.attach.flatMap fun a => sources.attach.filterMap fun b =>
    if safe : Value.sameExactFootprint a.val.parent b.val.parent then
      some ⟨a.val, b.val, a.property, b.property, Value.sameExactFootprint_sound safe⟩
    else none

def Closed (sources : List AllEdge) (same : Value → Value → Bool) : Prop :=
  ∀ pair ∈ pairs sources, compatible same pair.a pair.b = true →
    same pair.a.parent pair.b.parent = true

def closed (sources : List AllEdge) (same : Value → Value → Bool) : Bool :=
  (pairs sources).all fun pair => !compatible same pair.a pair.b || same pair.a.parent pair.b.parent

theorem closed_sound (fixed : closed sources same = true) : Closed sources same := by
  intro pair member matching
  have row := (List.all_eq_true.mp fixed) pair member
  simpa [matching] using row

structure Layer (roots : List Value) (sources : List AllEdge)
    (seeds : List (Hypothesis inquiry)) where
  level : Score
  supported : List (Supported sources seeds level.val)
  inputs : ∀ edge ∈ WeightedUnion.cut seeds level.val, edge ∈ edges supported
  checked : QuotientBuilder.CongruenceSound.Checked roots [] (edges supported)
  fixed : Closed sources checked.quotient.toEquality.same

theorem layer_sound (layer : Layer roots sources seeds) (left right : Value)
    (same : layer.checked.quotient.toEquality.same left right = true) :
    Corresponds sources seeds layer.level.val left right :=
  .closure (edges layer.supported) (edge_supported layer.supported)
    (by simpa using layer.checked.generated left right same)

def initial (sources : List AllEdge) (seeds : List (Hypothesis inquiry)) (level : Score) :
    List (Supported sources seeds level.val) :=
  seeds.attach.filterMap fun seed =>
    if enough : level.val ≤ seed.val.strength.val then
      some ⟨seed.val, .input seed.val seed.property enough⟩ else none

theorem initial_covers (sources : List AllEdge) (seeds : List (Hypothesis inquiry))
    (level : Score) (edge : UnionEdge) (member : edge ∈ WeightedUnion.cut seeds level.val) :
    edge ∈ edges (initial sources seeds level) := by
  obtain ⟨hypothesis, original, rfl, enough⟩ := WeightedUnion.cut_supported seeds level.val edge member
  apply List.mem_map.mpr
  refine ⟨⟨hypothesis, .input hypothesis original enough⟩, ?_, rfl⟩
  apply List.mem_filterMap.mpr
  refine ⟨⟨hypothesis, original⟩, by simp, ?_⟩
  simp [enough]

def add (pair : Pair sources) (level : Score)
    (supported : List (Supported sources seeds level.val))
    (checked : QuotientBuilder.CongruenceSound.Checked roots [] (edges supported))
    (matching : compatible checked.quotient.toEquality.same pair.a pair.b = true) :
    Supported sources seeds level.val :=
  let generated : ∀ left right, checked.quotient.toEquality.same left right = true →
      Corresponds sources seeds level.val left right := fun left right same =>
    .closure (edges supported) (edge_supported supported)
      (by simpa using checked.generated left right same)
  ⟨⟨pair.a.parent, pair.b.parent, level, pair.authority⟩,
    .all pair.a pair.b pair.originalA pair.originalB checked.quotient.toEquality.same
      (Bool.and_eq_true_iff.mp matching).1 (Bool.and_eq_true_iff.mp matching).2 generated
      pair.authority⟩

/-- Each successful step consumes a previously unused source pair. The final
certificate checks the full source-pair fixed point, including pairs that
become applicable through a later parent correspondence. -/
def close? (roots : List Value) (sources : List AllEdge)
    (seeds : List (Hypothesis inquiry)) (level : Score) : Option (Layer roots sources seeds) :=
  let rec loop : Nat → List (Pair sources) → (supported : List (Supported sources seeds level.val)) →
      (∀ edge ∈ WeightedUnion.cut seeds level.val, edge ∈ edges supported) →
      Option (Layer roots sources seeds)
    | 0, _, _, _ => none
    | fuel + 1, pending, supported, inputs => do
      let result := QuotientBuilder.build? roots [] (edges supported)
      let checked ← QuotientBuilder.CongruenceSound.attach roots [] (edges supported) result rfl
      let same := checked.quotient.toEquality.same
      if fixed : closed sources same = true then
        return ⟨level, supported, inputs, checked, closed_sound fixed⟩
      let some index := (List.finRange pending.length).find? (fun index =>
        let pair := pending[index]
        compatible same pair.a pair.b && !same pair.a.parent pair.b.parent) | none
      let pair := pending[index]
      if matching : compatible same pair.a pair.b = true then
        loop fuel (pending.eraseIdx index.val) (add pair level supported checked matching :: supported)
          (fun edge member => List.mem_cons_of_mem _ (inputs edge member))
      else none
  loop ((pairs sources).length + 1) (pairs sources) (initial sources seeds level)
    (initial_covers sources seeds level)

def saturate? (roots : List Value) (sources : List AllEdge) (seeds : List (Hypothesis inquiry)) :
    Option (List (Layer roots sources seeds)) :=
  (WeightedUnion.levels seeds).mapM (close? roots sources seeds)

def strength (layers : List (Layer roots sources seeds)) (left right : Value) : Nat :=
  ((layers.find? fun layer => layer.checked.quotient.toEquality.same left right).map
    (·.level.val)).getD 0

theorem unmatched_child_rejects (missing : child ∈ a.children)
    (unmatched : ∀ other ∈ b.children, same child other = false) :
    compatible same a b = false := by
  apply Bool.eq_false_iff.mpr
  intro matched
  obtain ⟨other, original, equal⟩ := covers_sound (Bool.and_eq_true_iff.mp matched).1 child missing
  have := unmatched other original
  simp_all

end Eggshell.Research.AllUnion

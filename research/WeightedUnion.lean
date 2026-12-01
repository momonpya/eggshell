module

public import Eggshell.CongruenceSound

@[expose] public section

namespace Eggshell.Research.WeightedUnion

/-- A numerical affinity, not a probability or a proof of factual equality. -/
abbrev Score := Fin 1001

def score? (n : Nat) : Option Score :=
  if h : n < 1001 then some ⟨n, h⟩ else none

/-- Approximate substitution exists only inside this inquiry. The durable
evidence graph is never rewritten. Exact provenance cannot be substituted. -/
structure Hypothesis (inquiry : Value) where
  left : Value
  right : Value
  strength : Score
  exactAuthority : Value.SameExactFootprint left right

def Hypothesis.edge (h : Hypothesis inquiry) : UnionEdge :=
  ⟨h.left, h.right, .run inquiry, h.exactAuthority⟩

def hypothesis? (inquiry left right : Value) (strength : Nat) :
    Option (Hypothesis inquiry) := do
  let score ← score? strength
  if safe : Value.sameExactFootprint left right then
    some ⟨left, right, score, Value.sameExactFootprint_sound safe⟩
  else none

def cut (hypotheses : List (Hypothesis inquiry)) (level : Nat) : List UnionEdge :=
  (hypotheses.filter (fun h => decide (level ≤ h.strength.val))).map Hypothesis.edge

/-- Each level has ordinary congruence semantics. Combining levels gives
max/min approximate congruence, without assuming cosine similarity transitive. -/
def At (hypotheses : List (Hypothesis inquiry)) (level : Nat) (left right : Value) : Prop :=
  Equivalent (cut hypotheses level) left right

theorem cut_scoped (hypotheses : List (Hypothesis inquiry)) (level : Nat)
    (edge : UnionEdge) (present : edge ∈ cut hypotheses level) :
    edge.scope = .run inquiry := by
  obtain ⟨h, _, rfl⟩ := List.mem_map.mp present
  rfl

theorem cut_supported (hypotheses : List (Hypothesis inquiry)) (level : Nat)
    (edge : UnionEdge) (present : edge ∈ cut hypotheses level) :
    ∃ h ∈ hypotheses, h.edge = edge ∧ level ≤ h.strength.val := by
  obtain ⟨h, member, rfl⟩ := List.mem_map.mp present
  obtain ⟨original, score⟩ := List.mem_filter.mp member
  exact ⟨h, original, rfl, of_decide_eq_true score⟩

theorem cut_mono (hypotheses : List (Hypothesis inquiry)) (low high : Nat)
    (lower : low ≤ high) : ∀ edge ∈ cut hypotheses high, edge ∈ cut hypotheses low := by
  intro edge present
  obtain ⟨h, original, rfl, enough⟩ := cut_supported hypotheses high edge present
  apply List.mem_map.mpr
  exact ⟨h, List.mem_filter.mpr ⟨original, by simpa using Nat.le_trans lower enough⟩, rfl⟩

theorem equivalent_mono {before after : List UnionEdge}
    (includes : ∀ edge ∈ before, edge ∈ after) {left right : Value}
    (generated : Equivalent before left right) : Equivalent after left right :=
  Equivalent.rec
    (motive_1 := fun left right _ => Equivalent after left right)
    (motive_2 := fun left right _ => RefsEquivalent after left right)
    (fun value => .refl value)
    (fun edge member => .union edge (includes edge member))
    (fun _ proof => .symm proof)
    (fun _ _ first second => .trans first second)
    (fun op _ args => .apply op args)
    .nil
    (fun _ _ head tail => .semantic head tail)
    (fun _ tail => .exact tail)
    generated

theorem weaken {hypotheses : List (Hypothesis inquiry)} {low high : Nat}
    (lower : low ≤ high) {left right : Value}
    (derived : At hypotheses high left right) : At hypotheses low left right :=
  equivalent_mono (cut_mono hypotheses low high lower) derived

theorem chain {hypotheses : List (Hypothesis inquiry)} {first second : Nat}
    {left middle right : Value} (a : At hypotheses first left middle)
    (b : At hypotheses second middle right) :
    At hypotheses (min first second) left right :=
  .trans (weaken (Nat.min_le_left _ _) a) (weaken (Nat.min_le_right _ _) b)

theorem symmetry {hypotheses : List (Hypothesis inquiry)} {level : Nat}
    {left right : Value} (a : At hypotheses level left right) : At hypotheses level right left :=
  .symm a

theorem exact_preserved {hypotheses : List (Hypothesis inquiry)} {level : Nat}
    {left right : Value} (a : At hypotheses level left right) :
    Value.SameExactFootprint left right := a.exactAuthority

/-- An unrelated addition can never manufacture a level above all inputs. -/
theorem above_all_literal (hypotheses : List (Hypothesis inquiry)) (level : Nat)
    (above : ∀ h ∈ hypotheses, h.strength.val < level) {left right : Value}
    (derived : At hypotheses level left right) : left = right := by
  have empty : cut hypotheses level = [] := by
    apply List.eq_nil_iff_forall_not_mem.mpr
    intro edge present
    obtain ⟨h, original, _, enough⟩ := cut_supported hypotheses level edge present
    have := above h original
    omega
  exact Equivalent.without_edges (empty ▸ derived)

/-- The production congruence engine returns sound, complete, fixed layers.
Only distinct positive seed levels are evaluated, not all 1000 cut levels. -/
structure Layer (roots : List Value) (hypotheses : List (Hypothesis inquiry)) where
  level : Score
  positive : 0 < level.val
  checked : QuotientBuilder.CongruenceSound.Checked roots [] (cut hypotheses level.val)

def layer? (roots : List Value) (hypotheses : List (Hypothesis inquiry)) (level : Score) :
    Option (Layer roots hypotheses) := do
  if positive : 0 < level.val then
    let result := QuotientBuilder.build? roots [] (cut hypotheses level.val)
    let checked ← QuotientBuilder.CongruenceSound.attach roots [] (cut hypotheses level.val) result rfl
    some ⟨level, positive, checked⟩
  else none

def levels (hypotheses : List (Hypothesis inquiry)) : List Score :=
  (⟨1000, by decide⟩ :: hypotheses.map (·.strength)).eraseDups.filter (fun s => s.val > 0)
    |>.mergeSort (fun a b => a.val ≥ b.val)

def saturate? (roots : List Value) (hypotheses : List (Hypothesis inquiry)) :
    Option (List (Layer roots hypotheses)) :=
  (levels hypotheses).mapM (layer? roots hypotheses)

private theorem dedupLoopBound [BEq α] (xs acc : List α) :
    (List.eraseDupsBy.loop (· == ·) xs acc).length ≤ xs.length + acc.length := by
  induction xs generalizing acc with
  | nil => simp [List.eraseDupsBy.loop]
  | cons head rest ih =>
      simp only [List.eraseDupsBy.loop]
      split
      · have := ih acc
        simp only [List.length_cons]
        omega
      · have := ih (head :: acc)
        simp only [List.length_cons] at this ⊢
        omega

private theorem dedupBound [BEq α] (xs : List α) : xs.eraseDups.length ≤ xs.length := by
  simpa [List.eraseDups, List.eraseDupsBy] using dedupLoopBound xs []

theorem levels_bounded (hypotheses : List (Hypothesis inquiry)) :
    (levels hypotheses).length ≤ hypotheses.length + 1 := by
  unfold levels
  rw [List.length_mergeSort]
  calc
    _ ≤ (⟨1000, by decide⟩ :: hypotheses.map (·.strength)).eraseDups.length :=
      List.length_filter_le _ _
    _ ≤ (⟨1000, by decide⟩ :: hypotheses.map (·.strength)).length :=
      dedupBound _
    _ = hypotheses.length + 1 := by simp [Nat.add_comm]

theorem layer_sound (layer : Layer roots hypotheses) (left right : Value)
    (same : layer.checked.quotient.toEquality.same left right = true) :
    At hypotheses layer.level.val left right := by
  simpa only [At, List.nil_append] using layer.checked.generated left right same

theorem layer_complete (layer : Layer roots hypotheses) (left right : Value)
    (leftIn : left ∈ roots) (rightIn : right ∈ roots)
    (derived : At hypotheses layer.level.val left right) :
    layer.checked.quotient.toEquality.same left right = true := by
  apply layer.checked.complete left
    (QuotientBuilder.CongruenceComplete.kernel_root roots _ left leftIn) right
    (QuotientBuilder.CongruenceComplete.kernel_root roots _ right rightIn)
  simpa only [At, List.nil_append] using derived

/-- A report carries the exact layer and equality that generated its score. -/
structure Witness (roots : List Value) (hypotheses : List (Hypothesis inquiry))
    (left right : Value) where
  layer : Layer roots hypotheses
  matched : layer.checked.quotient.toEquality.same left right = true

def witness? (layers : List (Layer roots hypotheses)) (left right : Value) :
    Option (Witness roots hypotheses left right) := do
  let layer ← layers.find? (fun layer => layer.checked.quotient.toEquality.same left right)
  if matched : layer.checked.quotient.toEquality.same left right = true then
    some ⟨layer, matched⟩ else none

theorem reported_generated (witness : Witness roots hypotheses left right) :
    At hypotheses witness.layer.level.val left right := layer_sound witness.layer left right witness.matched

theorem reported_exact (witness : Witness roots hypotheses left right) :
    Value.SameExactFootprint left right := exact_preserved (reported_generated witness)

end Eggshell.Research.WeightedUnion

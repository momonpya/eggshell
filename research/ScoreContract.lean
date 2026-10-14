module

public import research.Completeness

@[expose] public section

namespace Eggshell.Research.AllUnion

variable {inquiry : Value} {roots : List Value} {sources : List AllEdge}
  {seeds : List (WeightedUnion.Hypothesis inquiry)}

/-- A positive runtime score comes from an actual checked layer. The numerical
report cannot introduce a new correspondence or lose its Exact authority. -/
theorem strength_supported (layers : List (Layer roots sources seeds))
    (left right : Value) (positive : 0 < strength layers left right) :
    ∃ layer ∈ layers, layer.level.val = strength layers left right ∧
      Corresponds sources seeds (strength layers left right) left right := by
  cases found : layers.find? (fun layer => layer.checked.quotient.toEquality.same left right) with
  | none => simp [strength, found] at positive
  | some layer =>
      have same := List.find?_some found
      have score : layer.level.val = strength layers left right := by simp [strength, found]
      exact ⟨layer, List.mem_of_find?_eq_some found, score,
        score ▸ layer_sound layer left right same⟩

theorem strength_bounded (layers : List (Layer roots sources seeds)) (left right : Value) :
    strength layers left right ≤ 1000 := by
  cases found : layers.find? (fun layer => layer.checked.quotient.toEquality.same left right) with
  | none => simp [strength, found]
  | some layer =>
      have bound := layer.level.isLt
      simp only [strength, found, Option.map_some, Option.getD_some]
      omega

theorem strength_exact (layers : List (Layer roots sources seeds)) (left right : Value)
    (positive : 0 < strength layers left right) : Value.SameExactFootprint left right := by
  obtain ⟨_, _, _, derived⟩ := strength_supported layers left right positive
  exact preserves_exact derived

private theorem first_greatest {α : Type} (rows : List α) (score : α → Nat)
    (predicate : α → Bool) (descending : rows.Pairwise (fun a b => score b ≤ score a))
    (row : α) (member : row ∈ rows) (matching : predicate row = true) :
    score row ≤ ((rows.find? predicate).map score).getD 0 := by
  induction rows with
  | nil => simp at member
  | cons head rest ih =>
      have order := List.pairwise_cons.mp descending
      by_cases selected : predicate head = true
      · simp only [List.find?_cons, selected,
          Option.map_some, Option.getD_some]
        rcases List.mem_cons.mp member with rfl | tail
        · exact Nat.le_refl _
        · exact order.1 row tail
      · have rejected : predicate head = false := Bool.eq_false_iff.mpr selected
        have tail : row ∈ rest := by
          rcases List.mem_cons.mp member with rfl | tail
          · exact False.elim (selected matching)
          · exact tail
        simpa [List.find?_cons, rejected] using ih order.2 tail

/-- With descending checked layers, the first matched score is the maximum
supported score, not an arbitrary successful threshold. This statement is
about the computed layers; it does not calibrate embedding affinities. -/
theorem strength_greatest (layers : List (Layer roots sources seeds))
    (descending : layers.Pairwise (fun a b => b.level.val ≤ a.level.val))
    (left right : Value) (layer : Layer roots sources seeds) (member : layer ∈ layers)
    (same : layer.checked.quotient.toEquality.same left right = true) :
    layer.level.val ≤ strength layers left right :=
  first_greatest layers (fun layer => layer.level.val)
    (fun layer => layer.checked.quotient.toEquality.same left right) descending layer member same

private theorem close_loop_level (level : WeightedUnion.Score) (fuel : Nat)
    (pending : List (Pair sources)) (supported : List (Supported sources seeds level.val))
    (inputs : ∀ edge ∈ WeightedUnion.cut seeds level.val, edge ∈ edges supported)
    (layer : Layer roots sources seeds)
    (produced : close?.loop roots sources seeds level fuel pending supported inputs = some layer) :
    layer.level = level := by
  induction fuel generalizing pending supported with
  | zero => simp [close?.loop] at produced
  | succ fuel ih =>
      simp only [close?.loop] at produced
      obtain ⟨checked, _, produced⟩ := Option.bind_eq_some_iff.mp produced
      split at produced
      · cases Option.some.inj produced
        rfl
      · split at produced
        · split at produced
          · exact ih _ _ _ produced
          · cases produced
        · cases produced

theorem close_level (level : WeightedUnion.Score) (layer : Layer roots sources seeds)
    (produced : close? roots sources seeds level = some layer) : layer.level = level :=
  close_loop_level level _ _ _ _ layer produced

private theorem close_many_levels (levels : List WeightedUnion.Score)
    (layers : List (Layer roots sources seeds))
    (produced : levels.mapM (close? roots sources seeds) = some layers) :
    layers.map (·.level) = levels := by
  induction levels generalizing layers with
  | nil =>
      have empty : layers = [] := by simpa using produced.symm
      subst layers
      rfl
  | cons level rest ih =>
      simp only [List.mapM_cons] at produced
      obtain ⟨head, closed, produced⟩ := Option.bind_eq_some_iff.mp produced
      obtain ⟨tail, completed, equal⟩ := Option.bind_eq_some_iff.mp produced
      cases Option.some.inj equal
      simp only [List.map_cons, close_level level head closed, ih tail completed]

private theorem levels_descending (seeds : List (WeightedUnion.Hypothesis inquiry)) :
    (WeightedUnion.levels seeds).Pairwise (fun a b => b.val ≤ a.val) := by
  unfold WeightedUnion.levels
  have ordered := List.pairwise_mergeSort
    (le := fun (a b : WeightedUnion.Score) => a.val ≥ b.val)
    (fun a b c first second => by
      simp only [decide_eq_true_eq] at first second ⊢
      exact Nat.le_trans second first)
    (fun a b => by
      rcases Nat.le_total b.val a.val with first | second
      · simp [first]
      · simp [second])
    ((⟨1000, by decide⟩ :: seeds.map (·.strength)).eraseDups.filter (fun s => s.val > 0))
  simpa only [decide_eq_true_eq] using ordered

/-- The actual successful producer retains every threshold in descending
order. The maximal-score contract therefore applies at the runtime boundary. -/
theorem saturate_descending (layers : List (Layer roots sources seeds))
    (produced : saturate? roots sources seeds = some layers) :
    layers.Pairwise (fun a b => b.level.val ≤ a.level.val) := by
  have retained := close_many_levels (WeightedUnion.levels seeds) layers produced
  have ordered := levels_descending seeds
  rw [← retained] at ordered
  exact List.pairwise_map.mp ordered

theorem produced_strength_greatest (layers : List (Layer roots sources seeds))
    (produced : saturate? roots sources seeds = some layers)
    (left right : Value) (layer : Layer roots sources seeds) (member : layer ∈ layers)
    (same : layer.checked.quotient.toEquality.same left right = true) :
    layer.level.val ≤ strength layers left right :=
  strength_greatest layers (saturate_descending layers produced) left right layer member same

/-- Every original positive cut is retained, and every conditional source-All
consequence at that cut is reflected in the reported maximum. -/
theorem produced_strength_complete (layers : List (Layer roots sources seeds))
    (produced : saturate? roots sources seeds = some layers)
    (sourceDomain : ∀ edge ∈ sources, edge.parent ∈ roots ∧
      ∀ child ∈ edge.children, child ∈ roots)
    (level : WeightedUnion.Score) (present : level ∈ WeightedUnion.levels seeds)
    (left right : Value) (leftIn : left ∈ roots) (rightIn : right ∈ roots)
    (derived : Corresponds sources seeds level.val left right) :
    level.val ≤ strength layers left right := by
  have retained := close_many_levels (WeightedUnion.levels seeds) layers produced
  rw [← retained] at present
  obtain ⟨layer, member, equal⟩ := List.mem_map.mp present
  subst level
  exact produced_strength_greatest layers produced left right layer member
    (Completeness.layer_complete layer sourceDomain left right leftIn rightIn derived)

end Eggshell.Research.AllUnion

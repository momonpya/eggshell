module

public import research.ScoreContract
public import Eggshell.QuotientAuthority

@[expose] public section

namespace Eggshell.Research.AllUnion
open QuotientBuilder

variable {inquiry : Value} {roots : List Value} {sources : List AllEdge}
  {seeds : List (WeightedUnion.Hypothesis inquiry)}

theorem builder_exists (roots : List Value) (updates : List UnionEdge) :
    ∃ quotient, build? roots [] updates = some quotient := by
  unfold build?
  split
  · exact ⟨_, rfl⟩
  · rw [congruenceBuild_reference]
    exact Authority.reference_exists roots [] updates

theorem checked_exists (roots : List Value) (updates : List UnionEdge) :
    ∃ checked, CongruenceSound.attach roots [] updates (build? roots [] updates) rfl =
      some checked := by
  obtain ⟨quotient, built⟩ := builder_exists roots updates
  have projected := CongruenceSound.attach_exact roots [] updates (build? roots [] updates) rfl
  cases attached : CongruenceSound.attach roots [] updates (build? roots [] updates) rfl with
  | none =>
      rw [attached] at projected
      simp only [Option.map_none] at projected
      rw [built] at projected
      cases projected
  | some checked => exact ⟨checked, rfl⟩

private def Represented (supported : List (Supported sources seeds level))
    (pair : Pair sources) : Prop :=
  ∃ edge ∈ edges supported, edge.left = pair.a.parent ∧ edge.right = pair.b.parent

private theorem represented_same (supported : List (Supported sources seeds level))
    (checked : CongruenceSound.Checked roots [] (edges supported))
    (pair : Pair sources) (represented : Represented supported pair) :
    checked.quotient.toEquality.same pair.a.parent pair.b.parent = true := by
  obtain ⟨edge, member, left, right⟩ := represented
  have endpoints := CongruenceFixed.kernel_endpoints roots (edges supported) edge member
  rw [← left, ← right]
  exact checked.complete edge.left (by simpa using endpoints.1) edge.right
    (by simpa using endpoints.2) (.union edge (by simpa using member))

private def Consumed (pending : List (Pair sources))
    (supported : List (Supported sources seeds level)) : Prop :=
  ∀ pair ∈ pairs sources, pair ∉ pending → Represented supported pair

private theorem unmatched_exists (pending : List (Pair sources))
    (supported : List (Supported sources seeds level))
    (checked : CongruenceSound.Checked roots [] (edges supported))
    (consumed : Consumed pending supported)
    (notFixed : ¬closed sources checked.quotient.toEquality.same = true) :
    ∃ index : Fin pending.length,
      compatible checked.quotient.toEquality.same pending[index].a pending[index].b = true ∧
      checked.quotient.toEquality.same pending[index].a.parent pending[index].b.parent = false := by
  classical
  apply Classical.byContradiction
  intro absent
  apply notFixed
  apply List.all_eq_true.mpr
  intro pair original
  by_cases matching : compatible checked.quotient.toEquality.same pair.a pair.b = true
  · have same : checked.quotient.toEquality.same pair.a.parent pair.b.parent = true := by
      by_cases present : pair ∈ pending
      · obtain ⟨index, bounded, equal⟩ := List.mem_iff_getElem.mp present
        apply Classical.byContradiction
        intro different
        have rejected : checked.quotient.toEquality.same pair.a.parent pair.b.parent = false :=
          Bool.eq_false_iff.mpr different
        exact absent ⟨⟨index, bounded⟩, by simpa [equal] using matching,
          by simpa [equal] using rejected⟩
      · exact represented_same supported checked pair (consumed pair original present)
    simp [matching, same]
  · have rejected := Bool.eq_false_iff.mpr matching
    simp [rejected]

private theorem choose_exists (pending : List (Pair sources))
    (supported : List (Supported sources seeds level))
    (checked : CongruenceSound.Checked roots [] (edges supported))
    (consumed : Consumed pending supported)
    (notFixed : ¬closed sources checked.quotient.toEquality.same = true) :
    ∃ index, (List.finRange pending.length).find? (fun index =>
      compatible checked.quotient.toEquality.same pending[index].a pending[index].b &&
        !checked.quotient.toEquality.same pending[index].a.parent pending[index].b.parent) = some index := by
  obtain ⟨index, matching, different⟩ := unmatched_exists pending supported checked consumed notFixed
  cases chosen : (List.finRange pending.length).find? (fun index =>
    compatible checked.quotient.toEquality.same pending[index].a pending[index].b &&
      !checked.quotient.toEquality.same pending[index].a.parent pending[index].b.parent) with
  | none =>
      have rejected := List.find?_eq_none.mp chosen index (by simp)
      exact False.elim (rejected (Bool.and_eq_true_iff.mpr
        ⟨matching, by rw [different]; rfl⟩))
  | some selected => exact ⟨selected, rfl⟩

private theorem newly_consumed (pending : List (Pair sources))
    (supported : List (Supported sources seeds level.val))
    (checked : CongruenceSound.Checked roots [] (edges supported))
    (consumed : Consumed pending supported) (index : Fin pending.length)
    (matching : compatible checked.quotient.toEquality.same pending[index].a pending[index].b = true) :
    Consumed (pending.eraseIdx index.val) (add pending[index] level supported checked matching :: supported) := by
  classical
  intro pair original absent
  by_cases present : pair ∈ pending
  · obtain ⟨position, bounded, atPosition⟩ := List.mem_iff_getElem.mp present
    have sameIndex : position = index.val := by
      apply Classical.byContradiction
      intro different
      exact absent (List.mem_eraseIdx_iff_getElem.mpr ⟨position, bounded, different, atPosition⟩)
    have equal : pair = pending[index] := by simpa [sameIndex] using atPosition.symm
    rw [equal]
    refine ⟨(add pending[index] level supported checked matching).hypothesis.edge, ?_, rfl, rfl⟩
    simp [edges]
  · obtain ⟨edge, member, left, right⟩ := consumed pair original present
    exact ⟨edge, by simp [edges] at member ⊢; exact Or.inr member, left, right⟩

private theorem close_loop_exists (level : WeightedUnion.Score) (fuel : Nat)
    (pending : List (Pair sources)) (supported : List (Supported sources seeds level.val))
    (inputs : ∀ edge ∈ WeightedUnion.cut seeds level.val, edge ∈ edges supported)
    (bounded : pending.length < fuel) (consumed : Consumed pending supported) :
    ∃ layer, close?.loop roots sources seeds level fuel pending supported inputs = some layer := by
  induction fuel generalizing pending supported with
  | zero => omega
  | succ fuel ih =>
      obtain ⟨checked, attached⟩ := checked_exists roots (edges supported)
      by_cases fixed : closed sources checked.quotient.toEquality.same = true
      · refine ⟨⟨level, supported, inputs, checked, closed_sound fixed⟩, ?_⟩
        simp [close?.loop, attached, fixed]
      · obtain ⟨index, chosen⟩ := choose_exists pending supported checked consumed fixed
        have selected : (compatible checked.quotient.toEquality.same pending[index].a pending[index].b &&
            !checked.quotient.toEquality.same pending[index].a.parent pending[index].b.parent) = true :=
          List.find?_some (p := fun (position : Fin pending.length) =>
            compatible checked.quotient.toEquality.same pending[position].a pending[position].b &&
              !checked.quotient.toEquality.same pending[position].a.parent pending[position].b.parent)
            (a := index) chosen
        have matching := (Bool.and_eq_true_iff.mp selected).1
        have smaller : (pending.eraseIdx index.val).length < fuel := by
          rw [List.length_eraseIdx_of_lt index.isLt]
          have positive := index.isLt
          omega
        obtain ⟨layer, produced⟩ := ih (pending.eraseIdx index.val)
          (add pending[index] level supported checked matching :: supported)
          (fun edge member => List.mem_cons_of_mem _ (inputs edge member))
          smaller (newly_consumed pending supported checked consumed index matching)
        refine ⟨layer, ?_⟩
        simp only [close?.loop]
        apply Option.bind_eq_some_iff.mpr
        refine ⟨checked, attached, ?_⟩
        rw [dif_neg fixed, chosen]
        dsimp only
        rw [dif_pos matching]
        exact produced

/-- The executable needs at most one newly inferred edge per source pair and
one final fixed-point check. Its original fuel cannot expire on typed inputs. -/
theorem close_exists (roots : List Value) (sources : List AllEdge)
    (seeds : List (WeightedUnion.Hypothesis inquiry)) (level : WeightedUnion.Score) :
    ∃ layer, close? roots sources seeds level = some layer := by
  apply close_loop_exists level _ _ _ (initial_covers sources seeds level)
  · omega
  · intro pair original absent
    exact False.elim (absent original)

/-- Totality of the same finite graded saturation used by Provider. The
certificate constructors and the source-pair fuel cannot reject a typed input.
This pure result does not assert that I/O, encoding, or hook deadlines succeed. -/
theorem saturate_exists (roots : List Value) (sources : List AllEdge)
    (seeds : List (WeightedUnion.Hypothesis inquiry)) :
    ∃ layers, saturate? roots sources seeds = some layers := by
  have mapped (levels : List WeightedUnion.Score) :
      ∃ layers, levels.mapM (close? roots sources seeds) = some layers := by
    induction levels with
    | nil => exact ⟨[], rfl⟩
    | cons level rest ih =>
        obtain ⟨layer, first⟩ := close_exists roots sources seeds level
        obtain ⟨layers, completed⟩ := ih
        exact ⟨layer :: layers, by simp [List.mapM_cons, first, completed]⟩
  exact mapped (WeightedUnion.levels seeds)

end Eggshell.Research.AllUnion

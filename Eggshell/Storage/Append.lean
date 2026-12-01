module
public import Eggshell.Graph
@[expose] public section

namespace Eggshell.Storage.Append

/-- Exact membership is the contract of the rebuildable root index. Content
addresses implement that contract at the checked immutable-object boundary. -/
def suffix [BEq α] (contains : α → Bool) (added : List α) : List α :=
  (added.filter (!contains ·)).eraseDups

theorem suffix_exact [BEq α] [LawfulBEq α] (previous added : List α)
    (contains : α → Bool) (exact : ∀ value, contains value = previous.contains value) :
    previous.eraseDups ++ suffix contains added = (previous ++ added).eraseDups := by
  simp only [suffix, exact]
  rw [List.eraseDups_append]
  rfl

theorem append_preserves_existing [BEq α] [LawfulBEq α] (previous added : List α)
    (value : α) (present : value ∈ previous) :
    value ∈ (previous ++ added).eraseDups := by simp [present]

theorem append_replay [BEq α] [LawfulBEq α] (previous added : List α) :
    suffix (previous ++ added).eraseDups.contains added = [] := by
  have empty : added.filter (!(previous ++ added).eraseDups.contains ·) = [] := by
    apply List.filter_eq_nil_iff.mpr
    intro value present
    simp [present]
  unfold suffix
  rw [empty]
  rfl

/-- Persisting an index between pages changes neither deduplication nor root
order. `suffix` is the operation used by the durable index checkpoint writer. -/
theorem checkpoint_composition [BEq α] [LawfulBEq α]
    (previous first second : List α) :
    previous.eraseDups ++ suffix previous.contains first ++
        suffix (previous ++ first).contains second =
      (previous ++ first ++ second).eraseDups := by
  rw [suffix_exact previous first previous.contains (fun _ => rfl)]
  exact suffix_exact (previous ++ first) second (previous ++ first).contains (fun _ => rfl)

end Eggshell.Storage.Append

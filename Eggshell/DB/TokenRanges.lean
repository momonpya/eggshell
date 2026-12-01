module

public import Eggshell.LogicalText
public import Lean.Data.Json.FromToJson

@[expose] public section
namespace Eggshell.DB.TokenRanges

@[elab_as_elim] theorem snocInduction {motive : List α → Prop}
    (nil : motive [])
    (append_singleton : ∀ characters last, motive characters → motive (characters ++ [last]))
    (characters : List α) : motive characters := by
  have reversed : ∀ items : List α, motive items.reverse := by
    intro items
    induction items with
    | nil => exact nil
    | cons last rest ih => simpa using append_singleton rest.reverse last ih
  simpa using reversed characters.reverse

/-- An ASCII word is represented by source coordinates, including its last
non-dot byte. Neither a large word nor a run of trailing dots is buffered. -/
structure Trim where
  total : Nat := 0
  kept : Nat := 0
  deriving Repr, DecidableEq, Lean.ToJson, Lean.FromJson

def Trim.step (state : Trim) (character : Char) : Trim :=
  ⟨state.total + 1, if character = '.' then state.kept else state.total + 1⟩

def summary (characters : List Char) : Trim := characters.foldl Trim.step {}

theorem summary_exact (characters : List Char) :
    (summary characters).total = characters.length ∧
    (summary characters).kept ≤ characters.length ∧
    characters.take (summary characters).kept = LogicalText.dropTrailingDots characters := by
  induction characters using snocInduction with
  | nil => simp [summary, LogicalText.dropTrailingDots]
  | append_singleton characters last ih =>
    have total := ih.1
    have bound := ih.2.1
    have meaning := ih.2.2
    simp only [summary, List.foldl_append, List.foldl_cons, List.foldl_nil]
    change (Trim.step (summary characters) last).total = (characters ++ [last]).length ∧
      (Trim.step (summary characters) last).kept ≤ (characters ++ [last]).length ∧
      (characters ++ [last]).take (Trim.step (summary characters) last).kept = _
    by_cases dot : last = '.'
    · subst last
      refine ⟨by simp [Trim.step, total], by simp only [Trim.step, ↓reduceIte]; simp; omega, ?_⟩
      simpa [Trim.step, LogicalText.dropTrailingDots, List.take_append_of_le_length bound] using meaning
    · simp [Trim.step, dot, total, LogicalText.dropTrailingDots]
      exact List.take_of_length_le (by simp)

/-- Removing a fixed spelling prefix commutes with trimming terminal dots.
This lets the runtime represent leading `./` and arbitrarily long suffixes
only by coordinates in the immutable original word. -/
theorem trim_drop (characters : List Char) (count : Nat) :
    LogicalText.dropTrailingDots (characters.drop count) =
      (LogicalText.dropTrailingDots characters).drop count := by
  induction characters using snocInduction with
  | nil => simp [LogicalText.dropTrailingDots]
  | append_singleton characters last ih =>
    by_cases dot : last = '.'
    · subst last
      by_cases inside : count ≤ characters.length
      · rw [List.drop_append_of_le_length inside]
        simpa [LogicalText.dropTrailingDots] using ih
      · have after : characters.length + 1 ≤ count := by omega
        have trimmed : (LogicalText.dropTrailingDots (characters ++ ['.'])).length ≤ count := by
          have lengthBound : (LogicalText.dropTrailingDots (characters ++ ['.'])).length ≤
              (characters ++ ['.']).length := by
            rw [← (summary_exact (characters ++ ['.'])).2.2]
            simp only [List.length_take]
            exact Nat.min_le_right _ _
          simpa using Nat.le_trans lengthBound (by simpa using after)
        rw [List.drop_eq_nil_of_le (by simpa using after), List.drop_eq_nil_of_le trimmed]
        rfl
    · by_cases inside : count ≤ characters.length
      · rw [List.drop_append_of_le_length inside]
        simp [LogicalText.dropTrailingDots, dot, List.drop_append_of_le_length inside]
      · have after : characters.length + 1 ≤ count := by omega
        have empty : (characters ++ [last]).drop count = [] :=
          List.drop_eq_nil_of_le (by simpa using after)
        simp [LogicalText.dropTrailingDots, dot, empty]

theorem canonical_range (text : String) :
    LogicalText.canonicalAsciiCompound text = String.ofList
      ((text.toList.take (summary text.toList).kept).drop
        (if text.startsWith "./" then 2 else 0)) := by
  rw [LogicalText.canonicalAsciiCompound_exact, (summary_exact text.toList).2.2]
  congr 1
  split <;> simp [trim_drop]

end Eggshell.DB.TokenRanges

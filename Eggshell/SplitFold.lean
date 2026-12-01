/-
The cursor algorithm and termination argument are adapted from Lean's
Init.Data.String.Legacy (Copyright Microsoft Corporation, Apache 2.0).
-/
module

public import Std
import all Init.Data.String.Legacy

@[expose] public section
namespace Eggshell.SplitFold

/-- A fold version of Lean's legacy splitter. It uses the same matching and
UTF-8 cursor transitions, emitting one completed part at a time. -/
def visit (source separator : String) (begin cursor matched : String.Pos.Raw)
    (emit : α → String → α) (state : α) : α :=
  if cursor.atEnd source then emit state (begin.extract source cursor)
  else if cursor.get source == matched.get separator then
    let next := cursor.next source
    let matchedNext := matched.next separator
    if matchedNext.atEnd separator then
      visit source separator next next 0 emit (emit state (begin.extract source (next.unoffsetBy matchedNext)))
    else visit source separator begin next matchedNext emit state
  else visit source separator begin ((cursor.unoffsetBy matched).next source) 0 emit state
termination_by (source.rawEndPos.1 - matched.byteDistance cursor, separator.rawEndPos.1 - matched.1)
decreasing_by
  focus
    rename_i h _ _
    left; exact Nat.sub_lt_sub_left
      (Nat.lt_of_le_of_lt (Nat.sub_le ..) (Nat.gt_of_not_le (mt decide_eq_true h)))
      (Nat.lt_of_le_of_lt (Nat.sub_le ..) (String.Pos.Raw.lt_next source _))
  focus
    rename_i _ eq h'
    rw [show (matched.next separator).byteDistance (cursor.next source) = matched.byteDistance cursor by
      change (_ + Char.utf8Size _) - (_ + Char.utf8Size _) = _
      rw [(beq_iff_eq ..).1 eq, Nat.add_sub_add_right]; rfl]
    right; exact Nat.sub_lt_sub_left
      (Nat.lt_of_le_of_lt (Nat.le_add_right ..) (Nat.gt_of_not_le (mt decide_eq_true h')))
      (String.Pos.Raw.lt_next separator _)
  focus
    rename_i h _
    left; exact Nat.sub_lt_sub_left
      (Nat.lt_of_le_of_lt (Nat.sub_le ..) (Nat.gt_of_not_le (mt decide_eq_true h)))
      (String.Pos.Raw.lt_next source _)

def fold (source separator : String) (emit : α → String → α) (initial : α) : α :=
  if separator == "" then emit initial source else visit source separator 0 0 0 emit initial

theorem visit_exact (source separator : String) (begin cursor matched : String.Pos.Raw)
    (reversed : List String) (emit : α → String → α) (initial : α) :
    visit source separator begin cursor matched emit (reversed.reverse.foldl emit initial) =
      (String.splitOnAux source separator begin cursor matched reversed).foldl emit initial := by
  fun_induction String.splitOnAux source separator begin cursor matched reversed with
  | case1 b i j r final =>
    rw [visit]
    simp only [final, ↓reduceIte]
    change emit (List.foldl emit initial r.reverse) _ =
      List.foldl emit initial (_ :: r).reverse
    simp only [List.reverse_cons, List.foldl_append, List.foldl_cons, List.foldl_nil]
  | case2 =>
    rename_i b i j r final same next matchedNext done ih
    dsimp only [matchedNext] at done
    rw [visit]
    simp only [final, same, done, Bool.false_eq_true, ↓reduceIte]
    simpa only [List.reverse_cons, List.foldl_append, List.foldl_cons, List.foldl_nil] using ih
  | case3 =>
    rename_i b i j r final same next matchedNext ongoing ih
    dsimp only [matchedNext] at ongoing
    rw [visit]
    simp only [final, same, ongoing, Bool.false_eq_true, ↓reduceIte]
    exact ih
  | case4 b i j r final different ih =>
    rw [visit]
    simp only [final, different]
    exact ih

theorem fold_exact (source separator : String) (emit : α → String → α) (initial : α) :
    fold source separator emit initial = (source.splitOn separator).foldl emit initial := by
  unfold fold String.splitOn
  split
  · rfl
  · simpa using visit_exact source separator 0 0 0 [] emit initial

end Eggshell.SplitFold

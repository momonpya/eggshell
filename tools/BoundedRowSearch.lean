module

public import Std

@[expose] public section

namespace Eggshell.BoundedRowSearch

variable {α : Type} {key : α → Nat}

/-- Search immutable rows in their original order. A branch carries the
inclusive coordinate bounds of all rows under it. Equal coordinates and
arbitrary order within a block are both allowed. -/
inductive Tree (α : Type) where
  | leaf (rows : List α)
  | branch (low high : Nat) (left right : Tree α)

def Tree.rows : Tree α → List α
  | .leaf rows => rows
  | .branch _ _ left right => left.rows ++ right.rows

def Tree.valid (key : α → Nat) : Tree α → Prop
  | .leaf _ => True
  | .branch low high left right =>
      (∀ row ∈ left.rows ++ right.rows, low ≤ key row ∧ key row ≤ high) ∧
        left.valid key ∧ right.valid key

structure Index (key : α → Nat) (rows : List α) where
  tree : Tree α
  exact : tree.rows = rows
  valid : tree.valid key
  low : Nat
  high : Nat
  bounds : ∀ row ∈ rows, low ≤ key row ∧ key row ≤ high

def leaf (key : α → Nat) (rows : List α) : Index key rows :=
  let low := ((rows.map key).min?).getD 0
  let high := ((rows.map key).max?).getD 0
  ⟨.leaf rows,rfl,trivial,low,high,by
    intro row member
    have included : key row ∈ rows.map key := List.mem_map_of_mem member
    have nonempty : rows.map key ≠ [] := List.ne_nil_of_mem included
    simpa [low, high, List.min?_eq_some_min nonempty, List.max?_eq_some_max nonempty] using
      And.intro (List.min_le_of_mem included) (List.le_max_of_mem included)⟩

def join {key : α → Nat} {xs ys : List α}
    (left : Index key xs) (right : Index key ys) : Index key (xs ++ ys) :=
  let lo := min left.low right.low
  let hi := max left.high right.high
  have bounds : ∀ row ∈ xs ++ ys, lo ≤ key row ∧ key row ≤ hi := by
    intro row member
    rcases List.mem_append.mp member with inLeft | inRight
    · exact ⟨Nat.le_trans (Nat.min_le_left ..) (left.bounds row inLeft).1,
        Nat.le_trans (left.bounds row inLeft).2 (Nat.le_max_left ..)⟩
    · exact ⟨Nat.le_trans (Nat.min_le_right ..) (right.bounds row inRight).1,
        Nat.le_trans (right.bounds row inRight).2 (Nat.le_max_right ..)⟩
  ⟨.branch lo hi left.tree right.tree, by simp [Tree.rows,left.exact,right.exact],
    ⟨by simpa only [left.exact,right.exact] using bounds,left.valid,right.valid⟩,lo,hi,bounds⟩

def build (key : α → Nat) (rows : List α) : Nat → Index key rows
  | 0 => leaf key rows
  | depth + 1 =>
    if rows.length ≤ 24 then leaf key rows else
      let middle := rows.length / 2
      let combined := join (build key (rows.take middle) depth) (build key (rows.drop middle) depth)
      List.take_append_drop middle rows ▸ combined

def make (key : α → Nat) (rows : List α) : Index key rows :=
  build key rows rows.length.log2

/-- Branch bounds can reject rows even when the predicate has extra
requirements. Only an impossible coordinate interval may skip a branch. -/
def Tree.find (last : Bool) (low high : Nat) (predicate : α → Bool) :
    Tree α → Option α
  | .leaf rows => (if last then rows.reverse else rows).find? predicate
  | .branch first limit left right =>
    if high < first || limit < low then none
    else if last then (right.find last low high predicate).orElse fun _ =>
      left.find last low high predicate
    else (left.find last low high predicate).orElse fun _ =>
      right.find last low high predicate

private theorem Tree.find_exact (tree : Tree α) (valid : tree.valid key)
    (last : Bool) (low high : Nat) (predicate : α → Bool)
    (inside : ∀ row ∈ tree.rows, predicate row = true → low ≤ key row ∧ key row ≤ high) :
    tree.find last low high predicate =
      (if last then tree.rows.reverse else tree.rows).find? predicate := by
  induction tree with
  | leaf rows => rfl
  | branch first limit left right lh rh =>
    obtain ⟨bounds,lvalid,rvalid⟩ := valid
    unfold Tree.find
    split
    · rename_i outside
      have none : ∀ row ∈ left.rows ++ right.rows, predicate row ≠ true := by
        intro row member found
        have rowBounds := bounds row member
        have searchBounds := inside row member found
        simp only [Bool.or_eq_true, decide_eq_true_eq] at outside
        rcases outside with below | above <;> omega
      cases last <;> symm <;> apply List.find?_eq_none.mpr <;>
        simpa [Tree.rows, List.mem_reverse, or_comm] using none
    · have l := lh lvalid fun row member => inside row (List.mem_append_left _ member)
      have r := rh rvalid fun row member => inside row (List.mem_append_right _ member)
      cases last <;> simp only [Bool.false_eq_true, ↓reduceIte, l, r, Tree.rows,
        List.reverse_append, List.find?_append, Option.orElse_eq_or]

variable {rows : List α}

@[inline] def Index.find (index : Index key rows) (last : Bool) (low high : Nat)
    (predicate : α → Bool)
    (_ : ∀ row ∈ rows, predicate row = true → low ≤ key row ∧ key row ≤ high) : Option α :=
  index.tree.find last low high predicate

theorem Index.find_exact (index : Index key rows) (last : Bool) (low high : Nat)
    (predicate : α → Bool) (inside : ∀ row ∈ rows, predicate row = true →
      low ≤ key row ∧ key row ≤ high) :
    index.find last low high predicate inside = (if last then rows.reverse else rows).find? predicate := by
  unfold Index.find
  rw [index.tree.find_exact index.valid _ _ _ _ (by simpa only [index.exact] using inside),index.exact]

/-- Interchangeable readers carry the equality with the linear specification.
A caller can elect when to prepare an index without changing any selection. -/
structure Search (key : α → Nat) (rows : List α) where
  run : (last : Bool) → (low high : Nat) → (predicate : α → Bool) →
    (∀ row ∈ rows, predicate row = true → low ≤ key row ∧ key row ≤ high) → Option α
  exact : ∀ last low high predicate inside,
    run last low high predicate inside = (if last then rows.reverse else rows).find? predicate

def linear (key : α → Nat) (rows : List α) : Search key rows :=
  ⟨fun last _ _ predicate _ => (if last then rows.reverse else rows).find? predicate,fun _ _ _ _ _ => rfl⟩

def indexed (key : α → Nat) (rows : List α) : Search key rows :=
  let index := make key rows
  ⟨index.find,index.find_exact⟩

theorem Search.canonical (search : Search key rows) : search = linear key rows := by
  obtain ⟨run,exact⟩ := search
  have h : run = (linear key rows).run := by
    funext last low high predicate inside
    exact exact last low high predicate inside
  cases h
  rfl

end Eggshell.BoundedRowSearch

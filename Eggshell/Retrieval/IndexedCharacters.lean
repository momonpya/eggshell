module

public import Std

@[expose] public section
namespace Eggshell

namespace CharacterPositions

def stride : Nat := 64

theorem nextn_add {source : String} (position : source.Pos) (first count : Nat) :
    (position.nextn first).nextn count = position.nextn (first+count) := by
  induction first generalizing position with
  | zero => simp
  | succ first ih =>
    rw [Nat.succ_add, Nat.succ_eq_add_one, String.Pos.nextn_add_one, String.Pos.nextn_add_one]
    split
    · simp_all
    · exact ih _

/-- Retain a valid UTF-8 position every 64 characters. The proof links the
array index to the original string, including multibyte characters. -/
structure Table (source : String) where
  offsets : Array source.Pos
  exact : ∀ index (inside : index < offsets.size),
    offsets[index] = source.startPos.nextn (index*stride)

def Table.push (table : Table source) (cursor : source.Pos)
    (exact : cursor = source.startPos.nextn (table.offsets.size*stride)) : Table source :=
  ⟨table.offsets.push cursor,by
    intro index inside
    by_cases prior : index < table.offsets.size
    · simpa only [Array.getElem_push_lt prior] using table.exact index prior
    · have last : index = table.offsets.size := by simp at inside; omega
      subst index
      simpa using exact⟩

def buildFrom (table : Table source) (cursor : source.Pos)
    (exact : cursor = source.startPos.nextn (table.offsets.size*stride)) :
    Nat → Table source
  | 0 => table
  | remaining + 1 =>
      buildFrom (table.push cursor exact) (cursor.nextn stride)
        (by
          simp only [Table.push,Array.size_push]
          rw [exact,nextn_add,Nat.add_mul,Nat.one_mul]) remaining

def build (source : String) : Table source :=
  buildFrom ⟨#[],by simp⟩ source.startPos (by simp) (source.length/stride+1)

def Table.at (table : Table source) (position : Nat) : source.Pos :=
  let page := position / stride
  if inside : page < table.offsets.size then
    table.offsets[page]'inside |>.nextn (position % stride)
  else source.startPos.nextn position

theorem Table.at_exact (table : Table source) (position : Nat) :
    table.at position = source.startPos.nextn position := by
  unfold Table.at
  dsimp only
  split
  · rw [table.exact,nextn_add]
    congr 1
    simpa [Nat.mul_comm,Nat.add_comm] using Nat.mod_add_div position stride
  · rfl

/-- Native extraction between character-defined UTF-8 positions returns the
same text as the character-based drop and take, including clamped bounds. -/
theorem extract_characters (source : String) (first count : Nat) :
    source.extract (source.startPos.nextn first) (source.startPos.nextn (first+count)) =
      ((source.drop first).take count).copy := by
  let before := String.ofList (source.toList.take first)
  let rest := String.ofList (source.toList.drop first)
  let part := String.ofList (rest.toList.take count)
  let after := String.ofList (rest.toList.drop count)
  have start := source.splits_nextn_startPos first
  have stop := start.nextn count
  have splitRest : rest = part ++ after := by
    simp only [part,after,← String.ofList_append,List.take_append_drop,String.ofList_toList]
  have begin : (source.startPos.nextn first).Splits before (part ++ after) := by
    change (source.startPos.nextn first).Splits before rest at start
    rw [← splitRest]
    exact start
  have finish : ((source.startPos.nextn first).nextn count).Splits (before ++ part) after :=
    stop
  obtain ⟨ordered,found⟩ := String.copy_slice_eq_iff_splits.mpr ⟨before,after,begin,finish⟩
  rw [← nextn_add,String.extract_eq_copy_slice _ _ ordered,found]
  apply String.ext
  simp [part,rest]

end CharacterPositions

/-- Sparse byte positions replace a dense boxed character array. The indexed
source owns the immutable string, so fragments are copied from its bytes. -/
structure IndexedCharacters (source : String) where
  table : Thunk (CharacterPositions.Table source)
  exact : table.get = CharacterPositions.build source

@[noinline] def IndexedCharacters.make (source : String) : IndexedCharacters source :=
  ⟨⟨fun _ => CharacterPositions.build source⟩, rfl⟩

theorem IndexedCharacters.is_canonical (indexed : IndexedCharacters source) :
    indexed = make source := by
  cases indexed with
  | mk table exact =>
    have same : table = ⟨fun _ => CharacterPositions.build source⟩ := Thunk.ext exact
    subst table
    rfl

def IndexedCharacters.position (indexed : IndexedCharacters source) (position : Nat) : source.Pos :=
  if position < CharacterPositions.stride then source.startPos.nextn position
  else indexed.table.get.at position

theorem IndexedCharacters.position_exact (indexed : IndexedCharacters source) (position : Nat) :
    indexed.position position = source.startPos.nextn position := by
  simp [IndexedCharacters.position,CharacterPositions.Table.at_exact]

def IndexedCharacters.slice (indexed : IndexedCharacters source) (first count : Nat) : String :=
  source.extract (indexed.position first) (indexed.position (first+count))

theorem IndexedCharacters.slice_exact (indexed : IndexedCharacters source) (first count : Nat) :
    indexed.slice first count = ((source.drop first).take count).copy := by
  simp [IndexedCharacters.slice,IndexedCharacters.position_exact,CharacterPositions.extract_characters]

theorem IndexedCharacters.prefix_exact (indexed : IndexedCharacters source) (count : Nat) :
    indexed.slice 0 count = (source.take count).copy := by
  rw [IndexedCharacters.slice_exact]
  apply String.ext
  simp

/-- A decision over indexed slices certifies the exact original String slices.
The equality transport erases; only bounded slice work remains at runtime. -/
def IndexedCharacters.decide₂ (left : IndexedCharacters a) (first count : Nat)
    (right : IndexedCharacters b) (otherFirst otherCount : Nat)
    (predicate : String → String → Prop) [DecidableRel predicate] :
    Decidable (predicate ((a.drop first).take count).copy ((b.drop otherFirst).take otherCount).copy) :=
  decidable_of_iff (predicate (left.slice first count) (right.slice otherFirst otherCount))
    (by rw [slice_exact, slice_exact])

theorem IndexedCharacters.decide₂_eq (left : IndexedCharacters a) (first count : Nat)
    (right : IndexedCharacters b) (otherFirst otherCount : Nat)
    (predicate : String → String → Prop) [DecidableRel predicate] :
    left.decide₂ first count right otherFirst otherCount predicate =
      (inferInstance : Decidable (predicate ((a.drop first).take count).copy
        ((b.drop otherFirst).take otherCount).copy)) := Subsingleton.elim _ _

def IndexedCharacters.branch₂ (left : IndexedCharacters a) (first count : Nat)
    (right : IndexedCharacters b) (otherFirst otherCount : Nat)
    (predicate : String → String → Prop) [DecidableRel predicate]
    (yes : predicate ((a.drop first).take count).copy ((b.drop otherFirst).take otherCount).copy → γ)
    (no : ¬predicate ((a.drop first).take count).copy ((b.drop otherFirst).take otherCount).copy → γ) : γ :=
  @dite γ _ (left.decide₂ first count right otherFirst otherCount predicate) yes no

theorem IndexedCharacters.branch₂_exact (left : IndexedCharacters a) (first count : Nat)
    (right : IndexedCharacters b) (otherFirst otherCount : Nat)
    (predicate : String → String → Prop) [DecidableRel predicate]
    (yes : predicate ((a.drop first).take count).copy ((b.drop otherFirst).take otherCount).copy → γ)
    (no : ¬predicate ((a.drop first).take count).copy ((b.drop otherFirst).take otherCount).copy → γ) :
    left.branch₂ first count right otherFirst otherCount predicate yes no =
      if h : predicate ((a.drop first).take count).copy ((b.drop otherFirst).take otherCount).copy then
        yes h else no h := by
  unfold branch₂
  rw [decide₂_eq]

end Eggshell

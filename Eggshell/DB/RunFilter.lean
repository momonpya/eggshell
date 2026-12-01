module

public import Eggshell.DB.Wire
public import Eggshell.DB.Radix

@[expose] public section
namespace Eggshell.DB.RunFilter

def bitCount : Nat := 8192
def width : Nat := 13

/-- Five disjoint slices of the already content-hashed row key. Modulo is
kept in the definition so every possible radix key, including malformed short
keys, still produces an in-range probe. -/
def indexAt (key : Radix.Key) (offset : Nat) : Nat :=
  ((key.drop offset).take width).foldl
    (fun value bit => 2 * value + if bit then 1 else 0) 0 % bitCount

def indices (key : Radix.Key) : List Nat :=
  [indexAt key 0, indexAt key 13, indexAt key 26, indexAt key 39, indexAt key 52]

theorem indexAt_lt (key : Radix.Key) (offset : Nat) : indexAt key offset < bitCount := by
  exact Nat.mod_lt _ (by decide)

theorem indices_bounded (key : Radix.Key) : ∀ index ∈ indices key, index < bitCount := by
  intro index member
  simp only [indices, List.mem_cons, List.not_mem_nil, or_false] at member
  rcases member with rfl | rfl | rfl | rfl | rfl <;> apply indexAt_lt

structure Filter where
  bits : Array Bool
  deriving BEq, DecidableEq

def Filter.valid (filter : Filter) : Bool := filter.bits.size == bitCount

def empty : Filter := ⟨Array.replicate bitCount false⟩

def Filter.insertAt (filter : Filter) (index : Nat) : Filter :=
  ⟨filter.bits.set! index true⟩

def Filter.insert (filter : Filter) (key : Radix.Key) : Filter :=
  (indices key).foldl Filter.insertAt filter

def Filter.Contains (filter : Filter) (index : Nat) : Prop :=
  filter.bits[index]? = some true

theorem Filter.Contains.lt_size {filter : Filter} {index : Nat}
    (present : filter.Contains index) :
    index < filter.bits.size := by
  by_cases inside : index < filter.bits.size
  · exact inside
  · unfold Filter.Contains at present
    rw [Array.getElem?_eq_none (Nat.le_of_not_gt inside)] at present
    contradiction

theorem Filter.insertAt_has (filter : Filter) (index : Nat)
    (valid : filter.valid = true) (bounded : index < bitCount) :
    (filter.insertAt index).Contains index := by
  have sized : filter.bits.size = bitCount := by simpa [Filter.valid] using valid
  have inside : index < filter.bits.size := by rw [sized]; exact bounded
  simp [Filter.insertAt, Filter.Contains, Array.set!, inside]

theorem Filter.insertAt_preserves (filter : Filter) (added index : Nat)
    (present : filter.Contains index) : (filter.insertAt added).Contains index := by
  unfold Filter.insertAt Filter.Contains
  change (filter.bits.setIfInBounds added true)[index]? = some true
  rw [Array.getElem?_setIfInBounds]
  by_cases same : added = index
  · subst index
    simp [Filter.Contains.lt_size present]
  · rw [if_neg same]
    exact present

theorem Filter.insertAt_valid (filter : Filter) (index : Nat)
    (valid : filter.valid = true) : (filter.insertAt index).valid = true := by
  unfold Filter.insertAt Filter.valid
  change ((filter.bits.setIfInBounds index true).size == bitCount) = true
  rw [Array.size_setIfInBounds]
  exact valid

theorem Filter.fold_preserves (filter : Filter) (added : List Nat) (index : Nat)
    (present : filter.Contains index) :
    (added.foldl Filter.insertAt filter).Contains index := by
  induction added generalizing filter with
  | nil => exact present
  | cons head tail ih =>
      exact ih (filter.insertAt head) (filter.insertAt_preserves head index present)

theorem Filter.fold_has (filter : Filter) (added : List Nat) (index : Nat)
    (valid : filter.valid = true) (member : index ∈ added)
    (bounded : ∀ item ∈ added, item < bitCount) :
    (added.foldl Filter.insertAt filter).Contains index := by
  induction added generalizing filter with
  | nil => contradiction
  | cons head tail ih =>
      rcases List.mem_cons.mp member with rfl | member
      · change (tail.foldl Filter.insertAt (filter.insertAt index)).Contains index
        apply Filter.fold_preserves
        exact filter.insertAt_has index valid (bounded index (by simp))
      · exact ih (filter.insertAt head) (filter.insertAt_valid head valid) member
          (fun item present => bounded item (by simp [present]))

def Filter.mayContain (filter : Filter) (key : Radix.Key) : Bool :=
  (indices key).all fun index => filter.bits[index]? == some true

theorem Filter.insert_mayContain (filter : Filter) (key : Radix.Key) :
    filter.valid = true → (filter.insert key).mayContain key = true := by
  intro valid
  apply List.all_eq_true.mpr
  intro index member
  exact beq_iff_eq.mpr (Filter.fold_has filter (indices key) index valid member (indices_bounded key))

theorem Filter.foldInsertAt_valid (filter : Filter) (items : List Nat)
    (valid : filter.valid = true) :
    (items.foldl Filter.insertAt filter).valid = true := by
  induction items generalizing filter with
  | nil => exact valid
  | cons index rest ih =>
      exact ih (filter.insertAt index) (filter.insertAt_valid index valid)

theorem Filter.insert_valid (filter : Filter) (key : Radix.Key)
    (valid : filter.valid = true) : (filter.insert key).valid = true := by
  exact Filter.foldInsertAt_valid filter (indices key) valid

theorem Filter.insert_preserves (filter : Filter) (added query : Radix.Key)
    (present : filter.mayContain query = true) :
    (filter.insert added).mayContain query = true := by
  apply List.all_eq_true.mpr
  intro index member
  have before : filter.Contains index := beq_iff_eq.mp
    (List.all_eq_true.mp present index member)
  exact beq_iff_eq.mpr (Filter.fold_preserves filter (indices added) index before)

def ofKeys (keys : List Radix.Key) : Filter := keys.foldl Filter.insert empty

theorem Filter.foldInsert_valid (filter : Filter) (keys : List Radix.Key)
    (valid : filter.valid = true) :
    (keys.foldl Filter.insert filter).valid = true := by
  induction keys generalizing filter with
  | nil => exact valid
  | cons key rest ih =>
      apply ih
      exact Filter.insert_valid (filter := filter) (key := key) valid

theorem Filter.foldInsert_preserves (filter : Filter) (keys : List Radix.Key)
    (query : Radix.Key) (present : filter.mayContain query = true) :
    (keys.foldl Filter.insert filter).mayContain query = true := by
  induction keys generalizing filter with
  | nil => exact present
  | cons key rest ih =>
      apply ih
      exact Filter.insert_preserves (filter := filter) (added := key)
        (query := query) present

theorem Filter.foldInsert_has (filter : Filter) (keys : List Radix.Key)
    (query : Radix.Key) (valid : filter.valid = true) (member : query ∈ keys) :
    (keys.foldl Filter.insert filter).mayContain query = true := by
  obtain ⟨before, after, rfl⟩ := List.append_of_mem member
  rw [List.foldl_append]
  rw [List.foldl_cons]
  have beforeValid : (before.foldl Filter.insert filter).valid = true :=
    Filter.foldInsert_valid filter before valid
  have first : ((before.foldl Filter.insert filter).insert query).mayContain query = true :=
    Filter.insert_mayContain (filter := before.foldl Filter.insert filter)
      (key := query) beforeValid
  exact Filter.foldInsert_preserves
    (filter := (before.foldl Filter.insert filter).insert query)
    (keys := after) (query := query) first

theorem ofKeys_valid (keys : List Radix.Key) : (ofKeys keys).valid = true := by
  apply Filter.foldInsert_valid
  simp [empty, Filter.valid, bitCount]

theorem ofKeys_mayContain (keys : List Radix.Key) (key : Radix.Key)
    (member : key ∈ keys) : (ofKeys keys).mayContain key = true := by
  apply Filter.foldInsert_has
  · simp [empty, Filter.valid, bitCount]
  · exact member

def union (left right : Filter) : Filter :=
  ⟨Array.ofFn fun index : Fin bitCount => left.bits[index.val]! || right.bits[index.val]!⟩

theorem union_valid (left right : Filter) : (union left right).valid = true := by
  simp [union, Filter.valid, bitCount]

theorem union_left_mayContain (left right : Filter) (key : Radix.Key)
    (present : left.mayContain key = true) :
    (union left right).mayContain key = true := by
  apply List.all_eq_true.mpr
  intro index member
  have bounded : index < bitCount := indices_bounded key index member
  have before : left.bits[index]? = some true :=
    beq_iff_eq.mp (List.all_eq_true.mp present index member)
  obtain ⟨inside, exactLeft⟩ := Array.getElem?_eq_some_iff.mp before
  have leftTrue : left.bits[index]! = true := by
    rw [getElem!_pos left.bits index inside]
    exact exactLeft
  apply beq_iff_eq.mpr
  simp [union, bounded, leftTrue]

theorem union_right_mayContain (left right : Filter) (key : Radix.Key)
    (present : right.mayContain key = true) :
    (union left right).mayContain key = true := by
  apply List.all_eq_true.mpr
  intro index member
  have bounded : index < bitCount := indices_bounded key index member
  have before : right.bits[index]? = some true :=
    beq_iff_eq.mp (List.all_eq_true.mp present index member)
  obtain ⟨inside, exactRight⟩ := Array.getElem?_eq_some_iff.mp before
  have rightTrue : right.bits[index]! = true := by
    rw [getElem!_pos right.bits index inside]
    exact exactRight
  apply beq_iff_eq.mpr
  simp [union, bounded, rightTrue]

def Filter.encode (filter : Filter) : String :=
  Wire.hex (Wire.packBits filter.bits.toList)

def decode (text : String) : Except String Filter := do
  let packed ← Wire.fromHex text
  let values := Wire.unpackBits packed bitCount
  if _exact : values.length = bitCount then
    unless Wire.packBits values == packed do throw "invalid object-run negative filter padding"
    pure ⟨values.toArray⟩
  else throw "invalid object-run negative filter length"

theorem encode_exact (filter : Filter) (valid : filter.valid = true) :
    decode filter.encode = .ok filter := by
  have size : filter.bits.toList.length = bitCount := by
    simpa [Filter.valid] using valid
  have exactBits : Wire.unpackBits (Wire.packBits filter.bits.toList) bitCount =
      filter.bits.toList := by
    simpa [Wire.unpackBits, size] using Wire.bits_exact filter.bits.toList
  unfold Filter.encode decode
  rw [Wire.hex_exact]
  change (if (Wire.unpackBits (Wire.packBits filter.bits.toList) bitCount).length = bitCount then
      if Wire.packBits (Wire.unpackBits (Wire.packBits filter.bits.toList) bitCount) ==
          Wire.packBits filter.bits.toList then
        (Except.ok ⟨(Wire.unpackBits (Wire.packBits filter.bits.toList) bitCount).toArray⟩ :
          Except String Filter)
      else Except.error "invalid object-run negative filter padding"
    else Except.error "invalid object-run negative filter length") = Except.ok filter
  rw [exactBits]
  simp [size, Array.toArray_toList]

end Eggshell.DB.RunFilter

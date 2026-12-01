module

public import Eggshell.DB.Radix
public import Eggshell.DB.Wire
public import Eggshell.Storage.Objects

@[expose] public section
namespace Eggshell.DB
open Storage

/-- Small routing prefixes live in the page that uses them. Large prefixes
retain a slice of a chunked object, so splitting never reads the entire key. -/
inductive StemBacking where
  | inline (bits : Radix.Key)
  | external (source : ObjectRef)
  deriving BEq, DecidableEq

def inlineStemBits : Nat := 2048

theorem packed_stem_size (bits : Radix.Key) :
    (Wire.packBits bits).length = (bits.length + 7) / 8 := by
  fun_induction Wire.packBits bits with
  | case1 | case2 | case3 | case4 | case5 | case6 | case7 | case8 => simp
  | case9 a b c d e f g h rest ih =>
    simp only [List.length_cons, ih]
    omega

structure Stem where
  backing : StemBacking
  start : Nat
  count : Nat
  deriving BEq, DecidableEq

def Stem.dependencies (stem : Stem) : List ObjectRef :=
  match stem.backing with
  | .inline _ => []
  | .external source => [source]

def Stem.valid (stem : Stem) : Bool :=
  match stem.backing with
  | .inline bits => bits.length ≤ inlineStemBits && stem.start + stem.count ≤ bits.length
  | .external source => stem.start + stem.count ≤ source.bytes

theorem Stem.inline_storage_bound (bits : Radix.Key) (start count : Nat)
    (valid : (Stem.mk (.inline bits) start count).valid = true) :
    (Wire.packBits bits).length ≤ 256 := by
  simp only [Stem.valid, Bool.and_eq_true, decide_eq_true_eq] at valid
  rw [packed_stem_size]
  simp only [inlineStemBits] at valid
  omega

def Stem.embedded (bits : Radix.Key) : Stem := ⟨.inline bits, 0, bits.length⟩

def Stem.drop (stem : Stem) (count : Nat) : Stem :=
  {stem with start := stem.start + min count stem.count, count := stem.count - count}

theorem Stem.drop_valid (stem : Stem) (count : Nat) (valid : stem.valid = true) :
    (stem.drop count).valid = true := by
  rcases stem with ⟨backing, start, size⟩
  cases backing with
  | inline bits =>
    change (decide (bits.length ≤ inlineStemBits) && decide (start + size ≤ bits.length)) = true at valid
    change (decide (bits.length ≤ inlineStemBits) &&
      decide (start + min count size + (size - count) ≤ bits.length)) = true
    simp only [Bool.and_eq_true, decide_eq_true_eq] at valid ⊢
    exact ⟨valid.1, by omega⟩
  | external source =>
    change decide (start + size ≤ source.bytes) = true at valid
    change decide (start + min count size + (size - count) ≤ source.bytes) = true
    simp only [decide_eq_true_eq] at valid ⊢
    omega

/-- Shared by ordinary lookup, path expansion and Merkle difference walks.
For an embedded prefix this action performs no object-store read. -/
def Stem.readM [Monad m] (fetch : ObjectRef → Nat → Nat → m Radix.Key)
    (stem : Stem) (offset count : Nat) : m Radix.Key :=
  match stem.backing with
  | .inline bits => pure ((bits.drop (stem.start + offset)).take count)
  | .external source => fetch source (stem.start + offset) count

theorem Stem.embedded_read [Monad m] (fetch : ObjectRef → Nat → Nat → m Radix.Key)
    (bits : Radix.Key) (offset count : Nat) :
    (Stem.embedded bits).readM fetch offset count = pure ((bits.drop offset).take count) := by
  simp [embedded, readM]

theorem Stem.drop_read [Monad m] (fetch : ObjectRef → Nat → Nat → m Radix.Key)
    (stem : Stem) (offset count : Nat) (within : offset ≤ stem.count) :
    (stem.drop offset).readM fetch 0 count = stem.readM fetch offset count := by
  cases stem with
  | mk backing start size =>
    cases backing <;> simp_all [drop, readM, Nat.min_eq_left]

structure Page where
  stem : Stem
  value : Option ObjectRef
  zero : Option ObjectRef
  one : Option ObjectRef
  deriving BEq, DecidableEq

def Page.dependencies (page : Page) : List ObjectRef :=
  page.stem.dependencies ++ page.value.toList ++ page.zero.toList ++ page.one.toList

theorem Page.fanout (page : Page) : page.dependencies.length ≤ 4 := by
  rcases page with ⟨⟨backing, start, count⟩, value, zero, one⟩
  cases backing <;> cases value <;> cases zero <;> cases one <;>
    simp [dependencies, Stem.dependencies]

theorem Page.inline_fanout (bits : Radix.Key) (start count : Nat)
    (value zero one : Option ObjectRef) :
    (Page.mk ⟨.inline bits, start, count⟩ value zero one).dependencies.length ≤ 3 := by
  cases value <;> cases zero <;> cases one <;> simp [dependencies, Stem.dependencies]

/-- Reference identities occur exactly once, in the object dependency list.
Metadata holds only packed routing bits, slice coordinates and presence bits. -/
abbrev StemShape := Sum (Radix.Key × Nat × Nat) (Nat × Nat)

def stemShapeCodec : Wire.Codec StemShape :=
  Wire.sum (Wire.bits.product (Wire.natural.product Wire.natural))
    (Wire.natural.product Wire.natural)

def Stem.shape (stem : Stem) : StemShape :=
  match stem.backing with
  | .inline bits => .inl (bits, stem.start, stem.count)
  | .external _ => .inr (stem.start, stem.count)

def restoreStem (shape : StemShape) (refs : List ObjectRef) : Except String (Stem × List ObjectRef) :=
  match shape, refs with
  | .inl (bits, start, count), refs => .ok (⟨.inline bits, start, count⟩, refs)
  | .inr (start, count), source :: refs => .ok (⟨.external source, start, count⟩, refs)
  | .inr _, [] => .error "missing radix stem dependency"

theorem restore_stem_exact (stem : Stem) (tail : List ObjectRef) :
    restoreStem stem.shape (stem.dependencies ++ tail) = .ok (stem, tail) := by
  rcases stem with ⟨backing, start, count⟩
  cases backing <;> rfl

def takeReference (present : Bool) (refs : List ObjectRef) :
    Except String (Option ObjectRef × List ObjectRef) :=
  match present, refs with
  | false, refs => .ok (none, refs)
  | true, ref :: refs => .ok (some ref, refs)
  | true, [] => .error "missing radix page dependency"

theorem take_reference_exact (ref : Option ObjectRef) (tail : List ObjectRef) :
    takeReference ref.isSome (ref.toList ++ tail) = .ok (ref, tail) := by
  cases ref <;> rfl

def Page.shape (page : Page) : StemShape × List Bool :=
  (page.stem.shape, [page.value.isSome, page.zero.isSome, page.one.isSome])

def Page.codec : Wire.Codec (StemShape × List Bool) := stemShapeCodec.product Wire.bits

def Page.restore (shape : StemShape × List Bool) (dependencies : List ObjectRef) : Except String Page := do
  let (stem, dependencies) ← restoreStem shape.1 dependencies
  let [hasValue, hasZero, hasOne] := shape.2 | throw "invalid radix presence bits"
  let (value, dependencies) ← takeReference hasValue dependencies
  let (zero, dependencies) ← takeReference hasZero dependencies
  let (one, dependencies) ← takeReference hasOne dependencies
  unless dependencies.isEmpty && stem.valid do throw "invalid radix stem or dependency count"
  pure ⟨stem, value, zero, one⟩

theorem Page.restore_exact (page : Page) (valid : page.stem.valid = true) :
    Page.restore page.shape page.dependencies = .ok page := by
  rcases page with ⟨stem, value, zero, one⟩
  simp only [restore, shape, dependencies, List.append_assoc, restore_stem_exact]
  simp only [bind, Except.bind, take_reference_exact]
  have last := take_reference_exact one []
  simp only [List.append_nil] at last
  simp [last, valid, pure, Except.pure]

def Page.tag : List Char := "eggshell.radix.page.v2:".toList

def Page.encode (page : Page) : Object :=
  .record (String.ofList (tag ++ Wire.hexChars (codec.encode page.shape))) page.dependencies

def Page.decode (object : Object) : Except String Page := do
  let .record metadata dependencies := object | throw "invalid radix page object"
  unless metadata.toList.take tag.length == tag do throw "invalid radix page format"
  let bytes ← Wire.unhex (metadata.toList.drop tag.length) []
  let (shape, rest) ← codec.decode bytes
  unless rest.isEmpty do throw "trailing radix metadata"
  restore shape dependencies

theorem Page.roundtrip (page : Page) (valid : page.stem.valid = true) :
    Page.decode page.encode = .ok page := by
  have decoded := codec.roundtrip page.shape []
  simp only [List.append_nil] at decoded
  simp [decode, encode, String.toList_ofList, Wire.unhex_exact, decoded,
    restore_exact page valid, bind, Except.bind]

theorem Page.dependency_height (page : Page) (ref : ObjectRef)
    (present : ref ∈ page.dependencies) : ref.height < page.encode.reference.height :=
  record_height_decreases _ _ ref present

end Eggshell.DB

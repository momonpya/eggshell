module

public import Eggshell.DB.DeltaBuffer
public import Eggshell.DB.Wire

@[expose] public section
namespace Eggshell.DB.SortedRun

abbrev Row (α : Type) := Radix.Key × Option α

/-- Values and tombstones are inline in the immutable sorted page. Its
internal rows are neither content objects nor independently indexed pages. -/
def rowCodec (value : Wire.Codec α) : Wire.Codec (Row α) :=
  Wire.bits.product (Wire.optional value)

def pageCodec (value : Wire.Codec α) : Wire.Codec (List (Row α)) :=
  Wire.list (rowCodec value)

def tag : List UInt8 := [69, 71, 82, 1]

def encode (value : Wire.Codec α) (rows : List (Row α)) : ByteArray :=
  (tag ++ (pageCodec value).encode rows).toByteArray

/-- Cache this cost when accepting an individual edit, before it enters the
memtable. Preparing a page can then reject an oversized batch before allocating
its serialized representation or traversing all stored rows. -/
def rowCost (value : Wire.Codec α) (key : Radix.Key) (payload : Option α) : Nat :=
  ((rowCodec value).encode (key, payload)).length

private theorem encoded_rows_size (value : Wire.Codec α) (rows : List (Row α)) :
    ((pageCodec value).encode rows).length =
      (rows.map (fun row => rowCost value row.1 row.2 + 1)).sum + 1 := by
  induction rows with
  | nil => rfl
  | cons row rest ih =>
    change (1 :: (rowCodec value).encode row ++ Wire.encodeList (rowCodec value) rest).length = _
    simp only [List.length_cons, List.length_append, List.map_cons, List.sum_cons]
    change _ + 1 + ((pageCodec value).encode rest).length = _
    rw [ih]
    have head : rowCost value row.1 row.2 = ((rowCodec value).encode row).length := by
      cases row; rfl
    rw [head]
    omega

theorem encoded_size (value : Wire.Codec α) (changes : DeltaBuffer.Map α) :
    (encode value changes.toList).size =
      tag.length + DeltaBuffer.weight (rowCost value) changes + 1 := by
  simp only [encode, List.size_toByteArray, List.length_append]
  rw [encoded_rows_size, ← Nat.add_assoc]
  rfl

/-- Adjacent validation is linear in the bounded page, not quadratic in its
row count. Strict order also forbids two competing values for one key. -/
def ordered : List (Row α) → Bool
  | [] | [_] => true
  | a :: b :: rest => compare a.1 b.1 == .lt && ordered (b :: rest)

theorem ordered_of_pairwise (rows : List (Row α))
    (sorted : rows.Pairwise (fun a b => compare a.1 b.1 = .lt)) : ordered rows = true := by
  induction rows with
  | nil => rfl
  | cons a rest ih =>
    cases rest with
    | nil => rfl
    | cons b rest =>
      have parts := List.pairwise_cons.mp sorted
      simp only [ordered, Bool.and_eq_true, beq_iff_eq]
      exact ⟨parts.1 b (by simp), ih parts.2⟩

/-- The linear check performed by the disk decoder establishes the complete
strict-order premise used by the merge proof; no quadratic runtime check is
needed to connect decoded pages to that specification. -/
theorem pairwise_of_ordered (rows : List (Row α)) (accepted : ordered rows = true) :
    rows.Pairwise (fun a b => compare a.1 b.1 = .lt) := by
  induction rows with
  | nil => exact List.Pairwise.nil
  | cons a rest ih =>
    cases rest with
    | nil => simp
    | cons b rest =>
      simp only [ordered, Bool.and_eq_true, beq_iff_eq] at accepted
      have tail := ih accepted.2
      obtain ⟨afterB, _⟩ := List.pairwise_cons.mp tail
      apply List.pairwise_cons.mpr
      refine ⟨?_, tail⟩
      intro row member
      rcases List.mem_cons.mp member with equal | member
      · subst row; exact accepted.1
      · exact Std.TransCmp.lt_of_lt_of_isLE accepted.1 (by rw [afterB row member]; decide)

def decode (value : Wire.Codec α) (bytes : ByteArray) : Except String (List (Row α)) := do
  unless bytes.size ≤ 65536 do throw "sorted run page exceeds physical page size"
  unless bytes.data.toList.take tag.length == tag do throw "invalid sorted run page format"
  let (rows, rest) ← (pageCodec value).decode (bytes.data.toList.drop tag.length)
  unless rest.isEmpty && ordered rows do throw "unsorted, repeated, or trailing run rows"
  pure rows

theorem roundtrip (value : Wire.Codec α) (rows : List (Row α))
    (size : (encode value rows).size ≤ 65536) (sorted : ordered rows = true) :
    decode value (encode value rows) = .ok rows := by
  have codec := (pageCodec value).roundtrip rows []
  simp only [List.append_nil] at codec
  have sized : tag.length + ((pageCodec value).encode rows).length ≤ 65536 := by
    simpa [encode] using size
  simp [decode, encode, sized, sorted, codec, bind, Except.bind, pure, Except.pure]

def lookup (rows : List (Row α)) (key : Radix.Key) : Option (Option α) :=
  (rows.find? (fun row => row.1 == key)).map (·.2)

theorem lookup_exact (changes : DeltaBuffer.Map α) (key : Radix.Key) :
    lookup changes.toList key = changes[key]? := by
  unfold lookup
  cases found : changes.toList.find? (fun row => row.1 == key) with
  | none =>
    have absent := List.find?_eq_none.mp found
    cases hit : changes[key]? with
    | none => rfl
    | some value =>
      have member := Std.TreeMap.mem_toList_iff_getElem?_eq_some.mpr hit
      have impossible := absent (key, value) member
      simp at impossible
  | some row =>
    have member := List.mem_of_find?_eq_some found
    have same : row.1 = key := by simpa using List.find?_some found
    have value := Std.TreeMap.mem_toList_iff_getElem?_eq_some.mp member
    simpa [same] using value.symm

/-- A page is prepared once. Failure to fit is an explicit split request to
the run builder, not permission to truncate rows or raise a data-size limit. -/
structure Prepared (α : Type) (value : Wire.Codec α) where
  rows : List (Row α)
  bytes : ByteArray
  exact : bytes = encode value rows
  bounded : bytes.size ≤ 65536
  ordered : SortedRun.ordered rows = true

def prepare (value : Wire.Codec α) (buffer : DeltaBuffer.Buffer α (rowCost value)) :
    Option (Prepared α value) :=
  if fits : tag.length + buffer.charged + 1 ≤ 65536 then
    let rows := buffer.changes.toList
    let bytes := encode value rows
    some ⟨rows, bytes, rfl, by
      change (encode value buffer.changes.toList).size ≤ 65536
      rw [encoded_size, ← buffer.exact]
      exact fits, ordered_of_pairwise rows (DeltaBuffer.rows_ordered buffer.changes)⟩
  else none

theorem prepare_rejects_before_encoding (value : Wire.Codec α)
    (buffer : DeltaBuffer.Buffer α (rowCost value))
    (oversize : 65536 < tag.length + buffer.charged + 1) : prepare value buffer = none := by
  simp [prepare, Nat.not_le.mpr oversize]

def Prepared.writeM [Monad m] (page : Prepared α value)
    (append : ByteArray → m ρ) : m ρ := append page.bytes

/-- The physical interface receives one append, with all final rows inline.
There is no per-key persist, ancestor rewrite, or object-index insertion. -/
theorem single_append [Monad m] (page : Prepared α value) (append : ByteArray → m ρ) :
    page.writeM append = append (encode value page.rows) := by
  simp only [Prepared.writeM, page.exact]

theorem prepared_roundtrip (page : Prepared α value) : decode value page.bytes = .ok page.rows := by
  rw [page.exact]
  apply roundtrip value page.rows
  · simpa only [← page.exact] using page.bounded
  · exact page.ordered

def read (value : Wire.Codec α) (fetch : ρ → IO ByteArray)
    (reference : ρ) (key : Radix.Key) : IO (Option (Option α)) := do
  let rows ← IO.ofExcept (decode value (← fetch reference))
  pure (lookup rows key)

/-- The run list is newest first. A tombstone is an authoritative answer;
a missing key continues into older runs. -/
def newest (resolve : ρ → Option (Option α)) : List ρ → Option α
  | [] => none
  | ref :: rest => match resolve ref with
    | some value => value
    | none => newest resolve rest

inductive Outcome (α ρ : Type) where
  | complete (value : Option α)
  | pending (remaining : List ρ)

def Outcome.meaning (resolve : ρ → Option (Option α)) : Outcome α ρ → Option α
  | .complete value => value
  | .pending remaining => newest resolve remaining

structure Progress (α ρ : Type) (budget : Nat) where
  outcome : Outcome α ρ
  reads : Nat
  bounded : reads ≤ budget

/-- A query budget is a continuation boundary, never an absence result. The
same transition drives point reads from immutable pages on disk. -/
def advanceM [Monad m] (fetch : ρ → m (Option (Option α))) :
    (budget : Nat) → List ρ → m (Progress α ρ budget)
  | _, [] => pure ⟨.complete none, 0, by omega⟩
  | 0, ref :: rest => pure ⟨.pending (ref :: rest), 0, by omega⟩
  | budget + 1, ref :: rest => do
    match ← fetch ref with
    | some value => pure ⟨.complete value, 1, by omega⟩
    | none =>
      let next ← advanceM fetch budget rest
      pure ⟨next.outcome, next.reads + 1, by have := next.bounded; omega⟩

theorem advance_exact (resolve : ρ → Option (Option α)) (budget : Nat) (runs : List ρ) :
    (advanceM (m := Id) resolve budget runs).outcome.meaning resolve = newest resolve runs := by
  induction budget generalizing runs with
  | zero => cases runs <;> rfl
  | succ budget ih =>
    cases runs with
    | nil => rfl
    | cons ref rest =>
      simp only [advanceM, newest]
      cases found : resolve ref with
      | none => exact ih rest
      | some value => rfl

theorem reads_bounded (progress : Progress α ρ budget) : progress.reads ≤ budget :=
  progress.bounded

theorem tombstone_stops (resolve : ρ → Option (Option α)) (reference : ρ)
    (rest : List ρ) (deleted : resolve reference = some none) :
    newest resolve (reference :: rest) = none := by simp [newest, deleted]

def readNewest (value : Wire.Codec α) (fetch : ρ → IO ByteArray)
    (key : Radix.Key) (budget : Nat) (runs : List ρ) : IO (Progress α ρ budget) :=
  advanceM (fun ref => read value fetch ref key) budget runs

end Eggshell.DB.SortedRun

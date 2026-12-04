module
public import Eggshell.CanonicalSource
@[expose] public section

namespace Eggshell.Synapses.CanonicalSource.RowWire
open DB

structure OriginHead where
  occurrence : Occurrence
  database : String
  owner : String
  work : String
  deriving BEq, Hashable

def OriginHead.ofOrigin (origin : Origin) : OriginHead :=
  ⟨origin.occurrence, origin.binding.database, origin.binding.owner, origin.binding.work⟩

def OriginHead.restore (head : OriginHead) (first limit : Nat) : Origin :=
  ⟨head.occurrence, ⟨head.database, head.owner, head.work, first, limit⟩⟩

abbrev OriginRef := Nat × Nat × Nat

structure PackedRow where
  line : Nat
  code : String
  origins : List OriginRef

structure Bucket where
  file : File
  heads : List OriginHead
  rows : List PackedRow

def fileCodec : Wire.Codec File :=
  (Wire.text.product (Wire.text.product Wire.natural)).iso
    (fun f => (f.relative, f.fingerprint, f.bytes)) (fun (p, d, n) => ⟨p, d, n⟩) (by intro f; cases f; rfl)

def occurrenceCodec : Wire.Codec Occurrence :=
  (Wire.text.product (Wire.text.product Wire.text)).iso
    (fun o => (o.session, o.turn, o.useId)) (fun (s, t, u) => ⟨s, t, u⟩) (by intro o; cases o; rfl)

def headCodec : Wire.Codec OriginHead :=
  (occurrenceCodec.product (Wire.text.product (Wire.text.product Wire.text))).iso
    (fun h => (h.occurrence, h.database, h.owner, h.work))
    (fun (o, d, r, w) => ⟨o, d, r, w⟩) (by intro h; cases h; rfl)

def rowCodec : Wire.Codec PackedRow :=
  let reference := Wire.natural.product (Wire.natural.product Wire.natural)
  (Wire.natural.product (Wire.text.product (Wire.list reference))).iso
    (fun r => (r.line, r.code, r.origins))
    (fun (n, c, o) => ⟨n, c, o⟩) (by intro r; cases r; rfl)

def codec : Wire.Codec Bucket :=
  (fileCodec.product ((Wire.list headCodec).product (Wire.list rowCodec))).iso
    (fun b => (b.file, b.heads, b.rows))
    (fun (f, h, r) => ⟨f, h, r⟩) (by intro b; cases b; rfl)

def Bucket.restore (bucket : Bucket) : Except String (Array StoredRow) := do
  let heads := bucket.heads.toArray
  let rows ← bucket.rows.mapM fun row => do
    let origins ← row.origins.mapM fun (index, first, limit) => do
      let some head := heads[index]? | throw "canonical source origin outside its bucket"
      return head.restore first limit
    return {key := ⟨bucket.file, row.line⟩, code := row.code, origins := origins.toArray}
  return rows.toArray

/-- A file fingerprint is shared across the bucket. Repeated sightings of
the same original tool occurrence share its identity while each line keeps
its own exact source offsets. Array order is preserved. -/
def pack (rows : Array StoredRow) : Except String Bucket := do
  let some first := rows[0]? | throw "cannot pack an empty source bucket"
  let file := first.key.file
  let mut ids : Std.HashMap OriginHead Nat := {}
  let mut heads := #[]
  let mut packed := #[]
  for row in rows do
    unless row.key.file == file do throw "source bucket spans file fingerprints"
    let mut refs := #[]
    for origin in row.origins do
      let head := OriginHead.ofOrigin origin
      let id ← match ids[head]? with
        | some index => pure index
        | none =>
          let index := heads.size
          ids := ids.insert head index
          heads := heads.push head
          pure index
      refs := refs.push (id, origin.binding.first, origin.binding.limit)
    packed := packed.push ⟨row.key.line, row.code, refs.toList⟩
  return ⟨file, heads.toList, packed.toList⟩

deriving instance DecidableEq for StoredRow

/-- Check the compaction once before publishing. Accepted buckets recover the
exact original row and origin arrays, regardless of palette lookup order. -/
def packExact (rows : Array StoredRow) :
    Except String {bucket : Bucket // bucket.restore = .ok rows} := do
  let bucket ← pack rows
  match restored : bucket.restore with
  | .error error => throw error
  | .ok decoded =>
    if exact : decoded = rows then return ⟨bucket, exact ▸ restored⟩
    else throw "packed source bucket disagrees with original rows"

def read (bytes : ByteArray) : Except String (Array StoredRow) := do
  let (bucket, tail) ← codec.decode bytes.data.toList
  unless tail.isEmpty do throw "trailing bytes in canonical source bucket"
  bucket.restore

theorem read_encoded (bucket : Bucket) :
    read (codec.encode bucket).toByteArray = bucket.restore := by
  have exact := codec.roundtrip bucket []
  rw [List.append_nil] at exact
  unfold read
  simp [exact, bind, Except.bind]

theorem exact_payload_recovers_rows {rows : Array StoredRow}
    (bucket : {value : Bucket // value.restore = .ok rows}) :
    read (codec.encode bucket.val).toByteArray = .ok rows :=
  (read_encoded bucket.val).trans bucket.property

end Eggshell.Synapses.CanonicalSource.RowWire

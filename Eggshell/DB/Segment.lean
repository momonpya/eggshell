module

public import Eggshell.DB.Pages
public import Eggshell.DB.OrderedKey
public import Eggshell.DB.Retention
public import Eggshell.DB.WriteBuffer
public import Eggshell.DB.Epoch
public import Eggshell.DB.Compaction
public import Eggshell.DB.CompactionBudget
public import Eggshell.DB.Annotations
public import Eggshell.DB.DeferredCandidates
public import Eggshell.DB.Wire

@[expose] public section
namespace Eggshell.DB.Segment
open Lean Storage

/-- Physical addresses do not use object references: the physical index must
not recursively depend on the object index that it implements. -/
structure Address where
  offset : Nat
  size : Nat
  digest : String
  serial : Nat := 0
  deriving ToJson, FromJson, BEq, DecidableEq, Repr

def pageBytes : Nat := 65536
def segmentBytes : Nat := 64 * 1024 * 1024
def magic : ByteArray := "eggshell.pack.segment.v7\n".toUTF8
def frameBytes : Nat := 76

def digest (bytes : ByteArray) : String :=
  Blake3.hex (Blake3.digest "eggshell.pack.record.v1".toUTF8 [bytes])

def validId (id : String) : Bool := (ObjectRef.mk id 0 0).valid

def segmentId (serial : Nat) : String :=
  Blake3.hex (Blake3.digest "eggshell.pack.segment.ordinal.v1".toUTF8 [(toString serial).toUTF8])

/-- Segment placement is determined by its monotonic allocation ordinal;
addresses cannot carry a second, conflicting copy of that identity. -/
def Address.segment (address : Address) : String := segmentId address.serial

theorem Address.segment_exact (address : Address) : address.segment = segmentId address.serial := rfl

def Address.valid (address : Address) : Bool :=
  validId address.digest && magic.size + frameBytes ≤ address.offset &&
    0 < address.size && address.size ≤ pageBytes && address.offset + address.size ≤ segmentBytes

/-- The old record is wholly before the append boundary. For every prefix
extension, its addressed byte interval denotes the same bytes. This is the
append/read contract implemented by the physical writer and pread reader. -/
theorem append_preserves_interval (before added : List UInt8) (offset size : Nat)
    (within : offset + size ≤ before.length) :
    ((before ++ added).drop offset).take size = (before.drop offset).take size := by
  rw [List.drop_append_of_le_length (by omega)]
  rw [List.take_append_of_le_length]
  simp only [List.length_drop]
  omega

/-- Reopening may discard only bytes after the committed append boundary.
Every addressed interval within that boundary retains precisely its bytes. -/
theorem truncate_preserves_interval (bytes : List UInt8) (boundary offset size : Nat)
    (within : offset + size ≤ boundary) :
    ((bytes.take boundary).drop offset).take size = (bytes.drop offset).take size := by
  rw [List.take_drop, List.take_take, Nat.min_eq_left within, ← List.take_drop]

/-- Fixed-width framing makes orphan and obsolete physical records traversable
without the object/radix index. The decimal size has eight ASCII digits; the
digest covers payload bytes. No variable-width header is trusted as a length. -/
structure Frame where
  size : Nat
  digest : String
  deriving BEq

def Frame.encode (frame : Frame) : ByteArray :=
  let size := toString frame.size
  ("EGG2" ++ String.ofList (List.replicate (8 - size.length) '0') ++ size ++ frame.digest).toUTF8

def Frame.decode (bytes : ByteArray) : Except String Frame := do
  unless bytes.size == frameBytes && bytes.extract 0 4 == "EGG2".toUTF8 do
    throw "invalid physical frame header"
  let some sizeText := String.fromUTF8? (bytes.extract 4 12) | throw "invalid frame size encoding"
  let some size := sizeText.toNat? | throw "invalid frame size"
  let some checksum := String.fromUTF8? (bytes.extract 12 frameBytes) | throw "invalid frame checksum encoding"
  let frame := Frame.mk size checksum
  unless 0 < size && size ≤ pageBytes && validId checksum && frame.encode == bytes do
    throw "invalid physical frame size or checksum"
  pure frame

def frameEnd (start size : Nat) : Nat := start + frameBytes + size

def frameFits (start size limit : Nat) : Bool :=
  decide (0 < size ∧ size ≤ pageBytes ∧ frameEnd start size ≤ limit)

/-- The streaming scanner uses this exact predicate before advancing its cursor.
Even an attacker-supplied header cannot cause a stationary/backward cursor or
an access beyond the captured committed extent. -/
theorem frame_step_bounded (accepted : frameFits start size limit = true) :
    start < frameEnd start size ∧ frameEnd start size ≤ limit ∧ size ≤ pageBytes := by
  have h : 0 < size ∧ size ≤ pageBytes ∧ frameEnd start size ≤ limit := by
    simpa [frameFits] using accepted
  unfold frameEnd frameBytes at *
  omega

def segmentPath (directory : System.FilePath) (id : String) : System.FilePath :=
  directory / "segments" / (id.take 2).toString / ((id.drop 2).toString ++ ".pack")

structure ObjectInfo where
  ref : ObjectRef
  address : Address
  incoming : Nat
  holder : Nat
  /-- An immutable, bounded derived scalar belongs to this object's lifetime.
  It has no graph edges and no separately rooted cache entry. -/
  annotations : Annotations.Fields := []
  deriving ToJson, FromJson, BEq

def ObjectInfo.annotate (info : ObjectInfo) (name value : String) : Except String ObjectInfo :=
  (Annotations.put info.annotations name value).map fun fields => {info with annotations := fields}

theorem annotation_preserves_ownership (info next : ObjectInfo) (name value : String)
    (accepted : info.annotate name value = .ok next) :
    next.ref = info.ref ∧ next.address = info.address ∧
    next.incoming = info.incoming ∧ next.holder = info.holder := by
  unfold ObjectInfo.annotate at accepted
  cases written : Annotations.put info.annotations name value with
  | error error => simp [written, Except.map] at accepted
  | ok fields =>
    simp only [written, Except.map, Except.ok.injEq] at accepted
    cases accepted
    exact ⟨rfl, rfl, rfl, rfl⟩

theorem annotation_bounded (info next : ObjectInfo) (name value : String)
    (accepted : info.annotate name value = .ok next) :
    Annotations.lookup next.annotations name = some value ∧ Annotations.bytes next.annotations ≤ 4096 := by
  unfold ObjectInfo.annotate at accepted
  cases written : Annotations.put info.annotations name value with
  | error error => simp [written, Except.map] at accepted
  | ok fields =>
    simp only [written, Except.map, Except.ok.injEq] at accepted
    cases accepted
    exact Annotations.accepted _ _ _ _ written

theorem annotation_immutable (info next : ObjectInfo) (name previous value : String)
    (known : Annotations.lookup info.annotations name = some previous)
    (accepted : info.annotate name value = .ok next) : previous = value := by
  unfold ObjectInfo.annotate at accepted
  cases written : Annotations.put info.annotations name value with
  | error error => simp [written, Except.map] at accepted
  | ok fields => exact Annotations.immutable _ _ _ _ _ known written

theorem annotation_other_unchanged (info next : ObjectInfo) (name other value : String)
    (different : other ≠ name) (accepted : info.annotate name value = .ok next) :
    Annotations.lookup next.annotations other = Annotations.lookup info.annotations other := by
  unfold ObjectInfo.annotate at accepted
  cases written : Annotations.put info.annotations name value with
  | error error => simp [written, Except.map] at accepted
  | ok fields =>
    simp only [written, Except.map, Except.ok.injEq] at accepted
    cases accepted
    exact Annotations.other_unchanged _ _ _ _ _ different written

/-- There is no annotation entry after the source entry is removed. The
collector erases this whole Entry in its existing atomic reference-count step. -/
def annotationAt (info : Option ObjectInfo) (name : String) : Option String :=
  info.bind fun entry => Annotations.lookup entry.annotations name

theorem annotation_collected (name : String) : annotationAt none name = none := rfl

inductive Entry where
  | object (info : ObjectInfo)
  | root (name : String) (ref : ObjectRef)
  | externalRoot (name : String) (ref : ObjectRef)
  | garbage (holder : Nat) (ref : ObjectRef)
  | annotation (ref : ObjectRef) (fields : Annotations.Fields)
  | catalog (name : String) (payload : String)
  deriving ToJson, FromJson, BEq

def Entry.valid : Entry → Bool
  | .object info => info.ref.valid && info.address.valid &&
      decide (Annotations.bytes info.annotations ≤ 4096)
  | .root name ref => !name.isEmpty && name.utf8ByteSize ≤ 8192 && ref.valid
  | .externalRoot name ref => !name.isEmpty && name.utf8ByteSize ≤ 8192 && ref.valid
  | .garbage _ ref => ref.valid
  | .annotation ref fields => ref.valid && decide (Annotations.bytes fields ≤ 4096)
  | .catalog name payload => !name.isEmpty && name.utf8ByteSize ≤ 256 &&
      !payload.isEmpty && payload.utf8ByteSize ≤ 49152

structure Node where
  stem : Radix.Key
  value : Option Entry
  zero : Option Address
  one : Option Address
  anchor : Radix.Key := []
  deriving ToJson, FromJson

def addressCodec : Wire.Codec Address :=
  (Wire.natural.product (Wire.natural.product (Wire.text.product Wire.natural))).iso
    (fun address => (address.offset, address.size, address.digest, address.serial))
    (fun (offset, size, digest, serial) => ⟨offset, size, digest, serial⟩)
    (by intro address; cases address; rfl)

def referenceCodec : Wire.Codec ObjectRef :=
  (Wire.text.product (Wire.natural.product Wire.natural)).iso
    (fun ref => (ref.id, ref.bytes, ref.height))
    (fun (id, bytes, height) => ⟨id, bytes, height⟩)
    (by intro ref; cases ref; rfl)

def infoCodec : Wire.Codec ObjectInfo :=
  (referenceCodec.product (addressCodec.product (Wire.natural.product
    (Wire.natural.product (Wire.list (Wire.text.product Wire.text)))))).iso
    (fun info => (info.ref, info.address, info.incoming, info.holder, info.annotations))
    (fun (ref, address, incoming, holder, annotations) => ⟨ref, address, incoming, holder, annotations⟩)
    (by intro info; cases info; rfl)

def annotationsCodec : Wire.Codec Annotations.Fields :=
  Wire.list (Wire.text.product Wire.text)

def entryCodec : Wire.Codec Entry :=
  (Wire.sum infoCodec (Wire.sum (Wire.text.product referenceCodec)
    (Wire.sum (Wire.text.product referenceCodec)
      (Wire.sum (Wire.natural.product referenceCodec)
        (Wire.sum (referenceCodec.product annotationsCodec)
          (Wire.text.product Wire.text)))))).iso
    (fun entry => match entry with
      | .object info => .inl info
      | .root name ref => .inr (.inl (name, ref))
      | .externalRoot name ref => .inr (.inr (.inl (name, ref)))
      | .garbage holder ref => .inr (.inr (.inr (.inl (holder, ref))))
      | .annotation ref fields => .inr (.inr (.inr (.inr (.inl (ref, fields)))))
      | .catalog name payload => .inr (.inr (.inr (.inr (.inr (name, payload))))))
    (fun entry => match entry with
      | .inl info => .object info
      | .inr (.inl (name, ref)) => .root name ref
      | .inr (.inr (.inl (name, ref))) => .externalRoot name ref
      | .inr (.inr (.inr (.inl (holder, ref)))) => .garbage holder ref
      | .inr (.inr (.inr (.inr (.inl (ref, fields))))) => .annotation ref fields
      | .inr (.inr (.inr (.inr (.inr (name, payload))))) => .catalog name payload)
    (by intro entry; cases entry <;> rfl)

def nodeCodec : Wire.Codec Node :=
  (Wire.bits.product ((Wire.optional entryCodec).product
    ((Wire.optional addressCodec).product ((Wire.optional addressCodec).product Wire.bits)))).iso
    (fun node => (node.stem, node.value, node.zero, node.one, node.anchor))
    (fun (stem, value, zero, one, anchor) => ⟨stem, value, zero, one, anchor⟩)
    (by intro node; cases node; rfl)

/-- Object and named-root routing keys are fixed-size. Garbage candidates sort
by their last holder's arbitrary-precision operation ordinal before object ID.
No data/client limit is encoded by a fixed-width generation counter. -/
def objectKey (ref : ObjectRef) : Radix.Key := false :: bits ref.id.toUTF8
def rootKey (name : String) : Radix.Key :=
  true :: false :: bits (Blake3.hex (Blake3.digest "eggshell.pack.root.v1".toUTF8 [name.toUTF8])).toUTF8

def annotationKey (ref : ObjectRef) : Radix.Key :=
  rootKey ("@annotation:" ++ ref.id)

def catalogKey (name : String) : Radix.Key :=
  rootKey ("@catalog:" ++ name)

def garbageKey (holder : Nat) (ref : ObjectRef) : Radix.Key :=
  [true, true] ++ OrderedKey.encode holder ++ bits ref.id.toUTF8

def keyLimit (owner : Nat) : Nat := 515 + 2 * (owner + 1).log2

def Node.encode (node : Node) : ByteArray :=
  (4 :: nodeCodec.encode node).toByteArray

def Node.valid (node : Node) : Bool :=
  decide (node.stem.length + node.anchor.length ≤ pageBytes) &&
    node.value.all Entry.valid && node.zero.all Address.valid && node.one.all Address.valid

def Node.decode (bytes : ByteArray) : Except String Node := do
  unless bytes.size ≤ pageBytes do throw "physical index exceeds its frame budget"
  let 4 :: rest := bytes.data.toList | throw "unsupported physical index encoding"
  let (node, rest) ← nodeCodec.decode rest
  unless rest.isEmpty && node.valid do
    throw "invalid physical index page"
  pure node

theorem node_encoding_exact (node : Node) (valid : node.valid = true)
    (fits : node.encode.size ≤ pageBytes) :
    Node.decode node.encode = .ok node := by
  have exact := nodeCodec.roundtrip node []
  simp only [List.append_nil] at exact
  have small : (nodeCodec.encode node).length + 1 ≤ pageBytes := by simpa [Node.encode] using fits
  simp [Node.decode, Node.encode, exact, bind, Except.bind, valid, pure, Except.pure, small]

structure Tail where
  segment : String
  bytes : Nat
  serial : Nat := 0
  deriving ToJson, FromJson, BEq

structure Vacuum where
  stop : Nat
  serial : Nat
  next : Nat := 0
  limit : Nat := 0
  retiring : Bool := false
  startWritten : Nat := 0
  deriving ToJson, FromJson, BEq

structure Manifest where
  format : String := "eggshell.pack.v11"
  generation : Nat := 0
  owner : Nat := 0
  roots : Nat := 0
  root : Option Address := none
  tail : Option Tail := none
  allocated : Nat := 0
  reclaimed : Nat := 0
  epoch : Nat := 0
  needsVacuum : Bool := false
  vacuum : Option Vacuum := none
  written : Nat := 0
  baseline : Nat := 0
  retainedBytes : Nat := 0
  repair : Bool := false
  /-- A sorted-run retirement is waiting for this reader cohort. Physical
  compaction may relocate pages, but must not reuse another epoch slot until
  the external retirement queue and its catalog item are empty. -/
  externalRetirement : Bool := false
  /-- Application commit metadata is part of the atomic catalog publication,
  not a separately indexed content object. Its root is owned by a named root. -/
  application : Option String := none
  deriving ToJson, FromJson, BEq

def manifestPath (directory : System.FilePath) : System.FilePath := directory / "pack.json"

def Manifest.encode (manifest : Manifest) : ByteArray :=
  let body := (toJson manifest).compress
  (toJson (body, digest body.toUTF8)).compress.toUTF8

def Manifest.decode (bytes : ByteArray) : Except String Manifest := do
  let some text := String.fromUTF8? bytes | throw "invalid pack manifest encoding"
  let (body, checksum) : String × String ← Json.parse text >>= fromJson?
  unless digest body.toUTF8 == checksum do throw "pack manifest checksum differs"
  let manifest : Manifest ← Json.parse body >>= fromJson?
  unless manifest.format == "eggshell.pack.v11" &&
      manifest.application.all (fun text => !text.isEmpty && (toJson text).compress.utf8ByteSize ≤ 2048) &&
      manifest.retainedBytes ≤ manifest.baseline && manifest.baseline ≤ manifest.written &&
      manifest.root.all (fun root => root.valid && manifest.reclaimed ≤ root.serial && root.serial < manifest.allocated) &&
      manifest.reclaimed ≤ manifest.allocated &&
      manifest.tail.all (fun tail => tail.segment == segmentId tail.serial &&
        manifest.reclaimed ≤ tail.serial && tail.serial < manifest.allocated && magic.size ≤ tail.bytes && tail.bytes ≤ segmentBytes) &&
      manifest.vacuum.all (fun v => v.serial == manifest.reclaimed && v.serial < v.stop &&
        v.stop ≤ manifest.allocated && manifest.baseline ≤ v.startWritten && v.startWritten ≤ manifest.written &&
        v.next ≤ v.limit && v.limit ≤ segmentBytes &&
        (!v.retiring || (v.next == v.limit && 0 < manifest.epoch))) do
    throw "unsupported or invalid pack manifest"
  pure manifest

def readManifest (directory : System.FilePath) : IO Manifest := do
  IO.ofExcept (Manifest.decode (← FileSystem.boundedBytes (manifestPath directory) 4096))

def allocationPath (directory : System.FilePath) : System.FilePath := directory / "allocation.json"

def writeAllocation (directory : System.FilePath) (next : Nat) : IO Unit :=
  let wire := toString next
  FileSystem.atomicBytes (allocationPath directory) (toJson (wire, digest wire.toUTF8)).compress.toUTF8

def readAllocation (directory : System.FilePath) : IO Nat := do
  let bytes ← FileSystem.boundedBytes (allocationPath directory) 4096
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid segment allocator")
  let (wire, checksum) : String × String ← IO.ofExcept (Json.parse text >>= fromJson?)
  let some next := wire.toNat? | throw (IO.userError "invalid allocation ordinal")
  unless digest wire.toUTF8 == checksum && toString next == wire do
    throw (IO.userError "segment allocator checksum differs")
  pure next

def extentPath (directory : System.FilePath) (serial : Nat) : System.FilePath :=
  (segmentPath directory (segmentId serial)).withExtension "extent"

def extentBytes (size : Nat) : ByteArray :=
  (toJson (size, digest (toString size).toUTF8)).compress.toUTF8

def writeExtent (directory : System.FilePath) (serial size : Nat) : IO Unit :=
  FileSystem.atomicBytes (extentPath directory serial) (extentBytes size)

def readExtent (directory : System.FilePath) (serial : Nat) : IO Nat := do
  let bytes ← FileSystem.boundedBytes (extentPath directory serial) 4096
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid sealed extent encoding")
  let (size, checksum) : Nat × String ← IO.ofExcept (Json.parse text >>= fromJson?)
  unless magic.size ≤ size && size ≤ segmentBytes && digest (toString size).toUTF8 == checksum do
    throw (IO.userError "invalid sealed extent")
  let some metadata ← FileSystem.regularMetadata? (segmentPath directory (segmentId serial)) |
    throw (IO.userError "allocated segment is missing")
  unless size ≤ metadata.byteSize.toNat && metadata.byteSize.toNat ≤ segmentBytes do
    throw (IO.userError "sealed extent exceeds its segment")
  pure size

structure Reader where
  directory : System.FilePath
  handles : IO.Ref (Array (String × Nat × FileSystem.ReadHandle))
  nodes : IO.Ref (Array (Address × Node))

def Reader.create (directory : System.FilePath) : IO Reader := do
  pure ⟨directory, ← IO.mkRef #[], ← IO.mkRef #[]⟩

/-- Closed public capabilities must not keep unlinked files allocated merely
because a caller retained the disabled store value. Drop owned descriptor and
page references explicitly at scope exit. -/
def Reader.clearCaches (reader : Reader) : IO Unit := do
  reader.handles.set #[]
  reader.nodes.set #[]

/-- At most four segment descriptors and 64 decoded index pages per operation;
neither cache grows with the database or with the number of saved requests. -/
def Reader.handle (reader : Reader) (id : String) (serial : Nat) : IO FileSystem.ReadHandle := do
  unless validId id do throw (IO.userError "invalid physical segment identity")
  let handles ← reader.handles.get
  if let some (_, _, handle) := handles.find? (fun entry => entry.1 == id && entry.2.1 == serial) then return handle
  unless id == segmentId serial do throw (IO.userError "physical segment ordinal differs")
  let handle ← FileSystem.openRead (segmentPath reader.directory id).toString
  let header ← FileSystem.readPage handle 0 magic.size.toUSize
  unless header == magic do throw (IO.userError "physical segment format differs")
  reader.handles.set ((if handles.size < 4 then handles else handles.extract 1 handles.size).push (id, serial, handle))
  pure handle

def Reader.read (reader : Reader) (address : Address) : IO ByteArray := do
  unless address.valid do throw (IO.userError "invalid physical record address")
  let handle ← match (← reader.handles.get).find? (fun entry => entry.2.1 == address.serial) with
    | some (_, _, handle) => pure handle
    | none => reader.handle address.segment address.serial
  let header ← FileSystem.readPage handle (address.offset - frameBytes).toUInt64 frameBytes.toUSize
  let frame ← IO.ofExcept (Frame.decode header)
  unless frame == ⟨address.size, address.digest⟩ do
    throw (IO.userError "physical address differs from its frame")
  let mut bytes := ByteArray.empty
  while bytes.size < address.size do
    let count := min 4096 (address.size - bytes.size)
    let part ← FileSystem.readPage handle (address.offset + bytes.size).toUInt64 count.toUSize
    unless part.size == count do throw (IO.userError "truncated physical record")
    bytes := bytes ++ part
  unless digest bytes == address.digest do throw (IO.userError "physical record checksum differs")
  pure bytes

structure ScanCursor where
  segment : String
  next : Nat
  limit : Nat
  serial : Nat := 0
  deriving ToJson, FromJson, BEq

def ScanCursor.start (tail : Tail) : ScanCursor := ⟨tail.segment, magic.size, tail.bytes, tail.serial⟩

def ScanCursor.complete (cursor : ScanCursor) : Bool := cursor.next == cursor.limit

theorem scan_complete_exact (cursor : ScanCursor) :
    cursor.complete = true ↔ cursor.next = cursor.limit := by simp [ScanCursor.complete]

structure ScanPage where
  cursor : ScanCursor
  records : Array Address

/-- Only one payload is checked at a time. The returned page contains addresses,
not payloads; the serializable cursor records the captured extent across reopen.
Later appends are not included. A partial/corrupt committed frame is an error,
never a successful end-of-segment or an empty result. -/
def Reader.scan (reader : Reader) (cursor : ScanCursor) (budget : Nat) : IO ScanPage := do
  unless 0 < budget && budget ≤ 256 && cursor.segment == segmentId cursor.serial &&
      magic.size ≤ cursor.next && cursor.next ≤ cursor.limit && cursor.limit ≤ segmentBytes do
    throw (IO.userError "invalid physical scan cursor or budget")
  let handle ← reader.handle cursor.segment cursor.serial
  let mut cursor := cursor
  let mut records := #[]
  for _ in [:budget] do
    if cursor.complete then return ⟨cursor, records⟩
    unless cursor.next + frameBytes ≤ cursor.limit do
      throw (IO.userError "truncated committed frame header")
    let bytes ← FileSystem.readPage handle cursor.next.toUInt64 frameBytes.toUSize
    let frame ← IO.ofExcept (Frame.decode bytes)
    unless frameFits cursor.next frame.size cursor.limit do
      throw (IO.userError "physical frame exceeds captured committed extent")
    let address : Address := ⟨cursor.next + frameBytes, frame.size, frame.digest, cursor.serial⟩
    let _ ← reader.read address
    records := records.push address
    cursor := {cursor with next := frameEnd cursor.next frame.size}
  pure ⟨cursor, records⟩

def Reader.node (reader : Reader) (address : Address) : IO Node := do
  let nodes ← reader.nodes.get
  if let some (_, node) := nodes.find? (fun entry => entry.1 == address) then return node
  let node ← IO.ofExcept (Node.decode (← reader.read address))
  let pointers := node.zero.toList ++ node.one.toList ++
    (match node.value with | some (.object info) => [info.address] | _ => [])
  for child in pointers do
    unless child.serial < address.serial ||
        (child.serial == address.serial && child.offset + child.size ≤ address.offset - frameBytes) do
      throw (IO.userError "physical node contains a forward address")
  reader.nodes.set ((if nodes.size < 64 then nodes else nodes.extract 1 nodes.size).push (address, node))
  pure node

structure Lookup (length : Nat) where
  value : Option Entry
  pages : Nat
  bounded : pages ≤ length + 1

/-- The executed traversal carries a bound independent of stored population.
Corruption and short reads throw; they cannot become negative lookups. -/
def Reader.lookup (reader : Reader) (root : Option Address) (key : Radix.Key) :
    IO (Lookup key.length) := do
  let some address := root | return ⟨none, 0, by omega⟩
  let node ← reader.node address
  match found : suffix node.stem key with
  | none => return ⟨none, 1, by omega⟩
  | some rest =>
    have consumed := suffix_length found
    match shape : rest with
    | [] => return ⟨node.value, 1, by omega⟩
    | bit :: tail =>
      have smaller : tail.length < key.length := by
        rw [shape] at consumed
        simp only [List.length_cons] at consumed
        omega
      let result ← reader.lookup (if bit then node.one else node.zero) tail
      return ⟨result.value, result.pages + 1, by
        have := result.bounded
        omega⟩
termination_by key.length

theorem lookup_pages_bounded (result : Lookup length) : result.pages ≤ length + 1 :=
  result.bounded

def Reader.entry (reader : Reader) (root : Option Address) (key : Radix.Key) : IO (Option Entry) :=
  return (← reader.lookup root key).value

def Reader.info (reader : Reader) (root : Option Address) (ref : ObjectRef) : IO (Option ObjectInfo) := do
  unless ref.valid do throw (IO.userError "invalid immutable object identity")
  match ← reader.entry root (objectKey ref) with
  | none => pure none
  | some (.object info) =>
    unless info.ref == ref do throw (IO.userError "physical object metadata differs")
    pure (some info)
  | _ => throw (IO.userError "physical object namespace differs")

def Reader.location (reader : Reader) (root : Option Address) (ref : ObjectRef) : IO (Option Address) :=
  return (← reader.info root ref).map (·.address)

abbrev Tree := Radix.Tree Entry Address
def linked (address : Option Address) : Tree := address.map .link |>.getD .empty

/-- Find the least stored key below a namespace. Empty persisted branches are
never materialized by `persist`; each opened child consumes a routing bit.
The same traversal reads a bounded private overlay during batched collection.
The explicit depth budget is derived from the current operation ordinal. -/
def Reader.firstTree (reader : Reader) (tree : Tree) (wanted : Radix.Key)
    (leading : Radix.Key) : Nat → IO (Option (Radix.Key × Entry))
  | 0 => throw (IO.userError "physical minimum exceeded routing depth")
  | fuel + 1 => do
    let tree ← match tree with
      | .link address =>
        let node ← reader.node address
        pure (.node node.stem node.value (linked node.zero) (linked node.one))
      | tree => pure tree
    let .node stem value zero one := tree | return none
    let key := leading ++ stem
    if (suffix wanted key).isSome then
      if let some value := value then return some (key, value)
      if let some result ← reader.firstTree zero wanted (key ++ [false]) fuel then return some result
      if let some result ← reader.firstTree one wanted (key ++ [true]) fuel then return some result
      throw (IO.userError "persisted empty physical branch")
    match suffix key wanted with
    | some (bit :: _) => reader.firstTree (if bit then one else zero) wanted (key ++ [bit]) fuel
    | _ => pure none

def Reader.first (reader : Reader) (root : Option Address) (wanted leading : Radix.Key)
    (fuel : Nat) : IO (Option (Radix.Key × Entry)) :=
  reader.firstTree (linked root) wanted leading fuel

def Reader.get (reader : Reader) (root : Option Address) (ref : ObjectRef) : IO Object := do
  let some address ← reader.location root ref | throw (IO.userError "immutable object is missing")
  let object ← IO.ofExcept (Object.decode (← reader.read address))
  unless object.reference == ref do throw (IO.userError "immutable object content differs")
  if let .data bytes := object then
    unless bytes.size ≤ 4096 do throw (IO.userError "indexed object exceeds its block partition")
  pure object

def Reader.root (reader : Reader) (root : Option Address) (name : String) : IO (Option ObjectRef) := do
  unless !name.isEmpty && name.utf8ByteSize ≤ 8192 do throw (IO.userError "invalid root name")
  match ← reader.entry root (rootKey name) with
  | none => pure none
  | some (.root stored ref) =>
    unless stored == name do throw (IO.userError "named-root digest collision")
    pure (some ref)
  | some (.externalRoot stored ref) =>
    unless stored == name do throw (IO.userError "external named-root digest collision")
    pure (some ref)
  | _ => throw (IO.userError "physical root namespace differs")

def Reader.externalAnnotations (reader : Reader) (root : Option Address)
    (ref : ObjectRef) : IO Annotations.Fields := do
  unless ref.valid do throw (IO.userError "invalid immutable object identity")
  match ← reader.entry root (annotationKey ref) with
  | none => pure []
  | some (.annotation stored fields) =>
      unless stored == ref do throw (IO.userError "annotation digest collision")
      pure fields
  | _ => throw (IO.userError "physical annotation namespace differs")

def Reader.catalog (reader : Reader) (root : Option Address) (name : String) : IO (Option String) := do
  unless !name.isEmpty && name.utf8ByteSize ≤ 256 do throw (IO.userError "invalid catalog name")
  match ← reader.entry root (catalogKey name) with
  | none => pure none
  | some (.catalog stored payload) =>
      unless stored == name do throw (IO.userError "catalog digest collision")
      pure (some payload)
  | _ => throw (IO.userError "physical catalog namespace differs")

def Reader.expand (reader : Reader) (root : Option Address) (key : Radix.Key) : IO Tree := do
  let some address := root | return .empty
  let node ← reader.node address
  let zero := linked node.zero
  let one := linked node.one
  match found : suffix node.stem key with
  | none | some [] => return .node node.stem node.value zero one
  | some (bit :: tail) =>
    have _smaller := suffix_tail_lt found
    let child ← reader.expand (if bit then node.one else node.zero) tail
    return .node node.stem node.value (if bit then zero else child) (if bit then child else one)
termination_by key.length

/-- Expand only the next edit's path in an already bounded edit group. Shared
ancestors remain in memory until the group is persisted once. On-disk links
outside all edited paths stay unopened. -/
def Reader.expandTree (reader : Reader) (tree : Tree) (key : Radix.Key) :
    IO (WriteBuffer.Growth tree) := do
  match shape : tree with
  | .empty => pure ⟨.empty, 0, by simp [shape, WriteBuffer.units]⟩
  | .link address =>
    let opened ← reader.expand (some address) key
    pure ⟨opened, WriteBuffer.units opened, by simp [shape, WriteBuffer.units]⟩
  | .node stem value zero one =>
    match found : suffix stem key with
    | none | some [] => pure ⟨tree, 0, by omega⟩
    | some (bit :: tail) =>
      have _smaller := suffix_tail_lt found
      if bit then
        let child ← reader.expandTree one tail
        pure ⟨.node stem value zero child.tree, child.added, by
          have := child.exact; simp only [shape, WriteBuffer.units]; omega⟩
      else
        let child ← reader.expandTree zero tail
        pure ⟨.node stem value child.tree one, child.added, by
          have := child.exact; simp only [shape, WriteBuffer.units]; omega⟩
termination_by key.length

/-- Locate a node by its persisted routing position. The position remains
stable for every untouched immutable link; a replaced/split node is absent. -/
def Reader.nodeAt (reader : Reader) (root : Option Address) (remaining : Radix.Key)
    (leading : Radix.Key := []) : IO (Option Address) := do
  let some address := root | return none
  let node ← reader.node address
  unless node.anchor == leading do throw (IO.userError "physical node has a different routing anchor")
  if remaining.isEmpty then return some address
  match found : suffix node.stem remaining with
  | none | some [] => return none
  | some (bit :: tail) =>
    have _smaller := suffix_tail_lt found
    reader.nodeAt (if bit then node.one else node.zero) tail (leading ++ node.stem ++ [bit])
termination_by remaining.length

def Reader.treeEntry (reader : Reader) (tree : Tree) (key : Radix.Key) : IO (Option Entry) := do
  match tree with
  | .empty => pure none
  | .link address => reader.entry (some address) key
  | .node stem value zero one =>
    match found : suffix stem key with
    | none => return none
    | some [] => pure value
    | some (bit :: tail) =>
      have _smaller := suffix_tail_lt found
      reader.treeEntry (if bit then one else zero) tail
termination_by key.length

/-- This is the editor used by Writer.set. The theorem covers existing,
missing, and deleted keys, including untouched on-disk links. -/
def edit (tree : Tree) (key : Radix.Key) (value : Option Entry) : Except Address (Radix.Node Entry Address) :=
  Radix.update tree key value

theorem edit_exact (resolve : Address → Radix.Key → Option Entry) (tree : Tree)
    (key query : Radix.Key) (value : Option Entry) (next : Radix.Node Entry Address)
    (accepted : edit tree key value = .ok next) :
    Radix.lookup resolve next.tree query =
      if query = key then value else Radix.lookup resolve tree query :=
  Radix.update_lookup resolve tree key value next accepted query

theorem pruned_edit_exact (resolve : Address → Radix.Key → Option Entry) (tree : Tree)
    (key query : Radix.Key) (value : Option Entry) (next : Radix.Node Entry Address)
    (accepted : edit tree key value = .ok next) :
    Radix.lookup resolve (Radix.prune next.tree) query =
      if query = key then value else Radix.lookup resolve tree query := by
  rw [Radix.prune_lookup]
  exact edit_exact resolve tree key query value next accepted

structure Sink where
  segment : String
  bytes : Nat
  handle : FileSystem.AppendHandle
  serial : Nat := 0

def bufferUnits : Nat := 32768

structure Writer where
  reader : Reader
  manifest : IO.Ref Manifest
  committed : IO.Ref Manifest
  sink : IO.Ref (Option Sink)
  dirty : IO.Ref Bool
  failed : IO.Ref Bool
  edits : IO.Ref (Option (WriteBuffer.Sized Entry Address))
  buffered : IO.Ref (Option (WriteBuffer.Resident Entry Address bufferUnits))
  deferred : IO.Ref DeferredCandidates.Pending
  allocated : IO.Ref Nat
  written : IO.Ref Nat
  /-- Serialized metadata bytes submitted during this writer's scope. Kept
  separate from segment appends; includes failed publication attempts. -/
  metadataSubmitted : IO.Ref Nat

/-- Called under the chat-local writer guard. A captured manifest's tail is
the durable visibility boundary, not merely a size hint. Discard only its
unpublished suffix; never infer a commit by scanning apparently valid bytes.
Readers of previously published roots reference the retained prefix. Orphan
segments created after an uncommitted rollover still require reclamation. -/
def Writer.open (directory : System.FilePath) (manifest : Manifest) : IO Writer := do
  if manifest.allocated == 0 && manifest.root.isNone && manifest.tail.isNone then
    if (← FileSystem.symlinkMetadata? (allocationPath directory)).isNone then writeAllocation directory 0
    for slot in [0, 1] do
      if (← FileSystem.symlinkMetadata? (Epoch.path directory slot)).isNone then
        FileSystem.immutableBytes (Epoch.path directory slot) ByteArray.empty
  let allocated ← readAllocation directory
  unless manifest.allocated ≤ allocated do throw (IO.userError "segment allocation state moved backwards")
  for slot in [0, 1] do
    let _ ← Epoch.openGuard directory slot
    pure ()
  let reader ← Reader.create directory
  let mut sink := none
  if let some tail := manifest.tail then
    let path := segmentPath directory tail.segment
    let _ ← reader.handle tail.segment tail.serial
    let some metadata ← FileSystem.regularMetadata? path |
      throw (IO.userError "committed segment disappeared")
    unless tail.bytes ≤ metadata.byteSize.toNat && metadata.byteSize.toNat ≤ segmentBytes do
      throw (IO.userError "committed segment tail is truncated or oversized")
    let handle ← FileSystem.openAppend path.toString
    try
      if tail.bytes < metadata.byteSize.toNat then
        FileSystem.truncateAppend handle metadata.byteSize tail.bytes.toUInt64
      sink := some ⟨tail.segment, tail.bytes, handle, tail.serial⟩
    catch error => FileSystem.closeAppend handle; throw error
  let active := {manifest with
    owner := manifest.owner + 1,
    needsVacuum := manifest.needsVacuum || allocated > manifest.allocated,
    repair := manifest.repair || allocated > manifest.allocated}
  pure ⟨reader, ← IO.mkRef active,
    ← IO.mkRef manifest, ← IO.mkRef sink,
    ← IO.mkRef false, ← IO.mkRef false, ← IO.mkRef none, ← IO.mkRef none,
    ← IO.mkRef DeferredCandidates.empty,
    ← IO.mkRef allocated, ← IO.mkRef manifest.written, ← IO.mkRef 0⟩

def Writer.flush (writer : Writer) : IO Unit := do
  if ← writer.failed.get then throw (IO.userError "physical writer requires recovery after an IO failure")
  if ← writer.dirty.get then
    let some sink ← writer.sink.get | throw (IO.userError "dirty segment has no writer")
    FileSystem.syncAppend sink.handle
    writer.dirty.set false

def Writer.seal (writer : Writer) : IO Unit := do
  writer.flush
  if let some sink ← writer.sink.get then
    writer.metadataSubmitted.modify (· + (extentBytes sink.bytes).size)
    writeExtent writer.reader.directory sink.serial sink.bytes
    FileSystem.closeAppend sink.handle
    writer.sink.set none

def Writer.append (writer : Writer) (bytes : ByteArray) : IO Address := do
  unless 0 < bytes.size && bytes.size ≤ pageBytes do throw (IO.userError "invalid physical page size")
  let previous ← writer.sink.get
  let sink ← match previous with
    | some sink =>
      if frameEnd sink.bytes bytes.size ≤ segmentBytes then pure sink
      else do
        writer.seal
        pure (← fresh)
    | none => fresh
  let address : Address := ⟨sink.bytes + frameBytes, bytes.size, digest bytes, sink.serial⟩
  let header := (Frame.mk bytes.size address.digest).encode
  unless header.size == frameBytes do throw (IO.userError "invalid encoded physical frame header")
  try
    FileSystem.appendAt sink.handle sink.bytes.toUInt64 header
    FileSystem.appendAt sink.handle address.offset.toUInt64 bytes
  catch error =>
    -- A partial append changes the file tail. Do not reuse its old offset.
    writer.failed.set true
    throw error
  writer.sink.set (some {sink with bytes := frameEnd sink.bytes bytes.size})
  writer.written.modify (· + frameBytes + bytes.size)
  writer.dirty.set true
  pure address
where
  fresh : IO Sink := do
    let serial ← writer.allocated.get
    let segment := segmentId serial
    let path := segmentPath writer.reader.directory segment
    -- Empty reservation files can survive death before allocator publication.
    -- Re-adoption checks exact bytes; an existing nonempty segment is rejected.
    FileSystem.immutableBytes path magic
    writer.metadataSubmitted.modify (· + (extentBytes magic.size).size)
    FileSystem.immutableBytes (extentPath writer.reader.directory serial) (extentBytes magic.size)
    let allocation := toString (serial + 1)
    writer.metadataSubmitted.modify (· + (toJson (allocation, digest allocation.toUTF8)).compress.utf8ByteSize)
    writeAllocation writer.reader.directory (serial + 1)
    writer.allocated.set (serial + 1)
    writer.written.modify (· + magic.size)
    pure ⟨segment, magic.size, ← FileSystem.openAppend path.toString, serial⟩

def Writer.close (writer : Writer) : IO Unit := do
  for sink in ← writer.sink.get do FileSystem.closeAppend sink.handle
  writer.sink.set none
  writer.edits.set none
  writer.buffered.set none
  writer.deferred.set DeferredCandidates.empty
  writer.reader.clearCaches

def Writer.persist (writer : Writer) (tree : Tree) (anchor : Radix.Key := []) : IO (Option Address) :=
  match tree with
  | .empty => pure none
  | .link address => pure (some address)
  | .node stem value zero one => do
    let zero ← writer.persist zero (anchor ++ stem ++ [false])
    let one ← writer.persist one (anchor ++ stem ++ [true])
    if value.isNone && zero.isNone && one.isNone then return none
    let node : Node := ⟨stem, value, zero, one, anchor⟩
    pure (some (← writer.append node.encode))

def Writer.set (writer : Writer) (key : Radix.Key) (value : Option Entry) : IO Unit := do
  if let some tree ← writer.edits.get then
    if (← writer.reader.treeEntry tree.tree key) == value then return
    let growth ← writer.reader.expandTree tree.tree key
    let expanded := tree.grow growth
    let next ← match accepted : edit expanded.tree key value with
      | .ok next => pure (expanded.updated key value next accepted)
      | .error _ => throw (IO.userError "physical edit group encountered an unexpanded page")
    writer.edits.set (some (if value.isNone then next.pruned else next))
    return
  let manifest ← writer.manifest.get
  if (← writer.reader.entry manifest.root key) == value then return
  let tree ← writer.reader.expand manifest.root key
  let next ← match edit tree key value with
    | .ok next => pure next
    | .error _ => throw (IO.userError "physical edit encountered an unexpanded page")
  let root ← writer.persist next.tree
  writer.manifest.set {manifest with root}

/-- One object/retain/root-CAS/collection is edited atomically. During staging,
successive groups share bounded resident paths. Overflow persists only selected
subtrees, retaining their routing ancestors within the same buffer allowance.
Publication remains a separate append-fsync/manifest operation. -/
def Writer.withEdits (writer : Writer) (action : IO α) : IO α := do
  unless (← writer.edits.get).isNone do throw (IO.userError "nested physical edit group")
  let before ← writer.manifest.get
  let buffered ← writer.buffered.get
  let deferred ← writer.deferred.get
  writer.edits.set (some (buffered.map (·.sized) |>.getD (WriteBuffer.Sized.measure (linked before.root))))
  try
    let result ← action
    let some tree ← writer.edits.get | throw (IO.userError "physical edit group disappeared")
    if buffered.isSome then
      if let some resident := WriteBuffer.keepSized bufferUnits tree then
        writer.buffered.set (some resident)
        return result
      let resident ← WriteBuffer.rebalanceM bufferUnits (fun branch anchor => writer.persist branch anchor) tree.tree
      writer.buffered.set (some resident)
      writer.manifest.modify fun manifest => {manifest with needsVacuum := true}
      return result
    let root ← writer.persist tree.tree
    writer.manifest.set {before with root, needsVacuum := before.needsVacuum || root != before.root}
    pure result
  catch error =>
    writer.deferred.set deferred
    throw error
  finally writer.edits.set none

def Writer.entry (writer : Writer) (key : Radix.Key) : IO (Option Entry) := do
  if let some tree ← writer.edits.get then return ← writer.reader.treeEntry tree.tree key
  if let some resident ← writer.buffered.get then return ← writer.reader.treeEntry resident.tree key
  writer.reader.entry (← writer.manifest.get).root key

def Writer.info? (writer : Writer) (ref : ObjectRef) : IO (Option ObjectInfo) := do
  unless ref.valid do throw (IO.userError "invalid immutable object identity")
  match ← writer.entry (objectKey ref) with
  | none => pure none
  | some (.object info) =>
    unless info.ref == ref do throw (IO.userError "physical object metadata differs")
    pure (some info)
  | _ => throw (IO.userError "physical object namespace differs")

def Writer.get (writer : Writer) (ref : ObjectRef) : IO Object := do
  let some info ← writer.info? ref | throw (IO.userError "immutable object is missing")
  let object ← IO.ofExcept (Object.decode (← writer.reader.read info.address))
  unless object.reference == ref do throw (IO.userError "immutable object content differs")
  if let .data bytes := object then
    unless bytes.size ≤ 4096 do throw (IO.userError "indexed object exceeds its block partition")
  pure object

def Writer.contains (writer : Writer) (ref : ObjectRef) : IO Bool := do
  pure (← writer.info? ref).isSome

def Writer.info (writer : Writer) (ref : ObjectRef) : IO ObjectInfo := do
  let some info ← writer.info? ref |
    throw (IO.userError "immutable object is missing")
  pure info

/-- Incoming edges count dependency occurrences and durable named roots.
Temporary operation holders are separate, so process death needs no scan. -/
def changedCount (count : Nat) (added : Bool) : Except String Nat :=
  if added then .ok (count + 1)
  else if count = 0 then .error "incoming reference count underflow" else .ok (count - 1)

theorem decrement_exact (accepted : changedCount count false = .ok next) :
    count = next + 1 := by
  simp only [changedCount, Bool.false_eq_true, ↓reduceIte] at accepted
  split at accepted
  · contradiction
  · simp only [Except.ok.injEq] at accepted
    omega

def eligible (incoming holder owner : Nat) : Bool := decide (incoming = 0 ∧ holder < owner)

theorem annotation_preserves_eligibility (info next : ObjectInfo) (name value : String) (owner : Nat)
    (accepted : info.annotate name value = .ok next) :
    eligible next.incoming next.holder owner = eligible info.incoming info.holder owner := by
  obtain ⟨_, _, counts, holders⟩ := annotation_preserves_ownership info next name value accepted
  rw [counts, holders]

theorem current_holder_protected (incoming owner : Nat) : eligible incoming owner owner = false := by
  simp [eligible]

theorem eligible_has_no_roots_or_edges
    (edge : α → α → Prop) (roots : α → Prop) (counts holders : α → Nat) (victim : α)
    (edgeWitness : ∀ parent child, edge parent child → 0 < counts child)
    (rootWitness : ∀ root, roots root → 0 < counts root)
    (accepted : eligible (counts victim) (holders victim) owner = true) :
    Storage.Reclamation.Collectible edge
      (fun ref => roots ref ∨ holders ref = owner) victim := by
  have accepted : counts victim = 0 ∧ holders victim < owner := by simpa [eligible] using accepted
  constructor
  · rintro (root | held)
    · have := rootWitness victim root; omega
    · omega
  · intro parent link
    have := edgeWitness parent victim link
    omega

def Writer.replaceInfo (writer : Writer) (before after : ObjectInfo) : IO Unit := do
  unless before.ref == after.ref && before.address == after.address do
    throw (IO.userError "reference accounting changed immutable identity")
  if before == after then return
  let deferred := (← writer.deferred.get).contains before.ref
  if deferred then
    let owner := (← writer.manifest.get).owner
    unless before.holder == owner && after.holder == owner do
      throw (IO.userError "deferred candidate lost its active holder")
  if DeferredCandidates.needs deferred before.incoming then
    unless (← writer.entry (garbageKey before.holder before.ref)) ==
        some (.garbage before.holder before.ref) do
      throw (IO.userError "zero-reference object has no exact candidate")
    writer.set (garbageKey before.holder before.ref) none
  writer.set (objectKey after.ref) (some (.object after))
  if DeferredCandidates.needs deferred after.incoming then
    writer.set (garbageKey after.holder after.ref) (some (.garbage after.holder after.ref))

def Writer.changeCount (writer : Writer) (ref : ObjectRef) (added : Bool) : IO Unit := do
  let before ← writer.info ref
  let incoming ← IO.ofExcept (changedCount before.incoming added)
  writer.replaceInfo before {before with incoming}

/-- Acquiring a named root or returning a put result retains it for this
writer operation. Children remain protected by the counted immutable edges. -/
def Writer.retainIn (writer : Writer) (ref : ObjectRef) : IO Unit := do
  let before ← writer.info ref
  let owner := (← writer.manifest.get).owner
  unless before.holder ≤ owner do throw (IO.userError "object holder exceeds active operation")
  writer.replaceInfo before {before with holder := owner}

def Writer.retain (writer : Writer) (ref : ObjectRef) : IO Unit :=
  writer.withEdits (writer.retainIn ref)

/-- Publish through Session.stage/Session.annotate, just like object writes.
No auxiliary row, dependency edge, or source-body read is introduced. -/
def Writer.annotate (writer : Writer) (ref : ObjectRef) (name value : String) : IO Unit :=
  writer.withEdits do
    writer.retainIn ref
    let before ← writer.info ref
    writer.replaceInfo before (← IO.ofExcept (before.annotate name value))

def dependencies : Object → List ObjectRef
  | .data _ => []
  | .branch left right => [left, right]
  | .record _ refs => refs

/-- Called inside a physical edit group. Only newly written objects held by
this operation may omit their transient candidate row. Resolving their current
count before publication restores the complete zero-reference index. -/
def Writer.resolveCandidate (writer : Writer) (ref : ObjectRef) : IO Unit := do
  let info ← writer.info ref
  unless info.holder == (← writer.manifest.get).owner do
    throw (IO.userError "deferred candidate belongs to another operation")
  if DeferredCandidates.needs false info.incoming then
    writer.set (garbageKey info.holder ref) (some (.garbage info.holder ref))

def Writer.newCandidate (writer : Writer) (ref : ObjectRef) : IO Unit := do
  if (← writer.buffered.get).isNone then
    writer.resolveCandidate ref
    return
  let next := DeferredCandidates.offer (← writer.deferred.get) ref
  writer.deferred.set next.pending
  let _ ← DeferredCandidates.flushM (fun () prior => writer.resolveCandidate prior) () next.flush

def Writer.put (writer : Writer) (object : Object) : IO ObjectRef := writer.withEdits do
  let encoded := object.encode
  let decoded ← IO.ofExcept (Object.decode encoded)
  unless decide (decoded = object) && encoded.size ≤ pageBytes do throw (IO.userError "invalid immutable object")
  if let .data bytes := object then
    unless bytes.size ≤ 4096 do throw (IO.userError "data block exceeds indexed partition")
  let ref := object.reference
  let children := dependencies object
  for child in children do
    unless child.height < ref.height && (← writer.contains child) do
      throw (IO.userError "immutable dependency missing or non-decreasing")
  if ← writer.contains ref then
    unless (← writer.get ref).encode == encoded do throw (IO.userError "immutable object collision")
    writer.retainIn ref
  else
    let address ← writer.append encoded
    let holder := (← writer.manifest.get).owner
    writer.set (objectKey ref) (some (.object ⟨ref, address, 0, holder, []⟩))
    writer.newCandidate ref
    for child in children do writer.changeCount child true
  pure ref

/-- Staging and batched collection share this bounded overlay. All deferred
new-object candidates are resolved before the overlay becomes a manifest root;
neither the overlay nor the queue may cross publication. The enclosing stage
restores its original manifest on error; collection poisons its failed writer. -/
def Writer.withBuffer (writer : Writer) (action : IO α) : IO α := do
  unless (← writer.edits.get).isNone && (← writer.buffered.get).isNone &&
      (← writer.deferred.get).entries.isEmpty do
    throw (IO.userError "nested or unresolved physical write buffer")
  let before ← writer.manifest.get
  writer.buffered.set (some ⟨linked before.root, by cases before.root <;> simp [linked, WriteBuffer.units],
    0, by cases before.root <;> rfl⟩)
  try
    let result ← action
    writer.withEdits do
      let _ ← DeferredCandidates.flushM (fun () ref => writer.resolveCandidate ref)
        () (← writer.deferred.get).entries
      writer.deferred.set DeferredCandidates.empty
    let some resident ← writer.buffered.get | throw (IO.userError "physical write buffer disappeared")
    let root ← writer.persist resident.tree
    writer.manifest.modify fun manifest => {manifest with root, needsVacuum := manifest.needsVacuum || root != manifest.root}
    pure result
  finally
    writer.deferred.set DeferredCandidates.empty
    writer.buffered.set none

def Writer.root (writer : Writer) (name : String) : IO (Option ObjectRef) := do
  writer.reader.root (← writer.manifest.get).root name

def Writer.externalAnnotations (writer : Writer) (ref : ObjectRef) : IO Annotations.Fields := do
  unless ref.valid do throw (IO.userError "invalid immutable object identity")
  match ← writer.entry (annotationKey ref) with
  | none => pure []
  | some (.annotation stored fields) =>
      unless stored == ref do throw (IO.userError "annotation digest collision")
      pure fields
  | _ => throw (IO.userError "physical annotation namespace differs")

def Writer.annotateExternal (writer : Writer) (ref : ObjectRef) (name value : String) : IO Unit :=
  writer.withEdits do
    let before ← writer.externalAnnotations ref
    let after ← IO.ofExcept (Annotations.put before name value)
    if before != after then writer.set (annotationKey ref) (some (.annotation ref after))

/-- Logical object collection hides its source-owned metadata in the same
new physical generation. Older epoch-protected readers retain their captured
annotation root. -/
def Writer.eraseExternalAnnotations (writer : Writer) (ref : ObjectRef) : IO Unit :=
  writer.withEdits do writer.set (annotationKey ref) none

def Writer.catalog (writer : Writer) (name : String) : IO (Option String) := do
  unless !name.isEmpty && name.utf8ByteSize ≤ 256 do throw (IO.userError "invalid catalog name")
  match ← writer.entry (catalogKey name) with
  | none => pure none
  | some (.catalog stored payload) =>
      unless stored == name do throw (IO.userError "catalog digest collision")
      pure (some payload)
  | _ => throw (IO.userError "physical catalog namespace differs")

def Writer.setCatalog (writer : Writer) (name payload : String) : IO Unit :=
  writer.withEdits do
    let entry : Entry := .catalog name payload
    unless entry.valid do throw (IO.userError "invalid physical catalog payload")
    writer.set (catalogKey name) (some entry)

def rootMatches (current expected : Option ObjectRef) : Bool := decide (current = expected)

theorem matched_root_is_expected (current expected : Option ObjectRef)
    (accepted : rootMatches current expected = true) : current = expected := by
  simpa [rootMatches] using accepted

/-- The only visibility point: every referenced append is fsynced first, then
the bounded manifest is atomically replaced and its directory fsynced. -/
def Writer.publish (writer : Writer) : IO Unit := do
  unless (← writer.edits.get).isNone && (← writer.buffered.get).isNone &&
      (← writer.deferred.get).entries.isEmpty do
    throw (IO.userError "publication inside a physical edit group or unresolved write buffer")
  let pending ← writer.manifest.get
  let committed ← writer.committed.get
  -- A duplicate/no-op must not publish bytes from an abandoned batch. Its
  -- counter remains private too, and is charged if a later real edit publishes.
  if {pending with owner := committed.owner} == committed then return
  let manifest := {pending with written := ← writer.written.get}
  writer.flush
  let tail := (← writer.sink.get).map fun sink => Tail.mk sink.segment sink.bytes sink.serial
  let next := {manifest with generation := manifest.generation + 1, tail, allocated := ← writer.allocated.get}
  let bytes : ByteArray := Manifest.encode next
  unless bytes.size ≤ 4096 do throw (IO.userError "physical catalog exceeds its metadata page budget")
  writer.metadataSubmitted.modify (· + bytes.size)
  FileSystem.atomicBytes (manifestPath writer.reader.directory) bytes
  writer.manifest.set next
  writer.committed.set next

structure HeaderEdit where
  expected : Option String
  next : String

def HeaderEdit.accepts (edit : HeaderEdit) (current : Option String) : Bool :=
  decide (current = edit.expected) && !edit.next.isEmpty && (toJson edit.next).compress.utf8ByteSize ≤ 2048

theorem header_edit_exact (edit : HeaderEdit) (current : Option String)
    (accepted : edit.accepts current = true) :
    current = edit.expected ∧ !edit.next.isEmpty = true ∧ (toJson edit.next).compress.utf8ByteSize ≤ 2048 := by
  simpa [HeaderEdit.accepts, and_assoc] using accepted

theorem stale_header_rejected (edit : HeaderEdit) (current : Option String)
    (stale : current ≠ edit.expected) : edit.accepts current = false := by
  simp [HeaderEdit.accepts, stale]

def applyHeader (header : Option HeaderEdit) (manifest : Manifest) : Manifest :=
  {manifest with application := header.map (some ∘ HeaderEdit.next) |>.getD manifest.application}

theorem apply_header_preserves_root (header : Option HeaderEdit) (manifest : Manifest) :
    (applyHeader header manifest).root = manifest.root ∧
    (applyHeader header manifest).roots = manifest.roots := ⟨rfl, rfl⟩

theorem apply_header_exact (edit : HeaderEdit) (manifest : Manifest) :
    (applyHeader (some edit) manifest).application = some edit.next := rfl

def retainedRootCount (count : Nat) (expected next : Option ObjectRef) : Nat :=
  count + (if next.isSome then 1 else 0) - (if expected.isSome then 1 else 0)

theorem unchanged_root_count (count : Nat) (root : Option ObjectRef) :
    retainedRootCount count root root = count := by
  cases root <;> simp [retainedRootCount]

/-- The named root and its application header have one visibility point.
Even when the root address is unchanged, an old header cannot overwrite a
newer generation. Header validation precedes every reference-count edit. -/
def Writer.commitRoot (writer : Writer) (name : String) (expected next : Option ObjectRef)
    (header : Option HeaderEdit := none) : IO Unit := do
  unless rootMatches (← writer.root name) expected do throw (IO.userError "stale physical root publication")
  for edit in header do
    unless edit.accepts (← writer.manifest.get).application do
      throw (IO.userError "stale or invalid application header publication")
  for ref in next do
    unless ← writer.contains ref do throw (IO.userError "root object is missing")
  if expected != next then
    writer.withEdits do
      for ref in next do writer.changeCount ref true
      for ref in expected do writer.changeCount ref false
      writer.set (rootKey name) (next.map (.root name))
  let manifest ← writer.manifest.get
  let roots := retainedRootCount manifest.roots expected next
  writer.manifest.set (applyHeader header {manifest with roots})
  writer.publish

/-- Edit an external root inside an enclosing physical publication batch.
The caller owns existence and sorted-run retention checks. -/
def Writer.editExternalRoot (writer : Writer) (name : String)
    (expected next : Option ObjectRef) (header : Option HeaderEdit := none) : IO Unit := do
  unless rootMatches (← writer.root name) expected do
    throw (IO.userError "stale external root publication")
  for edit in header do
    unless edit.accepts (← writer.manifest.get).application do
      throw (IO.userError "stale or invalid application header publication")
  for ref in next do unless ref.valid do throw (IO.userError "invalid external root reference")
  if expected != next then
    writer.withEdits do writer.set (rootKey name) (next.map (.externalRoot name))
  let manifest ← writer.manifest.get
  let roots := retainedRootCount manifest.roots expected next
  writer.manifest.set (applyHeader header {manifest with roots})

/-- Publish a root whose immutable object lives in the sorted object runs.
Existence is checked by the run store before this call; the physical catalog
stores only the visibility pointer and therefore performs no per-object body
index rewrite. -/
def Writer.commitExternalRoot (writer : Writer) (name : String)
    (expected next : Option ObjectRef) (header : Option HeaderEdit := none) : IO Unit := do
  writer.editExternalRoot name expected next header
  writer.publish

structure Collected (budget : Nat) where
  count : Nat
  bounded : count ≤ budget

theorem collection_bounded (result : Collected budget) : result.count ≤ budget := result.bounded

inductive CollectBoundary where
  | ready | published
  deriving BEq, DecidableEq

def Writer.collectWithin (writer : Writer)
    (observe : CollectBoundary → ObjectRef → IO Unit) (checkpointEach : Bool := true) :
    (budget : Nat) → IO (Collected budget)
  | 0 => pure ⟨0, by omega⟩
  | budget + 1 => do
    let manifest ← writer.manifest.get
    let tree := (← writer.buffered.get).map (·.tree) |>.getD (linked manifest.root)
    let some (key, entry) ← writer.reader.firstTree tree [true, true] [] (keyLimit manifest.owner + 1) |
      return ⟨0, by omega⟩
    let .garbage holder ref := entry | throw (IO.userError "invalid garbage candidate namespace")
    unless key == garbageKey holder ref && holder ≤ manifest.owner do
      throw (IO.userError "misrouted or future garbage candidate")
    let info ← writer.info ref
    unless info.incoming == 0 && info.holder == holder do
      throw (IO.userError "garbage candidate differs from reference accounting")
    unless eligible info.incoming info.holder manifest.owner do return ⟨0, by omega⟩
    let object ← writer.get ref
    writer.withEdits do
      writer.set (garbageKey holder ref) none
      writer.set (objectKey ref) none
      for child in dependencies object do writer.changeCount child false
    observe .ready ref
    if checkpointEach then
      writer.publish
      observe .published ref
    let rest ← Writer.collectWithin writer observe checkpointEach budget
    pure ⟨rest.count + 1, by have := rest.bounded; omega⟩

/-- One bounded logical sweep. Each successful object removal updates at most
four child counts and is published before examining another candidate. Older
readers keep their immutable physical index; no segment bytes are unlinked.
Physical segment compaction must additionally protect those reader snapshots. -/
def Writer.collect (writer : Writer) (budget : Nat)
    (observe : CollectBoundary → ObjectRef → IO Unit := fun _ _ => pure ()) : IO (Collected budget) := do
  unless 0 < budget && budget ≤ 256 do throw (IO.userError "invalid object collection budget")
  Writer.collectWithin writer observe true budget

/-- Group a bounded number of logical removals in the existing certified
write buffer. Until publication the previous root still owns every object;
interruption cannot expose half-applied reference-count decrements. -/
def Writer.collectBatch (writer : Writer) (budget : Nat)
    (observe : CollectBoundary → ObjectRef → IO Unit := fun _ _ => pure ()) : IO (Collected budget) := do
  unless 0 < budget && budget ≤ 256 do throw (IO.userError "invalid object collection budget")
  try
    let result ← writer.withBuffer (writer.collectWithin observe false budget)
    writer.publish
    pure result
  catch error => writer.failed.set true; throw error

inductive VacuumBoundary where
  | relocated | retired | deleted
  deriving BEq, DecidableEq

inductive VacuumStep where
  | idle | deferred | progress (deleted : Bool := false)

/-- An interrupted sweep and recovery of unpublished allocations bypass
pacing. Only starting another ordinary whole-range scan needs append credit. -/
def Writer.automaticDue (writer : Writer) : IO Bool := do
  let manifest ← writer.manifest.get
  pure (manifest.vacuum.isSome || manifest.repair ||
    (← writer.allocated.get) > manifest.allocated ||
    (manifest.needsVacuum &&
      CompactionBudget.due manifest.retainedBytes ((← writer.written.get) - manifest.baseline)))

def Writer.beginVacuum (writer : Writer) (automatic : Bool := false) : IO Bool := do
  let manifest ← writer.manifest.get
  if manifest.vacuum.isSome then return true
  let stop ← writer.allocated.get
  unless manifest.needsVacuum || manifest.repair || stop > manifest.allocated do return false
  if automatic && !(← writer.automaticDue) then return false
  if manifest.reclaimed == stop then
    writer.manifest.set {manifest with needsVacuum := false, repair := false}
    writer.publish
    return false
  writer.seal
  let limit ← readExtent writer.reader.directory manifest.reclaimed
  let vacuum : Vacuum := ⟨stop, manifest.reclaimed, magic.size, limit, false, ← writer.written.get⟩
  writer.manifest.set {manifest with vacuum := some vacuum, needsVacuum := false, repair := false}
  writer.publish
  pure true

/-- A forward physical scan relocates only records still named by the current
index. Updating a child rewrites its ancestors, so later old ancestor frames
are already obsolete. No whole-graph mark set or body reconstruction is used. -/
def Writer.relocate (writer : Writer) (address : Address) : IO Unit := do
  let bytes ← writer.reader.read address
  if bytes[0]! ≤ 2 then
    let object ← IO.ofExcept (Object.decode bytes)
    if let some info ← writer.info? object.reference then
      if info.address == address then
        let next ← writer.append bytes
        writer.set (objectKey info.ref) (some (.object {info with address := next}))
  else
    let node ← IO.ofExcept (Node.decode bytes)
    let manifest ← writer.manifest.get
    unless node.anchor.length ≤ keyLimit manifest.owner do
      throw (IO.userError "physical compaction anchor exceeds routing depth")
    if (← writer.reader.nodeAt manifest.root node.anchor) == some address then
      let pointers := node.zero.toList ++ node.one.toList ++
        (match node.value with | some (.object info) => [info.address] | _ => [])
      for child in pointers do
        unless child.serial != address.serial && manifest.reclaimed ≤ child.serial do
          throw (IO.userError "compaction left a reference behind its scan frontier")
      let tree ← writer.reader.expand manifest.root node.anchor
      let root ← writer.persist tree
      writer.manifest.set {manifest with root}

def Writer.vacuumStep (writer : Writer)
    (observe : VacuumBoundary → IO Unit) (checkpointEveryFrame : Bool := true)
    (automatic : Bool := false) : IO VacuumStep := do
  unless ← writer.beginVacuum automatic do return .idle
  let manifest ← writer.manifest.get
  let some vacuum := manifest.vacuum | throw (IO.userError "compaction state disappeared")
  if vacuum.retiring then
    let guard ← Epoch.openGuard writer.reader.directory (manifest.epoch - 1)
    unless ← FileSystem.tryReadLock guard true do return .deferred
    try
      -- Reaching this state already published a root outside this segment and
      -- a new reader cohort. Deletion can be resumed after either unlink.
      let path := segmentPath writer.reader.directory (segmentId vacuum.serial)
      for path in [path, extentPath writer.reader.directory vacuum.serial] do
        let _ ← FileSystem.removeRegular path.toString
        pure ()
      writer.reader.handles.modify (·.filter fun item => item.2.1 != vacuum.serial)
      writer.reader.nodes.modify (·.filter fun item => item.1.serial != vacuum.serial)
      observe .deleted
      let reclaimed := vacuum.serial + 1
      let next := if reclaimed < vacuum.stop then
          some {vacuum with serial := reclaimed, next := 0, limit := 0, retiring := false}
        else none
      let written ← writer.written.get
      let completed := next.isNone
      writer.manifest.set {manifest with
        reclaimed, vacuum := next,
        baseline := if completed then written else manifest.baseline,
        retainedBytes := if completed then written - vacuum.startWritten else manifest.retainedBytes}
      writer.publish
      pure (.progress true)
    finally FileSystem.unlockRead guard
  else if vacuum.next == 0 then
    let limit ← readExtent writer.reader.directory vacuum.serial
    writer.manifest.set {manifest with vacuum := some {vacuum with next := magic.size, limit}}
    writer.publish
    pure (.progress false)
  else if vacuum.next < vacuum.limit then
    let cursor : ScanCursor := ⟨segmentId vacuum.serial, vacuum.next, vacuum.limit, vacuum.serial⟩
    let page ← writer.reader.scan cursor 1
    let some address := page.records[0]? | throw (IO.userError "compaction scan did not advance")
    writer.relocate address
    writer.manifest.modify fun current => {current with vacuum := some {vacuum with next := page.cursor.next}}
    observe .relocated
    if checkpointEveryFrame then writer.publish
    pure (.progress false)
  else
    if manifest.externalRetirement then return .deferred
    let guard ← Epoch.openGuard writer.reader.directory (manifest.epoch + 1)
    unless ← FileSystem.tryReadLock guard true do return .deferred
    -- Probe the inactive cohort, then release BEFORE publishing it. A late
    -- stale reader still fails full-generation revalidation; a reader of the
    -- new manifest must never wait behind this collector's publication IO.
    FileSystem.unlockRead guard
    writer.manifest.set {manifest with epoch := manifest.epoch + 1, vacuum := some {vacuum with retiring := true}}
    writer.publish
    observe .retired
    pure (.progress false)

structure Compacted (budget : Nat) where
  steps : Nat
  bounded : steps ≤ budget
  deleted : Nat := 0
  deferred : Bool := false

def Writer.vacuumWithin (writer : Writer) (observe : VacuumBoundary → IO Unit)
    (checkpointEveryFrame automatic : Bool) :
    (budget : Nat) → IO (Compacted budget)
  | 0 => pure ⟨0, by omega, 0, false⟩
  | budget + 1 => do
    match ← writer.vacuumStep observe checkpointEveryFrame automatic with
    | .idle => pure ⟨0, by omega, 0, false⟩
    | .deferred => pure ⟨0, by omega, 0, true⟩
    | .progress deleted =>
      let rest ← writer.vacuumWithin observe checkpointEveryFrame automatic budget
      pure ⟨rest.steps + 1, by have := rest.bounded; omega,
        rest.deleted + if deleted then 1 else 0, rest.deferred⟩

theorem compaction_bounded (result : Compacted budget) : result.steps ≤ budget := result.bounded

def Writer.compact (writer : Writer) (budget : Nat)
    (observe : VacuumBoundary → IO Unit := fun _ => pure ())
    (checkpointEveryFrame : Bool := true) (automatic : Bool := false) : IO (Compacted budget) := do
  unless 0 < budget && budget ≤ 256 do throw (IO.userError "invalid physical compaction budget")
  unless (← writer.edits.get).isNone && (← writer.buffered.get).isNone && !(← writer.failed.get) do
    throw (IO.userError "compaction requires a healthy unstaged writer")
  let result ← writer.vacuumWithin observe checkpointEveryFrame automatic budget
  -- Relocations may share a bounded publication batch. Retirement and deletion
  -- still publish inside vacuumStep, before any old bytes can be removed. A
  -- crash before this publication resumes the previous root/cursor together.
  writer.publish
  pure result

structure Audit where
  todo : List (Address × Radix.Key)
  pages : Nat := 0
  objects : Nat := 0
  roots : Nat := 0

def Audit.start (manifest : Manifest) : Audit :=
  ⟨manifest.root.toList.map (·, []), 0, 0, 0⟩

/-- Offline integrity checking is paged too. This walks only the committed
physical index; it verifies every reachable entry, hash and dependency without
reconstructing the stored graph or retaining a corpus-sized visited set. -/
def Reader.audit (reader : Reader) (manifest : Manifest) (cursor : Audit)
    (budget : Nat) : IO Audit := do
  unless 0 < budget && budget ≤ 256 do throw (IO.userError "invalid physical audit page budget")
  let mut cursor := cursor
  for _ in [:budget] do
    let (address, leading) :: rest := cursor.todo | return cursor
    let node ← reader.node address
    let key := leading ++ node.stem
    unless node.anchor == leading do throw (IO.userError "physical audit found a different routing anchor")
    unless key.length ≤ keyLimit manifest.owner do throw (IO.userError "physical audit exceeded routing depth")
    cursor := {cursor with todo := rest, pages := cursor.pages + 1}
    if let some entry := node.value then
      match entry with
      | .object info =>
        let ref := info.ref
        let stored := info.address
        unless key == objectKey ref && (← reader.location manifest.root ref) == some stored do
          throw (IO.userError "physical audit found a misrouted object")
        unless info.holder ≤ manifest.owner do throw (IO.userError "physical audit found a future holder")
        let candidate ← reader.entry manifest.root (garbageKey info.holder ref)
        unless candidate == (if info.incoming == 0 then some (.garbage info.holder ref) else none) do
          throw (IO.userError "physical audit found invalid zero-reference membership")
        let object ← reader.get manifest.root ref
        let children := match object with
          | .data _ => []
          | .branch left right => [left, right]
          | .record _ children => children
        for child in children do
          let childInfo ← reader.info manifest.root child
          unless child.height < ref.height && childInfo.any (fun info => info.incoming > 0) do
            throw (IO.userError "physical audit found a missing or non-decreasing dependency")
        cursor := {cursor with objects := cursor.objects + 1}
      | .root name ref =>
        unless key == rootKey name && (← reader.info manifest.root ref).any (fun info => info.incoming > 0) do
          throw (IO.userError "physical audit found a misrouted or dangling root")
        cursor := {cursor with roots := cursor.roots + 1}
      | .externalRoot name ref =>
        unless key == rootKey name && ref.valid do
          throw (IO.userError "physical audit found a misrouted external root")
        cursor := {cursor with roots := cursor.roots + 1}
      | .garbage holder ref =>
        unless key == garbageKey holder ref && holder ≤ manifest.owner &&
            (← reader.info manifest.root ref).any (fun info => info.incoming == 0 && info.holder == holder) do
          throw (IO.userError "physical audit found an invalid garbage candidate")
      | .annotation ref fields =>
        unless key == annotationKey ref && ref.valid && Annotations.bytes fields ≤ 4096 do
          throw (IO.userError "physical audit found a misrouted annotation")
      | .catalog name payload =>
        unless key == catalogKey name && !payload.isEmpty && payload.utf8ByteSize ≤ 49152 do
          throw (IO.userError "physical audit found a misrouted catalog")
    for child in node.one do
      unless key.length < keyLimit manifest.owner do throw (IO.userError "physical audit found an over-deep branch")
      cursor := {cursor with todo := (child, key ++ [true]) :: cursor.todo}
    for child in node.zero do
      unless key.length < keyLimit manifest.owner do throw (IO.userError "physical audit found an over-deep branch")
      cursor := {cursor with todo := (child, key ++ [false]) :: cursor.todo}
  pure cursor

end Eggshell.DB.Segment

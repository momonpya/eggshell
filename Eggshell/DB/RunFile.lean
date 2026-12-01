module

public import Eggshell.DB.RunDirectory
public import Eggshell.Blake3
public import Eggshell.FileSystem

@[expose] public section
namespace Eggshell.DB.RunFile
open Lean

/-- This format is separate from the old object-indexed segment format.
There is no object registry, incoming count or radix tree behind an address. -/
def magic : ByteArray := "eggshell.rows.run.v1\n".toUTF8

def validDigest (id : String) : Bool :=
  id.length == 64 && id.toList.all (fun c => ('0' ≤ c && c ≤ '9') || ('a' ≤ c && c ≤ 'f'))

def digest (bytes : ByteArray) : String :=
  Blake3.hex (Blake3.digest "eggshell.rows.page.v1".toUTF8 [bytes])

/-- `run` is an immutable-file identity, never a user path. The checksum
checks page integrity; it is not a content-object index key or authentication. -/
structure Address where
  run : String
  offset : Nat
  size : Nat
  checksum : String
  deriving ToJson, FromJson, BEq, DecidableEq

def addressCodec : Wire.Codec Address :=
  (Wire.text.product (Wire.natural.product (Wire.natural.product Wire.text))).iso
    (fun address => (address.run, address.offset, address.size, address.checksum))
    (fun (run, offset, size, checksum) => ⟨run, offset, size, checksum⟩)
    (by intro address; cases address; rfl)

def Address.valid (address : Address) : Bool :=
  validDigest address.run && validDigest address.checksum && magic.size ≤ address.offset &&
    0 < address.size && address.size ≤ 65536 && address.offset + address.size < 2 ^ 63

/-- The durable extent binds the file incarnation and acknowledged prefix.
Partial appends beyond it are never inferred to be committed rows. -/
structure Extent where
  run : String
  bytes : Nat
  deriving ToJson, FromJson, BEq, DecidableEq

def Extent.valid (extent : Extent) : Bool :=
  validDigest extent.run && magic.size ≤ extent.bytes && extent.bytes < 2 ^ 63

def contains (extent : Extent) (address : Address) : Bool :=
  address.valid && address.run == extent.run && address.offset + address.size ≤ extent.bytes

theorem accepted_interval (extent : Extent) (address : Address)
    (accepted : contains extent address = true) :
    address.run = extent.run ∧ address.offset + address.size ≤ extent.bytes := by
  simp only [contains, Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at accepted
  exact ⟨accepted.1.2, accepted.2⟩

theorem append_preserves_interval (before added : List UInt8) (offset size : Nat)
    (within : offset + size ≤ before.length) :
    ((before ++ added).drop offset).take size = (before.drop offset).take size := by
  rw [List.drop_append_of_le_length (by omega), List.take_append_of_le_length]
  simp only [List.length_drop]; omega

theorem recover_preserves_interval (bytes : List UInt8) (boundary offset size : Nat)
    (within : offset + size ≤ boundary) :
    ((bytes.take boundary).drop offset).take size = (bytes.drop offset).take size := by
  rw [List.take_drop, List.take_take, Nat.min_eq_left within, ← List.take_drop]

def path (directory : System.FilePath) (run : String) : System.FilePath :=
  directory / (run ++ ".rows")

structure Ticket where
  run : String
  generation : Nat
  deriving ToJson, FromJson, BEq, DecidableEq

/-- The extent and the checkpoint address are acknowledged in one atomic
record. A checkpoint is a bounded page in this run, not inline user data. -/
structure Head where
  ticket : Ticket
  extent : Extent
  checkpoint : Option Address := none
  sealed : Bool := false
  deriving ToJson, FromJson

def Head.valid (head : Head) : Bool :=
  head.extent.valid && head.ticket.run == head.extent.run &&
    head.checkpoint.all (contains head.extent)

def accepts (head : Head) (ticket : Ticket) : Bool :=
  !head.sealed && decide (head.ticket = ticket)

theorem accepts_exact (head : Head) (ticket : Ticket) (accepted : accepts head ticket = true) :
    head.sealed = false ∧ head.ticket = ticket := by
  simpa [accepts] using accepted

theorem stale_rejected (head : Head) (ticket : Ticket) (changed : head.ticket ≠ ticket) :
    accepts head ticket = false := by simp [accepts, changed]

def Head.advance (head : Head) (extent : Extent) (checkpoint : Option Address)
    (sealed : Bool) : Except String Head :=
  if head.valid && !head.sealed && extent.valid && extent.run == head.extent.run &&
      head.extent.bytes ≤ extent.bytes && checkpoint.all (contains extent) then
    .ok ⟨⟨head.ticket.run, head.ticket.generation + 1⟩, extent, checkpoint, sealed⟩
  else .error "invalid run publication or shrinking acknowledged extent"

theorem publication_extends (before : Head) (extent : Extent) (checkpoint : Option Address)
    (sealed : Bool) (after : Head) (accepted : before.advance extent checkpoint sealed = .ok after) :
    after.extent.run = before.extent.run ∧ before.extent.bytes ≤ after.extent.bytes ∧
      after.ticket.generation = before.ticket.generation + 1 := by
  unfold Head.advance at accepted
  split at accepted
  · rename_i valid
    simp only [Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq, decide_eq_true_eq] at valid
    cases accepted
    exact ⟨valid.1.1.2, valid.1.2, rfl⟩
  · contradiction

theorem publication_preserves_address (before : Head) (extent : Extent) (checkpoint : Option Address)
    (sealed : Bool) (after : Head) (accepted : before.advance extent checkpoint sealed = .ok after)
    (address : Address) (acknowledged : contains before.extent address = true) :
    contains after.extent address = true := by
  obtain ⟨same, grows, _⟩ := publication_extends before extent checkpoint sealed after accepted
  simp only [contains, Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at acknowledged ⊢
  exact ⟨⟨acknowledged.1.1, by rw [same]; exact acknowledged.1.2⟩, Nat.le_trans acknowledged.2 grows⟩

theorem publication_valid (before : Head) (extent : Extent) (checkpoint : Option Address)
    (sealed : Bool) (after : Head) (accepted : before.advance extent checkpoint sealed = .ok after) :
    after.valid = true := by
  unfold Head.advance at accepted
  split at accepted
  · rename_i valid
    simp only [Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq, decide_eq_true_eq] at valid
    have oldValid := valid.1.1.1.1.1
    simp only [Head.valid, Bool.and_eq_true, beq_iff_eq] at oldValid
    cases accepted
    simp only [Head.valid, Bool.and_eq_true, beq_iff_eq]
    exact ⟨⟨valid.1.1.1.2, oldValid.1.2.trans valid.1.1.2.symm⟩, valid.2⟩

  · contradiction

/-- Even a metadata-only commit at the same byte offset invalidates its
previous recovery ticket. This is not inferred from file length. -/
theorem publication_revokes_ticket (before : Head) (extent : Extent) (checkpoint : Option Address)
    (sealed : Bool) (after : Head) (accepted : before.advance extent checkpoint sealed = .ok after) :
    accepts after before.ticket = false := by
  have generation := (publication_extends before extent checkpoint sealed after accepted).2.2
  apply stale_rejected
  intro same
  have equal := congrArg Ticket.generation same
  omega

def headPath (directory : System.FilePath) (run : String) : System.FilePath :=
  directory / (run ++ ".head")

def Head.encode (head : Head) : ByteArray :=
  (toJson ("eggshell.rows.owner.v1", head)).compress.toUTF8

def readHead (directory : System.FilePath) (run : String) : IO Head := do
  unless validDigest run do throw (IO.userError "invalid run owner identity")
  let bytes ← FileSystem.boundedBytes (headPath directory run) 4096
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid run owner encoding")
  let (format, head) : String × Head ← IO.ofExcept (Json.parse text >>= fromJson?)
  unless format == "eggshell.rows.owner.v1" && head.valid && head.ticket.run == run do
    throw (IO.userError "invalid run owner record")
  pure head

/-- A merge/snapshot gets independent durable names for a sealed input. The
shared per-run guard excludes retirement while both links are installed.
No global lock is taken and no input payload is read or copied here. -/
def pinSealed (source destination : System.FilePath) (ticket : Ticket) : IO Head := do
  unless validDigest ticket.run do throw (IO.userError "invalid pinned run identity")
  let guard ← FileSystem.openRead (source / (ticket.run ++ ".lock")).toString
  unless ← FileSystem.tryReadLock guard false do
    throw (IO.userError "run ownership changed; retry pinning without waiting")
  try
    let head ← readHead source ticket.run
    unless head.sealed && decide (head.ticket = ticket) do
      throw (IO.userError "cannot pin a mutable or different run incarnation")
    FileSystem.durableDirectory destination
    let _ ← FileSystem.linkRegular (path source ticket.run).toString (path destination ticket.run).toString
    let _ ← FileSystem.linkRegular (headPath source ticket.run).toString (headPath destination ticket.run).toString
    pure head
  finally FileSystem.unlockRead guard

structure Reader where
  extent : Extent
  handle : FileSystem.ReadHandle

def Reader.open (directory : System.FilePath) (extent : Extent) : IO Reader := do
  unless extent.valid do throw (IO.userError "invalid row-run extent")
  let handle ← FileSystem.openRead (path directory extent.run).toString
  unless (← FileSystem.readVersion handle).bytes ≥ extent.bytes &&
      (← FileSystem.readPage handle 0 magic.size.toUSize) == magic do
    throw (IO.userError "truncated or foreign row-run file")
  pure ⟨extent, handle⟩

def Reader.read (reader : Reader) (address : Address) : IO ByteArray := do
  unless contains reader.extent address do
    throw (IO.userError "page address is outside its acknowledged run extent")
  let mut bytes := ByteArray.empty
  for _ in [:16] do
    if bytes.size == address.size then break
    let requested := min 4096 (address.size - bytes.size)
    let part ← FileSystem.readPage reader.handle (address.offset + bytes.size).toUInt64 requested.toUSize
    unless part.size == requested do throw (IO.userError "truncated row-run page")
    bytes := bytes ++ part
  unless bytes.size == address.size && digest bytes == address.checksum do
    throw (IO.userError "row-run page was truncated or corrupted")
  pure bytes

structure Writer where
  directory : System.FilePath
  run : String
  handle : FileSystem.AppendHandle
  bytes : IO.Ref Nat
  alive : IO.Ref Bool
  failed : IO.Ref Bool
  current : IO.Ref Head
  /-- Exact page bytes sent to appendAt by this writer, including discarded
  intermediate output. Sync and catalog bytes are accounted separately. -/
  appended : IO.Ref Nat
  metadataWritten : IO.Ref Nat

def Writer.check (writer : Writer) : IO Unit := do
  unless ← writer.alive.get do throw (IO.userError "row-run writer is closed")
  if ← writer.failed.get then throw (IO.userError "row-run writer requires recovery")
  if (← writer.current.get).sealed then throw (IO.userError "row-run is sealed")

/-- No per-row framing/indexing: the directory owns the page extent and its
checksum. An IO failure poisons the writer until prefix recovery. -/
def Writer.append (writer : Writer) (bytes : ByteArray) : IO Address := do
  writer.check
  let offset ← writer.bytes.get
  let address : Address := ⟨writer.run, offset, bytes.size, digest bytes⟩
  unless address.valid do throw (IO.userError "invalid row-run page size or offset")
  try
    FileSystem.appendAt writer.handle offset.toUInt64 bytes
    writer.bytes.set (offset + bytes.size)
    writer.appended.modify (· + bytes.size)
    pure address
  catch error => writer.failed.set true; throw error

inductive Boundary where
  | synced | published
  deriving BEq, DecidableEq

/-- Sync pages first, then acknowledge their extent and restart pointer in
one atomic owner record. Ambiguous publication errors poison this handle;
recovery reads the disk record, never a caller-supplied older byte offset. -/
def Writer.publish (writer : Writer) (checkpoint : Option Address) (sealed : Bool := false)
    (observe : Boundary → IO Unit := fun _ => pure ()) : IO Head := do
  writer.check
  let before ← writer.current.get
  let after ← IO.ofExcept (before.advance ⟨writer.run, ← writer.bytes.get⟩ checkpoint sealed)
  let bytes := after.encode
  unless bytes.size ≤ 4096 do throw (IO.userError "run owner record exceeds its metadata budget")
  try
    FileSystem.syncAppend writer.handle
    observe .synced
    FileSystem.atomicBytes (headPath writer.directory writer.run) bytes
    writer.metadataWritten.modify (· + bytes.size)
    writer.current.set after
    observe .published
    pure after
  catch error => writer.failed.set true; throw error

def freshIdentity : IO String := Blake3.hex <$> IO.getRandomBytes 32

/-- Idempotently materialize a catalog-planned run identity. Repeating this
after death accepts only the exact initial bytes; a progressed owner record is
opened by its caller instead of being overwritten. -/
def createPlanned (directory : System.FilePath) (run : String) : IO Head := do
  unless validDigest run do throw (IO.userError "invalid planned row-run identity")
  FileSystem.durableDirectory directory
  FileSystem.immutableBytes (path directory run) magic
  FileSystem.immutableBytes (directory / (run ++ ".lock")) ByteArray.empty
  let head : Head := ⟨⟨run, 0⟩, ⟨run, magic.size⟩, none, false⟩
  FileSystem.immutableBytes (headPath directory run) head.encode
  pure head

def fresh (directory : System.FilePath) : IO Head := do
  let run ← freshIdentity
  if (← FileSystem.symlinkMetadata? (path directory run)).isSome then
    throw (IO.userError "row-run identity collision")
  createPlanned directory run

/-- Exclusive ownership is per output run and never waits. The generation
check precedes every truncation, including metadata-only generations at the
same byte offset. Sealed runs cannot become writable again through this API. -/
def withWriter (directory : System.FilePath) (ticket : Ticket)
    (action : Writer → IO α) : IO α := do
  unless validDigest ticket.run do throw (IO.userError "invalid row-run recovery identity")
  let guard ← FileSystem.openRead (directory / (ticket.run ++ ".lock")).toString
  unless ← FileSystem.tryReadLock guard true do
    throw (IO.userError "row-run output already has a writer; retry without waiting")
  try
    let head ← readHead directory ticket.run
    unless accepts head ticket do throw (IO.userError "stale run owner or sealed output")
    let extent := head.extent
    let reader ← Reader.open directory extent
    let current ← FileSystem.readVersion reader.handle
    let handle ← FileSystem.openAppend (path directory extent.run).toString
    let alive ← IO.mkRef true
    try
      if current.bytes > extent.bytes then
        FileSystem.truncateAppend handle current.bytes.toUInt64 extent.bytes.toUInt64
      let writer : Writer := ⟨directory, extent.run, handle, ← IO.mkRef extent.bytes,
        alive, ← IO.mkRef false, ← IO.mkRef head, ← IO.mkRef 0, ← IO.mkRef 0⟩
      action writer
    finally
      alive.set false
      FileSystem.closeAppend handle
  finally FileSystem.unlockRead guard

end Eggshell.DB.RunFile

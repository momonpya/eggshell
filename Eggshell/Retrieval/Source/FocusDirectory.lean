module

public import Eggshell.DB.PreparedRoot
public import Eggshell.Retrieval.FocusWindows
public import Eggshell.Retrieval.QueryLiterals

@[expose] public section
namespace Eggshell.FocusDirectory
open Lean DB Persistence.Store

def implementation : String :=
  Sha256.hex ((include_str "FocusDirectory.lean").toUTF8 ++ Plugin.focusWindowContract.toUTF8 ++
    (include_str "../QueryLiterals.lean").toUTF8 ++
    (include_str "../IdentifierParts.lean").toUTF8 ++
    (include_str "../RetrievalCategories.lean").toUTF8 ++
    (include_str "../SearchUnicode.lean").toUTF8)

def folder (source : Snapshot) (storage : Sidecar.Storage) : IO System.FilePath := do
  return (← Sidecar.locate source storage).indexes / "focus-windows" / implementation

def authority (source : Snapshot) : String :=
  "eggshell.focus-windows:" ++ source.head.identity ++ ":" ++ implementation

structure Position where
  owner : Nat
  work : Nat
  index : Nat
  key : String
  suffixes : List (List String)

structure LiteralRows where
  work : Nat
  slots : Array (List (List String))
  deriving ToJson, FromJson

def maxLiteralBytes : Nat := 1024*1024

def packedCodec : Wire.Codec (Nat × List UInt8) := Wire.natural.product Wire.blob

def packedKeyWidth : Nat := 32

def unpack (work : Nat) (bytes : List UInt8) : Option (Nat × List String) := do
  let data := bytes.toByteArray
  if data.size == 0 || data.size % packedKeyWidth != 0 then none
  else some (work,(List.range (data.size / packedKeyWidth)).map fun index =>
    Wire.hex (data.extract (index * packedKeyWidth) ((index + 1) * packedKeyWidth)).data.toList)

def pack (work : Nat) (keys : Array String) : Except String ByteArray := do
  let mut bytes := ByteArray.empty
  for value in keys do
    let data ← Wire.fromHex value
    unless data.length == packedKeyWidth do throw "invalid focus window key"
    bytes := bytes ++ data.toByteArray
  pure (packedCodec.encode (work, bytes.data.toList)).toByteArray

def projectKey (workChars index : Nat) (originalKey : String) (readOriginal : IO String) : IO String := do
  if Plugin.evidenceWindowStart workChars index == 0 then pure originalKey
  else return windowKey (Plugin.evidenceWindowText workChars index (← readOriginal))

theorem projection_preserves_slot_domain (workChars : Nat) (windows : List String) :
    ((windows.zipIdx.map fun (text, index) => windowKey (Plugin.evidenceWindowText workChars index text))).length =
      windows.length := by simp

structure Manifest where
  source : PageMap.Head
  candidates : Nat
  deriving ToJson, FromJson

structure Table where
  index : Snapshot
  manifest : Manifest

def readTable? (source index : Snapshot) : IO (Option Table) := do
  unless index.head.authority == authority source do throw (IO.userError "foreign focus directory")
  let some raw ← index.get "manifest" | return none
  unless raw.size ≤ 16384 do throw (IO.userError "oversized focus manifest")
  let some text := String.fromUTF8? raw | throw (IO.userError "invalid focus manifest")
  let manifest ← IO.ofExcept (Json.parse text >>= fromJson? (α := Manifest))
  unless manifest.source.identity == source.head.identity &&
      manifest.source.authority == source.head.authority do
    throw (IO.userError "foreign focus source")
  return some ⟨index, manifest⟩

def latest? (source : Snapshot) (storage : Sidecar.Storage) : IO (Option Table) := do
  let some index ← Sidecar.openIndex? (← folder source storage) | return none
  readTable? source index

structure Reader where
  table : Table
  /-- Each candidate changed after the prepared publication must use the
  requesting source directly. This includes retractions and reinsertions. -/
  changed : Std.HashSet Nat

def openAt? (source : Snapshot) (storage : Sidecar.Storage) : IO (Option Reader) := do
  let some latest ← latest? source storage | return none
  if latest.manifest.source == source.head then return some ⟨latest, {}⟩
  if let some index ← PreparedRoot.select? source latest.index then
    let some table ← readTable? source index | return none
    if ← SourceDelta.sameSources source table.manifest.source then return some ⟨table, {}⟩
  let basis := latest.manifest.source
  unless basis.revision ≤ source.head.revision &&
    source.head.revision - basis.revision ≤ 128 do return none
  let some retained ← PageMap.HistoryReader.make? source basis | return none
  let some delta ← SourceDelta.read? source retained.snapshot.head | return none
  let changed ← SourceDelta.candidates retained.snapshot source delta
  unless changed.owners.length ≤ 128 do return none
  return some ⟨latest, Std.HashSet.ofList changed.owners⟩

def open? (source : Snapshot) : IO (Option Reader) := do
  for storage in [.database, .user] do
    if let some table ← try openAt? source storage catch _ => pure none then return some table
  return none

def Reader.keys? (reader : Reader) (owner work : Nat) : IO (Option (List String)) := do
  if reader.changed.contains owner then return none
  let index := reader.table.index
  let some size ← index.get (key "focus" owner) | return none
  if (← IO.ofExcept (payloadSize (some size))) == 0 then return none
  let raw ← readChunks index index.get "focus" owner
  let ((originalWork, bytes), tail) ← IO.ofExcept (packedCodec.decode raw.data.toList)
  unless tail.isEmpty && originalWork == work do return none
  return (unpack originalWork bytes).map Prod.snd

def Reader.literalRows? (reader : Reader) (owner work : Nat) : IO (Option LiteralRows) := do
  if reader.changed.contains owner then return none
  let index := reader.table.index
  let some rawSize ← index.get (key "literal-focus" owner) | return none
  let size ← IO.ofExcept (payloadSize (some rawSize))
  unless 0 < size && size ≤ maxLiteralBytes do return none
  let bytes ← readChunks index index.get "literal-focus" owner
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid focus literals")
  let rows ← IO.ofExcept (Json.parse text >>= fromJson? (α := LiteralRows))
  unless rows.work == work && !rows.slots.isEmpty do return none
  return some rows

/-- Consume the exact per-position keys computed by the numerical warm
planner. The caller already owns the DB's preparation claim. -/
def publish (source : Snapshot) (storage : Sidecar.Storage) (basis : Option PageMap.Head)
    (changed : List Nat) (positions : List Position) : IO Unit := do
  let previous ← latest? source storage
  if let some old := previous then
    if old.manifest.source == source.head then return ← PreparedRoot.publish source old.index
    if old.manifest.source.revision > source.head.revision then return
  PreparedRoot.requireSource source
  let mut rows : Std.TreeMap Nat (Array String × LiteralRows) := {}
  for position in positions do
    let (keys, literals) := rows.getD position.owner (#[], ⟨position.work,#[]⟩)
    unless literals.work == position.work && keys.size == position.index do
      throw (IO.userError "focus producer changed original window order")
    rows := rows.insert position.owner
      (keys.push position.key, { literals with slots := literals.slots.push position.suffixes })
  let count ← getNat source.get "candidates"
  let sidecar ← Sidecar.locate source storage
  let parent ← Sidecar.childDirectory sidecar.indexes "focus-windows"
  let index ← match previous with
    | some old => pure old.index
    | none =>
      let directory := parent / implementation
      if let some existing ← PageMap.open? directory then pure existing
      else PageMap.create directory (authority source)
  let (_, head, _) ← PageMap.withWriter index fun writer => do
    if let some basis := basis then
      let some old := previous | throw (IO.userError "missing prepared focus basis")
      unless old.manifest.source == basis do throw (IO.userError "focus basis changed during warm")
      let affected := Std.HashSet.ofList changed
      unless rows.toList.all (fun (owner, _) => affected.contains owner) do
        throw (IO.userError "focus delta contains an unchanged owner")
      let mut touched := 0
      for owner in changed do
        if let some raw ← index.get (key "focus" owner) then
          let size ← IO.ofExcept (payloadSize (some raw))
          if size > 0 then
            touched := touched + 1
            if !rows.contains owner then
              putNat writer (key "focus" owner) 0
              putNat writer (key "literal-focus" owner) 0
      unless touched ≤ old.manifest.candidates && old.manifest.candidates - touched + rows.size == count do
        throw (IO.userError "focus source delta did not cover its original candidates")
    else
      unless rows.size == count do throw (IO.userError "incomplete focus source directory")
      writer.root.set none
    for (owner, keys, literals) in rows.toList do
      putChunks writer "focus" owner (← IO.ofExcept (pack literals.work keys))
      let raw := (toJson literals).compress.toUTF8
      if raw.size ≤ maxLiteralBytes then putChunks writer "literal-focus" owner raw
      else putNat writer (key "literal-focus" owner) 0
    let binding : Manifest := ⟨source.head, count⟩
    writer.put "manifest" (some (toJson binding).compress.toUTF8)
  PreparedRoot.publish source {index with head}

end Eggshell.FocusDirectory

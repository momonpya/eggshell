module
public import Eggshell.Retrieval.Source.CanonicalSourceBlocks
@[expose] public section

namespace Eggshell.Synapses.CanonicalSource.Rows
open Lean DB

def prefixRange (stem : String) : PageMap.KeyRange :=
  ⟨stem ++ ":", stem ++ ";"⟩

def rowStem (space : String) : String := space ++ ":source-rows"

def fileStem (space : String) (file : File) : String :=
  rowStem space ++ ":" ++ Index.contentKey file

def bucketKey (space : String) (key : Key) : String :=
  fileStem space key.file ++ ":" ++ toString (Blocks.page key.line)

def bodyTag (space name : String) : String :=
  space ++ ":source-body:" ++ Index.contentKey name

def ownerStem (space owner : String) : String :=
  space ++ ":source-owner:" ++ Index.contentKey owner

def postingKey (space owner name : String) : String :=
  ownerStem space owner ++ ":" ++ Index.contentKey name

def owners (rows : Array StoredRow) : Std.HashSet String :=
  rows.foldl (fun found row => row.origins.foldl (fun soFar origin =>
    soFar.insert origin.binding.owner) found) {}

theorem bucket_stays_in_file (space : String) (one two : Key)
    (file : one.file = two.file) (bucket : Blocks.page one.line = Blocks.page two.line) :
    bucketKey space one = bucketKey space two := by
  simp [bucketKey, file, bucket]

def readBucket (reader : Blocks.Reader) (name : String) (digest : ByteArray) :
    IO (Array StoredRow) := do
  let bytes ← Persistence.Store.readChunks reader.snapshot reader.snapshot.get
    (bodyTag reader.space name) 0
  unless (Sha256.hex bytes).toUTF8 == digest do
    throw (IO.userError "canonical source bucket digest mismatch")
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid canonical source UTF-8")
  let rows ← IO.ofExcept (Json.parse text >>= fromJson? (α := Array StoredRow))
  unless !rows.isEmpty && rows.size ≤ 128 &&
      rows.all (fun row => bucketKey reader.space row.key == name) do
    throw (IO.userError "invalid canonical source bucket")
  return rows

def headers (reader : Blocks.Reader) (stem : String) : IO (Array (String × ByteArray)) :=
  reader.snapshot.foldRange (prefixRange stem) (fun found (name, digest) =>
    pure (match digest with | none => found | some digest => found.push (name, digest))) #[]

/-- The full-reader oracle streams over bucket headers at this pinned root.
Production queries can use the same records without materializing the registry. -/
def readAll (reader : Blocks.Reader) : IO (Array StoredRow) := do
  let mut found := #[]
  for (name,digest) in ← headers reader (rowStem reader.space) do
    found := found ++ (← readBucket reader name digest)
  return found

def readFileBucket (reader : Blocks.Reader) (file : File) (bucket : Nat) :
    IO (Array StoredRow) := do
  let name := fileStem reader.space file ++ ":" ++ toString bucket
  let some digest ← reader.snapshot.get name | return #[]
  let rows ← readBucket reader name digest
  unless rows.all (fun row => row.key.file == file && Blocks.page row.key.line == bucket) do
    throw (IO.userError "canonical source file or bucket mismatch")
  return rows

def readFilesUsing (reader : Blocks.Reader) (files : Std.HashSet File)
    (read : String → ByteArray → IO (Array StoredRow)) : IO (Array StoredRow) := do
  let mut found := #[]
  for file in files do
    for (name,digest) in ← headers reader (fileStem reader.space file) do
      let rows ← read name digest
      unless rows.all (fun row => row.key.file == file) do
        throw (IO.userError "canonical source file bucket mismatch")
      found := found ++ rows
  return found

/-- Postings name original buckets. Projecting origins after lookup retains
the same owner eligibility check as a full registry scan. -/
def readOwnersUsing (reader : Blocks.Reader) (requested : Std.HashSet String)
    (read : String → ByteArray → IO (Array StoredRow)) :
    IO (Array StoredRow) := do
  let mut seen : Std.HashSet String := {}
  let mut found := #[]
  for owner in requested do
    for (posting, encoded) in ← headers reader (ownerStem reader.space owner) do
      let some name := String.fromUTF8? encoded | throw (IO.userError "invalid source row posting")
      unless name.startsWith (rowStem reader.space ++ ":") &&
          posting == postingKey reader.space owner name do
        throw (IO.userError "invalid canonical owner posting")
      if seen.contains name then continue
      let some digest ← reader.snapshot.get name | throw (IO.userError "missing canonical row bucket")
      let rows ← read name digest
      unless (owners rows).contains owner do
        throw (IO.userError "canonical owner posting has no origin")
      seen := seen.insert name
      found := found ++ rows
  return found

def readOwners (reader : Blocks.Reader) (requested : Std.HashSet String) :
    IO (Array StoredRow) :=
  readOwnersUsing reader requested (readBucket reader)

def writeBucket (writer : PageMap.Writer) (space name : String)
    (old : Option (Blocks.Reader × ByteArray)) (rows : Array StoredRow) : IO Unit := do
  let bytes := if rows.isEmpty then ByteArray.empty else (toJson rows).compress.toUTF8
  let checksum := (Sha256.hex bytes).toUTF8
  let tag := bodyTag space name
  let mut priorOwners : Std.HashSet String := {}
  let mut priorChunks := 0
  if let some (reader,digest) := old then
    let count ← IO.ofExcept (Persistence.Store.payloadSize (← reader.snapshot.get
      (Persistence.Store.key tag 0)))
    if checksum == digest && (← Persistence.Store.chunksEqual reader.snapshot reader.snapshot.get
        tag 0 bytes) then return
    priorOwners := owners (← readBucket reader name digest)
    priorChunks := (count + 4095) / 4096
  let nextOwners := owners rows
  for owner in priorOwners do
    unless nextOwners.contains owner do writer.put (postingKey space owner name) none
  for owner in nextOwners do
    unless priorOwners.contains owner do writer.put (postingKey space owner name) (some name.toUTF8)
  if rows.isEmpty then
    writer.put name none
    writer.put (Persistence.Store.key tag 0) none
  else
    Persistence.Store.putChunks writer tag 0 bytes
    writer.put name (some checksum)
  for chunk in [(bytes.size+4095)/4096:priorChunks] do
    writer.put (Persistence.Store.key (Persistence.Store.key tag 0) chunk) none

/-- Rows and owner postings are staged with the existing source block root.
Delta publication touches only the files identified by the source rebase. -/
def stage (writer : PageMap.Writer) (space : String) (rows : Array StoredRow)
    (delta : Option (Blocks.Reader × Std.HashSet File)) : IO Unit := do
  let mut buckets : Std.HashMap String (Array StoredRow) := {}
  for row in rows do
    if delta.any (fun (_,files) => !files.contains row.key.file) then continue
    let name := bucketKey space row.key
    buckets := buckets.insert name ((buckets.getD name #[]).push row)
  if let some (prior,files) := delta then
    for file in files do
      for (name,digest) in ← headers prior (fileStem space file) do
        writeBucket writer space name (some (prior,digest)) (buckets.getD name #[])
        buckets := buckets.erase name
  for (name,body) in buckets do
    writeBucket writer space name none body

end Eggshell.Synapses.CanonicalSource.Rows

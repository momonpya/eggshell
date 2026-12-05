module
public import Eggshell.CanonicalSourceRows
public import Eggshell.SourceNameIndex
public import Eggshell.PreparedRoot
@[expose] public section

namespace Eggshell.Synapses.CanonicalSource.Cache
open Lean DB

def implementation : String := Blake3.hex (Blake3.digest "eggshell.canonical-source".toUTF8 [
  (include_str "CanonicalSource.lean").toUTF8,(include_str "CanonicalSourceCache.lean").toUTF8,
  (include_str "CanonicalSourceBlocks.lean").toUTF8,(include_str "CanonicalSourceRows.lean").toUTF8,
  (include_str "CanonicalSourceRecords.lean").toUTF8,
  (include_str "AlternativeEntries.lean").toUTF8,
  (include_str "SynapseSource.lean").toUTF8,(include_str "SynapseProvenance.lean").toUTF8,
  (include_str "SynapseBuild.lean").toUTF8,(include_str "SourceNameIndex.lean").toUTF8,
  (include_str "../tools/QueryLiterals.lean").toUTF8,(include_str "../tools/IdentifierParts.lean").toUTF8])

structure Manifest where
  source : PageMap.Head
  implementation : String
  payload : String
  rows : Nat
  statistics : Statistics
  blocks : Blocks.Root
  deriving BEq, ToJson, FromJson

def directory (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO System.FilePath := do
  return (← Sidecar.locate source storage).directory / "canonical-source"

def decode [FromJson α] [ToJson α] (bytes : ByteArray) : IO α := do
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid canonical source UTF-8")
  let value ← IO.ofExcept (Json.parse text >>= fromJson? (α := α))
  unless (toJson value).compress.toUTF8 == bytes do throw (IO.userError "noncanonical source cache record")
  return value

def manifest? (path : System.FilePath) : IO (Option Manifest) := do
  let file := path / "manifest.json"
  if !(← file.pathExists) then return none
  some <$> (FileSystem.boundedPublishedBytes file 131072 >>= decode)

structure Ready where
  metadata : Manifest
  registry : Registry
  blocks : Blocks.Reader

structure Pinned where
  metadata : Manifest
  blocks : Blocks.Reader
  buckets : IO.Ref (Nat × Std.HashMap String (Array StoredRow))

def rootDigest (root : Blocks.Root) : String :=
  Sha256.hex (toJson root).compress.toUTF8

/-- Ready data is DB-owned and tied to its original source publication and
implementation. Reading never creates a directory or warms a cold DB. -/
def pinAt? (source : PageMap.Snapshot) (path : System.FilePath) (metadata : Manifest) :
    IO (Option Pinned) := do
  unless metadata.implementation == implementation && metadata.payload == rootDigest metadata.blocks &&
      metadata.rows ≤ metadata.statistics.originalRows &&
      metadata.statistics.unsupportedOwners ≤ metadata.statistics.nativeOwners &&
      (← SourceDelta.sameSources source metadata.source) do return none
  let some blocks ← Blocks.open? (path / "blocks") source.head.identity metadata.blocks | return none
  return some ⟨metadata,blocks,← IO.mkRef (0,{})⟩

def Pinned.materialize (pin : Pinned) : IO Ready := do
  let rows ← Rows.readAll pin.blocks
  unless rows.size == pin.metadata.rows do throw (IO.userError "canonical row directory count mismatch")
  return ⟨pin.metadata, ← IO.ofExcept (load pin.metadata.source.identity rows), pin.blocks⟩

def Pinned.loadBucket (pin : Pinned) (name : String) (digest : ByteArray) :
    IO (Array StoredRow) := do
  if let some saved := (← pin.buckets.get).2[name]? then return saved
  let rows ← Rows.readBucket pin.blocks name digest
  -- Small request-local memo. The pinned root is the authority for both
  -- hits and misses, so sharing this memo cannot change query results.
  let bytes : Nat := rows.foldl (fun size row => size + row.code.utf8ByteSize +
    row.origins.foldl (fun (n : Nat) o => n + o.binding.owner.utf8ByteSize +
      o.binding.database.utf8ByteSize + o.binding.work.utf8ByteSize + 128) 0) 0
  let capacity := 4*1024*1024
  if bytes ≤ capacity then
    pin.buckets.modify fun (size,prior) =>
      if prior.contains name then (size,prior)
      else if size+bytes ≤ capacity then (size+bytes,prior.insert name rows)
      else (bytes, ({} : Std.HashMap String (Array StoredRow)).insert name rows)
  return rows

def Pinned.bucket (pin : Pinned) (file : File) (number : Nat) : IO (Array StoredRow) := do
  let name := Rows.fileStem pin.blocks.space file ++ ":" ++ toString number
  if let some saved := (← pin.buckets.get).2[name]? then
    unless saved.all (fun row => row.key.file == file) do
      throw (IO.userError "canonical file bucket mismatch")
    return saved
  let some digest ← pin.blocks.snapshot.get name | return #[]
  let rows ← pin.loadBucket name digest
  unless rows.all (fun row => row.key.file == file) do
    throw (IO.userError "canonical file bucket mismatch")
  return rows

def Pinned.registryForOwners (pin : Pinned) (owners : Std.HashSet String) : IO Registry := do
  IO.ofExcept (load pin.metadata.source.identity (← Rows.readOwnersUsing pin.blocks owners pin.loadBucket))

def Pinned.registryFor (pin : Pinned) (ranges : Array Range) : IO Registry := do
  let mut needed : Std.HashMap (File × Nat) (Array (Nat × Nat)) := {}
  for range in ranges do
    let some file := range.file? | continue
    unless range.valid && range.last+1-range.first ≤ pin.metadata.rows do continue
    for number in [Blocks.page range.first:Blocks.page range.last+1] do
      needed := needed.insert (file,number)
        ((needed.getD (file,number) #[]).push (range.first,range.last))
  let mut rows := #[]
  for ((file,number),spans) in needed do
    rows := rows ++ (← pin.bucket file number).filter (fun row =>
      spans.any (fun (first,last) => first ≤ row.key.line && row.key.line ≤ last))
  IO.ofExcept (load pin.metadata.source.identity rows)

def Pinned.atom? (pin : Pinned) (key : Key) : IO (Option Atom) := do
  let rows ← pin.bucket key.file (Blocks.page key.line)
  let some row := rows.find? (·.key == key) | return none
  let registry ← IO.ofExcept (load pin.metadata.source.identity #[row])
  return registry.atoms[key]?

structure ReadRange (range : Range) where
  rows : Array StoredRow
  complete : rows.map (·.key.line) = (Array.range (range.last+1-range.first)).map (range.first+·)

def Pinned.resolve? (pin : Pinned) (range : Range) : IO (Option (ReadRange range)) := do
  let registry ← pin.registryFor #[range]
  return (registry.resolve? range).map (fun result => ⟨result.rows,result.complete⟩)

def Pinned.alternativeOffers (pin : Pinned) (shown : Array StoredRow) :
    IO (Array AlternativeEntries.Offer) := do
  let groups ← pin.blocks.visibleAlternativeGroups shown
  let registry ← pin.registryFor (groups.map fun (file,group) =>
    ⟨.file file,group.first,group.last⟩)
  let visible := AlternativeEntries.shown shown
  return groups.filterMap fun (file,group) => AlternativeEntries.offer? registry visible file group

def atSource? (source : PageMap.Snapshot) (path : System.FilePath) (metadata : Manifest) :
    IO (Option Ready) := do
  (← pinAt? source path metadata).mapM Pinned.materialize

def pin? (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO (Option Pinned) := do
  let path ← directory source storage
  let some metadata ← manifest? path | return none
  pinAt? source path metadata

def open? (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO (Option Ready) := do
  (← pin? source storage).mapM Pinned.materialize

/-- Scheduling reads bounded metadata only. Consumption still authenticates
the payload and each original binding through open?. -/
def ready (source : PageMap.Snapshot) : IO Bool := do
  for storage in [.database,.user] do
    try
      if (← pin? source storage).isSome then return true
    catch _ => pure ()
  return false

def openShared? (source : PageMap.Snapshot) : IO (Option Ready) := do
  if let some ready ← open? source .database then return some ready
  open? source .user

def pinShared? (source : PageMap.Snapshot) : IO (Option Pinned) := do
  if let some pin ← pin? source .database then return some pin
  pin? source .user

structure Result where
  mode : String
  metadata : Manifest
  elapsedMs : Nat
  changedOwners : Nat := 0
  hydrated : Nat := 0
  changedFiles : Nat := 0
  priorRows : Nat := 0
  deriving ToJson

structure FileUpdate where
  registry : Registry
  files : Std.HashSet File
  previousRows : Nat

/-- Find the old file domain through the changed owners' postings and the
new domain through checked additions. A file may still have observations
from untouched owners, so load all of its original buckets before retiring
any origin. -/
def Pinned.prepareFiles (pin : Pinned) (plan : RebasePlan) : IO (Option FileUpdate) := do
  let input ← try
    let old ← Rows.readOwnersUsing pin.blocks plan.retire pin.loadBucket
    let files := old.foldl (fun found row => found.insert row.key.file)
      (plan.additions.atoms.fold (fun found key _ => found.insert key.file) {})
    let rows ← Rows.readFilesUsing pin.blocks files pin.loadBucket
    let registry ← IO.ofExcept (load pin.metadata.source.identity rows)
    pure (some (files,registry))
  catch _ => pure none
  let some (files,previous) := input | return none
  unless previous.atoms.size ≤ pin.metadata.rows do
    throw (IO.userError "canonical source row count underflow")
  let registry ← IO.ofExcept (plan.applyTo previous)
  return some ⟨registry,files,previous.atoms.size⟩

def checkedManifest? (source : PageMap.Snapshot) (path : System.FilePath) :
    IO (Option Manifest) := do
  let previous ← try manifest? path catch _ => pure none
  if let some previous := previous then
    unless previous.source.identity == source.head.identity &&
        previous.source.authority == source.head.authority do
      throw (IO.userError "foreign canonical source publication")
    if previous.source.revision > source.head.revision then
      throw (IO.userError "older source cannot replace a later canonical publication")
  return previous

def saveManifest (source : PageMap.Snapshot) (path : System.FilePath)
    (rows : Nat) (statistics : Statistics) (blocks : Blocks.Root) : IO Manifest := do
  let metadata : Manifest := ⟨source.head,implementation,rootDigest blocks,rows,statistics,blocks⟩
  FileSystem.atomicExistingBytes (path / "manifest.json") (toJson metadata).compress.toUTF8
  return metadata

def publishUpdate? (source : PageMap.Snapshot) (storage : Sidecar.Storage)
    (prior : Pinned) (plan : RebasePlan) (update : FileUpdate) : IO (Option Manifest) := do
  let rows := update.registry.store
  let total := prior.metadata.rows-update.previousRows+rows.size
  unless total ≤ plan.statistics.originalRows do
    throw (IO.userError "canonical source row count exceeds original observations")
  Sidecar.withIndexClaim (Sidecar.Owner.ofSnapshot source) (fun sidecar => do
    PreparedRoot.requireSource source
    let path ← Sidecar.childDirectory sidecar.directory "canonical-source"
    let previous ← checkedManifest? source path
    unless previous == some prior.metadata do return none
    let some blocks ← Blocks.publishDelta? (path / "blocks") prior.metadata.blocks rows update.files
      (fun writer => do
        Rows.stage writer prior.blocks.space rows (some (prior.blocks,update.files))
        Names.stage writer prior.blocks.space source update.registry (some prior.metadata.source))
      | return none
    return some (← saveManifest source path total plan.statistics blocks)) storage

def publishFull (source : PageMap.Snapshot) (storage : Sidecar.Storage)
    (registry : Registry) (statistics : Statistics) : IO Manifest := do
  let rows := registry.store
  Sidecar.withIndexClaim (Sidecar.Owner.ofSnapshot source) (fun sidecar => do
    PreparedRoot.requireSource source
    let path ← Sidecar.childDirectory sidecar.directory "canonical-source"
    if let some current ← checkedManifest? source path then
      if (← pinAt? source path current).isSome then return current
    let blocks ← Blocks.publish (path / "blocks") source.head.identity rows none fun writer space _ => do
      Rows.stage writer space rows none
      Names.stage writer space source registry none
    saveManifest source path rows.size statistics blocks) storage

/-- Only explicit/background maintenance builds payloads. Publishing a later
manifest is atomic; an old source cannot replace newer ready data. -/
def refresh (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO Result := do
  let started ← IO.monoMsNow
  if let some pin ← try pin? source storage catch _ => pure none then
    return {mode := "warm",metadata := pin.metadata,elapsedMs := (← IO.monoMsNow)-started}
  let path ← directory source storage
  let prior ← match ← checkedManifest? source path with
    | none => pure none
    | some metadata => do
      let some history ← PageMap.HistoryReader.make? source metadata.source | pure none
      try pinAt? history.snapshot path metadata catch _ => pure none
  if let some prior := prior then
    if let some plan ← planRebase source prior.metadata.source prior.metadata.statistics then
      if let some update ← prior.prepareFiles plan then
        if let some metadata ← publishUpdate? source storage prior plan update then
          let elapsedMs := (← IO.monoMsNow)-started
          return {
            mode := "publication-delta", metadata, elapsedMs
            changedOwners := plan.owners, hydrated := plan.hydrated
            changedFiles := update.files.size, priorRows := update.previousRows }
  let (registry,statistics) ← build source
  let metadata ← publishFull source storage registry statistics
  return {mode := "rebuilt",metadata, elapsedMs := (← IO.monoMsNow)-started}

end Eggshell.Synapses.CanonicalSource.Cache

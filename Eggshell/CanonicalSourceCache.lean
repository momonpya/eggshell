module
public import Eggshell.CanonicalSourceRows
public import Eggshell.SourceNameIndex
public import Eggshell.PreparedRoot
public import Eggshell.ObservedOperationCache
public import Eggshell.ObservedReadRefinement
@[expose] public section

namespace Eggshell.Synapses.CanonicalSource.Cache
open Lean DB _root_.Eggshell.Synapses.Extraction _root_.Eggshell.Research

def implementation : String := Blake3.hex (Blake3.digest "eggshell.canonical-source".toUTF8 [
  (include_str "CanonicalSource.lean").toUTF8,(include_str "CanonicalSourceCache.lean").toUTF8,
  (include_str "CanonicalSourceBlocks.lean").toUTF8,(include_str "CanonicalSourceRows.lean").toUTF8,
  (include_str "CanonicalRowWire.lean").toUTF8,
  (include_str "CanonicalSourceRecords.lean").toUTF8,
  (include_str "AlternativeEntries.lean").toUTF8,
  (include_str "SynapseSource.lean").toUTF8,(include_str "SynapseProvenance.lean").toUTF8,
  (include_str "SynapseBuild.lean").toUTF8,(include_str "SourceNameIndex.lean").toUTF8,
  (include_str "ObservedReadRefinement.lean").toUTF8,
  ObservedOperationCache.implementation.toUTF8,
  (include_str "../tools/QueryLiterals.lean").toUTF8,(include_str "../tools/IdentifierParts.lean").toUTF8])

structure OperationBasis where
  source : PageMap.Head
  index : PageMap.Head
  epoch : Nat
  retryRevision : Nat
  deriving BEq, ToJson, FromJson

def operationBasis (ready : ObservedOperationCache.Ready) : OperationBasis :=
  ⟨ready.manifest.source,ready.index.head,ready.manifest.epoch,ready.manifest.retryRevision⟩

structure Manifest where
  source : PageMap.Head
  implementation : String
  payload : String
  rows : Nat
  statistics : Statistics
  blocks : Blocks.Root
  operations : Option OperationBasis := none
  witnesses : Nat := 0
  refinementBasis : Option Provenance.State := none
  deriving BEq, ToJson, FromJson

def witnessCount (registry : Registry) : Nat :=
  registry.atoms.fold (fun n _ atom => n+atom.origins.size) 0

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
      metadata.rows ≤ max metadata.statistics.originalRows metadata.witnesses &&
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
  let desired := (← ObservedOperationCache.shared? source).map operationBasis
  let basis ← Provenance.state source
  for storage in [.database,.user] do
    try
      if let some pinned ← pin? source storage then
        if pinned.metadata.refinementBasis == some basis &&
            desired.all (fun operations => pinned.metadata.operations == some operations) then return true
    catch _ => pure ()
  return false

def openShared? (source : PageMap.Snapshot) : IO (Option Ready) := do
  if let some ready ← open? source .database then return some ready
  open? source .user

def pinShared? (source : PageMap.Snapshot) (preferred : Option OperationBasis := none) :
    IO (Option Pinned) := do
  let shared ← pin? source .database
  if shared.any (fun pin => preferred.all (fun basis => pin.metadata.operations == some basis)) then
    return shared
  let localView ← pin? source .user
  return (localView.filter fun pin => preferred.all (fun basis => pin.metadata.operations == some basis))
    <|> shared <|> localView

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
  previousWitnesses : Nat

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
  return some ⟨registry,files,previous.atoms.size,witnessCount previous⟩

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
    (rows witnesses : Nat) (statistics : Statistics) (blocks : Blocks.Root)
    (operations : Option OperationBasis) (refinementBasis : Provenance.State) : IO Manifest := do
  let metadata : Manifest := ⟨source.head,implementation,rootDigest blocks,rows,statistics,blocks,
    operations,witnesses,some refinementBasis⟩
  FileSystem.atomicExistingBytes (path / "manifest.json") (toJson metadata).compress.toUTF8
  return metadata

def publishUpdate? (source : PageMap.Snapshot) (storage : Sidecar.Storage)
    (prior : Pinned) (plan : RebasePlan) (update : FileUpdate)
    (operations : Option OperationBasis) (refinementBasis : Provenance.State) : IO (Option Manifest) := do
  let rows := update.registry.store
  let total := prior.metadata.rows-update.previousRows+rows.size
  unless update.previousWitnesses ≤ prior.metadata.witnesses do
    throw (IO.userError "canonical source witness count underflow")
  let witnesses := prior.metadata.witnesses-update.previousWitnesses+witnessCount update.registry
  unless total ≤ witnesses do throw (IO.userError "canonical source row lacks an original witness")
  let refinements ← ObservedReadRefinement.readExtents source refinementBasis rows
  Sidecar.withIndexClaim (Sidecar.Owner.ofSnapshot source) (fun sidecar => do
    PreparedRoot.requireSource source
    let path ← Sidecar.childDirectory sidecar.directory "canonical-source"
    let previous ← checkedManifest? source path
    unless previous == some prior.metadata do return none
    let some blocks ← Blocks.publishDelta? (path / "blocks") prior.metadata.blocks rows update.files
      (fun writer => do
        Rows.stage writer prior.blocks.space rows (some (prior.blocks,update.files))
        Names.stage writer prior.blocks.space source update.registry (some prior.metadata.source)
        ObservedReadRefinement.stage writer prior.blocks.space refinements (some (prior.blocks,update.files)))
      | return none
    return some (← saveManifest source path total witnesses plan.statistics blocks operations refinementBasis)) storage

def publishFull (source : PageMap.Snapshot) (storage : Sidecar.Storage)
    (registry : Registry) (statistics : Statistics) (refinementBasis : Provenance.State)
    (operations : Option OperationBasis := none)
    (expected : Option Manifest := none) : IO Manifest := do
  let rows := registry.store
  let refinements ← ObservedReadRefinement.readExtents source refinementBasis rows
  Sidecar.withIndexClaim (Sidecar.Owner.ofSnapshot source) (fun sidecar => do
    PreparedRoot.requireSource source
    let path ← Sidecar.childDirectory sidecar.directory "canonical-source"
    let current ← checkedManifest? source path
    if let some written := current then
      if written.refinementBasis == some refinementBasis &&
          operations.all (fun basis => written.operations == some basis) &&
          (← pinAt? source path written).isSome then return written
    unless current == expected do throw (IO.userError "canonical source manifest changed during preparation")
    let blocks ← Blocks.publish (path / "blocks") source.head.identity rows none fun writer space _ => do
      Rows.stage writer space rows none
      Names.stage writer space source registry none
      ObservedReadRefinement.stage writer space refinements none
    saveManifest source path rows.size (witnessCount registry) statistics blocks operations refinementBasis) storage

/-- Operation rows have already matched the captured text to a fingerprinted
dependency. Retain that same DB, Work, file and occurrence in the shared view. -/
def incorporateOperations (source : PageMap.Snapshot) (ready : Option ObservedOperationCache.Ready)
    (registry : Registry) (document : Document) : IO Registry := do
  let some ready := ready | return registry
  let rows ← ObservedLineIndex.readOwner ready.index source.head.identity document.owner
  if rows.isEmpty then return registry
  let some original := document.source | throw (IO.userError "operation row without original output")
  let limit := original.length
  rows.foldlM (fun registry row => do
    unless document.files.contains row.key.file && row.origins.all (fun witness =>
      witness.binding.owner == document.owner && witness.binding.work == document.work &&
      witness.binding.limit ≤ limit && document.occurrences.contains witness.occurrence) do
      throw (IO.userError "operation row outside its original source receipt")
    IO.ofExcept (registry.insertAtom row.key ⟨row.code,Std.HashSet.ofArray row.origins⟩)) registry

/-- An index epoch updates source-delta owners and retries pending owners.
Read the old pending list from the immutable index head consumed by this view. -/
def operationChanges (source : PageMap.Snapshot) (previous : Option OperationBasis)
    (current : Option ObservedOperationCache.Ready) :
    IO (Option (Std.HashSet Nat)) := do
  let some current := current | return some {}
  let some previous := previous | return none
  if previous == operationBasis current then return some {}
  unless previous.index.identity == current.index.head.identity &&
      previous.epoch == current.manifest.epoch &&
      previous.index.revision ≤ current.index.head.revision &&
      source.head.revision-previous.source.revision ≤ 4096 do return none
  let some changed ← Build.changes source previous.source | return none
  if previous.retryRevision == current.manifest.retryRevision then return some changed.owners
  let some history ← PageMap.HistoryReader.make? current.index previous.index | return none
  let some prior ← ObservedOperationCache.readManifest history.snapshot | return none
  unless prior.source == previous.source && prior.epoch == previous.epoch &&
      prior.retryRevision == previous.retryRevision do
    return none
  let pending ← ObservedOperationCache.pendingOwners history.snapshot
  let waiting ← ObservedOperationCache.pendingOwners current.index
  let waiting := Std.HashSet.ofArray waiting
  unless pending.size == prior.pending do return none
  return some ((pending.filter (!waiting.contains ·)).foldl (fun owners id => owners.insert id) changed.owners)

/-- Only explicit/background maintenance builds payloads. Publishing a later
manifest is atomic; an old source cannot replace newer ready data. -/
def refresh (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO Result := do
  let started ← IO.monoMsNow
  let operations ← ObservedOperationCache.shared? source
  let desired := operations.map operationBasis
  let refinementBasis ← Provenance.state source
  if let some pin ← try pin? source storage catch _ => pure none then
    if pin.metadata.refinementBasis == some refinementBasis &&
        desired.all (fun basis => pin.metadata.operations == some basis) then
      return {mode := "warm",metadata := pin.metadata,elapsedMs := (← IO.monoMsNow)-started}
  let path ← directory source storage
  let expected ← checkedManifest? source path
  let prior ← match expected with
    | none => pure none
    | some metadata => do
      let some history ← PageMap.HistoryReader.make? source metadata.source | pure none
      try pinAt? history.snapshot path metadata catch _ => pure none
  if let some prior := prior then
    let affected ← do
      let some atRoot := prior.metadata.refinementBasis | pure none
      let some timing ← Provenance.appended? source atRoot refinementBasis | pure none
      let some changed ← operationChanges source prior.metadata.operations operations | pure none
      pure (some (timing.fold (fun ids id => ids.insert id) changed))
    if let some affected := affected then
      if let some plan ← planRebase source prior.metadata.source prior.metadata.statistics affected
          (incorporateOperations source operations) then
        if let some update ← prior.prepareFiles plan then
          let basis := desired <|> prior.metadata.operations
          if let some metadata ← publishUpdate? source storage prior plan update basis refinementBasis then
            let elapsedMs := (← IO.monoMsNow)-started
            return {
              mode := "publication-delta", metadata, elapsedMs
              changedOwners := plan.owners, hydrated := plan.hydrated
              changedFiles := update.files.size, priorRows := update.previousRows }
  let (registry,statistics) ← build source (incorporateOperations source operations)
  let metadata ← publishFull source storage registry statistics refinementBasis desired expected
  return {mode := "rebuilt",metadata, elapsedMs := (← IO.monoMsNow)-started}

end Eggshell.Synapses.CanonicalSource.Cache

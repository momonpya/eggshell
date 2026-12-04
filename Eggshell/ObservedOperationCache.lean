module
public import Eggshell.PublishedPeers
public import Eggshell.ObservedCallers

@[expose] public section
namespace Eggshell.Synapses.ObservedOperationCache
open Lean System DB Persistence.Store

def implementation := Index.contentKey (InquiryCallIndex.schema, ObservedDefinitions.schema,
  ObservedLineIndex.schema, include_str "ObservedOperationCache.lean",
  include_str "SynapseProvenance.lean", include_str "PublishedPeers.lean",
  include_str "ObservedReferences.lean", include_str "ObservedCallers.lean")

structure Manifest where
  source : PageMap.Head
  pending : Nat
  epoch : Nat
  retryRevision : Nat
  deriving ToJson, FromJson

structure Ready where
  index : PageMap.Snapshot
  manifest : Manifest

structure Result where
  mode : String
  ownersExamined : Nat
  pendingOwners : Nat
  elapsedMs : Nat
  deriving ToJson

def authority (source : PageMap.Snapshot) := "observed-operations:" ++ source.head.identity

def path (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO FilePath := do
  return (← Sidecar.locate source storage).indexes / "observed-operations" / implementation

def decode [FromJson α] (b : ByteArray) : IO α := do
  let some text := String.fromUTF8? b | throw (IO.userError "invalid operation index encoding")
  IO.ofExcept (Json.parse text >>= fromJson?)

def readManifest (index : PageMap.Snapshot) : IO (Option Manifest) := do
  (← index.get "manifest").mapM decode

def pendingOwners (index : PageMap.Snapshot) : IO (Array Nat) := do
  let tag := "pending"
  if (← index.get (key tag 0)).isNone then return #[]
  decode (← readChunks index index.get tag 0)

def atSource? (index : PageMap.Snapshot) (source : PageMap.Snapshot) : IO (Option Ready) := do
  unless index.head.authority == authority source do throw (IO.userError "foreign operation index")
  let some m ← readManifest index | return none
  if ← SourceDelta.sameSources source m.source then return some ⟨index,m⟩
  let file := index.directory / "views" / Index.contentKey source.head
  if !(← file.pathExists) then return none
  let head ← decode (α := PageMap.Head) (← FileSystem.boundedPublishedBytes file 16384)
  let some reader ← PageMap.HistoryReader.make? index head | return none
  let some old ← readManifest reader.snapshot | return none
  return if old.source == source.head then some ⟨reader.snapshot,old⟩ else none

def openAt? (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO (Option Ready) := do
  let some table ← PageMap.open? (← path source storage) | return none
  atSource? table source

def shared? (source : PageMap.Snapshot) : IO (Option Ready) := do
  let shared ← openAt? source .database
  if shared.any (·.manifest.pending == 0) then return shared
  let localView ← openAt? source .user
  match shared, localView with
  | some a,some b => return some (if a.manifest.pending ≤ b.manifest.pending then a else b)
  | _,_ => return shared <|> localView

/-- The reverse directory lets a retracted or updated observation remove all of its postings. -/
structure OwnerKeys where
  owner : String
  buckets : Array String
  files : Array File
  optionBuckets : Array String
  work : String
  witnessedFiles : Array File
  occurrences : Array Occurrence
  deriving ToJson, FromJson

def getRows [FromJson α] (w : PageMap.Writer) (tag : String) (id : Nat := 0) : IO (Array α) := do
  if (← w.get (key tag id)).isNone then return #[]
  decode (← readChunks (← w.snapshot) w.get tag id)

def storeRows [ToJson α] (w : PageMap.Writer) (tag : String) (rows : Array α) (id : Nat := 0) : IO Unit := do
  if rows.isEmpty then w.put (key tag id) none
  else putChunks w tag id (toJson rows).compress.toUTF8

def membership (w : PageMap.Writer) (bucket : String) (add : Bool) : IO Unit := do
  let tag := "has:" ++ bucket
  let n ← getNat w.get tag
  if add then putNat w tag (n+1)
  else if n == 0 then throw (IO.userError "absent operation posting")
  else if n == 1 then w.put tag none
  else putNat w tag (n-1)

abbrev DefinitionBatch := IO.Ref (Std.HashMap File (Array ObservedDefinitions.Definition))

/-- Fold the same edits in the same order, but append definition chunks only
for the final rows of a batch. Rewriting the packed list for each owner
leaves the intermediate chunks in the append-only extent. -/
def editDefinitions (w : PageMap.Writer) (batch : DefinitionBatch) (file : File)
    (edit : Array ObservedDefinitions.Definition → Array ObservedDefinitions.Definition) : IO Unit := do
  let current ← match (← batch.get)[file]? with
    | some rows => pure rows
    | none => getRows w (Index.contentKey file)
  batch.modify (·.insert file (edit current))

def publishDefinitions (w : PageMap.Writer) (batch : DefinitionBatch) : IO Unit := do
  for (file,rows) in ← batch.get do
    storeRows w (Index.contentKey file) rows

def eraseOwnerInBatch (w : PageMap.Writer) (batch : DefinitionBatch) (id : Nat) : IO Unit := do
  for previous in ← getRows (α := OwnerKeys) w "owner" id do
    w.put (key (ObservedLineIndex.ownerKey previous.owner) 0) none
    w.put (key (ObservedCallers.anchorKey previous.owner) 0) none
    for bucket in previous.optionBuckets do
      w.put (bucket ++ ":" ++ previous.owner) none
      w.put (key ("options:" ++ bucket ++ ":" ++ previous.owner) 0) none
    w.put (key (PublishedPeers.directoryKey previous.owner) 0) none
    for bucket in previous.buckets do
      w.put (key (bucket ++ ":" ++ previous.owner) 0) none
      membership w bucket false
    for file in previous.files do
      editDefinitions w batch file (·.filter (·.owner != previous.owner))
    w.put (key "owner" id) none

def eraseOwner (w : PageMap.Writer) (id : Nat) : IO Unit := do
  let batch ← IO.mkRef {}
  eraseOwnerInBatch w batch id
  publishDefinitions w batch

def groups [BEq κ] [Hashable κ] (rows : Array α) (f : α → κ) : Std.HashMap κ (Array α) :=
  rows.foldl (fun m r => m.insert (f r) ((m.getD (f r) #[]).push r)) {}

def putOwner (w : PageMap.Writer) (batch : DefinitionBatch) (id : Nat) (doc : Extraction.Document)
    (runs : Array (Array ObservedFileRuns.Row)) : IO Unit := do
  let owner := doc.owner
  unless doc.native && !doc.occurrences.isEmpty && doc.occurrences.all Occurrence.valid do
    throw (IO.userError "missing original observation occurrence")
  let bound ← IO.ofExcept (runs.mapM ObservedLineIndex.compileRun)
  let info : ObservedLineIndex.Owner := ⟨doc.work,doc.occurrences,bound⟩
  putChunks w (ObservedLineIndex.ownerKey owner) 0 (toJson info).compress.toUTF8
  let postings := groups (runs.flatMap ObservedLineIndex.optionBlocks) Prod.fst
  for (bucket,blocks) in postings do
    let address := bucket ++ ":" ++ owner
    let unique := (Std.HashSet.ofArray (blocks.map Prod.snd)).toArray.qsort fun a b =>
      a.first < b.first || (a.first == b.first && a.last < b.last)
    storeRows w ("options:" ++ address) unique
    w.put address (some ByteArray.empty)
  let mut buckets := #[]
  let mut files := #[]
  for (bucket,rows) in groups (InquiryCalls.sites runs) (InquiryCallIndex.bucket ·.components) do
    storeRows w (bucket ++ ":" ++ owner) (rows.qsort InquiryCalls.before)
    membership w bucket true
    buckets := buckets.push bucket
  let branches := ObservedSiblingEffects.branches runs
  unless branches.isEmpty do storeRows w (PublishedPeers.directoryKey owner) (PublishedPeers.prepare branches)
  for (bucket,rows) in groups branches (fun b => InquiryCallIndex.branchKey b.file b.guardOperator) do
    storeRows w (bucket ++ ":" ++ owner) rows
    membership w bucket true
    buckets := buckets.push bucket
  let definitions := ObservedDefinitions.definitions runs
  for (file,rows) in groups definitions (·.file) do
    editDefinitions w batch file (fun old => (old ++ rows).qsort ObservedDefinitions.prefer)
    files := files.push file
  for (bucket,rows) in groups (ObservedReferences.prepare id runs definitions) (ObservedReferences.bucket ·.name) do
    storeRows w (bucket ++ ":" ++ owner) rows
    membership w bucket true
    buckets := buckets.push bucket
  for (bucket,rows) in groups (ObservedCallers.prepare id (doc.workText.getD "").length runs)
      (ObservedCallers.bucket ·.1) do
    storeRows w (bucket ++ ":" ++ owner) (rows.map Prod.snd)
    membership w bucket true
    buckets := buckets.push bucket
  let anchors := ObservedCallers.prepareAnchors runs
  let payload := (toJson anchors).compress.toUTF8
  unless anchors.isEmpty || payload.size > 65536 do
    putChunks w (ObservedCallers.anchorKey owner) 0 payload
  storeRows w "owner" #[OwnerKeys.mk owner buckets files (postings.toArray.map Prod.fst)
    doc.work doc.files doc.occurrences] id

def callerAnchors (table : PageMap.Snapshot) (owner : String) : IO (Array ObservedCallers.Anchor) := do
  let tag := ObservedCallers.anchorKey owner
  let some header ← table.get (key tag 0) | return #[]
  unless (← IO.ofExcept (payloadSize (some header))) ≤ 65536 do
    throw (IO.userError "caller anchor payload bound")
  let anchors ← decode (α := Array ObservedCallers.Anchor) (← readChunks table table.get tag 0)
  unless anchors.all (·.file.valid) do throw (IO.userError "invalid caller anchor image")
  return anchors

/-- One posting per original owner. Updating an owner cannot rewrite the
other owners' occurrences of the same option. Reject oversize lookups before
reading additional payloads. -/
def optionBlocks (table : PageMap.Snapshot) (file : File) (parts : List String)
    (limit deadline : Nat) (admitted : String → Bool := fun _ => true) :
    IO (Array ObservedLineIndex.OptionBlock) := do
  let bucket := ObservedLineIndex.optionKey file parts
  let lower := bucket ++ ":"
  let step := fun (rows : Array ObservedLineIndex.OptionBlock) (entry : PageMap.Row) => do
    if entry.2.isNone then return rows
    if (← IO.monoMsNow) ≥ deadline then throw (IO.userError "option posting deadline")
    let owner := (entry.1.drop lower.length).toString
    unless admitted owner do return rows
    if rows.size ≥ limit then throw (IO.userError "option posting bound")
    let tag := "options:" ++ entry.1
    let size ← IO.ofExcept (payloadSize (← table.get (key tag 0)))
    if size > 65536 then throw (IO.userError "option posting payload bound")
    let hits ← decode (α := Array ObservedLineIndex.OptionBlock) (← readChunks table table.get tag 0)
    unless rows.size+hits.size ≤ limit && hits.all (·.owner == owner) do
      throw (IO.userError "option posting coverage or ownership")
    return rows ++ hits
  table.foldRange ⟨lower,bucket ++ ";"⟩ step #[]

def sameWitness (old : OwnerKeys) (doc : Extraction.Document) : Bool :=
  old.owner == doc.owner && old.work == doc.work &&
    old.witnessedFiles == doc.files && old.occurrences == doc.occurrences

def refresh (source : PageMap.Snapshot) (storage : Sidecar.Storage) (workspace : FilePath)
    (retryPending : Bool := true) : IO Result := do
  let started ← IO.monoMsNow
  if let some ready ← shared? source then
    if ready.manifest.pending == 0 || !retryPending then
      return ⟨"warm",0,ready.manifest.pending,(← IO.monoMsNow)-started⟩
  let parent ← Sidecar.childDirectory (← Sidecar.prepare (Sidecar.Owner.ofSnapshot source) storage).indexes "observed-operations"
  let directory := parent / implementation
  let index ← match ← PageMap.open? directory with
    | some t => pure t
    | none => try PageMap.create directory (authority source) catch error =>
        let some t ← PageMap.open? directory | throw error
        pure t
  unless index.head.authority == authority source do throw (IO.userError "foreign operation index")
  let old ← readManifest index
  if let some m := old then
    if m.source.revision > source.head.revision then
      let some view ← atSource? index source | throw (IO.userError "older operation view has no pinned index")
      return ⟨"historical",0,view.manifest.pending,(← IO.monoMsNow)-started⟩
  let delta ← old.bindM fun m => do
    if source.head.revision - m.source.revision > 4096 then return none
    -- A new or retracted file-dependency receipt also changes its original owner.
    let changes ← Build.changes source m.source
    return (changes.filter (·.owners.size ≤ 4096)).map (·.owners.toArray)
  let ids ← match delta with
    | none => do pure ((← Build.entries source).map (·.id))
    | some changed => pure changed
  let result ← PageMap.withWriter index fun w => do
    if let some m := old then
      if m.source != source.head then
        let views ← Sidecar.childDirectory directory "views"
        FileSystem.atomicExistingBytes (views / Index.contentKey m.source) (toJson index.head).compress.toUTF8
    if delta.isNone then w.root.set none
    let pending ← getRows (α := Nat) w "pending"
    let previouslyPending := Std.HashSet.ofArray pending
    let scheduled := Std.HashSet.ofArray (if retryPending then ids ++ pending else ids)
    let requested := scheduled.toArray.qsortOrd
    let mut missing := pending.filter (!scheduled.contains ·)
    for batch in [:((requested.size+15)/16)] do
      let definitions ← IO.mkRef {}
      let reader ← NodeReader.new source
      let mut docs := #[]
      for id in requested.extract (16*batch) (16*batch+16) do
        if (← source.get (key "candidate" id)).isSome then
          docs := docs.push (id, ← Build.document reader id)
        else eraseOwnerInBatch w definitions id
      let (rows,skipped) ← ObservedFileRuns.collect source.head.identity (docs.map Prod.snd) none workspace
      let byOwner := groups rows fun r => (r[0]?.map (·.owner)).getD ""
      for (id,doc) in docs do
        if skipped.contains doc.owner then
          let previous ← getRows (α := OwnerKeys) w "owner" id
          if previous.any (sameWitness · doc) then
            if previouslyPending.contains id then missing := missing.push id
            continue
          missing := missing.push id
        eraseOwnerInBatch w definitions id
        if let some own := byOwner[doc.owner]? then putOwner w definitions id doc own
      publishDefinitions w definitions
    storeRows w "pending" missing
    let epoch := if delta.isSome then (old.map (·.epoch)).getD 0 else index.head.revision+1
    let missingSet := Std.HashSet.ofArray missing
    let retryRevision := if retryPending && pending.any (!missingSet.contains ·) then
      index.head.revision+1 else (old.map (·.retryRevision)).getD 0
    let manifest : Manifest := ⟨source.head,missing.size,epoch,retryRevision⟩
    w.put "manifest" (some (toJson manifest).compress.toUTF8)
    return (requested.size,missing.size)
  let mode := if delta.isNone then "built" else if old.any (·.source == source.head) then "retry" else "publication-delta"
  return ⟨mode,result.1.1,result.1.2,(← IO.monoMsNow)-started⟩

end Eggshell.Synapses.ObservedOperationCache

module
public import Eggshell.PublishedPeers

@[expose] public section
namespace Eggshell.Synapses.ObservedOperationCache
open Lean System DB Persistence.Store

def implementation := Index.contentKey (InquiryCallIndex.schema, ObservedDefinitions.schema,
  include_str "ObservedOperationCache.lean", include_str "SynapseProvenance.lean", include_str "PublishedPeers.lean")

structure Manifest where
  source : PageMap.Head
  pending : Nat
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

def atSource? (index : PageMap.Snapshot) (source : PageMap.Snapshot) : IO (Option Ready) := do
  unless index.head.authority == authority source do throw (IO.userError "foreign operation index")
  let some m ← readManifest index | return none
  if ← Index.sameSources source m.source then return some ⟨index,m⟩
  let file := index.directory / "views" / Index.contentKey source.head
  if !(← file.pathExists) then return none
  let head ← decode (α := PageMap.Head) (← FileSystem.boundedBytes file 16384)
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

def eraseOwner (w : PageMap.Writer) (id : Nat) : IO Unit := do
  for previous in ← getRows (α := OwnerKeys) w "owner" id do
    w.put (key (PublishedPeers.directoryKey previous.owner) 0) none
    for bucket in previous.buckets do
      w.put (key (bucket ++ ":" ++ previous.owner) 0) none
      membership w bucket false
    for file in previous.files do
      let tag := Index.contentKey file
      let defs ← getRows (α := ObservedDefinitions.Definition) w tag
      storeRows w tag (defs.filter (·.owner != previous.owner))
    w.put (key "owner" id) none

def groups [BEq κ] [Hashable κ] (rows : Array α) (f : α → κ) : Std.HashMap κ (Array α) :=
  rows.foldl (fun m r => m.insert (f r) ((m.getD (f r) #[]).push r)) {}

def putOwner (w : PageMap.Writer) (id : Nat) (owner : String) (runs : Array (Array ObservedFileRuns.Row)) : IO Unit := do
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
  for (file,rows) in groups (ObservedDefinitions.definitions runs) (·.file) do
    let tag := Index.contentKey file
    let old ← getRows w tag
    storeRows w tag ((old ++ rows).qsort ObservedDefinitions.prefer)
    files := files.push file
  unless buckets.isEmpty && files.isEmpty do
    storeRows w "owner" #[OwnerKeys.mk owner buckets files] id

def refresh (source : PageMap.Snapshot) (storage : Sidecar.Storage) (workspace : FilePath) : IO Result := do
  let started ← IO.monoMsNow
  if let some ready ← shared? source then
    if ready.manifest.pending == 0 then return ⟨"warm",0,0,(← IO.monoMsNow)-started⟩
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
    let requested := (Std.HashSet.ofArray (ids ++ pending)).toArray.qsortOrd
    let mut missing := #[]
    for batch in [:((requested.size+15)/16)] do
      let reader ← NodeReader.new source
      let mut docs := #[]
      for id in requested.extract (16*batch) (16*batch+16) do
        eraseOwner w id
        if (← source.get (key "candidate" id)).isSome then
          docs := docs.push (id, ← Build.document reader id)
      let (rows,skipped) ← ObservedFileRuns.collect (docs.map Prod.snd) none workspace
      let byOwner := groups rows fun r => (r[0]?.map (·.owner)).getD ""
      for (id,doc) in docs do
        if skipped.contains doc.owner then missing := missing.push id
        else if let some own := byOwner[doc.owner]? then putOwner w id doc.owner own
    storeRows w "pending" missing
    let manifest : Manifest := ⟨source.head,missing.size⟩
    w.put "manifest" (some (toJson manifest).compress.toUTF8)
    return (requested.size,missing.size)
  let mode := if delta.isNone then "built" else if old.any (·.source == source.head) then "retry" else "publication-delta"
  return ⟨mode,result.1.1,result.1.2,(← IO.monoMsNow)-started⟩

end Eggshell.Synapses.ObservedOperationCache

module
public import Eggshell.Retrieval.Source.CanonicalSourceCache
public import Eggshell.Retrieval.Vector.SourceCatalogue
public import Eggshell.DB.SourceDelta
public import Eggshell.Retrieval.Vector.WindowOwners
public import Eggshell.Retrieval.Source.ObservedOperationCache
public import Eggshell.Retrieval.Vector.PartitionBuild

public import Eggshell.Codex.PluginModel
public import Eggshell.Retrieval.SearchProvider
public import Eggshell.Retrieval.Synapses.SynapseJournal
public import Eggshell.Retrieval.PreparedEvidence
public import Eggshell.Retrieval.InquiryIndex
public import Eggshell.Retrieval.Source.FocusDirectory
public import Eggshell.Retrieval.FocusWindows
public import Eggshell.Retrieval.RetrievalIndex

@[expose] public section

namespace Eggshell.Warm
open Lean

def planningContract := Sha256.hex ((include_str "Warm.lean").toUTF8 ++
  (include_str "SourceDelta.lean").toUTF8 ++ PartitionBuild.implementation.toUTF8 ++
  VectorPartition.implementation.toUTF8 ++ ProjectionCursor.implementation.toUTF8 ++
  FocusDirectory.implementation.toUTF8)

structure Checkpoint where
  source : DB.PageMap.Head
  change : Nat
  roots : Nat
  candidates : Nat
  model : String
  encoderContract : String
  focusContract : String
  projectionContract : String
  planningContract : String
  projection : Option DB.PageMap.Head
  deriving BEq, ToJson, FromJson

def model (command : List String) : IO String := do
  let _ :: "search-provider" :: args := command | throw (IO.userError "unsupported warm provider")
  let parsed ← IO.ofExcept (SearchProvider.parse {cache := .mk ".", models := .mk "."} args)
  return parsed.model

def checkpoint (target : Plugin.IndexTarget) (snapshot : DB.PageMap.Snapshot) : IO Checkpoint := do
  let model ← model target.command
  let sidecar ← DB.Sidecar.locate snapshot target.storage
  let projection ← try VectorMatrix.open? sidecar.semantic model SearchProvider.encoderContract catch _ => pure none
  return {
    source := snapshot.head
    change := ← Persistence.Store.getNat snapshot.get "sourceChange"
    roots := ← Persistence.Store.getNat snapshot.get "roots"
    candidates := ← Persistence.Store.getNat snapshot.get "candidates"
    model := model
    encoderContract := SearchProvider.encoderContract
    focusContract := Plugin.focusWindowContract
    projectionContract := VectorMatrix.implementation
    planningContract := planningContract
    projection := projection.map (·.snapshot.head) }

def Checkpoint.sameContract (previous current : Checkpoint) : Bool :=
  previous.source.identity == current.source.identity && previous.source.authority == current.source.authority &&
    previous.model == current.model && previous.encoderContract == current.encoderContract &&
    previous.focusContract == current.focusContract && previous.projectionContract == current.projectionContract &&
    previous.planningContract == current.planningContract

/-- Root ordinals grow on insertion; the live candidate count also detects
deletion. Derived query/matcher memo writes do not change these source counters. -/
def Checkpoint.sameSources (previous current : Checkpoint) : Bool :=
  previous.sameContract current && previous.change == current.change &&
    previous.roots == current.roots && previous.candidates == current.candidates

def Checkpoint.retainsProjection (previous current : Checkpoint) : Bool :=
  match previous.projection, current.projection with
  | some before, some after =>
    before.identity == after.identity && before.authority == after.authority &&
      before.revision ≤ after.revision && before.bytes ≤ after.bytes
  | none, _ => previous.candidates == 0
  | _, _ => false

def checkpointPath (target : Plugin.IndexTarget) (snapshot : DB.PageMap.Snapshot) : IO System.FilePath := do
  let key := Sha256.hex (toJson [← model target.command, SearchProvider.encoderContract,
    Plugin.focusWindowContract, VectorMatrix.implementation, planningContract]).compress.toUTF8
  return (← DB.Sidecar.locate snapshot target.storage).indexes / "warm" / key

def readCheckpoint (path : System.FilePath) : IO Checkpoint := do
  let bytes ← FileSystem.boundedPublishedBytes path 65536
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid warm checkpoint encoding")
  IO.ofExcept (Json.parse text >>= fromJson?)

def lexicalOnly (command : List String) : Bool :=
  match command with
  | _ :: "search-provider" :: args =>
    match SearchProvider.parse {cache := .mk ".", models := .mk "."} args with
    | .ok options => options.mode == "lexical"
    | .error _ => false
  | _ => false

/-- A rebuildable scheduling hint only. Actual numerical reads validate their
inputs and record private repair events; search deadlines leave it intact. -/
def required (target : Plugin.IndexTarget) (snapshot : DB.PageMap.Snapshot) : IO Bool := do
  if (← InquiryIndex.openAt? snapshot target.storage).isNone then return true
  if (← Plugin.indexWorkspace? target).isSome && (← Synapses.ObservedOperationCache.shared? snapshot).isNone then return true
  unless ← Synapses.CanonicalSource.Cache.ready snapshot do return true
  unless (← WindowOwners.openShared? snapshot).isSome do return true
  unless ← RetrievalResearch.Index.ready snapshot target.storage do return true
  if lexicalOnly target.command then return false
  let _ :: "search-provider" :: _ := target.command | return false
  try
    let some focus ← FocusDirectory.openAt? snapshot target.storage | return true
    unless focus.changed.isEmpty do return true
    let previous ← readCheckpoint (← checkpointPath target snapshot)
    let current ← checkpoint target snapshot
    unless previous.sameSources current && previous.retainsProjection current do return true
    unless ← SourceDelta.sameSources snapshot previous.source do return true
    if ← PreparationDebt.pending target.owner current.model SearchProvider.encoderContract then return true
    -- An empty publication has no numerical rows to prepare. Its completed
    -- checkpoint must not enqueue the same impossible matrix forever.
    if previous.candidates == 0 then return false
    let sidecar ← DB.Sidecar.locate snapshot target.storage
    let some matrix ← VectorMatrix.open? sidecar.semantic current.model SearchProvider.encoderContract | return true
    return (← PartitionBuild.open? sidecar.semantic current.model SearchProvider.encoderContract snapshot matrix).isNone
  catch _ => pure true

def mark (target : Plugin.IndexTarget) (snapshot : DB.PageMap.Snapshot) : IO Unit := do
  let sidecar ← DB.Sidecar.prepare target.owner target.storage
  let _ ← DB.Sidecar.childDirectory sidecar.indexes "warm"
  let path ← checkpointPath target snapshot
  let value ← checkpoint target snapshot
  unless value.candidates == 0 || value.projection.isSome do
    throw (IO.userError "cannot mark unprepared projections")
  let previous ← try some <$> readCheckpoint path catch _ => pure none
  if previous.any (fun old => (old.source == value.source && old.sameSources value && old.retainsProjection value) ||
      (old.sameContract value && old.source.revision > value.source.revision)) then return
  FileSystem.atomicExistingBytes path (toJson value).compress.toUTF8

structure Window where
  document : Persistence.Store.SearchDocument
  index : Nat
  key : String
  start : Nat

inductive InputState where
  | missing
  | invalid
  | valid (coverage : SearchProvider.EncodingCoverage)

structure WindowCoverage where
  windows : Nat := 0
  valid : Nat := 0
  missing : Nat := 0
  invalid : Nat := 0
  input : SearchProvider.InputTotals := {}
  deriving ToJson

def WindowCoverage.observe (counts : WindowCoverage) (state : InputState) : WindowCoverage :=
  let counts := {counts with windows := counts.windows + 1}
  match state with
  | .missing => {counts with missing := counts.missing + 1}
  | .invalid => {counts with invalid := counts.invalid + 1}
  | .valid coverage => {counts with valid := counts.valid + 1, input := counts.input.add coverage}

structure Coverage where
  database : DB.Sidecar.Owner
  revision : Nat
  model : String
  windows : Nat
  valid : Nat
  missing : Nat
  invalid : Nat
  encoderContract : String
  input : SearchProvider.InputTotals
  focusContract : String
  discovery : WindowCoverage
  focus : WindowCoverage
  deriving ToJson

structure Inspection where
  coverage : Coverage
  needed : List Window

/-- Read the configured numerical cache format without starting the provider.
The DB owner overrides a command's process scratch path, as at indexed search. -/
def options (snapshot : DB.PageMap.Snapshot) (command : List String)
    (storage : DB.Sidecar.Storage := .database) : IO SearchProvider.Options := do
  let _ :: "search-provider" :: arguments := command |
    throw (IO.userError "cache inspection requires the Eggshell numerical provider")
  DB.Sidecar.observe snapshot
  let sidecar ← DB.Sidecar.locate snapshot storage
  let other ← DB.Sidecar.locate snapshot (if storage == .database then .user else .database)
  let parsed ← IO.ofExcept (SearchProvider.parse {
    cache := sidecar.semantic, models := (MiniLM.layout (← Paths.installRoot)).models } arguments)
  if parsed.mode == "lexical" then
    throw (IO.userError "lexical-only providers do not maintain numerical window caches")
  pure {parsed with
    cache := sidecar.semantic, fallback := some other.semantic
    owner := some (DB.Sidecar.Owner.ofSnapshot snapshot)}

def inspectInput (options : SearchProvider.Options) (key : String) : IO InputState := do
  let paths := SearchProvider.vectorPaths options (SearchProvider.windowCacheKey options.model key)
  if ← paths.allM (fun path => return (← FileSystem.symlinkMetadata? path).isNone) then return .missing
  try
    let cached ← SearchProvider.indexedWindow options key
    pure (.valid cached.coverage)
  catch _ => pure .invalid

def planDocuments (snapshot : DB.PageMap.Snapshot) (documents : List Persistence.Store.SearchDocument)
    (work : Persistence.Store.SearchDocument → IO Value) : IO (List Window × List Window) := do
  let mut discovery : Array Window := #[]
  let mut focus : Array Window := #[]
  for document in documents do
    let some text := Matcher.atomText? (← work document) | throw (IO.userError "warm Work is not indexed text")
    for (key, index) in document.windows.zipIdx do
      let original : Window := ⟨document, index, key, 0⟩
      discovery := discovery.push original
      let start := Plugin.evidenceWindowStart text.length index
      let focusKey ← FocusDirectory.projectKey text.length index key
        (Persistence.Store.readSearchWindow snapshot document index)
      focus := focus.push ⟨document, index, focusKey, start⟩
  pure (discovery.toList, focus.toList)

/-- Only prefixes intersecting Work need an original bounded read. -/
def planWindows (snapshot : DB.PageMap.Snapshot) : IO (List Window × List Window) := do
  let (discovery,focus) ← SourceCatalogue.fold snapshot (fun (discovery,focus) ordinal document => do
    let windows ← planDocuments snapshot [document] fun document => Persistence.Store.readNode snapshot snapshot.get document.work
    return (discovery.push (ordinal,windows.1),focus.push (ordinal,windows.2))) (#[],#[])
  -- Original numeric order still determines bounded embedding batches.
  let ordered := fun rows : Array (Nat × List Window) =>
    ((rows.toList.mergeSort fun a b => a.1 ≤ b.1).flatMap Prod.snd)
  pure (ordered discovery,ordered focus)

structure Plan where
  scope : String
  reason : String
  publications : Nat := 0
  owners : Nat := 0
  basis : Option DB.PageMap.Head := none
  changedCandidates : List Nat := []
  windows : List Window × List Window

/-- Reuse requires the same source/storage/encoding contract and retained
projection incarnation. A discontinuous journal always selects full planning. -/
def plan (snapshot : DB.PageMap.Snapshot) (target : Plugin.IndexTarget)
    (verify : Bool) (repair : Bool) : IO Plan := do
  let current ← checkpoint target snapshot
  let previous ← try some <$> readCheckpoint (← checkpointPath target snapshot)
    catch _ => pure none
  if !verify && !repair then
    if let some previous := previous then
      let focus ← FocusDirectory.latest? snapshot target.storage
      if previous.sameContract current && previous.retainsProjection current &&
          focus.any (fun table => table.manifest.source == previous.source || table.manifest.source == snapshot.head) then
        if previous.source == current.source && previous.sameSources current then
          return {scope := "publication-delta",reason := "source-unchanged",basis := some previous.source,windows := ([],[])}
        if let some history ← DB.PageMap.HistoryReader.make? snapshot previous.source then
          if let some delta ← SourceDelta.read? snapshot history.snapshot.head then
            if previous.roots == (← Persistence.Store.getNat history.snapshot.get "roots") &&
                previous.candidates == (← Persistence.Store.getNat history.snapshot.get "candidates") &&
                previous.change == (← Persistence.Store.getNat history.snapshot.get "sourceChange") then
              let changed ← SourceDelta.candidates history.snapshot snapshot delta
              let documents ← SourceDelta.documents snapshot changed.owners
              let reader ← Persistence.Store.NodeReader.new snapshot
              let windows ← planDocuments snapshot documents fun document => reader.read document.work
              return {
                scope := "publication-delta"
                reason := "verified-source-history"
                publications := delta.records
                owners := documents.length
                basis := some previous.source
                changedCandidates := changed.owners
                windows := windows }
  return {
    scope := "full-source"
    reason := if verify then "explicit-verification" else if repair then "observed-unavailable-input" else "no-usable-history"
    windows := ← planWindows snapshot }

def viewCoverage (known : Std.HashMap String InputState) (windows : List Window) : IO WindowCoverage := do
  let mut seen : Std.HashSet String := {}
  let mut result : WindowCoverage := {}
  for window in windows do
    unless seen.contains window.key do
      seen := seen.insert window.key
      let some state := known[window.key]? | throw (IO.userError "warm input coverage lost a planned key")
      result := result.observe state
  pure result

/-- All original and focus-view keys are inspected once. Query vectors and
retired keys do not enter either live-view denominator. -/
def inspectWindows (snapshot : DB.PageMap.Snapshot) (options : SearchProvider.Options)
    (discovery focus : List Window) : IO Inspection := do
  let mut known : Std.HashMap String InputState := {}
  let mut needed : Array Window := #[]
  let mut union : WindowCoverage := {}
  for window in discovery ++ focus do
    unless known.contains window.key do
      let state ← inspectInput options window.key
      known := known.insert window.key state
      union := union.observe state
      match state with
      | .valid _ => pure ()
      | _ => needed := needed.push window
  pure {
    coverage := {
      database := DB.Sidecar.Owner.ofSnapshot snapshot, revision := snapshot.head.revision
      model := options.model, windows := union.windows, valid := union.valid
      missing := union.missing, invalid := union.invalid, input := union.input
      encoderContract := SearchProvider.encoderContract, focusContract := Plugin.focusWindowContract
      discovery := ← viewCoverage known discovery, focus := ← viewCoverage known focus }
    needed := needed.toList }

def inspect (snapshot : DB.PageMap.Snapshot) (options : SearchProvider.Options) : IO Inspection := do
  let (discovery,focus) ← planWindows snapshot
  inspectWindows snapshot options discovery focus


structure Result where
  before : Coverage
  after : Coverage
  requested : Nat
  batches : Nat
  elapsedMs : Nat
  lexical : RetrievalResearch.Index.Result
  canonical : Synapses.CanonicalSource.Cache.Result
  inquiries : InquiryIndex.Refresh
  operations : Option Synapses.ObservedOperationCache.Result := none
  scope : String := "full-source"
  planReason : String := "full-source"
  changedOwners : Nat := 0
  publications : Nat := 0
  projections : Option VectorMatrix.Result := none
  windowOwners : Option WindowOwners.Result := none
  partition : Option PartitionBuild.Preparation := none
  deriving ToJson

/-- Preparation consumes exactly the captured source publication. A concurrent
source commit creates later debt; it does not invalidate completed prefix work
or let a view claim coverage beyond the bytes it actually consumed. -/
def refreshSource (snapshot : DB.PageMap.Snapshot) (storage : DB.Sidecar.Storage)
    (deadline : Nat) : IO (DB.PageMap.Snapshot × Synapses.Journal.Result) := do
  let result ← Synapses.Journal.refresh snapshot storage deadline
  return (snapshot,result)

def refreshOriginals (snapshot : DB.PageMap.Snapshot) (target : Plugin.IndexTarget)
    (workspace : Option System.FilePath := none) (retryPending : Bool := true) :
    IO (Option Synapses.ObservedOperationCache.Result × Synapses.CanonicalSource.Cache.Result) := do
  let location ← match workspace with
    | some root => pure (some root)
    | none => Plugin.indexWorkspace? target
  let operations ← location.mapM fun root =>
    Synapses.ObservedOperationCache.refresh snapshot target.storage root retryPending
  let canonical ← Synapses.CanonicalSource.Cache.refresh snapshot target.storage
  return (operations,canonical)

/-- Preparation uses verified publication deltas; an explicit verification request
inspects the complete source. Neither runs inside a cold search hook.
Hydrate missing original windows in bounded batches and require exact ACKs. A
failed batch leaves completed cache writes for a subsequent invocation. -/
def runTarget (snapshot : DB.PageMap.Snapshot) (target : Plugin.IndexTarget)
    (verify : Bool := false) (workspace : Option System.FilePath := none) : IO Result := do
  let started ← IO.monoMsNow
  let (snapshot,_) ← refreshSource snapshot target.storage ((← IO.monoMsNow)+60000)
  let (operations,canonical) ← refreshOriginals snapshot target workspace
  let inquiries ← InquiryIndex.refresh snapshot target.storage
  Synapses.PreparedEvidence.publish snapshot target.storage canonical.metadata
  let windowOwners ← WindowOwners.refresh snapshot target.storage
  let lexical ← RetrievalResearch.Index.warm snapshot target.storage
  if lexicalOnly target.command then
    let empty : Coverage := {
      database := DB.Sidecar.Owner.ofSnapshot snapshot
      revision := snapshot.head.revision, model := "lexical-only", windows := 0
      valid := 0, missing := 0, invalid := 0
      encoderContract := SearchProvider.encoderContract, input := {}
      focusContract := Plugin.focusWindowContract, discovery := {}, focus := {}}
    return {
      before := empty
      after := empty
      requested := 0
      batches := 0
      elapsedMs := (← IO.monoMsNow)-started
      lexical := lexical
      canonical := canonical
      inquiries := inquiries
      windowOwners := some windowOwners
      scope := "lexical-only", operations }
  let settings ← options snapshot target.command target.storage
  let settings := if target.storage == .database then {settings with fallback := none} else settings
  DB.Sidecar.withIndexClaim (DB.Sidecar.Owner.ofSnapshot snapshot) (fun _ => do
    let debt ← PreparationDebt.capture target.owner settings.model SearchProvider.encoderContract
    let selected ← plan snapshot target verify (!debt.isEmpty)
    let (discovery,focus) := selected.windows
    let before ← inspectWindows snapshot settings discovery focus
    let batches ← if before.needed.isEmpty then pure 0 else
      SemanticMatcher.withIndexProvider target.command fun running => do
        let mut remaining := before.needed
        let mut batches := 0
        let mut projected := []
        while !remaining.isEmpty do
          let batch := remaining.take Numerical.encodingBatchWindows
          remaining := remaining.drop Numerical.encodingBatchWindows
          let items ← batch.mapM fun window => do
            let original ← Persistence.Store.readSearchWindow snapshot window.document window.index
            let text := (original.drop window.start).copy
            unless Persistence.Store.windowKey text == window.key do
              throw (IO.userError "warm input disagrees with its pinned original suffix")
            pure ({id := window.key, text} : SemanticMatcher.Item)
          try
            let _ ← SemanticMatcher.indexWindows running items (DB.Sidecar.Owner.ofSnapshot snapshot) target.storage
            batches := batches + 1
            projected := items.map (·.id) ++ projected
          catch error =>
            if let .resourceVanished .. := error then
              if !projected.isEmpty then discard <| SearchProvider.prepareMatrix settings projected
              throw error
            IO.eprintln s!"Eggshell retained a pending warm batch: {error}"
            for item in items do
              if let .valid _ ← inspectInput settings item.id then
                projected := item.id :: projected
          if projected.length ≥ 128 || (remaining.isEmpty && !projected.isEmpty) then
            discard <| SearchProvider.prepareMatrix settings projected
            projected := []
        pure batches
    let after ← if before.needed.isEmpty then pure before else inspectWindows snapshot settings discovery focus
    unless after.needed.isEmpty do throw (IO.userError "provider acknowledged windows without valid DB cache records")
    let projections ← SearchProvider.prepareMatrix settings ((discovery ++ focus).map (·.key))
    let partition ← match ← VectorMatrix.open? settings.cache settings.model SearchProvider.encoderContract with
      | none =>
        if (← Persistence.Store.getNat snapshot.get "candidates") == 0 then pure none
        else throw (IO.userError "warm did not publish projections")
      | some matrix => do
        let prepared ← PartitionBuild.prepare settings.cache settings.model SearchProvider.encoderContract snapshot matrix
        let some _ ← PartitionBuild.open? settings.cache settings.model SearchProvider.encoderContract snapshot matrix |
          throw (IO.userError "warm did not publish its assignment model")
        pure (some prepared)
    let positions ← focus.mapM fun window => do
      let original ← Persistence.Store.readSearchWindow snapshot window.document window.index
      let suffix := (original.drop window.start).copy
      unless Persistence.Store.windowKey suffix == window.key do
        throw (IO.userError "literal index disagrees with its pinned original suffix")
      pure (⟨window.document.owner, window.document.work, window.index, window.key,
        QueryLiterals.windowSuffixes suffix⟩ : FocusDirectory.Position)
    FocusDirectory.publish snapshot target.storage selected.basis selected.changedCandidates positions
    mark target snapshot
    PreparationDebt.acknowledge target.owner settings.model SearchProvider.encoderContract debt
    return {
      before := before.coverage
      after := after.coverage
      requested := before.needed.length
      batches := batches
      elapsedMs := (← IO.monoMsNow)-started
      lexical := lexical
      canonical := canonical
      inquiries := inquiries
      scope := selected.scope
      planReason := selected.reason
      changedOwners := selected.owners, operations
      publications := selected.publications
      projections := some projections
      windowOwners := some windowOwners
      partition := partition }) target.storage

def run (snapshot : DB.PageMap.Snapshot) (command : List String) (writable : Bool := true) (verify : Bool := false) : IO Result := do
  let target ← Plugin.registerIndexTarget snapshot command writable
  let workspace ← IO.currentDir
  Plugin.rememberIndexWorkspace target workspace
  let untilMs := (← IO.monoMsNow)+60000
  -- Join the publisher's existing per-DB, per-storage preparation lane.
  -- Wait before pinning, without taking a source writer or a search slot.
  let sidecar ← DB.Sidecar.prepare target.owner target.storage
  let claim := sidecar.directory / Plugin.indexDrainName target.owner.database target.storage
  let some result ← DB.Sidecar.claim? claim (prepare target workspace untilMs) untilMs |
    throw (IO.userError DB.Sidecar.indexBusy)
  return result
where
 prepare (target : Plugin.IndexTarget) (workspace : System.FilePath) (untilMs : Nat) : IO Result := do
  repeat
    let current ← target.owner.pin
    try return ← runTarget current target verify (some workspace)
    catch error =>
      unless error.toString == DB.Sidecar.indexBusy && (← IO.monoMsNow) < untilMs do throw error
      -- A concurrent publisher can advance the source while we wait.
      -- Pin the same DB incarnation again and reuse all completed stages.
      DB.Sidecar.withIndexClaim target.owner (fun _ => pure ()) target.storage untilMs
  throw (IO.userError DB.Sidecar.indexBusy)

end Eggshell.Warm

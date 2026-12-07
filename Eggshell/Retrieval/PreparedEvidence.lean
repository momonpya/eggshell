module

public import Eggshell.Retrieval.Source.CanonicalSourceCache
public import Eggshell.Retrieval.Source.ObservedOperationCache

@[expose] public section

namespace Eggshell.Synapses.PreparedEvidence
open Lean DB Persistence.Store

inductive AppendLineage : PageMap.Head → PageMap.Head → Prop where
  | same (head : PageMap.Head) : AppendLineage head head
  | step {basis child : PageMap.Head} {publication : Publication} :
      AppendLineage basis publication.parent →
      SourceDelta.linked publication.parent child = true →
      publication.change.removed = [] →
      publication.change.unionsChanged = false →
      AppendLineage basis child

theorem AppendLineage.lineage (append : AppendLineage basis source) :
    SourceDelta.Lineage basis source := by
  induction append with
  | same => exact .same _
  | step _ linked _ _ earlier => exact .step earlier linked

structure Appended (basis source : PageMap.Head) where
  lineage : AppendLineage basis source
  /-- Roots eligible to supply live search evidence in the pinned extent. -/
  owners : Std.HashSet Nat

def walk (extent : PageMap.Snapshot) (basis : PageMap.Head) :
    Nat → (head : PageMap.Head) → IO (Option (Appended basis head))
  | 0, head => do
    if same : basis = head then
      return some ⟨same ▸ AppendLineage.same basis,{}⟩
    return none
  | fuel+1, head => do
    if same : basis = head then
      return some ⟨same ▸ AppendLineage.same basis,{}⟩
    if head.revision ≤ basis.revision then return none
    let pinned := {extent with head}
    let size ← IO.ofExcept (payloadSize (← pinned.get (key "change" head.revision)))
    if size > 16384 then return none
    let publication ← readPublication pinned head.revision
    if linked : SourceDelta.linked publication.parent head = true then
      if removed : publication.change.removed = [] then
        if unions : publication.change.unionsChanged = false then
          let some prior ← walk extent basis fuel publication.parent | return none
          let membership ← publication.change.added.mapM fun owner => do
            let live := (← extent.get (key "candidate" owner)).isSome
            pure (owner,false,live)
          let owners := (SourceDelta.candidateOwners membership).foldl
            (fun all owner => all.insert owner) prior.owners
          if owners.size > 128 then return none
          return some ⟨.step prior.lineage linked removed unions,owners⟩
    return none

def appended? (source : PageMap.Snapshot) (basis : PageMap.Head) :
    IO (Option (Appended basis source.head)) := do
  unless basis.identity == source.head.identity && basis.authority == source.head.authority &&
      basis.revision ≤ source.head.revision && source.head.revision-basis.revision ≤ 128 do return none
  walk source basis 128 source.head

structure Manifest where
  source : PageMap.Head
  canonical : CanonicalSource.Cache.Manifest
  graph : PageMap.Head
  operations : Option PageMap.Head
  deriving BEq, ToJson, FromJson

def implementation := Index.contentKey (CanonicalSource.Cache.implementation,
  ObservedOperationCache.implementation, Index.implementation, include_str "PreparedEvidence.lean")

def slot (head : PageMap.Head) : String := s!"view:{head.revision % 128}"

def authority (source : PageMap.Snapshot) : String :=
  "eggshell.evidence:" ++ source.head.identity ++ ":" ++ Index.contentKey source.head.authority

def directory (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO System.FilePath := do
  return (← Sidecar.locate source storage).indexes / "evidence" / implementation

/-- The publisher records the already checked component heads for this source
cut. A following warm may move any component's head independently. -/
def publish (source : PageMap.Snapshot) (storage : Sidecar.Storage)
    (canonical : CanonicalSource.Cache.Manifest) : IO Unit := do
  Sidecar.withIndexClaim (Sidecar.Owner.ofSnapshot source) (fun sidecar => do
    let canonicalPath ← CanonicalSource.Cache.directory source storage
    unless (← CanonicalSource.Cache.pinAt? source canonicalPath canonical).isSome do return
    let some graph ← Index.open? source storage .shared | return
    let operations ← ObservedOperationCache.openAt? source storage
    let frame : Manifest := ⟨source.head,canonical,graph.index.head,operations.map (·.index.head)⟩
    let catalogue ← Sidecar.childDirectory sidecar.indexes "evidence"
    let path := catalogue / implementation
    let table ← match ← PageMap.open? path with
      | some table => pure table
      | none => PageMap.create path (authority source)
    unless table.head.authority == authority source do throw (IO.userError "foreign evidence catalogue")
    let address := slot source.head
    let bytes ← Index.checkedBytes frame
    if let some existing ← table.get address then
      if existing == bytes then return
      let previous ← Index.decode (α := Manifest) existing
      if previous.source.revision > source.head.revision then return
    let _ ← PageMap.withWriter table fun writer => do
      writer.put address (some bytes)
      let last ← (← writer.get "latest").mapM (Index.decode (α := Manifest))
      if last.all (fun prior => prior.source.revision ≤ source.head.revision) then
        writer.put "latest" (some bytes)
    pure ()) storage

structure View (source : PageMap.Snapshot) where
  basis : PageMap.Head
  appended : Appended basis source.head
  canonical : CanonicalSource.Cache.Pinned
  graph : Index.Reader
  operations : Option ObservedOperationCache.Ready

theorem View.on_source_lineage (view : View source) :
    SourceDelta.Lineage view.basis source.head :=
  view.appended.lineage.lineage

def load (source : PageMap.Snapshot) (storage : Sidecar.Storage) (frame : Manifest) :
    IO (Option (View source)) := do
  let some appended ← appended? source frame.source | return none
  let some retained ← PageMap.HistoryReader.make? source frame.source | return none
  let basis := retained.snapshot
  let some canonical ← CanonicalSource.Cache.pinAt? basis (← CanonicalSource.Cache.directory basis storage)
    frame.canonical | return none
  let some liveGraph ← Sidecar.openIndex? (← Index.directory basis storage .shared) | return none
  let some historical ← PageMap.HistoryReader.make? liveGraph frame.graph | return none
  let some graph ← Index.at? basis historical.snapshot .shared | return none
  let operations ← frame.operations.bindM fun head => do
    let some live ← Sidecar.openIndex? (← ObservedOperationCache.path basis storage) | return none
    let some historical ← PageMap.HistoryReader.make? live head | return none
    ObservedOperationCache.atSource? historical.snapshot basis
  return some ⟨frame.source,appended,canonical,graph,operations⟩

def newest? (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO (Option Manifest) := do
  let some table ← Sidecar.openIndex? (← directory source storage) | return none
  unless table.head.authority == authority source do throw (IO.userError "foreign evidence catalogue")
  if let some raw ← table.get "latest" then
    let latest ← Index.decode (α := Manifest) raw
    if latest.source.revision ≤ source.head.revision then return some latest
  table.foldRange ⟨"view:", "view;"⟩ (fun newest row => do
    let some raw := row.2 | return newest
    let frame ← Index.decode (α := Manifest) raw
    unless row.1 == slot frame.source do throw (IO.userError "foreign evidence catalogue slot")
    if frame.source.revision ≤ source.head.revision &&
        newest.all (fun prior => prior.source.revision < frame.source.revision) then return some frame
    return newest) (none : Option Manifest)

def open? (source : PageMap.Snapshot) : IO (Option (View source)) := do
  for storage in [.database,.user] do
    if let some view ← try (← newest? source storage).bindM (load source storage) catch _ => pure none then
      return some view
  return none

end Eggshell.Synapses.PreparedEvidence

module
public import Eggshell.Retrieval.Source.ObservedFileRuns
public import Eggshell.Retrieval.Source.CanonicalSourceDelivery
public import Eggshell.Retrieval.Source.CanonicalSourceRecords
public import Eggshell.Retrieval.QueryLiterals
@[expose] public section

namespace Eggshell.Synapses.ObservedLineIndex
open Lean System DB _root_.Eggshell.Synapses.Extraction CanonicalSource

/-- A run shares a file header; each line retains its original scalar extent. -/
structure Line where
  first : Nat
  limit : Nat
  code : String
  deriving ToJson, FromJson

structure Run where
  file : File
  start : Nat
  lines : Array Line
  deriving ToJson, FromJson

structure Owner where
  work : String
  occurrences : Array Occurrence
  runs : Array Run
  deriving ToJson, FromJson

structure OptionBlock where
  owner : String
  first : Nat
  last : Nat
  deriving BEq, Hashable, ToJson, FromJson

def optionKey (file : File) (parts : List String) : String :=
  "option-block:" ++ Index.contentKey (file,parts)

/-- Index complete layout records from one original read. Store addresses
only; their bytes and witnesses remain in the owner's ordinary row posting. -/
def optionBlocks (group : Array ObservedFileRuns.Row) :
    Array (String × OptionBlock) := Id.run do
  let some origin := group[0]? | return #[]
  let rows := group.map fun row => (⟨row.key,row.code,#[]⟩ : StoredRow)
  let mut found := #[]
  for record in Records.prepare rows do
    let some i := record.indices.head? | continue
    let some j := record.payload.getLast? | continue
    let row := rows[i]
    let loc := ⟨origin.owner,row.key.line,rows[j].key.line⟩
    for name in QueryLiterals.identifiers row.code do
      for k in [1:name.length] do
        found := found.push (optionKey row.key.file (name.drop k),loc)
  return found

def compileRun (group : Array ObservedFileRuns.Row) : Except String Run := do
  let some first := group[0]? | throw "empty original observation run"
  let mut lines := #[]
  for row in group do
    let #[span] := row.sources | throw "ambiguous native line extent"
    unless span.valid && row.owner == first.owner && row.key.file == first.key.file &&
        row.key.line == first.key.line+lines.size do throw "nonconsecutive observed lines"
    lines := lines.push ⟨span.first-1,span.last,row.code⟩
  return ⟨first.key.file,first.key.line,lines⟩

def ownerKey (owner : String) := "owner:" ++ owner

def schema := Sha256.hex ((include_str "ObservedLineIndex.lean") ++
  (include_str "ObservedFileRuns.lean") ++ (include_str "ObservedSourceImage.lean") ++
  (include_str "ObservationContext.lean") ++ (include_str "../Synapses/SynapseSource.lean") ++
  (include_str "CanonicalSourceRecords.lean") ++ (include_str "../QueryLiterals.lean") ++
  (include_str "../IdentifierParts.lean")).toUTF8

def directory (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO FilePath := do
  return (← Sidecar.locate source storage).directory / "observed-line-bindings" / schema /
    (source.head.root.map (·.checksum)).getD "empty"

def authority (source : PageMap.Snapshot) := "observed-line-bindings:" ++ source.head.identity

def openAt? (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO (Option PageMap.Snapshot) := do
  let some table ← PageMap.open? (← directory source storage) | return none
  if table.head.authority == authority source && (← table.get "source") == some (toJson source.head).compress.toUTF8 then
    return some table
  return none

def prepare (source : PageMap.Snapshot) (workspace : FilePath) (storage : Sidecar.Storage) : IO Json := do
  if (← openAt? source storage).isSome then return Json.mkObj [("ready",toJson true)]
  let reader ← Persistence.Store.NodeReader.new source
  let docs ← (← Build.entries source).mapM fun entry => Build.document reader entry.id
  let (groups,skipped) ← ObservedFileRuns.runs source.head.identity docs none workspace
  let mut owners : Std.HashMap String (Array Run) := {}
  let mut rowCount := 0
  for group in groups do
    let some first := group[0]? | continue
    let run ← IO.ofExcept (compileRun group)
    owners := owners.insert first.owner ((owners.getD first.owner #[]).push run)
    rowCount := rowCount+run.lines.size
  let path ← directory source storage
  let table ← match ← PageMap.open? path with
    | some existing => pure existing
    | none =>
      try PageMap.create path (authority source) catch error =>
        let some created ← PageMap.open? path | throw error
        pure created
  unless table.head.authority == authority source do throw (IO.userError "foreign observed line table")
  let _ ← PageMap.withWriter table fun writer => do
    for doc in docs do
      let some runs := owners[doc.owner]? | continue
      unless doc.native && !doc.occurrences.isEmpty && doc.occurrences.all Occurrence.valid do
        throw (IO.userError "missing native occurrence")
      Persistence.Store.putChunks writer (ownerKey doc.owner) 0
        (toJson (Owner.mk doc.work doc.occurrences runs)).compress.toUTF8
    writer.put "source" (some (toJson source.head).compress.toUTF8)
  return Json.mkObj [("source",toJson source.head.root),("owners",toJson owners.size),
    ("rows",toJson rowCount),("skippedDependencyOwners",toJson skipped)]

def Owner.rows (info : Owner) (database owner : String) : Except String (Array StoredRow) := do
  let mut rows := #[]
  for run in info.runs do
    for (line,i) in run.lines.zipIdx do
      let origins := info.occurrences.map fun occurrence =>
        (⟨occurrence,⟨database,owner,info.work,line.first,line.limit⟩⟩ : Origin)
      rows := rows.push ⟨⟨run.file,run.start+i⟩,line.code,origins⟩
  Delivery.merge rows

def readOwner (table : PageMap.Snapshot) (database owner : String) : IO (Array StoredRow) := do
  let tag := ownerKey owner
  let some size ← table.get (Persistence.Store.key tag 0) | return #[]
  let bytes ← Persistence.Store.readChunks table (fun k =>
    if k == Persistence.Store.key tag 0 then pure (some size) else table.get k) tag 0
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid observed lines encoding")
  let info ← IO.ofExcept (Json.parse text >>= fromJson? (α := Owner))
  IO.ofExcept (info.rows database owner)

structure SavedRows where
  rows : Array StoredRow
  optionHits : Array (String × OptionBlock)

/-- A recently appended owner uses the same verified original-run codec as
background preparation. No source file or derived index is written. -/
def savedRows (database : String) (document : Document) : Except String SavedRows := do
  unless document.native && !document.occurrences.isEmpty && document.occurrences.all Occurrence.valid do
    return ⟨#[],#[]⟩
  let (groups,_) := ObservedFileRuns.portable database #[document]
  let runs ← groups.mapM compileRun
  let rows ← (Owner.mk document.work document.occurrences runs).rows database document.owner
  return ⟨rows,groups.flatMap optionBlocks⟩

end Eggshell.Synapses.ObservedLineIndex

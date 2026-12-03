module
public import Eggshell.ObservedFileRuns
public import Eggshell.CanonicalSourceDelivery
public import Eggshell.CanonicalSourceRecords
public import tools.QueryLiterals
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
    let some j := record.indices.getLast? | continue
    let row := rows[i]
    let loc := ⟨origin.owner,row.key.line,rows[j].key.line⟩
    for name in QueryLiterals.identifiers row.code do
      for k in [1:name.length] do
        found := found.push (optionKey row.key.file (name.drop k),loc)
  return found

def schema := Sha256.hex ((include_str "ObservedLineIndex.lean") ++
  (include_str "ObservedFileRuns.lean") ++ (include_str "ObservedSourceImage.lean") ++
  (include_str "ObservationContext.lean") ++ (include_str "SynapseSource.lean") ++
  (include_str "CanonicalSourceRecords.lean") ++ (include_str "../tools/QueryLiterals.lean") ++
  (include_str "../tools/IdentifierParts.lean")).toUTF8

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
  let (groups,skipped) ← ObservedFileRuns.runs docs none workspace
  let mut owners : Std.HashMap String (Array Run) := {}
  let mut options : Std.HashMap String (Std.HashSet OptionBlock) := {}
  let mut rowCount := 0
  for group in groups do
    let some first := group[0]? | continue
    let mut lines := #[]
    for row in group do
      let #[span] := row.sources | throw (IO.userError "ambiguous native line extent")
      unless span.valid && row.owner == first.owner && row.key.file == first.key.file &&
          row.key.line == first.key.line+lines.size do throw (IO.userError "nonconsecutive observed lines")
      lines := lines.push ⟨span.first-1,span.last,row.code⟩
    owners := owners.insert first.owner ((owners.getD first.owner #[]).push ⟨first.key.file,first.key.line,lines⟩)
    rowCount := rowCount+lines.size
    for (key,block) in optionBlocks group do
      options := options.insert key ((options.getD key {}).insert block)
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
      Persistence.Store.putChunks writer ("owner:" ++ doc.owner) 0
        (toJson (Owner.mk doc.work doc.occurrences runs)).compress.toUTF8
    for (key,blocks) in options do
      let order := blocks.toArray.qsort fun a b => a.first < b.first ||
        (a.first == b.first && (a.last < b.last || (a.last == b.last && a.owner < b.owner)))
      Persistence.Store.putChunks writer key 0 (toJson order).compress.toUTF8
    writer.put "source" (some (toJson source.head).compress.toUTF8)
  return Json.mkObj [("source",toJson source.head.root),("owners",toJson owners.size),
    ("rows",toJson rowCount),("optionPostings",toJson options.size),("skippedDependencyOwners",toJson skipped)]

def readOptionBlocks (table : PageMap.Snapshot) (file : File)
    (parts : List String) : IO (Array OptionBlock) := do
  let tag := optionKey file parts
  let key := Persistence.Store.key tag 0
  let some size ← table.get key | return #[]
  if (← IO.ofExcept (PageMap.payloadSize (some size))) > 65536 then return #[]
  let raw ← Persistence.Store.readChunks table (fun k =>
    if k == key then pure (some size) else table.get k) tag 0
  let some text := String.fromUTF8? raw | throw (IO.userError "invalid original option addresses")
  IO.ofExcept (Json.parse text >>= fromJson?)

def readOwner (table : PageMap.Snapshot) (database owner : String) : IO (Array StoredRow) := do
  let tag := "owner:" ++ owner
  let some size ← table.get (Persistence.Store.key tag 0) | return #[]
  let bytes ← Persistence.Store.readChunks table (fun k =>
    if k == Persistence.Store.key tag 0 then pure (some size) else table.get k) tag 0
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid observed lines encoding")
  let info ← IO.ofExcept (Json.parse text >>= fromJson? (α := Owner))
  let mut rows := #[]
  for run in info.runs do
    for (line,i) in run.lines.zipIdx do
      let origins := info.occurrences.map fun occurrence =>
        (⟨occurrence,⟨database,owner,info.work,line.first,line.limit⟩⟩ : Origin)
      rows := rows.push ⟨⟨run.file,run.start+i⟩,line.code,origins⟩
  return ← IO.ofExcept (Delivery.merge rows)

end Eggshell.Synapses.ObservedLineIndex

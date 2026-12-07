module
public import Eggshell.Retrieval.InquiryCalls
public import Eggshell.Retrieval.Source.ObservedLineIndex
public import Eggshell.Retrieval.ObservedSiblingEffects
@[expose] public section
namespace Eggshell.Synapses.InquiryCallIndex
open Lean System DB _root_.Eggshell.Synapses.Extraction InquiryCalls

def schema := Sha256.hex ((include_str "InquiryCallIndex.lean") ++ (include_str "InquiryCalls.lean") ++
  (include_str "ObservedCalls.lean") ++ (include_str "Source/ObservedFileRuns.lean") ++
  (include_str "Source/ObservedSourceImage.lean") ++ (include_str "ObservedSiblingEffects.lean") ++
  (include_str "IdentifierParts.lean")).toUTF8

def directory (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO FilePath := do
  return (← Sidecar.locate source storage).directory / "inquiry-calls" / schema /
    (source.head.root.map (·.checksum)).getD "empty"

def authority (source : PageMap.Snapshot) := "inquiry-calls:" ++ source.head.identity

def openAt? (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO (Option PageMap.Snapshot) := do
  let some table ← PageMap.open? (← directory source storage) | return none
  if table.head.authority == authority source && (← table.get "source") == some (toJson source.head).compress.toUTF8 then
    return some table
  return none

/-- A prefix-compatible pair of components has the same two three-character
    prefixes, up to order. Compare the full original components after lookup. -/
def bucket (pair : Phrase) : String :=
  let a := (pair.1.take 3).toString
  let b := (pair.2.take 3).toString
  (toJson (if a < b then (a,b) else (b,a))).compress

def branchKey (file : File) (op : String) := "branch:" ++ Index.contentKey (file,op)

def prepare (source : PageMap.Snapshot) (storage : Sidecar.Storage) (workspace : FilePath) : IO Json := do
  if (← openAt? source storage).isSome then return Json.mkObj [("ready",toJson true)]
  let reader ← Persistence.Store.NodeReader.new source
  let docs ← (← Build.entries source).mapM fun entry => Build.document reader entry.id
  let (runs,skipped) ← ObservedFileRuns.runs source.head.identity docs none workspace
  let all := sites runs
  let mut groups : Std.HashMap (String × String) (Array Site) := {}
  for site in all do
    let key := (bucket site.components,site.owner)
    groups := groups.insert key ((groups.getD key #[]).push site)
  let branches := ObservedSiblingEffects.branches runs
  let mut effects : Std.HashMap (String × String) (Array ObservedSiblingEffects.Branch) := {}
  for b in branches do
    let key := (branchKey b.file b.guardOperator,b.owner)
    effects := effects.insert key ((effects.getD key #[]).push b)
  let path ← directory source storage
  let table ← match ← PageMap.open? path with
    | some t => pure t
    | none =>
      try PageMap.create path (authority source) catch error =>
        let some t ← PageMap.open? path | throw error
        pure t
  unless table.head.authority == authority source do throw (IO.userError "foreign inquiry call index")
  let _ ← PageMap.withWriter table fun w => do
    let mut marked : Std.HashSet String := {}
    for ((key,owner),part) in groups do
      unless marked.contains key do
        w.put ("has:" ++ key) (some ByteArray.empty)
        marked := marked.insert key
      Persistence.Store.putChunks w (key ++ ":" ++ owner) 0 (toJson (part.qsort before)).compress.toUTF8
    for ((key,owner),part) in effects do
      unless marked.contains key do
        w.put ("has:" ++ key) (some ByteArray.empty)
        marked := marked.insert key
      Persistence.Store.putChunks w (key ++ ":" ++ owner) 0 (toJson part).compress.toUTF8
    w.put "source" (some (toJson source.head).compress.toUTF8)
  return Json.mkObj [("sites",toJson all.size),("groups",toJson groups.size),
    ("branches",toJson branches.size),("skippedDependencyOwners",toJson skipped)]

def posting [FromJson α] (table : PageMap.Snapshot) (tag : String) : IO (Array α) := do
  let sizeKey := Persistence.Store.key tag 0
  let some size ← table.get sizeKey | return #[]
  let bytes ← Persistence.Store.readChunks table (fun k => if k == sizeKey then pure (some size) else table.get k) tag 0
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid posting encoding")
  IO.ofExcept (Json.parse text >>= fromJson?)

def lookup (table : PageMap.Snapshot) (owners : Std.HashSet String) (query : List Phrase) : IO (Array Site) := do
  let mut hits := #[]
  for key in (query.map bucket).eraseDups do
    unless (← table.get ("has:" ++ key)).isSome do continue
    for owner in owners do
      let tag := key ++ ":" ++ owner
      let rows ← posting (α := Site) table tag
      unless rows.all (fun site => site.owner == owner && bucket site.components == key &&
        site.file.valid && site.line > 0 && site.extent.valid) do throw (IO.userError "foreign call posting")
      hits := hits ++ rows.filter fun site => query.any (matchesPhrase site.components)
  return hits.qsort before

def siblingEffects (table : PageMap.Snapshot) (database : String) (owners : Std.HashSet String)
    (rows : Array CanonicalSource.StoredRow) : IO (Array ObservedSiblingEffects.Branch) := do
  let mut seen : Std.HashSet CanonicalSource.Key := {}
  let mut guards : Std.HashSet (File × String) := {}
  let mut calls : Std.HashMap (File × String) (Std.HashSet Nat) := {}
  for row in rows do
    unless row.origins.any (fun o => o.binding.database == database && owners.contains o.binding.owner) do continue
    if seen.contains row.key then continue
    seen := seen.insert row.key
    if let some op := ObservedSiblingEffects.guardOperator? row.code.trimAscii.toString then
      guards := guards.insert (row.key.file,op)
    for name in ObservedCalls.callNames row.code do
      let tag := (row.key.file,name)
      calls := calls.insert tag ((calls.getD tag {}).insert row.key.line)
  let mut all := #[]
  for (file,op) in guards do
    let key := branchKey file op
    unless (← table.get ("has:" ++ key)).isSome do continue
    for owner in owners do
      let group ← posting (α := ObservedSiblingEffects.Branch) table (key ++ ":" ++ owner)
      unless group.all (fun b => b.owner == owner && b.file == file && b.guardOperator == op &&
        b.first > 0 && b.first ≤ b.last && b.extent.valid) do throw (IO.userError "foreign branch posting")
      all := all ++ group
  return ObservedSiblingEffects.propose all seen calls owners

end Eggshell.Synapses.InquiryCallIndex

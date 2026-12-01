module
public import Eggshell.InquiryCalls
public import Eggshell.ObservedLineIndex
@[expose] public section
namespace Eggshell.Synapses.InquiryCallIndex
open Lean System DB _root_.Eggshell.Synapses.Extraction InquiryCalls

def schema := Sha256.hex ((include_str "InquiryCallIndex.lean") ++ (include_str "InquiryCalls.lean") ++
  (include_str "ObservedCalls.lean") ++ (include_str "ObservedFileRuns.lean") ++
  (include_str "ObservedSourceImage.lean") ++ (include_str "../tools/IdentifierParts.lean")).toUTF8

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

def prepare (source : PageMap.Snapshot) (storage : Sidecar.Storage) (workspace : FilePath) : IO Json := do
  if (← openAt? source storage).isSome then return Json.mkObj [("ready",toJson true)]
  let reader ← Persistence.Store.NodeReader.new source
  let docs ← (← Build.entries source).mapM fun entry => Build.document reader entry.id
  let (runs,skipped) ← ObservedFileRuns.runs docs none workspace
  let all := sites runs
  let mut groups : Std.HashMap (String × String) (Array Site) := {}
  for site in all do
    let key := (bucket site.components,site.owner)
    groups := groups.insert key ((groups.getD key #[]).push site)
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
    w.put "source" (some (toJson source.head).compress.toUTF8)
  return Json.mkObj [("sites",toJson all.size),("groups",toJson groups.size),("skippedDependencyOwners",toJson skipped)]

def lookup (table : PageMap.Snapshot) (owners : Std.HashSet String) (query : List Phrase) : IO (Array Site) := do
  let mut hits := #[]
  for key in (query.map bucket).eraseDups do
    unless (← table.get ("has:" ++ key)).isSome do continue
    for owner in owners do
      let tag := key ++ ":" ++ owner
      let sizeKey := Persistence.Store.key tag 0
      let some size ← table.get sizeKey | continue
      let bytes ← Persistence.Store.readChunks table (fun k => if k == sizeKey then pure (some size) else table.get k) tag 0
      let some text := String.fromUTF8? bytes | throw (IO.userError "invalid call posting encoding")
      let rows ← IO.ofExcept (Json.parse text >>= fromJson? (α := Array Site))
      unless rows.all (fun site => site.owner == owner && bucket site.components == key &&
        site.file.valid && site.line > 0 && site.extent.valid) do throw (IO.userError "foreign call posting")
      hits := hits ++ rows.filter fun site => query.any (matchesPhrase site.components)
  return hits.qsort before

end Eggshell.Synapses.InquiryCallIndex

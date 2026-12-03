import Eggshell.ObservedLineIndex
import Eggshell.CanonicalSourceCache
import tools.research.RequiredDelivery

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction Eggshell.Synapses.CanonicalSource

private def readJson (path : FilePath) := IO.FS.readFile path >>= fun text => IO.ofExcept (Json.parse text)

private def checkPublication (basis latest : DB.PageMap.Snapshot) (recorded : String) : IO Unit := do
  let mut current := latest
  for _ in [:latest.head.revision-basis.head.revision+1] do
    if current.head.root.any (·.checksum == recorded) then
      unless (← SourceDelta.read? current basis.head).isSome do
        throw (IO.userError "receipt publication left the frozen source history")
      return
    if current.head.revision ≤ basis.head.revision then break
    let change ← Persistence.Store.readPublication current current.head.revision
    current := {current with head := change.parent}
  throw (IO.userError "receipt publication is absent from the project history")

def main (args : List String) : IO Unit := do
  let (database,report,cell,growing) ← match args with
    | [database,report,cell] => pure (database,report,cell,none)
    | [database,report,cell,growing] => pure (database,report,cell,some growing)
    | _ => throw (IO.userError "expected DB, frozen evidence, first-hook directory and optional growing DB")
  let cell := FilePath.mk cell
  let source ← DB.PageMap.pin (.mk database)
  let audit ← readJson (.mk report)
  let result ← readJson (cell / "result.json")
  let body ← IO.FS.readFile (cell / "body.txt")
  let recorded ← IO.ofExcept (result.getObjValAs? String "sourceRoot")
  unless audit.getObjValD "head" == toJson source.head &&
      result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) do
    throw (IO.userError "foreign source, report or rendered body")
  if let some database := growing then
    checkPublication source (← DB.PageMap.pin (.mk database)) recorded
  else unless source.head.root.any (·.checksum == recorded) do
    throw (IO.userError "different frozen publication")
  let #[topic] := (← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")).filter fun t =>
    t.getObjValD "topic" == result.getObjValD "topic" | throw (IO.userError "ambiguous frozen topic")
  let frozen ← IO.ofExcept (topic.getObjValAs? Research.RequiredDelivery.Frozen "items")
  let mut offered := Json.null
  for entry in ← (cell / "reader/receipts").readDir do
    let path := entry.path / "source-selection.json"
    unless ← path.pathExists do continue
    let receipt ← readJson path
    let window := (← readJson (entry.path / "window-evidence.json")).getObjValD "data"
    let published := (← readJson (entry.path / "published.json")).getObjValD "data"
    let raw ← IO.ofExcept (published.getObjValAs? String "output")
    let stdout ← IO.ofExcept (Json.parse raw)
    unless receipt.getObjValD "receipt" == toJson entry.fileName &&
        window.getObjValD "publications" == toJson #[recorded] &&
        published.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) &&
        (stdout.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body do
      throw (IO.userError "foreign source selection receipt")
    if let .ok ranges := (receipt.getObjValD "data").getObjValAs? (Array Range) "offeredRanges" then
      unless offered == Json.null && ranges.all Range.valid do throw (IO.userError "invalid offered union")
      offered := toJson (Research.RequiredDelivery.assess frozen ranges)
  let oldIndex ← Cache.openShared? source
  let some table ← ObservedLineIndex.openAt? source .database | throw (IO.userError "line bindings unavailable")
  let spellings := sharedSpellings body
  let mut owners : Std.HashMap String (Array StoredRow) := {}
  let mut checks := #[]
  let mut displayedOriginals := #[]
  for item in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
    let name ← IO.ofExcept (item.getObjValAs? String "name")
    let file ← IO.ofExcept (item.getObjValAs? File "file")
    let first ← IO.ofExcept (item.getObjValAs? Nat "referenceFirst")
    let last ← IO.ofExcept (item.getObjValAs? Nat "referenceLast")
    let read ← IO.ofExcept (item.getObjValAs? Read "read")
    unless first > 0 && first ≤ last && read.valid && read.binding.database == source.head.identity &&
        frozen.units.any (fun unit => unit.names.contains name && unit.alternatives.contains read.source) do continue
    let owner := read.binding.owner
    if !owners.contains owner then
      owners := owners.insert owner (← ObservedLineIndex.readOwner table source.head.identity owner)
    let rows := owners.getD owner #[]
    let mut observed := #[]
    let mut shown := #[]
    let mut canonical := #[]
    let mut ranges := #[]
    let mut printedRanges := #[]
    for number in [first:last+1] do
      let key := Key.mk file number
      if oldIndex.any (fun ready => ready.registry.atoms.contains key) then canonical := canonical.push number
      let some row := rows.find? (·.key == key) | continue
      let accepted := row.origins.filter fun origin =>
        origin.occurrence == read.occurrence && origin.binding.database == read.binding.database &&
        origin.binding.owner == owner && origin.binding.work == read.binding.work &&
        read.binding.first ≤ origin.binding.first && origin.binding.limit ≤ read.binding.limit
      if accepted.isEmpty then continue
      observed := observed.push number
      for origin in accepted do ranges := ranges.push (Range.mk read.source.subject (origin.binding.first+1) origin.binding.limit)
      if spellings.any (fun spelling => spelling.file == file && spelling.number == number &&
          spelling.code == row.code && spelling.origins.contains (source.head.identity,owner,read.binding.work,read.occurrence)) then
        shown := shown.push number
        for origin in accepted do
          printedRanges := printedRanges.push (Range.mk read.source.subject (origin.binding.first+1) origin.binding.limit)
    let printed := shown.size == last-first+1 && covered read.source (compactRanges printedRanges)
    if printed then displayedOriginals := displayedOriginals.push read.source
    checks := checks.push (Json.mkObj [("name",toJson name),("owner",toJson owner),("first",toJson first),
      ("last",toJson last),("oldIndexRows",toJson (oldIndex.map fun _ => canonical.size)),("boundRows",toJson observed.size),
      ("displayedSharedRows",toJson shown),("rawIntervalCovered",toJson (covered read.source (compactRanges ranges))),
      ("displayedOriginalInterval",toJson printed)])
  let strict ← IO.ofExcept (result.getObjValAs? Research.RequiredDelivery.Result "coverage")
  let missing := frozen.units.filter fun unit => strict.missing.contains unit.names &&
    !unit.alternatives.any (fun range => covered range displayedOriginals)
  unless strict.eligible == frozen.units.size && strict.delivered + strict.missing.size == strict.eligible &&
      strict.missing.all (fun names => frozen.units.any (fun unit => unit.names == names)) do
    throw (IO.userError "strict result disagrees with frozen requirements")
  let count := strict.eligible-missing.size
  let verified := {strict with
    delivered := count
    missing := missing.map Research.RequiredDelivery.EvidenceUnit.names
    targetMet := Research.RequiredDelivery.reachesTarget strict.eligible count}
  IO.println (Json.mkObj [("topic",result.getObjValD "topic"),("bodySha256",result.getObjValD "bodySha256"),
    ("sourceRoot",result.getObjValD "sourceRoot"),("strict",toJson strict),("withDisplayedOriginals",toJson verified),
    ("offeredUnion",offered),
    ("bindings",toJson checks)]).compress

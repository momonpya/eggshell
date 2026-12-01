import Eggshell.SynapseBuild
import tools.research.RequiredDelivery

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction Eggshell.Research

private structure Family where
  owner : String
  work : String
  cited : Array (Nat × Nat)
  offered : Array (Nat × Nat)
  selected : Array (Nat × Nat)
  deriving FromJson

private structure SourceAdmission where
  entryWorks : Array String
  reachedWorks : Array String
  focusOwners : Array String
  deriving FromJson

private def readJson (path : FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile path))

private def stageRanges (families : Array Family) (rows : Array Read)
    (spans : Option (Family → Array (Nat × Nat))) : Array Range := Id.run do
  let index := families.foldl (fun m f => m.insert (f.owner,f.work) f)
    ({} : Std.HashMap (String × String) Family)
  let mut result := #[]
  for row in rows do
    let some family := index[(row.binding.owner,row.binding.work)]? | continue
    match spans with
    | none => result := result.push row.source
    | some pick =>
      if (pick family).any (fun (first,limit) => first ≤ row.binding.first && row.binding.limit ≤ limit) then
        result := result.push row.source
  return compactRanges result

private def differences (frozen : RequiredDelivery.Frozen) (ranges : Array Range) : Array Json := Id.run do
  let mut result := #[]
  for unit in frozen.units do
    if unit.alternatives.any (covered · ranges) then continue
    let files := unit.alternatives.filter (·.file?.isSome)
    let gaps := files.flatMap fun file => omittedRanges file #[file] ranges
    result := result.push <| Json.mkObj [("items",toJson unit.names),
      ("missingFileLines",toJson <| gaps.map fun range => (range.first,range.last))]
  return result

def main (args : List String) : IO Unit := do
  let [database,manifest,cell,control,destination] := args |
    throw (IO.userError "selector_range_audit PROJECT MANIFEST HOOK ORIGINAL-HOOK NEW-REPORT")
  let target := FilePath.mk destination
  unless !(← target.pathExists) do throw (IO.userError "report already exists")
  let directory := FilePath.mk cell
  let comparison := FilePath.mk control
  let snapshot ← DB.PageMap.pin (.mk database)
  let audit := (← readJson (.mk manifest)).getObjValD "audit"
  let outcome ← readJson (directory / "result.json")
  let parent ← readJson (comparison / "result.json")
  let body ← IO.FS.readFile (directory / "body.txt")
  unless audit.getObjValD "accepted" == toJson true && audit.getObjValD "head" == toJson snapshot.head &&
      outcome.getObjValD "sourceRoot" == toJson (snapshot.head.root.map (·.checksum)) &&
      ["promptSha256","bodySha256","sourceRoot","coverage","topic"].all (fun k => outcome.getObjValD k == parent.getObjValD k) &&
      outcome.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) &&
      body == (← IO.FS.readFile (comparison / "body.txt")) do throw (IO.userError "comparison differs")
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let #[topic] := topics.filter (fun t => t.getObjValD "topic" == outcome.getObjValD "topic") |
    throw (IO.userError "ambiguous frozen topic")
  let mut captures := #[]
  for receipt in ← (directory / "reader/receipts").readDir do
    let inventory := receipt.path / "selector-ranges.json"
    if !(← inventory.pathExists) then continue
    let record ← readJson inventory
    let request := (← readJson (receipt.path / "request.json")).getObjValD "data"
    let publication := (← readJson (receipt.path / "published.json")).getObjValD "data"
    let raw ← IO.ofExcept (publication.getObjValAs? String "output")
    let hook ← readJson (directory / "UserPromptSubmit.json")
    if request.getObjValD "event" == toJson "UserPromptSubmit" &&
        record.getObjValD "receipt" == toJson receipt.fileName &&
        publication.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) &&
        (Json.parse raw).toOption == some hook && (hook.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body then
      let admission ← readJson (receipt.path / "source-admission.json")
      unless admission.getObjValD "receipt" == toJson receipt.fileName do
        throw (IO.userError "source admission belongs to another hook")
      captures := captures.push ((← IO.ofExcept (admission.getObjValAs? SourceAdmission "data")),
        (← IO.ofExcept (record.getObjValAs? (Array Family) "data")))
  let #[(admission,families)] := captures | throw (IO.userError "expected one matched range receipt")
  let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let reader ← Persistence.Store.NodeReader.new snapshot
  let mut docs := #[]
  let mut rows := #[]
  for entry in ← Build.entries snapshot do
    let doc ← Build.document reader entry.id
    docs := docs.push doc
    if let .ok reads := recordedRows snapshot.head.identity doc then rows := rows ++ reads
  for binding in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
    rows := rows.push (← IO.ofExcept (binding.getObjValAs? Read "read"))
  let shown := presented body docs rows
  let delivered := shown.ranges ++ (rows.filter (fun r => shown.coversBinding r.binding)).map (·.source)
  let summary := fun ranges => Json.mkObj [("coverage",toJson (RequiredDelivery.assess frozen ranges)),
    ("gaps",toJson (differences frozen ranges))]
  unless outcome.getObjValD "coverage" == toJson (RequiredDelivery.assess frozen delivered) do
    throw (IO.userError "actual delivery differs")
  let sourceStage := fun (ids : Array String) (key : Read → String) =>
    let keys := Std.HashSet.ofList ids.toList
    summary (compactRanges ((rows.filter (fun r => keys.contains (key r))).map (·.source)))
  IO.FS.writeFile target (Json.mkObj [("topic",outcome.getObjValD "topic"),("bodySha256",outcome.getObjValD "bodySha256"),
    ("sourceRoot",outcome.getObjValD "sourceRoot"),("promptSha256",outcome.getObjValD "promptSha256"),
    ("entryWorks",sourceStage admission.entryWorks (·.binding.work)),
    ("reachedWorks",sourceStage admission.reachedWorks (·.binding.work)),
    ("focusOwners",sourceStage admission.focusOwners (·.binding.owner)),
    ("familyCount",toJson families.size),("admitted",summary (stageRanges families rows none)),
    ("cited",summary (stageRanges families rows (some Family.cited))),
    ("offered",summary (stageRanges families rows (some Family.offered))),
    ("beforeFinishOffered",summary (stageRanges families rows (some Family.selected))),("delivered",summary delivered)]).pretty

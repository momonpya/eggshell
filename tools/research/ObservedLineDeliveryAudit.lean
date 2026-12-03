import tools.research.OriginalEvidence

open Lean System Eggshell Eggshell.Synapses Eggshell.Research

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
  let (database,workspace,report,cell,growing) ← match args with
    | [database,workspace,report,cell] => pure (database,workspace,report,cell,none)
    | [database,workspace,report,cell,growing] => pure (database,workspace,report,cell,some growing)
    | _ => throw (IO.userError "expected DB, source workspace, frozen evidence, first-hook directory and optional growing DB")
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
  let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let mut offered := Json.null
  let mut receiptChecked := false
  for entry in ← (cell / "reader/receipts").readDir do
    let req ← readJson (entry.path / "request.json")
    unless (req.getObjValD "data").getObjValD "event" == toJson "UserPromptSubmit" do continue
    let window ← readJson (entry.path / "window-evidence.json")
    let publication ← readJson (entry.path / "published.json")
    let published := publication.getObjValD "data"
    let raw ← IO.ofExcept (published.getObjValAs? String "output")
    let stdout ← IO.ofExcept (Json.parse raw)
    let receiptId := toJson entry.fileName
    unless !receiptChecked && #[req,window,publication].all (fun row => row.getObjValD "receipt" == receiptId) &&
        (window.getObjValD "data").getObjValD "publications" == toJson #[recorded] &&
        published.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) &&
        published.getObjValD "replyComplete" == toJson true &&
        (stdout.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body do
      throw (IO.userError "foreign source selection receipt")
    receiptChecked := true
    let path := entry.path / "source-selection.json"
    if ← path.pathExists then
      let receipt ← readJson path
      unless receipt.getObjValD "receipt" == receiptId do throw (IO.userError "foreign source selection receipt")
      if let .ok ranges := (receipt.getObjValD "data").getObjValAs? (Array Range) "offeredRanges" then
        unless ranges.all Range.valid do throw (IO.userError "invalid offered union")
        offered := toJson (RequiredDelivery.assess frozen ranges)
  unless receiptChecked do throw (IO.userError "missing actual hook publication receipt")
  let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
  let (documents,reads) ← OriginalEvidence.loadEvidence source
  let bound ← bindings.mapM fun item => IO.ofExcept (item.getObjValAs? Read "read")
  let shown := OriginalEvidence.groundedRanges body documents (reads ++ bound)
  let displayed ← OriginalEvidence.displayedOriginals (.mk workspace) source.head.identity documents frozen bindings body
  let strict := RequiredDelivery.assess frozen shown
  let verified := RequiredDelivery.assess frozen (shown ++ displayed.ranges)
  IO.println (Json.mkObj [("topic",result.getObjValD "topic"),("bodySha256",result.getObjValD "bodySha256"),
    ("sourceRoot",result.getObjValD "sourceRoot"),("strict",toJson strict),("withDisplayedOriginals",toJson verified),
    ("offeredUnion",offered),
    ("bindings",toJson displayed.bindings)]).compress

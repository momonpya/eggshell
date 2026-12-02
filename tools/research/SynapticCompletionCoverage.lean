import Eggshell.Sha256
import tools.research.RequiredDelivery

open Lean System Eggshell Eggshell.Synapses Eggshell.Research

private def loadJson (path : FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile path))

private def loadStage (dir : FilePath) (stage : String) : IO Json := do
  let record ← loadJson (dir / (stage ++ ".json"))
  unless record.getObjValD "stage" == toJson stage &&
      record.getObjValD "receipt" == toJson dir.fileName do
    throw (IO.userError s!"mismatched {stage} receipt")
  return record.getObjValD "data"

def main (args : List String) : IO Unit := do
  let [inspection,cell,originals] := args | throw (IO.userError "expected storage inspection, hook cell and original-body audit")
  let cell := FilePath.mk cell
  let result ← loadJson (cell / "result.json")
  let frozen ← loadJson (.mk inspection)
  let verified ← loadJson (.mk originals)
  let body ← IO.FS.readFile (cell / "body.txt")
  let hash := toJson (Sha256.hex body.toUTF8)
  unless result.getObjValD "bodySha256" == hash && verified.getObjValD "bodySha256" == hash &&
      verified.getObjValD "sourceRoot" == result.getObjValD "sourceRoot" &&
      result.getObjValD "sourceRoot" == ((frozen.getObjValD "head").getObjValD "root").getObjValD "checksum" &&
      result.getObjValD "topic" == verified.getObjValD "topic" do
    throw (IO.userError "foreign body, topic or snapshot")
  let topics ← IO.ofExcept (frozen.getObjValAs? (Array Json) "topics")
  let #[topic] := topics.filter (fun t => t.getObjValD "topic" == verified.getObjValD "topic") |
    throw (IO.userError "ambiguous topic")
  let requirements ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let mut reports := #[]
  for receipt in ← (cell / "reader" / "receipts").readDir do
    let request ← loadStage receipt.path "request"
    if request.getObjValD "event" != toJson "UserPromptSubmit" then continue
    unless request.getObjValD "session" == toJson cell.fileName do throw (IO.userError "foreign host session")
    let publication ← loadStage receipt.path "published"
    let raw ← IO.ofExcept (publication.getObjValAs? String "output")
    let reply ← IO.ofExcept (Json.parse raw)
    unless publication.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) &&
        (reply.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body do
      throw (IO.userError "published bytes differ")
    let graph ← loadStage receipt.path "synaptic-delivery"
    let #[index] ← IO.ofExcept (graph.getObjValAs? (Array Json) "inputs") | throw (IO.userError "expected one index")
    let offers ← IO.ofExcept (graph.getObjValAs? (Array Json) "offers")
    let ranges ← offers.mapM fun row => IO.ofExcept ((row.getObjValD "offer").getObjValAs? (Option Range) "source")
    let mut byKind : Std.TreeMap String Nat := {}
    for row in offers do
      let kind ← IO.ofExcept ((row.getObjValD "offer").getObjValAs? String "kind")
      byKind := byKind.insert kind (byKind.getD kind 0 + 1)
    reports := reports.push (Json.mkObj [
      ("topic",result.getObjValD "topic"),("rep",result.getObjValD "rep"),("sourceRoot",result.getObjValD "sourceRoot"),
      ("runtime",result.getObjValD "runtimeSha256"),("prompt",result.getObjValD "promptSha256"),
      ("body",hash),("semantic",result.getObjValD "semantic"),("elapsedMs",result.getObjValD "elapsedMs"),
      ("complete",graph.getObjValD "complete"),("requests",index.getObjValD "requests"),
      ("facts",index.getObjValD "facts"),("bytesRead",index.getObjValD "bytes"),
      ("checkedIndexRoot",(index.getObjValD "index").getObjValD "root" |>.getObjValD "checksum"),
      ("offers",toJson offers.size),("offersByKind",Json.mkObj (byKind.toList.map fun (k,v) => (k,toJson v))),
      ("explicitRangeOffers",toJson (ranges.filterMap id).size),
      ("explicitRangeCoverage",toJson (RequiredDelivery.assess requirements (ranges.filterMap id))),
      ("printedOriginals",verified.getObjValD "withDisplayedOriginals")])
  let #[report] := reports | throw (IO.userError "expected one native lookup")
  IO.println report.compress

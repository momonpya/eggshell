import tools.research.RequiredDelivery
import Eggshell.Sha256

open Lean System Eggshell Eggshell.Synapses Eggshell.Research

private def read (path : FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile path))

private def check (condition : Bool) (reason : String) : IO Unit := unless condition do throw (IO.userError reason)

/-- Compare the actual ranges available to a pointwise edge scorer with
predeclared alternatives, before assigning any score. This counts direct
coordinates only. Other render paths may supply additional evidence. -/
private def report (frozenDoc : Json) (cell : FilePath) : IO Json := do
  let result ← read (cell / "result.json")
  let head := frozenDoc.getObjValD "head"
  let root ← IO.ofExcept ((head.getObjValD "root").getObjValAs? String "checksum")
  check (result.getObjValD "sourceRoot" == toJson root) "different source publication"
  let topicId ← IO.ofExcept (result.getObjValAs? Nat "topic")
  let topics ← IO.ofExcept (frozenDoc.getObjValAs? (Array Json) "topics")
  let #[topic] := topics.filter (fun q => q.getObjValD "topic" == toJson topicId)
    | throw (IO.userError "ambiguous frozen topic")
  let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let receipts ← (cell / "reader" / "receipts").readDir
  let #[dir] ← receipts.filterM (fun dir => (dir.path / "synaptic-delivery.json").pathExists)
    | throw (IO.userError "ambiguous synaptic receipt")
  let published := (← read (dir.path / "published.json")).getObjValD "data"
  let raw ← IO.ofExcept (published.getObjValAs? String "output")
  let reply ← IO.ofExcept (Json.parse raw)
  let body ← IO.ofExcept ((reply.getObjValD "hookSpecificOutput").getObjValAs? String "additionalContext")
  check (published.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) &&
    reply == (← read (cell / "UserPromptSubmit.json")) &&
    result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8)) "foreign published body"
  let trace := (← read (dir.path / "synaptic-delivery.json")).getObjValD "data"
  check (trace.getObjValD "complete" == toJson true) "incomplete graph walk"
  let entries ← IO.ofExcept (trace.getObjValAs? (Array Json) "offers")
  let ranges ← entries.mapM fun entry => do
    let offer := entry.getObjValD "offer"
    let target := (offer.getObjValD "target").getObjValD "range"
    let span ← IO.ofExcept (target.getObjValAs? Range "source")
    check (span.valid && offer.getObjValD "source" == toJson span) "expected a witnessed range target"
    pure span
  let rows := frozen.units.map fun unit =>
    let touches := unit.alternatives.any fun wanted => ranges.any fun span =>
      wanted.subject == span.subject && span.first ≤ wanted.last && wanted.first ≤ span.last
    let whole := unit.alternatives.any (covered · ranges)
    Json.mkObj [("names",toJson unit.names),("touched",toJson touches),("complete",toJson whole)]
  return Json.mkObj [("topic",toJson topicId),("sourceRoot",toJson root),("promptSha256",result.getObjValD "promptSha256"),
    ("bodySha256",result.getObjValD "bodySha256"),("eligible",toJson frozen.units.size),
    ("admittedRangeOffers",toJson ranges.size),("directRangeCoverage",toJson rows),("actual",result.getObjValD "coverage")]

def main (args : List String) : IO Unit := do
  let path :: cells := args | throw (IO.userError "expected frozen audit and first-hook cells")
  check (!cells.isEmpty) "expected first-hook cells"
  let audit ← read (.mk path)
  for cell in cells do IO.println (← report audit (.mk cell)).compress

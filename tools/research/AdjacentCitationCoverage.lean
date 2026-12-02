import Eggshell.Sha256
import Eggshell.SynapseQuotes
import tools.research.RequiredDelivery

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction Eggshell.Research

/-- Textual upper bound on file citations. Actual selection and delivery are
measured on the native first hook in a separately prepared project. -/
def main (args : List String) : IO Unit := do
  let [inspectionPath,runPath] := args |
    throw (IO.userError "expected a frozen storage inspection and the seed run directory")
  let inspect ← IO.ofExcept (Json.parse (← IO.FS.readFile (.mk inspectionPath)))
  let run := FilePath.mk runPath
  let usage ← IO.ofExcept (Json.parse (← IO.FS.readFile (run / "usage.json")))
  let answer ← IO.FS.readFile (run / "answer.txt")
  let scope := usage.getObjValD "scope"
  unless inspect.getObjValD "terminalOriginalsVerified" == toJson true &&
      inspect.getObjValD "originalAnswerAndPromptExact" == toJson true &&
      scope.getObjValD "threadId" == inspect.getObjValD "thread" && scope.getObjValD "turnId" == inspect.getObjValD "turn" &&
      usage.getObjValD "answerSha256" == toJson (Sha256.hex answer.toUTF8) do
    throw (IO.userError "answer or storage inspection differs")
  let topics ← IO.ofExcept (inspect.getObjValAs? (Array Json) "topics")
  let frozen ← topics.mapM fun topic => IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let files := (frozen.flatMap fun f => f.units.flatMap fun u => u.alternatives.filterMap (·.file?)).toList.eraseDups.toArray
  let links := markdownLinks answer
  let printed := (Quotes.extract answer).filterMap fun q => do
    let [path,bounds] := q.text.splitOn ":" | none
    guard (SourceEvidence.safeRelative path && !q.text.contains '\n' && !q.text.contains '\r')
    let (first,last) ← parseBounds bounds
    return (path,first,last)
  let quotedFiles := printed.filterMap fun (path,first,last) => do
    let #[file] := files.filter (·.relative == path) | none
    return Range.mk (.file file) first last
  let before := (links.filterMap fun l => citation l.label l.destination files).toArray
  let after := (links.filterMap fun l => citation l.label l.destination files l.adjacent).toArray
  let results := frozen.map fun f => Json.mkObj [
    ("eligible",toJson f.units.size),("anchorOnly",toJson (RequiredDelivery.assess f before)),
    ("adjacentRanges",toJson (RequiredDelivery.assess f after)),
    ("literalFileCoordinates",toJson (RequiredDelivery.assess f quotedFiles))]
  IO.println (Json.mkObj [("head",inspect.getObjValD "head"),("answerSha256",usage.getObjValD "answerSha256"),
    ("links",toJson links.length),("boundedFileLinks",toJson before.size),
    ("distinctQuotedCoordinates",toJson printed.toList.eraseDups.length),
    ("expanded",toJson (links.countP fun l =>
      citation l.label l.destination files != citation l.label l.destination files l.adjacent)),
    ("topics",toJson results)]).compress

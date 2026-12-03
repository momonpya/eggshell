import Eggshell.InquiryCallIndex
import tools.research.RegionSimilarity

namespace Eggshell.Research.SemanticOperationRank
open Lean System DB Synapses Synapses.Extraction

structure Prompt where
  topic : Nat
  form : String
  digest : String
  task : String
  clauses : Array String

private def prompt (topic : Nat) (form raw : String) : IO Prompt := do
  let [_, task] := raw.splitOn "\nTASK\n" | throw (IO.userError "expected one task boundary")
  let task := task.trimAscii.toString
  let pieces := (((task.replace ". " "\n").replace ", " "\n").splitOn "\n").map (·.trimAscii.toString)
  let clauses := pieces.filter (!·.isEmpty)
  unless !clauses.isEmpty do throw (IO.userError "empty task")
  return ⟨topic,form,Sha256.hex raw.toUTF8,task,clauses.toArray⟩

private def rank (rows : Array RegionSimilarity.Passage) (byQuery : Json) (qs : Array String) :
    IO (Array (String × Float)) := do
  let maps ← qs.mapM fun q => IO.ofExcept do
    let entry ← byQuery.getObjVal? (Sha256.hex q.toUTF8)
    entry.getObjVal? "scores"
  let scored ← rows.mapM fun row => do
    let mut best : Float := -2
    for m in maps do
      let x ← IO.ofExcept (m.getObjVal? row.key >>= SearchProvider.number)
      unless x.isFinite do throw (IO.userError "invalid score")
      best := max best x
    return (row.text,best)
  return scored.qsort (fun a b => if a.2 == b.2 then a.1 < b.1 else a.2 > b.2)

def run (trial workspace installation lease planFile : FilePath) : IO Json := do
  let read := fun (path : FilePath) => IO.FS.readFile path >>= (IO.ofExcept ∘ Json.parse)
  let snapshot ← PageMap.pin (trial / "work.egg")
  let manifest ← read (trial / "manifest.json")
  unless (manifest.getObjValD "audit").getObjValD "head" == toJson snapshot.head do
    throw (IO.userError "source differs from frozen audit")
  let plan ← read planFile
  let digest := snapshot.head.root.map (·.checksum)
  unless plan.getObjValD "sourceRoot" == toJson digest do throw (IO.userError "foreign question set")
  let entries ← IO.ofExcept (plan.getObjValAs? (Array Json) "prompts")
  let hashes ← IO.ofExcept (manifest.getObjValAs? (Array String) "followupPromptSha256")
  unless entries.size == 3 && hashes.size == entries.size do throw (IO.userError "incomplete question set")
  let mut prompts := #[]
  for (entry,i) in entries.zipIdx do
    let a ← prompt (i+1) "original" (← IO.FS.readFile (trial / "questions" / s!"{i+1}.txt"))
    unless a.digest == hashes[i]! && toJson a.digest == entry.getObjValD "baseSha256" do
      throw (IO.userError "original prompt mismatch")
    let b ← prompt (i+1) "paraphrase" (← IO.ofExcept (entry.getObjValAs? String "prompt"))
    prompts := prompts.push a |>.push b
  let reader ← Persistence.Store.NodeReader.new snapshot
  let docs ← (← Build.entries snapshot).mapM fun e => Build.document reader e.id
  let (runs,skipped) ← ObservedFileRuns.runs snapshot.head.identity docs none workspace
  unless skipped == 0 do throw (IO.userError "missing source dependencies")
  let sites := InquiryCalls.sites runs
  let mut locations : Std.HashMap String (Std.HashSet CanonicalSource.Key) := {}
  for site in sites do
    let name := site.components.1 ++ " " ++ site.components.2
    locations := locations.insert name ((locations.getD name {}).insert ⟨site.file,site.line⟩)
  let names := locations.keys.toArray.qsortOrd
  unless !names.isEmpty do throw (IO.userError "empty vocabulary")
  let rows := names.zipIdx.map fun (n,i) => (⟨i,i+1,n⟩ : RegionSimilarity.Passage)
  let qs := (Std.HashSet.ofArray (prompts.flatMap (fun p => #[p.task] ++ p.clauses))).toArray.qsortOrd
  let scores ← RegionSimilarity.score installation lease rows qs
  let mut results := #[]
  for p in prompts do
    for (arm,texts) in #[("whole",#[p.task]),("clauses",p.clauses)] do
      let order ← rank rows (scores.getObjValD "byQuery") texts
      let positions := (order.extract 0 8).foldl (fun acc x => acc.union (locations.getD x.1 {}))
        ({} : Std.HashSet CanonicalSource.Key)
      results := results.push (Json.mkObj [("topic",toJson p.topic),("form",toJson p.form),
        ("promptSha256",toJson p.digest),("arm",toJson arm),("queryCount",toJson texts.size),
        ("topEightLocations",toJson positions.size),("ranking",toJson order)])
  unless (← PageMap.pin (trial / "work.egg")).head == snapshot.head do throw (IO.userError "head changed")
  return Json.mkObj [("root",toJson digest),("model",scores.getObjValD "model"),
    ("encoderContract",scores.getObjValD "contract"),("prepareMs",scores.getObjValD "prepareMs"),
    ("vocabulary",toJson names.size),("witnessedSites",toJson sites.size),("runs",toJson results)]

/-- Post-hoc inspection. The selected file, interval and literal never enter the rank experiment. -/
def inspectUses (trial workspace : FilePath) (relative : String) (first last : Nat)
    (literal : String) (cells : List FilePath) : IO Json := do
  unless first > 0 && first ≤ last && !literal.isEmpty do throw (IO.userError "invalid source interval or literal")
  let source ← PageMap.pin (trial / "work.egg")
  let reader ← Persistence.Store.NodeReader.new source
  let docs ← (← Build.entries source).mapM fun entry => Build.document reader entry.id
  let (runs,skipped) ← ObservedFileRuns.runs source.head.identity docs none workspace
  unless skipped == 0 do throw (IO.userError "source images missing")
  let rows := runs.flatten.filter fun r => r.key.file.relative == relative && !r.sources.isEmpty
  let #[file] := (Std.HashSet.ofArray (rows.map (·.key.file))).toArray
    | throw (IO.userError "no unique recorded fingerprint for file")
  let image ← ObservedFileRuns.readImage workspace file
  unless last ≤ image.text.size do throw (IO.userError "outside file")
  let root := source.head.root.map (·.checksum)
  let mut cellsAndBodies := #[]
  for cell in cells do
    let result ← IO.ofExcept (Json.parse (← IO.FS.readFile (cell / "result.json")))
    let body ← IO.FS.readFile (cell / "body.txt")
    unless result.getObjValD "sourceRoot" == toJson root &&
        result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) do throw (IO.userError "foreign body")
    cellsAndBodies := cellsAndBodies.push (result,body)
  let mut usesFound := #[]
  let mut attested := 0
  for line in [first:last+1] do
    let text := image.text[line-1]!
    let witnesses := rows.filter (fun r => r.key.line == line && r.code == text)
    if !witnesses.isEmpty then attested := attested + 1
    if line != first && !text.contains literal then continue
    let owners := (Std.HashSet.ofArray (witnesses.map (·.owner))).toArray.qsortOrd
    usesFound := usesFound.push (Json.mkObj [("line",toJson line),("text",toJson text),("owners",toJson owners),
      ("bodyContainsText",toJson (cellsAndBodies.map (fun (_,body) => body.contains text.trimAscii.toString)))])
  unless (← PageMap.pin (trial / "work.egg")).head == source.head do throw (IO.userError "publication changed")
  return Json.mkObj [("root",toJson root),("file",toJson file),("first",toJson first),("last",toJson last),
    ("attestedLines",toJson attested),("literal",toJson literal),("uses",toJson usesFound),
    ("bodySha256",toJson (cellsAndBodies.map (fun (result,_) => result.getObjValD "bodySha256")))]

end Eggshell.Research.SemanticOperationRank

def main (args : List String) : IO Unit := do
  if let "inspect" :: trial :: workspace :: relative :: lo :: hi :: literal :: cells := args then
    let some first := lo.toNat? | throw (IO.userError "invalid first line")
    let some last := hi.toNat? | throw (IO.userError "invalid last line")
    let value ← Eggshell.Research.SemanticOperationRank.inspectUses (← IO.FS.realPath trial) (← IO.FS.realPath workspace)
      relative first last literal (cells.map System.FilePath.mk)
    IO.println value.compress
    return
  let [trial,workspace,installation,lease,plan] := args | throw (IO.userError "expected trial, workspace, installation, lease and question plan")
  IO.println (← Eggshell.Research.SemanticOperationRank.run (← IO.FS.realPath trial) (← IO.FS.realPath workspace) (← IO.FS.realPath installation) (.mk lease) (.mk plan)).compress

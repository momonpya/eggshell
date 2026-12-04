import Eggshell.Handoff
import Eggshell.NativePublication
import Eggshell.SynapseLive
import tools.research.OriginalEvidence
import tools.research.QuestionWorkEvidence

namespace Eggshell.Research.QuestionWorkEvidenceCheck
open Lean System DB Synapses Synapses.Extraction Persistence.Store
open Eggshell.Research.QuestionWorkEvidence

private def assert (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

private def input (key value : String) : Json := Json.mkObj [(key,toJson value)]

private def runTool (root : FilePath) (name command : String) (args : Array String)
    (invocation : String) : IO Plugin.ToolEvent := do
  let executed ← IO.Process.output {cmd := command,args,cwd := some root}
  assert (executed.exitCode == 0) ("fixture source tool failed: " ++ executed.stderr)
  return {
    name := "shell",useId := name,input := (input "command" invocation).compress
    response := (Json.mkObj [("output",toJson executed.stdout),("exit_code",toJson (0 : Nat))]).compress}

private def publish (snapshot : PageMap.Snapshot) (root : FilePath) (session : String)
    (tools : List Plugin.ToolEvent) : IO PageMap.Snapshot := do
  let turn := "seed"
  let inquiry := Sha256.hex session.toUTF8
  let domain := Sha256.hex (session ++ ":clock").toUTF8
  let knowledge ← Journal.knowledge snapshot [] false
  for (tool,index) in tools.zipIdx do
    let occurrence : Occurrence := ⟨session,turn,tool.useId⟩
    let start : Journal.Entry := ⟨⟨domain,2*index+1⟩,
      .start occurrence (Plugin.canonicalToolWork tool) inquiry knowledge,none⟩
    let finish : Journal.Entry := ⟨⟨domain,2*index+2⟩,
      .finish occurrence tool.name (Plugin.canonicalJson tool.input) (Plugin.canonicalJson tool.response) none,none⟩
    assert (← Journal.append snapshot start) "source start was not recorded"
    assert (← Journal.append snapshot finish) "source finish was not recorded"
  let pending : Plugin.PendingTurn := {
    sessionId := session,turnId := turn,cwd := root.toString,prompt := inquiry,profile := "work",
    semanticMatcher := none,read := [],write := some snapshot.directory.toString,
    handoffChars := 8000,projection := .automatic,tools}
  let planned ← Plugin.NativePublication.plan pending snapshot.directory
  let _ ← PageMap.withWriter snapshot fun writer => do
    let intern : Intern := ⟨writer,← IO.mkRef {}⟩
    let ids ← tools.mapM fun tool =>
      intern.root (Plugin.compileOperationOutcomes (.text session) (.text turn) tool).2
    discard <| Plugin.NativePublication.stage planned intern
    writeChange writer ⟨ids,[],false⟩
  return ← PageMap.pin snapshot.directory

private def render (part : Part) : String :=
  let fragment : Plugin.DeliveryFragment := {
    first := part.binding.first, original := part.payload}
  "\nWORK GRAPH " ++ part.binding.owner ++ "\n  GROUNDED OUTCOME\n" ++ fragment.render true ++ "\n  TRACE\n"

private structure Case where
  label : String
  question : String
  includeText : Array String
  excludeText : Array String
  clauses : Nat
  deriving ToJson, Inhabited

private def cases : Array Case := #[
  ⟨"source-restart", "Which restart accumulator threshold takes effect?",
    #["guard_restart_accumulator","return 7183"],#["return 6241","4367","3929"],1⟩,
  ⟨"source-power", "Find the power hysteresis setting.",
    #["guard_power_hysteresis","return 6241"],#["return 7183","4367","3929"],1⟩,
  ⟨"log-sampling", "What did passive sampling calibration report?",
    #["passive sampling calibration","4367"],#["3929","return 7183","return 6241"],1⟩,
  ⟨"log-drain", "Find the observed active drain backpressure result.",
    #["active drain backpressure","3929"],#["4367","return 7183","return 6241"],1⟩,
  ⟨"mixed", "Which restart accumulator threshold takes effect? What did active drain backpressure report?",
    #["guard_restart_accumulator","return 7183","active drain backpressure","3929"],
    #["return 6241","4367"],2⟩]

private def containsText (body part : String) : Bool := (body.splitOn part).length > 1

private def compare (source : PageMap.Snapshot) (results : FilePath)
    (docs : Array Document) (catalogue : Catalogue source.head.identity) : IO (Array Json) := do
  let mut report := #[]
  for sample in cases do
    let start ← IO.monoMsNow
    let selected := select catalogue sample.question render (8000,24000)
    let actual := presented selected.body docs #[]
    assert (selected.clauses == sample.clauses && selected.covered == sample.clauses &&
      selected.parts.size == 2*sample.clauses)
      ("one or more conditions/results missing: " ++ sample.label ++ " visible=" ++ toString selected.covered)
    assert (selected.parts.all (actual.coversBinding ∘ (·.binding)) &&
      sample.includeText.all (containsText selected.body) &&
      sample.excludeText.all (fun text => !containsText selected.body text))
      ("literal observation packet does not distinguish the requested work: " ++ sample.label)
    let key := Sha256.hex selected.body.toUTF8
    IO.FS.writeFile (results / (sample.label ++ ".txt")) selected.body
    report := report.push (Json.mkObj [("case",toJson sample.label),
      ("elapsedMs",toJson ((← IO.monoMsNow)-start)),("bodySha256",toJson key),
      ("clauses",toJson selected.clauses),("parts",toJson selected.parts.size),
      ("bytes",toJson selected.body.utf8ByteSize)])
  let insufficient := select catalogue cases[0]!.question render (100,100)
  assert (insufficient.withWitness == 1 && insufficient.covered == 0 && insufficient.body.isEmpty)
    "a partial pair was delivered as covered"
  return report

private def archived (source : PageMap.Snapshot) :
    IO (Array Document × Array Fact × Catalogue source.head.identity) := do
  let some index ← Index.openShared? source | throw (IO.userError "no indexed native observations")
  let facts ← Index.allFacts index.index
  let reader ← NodeReader.new source
  let docs ← (← Build.entries source).mapM fun entry => Build.document reader entry.id
  let witnesses := prepare source.head.identity docs facts
  return (docs,facts,compile witnesses)

/-- Diagnostic only. Match the frozen original bindings against all paired
spans, without query admission or a delivery budget. -/
private def pairedSpans (catalogue : Catalogue database) : Presentation :=
  let bindings := (catalogue.witnesses.zip catalogue.signatures).flatMap fun (witness,signature) =>
    let condition := witness.condition.binding
    #[(condition.owner,condition.first,condition.limit),(witness.consumer.owner,0,signature.chars)]
  {bindings}

private def qualify (source : PageMap.Snapshot) (questions manifest out : FilePath) : IO Json := do
  let frozen ← IO.ofExcept (Json.parse (← IO.FS.readFile manifest))
  let audit := frozen.getObjValD "audit"
  assert (audit.getObjValD "head" == toJson source.head && audit.getObjValD "accepted" == toJson true)
    "not the frozen source"
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let expected ← IO.ofExcept (frozen.getObjValAs? (Array String) "followupPromptSha256")
  let started ← IO.monoMsNow
  let (docs,facts,catalogue) ← archived source
  let preparedMs := (← IO.monoMsNow) - started
  let spans := pairedSpans catalogue
  let mut results := #[]
  IO.FS.createDir out
  for topic in topics do
    let label ← IO.ofExcept (topic.getObjValAs? Nat "topic")
    let targets ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
    let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
    let reads ← bindings.mapM fun binding => IO.ofExcept (binding.getObjValAs? Read "read")
    let question ← IO.FS.readFile (questions / s!"{label}.txt")
    assert (expected[label-1]? == some (Sha256.hex question.toUTF8)) "foreign question"
    let begin ← IO.monoMsNow
    let chosen := select catalogue question render (120000,128000)
    let bytes := chosen.body.utf8ByteSize
    let selectionMs := (← IO.monoMsNow)-begin
    let grounded := OriginalEvidence.groundedRanges chosen.body docs reads
    let coverage := RequiredDelivery.assess targets grounded
    let reachable := RequiredDelivery.assess targets
      ((reads.filter (fun read => spans.coversBinding read.binding)).map (·.source))
    IO.FS.writeFile (out / s!"{label}.txt") chosen.body
    results := results.push (Json.mkObj [("topic",toJson label),("bytes",toJson bytes),
      ("clauseCount",toJson chosen.clauses),("withWitness",toJson chosen.withWitness),
      ("coveredAdvisoryClauses",toJson chosen.covered),("elapsedMs",toJson selectionMs),
      ("bodySha256",toJson (Sha256.hex chosen.body.toUTF8)),("independentCoverage",toJson coverage),
      ("frozenBindingsInPairedSpans",Json.mkObj [("reachable",toJson reachable.delivered),
        ("eligible",toJson reachable.eligible),("withoutPairedSpan",toJson reachable.missing)])])
  assert ((← PageMap.pin source.directory).head == source.head) "selector wrote to the frozen DB"
  return Json.mkObj [("sourceRevision",toJson source.head.revision),("sourceRoot",toJson source.head.root),
    ("facts",toJson facts.size),("witnessPairs",toJson catalogue.witnesses.size),
    ("preparationMs",toJson preparedMs),("cases",toJson results),("nativeHooks",toJson (0 : Nat)),
    ("answerCalls",toJson (0 : Nat))]

private def scenario (root : FilePath) : IO Json := do
  let fixtures := root / "src"
  IO.FS.createDirAll fixtures
  IO.FS.writeFile (fixtures / "limits_active.cc") "int guard_restart_accumulator() {\n  return 7183;\n}\n"
  IO.FS.writeFile (fixtures / "limits_reserve.cc") "int guard_power_hysteresis() {\n  return 6241;\n}\n"
  let storage ← PageMap.create (root / "work.egg") (Persistence.valueToJson (.text "read-only-evidence-trial")).compress
  IO.FS.writeFile (root / "frozen-questions.json") (toJson cases).compress
  let listed ← runTool root "source-list" "rg" #["-n","--no-heading","guard_","src"]
    "rg -n --no-heading guard_ src"
  let restart ← runTool root "source-restart" "cat" #["src/limits_active.cc"] "cat src/limits_active.cc"
  let power ← runTool root "source-power" "cat" #["src/limits_reserve.cc"] "cat src/limits_reserve.cc"
  let record : Plugin.ToolEvent := {
    name := "mcp__metrics__inventory",useId := "inventory",input := "{}"
    response := (Json.mkObj [("records",toJson #[
      "passive sampling calibration /metrics/snapshots/A72",
      "active drain backpressure /metrics/snapshots/B63"])]).compress}
  let sampling : Plugin.ToolEvent := {
    name := "mcp__metrics__details",useId := "sampling"
    input := (input "path" "/metrics/snapshots/A72").compress
    response := "{\"duration_ms\":4367,\"observed\":true}"}
  let drain : Plugin.ToolEvent := {
    name := "mcp__metrics__details",useId := "drain"
    input := (input "path" "/metrics/snapshots/B63").compress
    response := "{\"duration_ms\":3929,\"observed\":true}"}
  let source ← publish storage root "source-investigation" [listed,restart,power]
  let source ← publish source root "metrics-investigation" [record,sampling,drain]
  let audit ← Journal.refresh source .database ((← IO.monoMsNow)+5000)
  let source ← PageMap.pin source.directory
  assert (audit.complete && audit.pending == 0 && audit.consumed > 0) "native replay did not prepare consumption"
  let (docs,facts,catalogue) ← archived source
  let outcomes ← compare source root docs catalogue
  let duplicate := compile (prepare source.head.identity docs (facts++facts))
  assert ((select duplicate cases[4]!.question render (8000,24000)).body ==
    (select catalogue cases[4]!.question render (8000,24000)).body) "duplicate facts changed the packet"
  let bad := docs.map fun doc => {doc with native := false}
  assert ((prepare source.head.identity bad facts).isEmpty) "unwitnessed outcome was admitted"
  assert ((← PageMap.pin source.directory).head == source.head) "selector wrote to the underlying source"
  return Json.mkObj [("head",toJson source.head),("witnessPairs",toJson catalogue.witnesses.size),
    ("cases",toJson outcomes),("sameDatabase",toJson true),("answersCalled",toJson (0 : Nat)),
    ("duplicateAndInvalidWitnessTests",toJson true)]

def main (args : List String) : IO Unit := do
  if let ["inspect",database] := args then
    let snapshot ← PageMap.pin (.mk database)
    let (_,facts,catalogue) ← archived snapshot
    IO.println ((Json.mkObj [("facts",toJson facts.size),("witnesses",toJson (catalogue.witnesses.map fun w =>
      Json.mkObj [("producer",toJson w.edge.producer.useId),("consumer",toJson w.edge.consumer.useId),
        ("condition",toJson w.condition.payload),("term",toJson w.edge.term)]))]).compress)
    return
  if let ["frozen",database,questions,manifest,out] := args then
    let source ← PageMap.pin (.mk database)
    IO.println (← qualify source (.mk questions) (.mk manifest) (.mk out)).compress
    return
  let [path] := args | throw (IO.userError "expected new scratch directory")
  let root := FilePath.mk path
  assert (root.isAbsolute && (← IO.getEnv "EGGSHELL_DATA_ROOT") == some (root / "private").toString)
    "set EGGSHELL_DATA_ROOT to the private directory in a new scratch directory"
  IO.FS.createDir root
  IO.println (← scenario root).compress

end Eggshell.Research.QuestionWorkEvidenceCheck

def main := Eggshell.Research.QuestionWorkEvidenceCheck.main

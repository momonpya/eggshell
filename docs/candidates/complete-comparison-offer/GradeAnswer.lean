import Lean.Data.Json.FromToJson
import Lean.Data.Json.Parser
import Eggshell.Sha256

open Lean System Eggshell

namespace Eggshell.Research.ComparisonAnswer

private def check (ok : Bool) (error : String) : IO Unit :=
  unless ok do throw (IO.userError error)

private def read (path : FilePath) : IO Json :=
  IO.FS.readFile path >>= (IO.ofExcept ∘ Json.parse)

private def jsonl (path : FilePath) : IO (Array Json) := do
  let lines := ((← IO.FS.readFile path).splitOn "\n").filter (!·.isEmpty)
  lines.toArray.mapM (IO.ofExcept ∘ Json.parse)

private structure Probe where
  topic : String
  required : Array (Array String)
  prompt : Json
  followup : Json
  deriving FromJson

private def matchesTurn (directory : FilePath) (thread turn : String) : IO Bool := do
  let request := (← read (directory / "request.json")).getObjValD "data"
  return request.getObjValD "session" == toJson thread &&
    request.getObjValD "turn" == toJson turn &&
    request.getObjValD "event" == toJson "UserPromptSubmit"

private def body (directory : FilePath) : IO String := do
  let published := (← read (directory / "published.json")).getObjValD "data"
  let raw ← IO.ofExcept (published.getObjValAs? String "output")
  check (published.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8)) "receipt stdout differs from its digest"
  let reply ← IO.ofExcept (Json.parse raw)
  return ((reply.getObjValD "hookSpecificOutput").getObjValAs? String "additionalContext").toOption.getD ""

private def compactEvent (line : Json) : Bool :=
  let message := line.getObjValD "message"
  let method := message.getObjValD "method"
  let params := message.getObjValD "params"
  method == toJson "thread/compacted" ||
    (method == toJson "item/completed" && (params.getObjValD "item").getObjValD "type" == toJson "contextCompaction") ||
    (method == toJson "hook/completed" && (params.getObjValD "run").getObjValD "eventName" == toJson "postCompact")

private def originals (trial contents : FilePath) (expectedSha : String) : IO (Array (Array String)) := do
  let validator := trial / "tools/observed_contrast_trial"
  #[trial,trial / "secondary",trial / "binary"].mapM fun source => do
    let result ← IO.Process.output {
      cmd := validator.toString
      args := #["structured-audit",source.toString,contents.toString]}
    check (result.exitCode == 0) s!"pinned-source check failed: {result.stderr.trimAscii}"
    let observed ← IO.ofExcept (Json.parse result.stdout)
    check (observed.getObjValD "bodySha256" == toJson expectedSha) "source check read a different packet"
    IO.ofExcept (observed.getObjValAs? (Array String) "received")

private def gradeTurn (trial cell : FilePath) (receipts : Array FilePath) (thread : String)
    (report : Json) (index : Nat) : IO (Json × Array (Array String)) := do
  let turn ← IO.ofExcept (report.getObjValAs? String "turnId")
  let #[record] ← receipts.filterM (matchesTurn · thread turn)
    | throw (IO.userError s!"wrong receipt count for {thread}/{turn}")
  let delivered ← body record
  let digest := Sha256.hex delivered.toUTF8
  let packets ← IO.ofExcept (report.getObjValAs? (Array Json) "packets")
  let hook := packets.filter (fun packet => packet.getObjValD "event" == toJson "userPromptSubmit")
  let wall ← match hook with
    | #[] =>
      check delivered.trimAscii.isEmpty "native packet was lost at the provider boundary"
      pure (none : Option Nat)
    | #[actual] =>
      check (actual.getObjValD "sha256" == toJson digest &&
        actual.getObjValD "bytes" == toJson delivered.utf8ByteSize &&
        actual.getObjValD "status" == toJson "completed") "model input differs from the native receipt"
      some <$> IO.ofExcept (actual.getObjValAs? Nat "elapsedMs")
    | _ => throw (IO.userError "more than one model input packet for the turn")
  let file := cell / s!"originals-audit-{index}.txt"
  check (!(← file.pathExists)) "evidence audit already exists"
  IO.FS.writeFile file delivered
  let observed ← try originals trial file digest finally IO.FS.removeFile file
  let trace := ((← read (record / "search.json")).getObjValD "data").getObjValD "trace"
  let comparisonPath := record / "observed-input-contrast.json"
  let pairs ← if ← comparisonPath.pathExists then
      pure (((← read comparisonPath).getObjValD "data").getObjValD "pairs")
    else pure Json.null
  let row := report
    |>.setObjVal! "bodySha256" (toJson digest)
    |>.setObjVal! "bodyBytes" (toJson delivered.utf8ByteSize)
    |>.setObjVal! "hookMs" (toJson wall)
    |>.setObjVal! "originals" (toJson observed)
    |>.setObjVal! "pairs" pairs
    |>.setObjVal! "semantic" (trace.getObjValD "semantic")
    |>.setObjVal! "warmRequests" (trace.getObjValD "warmRequests")
    |>.setObjVal! "receiptMatched" (toJson true)
  return (row,observed)

def grade (trial output plan reports : FilePath) : IO Unit := do
  let probes ← IO.ofExcept (fromJson? (α := Array Probe) (← read plan))
  let cells ← jsonl reports
  check (cells.size == 12 && (probes.map (·.topic)).toList.eraseDups.length == 3) "incomplete experiment"
  for result in cells do
    let id ← IO.ofExcept (result.getObjValAs? String "id")
    check (!id.isEmpty && id.toList.all (fun c => c.isAlphanum || c == '-')) "invalid cell id"
    let topic ← IO.ofExcept (result.getObjValAs? String "topic")
    let some probe := probes.find? (·.topic == topic) | throw (IO.userError "unknown question")
    let thread ← IO.ofExcept (result.getObjValAs? String "threadId")
    let turns ← IO.ofExcept (result.getObjValAs? (Array Json) "turns")
    let cell := output / id
    let exchange ← jsonl (cell / "exchange.jsonl")
    let compacted := exchange.any compactEvent
    let sent := exchange.filterMap fun event =>
      let message := event.getObjValD "message"
      if event.getObjValD "direction" == toJson "client" &&
        message.getObjValD "method" == toJson "turn/start" then some (message.getObjValD "params")
      else none
    let questions := #[probe.prompt.getObjValD "prompt",probe.followup.getObjValD "prompt"]
    check (sent.size == turns.size && sent.size ≤ 2) "unmatched dispatched turn"
    for (params,index) in sent.zipIdx do
      let #[input] ← IO.ofExcept (params.getObjValAs? (Array Json) "input")
        | throw (IO.userError "different user input envelope")
      check (params.getObjValD "model" == toJson "gpt-5.6-luna" &&
        params.getObjValD "effort" == toJson "xhigh" &&
        params.getObjValD "threadId" == toJson thread &&
        questions[index]? == some (input.getObjValD "text")) "provider request differs from the frozen plan"
    let receipts := output / (id ++ "-hooks") / "receipts"
    let paths := (← receipts.readDir).map (·.path)
    let mut known : Array (Array String) := #[#[],#[],#[]]
    let mut graded := #[]
    for (turn,index) in turns.zipIdx do
      let (row,observed) ← gradeTurn trial cell paths thread turn (index+1)
      let promptHooks := exchange.filterMap fun event => do
        let message := event.getObjValD "message"
        let params := message.getObjValD "params"
        let run := params.getObjValD "run"
        guard (message.getObjValD "method" == toJson "hook/completed" &&
          params.getObjValD "threadId" == toJson thread &&
          params.getObjValD "turnId" == turn.getObjValD "turnId" &&
          run.getObjValD "eventName" == toJson "userPromptSubmit")
        return run
      let #[hook] := promptHooks | throw (IO.userError "unmatched prompt hook completion")
      let hookMs ← IO.ofExcept (hook.getObjValAs? Nat "durationMs")
      check (hookMs < 30000 && hook.getObjValD "status" == toJson "completed")
        "prompt hook missed its deadline"
      let previous := if compacted && index > 0 then #[#[],#[],#[]] else known
      known := (previous.zip observed).map fun (before,added) => (before ++ added).toList.eraseDups.toArray
      let retained := (probe.required.zip known).map (fun (required,actual) => required.filter actual.contains)
      graded := graded.push (row.setObjVal! "availableRequired" (toJson retained)
        |>.setObjVal! "promptHookMs" (toJson hookMs))
    IO.println (result
      |>.setObjVal! "required" (toJson probe.required)
      |>.setObjVal! "compactionObserved" (toJson compacted)
      |>.setObjVal! "turns" (toJson graded)).compress

end Eggshell.Research.ComparisonAnswer

def main : List String → IO Unit
  | [trial,output,plan,reports] =>
    Eggshell.Research.ComparisonAnswer.grade (.mk trial) (.mk output) (.mk plan) (.mk reports)
  | _ => throw (IO.userError "GradeAnswer TRIAL ANSWER_OUTPUT FROZEN_QUESTIONS REPORT_JSONL")

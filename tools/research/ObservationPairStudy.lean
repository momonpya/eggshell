import Lean

open Lean System

namespace ObservationPairStudy

private def require (valid : Bool) (message : String) : IO Unit := do
  unless valid do throw (IO.userError message)

private def json (path : FilePath) : IO Json :=
  IO.ofExcept ∘ Json.parse =<< IO.FS.readFile path

private def write (path : FilePath) (value : Json) : IO Unit :=
  IO.FS.writeFile path (value.pretty ++ "\n")

private def field (value : Json) (name : String) : Json :=
  value.getObjValD name

private def contains (text part : String) : Bool :=
  (text.splitOn part).length > 1

private structure Evidence where
  id : String
  original : String
  needles : List String
  deriving ToJson

private def activeLog : Evidence :=
  ⟨"kq71","latch=amber recovery_delay_ms=7179",["latch=amber recovery_delay_ms=7179"]⟩
private def standbyLog : Evidence :=
  ⟨"mf46","latch=cobalt recovery_delay_ms=4631",["latch=cobalt recovery_delay_ms=4631"]⟩
private def originalTicket : Evidence :=
  ⟨"jv73","witness=violet mitigation_window_ns=73101",["witness=violet","73101"]⟩
private def amendedTicket : Evidence :=
  ⟨"hj58","witness=ivory mitigation_window_ns=58653",["witness=ivory","58653"]⟩

private structure Question where
  id : String
  prompt : String
  expected : Evidence
  alternative : Evidence
  deriving ToJson

private def questions : List Question := [
  ⟨"active","In the radio watchdog comparison, what recovery delay and latch were observed in active mode?",
    activeLog,standbyLog⟩,
  ⟨"standby","In the radio watchdog comparison, what recovery delay and latch were observed in standby mode?",
    standbyLog,activeLog⟩,
  ⟨"original","In the freight escalation comparison, what mitigation interval and witness were recorded for the original revision?",
    originalTicket,amendedTicket⟩,
  ⟨"amended","In the freight escalation comparison, what mitigation interval and witness were recorded for the amended revision?",
    amendedTicket,originalTicket⟩]

private structure Run where
  root : FilePath
  process : IO.Process.SpawnArgs

private def Run.command (run : Run) (args : Array String) (input : Option String := none) :
    IO IO.Process.Output :=
  IO.Process.output {run.process with args} input

private def Run.checked (run : Run) (args : Array String) : IO String := do
  let result ← run.command args
  require (result.exitCode == 0) ("command failed: " ++ String.intercalate " " args.toList ++ ": " ++ result.stderr)
  return result.stdout

private def Run.hook (run : Run) (session event : String) (fields : List (String × Json) := [])
    (turn := "first") : IO (String × Nat) := do
  let request := Json.mkObj ([
    ("session_id",toJson session),("turn_id",toJson turn),
    ("cwd",toJson (run.root/"workspace").toString),("hook_event_name",toJson event)] ++ fields)
  let began ← IO.monoMsNow
  let result ← run.command #["codex-hook"] (some request.compress)
  let elapsed := (← IO.monoMsNow)-began
  require (result.exitCode == 0) (event ++ " failed: " ++ result.stderr)
  return (result.stdout,elapsed)

private def Run.start (run : Run) (session prompt : String) : IO Unit := do
  discard <| run.hook session "SessionStart"
  discard <| run.hook session "UserPromptSubmit" [("prompt",toJson prompt)]

private def Run.finish (run : Run) (session conclusion : String) : IO Unit := do
  discard <| run.hook session "Stop" [("last_assistant_message",toJson conclusion)]
  discard <| run.hook session "SessionEnd"

private def Run.record (run : Run) (session tool useId : String) (input : Json)
    (produce : IO Json) : IO Unit := do
  let fields := [("tool_name",toJson tool),("tool_use_id",toJson useId),("tool_input",input)]
  let (pre,_) ← run.hook session "PreToolUse" fields
  let decision := field (field (← IO.ofExcept (Json.parse pre)) "hookSpecificOutput") "permissionDecision"
  require (decision != toJson "deny") "fixture tool unexpectedly acquired previous completion"
  let result ← produce
  discard <| run.hook session "PostToolUse" (fields ++ [("tool_response",result)])

private def serveLog (run : Run) (log : Evidence) : IO Unit := do
  let path := log.id ++ ".log"
  let directory := run.root / "workspace"
  IO.FS.writeFile (directory/path) (log.original ++ "\n")
  run.record "radio-comparison" "functions.exec_command" log.id
    (Json.mkObj [("cmd",toJson ("cat " ++ path))]) do
      let result ← IO.Process.output {cmd := "/bin/cat",args := #[path],cwd := some directory}
      require (result.exitCode == 0 && result.stdout == log.original ++ "\n") "fixture read changed"
      return Json.mkObj [("output",toJson result.stdout),("exit_code",toJson 0)]

private def serveTicket (run : Run) (session : String) (ticket : Evidence) : IO Unit := do
  let input := Json.mkObj [("resource",toJson ticket.id)]
  run.record session "mcp__records__inspect" ticket.id input (pure
    (Json.mkObj [("resource",toJson ticket.id),("original",toJson ticket.original)]))

private def originalPublication (run : Run) : IO Unit := do
  run.start "radio-comparison" "Compare the two captures from the radio watchdog recovery check."
  let map := "Radio watchdog recovery comparison: active=kq71, standby=mf46."
  IO.FS.writeFile (run.root/"workspace"/"capture-map.log") (map ++ "\n")
  run.record "radio-comparison" "functions.exec_command" "lookup-capture"
    (Json.mkObj [("cmd",toJson "cat capture-map.log")]) do
      let original ← IO.Process.output {cmd := "/bin/cat",args := #["capture-map.log"],cwd := run.process.cwd}
      require (original.exitCode == 0) "capture map read failed"
      return Json.mkObj [("output",toJson original.stdout),("exit_code",toJson 0)]
  serveLog run activeLog
  serveLog run standbyLog
  run.finish "radio-comparison" "The radio watchdog comparison measured both active and standby captures."

  run.start "freight-comparison" "Compare the original and amended freight escalation mitigation."
  run.record "freight-comparison" "mcp__records__lookup" "lookup-ticket"
    (Json.mkObj [("case",toJson "freight escalation")]) (pure <| Json.mkObj [
      ("original",toJson originalTicket.id),("amended",toJson amendedTicket.id)])
  serveTicket run "freight-comparison" originalTicket
  serveTicket run "freight-comparison" amendedTicket
  run.finish "freight-comparison" "The freight escalation comparison examined both recorded revisions."

private def distractors : List Evidence :=
  (List.range 12).map fun index =>
    let id := "inventory-" ++ toString index
    let label := "inventory inventory_adj_" ++ toString (84135 + 11*index)
    ⟨id,label,[label]⟩

private def addUnrelated (run : Run) : IO Unit := do
  run.start "stockroom" "Inspect stockroom inventory reconciliation quantities."
  for record in distractors do serveTicket run "stockroom" record
  run.finish "stockroom" "The stockroom quantities were inspected."

private def graphAtoms (graph : Json) : Except String (Array String) := do
  let header ← graph.getArr?
  let some nodes := header[2]? | throw "missing inspected node table"
  return (← nodes.getArr?).filterMap fun row =>
    match row.getArr?.toOption with
    | some #[.str "atom", .str text] => some text
    | _ => none

private def hasEvidence (original : String) (e : Evidence) : Bool :=
  e.needles.all (contains original)

private def committed (run : Run) (expected : List String) : IO Json := do
  let head := run.root/"work.egg"/"head"
  let deadline := (← IO.monoMsNow)+60000
  repeat
    require ((← IO.monoMsNow) < deadline) "original publication did not finish"
    if ← head.pathExists then
      let inspect ← run.command #["inspect-graph",(run.root/"work.egg").toString]
      if inspect.exitCode == 0 then
        let texts ← IO.ofExcept (Json.parse inspect.stdout >>= graphAtoms)
        if expected.all (fun original => texts.any (contains · original)) then
          return ← json head
    IO.sleep 150

private def Run.ready (run : Run) (head : Json) : IO Json := do
  let deadline := (← IO.monoMsNow)+60000
  let mut contentions := 0
  repeat
    let doctor ← IO.ofExcept (Json.parse (← run.checked #["egg","doctor"]))
    let #[db] ← IO.ofExcept ((field doctor "databases").getArr?) |
      throw (IO.userError "expected one prepared project")
    let coverage := field db "coverage"
    if field db "publication" == field (field head "root") "checksum" &&
        field db "state" == toJson "warm" && field db "graphIndex" == toJson true &&
        field db "operationPendingOwners" == toJson 0 && field coverage "missing" == toJson 0 &&
        field coverage "invalid" == toJson 0 then
      return db.setObjVal! "warmContentions" (toJson contentions)
    require ((← IO.monoMsNow) < deadline) "native snapshot is not warm"
    let result ← run.command #["egg","warm","project"]
    if result.exitCode != 0 then
      require (contains result.stderr "DB indexer is busy" ||
        contains result.stderr "synaptic maintenance index advanced before publication") result.stderr
      contentions := contentions+1
      IO.sleep 250

private def receipt (run : Run) (session stdout : String) : IO FilePath := do
  let dirs ← (run.root/"private"/"receipts").readDir
  let mut found := #[]
  for dir in dirs do
    let requestPath := dir.path/"request.json"
    unless ← requestPath.pathExists do continue
    let data := field (← json requestPath) "data"
    if field data "session" == toJson session && field data "event" == toJson "UserPromptSubmit" then
      let published := field (← json (dir.path/"published.json")) "data"
      require (field published "output" == toJson stdout) "native hook stdout differs from publication receipt"
      found := found.push dir.path
  let #[path] := found | throw (IO.userError "expected one native prompt receipt")
  return path

private def readPair (run : Run) (stage : String) (head : Json) (q : Question)
    (repetition : Nat) (candidate : Bool) : IO Json := do
  let arm := if candidate then "candidate" else "control"
  let session := s!"{stage}-{arm}-{repetition}-{q.id}"
  let process := {run.process with env := run.process.env ++ #[
    ("EGGSHELL_STUDY_QUALIFIED_SUPPORT",some (if candidate then "1" else "0"))]}
  let run := {run with process}
  discard <| run.hook session "SessionStart"
  let state ← json (run.root/"private"/"sessions"/session/"state.json")
  require (field state "profile" == toJson "reader") "consultation did not open the read-only profile"
  let (stdout,elapsed) ← run.hook session "UserPromptSubmit" [("prompt",toJson q.prompt)]
  let reply ← IO.ofExcept (Json.parse stdout)
  let body := (field (field reply "hookSpecificOutput") "additionalContext").getStr?.toOption.getD ""
  let entry ← receipt run session stdout
  let evidence := entry/"qualified-support.json"
  let qualified ← evidence.pathExists
  require (qualified == candidate) "native support receipt did not match its experimental arm"
  let review ← if qualified then field (← json evidence) "data" |> pure else pure Json.null
  let publication := field (field head "root") "checksum"
  let windows := field (← json (entry/"window-evidence.json")) "data"
  require (field windows "publications" == Json.arr #[publication]) "prompt read a different committed snapshot"
  let trace := field (field (← json (entry/"search.json")) "data") "trace"
  let synaptic := field (← json (entry/"synaptic-delivery.json")) "data"
  let bundles ← IO.ofExcept ((field synaptic "bundles").getArr?)
  IO.FS.writeFile (run.root/(session ++ ".body.txt")) body
  discard <| run.hook session "SessionEnd"
  return Json.mkObj [
    ("question",toJson q.id),("stage",toJson stage),("elapsedMs",toJson elapsed),
    ("arm",toJson arm),("repetition",toJson repetition),("support",review),
    ("bodyBytes",toJson body.utf8ByteSize),("semantic",field trace "semantic"),
    ("warmRequests",field trace "warmRequests"),("snapshotRoot",publication),
    ("synapticComplete",field synaptic "complete"),("synapticBundles",toJson bundles.size),
    ("synapticBundlesDelivered",toJson (bundles.filter (fun row => field row "bodyDelivered" == toJson true)).size),("requiredDelivered",toJson (hasEvidence body q.expected)),
    ("otherConditionDelivered",toJson (hasEvidence body q.alternative)),
    ("unrelatedDelivered",toJson (distractors.countP (hasEvidence body))),
    ("completeWithinDeadline",toJson (elapsed < 30000 && field trace "semantic" == toJson "completed"))]

private def compare (run : Run) (stage : String) (head : Json) : IO (Array Json) := do
  let mut results := #[]
  for repetition in [1,2] do
    for (q,index) in questions.zipIdx do
      let first := (repetition+index)%2 == 0
      for candidate in [first,!first] do
        results := results.push (← readPair run stage head q repetition candidate)
      -- This fixture opens fresh chats serially. Drain only its isolated managers.
      discard <| run.checked #["codex-daemon","shutdown"]
  return results

def run (exe installation output : String) : IO Unit := do
  let root := FilePath.mk output
  require (root.isAbsolute && !(← root.pathExists)) "new absolute experiment directory required"
  require ((FilePath.mk exe).isAbsolute && (FilePath.mk installation).isAbsolute) "absolute pinned executable and installation required"
  IO.FS.createDir root
  IO.FS.createDir (root/"workspace")
  let config := root/"config.toml"
  let readerConfig := root/"reader.toml"
  let db := root/"work.egg"
  let profiles := "[eggs]\nproject = " ++ (toJson db.toString).compress ++
    "\n[profiles.writer]\nread = [\"project\"]\nwrite = \"project\"\n" ++
    "[profiles.reader]\nread = [\"project\"]\n"
  IO.FS.writeFile config ("default = \"writer\"\n" ++ profiles)
  IO.FS.writeFile readerConfig ("default = \"reader\"\n" ++ profiles)
  let io : Run := ⟨root,{cmd := exe,cwd := some (root/"workspace"),env := #[
    ("EGGSHELL_PREFIX",some installation),("EGGSHELL_DATA_ROOT",some (root/"private").toString),
    ("EGGSHELL_CONFIG",some config.toString),
    ("PLUGIN_ROOT",none),("CODEX_THREAD_ID",none),("CODEX_TURN_ID",none)]}⟩
  let readerEnv := io.process.env.filter (·.1 != "EGGSHELL_CONFIG") ++ #[("EGGSHELL_CONFIG",some readerConfig.toString)]
  let reader := {io with process := {io.process with env := readerEnv}}
  write (root/"plan.json") (Json.mkObj [("questions",toJson questions),("unrelated",toJson distractors)])
  let evidence := [activeLog,standbyLog,originalTicket,amendedTicket]
  let baseOriginals := evidence.map (·.original) ++ [
    "The radio watchdog comparison measured both active and standby captures.",
    "The freight escalation comparison examined both recorded revisions."]
  try
    originalPublication io
    let before ← committed io baseOriginals
    let readyBefore ← io.ready before
    let initial ← compare reader "base" before
    require ((← json (db/"head")) == before) "initial consultation changed its source snapshot"
    addUnrelated io
    let after ← committed io (baseOriginals ++ distractors.map (·.original) ++ ["The stockroom quantities were inspected."])
    let readyAfter ← io.ready after
    let grown ← compare reader "grown" after
    require (after != before && (← json (db/"head")) == after) "grown source changed during consultation"
    write (root/"results.json") (Json.mkObj [
      ("baseHead",before),("grownHead",after),("baseReady",readyBefore),("grownReady",readyAfter),
      ("storedRequired",toJson evidence.length),("storedUnrelated",toJson distractors.length),
      ("results",toJson (initial ++ grown)),("answeringModelCalls",toJson 0)])
  finally
    discard <| io.checked #["codex-daemon","shutdown"]
    discard <| io.checked #["publication-control","shutdown"]

end ObservationPairStudy

def main : List String → IO Unit
  | [exe,installation,out] => ObservationPairStudy.run exe installation out
  | _ => throw (IO.userError "ObservationPairStudy ABSOLUTE-EXE ABSOLUTE-PREFIX NEW-OUTPUT")

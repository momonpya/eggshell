import Lean.Data.Json.Parser
import Lean.Data.Json.FromToJson

open Lean System

namespace Eggshell.Research.ForegroundCompaction

private def check (ok : Bool) (reason : String) : IO Unit :=
  unless ok do throw (IO.userError reason)

private def readJson (path : FilePath) : IO Json :=
  IO.FS.readFile path >>= fun raw => IO.ofExcept (Json.parse raw)

private def stage (receipt : FilePath) (name : String) : IO Json :=
  return (← readJson (receipt / (name ++ ".json"))).getObjValD "data"

private def digest (path : FilePath) : IO String := do
  let result ← IO.Process.output {cmd := "/usr/bin/shasum", args := #["-a","256",path.toString]}
  check (result.exitCode == 0) "could not hash the native hook output"
  let some hash := (result.stdout.splitOn " ").head? | throw (IO.userError "missing SHA-256")
  check (hash.length == 64) "invalid SHA-256"
  return hash

private def waitUntil (reason : String) (condition : IO Bool) : IO Unit := do
  let endTime := (← IO.monoMsNow) + 5000
  repeat
    if ← condition then return
    check ((← IO.monoMsNow) < endTime) reason
    IO.sleep 10

private structure Case where
  installation : FilePath
  workspace : FilePath
  current : FilePath

private def Case.privateDir (test : Case) := test.current / "reader"

private def Case.sessionDir (test : Case) := test.privateDir / "sessions" / "compact-race"

private def Case.process (test : Case) : IO.Process.SpawnArgs := {
  cmd := (test.installation / "libexec" / "eggshell").toString, cwd := some test.workspace,
  env := #[
    ("EGGSHELL_CONFIG",some (test.current / "config.toml").toString),
    ("EGGSHELL_PROFILE",some "work"), ("EGGSHELL_PREFIX",some test.installation.toString),
    ("EGGSHELL_DATA_ROOT",some test.privateDir.toString), ("EGGSHELL_STUDY_SEARCH_CAPACITY",some "1"),
    ("HF_HUB_OFFLINE",some "1"), ("PYTHONDONTWRITEBYTECODE",some "1"),
    ("PLUGIN_ROOT",none), ("CODEX_THREAD_ID",none), ("CODEX_TURN_ID",none)] }

private def receiptFor (test : Case) (event : String) (turn : Option String) : IO (Option FilePath) := do
  let root := test.privateDir / "receipts"
  unless ← root.pathExists do return none
  let mut receipts := #[]
  for entry in ← root.readDir do
    unless ← (entry.path / "request.json").pathExists do continue
    let request ← stage entry.path "request"
    if request.getObjValD "session" == toJson "compact-race" &&
        request.getObjValD "event" == toJson event && request.getObjValD "turn" == toJson turn then
      receipts := receipts.push entry.path
  check (receipts.size ≤ 1) "ambiguous native hook receipt"
  return receipts[0]?

private def findReceipt (test : Case) (event : String) (turn : Option String) : IO FilePath := do
  let some receipt ← receiptFor test event turn | throw (IO.userError s!"missing receipt for {event}")
  return receipt

private structure Reply where
  raw : String
  value : Json
  elapsed : Nat

private def hook (test : Case) (name event : String) (turn : Option String)
    (fields : List (String × Json) := []) : IO Reply := do
  let args := [("session_id",toJson "compact-race"),("hook_event_name",toJson event),
    ("cwd",toJson test.workspace.toString)] ++ (turn.toList.map fun turn => ("turn_id",toJson turn)) ++ fields
  let input := test.current / (name ++ ".request.json")
  let output := test.current / (name ++ ".stdout.json")
  let errors := test.current / (name ++ ".stderr")
  IO.FS.writeFile input (Json.mkObj args).compress
  let started ← IO.monoMsNow
  let result ← IO.Process.output {test.process with cmd := "/bin/sh", args := #[
    "-c", "exec \"$1\" codex-hook < \"$2\" > \"$3\" 2> \"$4\"", "native-hook-check",
    test.process.cmd,input.toString,output.toString,errors.toString]}
  let elapsed := (← IO.monoMsNow) - started
  check (result.exitCode == 0) s!"native {event} failed: {← IO.FS.readFile errors}"
  let raw ← IO.FS.readFile output
  return ⟨raw,← IO.ofExcept (Json.parse raw),elapsed⟩

private def verifyPublished (test : Case) (receipt : FilePath) (reply : Reply) : IO Unit := do
  let published ← stage receipt "published"
  let raw ← IO.ofExcept (published.getObjValAs? String "output")
  let captured := test.current / "published-body"
  IO.FS.writeFile captured raw
  check (published.getObjValD "sha256" == toJson (← digest captured) &&
    published.getObjValD "replyComplete" == toJson true &&
    raw == reply.raw) "receipt and native stdout differ"

private def epoch (test : Case) : IO Nat :=
  readJson (test.sessionDir / "state.json") >>= fun state => IO.ofExcept (state.getObjValAs? Nat "epoch")

private def waitPending (test : Case) (turn : String) (generation : Nat) : IO Unit := do
  let path := test.sessionDir / "pending.json"
  waitUntil "expected turn did not enter its generation" do
    unless ← path.pathExists do return false
    let pending ← readJson path
    let state ← readJson (test.sessionDir / "state.json")
    return pending.getObjValD "turnId" == toJson turn &&
      state.getObjValD "epoch" == toJson generation && state.getObjValD "searchStarted" == toJson true

private def queued (test : Case) (event : String) (turn : String) : IO FilePath := do
  waitUntil "native request did not enter the hook" do
    return (← receiptFor test event (some turn)).isSome
  let receipt ← findReceipt test event (some turn)
  check (!(← (receipt / "published.json").pathExists) &&
    !(← (receipt / "search-capacity.json").pathExists)) "hook was not waiting for a permit"
  return receipt

private inductive Replacement where
  | compact | automatic | newTurn

private def Replacement.label : Replacement → String
  | .compact => "compact-without-continuation"
  | .automatic => "automatic-continuation"
  | .newTurn => "new-turn"

private def scenario (test : Case) (capacity database : FilePath) (prompt : String)
    (replacement : Replacement) : IO Json := do
  IO.FS.createDir test.current
  IO.FS.writeFile (test.current / "config.toml")
    ("default = \"work\"\n[eggs]\nproject = " ++ (toJson database.toString).compress ++
      "\n[profiles.work]\nread = [\"project\"]\nhandoff_chars = 120000\n")
  discard <| hook test "startup" "SessionStart" none [("source",toJson "startup")]
  let firstEpoch ← epoch test
  let slots := test.privateDir / "foreground-search"
  IO.FS.createDirAll slots
  let hold ← IO.asTask (IO.Process.output {cmd := capacity.toString, args := #["hold-all",slots.toString]}) .dedicated
  let waiters ← IO.mkRef (#[] : Array (Task (Except IO.Error Reply)))
  let release := IO.FS.writeFile (slots / "released") ""
  try
    waitUntil "all eight search permits could not be reserved" (slots / "saturated").pathExists
    let original ← IO.asTask
      (hook test "old" "UserPromptSubmit" (some "old") [("prompt",toJson prompt)]) .dedicated
    waiters.modify (·.push original)
    let oldEpoch := firstEpoch + 1
    waitPending test "old" oldEpoch
    let oldReceipt ← queued test "UserPromptSubmit" "old"
    let (newEvent,newTurn,newEpoch,queuedTogether) ← match replacement with
      | .compact => do
        let answer ← hook test "compact" "SessionStart" (some "old") [("source",toJson "compact")]
        check (answer.value == Json.mkObj [] && (← epoch test) == oldEpoch + 1) "compaction did not advance the same turn"
        pure ("UserPromptSubmit","next",oldEpoch + 2,false)
      | .automatic => do
        let answer ← hook test "post-compact" "PostCompact" (some "old") [("trigger",toJson "auto")]
        check (answer.value == Json.mkObj [] && (← epoch test) == oldEpoch + 1) "automatic compaction did not register"
        pure ("SessionStart","old",oldEpoch + 2,true)
      | .newTurn => pure ("UserPromptSubmit","next",oldEpoch + 1,true)
    let fields := if newEvent == "SessionStart" then [("source",toJson "compact")] else [("prompt",toJson prompt)]
    let resumed ← if queuedTogether then do
        let task ← IO.asTask (hook test "replacement" newEvent (some newTurn) fields) .dedicated
        waiters.modify (·.push task)
        waitPending test newTurn newEpoch
        discard <| queued test newEvent newTurn
        pure (some task)
      else pure none
    check (!(← (oldReceipt / "published.json").pathExists)) "old hook ended before the interleaving"
    release
    let held ← IO.ofExcept (← IO.wait hold)
    check (held.exitCode == 0) "search permits expired before the interleaving"
    let old ← IO.ofExcept (← IO.wait original)
    verifyPublished test oldReceipt old
    let admission ← stage oldReceipt "search-capacity"
    check (admission.getObjValD "disposition" == toJson "superseded" &&
      admission.getObjValD "requestedEpoch" == toJson oldEpoch &&
      old.value == Json.mkObj [] && !(← (oldReceipt / "search.json").pathExists) &&
      !(← (oldReceipt / "ack.json").pathExists))
      "pre-compaction request admitted work or published a result"
    let new ← if let some task := resumed then IO.ofExcept (← IO.wait task)
      else hook test "replacement" newEvent (some newTurn) fields
    let newReceipt ← findReceipt test newEvent (some newTurn)
    verifyPublished test newReceipt new
    let newAdmission ← stage newReceipt "search-capacity"
    let search ← stage newReceipt "search"
    let ack ← stage newReceipt "ack"
    let context := (new.value.getObjValD "hookSpecificOutput").getObjValD "additionalContext"
    let text ← IO.ofExcept (fromJson? (α := String) context)
    let body := test.current / "replacement-context"
    IO.FS.writeFile body text
    check (newAdmission.getObjValD "disposition" == toJson "admitted" &&
      newAdmission.getObjValD "requestedEpoch" == toJson newEpoch &&
      search.getObjValD "epoch" == toJson newEpoch &&
      search.getObjValD "disposition" == toJson "offered" &&
      ack.getObjValD "offerAccepted" == toJson true &&
      (search.getObjValD "trace").getObjValD "semantic" == toJson "completed" &&
      !text.isEmpty && new.elapsed < 30000) "valid successor did not deliver within the hook budget"
    return Json.mkObj [("case",toJson replacement.label),("oldEpoch",toJson oldEpoch),
      ("newEpoch",toJson newEpoch),("oldAdmission",admission),("oldElapsedMs",toJson old.elapsed),
      ("oldSearchStarted",toJson false),("oldBodyBytes",toJson (0 : Nat)),
      ("newAdmission",newAdmission),("newSearch",search),("newElapsedMs",toJson new.elapsed),
      ("newBodySha256",toJson (← digest body)),("newBodyBytes",toJson text.utf8ByteSize),
      ("nativeReceiptVerified",toJson true),("oldAcknowledged",toJson false),
      ("newAcknowledged",toJson true)]
  finally
    release
    discard <| IO.wait hold
    for task in ← waiters.get do discard <| IO.wait task
    let result ← IO.Process.output {test.process with args := #["codex-daemon","shutdown"]}
    check (result.exitCode == 0) "could not close the native study session"

def run (installation workspace database capacity root question output : FilePath) : IO Unit := do
  check (!(← root.pathExists)) "use a fresh native replay directory"
  IO.FS.createDir root
  let prompt ← IO.FS.readFile question
  check (!prompt.trimAscii.toString.isEmpty) "empty frozen prompt"
  let cases ← #[Replacement.compact,.automatic,.newTurn].mapM fun replacement =>
    scenario ⟨installation,workspace,root / replacement.label⟩ capacity database prompt replacement
  IO.FS.writeFile output (Json.mkObj [("cases",toJson cases),
    ("questionSha256",toJson (← digest question)),("answerModelCalls",toJson (0 : Nat))]).compress

end Eggshell.Research.ForegroundCompaction

def main : List String → IO Unit
  | [installation,workspace,database,capacity,root,question,output] =>
    Eggshell.Research.ForegroundCompaction.run (.mk installation) (.mk workspace) (.mk database)
      (.mk capacity) (.mk root) (.mk question) (.mk output)
  | _ => throw (IO.userError "CompactionCheck PREFIX WORKSPACE DATABASE CAPACITY FRESH_ROOT QUESTION OUTPUT")

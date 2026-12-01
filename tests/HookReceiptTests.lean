module

public import Eggshell.Daemon
public import Eggshell.SearchProvider

@[expose] public section
open Lean Eggshell Eggshell.Plugin

def require (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def object (path : System.FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile path))

def classificationTests : IO Unit := do
  for (wire, status) in [
      (none, "rpc-deadline"), (some "bad JSON", "rpc-invalid-json"),
      (some "{}", "output-missing"), (some "{\"error\":\"failed\"}", "rpc-error"),
      (some "{\"output\":\"[]\"}", "output-invalid-json"),
      (some "{\"output\":\"not JSON\"}", "output-invalid-json"),
      (some "{\"output\":\"{}\"}", "quiet"),
      (some "{\"output\":\"{\\\"systemMessage\\\":\\\"notice\\\"}\"}", "output")] do
    require (HookReceipt.replyStatus wire == status) s!"incorrect diagnosis: {status}"
  IO.println "PASS reply diagnoses: absent RPC, malformed RPC, missing output, error, malformed output, quiet and context"

structure Fixture where
  root : System.FilePath
  binary : System.FilePath

def Fixture.env (f : Fixture) : Array (String × Option String) := #[
  ("EGGSHELL_DATA_ROOT", some (f.root / "data").toString),
  ("EGGSHELL_CONFIG", some (f.root / "config.toml").toString),
  ("EGGSHELL_PREFIX", some (f.root / "runtime").toString),
  ("PLUGIN_ROOT", none), ("CODEX_THREAD_ID", none)]

def Fixture.input (f : Fixture) (event session : String)
    (fields : List (String × Json) := []) : Json :=
  Json.mkObj ([("session_id", toJson session), ("turn_id", toJson "turn"),
    ("hook_event_name", toJson event), ("cwd", toJson f.root.toString)] ++ fields)

def Fixture.hook (f : Fixture) (event session : String)
    (fields : List (String × Json) := []) : IO IO.Process.Output :=
  IO.Process.output {
    cmd := f.binary.toString
    args := #["codex-hook"]
    cwd := some f.root
    env := f.env } (some (f.input event session fields).compress)

def Fixture.receipts (f : Fixture) (session : String) : IO (List System.FilePath) := do
  let path := f.root / "data" / "sessions" / session / "receipts"
  pure ((← path.readDir).toList.map (·.path))

def Fixture.onlyReceipt (f : Fixture) (session : String) : IO System.FilePath := do
  match ← f.receipts session with
  | [path] => pure path
  | paths => throw (IO.userError s!"expected one receipt, got {paths.length}")

def awaitFile (path : System.FilePath) : IO Unit := do
  for _ in [0:400] do
    if ← path.pathExists then return
    IO.sleep 10
  throw (IO.userError s!"fixture did not reach {path}")

def cacheTests (f : Fixture) : IO Unit := do
  let counts ← IO.mkRef ({} : SearchProvider.CacheStats)
  let options : SearchProvider.Options := {
    cache := f.root / "cache", models := f.root / "models", metrics := some counts }
  let text := "original clock evidence"
  require ((← SearchProvider.readVector options text).isNone) "cold cache was a hit"
  SearchProvider.saveVector options text (toJson ([1, 0] : List Nat))
  require ((← SearchProvider.readVector options text).isSome) "warm cache missed"
  let window := Persistence.Store.windowKey text
  let _ ← SearchProvider.indexedVectors options [window]
  let path := options.cache / "vectors" / (SearchProvider.cacheKey options.model text ++ ".json")
  IO.FS.writeFile path "broken record"
  require ((← SearchProvider.readVector options text).isNone) "corrupt cache was a hit"
  let rejected ← try
    let _ ← SearchProvider.indexedVectors options [window]
    pure false
    catch _ => pure true
  require rejected "corrupt indexed vector accepted"
  let counts ← counts.get
  require (counts.hits == 2 && counts.misses == 3 && counts.encoded == 0) "cache denominators are incorrect"
  IO.FS.writeFile (f.root / "cache-counts.json") (toJson counts).pretty
  IO.println "PASS cache lookup accounting: 2 hits, 3 misses, corruption counted as a miss"

def semanticTests (f : Fixture) : IO Unit := do
  let _ ← f.hook "SessionStart" "seed"
  let _ ← f.hook "UserPromptSubmit" "seed" [("prompt", toJson "Inspect the clock implementation")]
  let _ ← f.hook "PostToolUse" "seed" [
    ("tool_name", toJson "Bash"), ("tool_use_id", toJson "clock-read"),
    ("tool_input", Json.mkObj [("command", toJson "cat clock.c")]),
    ("tool_response", Json.mkObj [("output", toJson "CLOCK_OBSERVATION: the clock returns monotonic ticks")])]
  let _ ← f.hook "Stop" "seed" [("last_assistant_message", toJson "The clock uses monotonic ticks")]
  let mut saved := false
  for _ in [0:500] do
    let graph ← try Persistence.loadExisting? (f.root / "work.egg") catch _ => pure none
    if graph.any (fun graph => (Persistence.encode graph).toOption.any (·.contains "CLOCK_OBSERVATION")) then
      saved := true
      break
    IO.sleep 10
  require saved "seed was not published"
  let original ← IO.FS.readFile (f.root / "config.toml")
  let command := toJson [f.binary.toString, "search-provider", "--mode", "lexical",
    "--cache", (f.root / "cache").toString, "--model-cache", (f.root / "models").toString]
  IO.FS.writeFile (f.root / "config.toml")
    (original.replace "semantic_matcher = false" ("semantic_matcher = " ++ command.compress))
  let result ← f.hook "UserPromptSubmit" "semantic" [("prompt", toJson "What did we find about the clock?")]
  require (result.exitCode == 0) result.stderr
  let receipt ← f.onlyReceipt "semantic"
  require (← (receipt / "worker-result.json").pathExists) "worker correlation missing"
  let mut observed := 0
  let mut provider := 0
  for entry in ← receipt.readDir do
    if entry.fileName.startsWith "semantic-" then
      let record ← object entry.path
      if entry.fileName.endsWith "-finished.json" then
        require (record.getObjValD "status" == toJson "success") "semantic exchange did not succeed"
        observed := observed + 1
      if entry.fileName.endsWith "-provider.json" then
        require (record.getObjValD "hit_rate" == .null) "unread vectors acquired a hit rate"
        provider := provider + 1
  require (observed > 0 && provider == observed) "semantic/provider calls are not correlated"
  require (← (receipt / "source-validation-finished.json").pathExists) "freshness validation was not timed"
  IO.FS.writeFile (f.root / "config.toml") original
  IO.println s!"PASS native semantic pipeline: {observed} observed provider calls, no embedding model or LLM"

/-- Reproduce actual absent stdout with an external host terminating its hook
while a provider is outstanding. This diagnoses that injected condition; it
does not identify the cause of an earlier user-observed Codex failure. -/
def missingOutputTest (f : Fixture) : IO Unit := do
  let original ← IO.FS.readFile (f.root / "config.toml")
  let marker := f.root / "hung-provider.json"
  let command := toJson [(← IO.appPath).toString, "hung-provider", marker.toString]
  IO.FS.writeFile (f.root / "config.toml")
    (original.replace "semantic_matcher = false" ("semantic_matcher = " ++ command.compress))
  let child ← IO.Process.spawn {
    cmd := f.binary.toString
    args := #["codex-hook"]
    stdin := .piped
    stdout := .piped
    stderr := .piped
    cwd := some f.root
    env := f.env }
  child.stdin.putStr (f.input "UserPromptSubmit" "killed-client"
    [("prompt", toJson "What did we find about the clock?")]).compress
  child.stdin.flush
  let (_, child) ← child.takeStdin
  try
    awaitFile marker
    let receipt ← f.onlyReceipt "killed-client"
    require (← (receipt / "rpc-started.json").pathExists) "client never entered RPC"
    require (← (receipt / "manager-dispatch-started.json").pathExists) "manager never received request"
    child.kill
    let exit ← child.wait
    let output ← child.stdout.readToEnd
    require (exit != 0 && output.isEmpty) "hook did not reproduce missing stdout"
    require (!(← (receipt / "stdout-flushed.json").pathExists)) "killed client recorded a stdout flush"
    require (!(← (receipt / "ack-started.json").pathExists)) "killed client acknowledged delivery"
    writeJson (receipt / "injected-termination.json") (Json.mkObj [
      ("cause", toJson "test host killed client during provider wait"),
      ("exit", toJson exit.toNat), ("stdout", toJson output)])
    let state ← object (f.root / "data" / "sessions" / "killed-client" / "state.json")
    require (state.getObjValD "lastHandoff" == toJson "") "unflushed work became acknowledged"
  finally
    try child.kill catch _ => pure ()
    try
      let _ ← child.wait
      pure ()
    catch _ => pure ()
    IO.FS.writeFile (f.root / "config.toml") original
    let _ ← f.hook "Interrupt" "killed-client"
    pure ()
  IO.println "PASS missing-output injection: client killed during provider wait, empty stdout, no false acknowledgement"

def processTests (f : Fixture) : IO Unit := do
  let quiet ← f.hook "Interrupt" "quiet"
  require (quiet.exitCode == 0 && quiet.stdout.trimAscii.toString == "{}") "quiet output changed"
  let receipt ← f.onlyReceipt "quiet"
  let reply ← object (receipt / "rpc-reply.json")
  require (reply.getObjValD "status" == toJson "quiet") "quiet hook was marked missing"
  let flushed ← object (receipt / "stdout-flushed.json")
  require (flushed.getObjValD "output" == toJson "{}") "delivered body absent"
  require (flushed.getObjValD "output_sha256" == toJson (Sha256.hex "{}".toUTF8)) "output digest differs"
  for stage in ["received", "terminal-journal-started", "terminal-journal-finished",
      "manager-dispatch-started", "manager-dispatch-finished", "rpc-started", "rpc-finished",
      "stdout-flushed", "ack-skipped", "finished"] do
    let record ← object (receipt / (stage ++ ".json"))
    require (record.getObjValD "request" == reply.getObjValD "request") "stage correlation changed"
  let previous ← IO.FS.readFile (f.root / "config.toml")
  IO.FS.writeFile (f.root / "config.toml") "invalid configuration"
  let failed ← f.hook "UserPromptSubmit" "manager-error" [("prompt", toJson "inspect clock")]
  IO.FS.writeFile (f.root / "config.toml") previous
  require (failed.exitCode == 0 && failed.stdout.trimAscii.toString ==
    Daemon.incompleteHook "UserPromptSubmit") "RPC error lost its pending notice"
  let receipt ← f.onlyReceipt "manager-error"
  require ((← object (receipt / "rpc-reply.json")).getObjValD "status" == toJson "rpc-error")
    "RPC error was collapsed into missing output"
  require (← (receipt / "manager-dispatch-failed.json").pathExists) "manager failure stage absent"
  require (!(← (receipt / "ack-started.json").pathExists)) "failed delivery acknowledged"
  -- A durable native result conflicts with the same id and different bytes.
  -- This fails in the client journal, before the RPC, without losing the first result.
  let fields := [("tool_name", toJson "Bash"), ("tool_use_id", toJson "same-call"),
    ("tool_input", Json.mkObj [("command", toJson "cat clock.c")])]
  let first ← f.hook "PostToolUse" "journal-error" (fields ++ [("tool_response", toJson "first")])
  require (first.exitCode == 0) "initial journal failed"
  let failed ← f.hook "PostToolUse" "journal-error" (fields ++ [("tool_response", toJson "changed")])
  require (failed.stdout.trimAscii.toString == Daemon.incompleteHook "PostToolUse") "journal failure became quiet"
  let mut found := false
  for receipt in ← f.receipts "journal-error" do
    if ← (receipt / "terminal-journal-failed.json").pathExists then
      found := true
      require (!(← (receipt / "rpc-started.json").pathExists)) "journal error falsely entered RPC"
      require (← (receipt / "stdout-flushed.json").pathExists) "journal error lost stdout receipt"
  require found "journal failure not diagnosed"
  IO.println "PASS real hooks: correlated stages, exact quiet bytes, RPC error and pre-RPC journal failure"

def shutdownFixture (f : Fixture) : IO Unit := do
  let result ← IO.Process.output {cmd := f.binary.toString, args := #["codex-daemon", "shutdown"], env := f.env}
  require (result.exitCode == 0) s!"fixture shutdown failed: {result.stderr}"

def main (args : List String) : IO UInt32 := do
  if let ["hung-provider", marker] := args then
    let _ ← (← IO.getStdin).getLine
    IO.FS.writeFile (.mk marker) (Json.mkObj [("pid", toJson (← IO.Process.getPID).toNat)]).compress
    IO.sleep 60000
    return 0
  require args.isEmpty "invalid test command"
  classificationTests
  let root := (← IO.currentDir) / ".lake" / "phase0" / s!"receipt-tests-{← IO.monoNanosNow}"
  IO.FS.createDirAll root
  let f : Fixture := ⟨root, ← IO.FS.realPath ".lake/build/bin/eggshell"⟩
  IO.FS.writeFile (root / "config.toml")
    "semantic_matcher = false\ndefault = \"work\"\n[eggs]\nproject = \"work.egg\"\n[profiles.work]\nread = [\"project\"]\nwrite = \"project\"\n"
  try
    processTests f
    cacheTests f
    semanticTests f
    missingOutputTest f
  finally shutdownFixture f
  IO.println s!"Evidence retained: {root}"
  pure 0

module

public import Eggshell.Sha256
public import Lean.Data.Json.FromToJson
public import Lean.Data.Json.Parser

@[expose] public section
open Lean

structure TaskUsage where
  input_tokens : Nat
  output_tokens : Nat
  cached_input_tokens : Nat
  deriving FromJson

def quote (value : String) : String := "'" ++ value.replace "'" "'\\''" ++ "'"

def jsonFile (path : System.FilePath) (json : Json) : IO Unit :=
  IO.FS.writeFile path (json.pretty ++ "\n")

def queued (root : System.FilePath) : IO Nat := do
  let sessions := root / "sessions"
  if !(← sessions.pathExists) then return 0
  let mut count := 0
  for session in ← sessions.readDir do
    for name in ["deferred", "checkpoints", "indexes"] do
      let directory := session.path / name
      if ← directory.pathExists then
        for entry in ← directory.readDir do
          if entry.fileName.endsWith ".json" then count := count + 1
  pure count

/-- A reproducible native trial: same question/source/model/reasoning/renderer;
only the numerical provider changes. No credentials are copied or printed. -/
def main (args : List String) : IO UInt32 := do
  let [cli, binary, hook, source, runDir, database, provider, promptFile, cache] := args |
    throw (IO.userError "expected cli binary hook source run database provider prompt cache")
  let preflightOnly := cli == "--preflight-only"
  let cwd ← IO.currentDir
  let absolute := fun (path : String) =>
    let file := System.FilePath.mk path
    (if file.isAbsolute then file else cwd / file).normalize.toString
  let cli := absolute cli
  let binary := absolute binary
  let hook := absolute hook
  let source := absolute source
  let runDir := absolute runDir
  let database := absolute database
  let promptFile := absolute promptFile
  let cache := absolute cache
  let provider := if provider == "current" then provider else absolute provider
  let run := System.FilePath.mk runDir
  if ← run.pathExists then throw (IO.userError "trial directory already exists")
  IO.FS.createDirAll run
  let data := run / "plugin-data"
  let config := run / "eggshell.toml"
  let command := (if provider == "current" then [binary, "search-provider"] else [provider]) ++
    ["--cache", cache, "--model-cache", "/Users/ovm/.local/share/eggshell/minilm/models",
      "--top-k", "8", "--threshold", "0.38", "--trace", (run / "semantic.jsonl").toString]
  let quoted := fun value => (Json.str value).compress
  IO.FS.writeFile config ("default = \"work\"\nsemantic_matcher = " ++ (toJson command).compress ++
    "\n[eggs]\nwork = " ++ quoted database ++
    "\n[profiles.work]\nread = [\"work\"]\nwrite = \"work\"\nhandoff_chars = 120000\n")
  let environment := #[("EGGSHELL_CONFIG", some config.toString),
    ("EGGSHELL_DATA_ROOT", some data.toString), ("HF_HUB_OFFLINE", some "1")]
  let preflight ← IO.Process.output {
    cmd := binary
    args := #["egg", "doctor"]
    cwd := some (.mk source)
    env := environment }
  IO.FS.writeFile (run / "preflight.txt") (preflight.stdout ++ preflight.stderr)
  let ready ← IO.ofExcept (Json.parse preflight.stdout)
  unless preflight.exitCode == 0 && ready.getObjValD "configuration" == .str "ready" &&
      ready.getObjValD "memory" == .str "read/write" &&
      ready.getObjValD "profile" == .str "work" do
    throw (IO.userError "memory configuration failed preflight; no model was started")
  if preflightOnly then
    IO.println "PASS: absolute paths and read/write memory configuration; no model started"
    return 0
  let hookCommand := String.intercalate " " ([hook, binary, runDir].map quote)
  let handler := "[{hooks=[{type=\"command\",command=" ++ quoted hookCommand ++
    ",timeout=30,additionalContextLimit=0}]}]"
  let hooks := ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse",
    "PostCompact", "Stop", "SessionEnd"].flatMap fun event =>
      ["-c", "hooks." ++ event ++ "=" ++ handler]
  let disabled := ["multi_agent", "multi_agent_v2", "plugins", "remote_plugin", "memories",
    "apps", "chronicle", "image_generation", "browser_use", "computer_use",
    "workspace_dependencies", "skill_search", "tool_suggest"].flatMap fun feature =>
      ["--disable", feature]
  let arguments := ["exec", "--json", "--ephemeral", "--ignore-user-config", "--ignore-rules",
    "--dangerously-bypass-hook-trust", "--skip-git-repo-check", "--sandbox", "read-only",
    "--cd", source, "-m", "gpt-6-luna", "-c", "model_reasoning_effort=\"xhigh\"",
    "-c", "web_search=\"disabled\"", "-c", "approval_policy=\"never\"", "--enable", "hooks",
    "--output-last-message", (run / "answer.txt").toString] ++ disabled ++ hooks ++ ["-"]
  let prompt ← IO.FS.readFile (.mk promptFile)
  IO.FS.writeFile (run / "prompt.txt") prompt
  let head := System.FilePath.mk database / "head"
  let before ← if ← head.pathExists then IO.FS.readFile head else pure ""
  IO.FS.writeFile (run / "head-before.json") before
  jsonFile (run / "invocation.json") (Json.mkObj [
    ("cli", .str cli), ("arguments", toJson arguments), ("provider", toJson command),
    ("source", .str source), ("model", .str "gpt-6-luna"), ("reasoning", .str "xhigh"),
    ("ephemeral", toJson true), ("prompt_sha256", .str (Eggshell.Sha256.hex prompt.toUTF8)),
    ("head_sha256", .str (Eggshell.Sha256.hex before.toUTF8))])
  IO.println s!"START native gpt-6-luna xhigh: {runDir}"
  let started ← IO.monoMsNow
  let child ← IO.Process.spawn {
    cmd := cli, args := arguments.toArray, cwd := some (.mk source),
    env := environment, stdin := .piped, stdout := .piped, stderr := .piped }
  child.stdin.putStr prompt
  child.stdin.flush
  let (_, child) ← child.takeStdin
  let stderr ← IO.asTask child.stderr.readToEnd .dedicated
  let events ← IO.FS.Handle.mk (run / "events.jsonl") .write
  let mut inputs := 0
  let mut outputs := 0
  let mut cached := 0
  let mut receipts := 0
  let mut known := true
  repeat
    let line ← child.stdout.getLine
    if line.isEmpty then break
    events.putStr line
    events.flush
    if let .ok event := Json.parse line then
      if event.getObjValD "type" == .str "turn.completed" ||
          event.getObjValD "type" == .str "turn.failed" then
        let usage := event.getObjValD "usage"
        match (fromJson? usage : Except String TaskUsage) with
        | .ok usage =>
            inputs := inputs + usage.input_tokens
            outputs := outputs + usage.output_tokens
            cached := cached + usage.cached_input_tokens
            receipts := receipts + 1
        | .error _ => known := false
  let status ← child.wait
  IO.FS.writeFile (run / "stderr.txt") (← IO.ofExcept (← IO.wait stderr))
  let elapsed := (← IO.monoMsNow) - started
  let mut stable := 0
  let mut remaining := 0
  if status == 0 && receipts > 0 && known then
    for _ in [:1200] do
      remaining ← queued data
      if remaining == 0 && (← head.pathExists) then stable := stable + 1 else stable := 0
      if stable ≥ 10 then break
      IO.sleep 100
  let after ← if ← head.pathExists then IO.FS.readFile head else pure ""
  IO.FS.writeFile (run / "head-after.json") after
  let receipt := Json.mkObj [
    ("exit", toJson status.toNat), ("token_usage_known", toJson (known && decide (receipts > 0))),
    ("input_tokens", if known && receipts > 0 then toJson inputs else .null),
    ("output_tokens", if known && receipts > 0 then toJson outputs else .null),
    ("cached_input_tokens", if known && receipts > 0 then toJson cached else .null),
    ("total_tokens", if known && receipts > 0 then toJson (inputs + outputs) else .null),
    ("usage_receipts", toJson receipts), ("elapsed_ms", toJson elapsed),
    ("queued", toJson remaining), ("published", toJson (!after.isEmpty)),
    ("complete", toJson (status == 0 && known && receipts > 0 && !after.isEmpty && remaining == 0))]
  jsonFile (run / "receipt.json") receipt
  IO.println receipt.compress
  pure (if status == 0 && known && receipts > 0 && !after.isEmpty && remaining == 0 then 0 else 1)

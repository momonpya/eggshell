import Eggshell.Install
import tools.research.StudyTransport
import tools.research.StudyAccounting

open Lean System Eggshell Eggshell.Research

private def check (ok : Bool) (msg : String) : IO Unit := unless ok do throw (IO.userError msg)
private def model := "gpt-5.6-luna"
private def llvm := "6dfe1677ab8dffbc6ec13d53a1e0215d75147689"

private def command (cmd : String) (args : Array String) (cwd : FilePath) : IO String := do
  let r ← IO.Process.output {cmd,args,cwd := some cwd}
  check (r.exitCode == 0) s!"{cmd} failed: {r.stderr}"
  return r.stdout

private def install (root : FilePath) : IO Unit := do
  let prefixDir := root / "prefix"
  let layout := Install.Layout.at prefixDir
  check (← layout.executable.pathExists) "place the frozen executable under prefix/libexec/eggshell"
  check (!(← layout.plugin.pathExists)) "plugin already exists"
  for dir in [".codex-plugin","bin","hooks"] do IO.FS.createDirAll (layout.plugin / dir)
  IO.FS.writeFile (layout.plugin / ".codex-plugin/plugin.json") Install.pluginManifest
  IO.FS.writeFile (layout.plugin / "hooks/hooks.json") Install.hooksManifest
  for name in ["egg","eggshelld"] do
    Install.writeExecutable (layout.plugin / "bin" / name) (Install.pluginLauncher prefixDir)
  discard <| Install.updateMarketplace layout.marketplace true

private def settings (root source : FilePath) (output : String) : IO StudyTransport.Settings := do
  let some cli ← IO.getEnv "EGGSHELL_STUDY_CLI" | throw (IO.userError "set EGGSHELL_STUDY_CLI")
  let gitHead ← command "git" #["rev-parse","HEAD"] source
  check (gitHead.trimAscii.toString == llvm && (← command "git" #["status","--porcelain"] source).isEmpty)
    "LLVM checkout differs from the clean pinned source"
  return {
    command := #[cli,"--strict-config","-c","features.remote_plugin=false","app-server","--listen","stdio://"]
    cwd := source.toString, output := (root / output).toString, timeoutMs := 900000
    responseBytes := 32*1024*1024, transcriptBytes := 256*1024*1024
    environment := #[("CODEX_HOME", some (root / "account").toString),
      ("TMPDIR", some (root / "tmp").toString),("EGGSHELL_DATA_ROOT",some (root / "private").toString),
      ("EGGSHELL_CONFIG",some (root / "config.toml").toString),("EGGSHELL_PREFIX",some (root / "prefix").toString),
      ("EGGSHELL_PROFILE",some "work"),("CODEX_THREAD_ID",none),("CODEX_TURN_ID",none),("PLUGIN_ROOT",none),
      ("HF_HUB_OFFLINE",some "1"),("OMP_NUM_THREADS",some "1"),("OPENBLAS_NUM_THREADS",some "1"),
      ("VECLIB_MAXIMUM_THREADS",some "1")] }

private def hooks (root : FilePath) (reply : Json) (trusted : Bool) : IO String := do
  let mut config := ""
  let mut seen := #[]
  for group in ← IO.ofExcept (reply.getObjValAs? (Array Json) "data") do
    for field in ["errors","warnings"] do
      check ((group.getObjValAs? (Array Json) field).toOption.any (·.isEmpty)) "hook discovery error"
    for hook in ← IO.ofExcept (group.getObjValAs? (Array Json) "hooks") do
      let path ← IO.FS.realPath (.mk (← IO.ofExcept (hook.getObjValAs? String "sourcePath")))
      check (path.toString.startsWith ((root / "account").toString ++ "/") &&
        (← IO.FS.readFile path) == Install.hooksManifest) "unexpected hook source"
      let plugin := path.parent.get!.parent.get!
      for exe in ["egg","eggshelld"] do
        check ((← IO.FS.readFile (plugin / "bin" / exe)) == Install.pluginLauncher (root / "prefix"))
          "hook launcher differs from frozen runtime"
      let key ← IO.ofExcept (hook.getObjValAs? String "key")
      let digest ← IO.ofExcept (hook.getObjValAs? String "currentHash")
      check (!seen.contains key && !digest.isEmpty) "ambiguous hook"
      seen := seen.push key
      if trusted then
        check (hook.getObjValD "enabled" == toJson true &&
          hook.getObjValD "trustStatus" == toJson "trusted") "hook is disabled or untrusted"
      config := config ++ "\n[hooks.state." ++ (toJson key).compress ++ "]\nenabled = true\ntrusted_hash = " ++
        (toJson digest).compress ++ "\n"
  check (seen.size == 8) s!"expected eight registered hooks, observed {seen.size}"
  return config

private def trust (root source : FilePath) : IO Unit := do
  let inspect ← settings root source "discovery"
  StudyTransport.probe inspect
  let j ← IO.ofExcept (Json.parse (← IO.FS.readFile (root / "discovery/hooks.json")))
  let addition ← hooks root j false
  let file ← IO.FS.Handle.mk (root / "account/config.toml") .append
  file.putStr addition
  file.flush

private def admit (root source : FilePath) (generate : Bool) : IO Unit := do
  let setup ← settings root source (if generate then "seed-run" else "admission")
  let prompt ← IO.FS.readFile (root / "questions/0.txt")
  let fixed := prompt.replace source.toString "<LLVM_SOURCE>"
  check (prompt.contains source.toString && Sha256.hex fixed.toUTF8 ==
    "3537c1f54ef7bd559390c6ebac5f150e0bd560af786b582db5366055d9861a51") "seed prompt differs"
  let db := root / "work.egg"
  let snapshot ← Persistence.withLock db (Persistence.ensureSnapshot db)
  let graph ← Persistence.Store.materialize snapshot
  check (graph.values.isEmpty && graph.unions.isEmpty) "seed needs an empty project DB"
  StudyTransport.withClient .generate setup fun client => do
    let _ ← StudyTransport.handshake client "0.145.0"
    discard <| hooks root (← StudyTransport.request client (.read .hooks)
      (Json.mkObj [("cwds",toJson #[setup.cwd])])) true
    let thread ← StudyTransport.request client (.run .threadStart) (Json.mkObj [
      ("cwd",toJson setup.cwd),("model",toJson model),("sandbox",toJson "read-only"),("approvalPolicy",toJson "never"),
      ("ephemeral",toJson true),("allowProviderModelFallback",toJson false)])
    IO.FS.writeFile (.mk setup.output / "thread.json") thread.compress
    let sandbox := thread.getObjValD "sandbox"
    check (sandbox.getObjValD "type" == toJson "readOnly" && sandbox.getObjValD "networkAccess" == toJson false &&
      thread.getObjValD "model" == toJson model && thread.getObjValD "reasoningEffort" == toJson "xhigh" &&
      thread.getObjValD "modelProvider" == toJson "openai" && thread.getObjValD "instructionSources" == Json.arr #[])
      "actual thread model, effort, provider or project instructions differ"
    let threadId ← IO.ofExcept (thread.getObjVal? "thread" >>= (·.getObjValAs? String "id"))
    if generate then
      let turn ← StudyTransport.request client (.run .turnStart) (Json.mkObj [
        ("threadId",toJson threadId),("model",toJson model),("effort",toJson "xhigh"),
        ("input",toJson #[Json.mkObj [("type",toJson "text"),("text",toJson prompt)]])])
      let turnId ← IO.ofExcept (turn.getObjVal? "turn" >>= (·.getObjValAs? String "id"))
      let scope : StudyAccounting.Scope := ⟨threadId,turnId,Sha256.hex ByteArray.empty⟩
      let observed ← IO.mkRef false
      let watch := fun (message : Json) => do
        let p := message.getObjValD "params"
        unless p.getObjValD "threadId" == toJson threadId && p.getObjValD "turnId" == toJson turnId do return
        if message.getObjValD "method" == toJson "hook/completed" &&
            (p.getObjValD "run").getObjValD "eventName" == toJson "userPromptSubmit" then observed.set true
        if message.getObjValD "method" == toJson "thread/tokenUsage/updated" then
          let usage ← IO.ofExcept (StudyAccounting.usage ((p.getObjValD "tokenUsage").getObjValD "total"))
          if usage.inclusive ≥ 5000000 then
            discard <| StudyTransport.request client (.run .interrupt)
              (Json.mkObj [("threadId",toJson threadId),("turnId",toJson turnId)])
            throw (IO.userError "observed seed token budget reached")
      try
        discard <| StudyTransport.waitNotification client "turn/completed" (fun p =>
          p.getObjValD "threadId" == toJson threadId && (p.getObjValD "turn").getObjValD "id" == toJson turnId) watch
      finally
        let state ← StudyAccounting.replay scope (.mk setup.output / "exchange.jsonl")
        let summary := StudyAccounting.acquisitionReport scope state .seed (← observed.get)
        IO.FS.writeFile (.mk setup.output / "usage.json") summary.compress
        if let some answer := state.answer then IO.FS.writeFile (.mk setup.output / "answer.txt") answer
      let state ← StudyAccounting.replay scope (.mk setup.output / "exchange.jsonl")
      check (StudyAccounting.acquisitionAccepted .seed (← observed.get) state)
        "seed turn or empty-context check failed; retain all observed usage"
      let keep ← IO.Process.output {
        cmd := (root / "prefix/libexec/eggshell").toString, args := #["egg","keep"], cwd := some source
        env := setup.environment.filter (fun v => v.1 != "CODEX_THREAD_ID") ++ #[("CODEX_THREAD_ID",some threadId)] }
      check (keep.exitCode == 0) s!"preserve seed for publication audit: {keep.stderr}"
    discard <| StudyTransport.request client (.run .unsubscribe) (Json.mkObj [("threadId",toJson threadId)])

def main (args : List String) : IO Unit := do
  let [mode,trial,llvmSource] := args | throw (IO.userError "llvm_study plugin|trust|admit|seed TRIAL LLVM")
  let root ← IO.FS.realPath (.mk trial)
  let source ← IO.FS.realPath (.mk llvmSource)
  match mode with
  | "plugin" => install root
  | "trust" => trust root source
  | "admit" => admit root source false
  | "seed" => admit root source true
  | _ => throw (IO.userError "unknown operation")

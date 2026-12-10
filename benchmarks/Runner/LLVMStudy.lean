import Eggshell.Codex.Install
import benchmarks.Runner.StudyTransport
import benchmarks.Runner.StudyAccounting
import benchmarks.Runner.StudyCorpus

open Lean System Eggshell Eggshell.Research

private def check (ok : Bool) (msg : String) : IO Unit := unless ok do throw (IO.userError msg)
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

private def settings (root source : FilePath) (output : String) (pin : Option StudyCorpus.Pin := none) : IO StudyTransport.Settings := do
  let some cli ← IO.getEnv "EGGSHELL_STUDY_CLI" | throw (IO.userError "set EGGSHELL_STUDY_CLI")
  if pin.isNone then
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

private def trust (root source : FilePath) (pin : Option StudyCorpus.Pin := none) : IO Unit := do
  let inspect ← settings root source "discovery" pin
  StudyTransport.probe inspect
  let j ← IO.ofExcept (Json.parse (← IO.FS.readFile (root / "discovery/hooks.json")))
  let addition ← hooks root j false
  let file ← IO.FS.Handle.mk (root / "account/config.toml") .append
  file.putStr addition
  file.flush

private structure Followup where
  topic : Nat
  output : String
  fresh : Bool
  promptSha256 : String
  runtimeSha256 : String
  head : DB.PageMap.Head
  bodySha256 : String
  readOnly : Bool := true
  deriving FromJson, ToJson

private def admit (root source : FilePath) (generate : Bool) (follow : Option Followup := none)
    (pin : Option StudyCorpus.Pin := none) : IO Unit := do
  let some model ← IO.getEnv "EGGSHELL_STUDY_MODEL" |
    throw (IO.userError "set EGGSHELL_STUDY_MODEL to the exact model for both arms")
  let output := if !generate then (if follow.isSome then "answer-admission" else "admission")
    else follow.map (·.output) |>.getD "seed-run"
  if pin.isSome then
    let expected := (← IO.FS.readFile (root / "isolation.sha256")).trimAscii.toString
    check (expected == Sha256.hex (← IO.FS.readBinFile (root / "account/config.toml")))
      "run isolate-client on this account configuration before admission"
  let setup ← settings root source output pin
  let prompt ← IO.FS.readFile (root / "questions" / s!"{follow.map (·.topic) |>.getD 0}.txt")
  let db := root / "work.egg"
  if let some cell := follow then
    check ((if pin.isSome then cell.topic > 0 else [1,2,3].contains cell.topic) && SourceEvidence.safeRelative cell.output &&
      !cell.output.contains '/' && Sha256.hex prompt.toUTF8 == cell.promptSha256 &&
      (← DB.PageMap.pin db).head == cell.head) "different stage snapshot or question"
    check ((← ArtifactHash.hex (root / "prefix/libexec/eggshell")) == cell.runtimeSha256) "different native runtime"
  else
    if let some corpus := pin then
      check (Sha256.hex prompt.toUTF8 == corpus.seedPromptSha256) "seed prompt differs from corpus manifest"
    else
      let fixed := prompt.replace source.toString "<LLVM_SOURCE>"
      check (prompt.contains source.toString && Sha256.hex fixed.toUTF8 ==
        "3537c1f54ef7bd559390c6ebac5f150e0bd560af786b582db5366055d9861a51") "seed prompt differs"
    let snapshot ← Persistence.withLock db (Persistence.ensureSnapshot db)
    let graph ← Persistence.Store.materialize snapshot
    check (graph.values.isEmpty && graph.unions.isEmpty) "seed needs an empty project DB"
  StudyTransport.withClient .generate setup fun client => do
    if let some corpus := pin then IO.FS.writeFile (.mk setup.output / "corpus.json") (toJson corpus).compress
    let _ ← StudyTransport.handshake client "0.145.0"
    let discovered ← StudyTransport.request client (.read .hooks) (Json.mkObj [("cwds",toJson #[setup.cwd])])
    if follow.any (·.fresh) then
      for group in ← IO.ofExcept (discovered.getObjValAs? (Array Json) "data") do
        let entries ← IO.ofExcept (group.getObjValAs? (Array Json) "hooks")
        check (!entries.any (fun h => h.getObjValD "enabled" == toJson true)) "fresh arm has active hooks"
    else discard <| hooks root discovered true
    if let some cell := follow then IO.FS.writeFile (.mk setup.output / "cell.json") (toJson cell).compress
    let thread ← StudyTransport.request client (.run .threadStart) (Json.mkObj [
      ("cwd",toJson setup.cwd),("model",toJson model),
      (if pin.isSome then ("permissions",toJson "trial") else ("sandbox",toJson "read-only")),
      ("approvalPolicy",toJson "never"),
      ("ephemeral",toJson true),("allowProviderModelFallback",toJson false)])
    IO.FS.writeFile (.mk setup.output / "thread.json") thread.compress
    if pin.isSome then
      check ((thread.getObjValD "activePermissionProfile").getObjValD "id" == toJson "trial")
        "the study filesystem restrictions were not applied"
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
      let scope : StudyAccounting.Scope := ⟨threadId,turnId,follow.map (·.bodySha256) |>.getD (Sha256.hex ByteArray.empty)⟩
      let observed ← IO.mkRef false
      let watch := fun (message : Json) => do
        let p := message.getObjValD "params"
        unless p.getObjValD "threadId" == toJson threadId && p.getObjValD "turnId" == toJson turnId do return
        if message.getObjValD "method" == toJson "hook/completed" &&
            (p.getObjValD "run").getObjValD "eventName" == toJson "userPromptSubmit" then
          observed.set true
          if let some cell := follow then
            let entries ← IO.ofExcept ((p.getObjValD "run").getObjValAs? (Array Json) "entries")
            let cleanEmpty := entries.isEmpty && (p.getObjValD "run").getObjValD "status" == toJson "completed" &&
              (p.getObjValD "run").getObjValD "statusMessage" == .null && cell.bodySha256 == Sha256.hex ByteArray.empty
            unless !cell.fresh && (cleanEmpty || entries.any (fun e => e.getObjValD "kind" == toJson "context" &&
                (e.getObjValAs? String "text").toOption.any (fun s => Sha256.hex s.toUTF8 == cell.bodySha256))) do
              discard <| StudyTransport.request client (.run .interrupt)
                (Json.mkObj [("threadId",toJson threadId),("turnId",toJson turnId)])
              throw (IO.userError "actual first prompt packet differs from the frozen hook")
        if message.getObjValD "method" == toJson "thread/tokenUsage/updated" then
          let usage ← IO.ofExcept (StudyAccounting.usage ((p.getObjValD "tokenUsage").getObjValD "total"))
          if usage.inclusive ≥ 5000000 then
            discard <| StudyTransport.request client (.run .interrupt)
              (Json.mkObj [("threadId",toJson threadId),("turnId",toJson turnId)])
            throw (IO.userError "observed turn token budget reached")
      try
        discard <| StudyTransport.waitNotification client "turn/completed" (fun p =>
          p.getObjValD "threadId" == toJson threadId && (p.getObjValD "turn").getObjValD "id" == toJson turnId) watch
      finally
        let state ← StudyAccounting.replay scope (.mk setup.output / "exchange.jsonl")
        let observed ← observed.get
        let summary := match follow with
          | some cell => if cell.fresh then StudyAccounting.acquisitionReport scope state .fresh observed
              else StudyAccounting.report scope state
          | none => StudyAccounting.acquisitionReport scope state .seed observed
        IO.FS.writeFile (.mk setup.output / "usage.json") summary.compress
        if let some answer := state.answer then IO.FS.writeFile (.mk setup.output / "answer.txt") answer
        if follow.isSome then StudyAccounting.savePackets scope (.mk setup.output / "exchange.jsonl") (.mk setup.output)
      let summary ← IO.ofExcept (Json.parse (← IO.FS.readFile (.mk setup.output / "usage.json")))
      check (summary.getObjValD "protocolPassed" == toJson true) "trial failed; retain all observed usage"
      unless follow.any (fun cell => cell.fresh || (pin.isSome && cell.readOnly)) do
        let keep ← IO.Process.output {
          cmd := (root / "prefix/libexec/eggshell").toString, args := #["egg","keep"], cwd := some source
          env := setup.environment.filter (fun v => v.1 != "CODEX_THREAD_ID") ++ #[("CODEX_THREAD_ID",some threadId)] }
        check (keep.exitCode == 0) s!"preserve trial publication: {keep.stderr}"
    discard <| StudyTransport.request client (.run .unsubscribe) (Json.mkObj [("threadId",toJson threadId)])

def main (args : List String) : IO Unit := do
  if let ["freeze-corpus",src,prompt,dest] := args then return ← StudyCorpus.freeze src prompt dest
  if let ["check-corpus",src,file] := args then
    let pin ← StudyCorpus.verify src file
    return ← IO.println s!"Verified {pin.files.size} frozen files"
  if let "corpus" :: file :: mode :: trial :: src :: rest := args then
    let root ← IO.FS.realPath trial
    let source ← IO.FS.realPath src
    let pin ← StudyCorpus.verify source file
    match mode, rest with
    | "trust", [] => trust root source (some pin)
    | "admit", [] => admit root source false none (some pin)
    | "seed", [] => admit root source true none (some pin)
    | "answer", [path] | "admit-answer", [path] =>
      let cell ← IO.ofExcept (Json.parse (← IO.FS.readFile path) >>= fromJson? (α := Followup))
      check cell.readOnly "copy and pin the study snapshot read-only for each answer arm"
      admit root source (mode == "answer") (some cell) (some pin)
      check ((← DB.PageMap.pin (root / "work.egg")).head == cell.head) "answer arm mutated the pinned snapshot"
    | "extend", [path] =>
      let cell ← IO.ofExcept (Json.parse (← IO.FS.readFile path) >>= fromJson? (α := Followup))
      check (!cell.fresh && !cell.readOnly) "history acquisition requires a writable memory client"
      admit root source true (some cell) (some pin)
      check ((← DB.PageMap.pin (root / "work.egg")).head != cell.head) "extension did not publish a new snapshot"
    | _, _ => throw (IO.userError "corpus PIN trust|admit|admit-answer|seed|extend|answer TRIAL SOURCE [CELL]")
    check ((← StudyCorpus.files source) == pin.files) "source changed during experiment"
    return
  if let ["compare-usage",base,candidate] := args then
    return ← IO.println (← StudyAccounting.compareTrials (.mk base) (.mk candidate)).compress
  if let ["compare-corpus-usage",base,candidate] := args then
    return ← IO.println (← StudyAccounting.compareTrials (.mk base) (.mk candidate) true).compress
  if let ["replay-usage",run] := args then
    let directory := FilePath.mk run
    let cell ← IO.ofExcept (Json.parse (← IO.FS.readFile (directory / "cell.json")) >>= fromJson? (α := Followup))
    let exchange := directory / "exchange.jsonl"
    let #[(thread,turn)] ← StudyAccounting.discover exchange | throw (IO.userError "ambiguous generating turn")
    let metadata ← IO.ofExcept (Json.parse (← IO.FS.readFile (directory / "thread.json")))
    check ((metadata.getObjValD "thread").getObjValD "id" == toJson thread) "different captured thread"
    let scope : StudyAccounting.Scope := ⟨thread,turn,cell.bodySha256⟩
    let state ← StudyAccounting.replay scope exchange
    let report := if cell.fresh then StudyAccounting.acquisitionReport scope state .fresh
      (state.packets.any (·.event == "userPromptSubmit")) else StudyAccounting.report scope state
    return ← IO.println report.compress
  if let ["answer",trial,llvmSource,cellPath] := args then
    let cell ← IO.ofExcept (Json.parse (← IO.FS.readFile (.mk cellPath)) >>= fromJson? (α := Followup))
    return ← admit (← IO.FS.realPath (.mk trial)) (← IO.FS.realPath (.mk llvmSource)) true (some cell)
  let [mode,trial,llvmSource] := args | throw (IO.userError "llvm_study plugin|trust|admit|seed TRIAL LLVM")
  let root ← IO.FS.realPath (.mk trial)
  let source ← IO.FS.realPath (.mk llvmSource)
  match mode with
  | "plugin" => install root
  | "trust" => trust root source
  | "admit" => admit root source false
  | "seed" => admit root source true
  | _ => throw (IO.userError "unknown operation")

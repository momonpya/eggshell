import Eggshell.Install
import tools.research.StudyTransport
import tools.research.StudyAccounting
import tools.research.StudyControlEvidence
import tools.research.ArtifactHash

open Lean System Eggshell Eggshell.Research

private def check (ok : Bool) (msg : String) : IO Unit := unless ok do throw (IO.userError msg)
private def model := "gpt-5.6-luna"
private def llvm := "6dfe1677ab8dffbc6ec13d53a1e0215d75147689"
private def inclusiveTokenLimit : Nat := 5000000

private def command (cmd : String) (args : Array String) (cwd : FilePath) : IO String := do
  let r ← IO.Process.output {cmd,args,cwd := some cwd}
  check (r.exitCode == 0) s!"{cmd} failed: {r.stderr}"
  return r.stdout

/-- Pin exported source trees as well as Git checkouts. Include directories
so that a change visible to directory listings also invalidates the trial. -/
private partial def sourceEntries (root : FilePath) (relative : String := "") :
    IO (Array (String × Option String)) := do
  let mut result := #[]
  for entry in ← (root / relative).readDir do
    let name := if relative.isEmpty then entry.fileName else relative ++ "/" ++ entry.fileName
    check (entry.fileName != ".git") "export the source without repository metadata"
    match (← entry.path.symlinkMetadata).type with
    | .dir =>
      result := result.push (name,none)
      result := result ++ (← sourceEntries root name)
    | .file => result := result.push (name,some (← ArtifactHash.hex entry.path))
    | _ => throw (IO.userError "exported source must contain only regular files and directories")
  return result.qsort (fun a b => a.1 < b.1)

private def sealSource (root source : FilePath) : IO Unit := do
  let stamp := root / "source-tree.json"
  check (!((root.toString ++ "/").startsWith (source.toString ++ "/")))
    "put the trial directory outside the source tree"
  check (!(← stamp.pathExists)) "source already sealed"
  IO.FS.writeFile stamp ((toJson (← sourceEntries source)).compress ++ "\n")

private def sourceIdentity (root source : FilePath) : IO (Option String) := do
  let stamp := root / "source-tree.json"
  if ← stamp.pathExists then
    let text ← IO.FS.readFile stamp
    let expected ← IO.ofExcept (Json.parse text >>= fromJson? (α := Array (String × Option String)))
    check ((← sourceEntries source) == expected) "exported source differs from the sealed tree"
    return some (Sha256.hex text.toUTF8)
  let gitHead ← command "git" #["rev-parse","HEAD"] source
  check (gitHead.trimAscii.toString == llvm && (← command "git" #["status","--porcelain"] source).isEmpty)
    "LLVM checkout differs from the clean pinned source"
  return none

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
  let _ ← sourceIdentity root source
  let inspect ← settings root source "discovery"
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
  sourceTreeSha256 : Option String := none
  deriving FromJson, ToJson

private def answerReport (root : FilePath) (scope : StudyAccounting.Scope) (state : StudyAccounting.State)
    (cell : Followup) (observedPromptHook : Bool) : IO Json := do
  if cell.fresh then return StudyAccounting.acquisitionReport scope state .fresh observedPromptHook
  let runtime := root / "prefix/libexec/eggshell"
  let sameRuntime ← try pure ((← ArtifactHash.hex runtime) == cell.runtimeSha256) catch _ => pure false
  unless sameRuntime do
    return (StudyAccounting.report scope state).setObjVal! "protocolPassed" (toJson false)
      |>.setObjVal! "nativeRuntimeMatched" (toJson false)
  StudyControlEvidence.report scope state runtime (root / "private")

private def admit (root source : FilePath) (generate : Bool) (follow : Option Followup := none) : IO Unit := do
  let identity ← sourceIdentity root source
  check (identity == (follow.bind (·.sourceTreeSha256))) "trial names a different source tree"
  let setup ← settings root source (follow.map (·.output) |>.getD (if generate then "seed-run" else "admission"))
  let prompt ← IO.FS.readFile (root / "questions" / s!"{follow.map (·.topic) |>.getD 0}.txt")
  let db := root / "work.egg"
  if let some cell := follow then
    check ([1,2,3].contains cell.topic && SourceEvidence.safeRelative cell.output &&
      !cell.output.contains '/' && Sha256.hex prompt.toUTF8 == cell.promptSha256 &&
      (← DB.PageMap.pin db).head == cell.head) "different stage snapshot or question"
    check ((← ArtifactHash.hex (root / "prefix/libexec/eggshell")) == cell.runtimeSha256) "different native runtime"
  else
    let fixed := prompt.replace source.toString "<LLVM_SOURCE>"
    check (prompt.contains source.toString && Sha256.hex fixed.toUTF8 ==
      "3537c1f54ef7bd559390c6ebac5f150e0bd560af786b582db5366055d9861a51") "seed prompt differs"
    let snapshot ← Persistence.withLock db (Persistence.ensureSnapshot db)
    let graph ← Persistence.Store.materialize snapshot
    check (graph.values.isEmpty && graph.unions.isEmpty) "seed needs an empty project DB"
  StudyTransport.withClient .generate setup fun client => do
    let _ ← StudyTransport.handshake client "0.145.0"
    let discovered ← StudyTransport.request client (.read .hooks) (Json.mkObj [("cwds",toJson #[setup.cwd])])
    if follow.any (·.fresh) then
      for group in ← IO.ofExcept (discovered.getObjValAs? (Array Json) "data") do
        let entries ← IO.ofExcept (group.getObjValAs? (Array Json) "hooks")
        check (!entries.any (fun h => h.getObjValD "enabled" == toJson true)) "fresh arm has active hooks"
    else discard <| hooks root discovered true
    if let some cell := follow then IO.FS.writeFile (.mk setup.output / "cell.json") (toJson cell).compress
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
      let fresh := follow.any (·.fresh)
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
            unless !cell.fresh && entries.any (fun e => e.getObjValD "kind" == toJson "context" &&
                (e.getObjValAs? String "text").toOption.any (fun s => Sha256.hex s.toUTF8 == cell.bodySha256)) do
              discard <| StudyTransport.request client (.run .interrupt)
                (Json.mkObj [("threadId",toJson threadId),("turnId",toJson turnId)])
              throw (IO.userError "actual first prompt packet differs from the frozen hook")
        if !fresh && message.getObjValD "method" == toJson "thread/tokenUsage/updated" then
          let usage ← IO.ofExcept (StudyAccounting.usage ((p.getObjValD "tokenUsage").getObjValD "total"))
          if usage.inclusive ≥ inclusiveTokenLimit then
            discard <| StudyTransport.request client (.run .interrupt)
              (Json.mkObj [("threadId",toJson threadId),("turnId",toJson turnId)])
            throw (IO.userError "observed turn token budget reached")
      try
        discard <| StudyTransport.waitNotification client "turn/completed" (fun p =>
          p.getObjValD "threadId" == toJson threadId && (p.getObjValD "turn").getObjValD "id" == toJson turnId) watch
      finally
        let state ← StudyAccounting.replay scope (.mk setup.output / "exchange.jsonl")
        let observed ← observed.get
        let summary ← match follow with
          | some cell => answerReport root scope state cell observed
          | none => pure (StudyAccounting.acquisitionReport scope state .seed observed)
        let summary := if fresh then summary else StudyAccounting.enforceInclusiveLimit state inclusiveTokenLimit summary
        IO.FS.writeFile (.mk setup.output / "usage.json") summary.compress
        if let some answer := state.answer then IO.FS.writeFile (.mk setup.output / "answer.txt") answer
        if follow.isSome then StudyAccounting.savePackets scope (.mk setup.output / "exchange.jsonl") (.mk setup.output)
      let summary ← IO.ofExcept (Json.parse (← IO.FS.readFile (.mk setup.output / "usage.json")))
      check (summary.getObjValD "protocolPassed" == toJson true) "trial failed; retain all observed usage"
      unless follow.any (·.fresh) do
        let keep ← IO.Process.output {
          cmd := (root / "prefix/libexec/eggshell").toString, args := #["egg","keep"], cwd := some source
          env := setup.environment.filter (fun v => v.1 != "CODEX_THREAD_ID") ++ #[("CODEX_THREAD_ID",some threadId)] }
        check (keep.exitCode == 0) s!"preserve trial publication: {keep.stderr}"
    discard <| StudyTransport.request client (.run .unsubscribe) (Json.mkObj [("threadId",toJson threadId)])
  if identity.isSome then
    check ((← sourceIdentity root source) == identity) "exported source changed during the trial"

def main (args : List String) : IO Unit := do
  if let "inspect-native-control" :: arguments := args then
    return ← StudyControlEvidence.cliMain arguments
  if let ["replay-usage",run] := args then
    let directory ← IO.FS.realPath (.mk run)
    let some root := directory.parent | throw (IO.userError "answer needs its isolated trial directory")
    let cell ← IO.ofExcept (Json.parse (← IO.FS.readFile (directory / "cell.json")) >>= fromJson? (α := Followup))
    let exchange := directory / "exchange.jsonl"
    let #[(thread,turn)] ← StudyAccounting.discover exchange | throw (IO.userError "ambiguous generating turn")
    let metadata ← IO.ofExcept (Json.parse (← IO.FS.readFile (directory / "thread.json")))
    check ((metadata.getObjValD "thread").getObjValD "id" == toJson thread) "different captured thread"
    let scope : StudyAccounting.Scope := ⟨thread,turn,cell.bodySha256⟩
    let state ← StudyAccounting.replay scope exchange
    let report ← answerReport root scope state cell (state.packets.any (·.event == "userPromptSubmit"))
    let report := if cell.fresh then report else StudyAccounting.enforceInclusiveLimit state inclusiveTokenLimit report
    return ← IO.println report.compress
  if let ["answer",trial,sourcePath,cellPath] := args then
    let cell ← IO.ofExcept (Json.parse (← IO.FS.readFile (.mk cellPath)) >>= fromJson? (α := Followup))
    return ← admit (← IO.FS.realPath (.mk trial)) (← IO.FS.realPath (.mk sourcePath)) true (some cell)
  let [mode,trial,sourcePath] := args |
    throw (IO.userError "llvm_study plugin|trust|admit|seed|seal-source|check-source TRIAL SOURCE")
  let root ← IO.FS.realPath (.mk trial)
  let source ← IO.FS.realPath (.mk sourcePath)
  match mode with
  | "plugin" => install root
  | "trust" => trust root source
  | "admit" => admit root source false
  | "seed" => admit root source true
  | "seal-source" => sealSource root source
  | "check-source" => IO.println (toJson (← sourceIdentity root source)).compress
  | _ => throw (IO.userError "unknown operation")

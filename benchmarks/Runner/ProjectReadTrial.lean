import Eggshell.DB.NativePublication
import Eggshell.Codex.Receipt

open Lean Eggshell Eggshell.Plugin System

/-! Exercise the ordinary hook against two project DBs from one immutable LLVM checkout.
Publish real command output directly to make the split between shared and private
warm deterministic; both binaries subsequently use the same DB and private projection. -/

private structure Reading where
  project : String
  path : String
  first : Nat
  last : Nat
  topic : String
  required : List String

private def clang : Reading := ⟨"clang","clang/lib/Driver/Driver.cpp",3131,3135,
  "Clang driver warning for a trailing explicit language after the last input",
  ["Arg *LastXArg = Args.getLastArgNoClaim(options::OPT_x);",
   "LastInputArg->getIndex() < LastXArg->getIndex())",
   "Diag(clang::diag::warn_drv_unused_x) << LastXArg->getValue();"]⟩

private def lld : Reading := ⟨"lld","lld/ELF/Driver.cpp",2328,2339,
  "ELF linker driver saving and restoring option state with push-state and pop-state",
  ["stack.emplace_back(ctx.arg.asNeeded, ctx.arg.isStatic, inWholeArchive);",
   "ErrAlways(ctx) << \"unbalanced --push-state/--pop-state\";",
   "std::tie(ctx.arg.asNeeded, ctx.arg.isStatic, inWholeArchive) =",
   "stack.back();","stack.pop_back();"]⟩

private def require (b : Bool) (msg : String) : IO Unit :=
  unless b do throw (IO.userError msg)

private structure Trial where
  root : FilePath
  exe : FilePath
  install : FilePath
  client : String := "reader"

private def Trial.db (t : Trial) (project : String) := t.root / (project ++ ".egg")
private def Trial.site (t : Trial) := t.root / "workspace"
private def Trial.config (t : Trial) := t.root / "config.toml"

private def Trial.configure (t : Trial) (read : List String) (write : Option String) : IO Unit := do
  let showDb := fun (name : String) => name ++ " = " ++ (toJson (t.db name).toString).compress ++ "\n"
  IO.FS.writeFile t.config ("default = \"trial\"\n[eggs]\n" ++ showDb "clang" ++ showDb "lld" ++
    "[profiles.trial]\nread = " ++ (toJson read).compress ++ "\n" ++
    (write.map (fun n => "write = " ++ (toJson n).compress ++ "\n")).getD "" ++ "handoff_chars = 120000\n")

private def Trial.call (t : Trial) (args : Array String) (input := "") : IO String := do
  let r ← IO.Process.output {
    cmd := t.exe.toString, args, cwd := some t.site
    env := #[("EGGSHELL_PREFIX",some t.install.toString),("EGGSHELL_CONFIG",some t.config.toString),
      ("EGGSHELL_DATA_ROOT",some (t.root / t.client).toString),("HF_HUB_OFFLINE",some "1"),
      ("PLUGIN_ROOT",none),("CODEX_THREAD_ID",none)]} (some input)
  require (r.exitCode == 0) s!"{args}: {r.stderr} {r.stdout}"
  return r.stdout

private def Trial.warm (t : Trial) (name phase : String) : IO Unit := do
  let reply ← t.call #["egg","warm",name]
  let j ← IO.ofExcept (Json.parse reply)
  let rows ← IO.ofExcept (j.getObjVal? "databases" >>= Json.getArr?)
  require (rows.size == 1) "warm did not select one project"
  let after ← IO.ofExcept (rows[0]!.getObjVal? "after")
  for purpose in ["discovery","focus"] do
    let coverage ← IO.ofExcept (after.getObjVal? purpose)
    let valid ← IO.ofExcept (coverage.getObjValAs? Nat "valid")
    let total ← IO.ofExcept (coverage.getObjValAs? Nat "windows")
    require (valid > 0 && valid == total) s!"cold {purpose} in {name}"
  IO.FS.writeFile (t.root / s!"warm-{name}-{phase}.json") reply

private def Trial.publish (t : Trial) (reading : Reading) (tag : String) : IO Unit := do
  let target := t.db reading.project
  let command := s!"sed -n '{reading.first},{reading.last}p' {reading.path}"
  let input := Json.mkObj [("command",toJson command)]
  let result ← IO.Process.output {
    cmd := "/usr/bin/sed",
    args := #["-n",s!"{reading.first},{reading.last}p",reading.path],cwd := some t.site}
  require (result.exitCode == 0 && !result.stdout.isEmpty &&
    reading.required.all (result.stdout.contains ·)) s!"the pinned original differs: {reading.path}"
  let capture ← SourceEvidence.capture t.site input ((← IO.monoMsNow)+5000)
  let tool : ToolEvent := ⟨"shell",tag,input.compress,result.stdout,some capture⟩
  let pending : PendingTurn := {
    sessionId := reading.project, turnId := tag,
    cwd := t.site.toString, prompt := reading.topic, profile := "trial",read := [target.toString],
    write := some target.toString,semanticMatcher := none,projection := .automatic,handoffChars := 120000,
    tools := [tool],finalMessage := some s!"Inspected {reading.path} for {reading.topic}."}
  let _ ← NativePublication.run pending target false

private def Trial.seed (t : Trial) (checkout : FilePath) : IO Unit := do
  require (!(← t.site.pathExists)) "fixture directory already exists"
  let writer := {t with client := "publisher"}
  for r in [clang,lld] do
    let destination := t.site / r.path
    IO.FS.createDirAll destination.parent.get!
    IO.FS.writeBinFile destination (← IO.FS.readBinFile (checkout / r.path))
    t.configure [r.project] (some r.project)
    let old := {r with first := 1,last := 6,required := [],topic := "Check the file header and its license"}
    t.publish old "header"
    writer.warm r.project "header"
    t.publish r "operation"
    if r.project == "clang" then writer.warm r.project "current"
  t.configure ["clang","lld"] none
  t.warm "lld" "private"
  for r in [clang,lld] do
    let graph ← Persistence.Store.materialize (← DB.PageMap.pin (t.db r.project))
    let originals := graph.values.filterMap fun v => do
      let edge ← OutcomeEdge.fromValue? v
      Persistence.Store.text? edge.outcome
    require (originals.any (fun raw => r.required.all (raw.contains ·))) s!"original missing from {r.project}"

private def Trial.hook (t : Trial) (session turn event : String) (fields : List (String × Json) := []) : IO Json := do
  let input := Json.mkObj ([("session_id",toJson session),("turn_id",toJson turn),
    ("hook_event_name",toJson event),("cwd",toJson t.site.toString)] ++ fields)
  IO.ofExcept (Json.parse (← t.call #["codex-hook"] input.compress))

private def receiptData (dir : FilePath) (stage : String) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile (dir / (stage ++ ".json"))) >>= (·.getObjVal? "data"))

private def Trial.searchReceipt (t : Trial) (session turn : String) (reply : Json) : IO Json := do
  let mut traces := #[]
  for entry in ← (t.root / t.client / "receipts").readDir do
    let request ← receiptData entry.path "request"
    if (request.getObjValAs? String "session").toOption == some session &&
        (request.getObjValAs? String "turn").toOption == some turn &&
        (request.getObjValAs? String "event").toOption == some "UserPromptSubmit" then
      let published ← receiptData entry.path "published"
      let output ← IO.ofExcept (published.getObjValAs? String "output")
      let digest ← IO.ofExcept (published.getObjValAs? String "sha256")
      require (Sha256.hex output.toUTF8 == digest && (Json.parse output).toOption == some reply)
        "hook output and publication receipt differ"
      let search ← receiptData entry.path "search"
      traces := traces.push (← IO.ofExcept (search.getObjVal? "trace"))
  let #[trace] := traces | throw (IO.userError "expected one search receipt for this turn")
  return trace

private def Trial.ask (t : Trial) (session turn question : String) (projects : List String)
    (check : Bool) (out : FilePath) : IO Unit := do
  let start ← IO.monoMsNow
  let reply ← t.hook session turn "UserPromptSubmit" [("prompt",toJson question)]
  let ms := (← IO.monoMsNow)-start
  let trace ← t.searchReceipt session turn reply
  let body := (reply.getObjVal? "hookSpecificOutput" >>= (·.getObjValAs? String "additionalContext")).toOption.getD ""
  IO.FS.writeFile out body
  IO.println (Json.mkObj [("case",toJson out.fileName),("elapsedMs",toJson ms),
    ("bytes",toJson body.utf8ByteSize),("sha256",toJson (Sha256.hex body.toUTF8)),
    ("trace",trace),("clang",toJson (clang.required.map (body.contains ·))),
    ("lld",toJson (lld.required.map (body.contains ·)))]).compress
  if check then
    require (ms < 30000 && (trace.getObjValAs? String "semantic").toOption == some "completed" &&
      (trace.getObjValAs? Nat "warmRequests").toOption == some 0) "warm semantic delivery did not finish"
    for r in [clang,lld] do
      let selected := projects.contains r.project
      require (r.required.all (fun line => body.contains line == selected) &&
        body.contains ("relative=" ++ r.path) == selected) s!"wrong source coverage for {r.project}"

private def Trial.read (t : Trial) (arm : String) : IO Unit := do
  let output := t.root / arm
  require (!(← output.pathExists)) "arm already exists"
  IO.FS.createDirAll output
  let combined := "Compare two driver behaviors. What exact condition warns about a trailing -x in Clang, and which three options does the ELF linker save and restore for --push-state and --pop-state? Include the diagnostic and the pop failure path."
  for (name,projects,question) in [
      ("clang",["clang"],"How does the Clang driver warn if -x follows the last input? Show the exact condition and diagnostic."),
      ("lld",["lld"],"What does the ELF linker driver save on --push-state and restore on --pop-state? Include the empty-stack error."),
      ("both",["clang","lld"],combined),("reversed",["lld","clang"],combined)] do
    t.configure projects none
    let id := "read-" ++ name
    discard <| t.hook id "1" "SessionStart"
    t.ask id "1" question projects (arm == "candidate") (output / name)
    discard <| t.hook id "1" "SessionEnd"

def main (args : List String) : IO Unit := do
  let [mode,rootDir,exe,install,checkout] := args |
    throw (IO.userError "project_read_trial seed|control|candidate NEW_ROOT BINARY PREFIX LLVM_CHECKOUT")
  require (["seed","control","candidate"].contains mode) "unknown trial mode"
  let t : Trial := {root := .mk rootDir, exe := .mk exe, install := .mk install}
  try
    if mode == "seed" then t.seed (.mk checkout) else t.read mode
  finally
    try discard <| t.call #["codex-daemon","shutdown"]
    finally discard <| t.call #["publication-control","shutdown"]

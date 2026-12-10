import Eggshell.Codex.PluginCli
import benchmarks.Runner.ArtifactHash
import benchmarks.Runner.OriginalEvidence

open Lean System Eggshell
namespace Eggshell.Research.WorkReuseTrial

/- A reproducible hook demonstration and negative controls, not a natural-history
   effectiveness sample. No grading labels or expected answer enter a hook. -/
private def original := "retry_delay_ms=125\nretry_limit=4\n"
private def modified := "retry_delay_ms=725\nretry_limit=4\n"
private def question := "How is the retry policy configured in this workspace?"

private structure Probe where
  name : String
  file : String := "policy.conf"
  firstLine : Bool := false
  changed : Bool := false
  otherChanged : Bool := false
  deriving ToJson

private def probes : List Probe := [
  {name := "repeat"}, {name := "unrelated-change", otherChanged := true},
  {name := "same-length-edit", changed := true}, {name := "restored"},
  {name := "different-operation", firstLine := true}, {name := "same-bytes-other-path", file := "copy.conf"}]

private structure Trial where
  root : FilePath
  exe : FilePath
  prefixDir : FilePath
  plugin : Option FilePath := none

private def check (b : Bool) (msg : String) : IO Unit := unless b do throw (IO.userError msg)
private def json (s : String) : IO Json := IO.ofExcept (Json.parse s)
private def load (p : FilePath) : IO Json := do json (← IO.FS.readFile p)
private def save (p : FilePath) (j : Json) := IO.FS.writeFile p (j.pretty ++ "\n")
private def digest (s : String) := Sha256.hex s.toUTF8

/-- Accept the complete captured output as a native result or as the same
    numbered rows under their actual file fingerprint. -/
private def hasOriginal (text : String) : Bool := Id.run do
  let mut inSource := false
  let mut code := false
  let mut rows : Array String := #[]
  let expected := (original.trimAsciiEnd.toString.splitOn "\n").toArray.zipIdx.map
    (fun (line, i) => s!"{i+1}\t{line}")
  for line in text.splitOn "\n" do
    if let .ok j := Json.parse line then
      if j.getObjValD "output" == toJson original && j.getObjValD "exit_code" == toJson (0 : Nat) then
        return true
    if line.startsWith "SOURCE " then
      inSource := (Json.parse (line.drop 7).toString).toOption.any fun (j : Json) =>
        j.getObjValD "fingerprint" == toJson (Synapses.ObservedSourceImage.fingerprint original.toUTF8) && j.getObjValD "relative" == toJson "policy.conf"
      code := false
      rows := #[]
    else if line == "END SOURCE" then
      if inSource && code && rows == expected then return true
      inSource := false
      code := false
    else if line == "CODE" && inSource then code := true
    else if code then rows := rows.push line
  return false
private def site (t : Trial) := t.root / "workspace"
private def db (t : Trial) := t.root / "project.egg"
private def cmd (p : Probe) := (if p.firstLine then "head -n 1 " else "cat ") ++ p.file
private def fields (p : Probe) := [("tool_name", toJson "functions.exec_command"), ("tool_use_id", toJson "read"),
  ("tool_input", Json.mkObj [("cmd", toJson (cmd p))])]
private def observe (t : Trial) (p : Probe) : IO String := do
  let r ← IO.Process.output {
    cmd := if p.firstLine then "head" else "cat",
    args := (if p.firstLine then #["-n","1"] else #[]) ++ #[p.file], cwd := some (site t)}
  check (r.exitCode == 0) r.stderr
  return r.stdout

private def call (t : Trial) (run : FilePath) (args : Array String) (input : Option String := none)
    (chat : Option String := none) : IO String := do
  let executable := if args == #["codex-hook"] then
    t.plugin.map (· / "bin/eggshelld") |>.getD t.exe else t.exe
  let result ← IO.Process.output {
    cmd := executable.toString, args, cwd := some (site t),
    env := #[("EGGSHELL_DATA_ROOT", some (run / "data").toString), ("EGGSHELL_CONFIG", some (run / "config.toml").toString),
      ("EGGSHELL_PREFIX", some t.prefixDir.toString), ("EGGSHELL_PROFILE", some "work"),
      ("TMPDIR", some (run / "tmp").toString), ("HF_HUB_OFFLINE", some "1"),
      ("PLUGIN_ROOT", t.plugin.map (·.toString)), ("CODEX_THREAD_ID", chat), ("CODEX_TURN_ID", none)]} input
  check (result.exitCode == 0) s!"{args}: {result.stderr}"
  return result.stdout

private def prepare (t : Trial) (run : FilePath) (write : Bool) := do
  IO.FS.createDir run
  for dir in ["data","tmp","hooks"] do IO.FS.createDir (run / dir)
  IO.FS.writeFile (run / "config.toml") ("default = \"work\"\n[eggs]\nproject = " ++
    (toJson (db t).toString).compress ++ "\n[profiles.work]\nread = [\"project\"]\n" ++
    (if write then "write = \"project\"\n" else ""))

private def hook (t : Trial) (run : FilePath) (chat event : String) (extra : List (String × Json) := []) :
    IO (String × Nat) := do
  let input := Json.mkObj ([("session_id", toJson chat), ("turn_id",toJson "turn"),
    ("cwd",toJson (site t).toString), ("hook_event_name",toJson event)] ++ extra)
  let start ← IO.monoMsNow
  let raw ← call t run #["codex-hook"] (some input.compress)
  let ms := (← IO.monoMsNow) - start
  let dir := run / "hooks" / chat
  IO.FS.createDirAll dir
  IO.FS.writeFile (dir / (event ++ ".stdout")) raw
  save (dir / (event ++ ".json")) (Json.mkObj [("request",input),("sha256",toJson (digest raw)),("ms",toJson ms)])
  check (ms < 30000) s!"{chat}/{event} exceeded 30 seconds"
  return (raw, ms)

private def receipt (run : FilePath) (session event raw : String) : IO (FilePath × Json) := do
  let mut found := #[]
  for entry in ← (run / "data/receipts").readDir do
    let request := (← load (entry.path / "request.json")).getObjValD "data"
    if request.getObjValD "session" != toJson session || request.getObjValD "event" != toJson event then continue
    let published := (← load (entry.path / "published.json")).getObjValD "data"
    check (published.getObjValD "output" == toJson raw && published.getObjValD "sha256" == toJson (digest raw))
      s!"{session}/{event}: hook bytes differ from receipt"
    let search := (← load (entry.path / "search.json")).getObjValD "data"
    if search.getObjValD "disposition" == toJson "offered" then
      let ack := (← load (entry.path / "ack.json")).getObjValD "data"
      check (ack.getObjValD "offerAccepted" == toJson true && ack.getObjValD "rpcCompleted" == toJson true)
        s!"{session}/{event}: offer was not acknowledged"
    else check (search.getObjValD "disposition" == toJson "empty") s!"{session}/{event}: unfinished search"
    found := found.push (entry.path, search)
  let #[r] := found | throw (IO.userError s!"{session}/{event}: expected one receipt")
  return r

private def stop (t : Trial) (run : FilePath) := do
  try discard <| call t run #["codex-daemon","shutdown"]
  finally discard <| call t run #["publication-control","shutdown"]

private def putIfChanged (path : FilePath) (content : String) : IO Unit := do
  if ← path.pathExists then
    if (← IO.FS.readFile path) == content then return
  IO.FS.writeFile path content

private def reset (t : Trial) (p : Probe) := do
  putIfChanged (site t / "policy.conf") (if p.changed then modified else original)
  putIfChanged (site t / "notes.txt") (if p.otherChanged then "Tuesday\n" else "Monday\n")
  putIfChanged (site t / "copy.conf") original

private def committed (t : Trial) : IO Bool := do
  let (docs, _) ← OriginalEvidence.loadEvidence (← DB.PageMap.pin (db t))
  let captured := docs.filter fun (d : Synapses.Extraction.Document) => d.native && d.occurrences.contains ⟨"seed","turn","read"⟩ &&
    d.source.any (fun s => (Json.parse s).toOption.any fun (j : Json) =>
      j.getObjValD "output" == toJson original && j.getObjValD "exit_code" == toJson (0 : Nat))
  return captured.size == 1 && docs.any (fun d => !d.native && d.source == some "I read the project retry configuration.")

private def seed (t : Trial) := do
  IO.FS.createDir (site t)
  let _ ← DB.PageMap.create (db t) (Persistence.valueToJson (.text "work reuse study")).compress
  let p : Probe := {name := "seed"}
  reset t p
  let run := t.root / "writer"
  prepare t run true
  try
    discard <| hook t run "seed" "SessionStart"
    discard <| hook t run "seed" "UserPromptSubmit" [("prompt",toJson question)]
    let pre := (← json (← hook t run "seed" "PreToolUse" (fields p)).1).getObjValD "hookSpecificOutput"
    check (pre.getObjValD "permissionDecision" != toJson "deny") "empty DB unexpectedly reused a result"
    let observed ← observe t p
    check (observed == original) "source and captured result differ"
    discard <| hook t run "seed" "PostToolUse" (fields p ++ [("tool_response",Json.mkObj
      [("output",toJson observed),("exit_code",toJson (0 : Nat))])])
    discard <| hook t run "seed" "Stop" [("last_assistant_message",toJson "I read the project retry configuration.")]
    -- The fixture needs a committed seed. Explicit keep is the public
    -- publication barrier; a pending derived-index ticket is not a lost turn.
    unless ← committed t do
      try
        let reply ← call t run #["egg","keep","project"] none (some "seed")
        IO.FS.writeFile (run / "keep.txt") reply
      catch error => unless ← committed t do throw error
    discard <| hook t run "seed" "SessionEnd"

  finally stop t run
  let snapshot ← DB.PageMap.pin (db t)
  check (← committed t) "seed output, occurrence or closed turn missing from the committed graph"
  save (t.root / "freeze.json") (Json.mkObj [("head",toJson snapshot.head),("cases",toJson probes),
    ("questionSha256",toJson (digest question)),("originalSha256",toJson (digest original)),
    ("runtimeSha256",toJson (← ArtifactHash.hex t.exe)),("seedKind",toJson "scripted-tool-observation")])

private def validName (s : String) := !s.isEmpty && s.toList.all (fun c => c.isAlphanum || c == '-')

private def replay (t : Trial) (label : String) (enforce : Bool) := do
  check (validName label && label != "writer" && label != "workspace") "invalid run name"
  let frozen ← load (t.root / "freeze.json")
  let head := toJson (← DB.PageMap.pin (db t)).head
  check (frozen.getObjValD "head" == head && frozen.getObjValD "cases" == toJson probes &&
    frozen.getObjValD "originalSha256" == toJson (digest original) &&
    frozen.getObjValD "questionSha256" == toJson (digest question)) "frozen fixture changed"
  let run := t.root / label
  prepare t run false
  let mut rows := #[]
  try
    let warm ← json (← call t run #["egg","warm","project"])
    save (run / "warm.json") warm
    let #[entry] ← IO.ofExcept (warm.getObjValAs? (Array Json) "databases") | throw (IO.userError "warm DB missing")
    for use in ["discovery","focus"] do
      let coverage := (entry.getObjValD "after").getObjValD use
      let total ← IO.ofExcept (coverage.getObjValAs? Nat "windows")
      check (total > 0 && coverage.getObjValD "valid" == toJson total) s!"cold {use} projection"
    for p in probes do
      reset t p
      discard <| hook t run p.name "SessionStart"
      let (prompt, promptMs) ← hook t run p.name "UserPromptSubmit" [("prompt",toJson question)]
      let (promptRef, search) ← receipt run p.name "UserPromptSubmit" prompt
      check ((search.getObjValD "trace").getObjValD "semantic" == toJson "completed")
        s!"{p.name}: semantic search did not complete"
      let packet := ((← json prompt).getObjValD "hookSpecificOutput").getObjValD "additionalContext"
      let (raw, preMs) ← hook t run p.name "PreToolUse" (fields p)
      let (ref, decision) ← receipt run p.name "PreToolUse" raw
      let answer := (← json raw).getObjValD "hookSpecificOutput"
      let blocked := answer.getObjValD "permissionDecision" == toJson "deny"
      let reason := answer.getObjValAs? String "permissionDecisionReason" |>.toOption.getD ""
      let authority ← IO.ofExcept (decision.getObjValAs? Nat "completed")
      let current ← observe t p -- independent, actually executed oracle; never fed to the hook
      let inputHash := digest (← IO.FS.readFile (site t / p.file))
      let sameCall := cmd p == cmd {name := "seed"}
      let exact := sameCall && inputHash == digest original
      let body := packet.getStr?.toOption.getD ""
      let row := Json.mkObj [("case",toJson p.name),("promptMs",toJson promptMs),("preMs",toJson preMs),
        ("route",(search.getObjValD "trace").getObjValD "semantic"),("promptOriginal",toJson (hasOriginal body)),
        ("promptSha256",toJson (digest body)),("promptReceipt",toJson promptRef.fileName),("preReceipt",toJson ref.fileName),
        ("completed",toJson authority),("reused",toJson blocked),("returnedOriginal",toJson (hasOriginal reason)),
        ("oracleOutputSha256",toJson (digest current)),("sourceSha256",toJson inputHash),
        ("expectedReuse",toJson ([ "repeat","unrelated-change","restored" ].contains p.name)),
        ("commandOnlyReuse",toJson sameCall),("commandAndContentReuse",toJson exact)]
      rows := rows.push row
      save (run / "observations.json") (toJson rows)
      discard <| hook t run p.name "SessionEnd"
      check (toJson (← DB.PageMap.pin (db t)).head == head) "a reader changed the pinned publication"
  finally
    try reset t {name := "reset"}
    finally stop t run
  save (run / "result.json") (Json.mkObj [("head",head),("runtimeSha256",toJson (← ArtifactHash.hex t.exe)),
    ("observations",toJson rows),("preEnforcementExpected",toJson enforce),("answerModelCalls",toJson (0 : Nat))])
  for row in rows do
    IO.println s!"{(row.getObjValD "case").compress}  completed={(row.getObjValD "completed").compress}  blocked={(row.getObjValD "reused").compress}  promptOriginal={(row.getObjValD "promptOriginal").compress}  preMs={(row.getObjValD "preMs").compress}"
  do
    for row in rows do
      let want := row.getObjValD "expectedReuse" == toJson true
      let completed ← IO.ofExcept (row.getObjValAs? Nat "completed")
      check (row.getObjValD "reused" == toJson (want && enforce) && (completed > 0) == want &&
        (!want || (row.getObjValD "oracleOutputSha256" == toJson (digest original) &&
          (row.getObjValD "promptOriginal" == toJson true || row.getObjValD "returnedOriginal" == toJson true))))
        s!"fixture expectation failed: {(row.getObjValD "case").compress}; see result.json"
end Eggshell.Research.WorkReuseTrial

open Eggshell.Research.WorkReuseTrial in
def main (args : List String) : IO Unit := do
  let (args, plugin) ← match args with
    | "installed" :: dir :: rest => do
      let p ← IO.FS.realPath (.mk dir)
      check (← (p / "bin/eggshelld").pathExists) "installed plugin launcher missing"
      pure (rest, some p)
    | _ => pure (args, none)
  match args with
  | mode :: root :: exe :: installation :: label :: treatment => do
    check (treatment.isEmpty || (mode == "replay" && treatment == ["without-pre-deny"])) "invalid treatment"
    let base := FilePath.mk root
    check base.isAbsolute "use an absolute trial directory"
    if mode == "demo" then IO.FS.createDir base
    let t : Trial := ⟨← IO.FS.realPath base, ← IO.FS.realPath exe, ← IO.FS.realPath installation, plugin⟩
    if mode == "demo" then seed t else check (mode == "replay") "expected demo or replay"
    Persistence.withLock (t.root / "study-run") (replay t label treatment.isEmpty)
  | _ => throw (IO.userError "demo NEW_ROOT BINARY PREFIX LABEL | replay SAME_ROOT BINARY PREFIX NEW_LABEL [without-pre-deny]")

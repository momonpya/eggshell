import Eggshell.SynapseBuild
import Eggshell.SynapseUsage
import tools.research.OriginalEvidence
import tools.research.ArtifactHash

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction Eggshell.Research

private def require (b : Bool) (msg : String) : IO Unit := unless b do throw (IO.userError msg)

private def readJson (p : FilePath) : IO Json := do IO.ofExcept (Json.parse (← IO.FS.readFile p))

private def checkedTrace (root : FilePath) (session : String) (reply : Json) : IO Json := do
  let mut traces := #[]
  for entry in ← (root / "receipts").readDir do
    let readStage := fun (name : String) => do return (← readJson (entry.path / (name ++ ".json"))).getObjValD "data"
    let req ← readStage "request"
    if req.getObjValD "session" != toJson session || req.getObjValD "turn" != toJson "first" ||
        req.getObjValD "event" != toJson "UserPromptSubmit" then continue
    let published ← readStage "published"
    let raw ← IO.ofExcept (published.getObjValAs? String "output")
    require (published.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) && (Json.parse raw).toOption == some reply)
      "published hook receipt differs from stdout"
    traces := traces.push ((← readStage "search").getObjValD "trace")
  let #[trace] := traces | throw (IO.userError "expected one native search receipt")
  return trace

def main (args : List String) : IO Unit := do
  let (interrupted,args) := match args with
    | "interrupted-prefix" :: rest => (true,rest)
    | _ => (false,args)
  let trial :: workspace :: manifest :: number :: rep :: runtime := args |
    throw (IO.userError "llvm_first_hook TRIAL LLVM SEED-RESULT TOPIC REPETITION [PREFIX SHA256]")
  let some n := number.toNat? | throw (IO.userError "topic must be numeric")
  require (0 < n && n ≤ 3 && rep.toNat?.isSome) "expected topic 1 through 3 and a numeric repetition"
  let t ← IO.FS.realPath (.mk trial)
  let frozen ← readJson (.mk manifest)
  let (installation,expectedRuntime) ← match runtime with
    | [] => pure (t / "prefix", ← IO.ofExcept (frozen.getObjValAs? String "runtimeSha256"))
    | [prefixPath,digest] => pure (← IO.FS.realPath (.mk prefixPath),digest)
    | _ => throw (IO.userError "a comparison needs both an installation prefix and its frozen SHA-256")
  let exe := installation / "libexec/eggshell"
  let actualRuntime ← ArtifactHash.hex exe
  require (expectedRuntime == actualRuntime) "runtime differs"
  let audit := frozen.getObjValD (if interrupted then "interruptedAudit" else "audit")
  if interrupted then
    require (frozen.getObjValD "audit" == Json.null && audit.getObjValD "interruptedWorkIntact" == toJson true &&
      audit.getObjValD "answerEvents" == toJson (0 : Nat)) "expected verified interrupted work with no seed answer"
  else require (audit.getObjValD "accepted" == toJson true) "seed audit did not pass"
  let db := t / "work.egg"
  let snapshot ← DB.PageMap.pin db
  require (audit.getObjValD "head" == toJson snapshot.head) "different seed snapshot"
  let warm ← readJson (t / "warm.json")
  let #[row] ← IO.ofExcept (warm.getObjValAs? (Array Json) "databases") | throw (IO.userError "expected one warm DB")
  let after ← if row.getObjValD "planReason" == toJson "source-unchanged" then do
      let doctor ← readJson (t / "doctor.json")
      let #[checked] ← IO.ofExcept (doctor.getObjValAs? (Array Json) "databases") |
        throw (IO.userError "expected a full inventory of the warmed project")
      require (checked.getObjValD "state" == toJson "warm" && checked.getObjValD "path" == toJson db.toString)
        "project doctor did not verify the complete unchanged inventory"
      pure (checked.getObjValD "coverage")
    else pure (row.getObjValD "after")
  require ((after.getObjValD "database").getObjValD "database" == toJson snapshot.head.identity &&
    after.getObjValD "revision" == toJson snapshot.head.revision) "warm receipt belongs to a different publication"
  for kind in ["discovery","focus"] do
    let projection := after.getObjValD kind
    let valid ← IO.ofExcept (projection.getObjValAs? Nat "valid")
    require (valid > 0 && projection.getObjValD "windows" == toJson valid) s!"cold {kind} projection"
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let #[topic] := topics.filter (fun v => v.getObjValD "topic" == toJson n) | throw (IO.userError "ambiguous topic")
  let targets ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let prompt ← IO.FS.readFile (t / "questions" / (number ++ ".txt"))
  let expected ← IO.ofExcept (frozen.getObjValAs? (Array String) "followupPromptSha256")
  require (expected[n-1]? == some (Sha256.hex prompt.toUTF8)) "different follow-up prompt"
  let session := "probe-" ++ number ++ "-" ++ rep
  let results := if runtime.isEmpty then t else t / actualRuntime
  IO.FS.createDirAll results
  let cell := results / session
  IO.FS.createDir cell
  let privateDir := cell / "reader"
  let config := cell / "config.toml"
  IO.FS.writeFile config ("default = \"work\"\n[eggs]\nproject = " ++ (toJson db.toString).compress ++
    "\n[profiles.work]\nread = [\"project\"]\nhandoff_chars = 120000\n")
  let process : IO.Process.SpawnArgs := {
    cmd := exe.toString, cwd := some (.mk workspace),
    env := #[("EGGSHELL_PREFIX",some installation.toString),("EGGSHELL_CONFIG",some config.toString),
      ("EGGSHELL_DATA_ROOT",some privateDir.toString),("EGGSHELL_PROFILE",some "work"),
      ("HF_HUB_OFFLINE",some "1"),("PLUGIN_ROOT",none),("CODEX_THREAD_ID",none),("CODEX_TURN_ID",none)] }
  let call := fun (event : String) (fields : List (String × Json)) => do
    let request := Json.mkObj ([("session_id",toJson session),("turn_id",toJson "first"),
      ("hook_event_name",toJson event),("cwd",toJson workspace)] ++ fields)
    let begin ← IO.monoMsNow
    let proc ← IO.Process.output {process with args := #["codex-hook"]} (some request.compress)
    let ms := (← IO.monoMsNow)-begin
    IO.FS.writeFile (cell / (event ++ ".json")) proc.stdout
    require (proc.exitCode == 0) s!"native {event} failed: {proc.stderr}"
    return (← IO.ofExcept (Json.parse proc.stdout),ms)
  let (reply,ms) ← try
      discard <| call "SessionStart" []
      try call "UserPromptSubmit" [("prompt",toJson prompt)]
      finally discard <| call "SessionEnd" []
    finally
      let daemon ← IO.Process.output {process with args := #["codex-daemon","shutdown"]}
      let publisher ← IO.Process.output {process with args := #["publication-control","shutdown"]}
      require (daemon.exitCode == 0 && publisher.exitCode == 0) "could not close the probe services"
  let trace ← checkedTrace privateDir session reply
  let body := (reply.getObjVal? "hookSpecificOutput" >>= (·.getObjValAs? String "additionalContext")).toOption.getD ""
  IO.FS.writeFile (cell / "body.txt") body
  let reader ← Persistence.Store.NodeReader.new snapshot
  let mut documents := #[]
  let mut reads := #[]
  for entry in ← Build.entries snapshot do
    let doc ← Build.document reader entry.id
    documents := documents.push doc
    if let .ok rs := recordedRows snapshot.head.identity doc then reads := reads ++ rs
  for binding in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
    reads := reads.push (← IO.ofExcept (binding.getObjValAs? Read "read"))
  let shown := presented body documents reads
  let ranges := shown.ranges ++ (reads.filter (fun row => shown.coversBinding row.binding)).map (·.source)
  let coverage := RequiredDelivery.assess targets ranges
  require ((← DB.PageMap.pin db).head == snapshot.head) "read-only probe altered the publication"
  let result := Json.mkObj [("topic",toJson n),("rep",toJson rep),("elapsedMs",toJson ms),("bytes",toJson body.utf8ByteSize),
    ("runtimeSha256",toJson actualRuntime),
    ("bodySha256",toJson (Sha256.hex body.toUTF8)),("promptSha256",toJson (Sha256.hex prompt.toUTF8)),
    ("sourceRoot",toJson (snapshot.head.root.map (·.checksum))),("semantic",trace.getObjValD "semantic"),
    ("warmRequests",trace.getObjValD "warmRequests"),("coverage",toJson coverage),
    ("withinDeadline",toJson (decide (ms < 30000))),("answerModelCalls",toJson (0 : Nat))]
  let result := if interrupted then result.setObjVal! "interruptedPrefix" (toJson true) else result
  IO.FS.writeFile (cell / "result.json") result.compress
  IO.println result.compress

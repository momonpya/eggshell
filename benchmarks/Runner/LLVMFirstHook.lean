import Eggshell.Retrieval.Synapses.SynapseBuild
import Eggshell.Retrieval.Synapses.SynapseUsage
import Eggshell.Retrieval.Vector.Numerical
import Eggshell.Codex.Daemon
import Eggshell.Codex.Config
import Eggshell.DB.Warm
import benchmarks.Runner.OriginalEvidence
import benchmarks.Runner.ArtifactHash

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction Eggshell.Research
open OriginalEvidence (loadEvidence)

private def require (b : Bool) (msg : String) : IO Unit := unless b do throw (IO.userError msg)

private def readJson (p : FilePath) : IO Json := do IO.ofExcept (Json.parse (← IO.FS.readFile p))

/-- Read the pinned input from the ordinary routing receipts. The prepared
index can be based on an older publication than the source used by the hook. -/
private def checkedSourcePublications (receipt : FilePath) (sources : List String) : IO (List String) := do
  sources.mapM fun database => do
    let heads ← ["keyed-partition-", "keyed-source-delta-"].filterMapM fun stage => do
      let file := receipt / (stage ++ database ++ ".json")
      unless ← file.pathExists do return none
      let data := (← readJson file).getObjValD "data"
      some <$> IO.ofExcept (data.getObjValAs? DB.PageMap.Head "source")
    let current :: others := heads | throw (IO.userError s!"missing pinned source receipt for {database}")
    require (current.identity == database && others.all (· == current))
      s!"inconsistent pinned source receipts for {database}"
    let some root := current.root | throw (IO.userError s!"missing source root for {database}")
    return root.checksum

private def checkedTrace (root : FilePath) (session : String) (reply : Json)
    (database : Option String := none) (turn : String := "first") (allowUnprepared := false)
    (recordFailure := false) (keyedSources : List String := []) (stages : List String := [])
    (publicationSources : List String := []) : IO Json := do
  let mut traces := #[]
  for entry in ← (root / "receipts").readDir do
    let readStage := fun (name : String) => do return (← readJson (entry.path / (name ++ ".json"))).getObjValD "data"
    let req ← readStage "request"
    if req.getObjValD "session" != toJson session || req.getObjValD "turn" != toJson turn ||
        req.getObjValD "event" != toJson "UserPromptSubmit" then continue
    let published ← readStage "published"
    let raw ← IO.ofExcept (published.getObjValAs? String "output")
    require (published.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) && (Json.parse raw).toOption == some reply)
      "published hook receipt differs from stdout"
    if recordFailure && !(← (entry.path / "search.json").pathExists) then
      let failure ← readStage "failure"
      let _ ← IO.ofExcept (failure.getObjValAs? String "error")
      require (published.getObjValD "replyComplete" == toJson true)
        "incomplete search notice has no complete stdout receipt"
      traces := traces.push (Json.mkObj [("semantic", toJson "incomplete"), ("failure", failure)])
      continue
    let prepared ← if let some identity := database then do
      let canonical ← readStage "canonical-source-input"
      let #[(db,rows,failed)] ← IO.ofExcept (fromJson? (α := Array (String × Option Nat × Option String)) canonical)
        | throw (IO.userError "expected a single source-row diagnostic")
      require (db == identity) "first hook used a foreign source project"
      let synaptic ← readStage "synaptic-delivery"
      let #[input] ← IO.ofExcept (synaptic.getObjValAs? (Array Json) "inputs")
        | throw (IO.userError "expected a single project graph")
      let graphReady := input.getObjValD "available" == toJson true && input.getObjValD "index" != Json.null &&
        input.getObjValD "failure" == Json.null
      let verified := rows.isSome && failed.isNone && graphReady
      require (allowUnprepared || verified) "first hook did not open verified source-row and graph indexes"
      pure (some verified)
    else pure none
    let trace := (← readStage "search").getObjValD "trace"
    let trace := if let some verified := prepared then trace.setObjVal! "verifiedIndexes" (toJson verified) else trace
    let window := entry.path / "window-evidence.json"
    let trace ← if ← window.pathExists then
      pure (trace.setObjVal! "sourcePublications" ((← readStage "window-evidence").getObjValD "publications"))
      else if !publicationSources.isEmpty then
        pure (trace.setObjVal! "sourcePublications" (toJson (← checkedSourcePublications entry.path publicationSources)))
      else pure trace
    let trace ← if ← (entry.path / "publication-readiness.json").pathExists then
      pure (trace.setObjVal! "publicationReadiness" (← readStage "publication-readiness"))
      else pure trace
    let trace ← if keyedSources.isEmpty then pure trace else do
      let readOptional := fun stage => do
        if ← (entry.path / (stage ++ ".json")).pathExists then readStage stage else pure Json.null
      let views ← keyedSources.mapM fun source => do
        let view ← readOptional ("keyed-vector-view-" ++ source)
        let delta ← readOptional ("keyed-source-delta-" ++ source)
        return Json.mkObj [("database",toJson source),("readView",view),("publicationDelta",delta)]
      pure (trace.setObjVal! "keyedViews" (toJson views))
    let trace ← stages.foldlM (fun trace stage => do
      if ← (entry.path / (stage ++ ".json")).pathExists then
        pure (trace.setObjVal! stage (← readStage stage))
      else pure trace) trace
    traces := traces.push trace
  let #[trace] := traces | throw (IO.userError "expected one native search receipt")
  return trace

private def promptBudget : IO Nat := do
  match ← IO.getEnv "EGGSHELL_STUDY_HALF_PACKET" with
  | none => return 120000
  | some "1" => return 60000
  | _ => throw (IO.userError "unknown research packet allowance")

private def hookProcess (cell exe installation privateDir db : FilePath) (workspace : String)
    (profileText : Option String := none) : IO IO.Process.SpawnArgs := do
  let config := cell / "config.toml"
  let defaultText := "default = \"work\"\n[eggs]\nproject = " ++ (toJson db.toString).compress ++
    "\n[profiles.work]\nread = [\"project\"]\nhandoff_chars = " ++ toString (← promptBudget) ++ "\n"
  IO.FS.writeFile config (profileText.getD defaultText)
  return {
    cmd := exe.toString, cwd := some (.mk workspace),
    env := #[("EGGSHELL_PREFIX",some installation.toString),("EGGSHELL_CONFIG",some config.toString),
      ("EGGSHELL_DATA_ROOT",some privateDir.toString),("EGGSHELL_PROFILE",some "work"),
      ("HF_HUB_OFFLINE",some "1"),("PLUGIN_ROOT",none),("CODEX_THREAD_ID",none),("CODEX_TURN_ID",none),
      ("EGGSHELL_STUDY_ORACLE_WORKSPACE",none)] }

private def nativeHook (process : IO.Process.SpawnArgs) (workspace session : String) (cell : FilePath)
    (event : String) (fields : List (String × Json)) (turn : String := "first")
    (omitTurn : Bool := false) : IO (Json × Nat) := do
  let request := Json.mkObj ([("session_id",toJson session),
    ("hook_event_name",toJson event),("cwd",toJson workspace)] ++
    (if omitTurn then [] else [("turn_id",toJson turn)]) ++ fields)
  let output := cell / (event ++ ".json")
  let begin ← IO.monoMsNow
  let proc ← if (← IO.getEnv "EGGSHELL_STUDY_INDEPENDENT_INPUT") == some "1" then do
    let input := cell / (event ++ ".input.json")
    let errors := cell / (event ++ ".stderr")
    IO.FS.writeFile input request.compress
    -- Only this child shell opens the pipe and capture files. Another
    -- concurrent caller cannot inherit their endpoints from the study.
    let args := #["-c",
      "/bin/cat < \"$2\" | \"$1\" codex-hook > \"$3\" 2> \"$4\"",
      "hook-input", process.cmd, input.toString, output.toString, errors.toString]
    let shell := { process with
      cmd := "/bin/sh"
      args := args
      stdin := .null
      stdout := .null
      stderr := .null }
    let child ← IO.Process.spawn shell
    let exitCode ← child.wait
    pure (⟨exitCode, ← IO.FS.readFile output, ← IO.FS.readFile errors⟩ : IO.Process.Output)
  else
    let reply ← IO.Process.output {process with args := #["codex-hook"]} (some request.compress)
    IO.FS.writeFile output reply.stdout
    pure reply
  let ms := (← IO.monoMsNow)-begin
  require (proc.exitCode == 0) s!"native {event} failed: {proc.stderr}"
  return (← IO.ofExcept (Json.parse proc.stdout),ms)

private def shutdownChats (process : IO.Process.SpawnArgs) : IO Unit := do
  let daemon ← IO.Process.output {process with args := #["codex-daemon","shutdown"]}
  require (daemon.exitCode == 0) "could not close the probe chats"

private def checkedCompactReceipt (privateDir : FilePath) (session : String) (reply : Json) : IO Json := do
  let mut replies := #[]
  for entry in ← (privateDir / "receipts").readDir do
    let request := (← readJson (entry.path / "request.json")).getObjValD "data"
    if request.getObjValD "event" != toJson "SessionStart" ||
        request.getObjValD "session" != toJson session || request.getObjValD "turn" != Json.null then continue
    let published := (← readJson (entry.path / "published.json")).getObjValD "data"
    let stdout ← IO.ofExcept (published.getObjValAs? String "output")
    require ((Json.parse stdout).toOption == some reply &&
      published.getObjValD "sha256" == toJson (Sha256.hex stdout.toUTF8) &&
      published.getObjValD "replyComplete" == toJson true)
      "compacted continuation stdout differs from its completed publication"
    let file := entry.path / "search.json"
    let search ← if ← file.pathExists then
      pure ((← readJson file).getObjValD "data") else pure Json.null
    replies := replies.push search
  let #[receipt] := replies | throw (IO.userError "expected one compacted continuation receipt")
  return receipt

private def shutdown (process : IO.Process.SpawnArgs) : IO Unit := do
  shutdownChats process
  let publisher ← IO.Process.output {process with args := #["publication-control","shutdown"]}
  require (publisher.exitCode == 0) "could not close the probe publisher"

private def checkWarm (t db : FilePath) (snapshot : DB.PageMap.Snapshot) : IO Unit := do
  let t := (← IO.getEnv "EGGSHELL_STUDY_WARM_RECEIPTS").map FilePath.mk |>.getD t
  let warm ← readJson (t / "warm.json")
  let #[row] ← IO.ofExcept (warm.getObjValAs? (Array Json) "databases") | throw (IO.userError "expected one warm DB")
  let after ← if row.getObjValD "planReason" == toJson "source-unchanged" then do
      let doctor ← readJson (t / "doctor.json")
      let #[checked] ← IO.ofExcept (doctor.getObjValAs? (Array Json) "databases") |
        throw (IO.userError "expected a full inventory of the warmed project")
      let portableProbe := (← IO.getEnv "EGGSHELL_STUDY_ORACLE_WORKSPACE").isSome
      let partialOperations := portableProbe && checked.getObjValD "state" == toJson "partial" &&
        ["graphIndex","sourceRowIndex","lexicalIndex"].all (fun key => checked.getObjValD key == toJson true) &&
        (checked.getObjValAs? Nat "operationPendingOwners").toOption.any (· > 0)
      require ((checked.getObjValD "state" == toJson "warm" || partialOperations) &&
        checked.getObjValD "path" == toJson db.toString)
        "project doctor did not verify the complete unchanged inventory"
      pure (checked.getObjValD "coverage")
    else pure (row.getObjValD "after")
  require ((after.getObjValD "database").getObjValD "database" == toJson snapshot.head.identity &&
    after.getObjValD "revision" == toJson snapshot.head.revision) "warm receipt belongs to a different publication"
  for kind in ["discovery","focus"] do
    let projection := after.getObjValD kind
    let valid ← IO.ofExcept (projection.getObjValAs? Nat "valid")
    require (valid > 0 && projection.getObjValD "windows" == toJson valid) s!"cold {kind} projection"

private def verifiedRanges (workspace : FilePath) (source : DB.PageMap.Snapshot) (targets : RequiredDelivery.Frozen)
    (bindings : Array Json) (documents : Array Document) (reads : Array Read) (body : String) : IO (Array Range) := do
  if body.isEmpty then return #[]
  let ranges := OriginalEvidence.groundedRanges body documents reads
  let present := RequiredDelivery.assess targets ranges
  if present.delivered == present.eligible then return ranges
  let displayed ← OriginalEvidence.displayedOriginals workspace source.head.identity documents targets bindings body
  return ranges ++ displayed.ranges

private def coverageOf (workspace : FilePath) (source : DB.PageMap.Snapshot) (topic : Json) (documents : Array Document)
    (base : Array Read) (body : String) : IO Json := do
  let targets ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
  let reads ← bindings.mapM (fun binding => IO.ofExcept (binding.getObjValAs? Read "read"))
  return toJson (RequiredDelivery.assess targets (← verifiedRanges workspace source targets bindings documents (base ++ reads) body))

/-- Separate availability in the selection input from verified coverage in the
actual body. A file coordinate in the plan does not certify an original read. -/
private def auditOfferCoverage (source : DB.PageMap.Snapshot) (topic trace : Json) : IO Json := do
  let some root := source.head.root | throw (IO.userError "missing source root")
  let publications := trace.getObjValD "sourcePublications"
  require (publications != Json.null) "offer audit requires a source-publication receipt"
  require (publications == toJson [root.checksum]) "offer receipt belongs to a different publication"
  let targets ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let selection := trace.getObjValD "source-selection"
  let offers ← IO.ofExcept (selection.getObjValAs? (Array Range) "offeredRanges")
  require (offers.all (·.valid)) "invalid original range in the selector receipt"
  let prices := selection.getObjValD "fitPricing"
  let entries ← IO.ofExcept (prices.getObjValAs? (Array Json) "offers")
  let mut planned := #[]
  for entry in entries do
    if ← IO.ofExcept (entry.getObjValAs? Bool "selected") then
      let ranges ← IO.ofExcept (entry.getObjValAs? (Array Range) "files")
      require (ranges.all (·.valid)) "invalid file range in the initial selection"
      planned := planned ++ ranges
  let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
  let references ← bindings.mapM fun entry => do
    let name ← IO.ofExcept (entry.getObjValAs? String "name")
    let file ← IO.ofExcept (entry.getObjValAs? Synapses.File "file")
    let first ← IO.ofExcept (entry.getObjValAs? Nat "referenceFirst")
    let last ← IO.ofExcept (entry.getObjValAs? Nat "referenceLast")
    let read ← IO.ofExcept (entry.getObjValAs? Read "read")
    let coordinate := Range.mk (.file file) first last
    require (coordinate.valid && read.valid && read.binding.database == source.head.identity)
      "invalid source reference in the frozen original audit"
    return (name, read.source, coordinate)
  let rows := targets.units.map fun unit =>
    let coordinates := (references.filterMap fun (name, original, coordinate) =>
      if unit.names.contains name && unit.alternatives.contains original then some coordinate else none).toList.eraseDups
    let details := coordinates.map fun coordinate =>
      let lines := List.range (coordinate.last - coordinate.first + 1) |>.map (· + coordinate.first)
      let absent := fun rows => lines.filter fun line => !covered (Range.mk coordinate.subject line line) rows
      Json.mkObj [("range",toJson coordinate),("notOffered",toJson (absent offers)),
        ("notInInitialSharedSelection",toJson (absent planned))]
    Json.mkObj [("names",toJson unit.names),
      ("originalAlternativeOffered",toJson (unit.alternatives.any fun r => r.file?.isNone && covered r offers)),
      ("coordinateCoverage",toJson details)]
  return Json.mkObj [("offered",toJson (RequiredDelivery.assess targets offers)),("units",toJson rows)]

/-- Parse and verify each stdout body inside its own frame before combining
history. An origin header from one hook cannot certify text from another. -/
private def streamCoverage (workspace : FilePath) (source : DB.PageMap.Snapshot) (topic : Json) (documents : Array Document)
    (base : Array Read) (earlier : Array String) (body : String) : IO (Json × Json × Json) := do
  let targets ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
  let bound ← bindings.mapM (fun binding => IO.ofExcept (binding.getObjValAs? Read "read"))
  let verify := verifiedRanges workspace source targets bindings documents (base ++ bound)
  let current ← verify body
  let mut previous := #[]
  for old in earlier do
    previous := previous ++ (← verify old)
  let currentCoverage := RequiredDelivery.assess targets current
  let history := RequiredDelivery.assess targets previous
  let visible := RequiredDelivery.assess targets (previous ++ current)
  let earlierOnly := currentCoverage.missing.filter (fun names => !history.missing.contains names)
  return (toJson currentCoverage,toJson visible,toJson earlierOnly)


private def frozenAudit (frozen : Json) (interrupted : Bool) : IO Json := do
  let audit := frozen.getObjValD (if interrupted then "interruptedAudit" else "audit")
  if interrupted then
    require (frozen.getObjValD "audit" == Json.null && audit.getObjValD "interruptedWorkIntact" == toJson true &&
      audit.getObjValD "answerEvents" == toJson (0 : Nat)) "expected verified interrupted work with no seed answer"
  else require (audit.getObjValD "accepted" == toJson true) "seed audit did not pass"
  return audit

private def storedAudit (frozen : Json) : IO Json := do
  let audit := frozen.getObjValD "storedOriginals"
  require (frozen.getObjValD "audit" == Json.null &&
    (audit.getObjValAs? (Array Json) "topics").isOk) "stored-publication requires a separate diagnostic freeze"
  return audit

private def residentModel (endpoint : Plugin.Daemon.Endpoint) : IO Nat := do
  let stats ← IO.ofExcept (Json.parse (← Plugin.Daemon.exchange endpoint "stats" Json.null 3000))
  require (stats.getObjValD "modelStarts" == toJson (1 : Nat)) "expected one encoder start"
  IO.ofExcept (stats.getObjValAs? Nat "modelPid")

/-- Keep the shared model resident while the action runs. The priming
    sentence never enters a project or a chat. -/
private def withPrimedModel (process : IO.Process.SpawnArgs) (installation : FilePath)
    (action : Plugin.Daemon.Endpoint → Nat → IO α) : IO α := do
  let layout := MiniLM.layout installation
  let some python ← MiniLM.runtimePython? layout | throw (IO.userError "missing numerical runtime")
  let config : Numerical.Config := ⟨MiniLM.model,layout.models,python,.encoder⟩
  let request := Json.mkObj [("texts",toJson ["A small orchard after the rain."])]
  let client ← IO.Process.spawn {process with args := #["codex-numerical-client",config.model,
    config.models.toString,config.python.toString],stdin := .piped,stdout := .piped,stderr := .inherit}
  try
    client.stdin.putStr ("E" ++ request.compress ++ "\n")
    client.stdin.flush
    let reply ← IO.ofExcept (Json.parse (← client.stdout.getLine))
    let #[#[vector]] ← IO.ofExcept (reply.getObjValAs? (Array (Array (Array Float))) "vectors") |
      throw (IO.userError "priming did not return a single vector")
    require (vector.size == 384 && (reply.getObjValD "timing").getObjValD "modelLoaded" == toJson true)
      "encoder did not confirm loading the installed MiniLM model"
    let path := installation / "share" / "eggshell" / "numerical" / config.key / "endpoint.json"
    let endpoint ← IO.ofExcept (fromJson? (α := Plugin.Daemon.Endpoint) (← readJson path))
    require (endpoint.session == config.key && endpoint.compatible config.key) "different numerical service"
    action endpoint (← residentModel endpoint)
  finally
    try
      client.stdin.putStr "C\n"
      client.stdin.flush
    catch _ =>
      try client.kill catch _ => pure ()
    require ((← client.wait) == 0) "numerical client failed to close"

private def wording (paraphrases : Option (FilePath × String)) (snapshot : DB.PageMap.Snapshot)
    (n : Nat) (prompt : String) : IO (String × String) := do
  match paraphrases with
  | none => pure (prompt,"probe-")
  | some (path,sha) => do
    let raw ← IO.FS.readFile path
    require (Sha256.hex raw.toUTF8 == sha) "different paraphrase study"
    let plan ← IO.ofExcept (Json.parse raw)
    require (plan.getObjValD "sourceRoot" == toJson (snapshot.head.root.map (·.checksum)))
      "paraphrases frozen for a different publication"
    let rows ← IO.ofExcept (plan.getObjValAs? (Array Json) "prompts")
    let some row := rows[n-1]? | throw (IO.userError "missing paraphrase")
    require (row.getObjValD "baseSha256" == toJson (Sha256.hex prompt.toUTF8))
      "paraphrase paired with a different original question"
    let replacement ← IO.ofExcept (row.getObjValAs? String "prompt")
    require (!replacement.trimAscii.isEmpty && replacement != prompt) "expected a different, nonempty prompt"
    pure (replacement,"paraphrase-" ++ sha ++ "-")

private def context (reply : Json) : String :=
  ((reply.getObjValD "hookSpecificOutput").getObjValAs? String "additionalContext").toOption.getD ""

private structure TrafficWriter where
  process : IO.Process.SpawnArgs
  workspace : FilePath
  cell : FilePath
  session : String
  turn : String
  file : File
  tool : Plugin.ToolEvent
  fields : List (String × Json)
  optionParts : List String
  query : String
  originalLine : String

private def captureTraffic (process : IO.Process.SpawnArgs) (workspace cell : FilePath)
    (session useId path : String) (optionParts : List String) (originalLine : String)
    (turn := "first") : IO TrafficWriter := do
  let optionName := "OPT_" ++ "_".intercalate optionParts
  let source := "int publication_example() {\n  if (" ++ optionName ++ ") {\n" ++
    originalLine ++ "\n  }\n  return 0;\n}\n"
  let query := s!"What does -{"-".intercalate optionParts} return in {path}? Use the checked source."
  require ((QueryLiterals.identifiers optionName).any (fun parts => parts.drop 1 == optionParts) &&
    (QueryLiterals.query query).contains optionParts)
    "writer fixture and recovery question disagree on the option key"
  IO.FS.writeFile (workspace / path) source
  let input := Json.mkObj [("cmd",toJson ("cat " ++ path))]
  let fields := [("tool_name",toJson "functions.exec_command"),("tool_use_id",toJson useId),
    ("tool_input",input)]
  let call := fun event fields => nativeHook process workspace.toString session cell event fields turn
  let (pre,_) ← call "PreToolUse" fields
  require ((pre.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" != toJson "deny")
    "the new fixture unexpectedly reused an existing Work"
  let output ← IO.Process.output {cmd := "/bin/cat",args := #[path],cwd := some workspace}
  require (output.exitCode == 0 && output.stdout == source) "writer tool did not read its fixture"
  let response := Json.mkObj [("output",toJson output.stdout),("exit_code",toJson output.exitCode.toNat)]
  let tool : Plugin.ToolEvent := {
    name := "functions.exec_command"
    useId
    input := input.compress
    response := response.compress }
  return ⟨process,workspace,cell,session,turn,⟨path,ObservedSourceImage.fingerprint source.toUTF8,source.utf8ByteSize⟩,
    tool,fields ++ [("tool_response",response)],optionParts,query,originalLine⟩

private def trafficWriterSession (writer : FilePath) : String :=
  "llvm-writer-" ++ Sha256.hex writer.toString.toUTF8

private def startTrafficWriter (writer exe installation privateDir db : FilePath) :
    IO (IO.Process.SpawnArgs × String) := do
  IO.FS.createDir writer
  let session := trafficWriterSession writer
  let profile := "default = \"work\"\n[eggs]\nproject = " ++ (toJson db.toString).compress ++
    "\n[profiles.work]\nread = [\"project\"]\nwrite = \"project\"\n"
  let process ← hookProcess writer exe installation privateDir db writer.toString (some profile)
  let call := nativeHook process writer.toString session writer
  discard <| call "SessionStart" []
  discard <| call "UserPromptSubmit" [("prompt",toJson "Record a newly observed option in the writer checkout.")]
  return (process,session)

/-- Use a real shell read from a separate writer checkout. Only the native
hooks may add its observation to the writable copy. -/
private def stageWriter (root exe installation privateDir db : FilePath)
    (name := "writer") (path := "ConcurrentPublication.cpp")
    (optionParts := ["concurrent","publication"]) (originalLine := "    return 9617;") : IO TrafficWriter := do
  let writer := root / name
  let (process,session) ← startTrafficWriter writer exe installation privateDir db
  captureTraffic process writer writer session "traffic-original" path optionParts originalLine

private def TrafficWriter.occurrence (writer : TrafficWriter) : Occurrence :=
  ⟨writer.session,writer.turn,writer.tool.useId⟩

private def TrafficWriter.matches (writer : TrafficWriter) (doc : Document) : Bool :=
  doc.workText == some (Plugin.canonicalToolWork writer.tool) && doc.source == some writer.tool.response &&
    doc.occurrences.contains writer.occurrence

private def TrafficWriter.post (writer : TrafficWriter) : IO (Json × Nat) :=
  nativeHook writer.process writer.workspace.toString writer.session writer.cell "PostToolUse" writer.fields writer.turn

private def waitForView (db : FilePath) (deadline : Nat)
    (accept : DB.PageMap.Snapshot → IO Bool) : IO (Option DB.PageMap.Snapshot) := do
  repeat
    if (← IO.monoMsNow) ≥ deadline then return none
    let current ← DB.PageMap.pin db
    if ← accept current then return some current
    IO.sleep 50
  return none

private def publishTraffic (writer : TrafficWriter) (db installation : FilePath) (previous : DB.PageMap.Head) :
    IO Json := do
  let start ← IO.monoMsNow
  let (post,postMs) ← writer.post
  let publication ← waitForView db (start+30000) fun latest => do
    if latest.head.revision ≤ previous.revision then return false
    let some changed ← SourceDelta.read? latest previous | throw (IO.userError "foreign concurrent publication")
    let reader ← Persistence.Store.NodeReader.new latest
    for document in ← SourceDelta.documents latest changed.owners do
      let saved ← Build.document reader document.owner
      if writer.matches saved then return true
    return false
  let observed ← IO.monoMsNow
  let mut ready := none
  if let some saved := publication then
    let some command ← MiniLM.command installation | throw (IO.userError "missing project numerical provider")
    ready ← waitForView db (observed+150000) fun latest => do
      let some operations ← ObservedOperationCache.openAt? latest .database | return false
      let hits ← ObservedOperationCache.optionBlocks operations.index writer.file writer.optionParts 64
        ((← IO.monoMsNow)+1000)
      if !hits.any (fun hit => hit.first ≤ 2 && 3 ≤ hit.last) then return false
      let target : Plugin.IndexTarget := ⟨DB.Sidecar.Owner.ofSnapshot saved,command,.database⟩
      return !(← Warm.required target latest)
  let finished ← IO.monoMsNow
  let report := Json.mkObj [("postMs",toJson postMs),("postReply",post),
    ("startedMs",toJson start),("observedMs",toJson observed),
    ("originalPublished",toJson (publication.map (·.head.revision))),
    ("prepared",toJson (ready.map (·.head.revision))),
    ("prepareFinishedMs",toJson finished)]
  IO.FS.writeFile (writer.cell / "publication.json") report.compress
  return report

private def observedRows (snapshot : DB.PageMap.Snapshot) (image : OriginalEvidence.Image)
    (occurrence : Occurrence) (accepts : Document → Bool) (body : String) : IO (Option Nat) := do
  let reader ← Persistence.Store.NodeReader.new snapshot
  let rows := textLines image.text
  let spellings := sharedSpellings body
  let mut originals := #[]
  let mut documents := #[]
  for entry in ← Build.entries snapshot do
    let doc ← Build.document reader entry.id
    if !accepts doc || !doc.files.contains image.file then continue
    let origins := (snapshot.head.identity,doc.owner,doc.work,occurrence)
    let displayed := #[2,3].filter fun number =>
      spellings.any fun spelling => spelling.file == image.file && spelling.number == number &&
        (rows[number-1]?.map (·.text)) == some spelling.code && spelling.origins.contains origins
    if displayed.size == 2 then return some 2
    for number in #[2,3] do
      let some expected := rows[number-1]? | throw (IO.userError "missing frozen source row")
      let witnesses := OriginalEvidence.locate snapshot.head.identity doc image #[OriginalEvidence.normalized expected]
      originals := originals.push (number, witnesses.map (·.read), displayed.contains number)
    documents := documents.push doc
  if documents.isEmpty then return none
  let shown := presented body documents (originals.flatMap fun (_,rs,_) => rs)
  return some (#[2,3].filter fun number => originals.any fun (n,rs,displayed) =>
    n == number && (displayed || rs.any (fun read => shown.coversBinding read.binding))).size

private def deliveredRows (snapshot : DB.PageMap.Snapshot) (writer : TrafficWriter) (body : String) : IO Nat := do
  let image ← OriginalEvidence.load writer.workspace writer.file
  return (← observedRows snapshot image writer.occurrence writer.matches body).getD 0

private def readNewOriginal (exe installation db : FilePath) (writer : TrafficWriter)
    (privateDir : FilePath) (observer := "observer") : IO Json := do
  let cell := writer.cell / observer
  IO.FS.createDir cell
  let client ← hookProcess cell exe installation privateDir db writer.workspace.toString
  let session := writer.session ++ (if observer == "observer" then "-reader" else "-" ++ observer)
  let call := nativeHook client writer.workspace.toString session cell
  discard <| call "SessionStart" []
  try
    let (reply,ms) ← call "UserPromptSubmit"
      [("prompt",toJson writer.query)]
    let trace ← checkedTrace privateDir session reply
    let body := context reply
    let source ← DB.PageMap.pin db
    return Json.mkObj [("elapsedMs",toJson ms),("trace",trace),("bodySha256",toJson (Sha256.hex body.toUTF8)),
      ("verifiedOriginalRows",toJson (← deliveredRows source writer body)),
      ("originalLineVisible",toJson (body.contains writer.originalLine))]
  finally discard <| call "SessionEnd" []

/-- Stage each wave in its own directory. The databases, publisher and numerical
service span all waves; finished chats are retired between waves. -/
private structure MixedCampaign where
  baseline : DB.PageMap.Head
  privateDir : FilePath
  companion : IO.Ref (Option (FilePath × TrafficWriter))
  model : Plugin.Daemon.Endpoint × Nat
  wave : Nat

private structure WriteBurst where
  offsetsMs : Array Nat
  probeTransition : Bool := false

private def WriteBurst.groups (simultaneous groups gapMs : Nat) (probeTransition := false) : WriteBurst :=
  ⟨(Array.range (simultaneous*groups)).map (fun index => index/simultaneous*gapMs),probeTransition⟩

private def writeBurstSample (i : Nat) (wave : Option Nat := none) : String × String × List String × String :=
  let suffix := toString (100*wave.getD 0+i+1)
  ("writer-" ++ suffix, "SharedBurst" ++ suffix ++ ".cpp", ["shared","publication",suffix], s!"    return {6700+i};")

/-- Groups enter the same DB on a fixed clock. Their launch is independent
of prior durable commits and of background preparation. -/
private def stageWriteBurst (root exe installation privateDir db : FilePath) (load : WriteBurst)
    (writers : IO.Ref (Array TrafficWriter)) (wave : Option Nat := none) : IO Unit := do
  for i in [:load.offsetsMs.size] do
    let (name,path,parts,line) := writeBurstSample i wave
    let writer ← stageWriter root exe installation privateDir db name path parts line
    writers.modify (·.push writer)

/-- Diagnose a completed wave on its latest durable head without submitting
any new observation. A caller can repeat this after controlled preparation. -/
private def inspectWriteBurst (trial prefixPath digest output count : String) : IO Unit := do
  let some writers := count.toNat? | throw (IO.userError "invalid writer count")
  require (0 < writers && writers ≤ 16) "expected 1 through 16 saved writers"
  let trial ← IO.FS.realPath (.mk trial)
  let root ← IO.FS.realPath (.mk output)
  let db := trial / "work.egg"
  let installation ← IO.FS.realPath (.mk prefixPath)
  let exe := installation / "libexec/eggshell"
  require ((← ArtifactHash.hex exe) == digest) "different native runtime"
  let privateDir := root / "recovery-reader"
  let snapshot ← DB.PageMap.pin db
  let mut results := #[]
  for i in [:writers] do
    let (name,path,parts,line) := writeBurstSample i
    let workspace := root / name
    let display ← IO.FS.readFile (workspace / path)
    let session := "llvm-writer-" ++ Sha256.hex workspace.toString.toUTF8
    let command := Json.mkObj [("cmd",toJson ("cat " ++ path))]
    let response := Json.mkObj [("output",toJson display),("exit_code",toJson (0 : Nat))]
    let tool : Plugin.ToolEvent := {
      name := "functions.exec_command"
      useId := "traffic-original"
      input := command.compress
      response := response.compress }
    let query := s!"What does -{"-".intercalate parts} return in {path}? Use the checked source."
    let file : File := ⟨path,ObservedSourceImage.fingerprint display.toUTF8,display.utf8ByteSize⟩
    let client ← hookProcess workspace exe installation privateDir db workspace.toString
    let writer : TrafficWriter := ⟨client,workspace,workspace,session,"first",file,tool,[],parts,query,line⟩
    let result ← try readNewOriginal exe installation db writer privateDir "recovery"
      finally shutdownChats client
    results := results.push result
  require ((← DB.PageMap.pin db).head == snapshot.head) "source changed during follow-up inspection"
  IO.println (Json.mkObj [("head",toJson snapshot.head),("replies",toJson results)]).compress

private def waitForTraffic (release : IO.Promise (Option Nat)) : IO Nat := do
  let some started ← IO.wait release.result! | throw (IO.userError "traffic stopped before the start barrier")
  return started

/-- Measure simultaneous first prompts from separate chats at the same warm
publication. The start barrier excludes session setup. Inspect each actual
body against the frozen source evidence after all timed requests have finished. -/
private def burst (trial workspace manifest prefixPath digest count output : String) (interrupted resident stored mixed : Bool)
    (paraphrases : Option (FilePath × String)) (companionClients := 0)
    (campaign : Option MixedCampaign := none) (writeBurst : Option WriteBurst := none) : IO Unit := do
  let some clients := count.toNat? | throw (IO.userError "invalid client count")
  let writerCount := if let some load := writeBurst then load.offsetsMs.size
    else if companionClients > 0 then 2 else if mixed then 1 else 0
  require (0 < clients && clients + companionClients + writerCount ≤ 16) "expected 1 through 16 local clients"
  let t ← IO.FS.realPath (.mk trial)
  let db := t / "work.egg"
  let snapshot ← DB.PageMap.pin db
  let frozen ← readJson (.mk manifest)
  let audit ← if stored then storedAudit frozen else frozenAudit frozen interrupted
  let oracle := (← IO.getEnv "EGGSHELL_STUDY_ORACLE_WORKSPACE").getD workspace
  if interrupted || stored then
    -- The independent oracle can inspect the frozen checkout even when the
    -- native client deliberately runs from an empty workspace.
    let mut files : Std.HashSet File := {}
    for topic in ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics") do
      for binding in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
        files := files.insert (← IO.ofExcept (binding.getObjValAs? File "file"))
    require (!files.isEmpty) "no frozen source dependencies"
    for file in files do discard <| OriginalEvidence.load (.mk oracle) file
  else
    let checkout ← IO.Process.output {cmd := "git", args := #["rev-parse","HEAD"], cwd := some (.mk workspace)}
    let changes ← IO.Process.output {cmd := "git", args := #["status","--porcelain"], cwd := some (.mk workspace)}
    require (checkout.exitCode == 0 && changes.exitCode == 0 && changes.stdout.isEmpty &&
      frozen.getObjValD "llvm" == toJson checkout.stdout.trimAscii.toString) "different LLVM checkout"
  let basis := (campaign.map (·.baseline)).getD snapshot.head
  require (audit.getObjValD "head" == toJson basis) "different frozen source publication"
  require (← SourceDelta.read? snapshot basis).isSome "source no longer descends from the frozen publication"
  if campaign.all (·.wave == 1) then checkWarm t db snapshot
  if writeBurst.isSome then
    let shared ← ObservedOperationCache.openAt? snapshot .database
    require (shared.any (·.manifest.pending == 0)) "the mixed trial needs a complete shared operation index"
  let installation ← IO.FS.realPath (.mk prefixPath)
  let exe := installation / "libexec/eggshell"
  require ((← ArtifactHash.hex exe) == digest) "different native runtime"
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let hashes ← IO.ofExcept (frozen.getObjValAs? (Array String) "followupPromptSha256")
  let mut questions := #[]
  for n in [1,2,3] do
    let #[topic] := topics.filter (fun item => item.getObjValD "topic" == toJson n)
      | throw (IO.userError "missing or ambiguous question")
    let prompt ← IO.FS.readFile (t / "questions" / s!"{n}.txt")
    require (hashes[n-1]? == some (Sha256.hex prompt.toUTF8)) "different question"
    let (prompt,_) ← wording paraphrases snapshot n prompt
    questions := questions.push (topic,prompt)
  let root := FilePath.mk output
  IO.FS.createDir root
  let privateDir := (campaign.map (·.privateDir)).getD (root / "reader")
  let process ← hookProcess root exe installation privateDir db workspace
  let warmReceipts ← IO.getEnv "EGGSHELL_STUDY_WARM_RECEIPTS"
  let mut sessions := #[]
  let mut companionSessions := #[]
  let mut results := #[]
  let mut previous := ""
  let stagedWriter ← IO.mkRef (none : Option TrafficWriter)
  let companionWriter ← IO.mkRef (none : Option TrafficWriter)
  let burstWriters ← IO.mkRef (#[] : Array TrafficWriter)
  let release : IO.Promise (Option Nat) ← IO.Promise.new
  try
    let companion ← if companionClients > 0 then do
      let dir := root / "companion"
      IO.FS.createDir dir
      let (project,seed) ← match ← campaign.mapM (fun c => c.companion.get) with
        | some (some saved) => pure saved
        | _ =>
          let project := dir / "work.egg"
          discard <| Persistence.create project
          let empty ← DB.PageMap.pin project
          require (empty.head.identity != snapshot.head.identity) "expected an independent companion project"
          let seed ← stageWriter dir exe installation privateDir project "seed" "CompanionInitial.cpp"
            ["companion","initial"] "    return 5713;"
          let setup ← try publishTraffic seed project installation empty.head
            finally discard <| nativeHook seed.process seed.workspace.toString seed.session seed.workspace "SessionEnd" []
          IO.FS.writeFile (dir / "setup.json") setup.compress
          require (setup.getObjValD "prepared" != Json.null) "companion seed did not become readable"
          pure (project,seed)
      let source ← DB.PageMap.pin project
      let wave := campaign.map (·.wave)
      let writer ← stageWriter dir exe installation privateDir project "writer"
        ((wave.map fun n => s!"CompanionWave{n}.cpp").getD "CompanionUpdate.cpp")
        ((wave.map fun n => ["companion","wave",toString n]).getD ["companion","update"])
        ((wave.map fun n => s!"    return {5700+n};").getD "    return 5719;")
      companionWriter.set (some writer)
      let client ← hookProcess dir exe installation privateDir project seed.workspace.toString
      for i in [:companionClients] do
        let base := s!"companion-client-{i}"
        let session := ((campaign.map fun c => s!"wave-{c.wave}-").getD "") ++ base
        let cell := dir / base
        IO.FS.createDir cell
        discard <| nativeHook client seed.workspace.toString session cell "SessionStart" []
        companionSessions := companionSessions.push (client,seed.workspace,session,cell)
      pure (some (project,source,seed,writer,client))
    else pure none
    for i in [:clients] do
      let base := s!"llvm-client-{i}"
      let session := ((campaign.map fun c => s!"wave-{c.wave}-").getD "") ++ base
      let cell := root / base
      IO.FS.createDir cell
      discard <| nativeHook process workspace session cell "SessionStart" []
      sessions := sessions.push (session,cell)
    if let some load := writeBurst then
      stageWriteBurst root exe installation privateDir db load burstWriters (campaign.map (·.wave))
    if mixed && writeBurst.isNone then
      let wave := campaign.map (·.wave)
      let writer ← stageWriter root exe installation privateDir db "writer"
        ((wave.map fun n => s!"PublicationWave{n}.cpp").getD "ConcurrentPublication.cpp")
        ((wave.map fun n => ["publication","wave",toString n]).getD ["concurrent","publication"])
        ((wave.map fun n => s!"    return {9600+n};").getD "    return 9617;")
      stagedWriter.set (some writer)
    if mixed then
      let some (session,cell) := sessions[0]? | throw (IO.userError "a mixed wave needs readers")
      let (prelude,_) ← nativeHook process workspace session cell "UserPromptSubmit"
        [("prompt",toJson "Check what project memory is available before the work wave.")] "prelude"
      discard <| checkedTrace privateDir session prelude snapshot.head.identity "prelude" campaign.isSome
      previous := context prelude
      IO.FS.writeFile (cell / "Prelude.txt") previous
      discard <| nativeHook process workspace session cell "Stop" [] "prelude"
    let primed ← if resident then do
        let begin ← IO.monoMsNow
        let (endpoint,pid) ← match campaign with
          | some c => pure c.model
          | none => withPrimedModel process installation fun endpoint pid => pure (endpoint,pid)
        require ((← residentModel endpoint) == pid) "encoder changed across the project campaign"
        IO.FS.writeFile (root / "resident.json") (Json.mkObj [("servicePid",toJson endpoint.pid),
          ("modelPid",toJson pid),("modelStarts",toJson (1 : Nat)),
          ("primingMs",toJson ((← IO.monoMsNow)-begin))]).compress
        pure (some (endpoint,pid))
      else pure none
    let mut tasks := #[]
    for ((session,cell),i) in sessions.zipIdx do
      let (_,prompt) := questions[i % 3]!
      let ready : IO.Promise Unit ← IO.Promise.new
      let task ← IO.asTask (do
        ready.resolve ()
        discard <| waitForTraffic release
        nativeHook process workspace session cell "UserPromptSubmit" [("prompt",toJson prompt)]
          (if mixed && i == 0 then "after-prelude" else "first")) .dedicated
      tasks := tasks.push task
      discard <| IO.wait ready.result!
    if let some (_,_,seed,_,_) := companion then
      for (client,workspace,session,cell) in companionSessions do
        let ready : IO.Promise Unit ← IO.Promise.new
        let task ← IO.asTask (do
          ready.resolve ()
          discard <| waitForTraffic release
          nativeHook client workspace.toString session cell "UserPromptSubmit" [("prompt",toJson seed.query)]) .dedicated
        tasks := tasks.push task
        discard <| IO.wait ready.result!
    let writerTask ← (← stagedWriter.get).mapM fun writer => IO.asTask (do
      discard <| waitForTraffic release
      publishTraffic writer db installation snapshot.head) .dedicated
    let companionTask ← companion.mapM fun (project,source,_,writer,_) => IO.asTask (do
      discard <| waitForTraffic release
      publishTraffic writer project installation source.head) .dedicated
    let queued ← (← burstWriters.get).zipIdx.mapM fun (writer,index) => IO.asTask (do
      let started ← waitForTraffic release
      let some load := writeBurst | throw (IO.userError "missing shared write schedule")
      let some offset := load.offsetsMs[index]? | throw (IO.userError "writer has no clock slot")
      let now ← IO.monoMsNow
      if now < started+offset then IO.sleep (UInt32.ofNat (started+offset-now))
      let report ← publishTraffic writer db installation snapshot.head
      return report.setObjVal! "scheduledOffsetMs" (toJson offset)) .dedicated
    let start ← IO.monoMsNow
    release.resolve (some start)
    let replies : Array (Except IO.Error (Json × Nat)) ← tasks.mapM fun task => do
      return ← IO.wait task
    let elapsed := (← IO.monoMsNow)-start
    if let some (endpoint,pid) := primed then
      require ((← residentModel endpoint) == pid) "encoder changed during the measured wave"
    let (documents,reads) ← loadEvidence snapshot
    for i in [:clients] do
      let (session,_) := sessions[i]!
      let (topic,prompt) := questions[i%3]!
      let info := Json.mkObj [("client",toJson i),("session",toJson session),("topic",topic.getObjValD "topic"),
        ("promptSha256",toJson (Sha256.hex prompt.toUTF8))]
      let row ← try
          let (reply,ms) ← IO.ofExcept replies[i]!
          let body := context reply
          let identity := if mixed then none else warmReceipts.map (fun _ => snapshot.head.identity)
          let resumed := mixed && i == 0
          let publications := if stored && !mixed then [snapshot.head.identity] else []
          let trace ← checkedTrace privateDir session reply identity (if resumed then "after-prelude" else "first")
            (publicationSources := publications)
          let (covered,visible,_) ← streamCoverage (.mk oracle) snapshot topic documents reads
            (if resumed then #[previous] else #[]) body
          pure <| Json.mergeObj info (Json.mkObj [("elapsedMs",toJson ms),("semantic",trace.getObjValD "semantic"),
            ("warmRequests",trace.getObjValD "warmRequests"),("bytes",toJson body.utf8ByteSize),
            ("existingChat",toJson resumed),("visibleCoverage",visible),
            ("sourcePublications",trace.getObjValD "sourcePublications"),
            ("bodySha256",toJson (Sha256.hex body.toUTF8)),("coverage",covered),("withinDeadline",toJson (decide (ms < 30000))),
            ("foreignProjectVisible",toJson (companion.any fun (_,_,seed,writer,_) =>
              body.contains seed.file.relative || body.contains writer.file.relative || body.contains "CompanionWave"))])
        catch e => pure (info.setObjVal! "error" (toJson e.toString))
      results := results.push row
    let readers := Json.mkObj [("waveMs",toJson elapsed),("results",toJson results)]
    IO.FS.writeFile (root / "readers.json") readers.compress
    let published ← writerTask.mapM fun task => do IO.ofExcept (← IO.wait task)
    let competing ← queued.mapM fun task => do IO.ofExcept (← IO.wait task)
    let writers ← burstWriters.get
    let afterClose ← if competing.isEmpty then pure Json.null else do
      IO.FS.writeFile (root / "competing-writes.json") (toJson competing).compress
      -- The timed wave ended. Retire its managers before starting independent
      -- follow-up readers, while keeping the resident encoder and publisher.
      for (session,cell) in sessions do
        discard <| nativeHook process workspace session cell "SessionEnd" []
      sessions := #[]
      for writer in writers do
        discard <| nativeHook writer.process writer.workspace.toString writer.session writer.workspace "SessionEnd" []
      burstWriters.set #[]
      shutdownChats process
      let closed ← DB.PageMap.pin db
      let started ← IO.monoMsNow
      let some command ← MiniLM.command installation | throw (IO.userError "missing shared numerical provider")
      let target : Plugin.IndexTarget := ⟨DB.Sidecar.Owner.ofSnapshot closed,command,.database⟩
      let pending ← Warm.required target closed
      let preparation ← IO.asTask (do
        let ready ← waitForView db (started+30000) fun latest => do
          let some rows ← ObservedOperationCache.openAt? latest .database | return false
          if rows.manifest.pending != 0 then return false
          if ← Build.required latest .database then return false
          return !(← Warm.required target latest)
        return (ready,(← IO.monoMsNow)-started)) .dedicated
      if writeBurst.any (·.probeTransition) then
        let probes ← writers.mapM fun writer => IO.asTask
          (readNewOriginal exe installation db writer privateDir "transition") .dedicated
        let reports ← probes.mapM fun probe => do
          match ← IO.wait probe with
          | .ok row => pure row
          | .error err => pure (Json.mkObj [("error",toJson err.toString)])
        IO.FS.writeFile (root / "transition.json") (Json.mkObj [
          ("head",toJson closed.head),("pendingAtLaunch",toJson pending),("replies",toJson reports)]).compress
        shutdownChats process
      let (prepared,elapsedMs) ← IO.ofExcept (← IO.wait preparation)
      let report := Json.mkObj [
        ("closedHead",toJson closed.head),("readyHead",toJson (prepared.map (·.head))),
        ("elapsedMs",toJson elapsedMs)]
      IO.FS.writeFile (root / "post-close.json") report.compress
      pure report
    let visibleWrites ← writers.zipIdx.mapM fun (writer,index) => do
      if competing[index]?.any (fun row => row.getObjValD "prepared" != Json.null) then
        let observation ← readNewOriginal exe installation db writer privateDir
        shutdownChats process
        return some observation
      else pure none
    let companionReport ← companion.mapM fun (project,source,seed,writer,_) => do
      let results ← companionSessions.zipIdx.mapM fun ((_,_,session,_),i) => do
        try
          let (reply,ms) ← IO.ofExcept replies[clients+i]!
          let trace ← checkedTrace privateDir session reply (some source.head.identity) (allowUnprepared := true)
          let body := context reply
          return Json.mkObj [("client",toJson session),("elapsedMs",toJson ms),
            ("semantic",trace.getObjValD "semantic"),("sourcePublications",trace.getObjValD "sourcePublications"),
            ("verifiedIndexes",trace.getObjValD "verifiedIndexes"),("warmRequests",trace.getObjValD "warmRequests"),
            ("verifiedOriginalRows",toJson (← deliveredRows source seed body)),
            ("bodySha256",toJson (Sha256.hex body.toUTF8)),
            ("foreignProjectVisible",toJson (body.contains "clang/lib/Driver/Driver.cpp" ||
              body.contains "ConcurrentPublication.cpp" || body.contains "PublicationWave"))]
        catch error => return Json.mkObj [("client",toJson session),("error",toJson error.toString)]
      let published ← companionTask.mapM fun task => do IO.ofExcept (← IO.wait task)
      let followUp ← if published.any (fun report => report.getObjValD "prepared" != Json.null) then
        some <$> readNewOriginal exe installation project writer privateDir else pure none
      for c in campaign.toList do
        require (published.any fun report => report.getObjValD "originalPublished" != Json.null)
          "companion wave did not publish its original"
        c.companion.set (some (project,writer))
      return Json.mkObj [("source",toJson source.head),("results",toJson results),
        ("writer",toJson published),("newOriginal",toJson followUp)]
    let followUp ← if published.any (fun report => report.getObjValD "prepared" != Json.null) then
      (← stagedWriter.get).mapM fun writer => readNewOriginal exe installation db writer privateDir
      else pure none
    let current ← DB.PageMap.pin db
    if mixed then
      require (← SourceDelta.read? current snapshot.head).isSome "foreign publication during mixed traffic"
    else require (current.head == snapshot.head) "unexpected source publication while measuring"
    let report := Json.mkObj [("clients",toJson clients),("sourceRoot",toJson (snapshot.head.root.map (·.checksum))),
      ("runtimeSha256",toJson digest),("primedModel",toJson resident),
      ("waveStartedMs",toJson start),("waveMs",toJson elapsed),("results",toJson results),
      ("writer",toJson published),("newOriginal",toJson followUp)]
    let report := if stored then report.setObjVal! "storageInspectionOnly" (toJson true) else report
    let report := if let some second := companionReport then report.setObjVal! "companion" second else report
    let report := if let some c := campaign then report.setObjVal! "wave" (toJson c.wave) else report
    let report := if writeBurst.isSome then report.setObjVal! "competingWrites"
      (toJson (competing.zip visibleWrites)) |>.setObjVal! "postClose" afterClose else report
    IO.FS.writeFile (root / "result.json") report.compress
    IO.println report.compress
  finally
    release.resolve none
    try
      for (session,cell) in sessions do
        discard <| nativeHook process workspace session cell "SessionEnd" []
      for (client,workspace,session,cell) in companionSessions do
        discard <| nativeHook client workspace.toString session cell "SessionEnd" []
      for writer in (← stagedWriter.get).toList do
        discard <| nativeHook writer.process writer.workspace.toString writer.session writer.workspace "SessionEnd" []
      for writer in (← companionWriter.get).toList do
        discard <| nativeHook writer.process writer.workspace.toString writer.session writer.workspace "SessionEnd" []
      for writer in ← burstWriters.get do
        discard <| nativeHook writer.process writer.workspace.toString writer.session writer.workspace "SessionEnd" []
    finally if campaign.isSome then shutdownChats process else shutdown process

private def sustained (trial workspace manifest prefixPath digest count other repeats output : String)
    (writeBurst : Option WriteBurst := none) :
    IO Unit := do
  let some companion := other.toNat? | throw (IO.userError "invalid companion client count")
  let some waves := repeats.toNat? | throw (IO.userError "invalid project wave count")
  require ((0 < companion || writeBurst.isSome) && 1 < waves && waves ≤ 8)
    "expected two through eight mixed waves"
  let root := FilePath.mk output
  IO.FS.createDir root
  let privateDir := root / "reader"
  let t ← IO.FS.realPath (.mk trial)
  let db := t / "work.egg"
  let installation ← IO.FS.realPath (.mk prefixPath)
  let process ← hookProcess root (installation / "libexec/eggshell") installation privateDir db workspace
  let initial ← DB.PageMap.pin db
  let companionState ← IO.mkRef none
  let endpoint ← withPrimedModel process installation fun endpoint modelPid => do
    try
      for round in [:waves] do
        let wave := round+1
        let next := (root / s!"wave-{wave}").toString
        let campaign : MixedCampaign := ⟨initial.head,privateDir,companionState,(endpoint,modelPid),wave⟩
        burst trial workspace manifest prefixPath digest count next false true true true none companion (some campaign) writeBurst
        let report ← readJson (.mk next / "result.json")
        if writeBurst.isSome then
          let writers ← IO.ofExcept (report.getObjValAs? (Array (Json × Json)) "competingWrites")
          require (writers.any (fun writer => writer.1.getObjValD "originalPublished" != Json.null))
            "LLVM wave published no originals"
        else
          require ((report.getObjValD "writer").getObjValD "originalPublished" != Json.null)
            "LLVM wave did not publish its original"
    finally shutdown process
    pure endpoint
  Plugin.Daemon.awaitStopped endpoint

private def waitForSlot (atMs : Nat) : IO Unit := do
  let now ← IO.monoMsNow
  if now < atMs then IO.sleep (UInt32.ofNat (atMs-now))

private structure StreamPost where
  writer : TrafficWriter
  database : String
  number : Nat
  planned : Nat
  submitted : Nat

private structure StreamWrite where
  durable : Nat
  revision : Nat
  ready : Option (Nat × Nat) := none

private abbrev StreamObservations := Std.HashMap Occurrence StreamWrite

/-- Sample one lineage for all writers. Searching a prepared prefix is useful
even if another writer has already advanced the durable head. -/
private def observeStream (snapshot : DB.PageMap.Snapshot) (target : Plugin.IndexTarget)
    (posts : IO.Ref (Array StreamPost)) (drainBy : IO.Ref (Option Nat))
    (live : Option (IO.Ref StreamObservations) := none) : IO StreamObservations := do
  let mut previous := snapshot.head
  let mut writes : Std.HashMap Occurrence StreamWrite := {}
  repeat
    let current ← DB.PageMap.pin snapshot.directory
    let submitted := (← posts.get).filter (·.database == snapshot.head.identity)
    if current.head != previous then
      let some change ← SourceDelta.read? current previous |
        throw (IO.userError "writer stream changed publication lineage")
      let reader ← Persistence.Store.NodeReader.new current
      for document in ← SourceDelta.documents current change.owners do
        let doc ← Build.document reader document.owner
        for post in submitted do
          let occurrence := post.writer.occurrence
          if !writes.contains occurrence && post.writer.matches doc then
            writes := writes.insert occurrence ⟨← IO.monoMsNow,current.head.revision,none⟩
      previous := current.head
    if writes.toArray.any (fun (_,write) => write.ready.isNone) then
      let checkpoint ← Warm.checkpointPath target current
      if let some saved ← (try some <$> (Plugin.readBoundedJson checkpoint 65536 : IO Warm.Checkpoint)
          catch _ => pure none) then
        if let some history ← DB.PageMap.HistoryReader.make? current saved.source then
          let source := history.snapshot
          unless (← Warm.required target source) || (← Build.required source .database) do
            if let some operations ← ObservedOperationCache.openAt? source .database then
              let sampled ← IO.monoMsNow
              for post in submitted do
                let occurrence := post.writer.occurrence
                if let some written := writes[occurrence]? then
                  if written.ready.isNone && written.revision ≤ source.head.revision then
                    let hits ← ObservedOperationCache.optionBlocks operations.index post.writer.file
                      post.writer.optionParts 64 (sampled+1000)
                    if hits.any (fun hit => hit.first ≤ 2 && 3 ≤ hit.last) then
                      writes := writes.insert occurrence {written with ready := some (sampled,source.head.revision)}
    for observer in live do
      observer.set writes
    if let some expiry ← drainBy.get then
      if (submitted.all fun post => writes[post.writer.occurrence]?.any (·.ready.isSome)) ||
          (← IO.monoMsNow) ≥ expiry then return writes
    IO.sleep 250
  return writes

/-- Use the newest durable observation when the reader becomes free. Reserve
enough distinct observations for the remaining probes. Preparation status is
not part of target selection. -/
private def awaitStreamWrite (posts : IO.Ref (Array StreamPost)) (observations : IO.Ref StreamObservations)
    (first last : Nat) : IO Nat := do
  let untilMs := (← IO.monoMsNow)+6000
  while (← IO.monoMsNow) < untilMs do
    let observed ← observations.get
    let newest := (← posts.get).foldl (fun newest post =>
      if first ≤ post.number && post.number ≤ last && observed.contains post.writer.occurrence then
        max newest post.number
      else newest) 0
    if newest > 0 then return newest
    IO.sleep 50
  throw (IO.userError s!"no durable observation for scheduled probe in {first}–{last}")

private def continuousFile (number : Nat) : String := s!"Continuous{number}.cpp"

private def continuousParts (number : Nat) : List String := ["continuous","publication",toString number]

private def streamWriter (root : FilePath) (process : IO.Process.SpawnArgs) (session : String)
    (database : String) (lane rounds gap start : Nat)
    (posts : IO.Ref (Array StreamPost)) : IO Unit := do
  for round in [:rounds] do
    let planned := start+gap*round+gap*lane/6
    waitForSlot planned
    let number := 6*round+lane+1
    let cell := root / s!"observation-{number}"
    IO.FS.createDir cell
    let writer ← captureTraffic process root cell session s!"traffic-{number}" (continuousFile number)
      (continuousParts number) s!"    return {7100+number};"
    let submitted ← IO.monoMsNow
    posts.modify (·.push ⟨writer,database,number,planned,submitted⟩)
    discard <| writer.post

private structure StreamRead where
  cell : FilePath
  session : String
  turn : String
  topic : Nat
  observation : Option Nat
  databases : List String
  existing : Bool
  resumedAfterInterrupt : Bool
  compacted : Bool
  start : Nat
  elapsed : Nat
  reply : Json

private def awaitStudyExit (endpoint : Plugin.Daemon.Endpoint) : IO Unit := do
  let deadline := (← IO.monoMsNow)+10000
  while ← Numerical.alive endpoint.pid do
    require ((← IO.monoMsNow) < deadline) s!"test service {endpoint.session} did not exit"
    IO.sleep 20

private def streamChatEndpoint? (privateDir : FilePath) (session : String) :
    IO (Option Plugin.Daemon.Endpoint) := do
  let safe ← IO.ofExcept (Plugin.safeSession session)
  let path := privateDir / "sessions" / safe / "daemon.json"
  let endpoint ← Plugin.readJson? path Plugin.Daemon.endpointJsonDefaults
  require (endpoint.all (·.session == session)) "found a different chat manager"
  return endpoint

private def retireStreamChat (privateDir : FilePath) (session : String) : IO Unit := do
  if let some endpoint ← streamChatEndpoint? privateDir session then
    let _ ← Plugin.Daemon.exchange endpoint "shutdown" (budget := 500)
    awaitStudyExit endpoint

private def streamReader (root privateDir : FilePath) (process : IO.Process.SpawnArgs) (workspace : String)
    (questions : Array (Json × String)) (databases : List String)
    (seed : Option TrafficWriter) (lane rounds gap start : Nat)
    (exerciseLifecycle : Bool) (posts : IO.Ref (Array StreamPost))
    (live : List (String × IO.Ref StreamObservations)) : IO (Array StreamRead) := do
  let continued := lane < 2
  let session := s!"continuous-reader-{lane}"
  let observed := live.filter (fun (database,_) => databases.contains database)
  let mut reads := #[]
  let mut lastProbe := 0
  for round in [:rounds/2] do
    waitForSlot (start+(2*round)*gap)
    let cell := root / s!"read-{lane}-{round}"
    IO.FS.createDir cell
    let chat := if continued then session else s!"{session}-{round}"
    let turn := s!"turn-{round}"
    let call := fun event fields => nativeHook process workspace chat cell event fields turn
    let resumed := exerciseLifecycle && continued && round == 2
    let compacted := exerciseLifecycle && continued && round == 4
    if !continued || round == 0 then discard <| call "SessionStart" []
    if resumed then discard <| call "SessionStart" [("source",toJson "resume")]
    if compacted then discard <| call "PostCompact" []
    let topic := (lane+round)%questions.size
    let prior := 6*(2*round-2)
    let observation ← if lane == 3 && round == 0 && seed.isSome then pure (some 0)
      else if !live.isEmpty then
        if (lane == 3 || lane == 1 && seed.isSome) && round > 0 then do
          let some (_,observer) := observed[(round-1)%observed.length]? |
            throw (IO.userError "durable probe has no authorized project observer")
          let remaining := rounds/2-(round+1)
          some <$> awaitStreamWrite posts observer (max (12*round) (lastProbe+1)) (6*rounds-remaining)
        else pure none
      else if seed.isSome then
        pure (if lane == 3 then some (prior+4)
          else if lane == 1 && round%2 == 1 then some (prior+4)
          else if lane == 2 && round > 0 then some (prior+1)
          else none)
      else pure (if lane == 3 && round > 0 then some (prior+1) else none)
    lastProbe := observation.getD lastProbe
    let prompt := match observation with
      | some 0 => (seed.map TrafficWriter.query).getD questions[topic]!.2
      | some number =>
        s!"What does -{"-".intercalate (continuousParts number)} return in {continuousFile number}? Use the checked source."
      | none => questions[topic]!.2
    let began ← IO.monoMsNow
    let (reply,elapsed) ← call "UserPromptSubmit" [("prompt",toJson prompt)]
    reads := reads.push ⟨cell,chat,turn,topic+1,observation,databases,continued && round>0,
      resumed,compacted,began,elapsed,reply⟩
    if exerciseLifecycle && continued && round == 1 then
      discard <| call "Interrupt" []
      retireStreamChat privateDir chat
    else
      discard <| call "Stop" []
    if !continued || round+1 == rounds/2 then
      discard <| call "SessionEnd" []
      retireStreamChat privateDir chat
  return reads

/-- One chat owns both sides of each turn. The tool observation is submitted
after the prompt hook under the same session and turn IDs. -/
private def teamChat (root privateDir workspace : FilePath) (process : IO.Process.SpawnArgs)
    (questions : Array (Json × String)) (project : String) (databases : List String)
    (companionSeed : Option TrafficWriter) (observer : IO.Ref StreamObservations)
    (lane turns gap start : Nat) (posts : IO.Ref (Array StreamPost)) : IO (Array StreamRead) := do
  let persistent := lane % 5 != 4
  let session := s!"team-chat-{lane}"
  let mut reads := #[]
  for round in [:turns] do
    let planned := start + 2*gap*round + gap*lane/10
    waitForSlot planned
    let cell := root / s!"read-{lane}-{round}"
    IO.FS.createDir cell
    let chat := if persistent then session else s!"{session}-{round}"
    let turn := s!"turn-{round}"
    let call := fun event fields => nativeHook process workspace.toString chat cell event fields turn
    let resumed := persistent && round == 2
    let compacted := persistent && round == 4
    if !persistent || round == 0 then discard <| call "SessionStart" []
    if resumed then discard <| call "SessionStart" [("source",toJson "resume")]
    if compacted then discard <| call "PostCompact" []
    let topic := (lane+round) % questions.size
    let (observation,prompt) ← match companionSeed with
      | none => pure (none,questions[topic]!.2)
      | some seed =>
        let durable ← observer.get
        let number := (← posts.get).foldl (fun latest post =>
          if post.database == project && (post.number-1)%10 != lane && durable.contains post.writer.occurrence then
            max latest post.number else latest) 0
        if number == 0 then pure (some 0,seed.query) else
          pure (some number,
            s!"What does -{"-".intercalate (continuousParts number)} return in {continuousFile number}? Use the checked source.")
    let began ← IO.monoMsNow
    let (reply,elapsed) ← call "UserPromptSubmit" [("prompt",toJson prompt)]
    reads := reads.push ⟨cell,chat,turn,topic+1,observation,databases,persistent && round>0,
      resumed,compacted,began,elapsed,reply⟩
    let number := 10*round+lane+1
    let writer ← captureTraffic process workspace cell chat s!"traffic-{number}" (continuousFile number)
      (continuousParts number) s!"    return {7100+number};" turn
    let submitted ← IO.monoMsNow
    posts.modify (·.push ⟨writer,project,number,planned,submitted⟩)
    discard <| writer.post
    if persistent && round == 1 then
      discard <| call "Interrupt" []
      retireStreamChat privateDir chat
    else
      discard <| call "Stop" []
    if !persistent || round+1 == turns then discard <| call "SessionEnd" []
  return reads

/-- Recreate the available file images referenced by the source publication.
The frozen requirements are used by the audit, never to populate this checkout. -/
private def copyObservedWorkspace (workspace output : FilePath) (documents : Array Document) : IO Unit := do
  let files := Std.HashSet.ofArray (documents.flatMap (·.files))
  IO.FS.createDirAll output
  let mut copied : Std.HashSet String := {}
  for file in files.toArray do
    if copied.contains file.relative then continue
    let some image ← (try some <$> OriginalEvidence.load workspace file catch _ => pure none) | continue
    let destination := output / file.relative
    IO.FS.createDirAll (destination.parent.getD output)
    IO.FS.writeFile destination image.text
    copied := copied.insert file.relative

private structure ProjectCase where
  process : IO.Process.SpawnArgs
  cell : FilePath
  workspace : FilePath
  privateDir : FilePath
  session : String
  project : Nat
  user : Nat
  caseNumber : Nat

private def ProjectCase.hook (c : ProjectCase) (event : String) (fields : List (String × Json) := [])
    (turn := "first") : IO (Json × Nat) :=
  nativeHook c.process c.workspace.toString c.session c.cell event fields turn

private def runProjectCases (root exe installation : FilePath) (people : Array FilePath)
    (projects : Array (DB.PageMap.Snapshot × TrafficWriter)) (simultaneousUsers : Bool) : IO Unit := do
  let registered ← IO.mkRef (#[] : Array ProjectCase)
  let started ← IO.mkRef (#[] : Array ProjectCase)
  let observedManagers ← IO.mkRef (#[] : Array Plugin.Daemon.Endpoint)
  let rememberManager := fun (c : ProjectCase) => do
    if let some endpoint ← streamChatEndpoint? c.privateDir c.session then
      observedManagers.modify (·.push endpoint)
  try
    for (privateDir,user) in people.zipIdx do
      for ((source,seed),project) in projects.zipIdx do
        for caseNumber in [:2] do
          let session := s!"case-{user}-{project}-{caseNumber}"
          let cell := root / session
          IO.FS.createDir cell
          let config := "default = \"work\"\n[eggs]\nproject = " ++ (toJson source.directory.toString).compress ++
            "\n[profiles.work]\nread = [\"project\"]\nwrite = \"project\"\n"
          let process ← hookProcess cell exe installation privateDir source.directory seed.workspace.toString (some config)
          let c : ProjectCase := ⟨process,cell,seed.workspace,privateDir,session,project,user,caseNumber⟩
          registered.modify (·.push c)
          let (ready,_) ← c.hook "SessionStart"
          require (ready.compress.contains "memory read/write") s!"{session} has the wrong memory mode"
    let cases ← registered.get
    let liveManagers ← cases.filterM fun c =>
      (c.privateDir / "sessions" / c.session / "daemon.json").pathExists
    IO.FS.writeFile (root / "registered.json") (Json.mkObj [
      ("chats",toJson cases.size),("managerEndpoints",toJson liveManagers.size)]).compress
    let sharedProjects := min projects.size (people.size / 2)
    let active := if simultaneousUsers then
      -- With two teammates exercise both live chats on every project.
      cases.filter fun c => people.size == 2 ||
        (c.caseNumber == 0 && c.project == c.user % sharedProjects)
    else cases.extract 0 6
    started.set active
    IO.FS.writeFile (root / "activated.json") (toJson (active.map (·.session))).compress
    let tasks ← active.mapM fun c => IO.asTask (do
      let some (source,seed) := projects[c.project]? | throw (IO.userError "unknown case project")
      let (reply,elapsed) ← c.hook "UserPromptSubmit" [("prompt",toJson seed.query)]
      rememberManager c
      let trace ← checkedTrace c.privateDir c.session reply (some source.head.identity)
      let body := context reply
      let rows ← deliveredRows source seed body
      let foreign := projects.any fun (other,original) =>
        other.head.identity != source.head.identity && body.contains original.originalLine.trimAscii.toString
      let writer ← captureTraffic c.process c.workspace c.cell c.session "case-write" s!"{c.session}.cpp"
        (c.session.splitOn "-") s!"    return {7700+6*c.user+2*c.project+c.caseNumber};"
      discard <| writer.post
      discard <| c.hook "Stop"
      return (writer,rows,foreign,elapsed,trace.getObjValD "semantic")) .dedicated
    let first ← tasks.mapM fun task => do IO.ofExcept (← IO.wait task)
    let published ← projects.zipIdx.mapM fun ((initial,_),project) => do
      let expected := (first.zip active).filterMap fun (record,c) =>
        if c.project == project then some record.1 else none
      let some ready ← waitForView initial.directory ((← IO.monoMsNow)+30000) (fun latest => do
        let (docs,_) ← loadEvidence latest
        return expected.all fun writer => docs.any writer.matches) |
        throw (IO.userError s!"project {project} did not publish its {expected.size} cases")
      return ready
    let reruns ← active.zipIdx.mapM fun (c,i) => IO.asTask (do
      let some peerCase := ((active.extract (i+1) active.size) ++ (active.extract 0 i)).find?
        (fun other => other.project == c.project &&
          (!simultaneousUsers || (other.user != c.user && other.caseNumber == c.caseNumber))) |
          throw (IO.userError "missing peer case")
      let some (peer,_,_,_,_) := first.find? (·.1.session == peerCase.session) |
        throw (IO.userError "missing peer case")
      retireStreamChat c.privateDir c.session
      let c := {c with cell := c.cell / "resume"}
      IO.FS.createDir c.cell
      discard <| c.hook "SessionStart" [("source",toJson "resume")] "second"
      rememberManager c
      let (reply,elapsed) ← c.hook "UserPromptSubmit" [("prompt",toJson peer.query)] "second"
      let some source := published[c.project]? | throw (IO.userError "missing case database")
      let trace ← checkedTrace c.privateDir c.session reply (some source.head.identity) "second"
      let body := context reply
      let rows ← deliveredRows source peer body
      let foreign := (sharedSpellings body).any fun row => row.origins.any fun (database,_,_,_) =>
        database != source.head.identity
      return Json.mkObj [("session",toJson c.session),("project",toJson c.project),
        ("user",toJson c.user),("peer",toJson peer.session),("peerUser",toJson peerCase.user),
        ("rows",toJson rows),("foreign",toJson foreign),("elapsedMs",toJson elapsed),
        ("semantic",trace.getObjValD "semantic")]) .dedicated
    let resumed ← reruns.mapM fun task => do IO.ofExcept (← IO.wait task)
    let mut misplaced := 0
    for (source,index) in published.zipIdx do
      let (docs,_) ← loadEvidence source
      for (record,c) in first.zip active do
        if c.project != index && docs.any record.1.matches then misplaced := misplaced+1
    let result := Json.mkObj [("registered",toJson cases.size),("users",toJson people.size),
      ("activeUsers",toJson (active.map (·.user)).toList.eraseDups.length),
      ("managerEndpointsBeforeUse",toJson liveManagers.size),
      ("projectIds",toJson (published.map (·.head.identity))),("writesVerified",toJson first.size),
      ("misplacedWrites",toJson misplaced),("first",toJson (first.map fun (_,rows,foreign,elapsed,semantic) =>
        Json.mkObj [("rows",toJson rows),("foreign",toJson foreign),("elapsedMs",toJson elapsed),("semantic",semantic)])),
      ("resumed",toJson resumed)]
    IO.FS.writeFile (root / "result.json") result.compress
    IO.println result.compress
  finally
    let cases ← registered.get
    for c in ← started.get do discard <| c.hook "SessionEnd"
    for c in cases do retireStreamChat c.privateDir c.session
    for endpoint in ← observedManagers.get do awaitStudyExit endpoint
    for c in cases.filter (fun c => c.project == 0 && c.session.endsWith "-0") do
      if let some publisher ← Plugin.Publication.endpointAt? (c.privateDir / "publisher") then
        let reply ← IO.Process.output {c.process with args := #["publication-control","shutdown"]}
        require (reply.exitCode == 0) "could not close the test publisher"
        awaitStudyExit publisher

private def withProjectPublisher (root : FilePath) (process : IO.Process.SpawnArgs)
    (people : Array FilePath) (projects : Array (DB.PageMap.Snapshot × TrafficWriter))
    (action : IO Unit) : IO Unit := do
  if let some seedPublisher ← Plugin.Publication.endpointAt? (people[0]! / "publisher") then
    discard <| Plugin.Daemon.exchange seedPublisher "shutdown" .null (budget := 5000)
    awaitStudyExit seedPublisher
  let settings := root / "publication-host.json"
  let hosted ← projects.mapM fun (source,seed) => do
    let key := Blake3.hex (← IO.getRandomBytes 32)
    return (⟨source.directory.toString,seed.workspace.toString,⟨source.head.identity,key⟩⟩ :
      Plugin.Publication.HostedProject)
  Plugin.writeJson settings (⟨0,hosted⟩ : Plugin.Publication.Host)
  let hostRoot := root / "publication-host"
  let envFor := fun dir : FilePath =>
    (process.env.filter (·.1 != "EGGSHELL_DATA_ROOT")).push ("EGGSHELL_DATA_ROOT",some dir.toString)
  let host ← IO.Process.spawn {process with
    args := #["publication-host",settings.toString]
    env := envFor hostRoot,stdin := .null,stdout := .null,stderr := .inherit}
  try
    let deadline := (← IO.monoMsNow)+10000
    let mut ready := none
    while ready.isNone do
      require ((← IO.monoMsNow) < deadline && (← host.tryWait).isNone)
        "the shared project publisher did not start"
      ready ← Plugin.Publication.endpointAt? (hostRoot / "publisher")
      if ready.isNone then IO.sleep 15
    let some endpoint := ready | throw (IO.userError "missing shared project publisher")
    for (project,index) in hosted.zipIdx do
      let grant := root / s!"project-{index}.grant.json"
      Plugin.writeJson grant (⟨endpoint.port,project.grant⟩ : Plugin.Publication.Route)
      for person in people do
        let result ← IO.Process.output {process with
          args := #["publication-attach",project.directory,grant.toString]
          env := envFor person}
        require (result.exitCode == 0) "could not attach a user's project publication route"
    action
  finally
    if let some endpoint ← Plugin.Publication.endpointAt? (hostRoot / "publisher") then
      try discard <| Plugin.Daemon.exchange endpoint "shutdown" .null (budget := 5000)
      catch _ => if (← host.tryWait).isNone then host.kill
    else if (← host.tryWait).isNone then host.kill
    discard <| host.wait

/-- Hold six project cases per private root. The two-user run exercises one
read/write/resume lane per user in each of the three shared databases. -/
private def projectCases (users : Nat) (prefixPath digest output : String) (simultaneousUsers : Bool) : IO Unit := do
  require (0 < users && users ≤ 10) "expected one through ten case users"
  require (!simultaneousUsers || 2 ≤ users) "the concurrent case needs a peer from another user"
  let installation ← IO.FS.realPath (.mk prefixPath)
  let exe := installation / "libexec/eggshell"
  require ((← ArtifactHash.hex exe) == digest) "different native runtime"
  let root := FilePath.mk output
  require (!(← root.pathExists)) "use a fresh case fixture"
  IO.FS.createDirAll root
  let people := Array.range users |>.map fun n => root / s!"user-{n}"
  let mut projects : Array (DB.PageMap.Snapshot × TrafficWriter) := #[]
  for project in [:3] do
    let directory := root / s!"project-{project}"
    let database := directory / "work.egg"
    IO.FS.createDir directory
    discard <| Persistence.create database
    let empty ← DB.PageMap.pin database
    let seed ← stageWriter directory exe installation people[0]! database "seed" "SharedCase.cpp"
      ["shared","case"] s!"    return {7600+project};"
    let ready ← publishTraffic seed database installation empty.head
    require (ready.getObjValD "prepared" != Json.null) "case seed did not become readable"
    discard <| nativeHook seed.process seed.workspace.toString seed.session seed.cell "SessionEnd" []
    retireStreamChat people[0]! seed.session
    projects := projects.push ((← DB.PageMap.pin database),seed)
  let some (_,first) := projects[0]? | throw (IO.userError "missing first case project")
  let endpoint ← withPrimedModel first.process installation fun endpoint _ => do
    withProjectPublisher root first.process people projects do
      runProjectCases root exe installation people projects simultaneousUsers
    return endpoint
  awaitStudyExit endpoint

private def frozenReadWave (trial workspace manifest prefixPath digest count output : String)
    (independent : Bool) : IO Unit := do
  let some clients := count.toNat? | throw (IO.userError "invalid frozen reader count")
  require (0 < clients && clients ≤ 16) "expected 1 through 16 frozen readers"
  let t ← IO.FS.realPath (.mk trial)
  let snapshot ← DB.PageMap.pin (t / "work.egg")
  let frozen ← readJson (.mk manifest)
  let audit ← storedAudit frozen
  require (audit.getObjValD "head" == toJson snapshot.head) "different frozen publication"
  checkWarm t snapshot.directory snapshot
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let hashes ← IO.ofExcept (frozen.getObjValAs? (Array String) "followupPromptSha256")
  let mut files : Std.HashSet File := {}
  let questions ← ([1,2,3] : List Nat).toArray.mapM fun number => do
    let #[topic] := topics.filter (fun row => row.getObjValD "topic" == toJson number)
      | throw (IO.userError "missing or ambiguous frozen inquiry")
    let prompt ← IO.FS.readFile (t / "questions" / s!"{number}.txt")
    require (hashes[number-1]? == some (Sha256.hex prompt.toUTF8)) "different frozen inquiry"
    return (topic,prompt)
  for (topic,_) in questions do
    for item in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
      files := files.insert (← IO.ofExcept (item.getObjValAs? File "file"))
  require (!files.isEmpty) "frozen inquiries lack source bindings"
  for file in files do discard <| OriginalEvidence.load (.mk workspace) file
  let installation ← IO.FS.realPath (.mk prefixPath)
  let exe := installation / "libexec/eggshell"
  require ((← ArtifactHash.hex exe) == digest) "different native runtime"
  let root := FilePath.mk output
  require (!(← root.pathExists)) "use a fresh reader wave"
  IO.FS.createDir root
  let registered ← IO.mkRef (#[] : Array ProjectCase)
  let release ← IO.Promise.new (α := Option Nat)
  try
    for user in [:clients] do
      let session := s!"frozen-reader-{user}"
      let cell := root / session
      IO.FS.createDir cell
      let privateDir := if independent then cell / "reader" else root / "reader"
      let process ← hookProcess cell exe installation privateDir snapshot.directory workspace
      let c : ProjectCase := ⟨process,cell,.mk workspace,privateDir,session,0,user,0⟩
      registered.modify (·.push c)
      discard <| c.hook "SessionStart"
    let cases ← registered.get
    let tasks ← cases.mapM fun c => do
      let (_,prompt) := questions[c.user % questions.size]!
      IO.asTask (do
        let wave ← waitForTraffic release
        let offset := (← IO.monoMsNow) - wave
        return (offset,← c.hook "UserPromptSubmit" [("prompt",toJson prompt)])) .dedicated
    let started ← IO.monoMsNow
    release.resolve (some started)
    let replies ← tasks.mapM fun task => do return ← IO.wait task
    let duration := (← IO.monoMsNow) - started
    let (documents,reads) ← loadEvidence snapshot
    let results ← (cases.zip replies).mapM fun (c,reply) => do
      let (topic,prompt) := questions[c.user % questions.size]!
      let info := Json.mkObj [("client",toJson c.user),("topic",topic.getObjValD "topic"),
        ("promptSha256",toJson (Sha256.hex prompt.toUTF8))]
      try
        let (offset,reply,ms) ← IO.ofExcept reply
        let body := context reply
        let trace ← checkedTrace c.privateDir c.session reply (some snapshot.head.identity)
          (allowUnprepared := true) (recordFailure := true)
        let coverage ← coverageOf (.mk workspace) snapshot topic documents reads body
        return Json.mergeObj info (Json.mkObj [("startedOffsetMs",toJson offset),("elapsedMs",toJson ms),
          ("semantic",trace.getObjValD "semantic"),
          ("verifiedIndexes",trace.getObjValD "verifiedIndexes"),
          ("bytes",toJson body.utf8ByteSize),("bodySha256",toJson (Sha256.hex body.toUTF8)),
          ("coverage",coverage),("withinDeadline",toJson (decide (ms < 30000)))])
      catch error => return info.setObjVal! "error" (toJson error.toString)
    require ((← DB.PageMap.pin snapshot.directory).head == snapshot.head) "source changed during frozen readers"
    let report := Json.mkObj [("clients",toJson clients),("independent",toJson independent),
      ("head",toJson snapshot.head),("runtime",toJson digest),("waveMs",toJson duration),("results",toJson results)]
    IO.FS.writeFile (root / "readers.json") report.compress
    IO.println report.compress
  finally
    release.resolve none
    for c in ← registered.get do
      discard <| c.hook "SessionEnd"
      retireStreamChat c.privateDir c.session

private def streamReadResult (privateDir workspace : FilePath) (documents : Array Document) (reads : Array Read)
    (topics : Array Json) (initial current : DB.PageMap.Snapshot) (posts : Array StreamPost)
    (companion : Option (DB.PageMap.Snapshot × TrafficWriter))
    (timed : StreamObservations) (earlier : Array String) (sample : StreamRead)
    (started : Nat) (captureViews : Bool) : IO Json := do
  let sources := if captureViews && sample.observation.isSome then sample.databases else []
  let trace ← checkedTrace privateDir sample.session sample.reply none sample.turn
    (recordFailure := true) (keyedSources := sources)
  let body := context sample.reply
  let foreign := (sharedSpellings body).any (fun spelling =>
    spelling.origins.any (fun (database,_,_,_) => !sample.databases.contains database)) ||
    posts.any (fun post => !sample.databases.contains post.database &&
      body.contains post.writer.originalLine.trimAscii.toString) ||
    companion.any (fun (snapshot,seed) => !sample.databases.contains snapshot.head.identity &&
      body.contains seed.originalLine.trimAscii.toString)
  let (coverage, visibleCoverage, earlierOnly) ← match sample.observation with
    | none => do
      require (sample.databases.contains initial.head.identity) "frozen question has no authorized source project"
      let #[topic] := topics.filter (fun item => item.getObjValD "topic" == toJson sample.topic) |
        throw (IO.userError "missing or ambiguous frozen question")
      streamCoverage workspace initial topic documents reads earlier body
    | some 0 => do
      let some (source,seed) := companion | throw (IO.userError "missing companion seed")
      let rows ← deliveredRows source seed body
      let coverage := Json.mkObj [("verifiedRows",toJson rows),
        ("durableBeforeHook",toJson true),("readyBeforeHook",toJson true)]
      pure (coverage,coverage,Json.arr #[])
    | some number => do
      let post := posts.find? (fun post => post.writer.tool.useId == s!"traffic-{number}")
      let stamp := post.bind fun post => timed[post.writer.occurrence]?
      let rows ← post.mapM fun post => do
        if post.database == current.head.identity then deliveredRows current post.writer body
        else
          let some (source,_) := companion | throw (IO.userError "missing observation project")
          require (post.database == source.head.identity) "foreign observation project"
          deliveredRows source post.writer body
      let coverage := Json.mkObj [("verifiedRows",toJson (rows.getD 0)),
        ("durableBeforeHook",toJson (stamp.any (·.durable ≤ sample.start))),
        ("readyBeforeHook",toJson (stamp.any (fun seen => seen.ready.any (·.1 ≤ sample.start))))]
      pure (coverage,coverage,Json.arr #[])
  let result := Json.mkObj [("session",toJson sample.session),("turn",toJson sample.turn),
    ("topic",toJson sample.topic),("observation",toJson sample.observation),("existingChat",toJson sample.existing),
    ("resumedAfterInterrupt",toJson sample.resumedAfterInterrupt),("compacted",toJson sample.compacted),
    ("allowedDatabases",toJson sample.databases),("foreignProjectVisible",toJson foreign),
    ("startMs",toJson (sample.start-started)),("elapsedMs",toJson sample.elapsed),
    ("semantic",trace.getObjValD "semantic"),("failure",trace.getObjValD "failure"),
    ("sourcePublications",trace.getObjValD "sourcePublications"),
    ("transition",trace.getObjValD "publicationReadiness"),
    ("bodySha256",toJson (Sha256.hex body.toUTF8)),("coverage",coverage),("visibleCoverage",visibleCoverage),
    ("earlierOnly",earlierOnly)]
  let result := if sources.isEmpty then result
    else result.setObjVal! "keyedViews" (trace.getObjValD "keyedViews")
  IO.FS.writeFile (sample.cell / "body.txt") body
  IO.FS.writeFile (sample.cell / "result.json") result.compress
  return result

private def misroutedStreamWrites (initial current : DB.PageMap.Snapshot) (posts : Array StreamPost) : IO Nat := do
  let some delta ← SourceDelta.read? current initial.head | throw (IO.userError "stream lost its original lineage")
  let reader ← Persistence.Store.NodeReader.new current
  let mut count := 0
  for document in ← SourceDelta.documents current delta.owners do
    let saved ← Build.document reader document.owner
    if posts.any (fun post => post.database != current.head.identity && post.writer.matches saved) then
      count := count + 1
  pure count

private def continuous (trial workspace manifest prefixPath digest rounds gap output : String)
    (twoProjects := false) (exerciseLifecycle := false) (probeDurable := false)
    (paraphrases : Option (FilePath × String) := none) (conversations := false) : IO Unit := do
  let some rounds := rounds.toNat? | throw (IO.userError "invalid round count")
  let some gap := gap.toNat? | throw (IO.userError "invalid round interval")
  require (4 ≤ rounds && rounds ≤ 32 && rounds%2 == 0 && 4000 ≤ gap && gap ≤ 30000)
    "expected four through thirty-two even rounds and a 4 to 30 second interval"
  require (!exerciseLifecycle || rounds ≥ 10) "lifecycle traffic must reach the post-compaction question"
  let t ← IO.FS.realPath (.mk trial)
  let initial ← DB.PageMap.pin (t / "work.egg")
  let frozen ← readJson (.mk manifest)
  let audit ← storedAudit frozen
  require (audit.getObjValD "head" == toJson initial.head) "different frozen publication"
  checkWarm t initial.directory initial
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let hashes ← IO.ofExcept (frozen.getObjValAs? (Array String) "followupPromptSha256")
  let mut questions := #[]
  for n in [1,2,3] do
    let prompt ← IO.FS.readFile (t / "questions" / s!"{n}.txt")
    require (hashes[n-1]? == some (Sha256.hex prompt.toUTF8)) "different question"
    let #[topic] := topics.filter (fun item => item.getObjValD "topic" == toJson n) |
      throw (IO.userError "missing or ambiguous frozen question")
    let (prompt,_) ← wording paraphrases initial n prompt
    questions := questions.push (topic,prompt)
  let installation ← IO.FS.realPath (.mk prefixPath)
  let exe := installation / "libexec/eggshell"
  require ((← ArtifactHash.hex exe) == digest) "different native runtime"
  let some command ← MiniLM.command installation | throw (IO.userError "missing numerical provider")
  let target : Plugin.IndexTarget := ⟨DB.Sidecar.Owner.ofSnapshot initial,command,.database⟩
  let root := FilePath.mk output
  IO.FS.createDir root
  let teamWorkspace := root / "team-workspace"
  let (documents,reads) ← loadEvidence initial
  if conversations then copyObservedWorkspace (.mk workspace) teamWorkspace documents
  let privateDir := root / "reader"
  let process ← hookProcess root exe installation privateDir initial.directory workspace
  let posts ← IO.mkRef #[]
  let live ← if probeDurable then some <$> IO.mkRef ({} : StreamObservations) else pure none
  let otherLive ← if probeDurable && twoProjects then some <$> IO.mkRef ({} : StreamObservations) else pure none
  let drainBy ← IO.mkRef none
  let endpoint ← withPrimedModel process installation fun endpoint pid => do
    try
      let companion ← if twoProjects then do
        let directory := root / "companion"
        IO.FS.createDir directory
        let project := directory / "work.egg"
        discard <| Persistence.create project
        let empty ← DB.PageMap.pin project
        require (empty.head.identity != initial.head.identity) "expected an independent project"
        let seed ← stageWriter directory exe installation privateDir project "seed" "CompanionInitial.cpp"
          ["companion","initial"] "    return 5713;"
        let setup ← try publishTraffic seed project installation empty.head
          finally
            discard <| nativeHook seed.process seed.workspace.toString seed.session seed.workspace "SessionEnd" []
            retireStreamChat privateDir seed.session
        require (setup.getObjValD "prepared" != Json.null) "companion seed did not become readable"
        pure (some ((← DB.PageMap.pin project),seed))
      else pure none
      let companionReaders ← companion.mapM fun (source,_) => do
        let exclusive := root / "companion-read"
        let both := root / "cross-project-read"
        IO.FS.createDir exclusive
        IO.FS.createDir both
        let single ← hookProcess exclusive exe installation privateDir source.directory workspace
        let profile := "default = \"work\"\n[eggs]\nproject = " ++ (toJson initial.directory.toString).compress ++
          "\ncompanion = " ++ (toJson source.directory.toString).compress ++
          "\n[profiles.work]\nread = [\"project\", \"companion\"]\nhandoff_chars = 120000\n"
        let multiple ← hookProcess both exe installation privateDir initial.directory workspace (some profile)
        pure (single,multiple)
      let writers ← (Array.range (if conversations then 0 else 6)).mapM fun lane => do
        let cell := root / s!"writer-{lane}"
        let source := if lane < 3 then initial else (companion.map Prod.fst).getD initial
        let (client,session) ← startTrafficWriter cell exe installation privateDir source.directory
        return (cell,client,session,source.head.identity)
      let start := (← IO.monoMsNow)+500
      let observation ← IO.asTask (observeStream initial target posts drainBy live) .dedicated
      let otherObservation ← companion.mapM fun (source,_) => do
        let target : Plugin.IndexTarget := ⟨DB.Sidecar.Owner.ofSnapshot source,command,.database⟩
        IO.asTask (observeStream source target posts drainBy otherLive) .dedicated
      let liveSources := (live.map (fun ref => (initial.head.identity,ref))).toList ++
        (companion.bind fun (source,_) => otherLive.map (fun ref => (source.head.identity,ref))).toList
      let readTasks ← if conversations then do
        let some (other,seed) := companion | throw (IO.userError "team conversations require two projects")
        let some primaryObserver := live | throw (IO.userError "missing primary observation stream")
        let some companionObserver := otherLive | throw (IO.userError "missing companion observation stream")
        (Array.range 10).mapM fun lane => do
          let isPrimary := lane < 5
          let (active,secondary) := if isPrimary then (initial,other) else (other,initial)
          let cross := lane % 5 == 1
          let cell := root / s!"team-profile-{lane}"
          IO.FS.createDir cell
          let profile := "default = \"work\"\n[eggs]\nproject = " ++ (toJson active.directory.toString).compress ++
            "\ncompanion = " ++ (toJson secondary.directory.toString).compress ++ "\n[profiles.work]\nread = " ++
            (if cross then "[\"project\", \"companion\"]" else "[\"project\"]") ++ "\nwrite = \"project\"\n"
          let databases := active.head.identity :: (if cross then [secondary.head.identity] else [])
          let client ← hookProcess cell exe installation privateDir active.directory teamWorkspace.toString (some profile)
          IO.asTask (teamChat root privateDir teamWorkspace client questions active.head.identity databases
            (if isPrimary then none else some seed) (if isPrimary then primaryObserver else companionObserver)
            lane (rounds/2) gap start posts) .dedicated
      else (Array.range 4).mapM fun lane => do
        let primaryId := initial.head.identity
        let (client,databases) := match companion,companionReaders with
          | some (source,_),some (single,multiple) =>
            if lane == 3 then (single,[source.head.identity])
            else if lane == 1 then (multiple,[primaryId,source.head.identity])
            else (process,[primaryId])
          | _,_ => (process,[primaryId])
        IO.asTask (streamReader root privateDir client workspace questions databases
          (companion.map Prod.snd) lane rounds gap start exerciseLifecycle posts liveSources) .dedicated
      let writeTasks ← writers.zipIdx.mapM fun ((cell,client,session,database),lane) =>
        IO.asTask (streamWriter cell client session database lane rounds gap start posts) .dedicated
      let writeResults ← writeTasks.mapM fun task => do return ← IO.wait task
      for (cell,client,session,_) in writers do
        discard <| nativeHook client cell.toString session cell "SessionEnd" []
      unless conversations do drainBy.set (some ((← IO.monoMsNow)+45000))
      let readResults ← readTasks.mapM fun task => do return ← IO.wait task
      if conversations then drainBy.set (some ((← IO.monoMsNow)+45000))
      for result in writeResults do IO.ofExcept result
      let timed ← IO.ofExcept (← IO.wait observation)
      let timed ← if let some other := otherObservation then do
          let witnessed ← IO.ofExcept (← IO.wait other)
          pure (witnessed.fold (fun all occurrence result => all.insert occurrence result) timed)
        else pure timed
      let ended ← IO.monoMsNow
      let submitted ← posts.get
      let current ← DB.PageMap.pin initial.directory
      let companionCurrent ← companion.mapM fun (source,seed) =>
        return (← DB.PageMap.pin source.directory,seed)
      let mut results := #[]
      for result in readResults do
        let mut earlier := #[]
        for sample in ← IO.ofExcept result do
          if !sample.existing || sample.compacted then earlier := #[]
          results := results.push
            (← streamReadResult privateDir (.mk workspace) documents reads topics initial current submitted
              companionCurrent timed earlier sample start probeDurable)
          earlier := earlier.push (context sample.reply)
      let writes := submitted.map fun post =>
        let time := timed[post.writer.occurrence]?
        Json.mkObj [("database",toJson post.database),("use",toJson post.writer.tool.useId),
          ("occurrence",toJson post.writer.occurrence),
          ("plannedMs",toJson (post.planned-start)),("postMs",toJson (post.submitted-start)),
          ("durableMs",toJson (time.map (fun write => write.durable-start))),
          ("durableRevision",toJson (time.map (·.revision))),
          ("readyMs",toJson ((time.bind (·.ready)).map (fun (ms,_) => ms-start))),
          ("readyRevision",toJson ((time.bind (·.ready)).map Prod.snd))]
      require ((← residentModel endpoint) == pid) "encoder changed during continuous traffic"
      let misrouted ← misroutedStreamWrites initial current submitted
      let otherMisrouted ← match companion,companionCurrent with
        | some (before,_),some (after,_) => misroutedStreamWrites before after submitted
        | _,_ => pure 0
      let report := Json.mkObj [("runtimeSha256",toJson digest),("conversations",toJson conversations),
        ("initialRevision",toJson initial.head.revision),("initialRoot",toJson (initial.head.root.map (·.checksum))),
        ("questionSha256",toJson (questions.map fun (_,prompt) => Sha256.hex prompt.toUTF8)),
        ("primary",toJson initial.head),("companion",toJson (companion.map (·.1.head))),
        ("misroutedWrites",toJson (misrouted+otherMisrouted)),
        ("rounds",toJson rounds),("roundMs",toJson gap),("elapsedMs",toJson (ended-start)),
        ("expectedPosts",toJson ((if conversations then 5 else 6)*rounds)),("writes",toJson writes),("reads",toJson results)]
      IO.FS.writeFile (root / "result.json") report.compress
      IO.println report.compress
    finally
      drainBy.set (some 0)
      shutdown process
    return endpoint
  Plugin.Daemon.awaitStopped endpoint

private def recordedOccurrence (privateDir : FilePath) (occurrence : Occurrence) :
    IO (Plugin.ToolEvent × Occurrence) := do
  let directory := privateDir / "sessions" / occurrence.session
  let files : Plugin.SessionFiles := ⟨directory,directory / "state.json",directory / "pending.json",directory / "state"⟩
  let some (tool,_) ← Plugin.readNativeTool? (Plugin.toolReceiptPath files occurrence.turn occurrence.useId) |
    throw (IO.userError s!"missing native tool receipt for {occurrence.useId}")
  require (tool.useId == occurrence.useId && tool.name == "functions.exec_command") "unrelated native tool receipt"
  return (tool,occurrence)

private def recordedObservation (privateDir writer : FilePath) (useId : String) :
    IO (Plugin.ToolEvent × Occurrence) :=
  recordedOccurrence privateDir ⟨trafficWriterSession writer,"first",useId⟩

private def recordedProbe (run : FilePath) (number : Nat) : IO (Plugin.ToolEvent × Occurrence) :=
  recordedObservation (run / "reader") (run / s!"writer-{(number-1)%6}") s!"traffic-{number}"

/-- Recheck the final DBs after all hooks have exited. A missing observation
in the timed sampler may still be present in the committed project. -/
private def auditTeamWrites (run primaryPath : FilePath) : IO Unit := do
  let report ← readJson (run / "result.json")
  require (report.getObjValD "conversations" == toJson true) "expected a conversation workload"
  let primary ← DB.PageMap.pin primaryPath
  let companion ← DB.PageMap.pin (run / "companion" / "work.egg")
  let snapshots := #[primary,companion]
  let inventories ← snapshots.mapM fun snapshot => do
    let (docs,_) ← loadEvidence snapshot
    return (snapshot.head.identity,docs)
  let writes ← IO.ofExcept (report.getObjValAs? (Array Json) "writes")
  let mut rows := #[]
  for write in writes do
    let database ← IO.ofExcept (write.getObjValAs? String "database")
    let occurrence ← IO.ofExcept (write.getObjValAs? Occurrence "occurrence")
    let receipt ← try some <$> recordedOccurrence (run / "reader") occurrence catch _ => pure none
    let stored := receipt.any fun (tool,_) => inventories.any fun (identity,docs) =>
      identity == database && docs.any fun doc => doc.occurrences.contains occurrence &&
        doc.workText == some (Plugin.canonicalToolWork tool) && doc.source == some tool.response
    rows := rows.push (Json.mkObj [("database",toJson database),("occurrence",toJson occurrence),
      ("receipt",toJson receipt.isSome),("stored",toJson stored),
      ("observedDuringRun",toJson (write.getObjValD "durableMs" != Json.null))])
  for snapshot in snapshots do
    require ((← DB.PageMap.pin snapshot.directory).head == snapshot.head) "team DB moved during final audit"
  IO.println (toJson rows).compress

private def receiptCut (latest : DB.PageMap.Snapshot) (basis : DB.PageMap.Head)
    (roots : Array String) : IO DB.PageMap.Snapshot := do
  let mut current := latest
  let mut found := none
  for _ in [:latest.head.revision-basis.revision+1] do
    if current.head.root.any (fun root => roots.contains root.checksum) then
      require found.isNone "multiple publication cuts for the same observation database"
      found := some current
    if current.head.revision ≤ basis.revision then break
    let previous ← Persistence.Store.readPublication current current.head.revision
    current := {current with head := previous.parent}
  require (current.head == basis) "receipt database left its frozen publication history"
  let some cut := found | throw (IO.userError "observation database has no publication in the hook receipt")
  return cut

/-- Count recent observations at the exact authorized source cuts in stdout's
receipt, including probes where the other project advanced concurrently. -/
private def auditSharedCuts (trial run : FilePath) : IO Unit := do
  let report ← readJson (run / "result.json")
  let primary ← DB.PageMap.pin (trial / "work.egg")
  let companion ← DB.PageMap.pin (run / "companion" / "work.egg")
  let primaryBasis ← IO.ofExcept (report.getObjValAs? DB.PageMap.Head "primary")
  let companionBasis ← IO.ofExcept (report.getObjValAs? DB.PageMap.Head "companion")
  let reads ← IO.ofExcept (report.getObjValAs? (Array Json) "reads")
  let writes ← IO.ofExcept (report.getObjValAs? (Array Json) "writes")
  let mut audited := #[]
  for cell in ← run.readDir do
    unless cell.fileName.startsWith "read-" do continue
    let saved ← readJson (cell.path / "result.json")
    let .ok number := saved.getObjValAs? Nat "observation" | continue
    require (reads.contains saved) "observation was not part of the recorded probe set"
    let (db,writer,useId,relative) ← if number == 0 then
        let seed := run / "companion" / "seed"
        pure (companionBasis.identity,seed,"traffic-original","CompanionInitial.cpp")
      else do
        let useId := s!"traffic-{number}"
        let #[write] := writes.filter (fun row => row.getObjValD "use" == toJson useId)
          | throw (IO.userError "ambiguous observed operation")
        let db ← IO.ofExcept (write.getObjValAs? String "database")
        let writer := run / s!"writer-{(number-1)%6}"
        pure (db,writer,useId,continuousFile number)
    let allowed ← IO.ofExcept (saved.getObjValAs? (List String) "allowedDatabases")
    require (allowed.contains db && allowed.eraseDups == allowed &&
      allowed.all (fun id => id == primaryBasis.identity || id == companionBasis.identity))
      "probe's observation database was not authorized"
    let (latest,basis) ← if db == primaryBasis.identity then pure (primary,primaryBasis)
      else if db == companionBasis.identity then pure (companion,companionBasis)
      else throw (IO.userError "foreign observation database")
    let reply ← readJson (cell.path / "UserPromptSubmit.json")
    let body := context reply
    let session ← IO.ofExcept (saved.getObjValAs? String "session")
    let turn ← IO.ofExcept (saved.getObjValAs? String "turn")
    let trace ← checkedTrace (run / "reader") session reply none turn (publicationSources := allowed)
    let roots ← IO.ofExcept (trace.getObjValAs? (Array String) "sourcePublications")
    let reported := saved.getObjValD "sourcePublications"
    require (saved.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) &&
      (reported == Json.null || reported == toJson roots)) "probe summary differs from the actual hook reply"
    let snapshot ← receiptCut latest basis roots
    let (tool,occurrence) ← recordedObservation (run / "reader") writer useId
    let work := Plugin.canonicalToolWork tool
    let payload ← IO.ofExcept (Json.parse tool.response >>= (·.getObjValAs? String "output"))
    let bytes := payload.toUTF8
    let file : File := ⟨relative,OriginalEvidence.fingerprint bytes,bytes.size⟩
    let image ← OriginalEvidence.load writer file
    let accepts := fun (doc : Document) => doc.workText == some work &&
      doc.source == some tool.response && doc.occurrences.contains occurrence
    let seen ← observedRows snapshot image occurrence accepts body
    let claimed ← IO.ofExcept ((saved.getObjValD "coverage").getObjValAs? Nat "verifiedRows")
    require (seen.getD 0 == claimed) "final database and exact receipt cut give different original coverage"
    audited := audited.push (Json.mkObj [("observation",toJson number),("database",toJson db),
      ("revision",toJson snapshot.head.revision),("root",toJson (snapshot.head.root.map (·.checksum))),
      ("originalPresent",toJson seen.isSome),("verifiedRows",toJson (seen.getD 0))])
  require (audited.size == (reads.filter (fun row => row.getObjValD "observation" != Json.null)).size)
    "some recorded observation probes were missing"
  IO.println (toJson audited).compress

/-- Verify that the original was present in the queried cut and absent from
the exact prepared cut supplied by the provider. A sampling timestamp alone
does not establish absence from a publication. -/
private def auditDurableCuts (trial run : FilePath) : IO Unit := do
  let report ← readJson (run / "result.json")
  let primary ← DB.PageMap.pin (trial / "work.egg")
  let companion ← if report.getObjValD "companion" != Json.null then
    some <$> DB.PageMap.pin (run / "companion" / "work.egg") else pure none
  let writes ← IO.ofExcept (report.getObjValAs? (Array Json) "writes")
  let requests ← IO.ofExcept (report.getObjValAs? (Array Json) "reads")
  let mut checked := #[]
  for cell in (← run.readDir).filter (·.fileName.startsWith "read-") do
    let request ← readJson (cell.path / "result.json")
    let .ok number := request.getObjValAs? Nat "observation" | continue
    if number == 0 then continue
    require (requests.contains request) "unknown durable probe"
    let #[write] := writes.filter (fun row => row.getObjValD "use" == toJson s!"traffic-{number}") |
      throw (IO.userError "durable probe must identify one recorded write")
    let database ← IO.ofExcept (write.getObjValAs? String "database")
    let allowed ← IO.ofExcept (request.getObjValAs? (List String) "allowedDatabases")
    let some extent := (primary :: companion.toList).find? (fun source => source.head.identity == database) |
      throw (IO.userError "durable probe refers to another project")
    require (allowed.contains database) "durable probe used an unauthorized project"
    let reply ← readJson (cell.path / "UserPromptSubmit.json")
    let session ← IO.ofExcept (request.getObjValAs? String "session")
    let turn ← IO.ofExcept (request.getObjValAs? String "turn")
    let trace ← checkedTrace (run / "reader") session reply none turn
      (keyedSources := [database]) (publicationSources := [database])
    let #[view] ← IO.ofExcept (trace.getObjValAs? (Array Json) "keyedViews") |
      throw (IO.userError "missing durable probe source view")
    let delta := view.getObjValD "publicationDelta"
    if delta == Json.null then continue
    let basis ← IO.ofExcept (delta.getObjValAs? DB.PageMap.Head "preparedSource")
    let cut ← IO.ofExcept (delta.getObjValAs? DB.PageMap.Head "source")
    let roots ← IO.ofExcept (trace.getObjValAs? (Array String) "sourcePublications")
    let body := context reply
    require (trace.getObjValD "semantic" == toJson "completed" && basis.identity == database &&
      cut.identity == database && cut.root.any (fun root => roots.contains root.checksum) &&
      request.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8)) "inconsistent durable probe receipt"
    let readView := view.getObjValD "readView"
    if readView != Json.null then
      require (readView.getObjValD "numerical" == toJson true &&
        readView.getObjValD "selectedRevision" == toJson basis.revision &&
        readView.getObjValD "sourceRevision" == toJson cut.revision) "inconsistent numerical receipt"
    let some old ← DB.PageMap.HistoryReader.make? extent basis |
      throw (IO.userError "prepared probe head is unavailable")
    let some requested ← DB.PageMap.HistoryReader.make? extent cut |
      throw (IO.userError "requested probe head is unavailable")
    let some change ← SourceDelta.read? requested.snapshot basis |
      throw (IO.userError "unverified probe lineage")
    let (tool,occurrence) ← if report.getObjValD "conversations" == toJson true then do
      let occurrence ← IO.ofExcept (write.getObjValAs? Occurrence "occurrence")
      require (occurrence.useId == s!"traffic-{number}") "different conversation occurrence"
      recordedOccurrence (run / "reader") occurrence
    else recordedProbe run number
    let work := Plugin.canonicalToolWork tool
    let reader ← Persistence.Store.NodeReader.new requested.snapshot
    let mut originals := #[]
    for candidate in ← SourceDelta.documents requested.snapshot change.owners do
      let doc ← Build.document reader candidate.owner
      if doc.occurrences.contains occurrence && doc.workText == some work && doc.source == some tool.response then
        if (← old.snapshot.get (Persistence.Store.key "candidate" candidate.owner)).isNone then
          originals := originals.push candidate.owner
    checked := checked.push (Json.mkObj [("number",toJson number),("database",toJson database),
      ("crossProject",toJson (decide (allowed.length > 1))),("basis",toJson basis.revision),
      ("source",toJson cut.revision),("newOwners",toJson originals),
      ("rows",request.getObjValD "coverage" |>.getObjValD "verifiedRows")])
  IO.println (toJson checked).compress

/-- Attribute exact emitted bytes and construct a diagnostic projection from
unchanged whole frames for the named file. Grounded tool excerpts outside
these frames are counted separately, regardless of their content. -/
private def sharedPacketLoad (body path : String) : IO (Nat × String) := do
  let wrapper := CanonicalSource.Packet.wrapper
  let footer := CanonicalSource.Packet.footer
  let mut shared := 0
  let mut retained := #[]
  for block in (body.splitOn wrapper).drop 1 do
    let [inside,_] := block.splitOn footer | throw (IO.userError "ambiguous shared source block")
    shared := shared + wrapper.utf8ByteSize + inside.utf8ByteSize + footer.utf8ByteSize
    let frames := inside.splitOn "END SOURCE\n"
    require (frames.getLast? == some "") "incomplete source frame"
    for frame in frames.dropLast do
      let header := (frame.splitOn "\n").head!.dropPrefix? "SOURCE "
      let some header := header | throw (IO.userError "missing source frame header")
      let file ← IO.ofExcept (Json.parse header.toString >>= fromJson? (α := File))
      require file.valid "invalid rendered file reference"
      if file.relative == path then retained := retained.push (frame ++ "END SOURCE\n")
  require (shared ≤ body.utf8ByteSize) "shared frames exceed published packet"
  let projection := if retained.isEmpty then "" else wrapper ++ String.join retained.toList ++ footer
  return (shared,projection)

private def auditRecentPacketLoads (run : FilePath) : IO Unit := do
  let mut measured := #[]
  for cell in (← run.readDir).filter (·.fileName.startsWith "read-") do
    let sample ← readJson (cell.path / "result.json")
    let .ok number := sample.getObjValAs? Nat "observation" | continue
    let path := continuousFile number
    let turn ← IO.ofExcept (sample.getObjValAs? String "turn")
    let session ← IO.ofExcept (sample.getObjValAs? String "session")
    let request ← readJson (cell.path / "UserPromptSubmit.input.json")
    let prompt ← IO.ofExcept (request.getObjValAs? String "prompt")
    require (prompt.contains path) "named-file probe prompt differs"
    let reply ← readJson (cell.path / "UserPromptSubmit.json")
    let trace ← checkedTrace (run / "reader") session reply
      (turn := turn) (stages := ["direct-work-evidence","original-query-postings"])
    let body := context reply
    require (sample.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8))
      "published body differs from original coverage audit"
    let (shared,projection) ← sharedPacketLoad body path
    let (tool,occurrence) ← recordedProbe run number
    let original ← IO.ofExcept (Json.parse tool.response >>= (·.getObjValAs? String "output"))
    let file : File := ⟨path,ObservedSourceImage.fingerprint original.toUTF8,original.utf8ByteSize⟩
    let lines := textLines original
    let spellings := sharedSpellings projection
    let kept := #[2,3].filter fun number =>
      lines[number-1]?.any fun line => spellings.any fun row =>
        row.file == file && row.number == number && row.code == line.text &&
          row.origins.any (fun (_,_,_,seen) => seen == occurrence)
    let targeted := trace.getObjValD "direct-work-evidence"
    measured := measured.push (Json.mkObj [
      ("observation",toJson number),("bodySha256",sample.getObjValD "bodySha256"),
      ("bodyBytes",toJson body.utf8ByteSize),("allSharedSourceBytes",toJson shared),
      ("otherPacketBytes",toJson (body.utf8ByteSize-shared)),
      ("namedFileProjectionBytes",toJson projection.utf8ByteSize),
      ("namedFileProjectionLineNumbers",toJson kept),
      ("publishedRequiredRows",(sample.getObjValD "coverage").getObjValD "verifiedRows"),
      ("directStage",targeted),("queryPostings",trace.getObjValD "original-query-postings")])
  IO.println (toJson measured).compress

private def copyDirectory (source destination : FilePath) : IO Unit := do
  let options := if System.Platform.isOSX then #["-cR"] else #["-R"]
  let copy ← IO.Process.output {cmd := "cp", args := options ++ #[source.toString,destination.toString]}
  require (copy.exitCode == 0) s!"cannot copy study input: {copy.stderr}"

/-- Prepare the same role and indexes the answering session will see, while
    leaving the common input publication and its private preparation intact. -/
private def answeringView (trial cell db : FilePath) (head : DB.PageMap.Head) :
    IO (FilePath × Option String) := do
  let replica := cell / "work.egg"
  copyDirectory db replica
  let config := trial / "config.toml"
  let text ← IO.FS.readFile config
  let before ← IO.ofExcept (Config.resolve (← Config.parse config text) "work")
  require (before.read.map (·.path) == [db] && before.write.map (·.path) == some db)
    "expected the answering arm to read and write the study DB"
  let localText := text.replace (toJson db.toString).compress (toJson replica.toString).compress
  let after ← IO.ofExcept (Config.resolve (← Config.parse (cell / "config.toml") localText) "work")
  let relocate := fun (egg : Config.Egg) => {egg with path := replica}
  require (after == {before with read := before.read.map relocate, write := before.write.map relocate})
    "the probe profile differs from the answering arm"
  let cache := trial / "private" / "read-cache" / head.identity
  if ← cache.isDir then
    IO.FS.createDirAll (cell / "reader/read-cache")
    copyDirectory cache (cell / "reader/read-cache" / head.identity)
  require ((← DB.PageMap.pin replica).head == head) "copied a different publication"
  return (replica,some localText)

/-- The frozen requirement is used only by this offline feasibility check.
The saved reply is kept byte for byte and the original rows are appended in
the same shared-source representation used by delivery. -/
private def auditOriginalAppend (trial workspace manifest receipt : FilePath)
    (topicNumber : Nat) (name : String) : IO Unit := do
  let snapshot ← DB.PageMap.pin (trial / "work.egg")
  let audit ← storedAudit (← readJson manifest)
  require (audit.getObjValD "head" == toJson snapshot.head) "different frozen source publication"
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let #[topic] := topics.filter (fun item => item.getObjValD "topic" == toJson topicNumber) |
    throw (IO.userError "expected a unique frozen question")
  let targets ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let some required := targets.units.find? (·.names.contains name) | throw (IO.userError "unknown frozen requirement")
  let some range := required.alternatives.find? (·.file?.isSome) | throw (IO.userError "no checked file alternative")
  let some cache ← CanonicalSource.Cache.pinShared? snapshot | throw (IO.userError "missing pinned source rows")
  let some original ← cache.resolve? range | throw (IO.userError "missing frozen source interval")
  let published := (← readJson (receipt / "published.json")).getObjValD "data"
  let raw ← IO.ofExcept (published.getObjValAs? String "output")
  require (published.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8)) "hook receipt digest mismatch"
  let body := context (← IO.ofExcept (Json.parse raw))
  let (documents,reads) ← loadEvidence snapshot
  let before ← coverageOf workspace snapshot topic documents reads body
  require ((before.getObjValD "missing").getArr?.toOption.any (·.contains (toJson required.names)))
    "requirement already delivered in the saved reply"
  let part : CanonicalSource.Delivery.Part := {rows := original.rows}
  let appended := body ++ "\n\n" ++ part.render
  let after ← coverageOf workspace snapshot topic documents reads appended
  let allowance ← promptBudget
  IO.println (Json.mkObj [("requirement",toJson name),("source",toJson range),
    ("bodySha256",toJson (Sha256.hex body.toUTF8)),("chars",toJson [body.length,appended.length]),
    ("bytes",toJson [body.utf8ByteSize,appended.utf8ByteSize]),
    ("fits",toJson (decide (appended.length ≤ allowance ∧ appended.utf8ByteSize ≤ Config.nativeHandoffBytes))),
    ("before",before),("after",after)]).compress

/-- Read the actual Responses request sent by the local App Server. Parse each
text part in isolation so that a previous frame cannot authenticate a new one. -/
private def providerTexts (body : Json) : IO (Array String × Option String) := do
  let input ← IO.ofExcept (body.getObjValAs? (Array Json) "input")
  require (body.getObjValD "previous_response_id" == Json.null)
    "provider input refers to history outside this capture"
  let mut texts := #[]
  let mut latestUserText := none
  for item in input do
    if item.getObjValD "type" != toJson "message" then continue
    let parts ← IO.ofExcept (item.getObjValAs? (Array Json) "content")
    for part in parts do
      if part.getObjValD "type" != toJson "input_text" then continue
      let text ← IO.ofExcept (part.getObjValAs? String "text")
      texts := texts.push text
      if item.getObjValD "role" == toJson "user" then latestUserText := some text
  if let .ok instructions := body.getObjValAs? String "instructions" then
    texts := texts.push instructions
  return (texts,latestUserText)

private def promptPublication (dataRoot : FilePath) (source : DB.PageMap.Snapshot) (turn : String) :
    IO String := do
  let mut found := #[]
  for entry in ← (dataRoot / "receipts").readDir do
    let requestFile := entry.path / "request.json"
    unless ← requestFile.pathExists do continue
    let req := (← readJson requestFile).getObjValD "data"
    unless req.getObjValD "event" == toJson "UserPromptSubmit" &&
        req.getObjValD "turn" == toJson turn do continue
    let published := (← readJson (entry.path / "published.json")).getObjValD "data"
    let stdout ← IO.ofExcept (published.getObjValAs? String "output")
    require (published.getObjValD "replyComplete" == toJson true &&
      published.getObjValD "sha256" == toJson (Sha256.hex stdout.toUTF8))
      "native prompt receipt is incomplete or differs from stdout"
    let reply ← IO.ofExcept (Json.parse stdout)
    let body := ((reply.getObjValD "hookSpecificOutput").getObjValAs? String "additionalContext").toOption.getD ""
    unless body.isEmpty do
      let publications ← checkedSourcePublications entry.path [source.head.identity]
      require (some publications == source.head.root.map (fun root => [root.checksum]))
        "native prompt read a different source publication"
    let trace := (← readJson (entry.path / "search.json")).getObjValD "data" |>.getObjValD "trace"
    require (trace.getObjValD "semantic" == toJson "completed") "native prompt search did not complete"
    found := found.push body
  let #[body] := found | throw (IO.userError "expected one native prompt receipt for this turn")
  return body

private def auditProviderReplay (trial workspace manifest wave dataRoot : FilePath) : IO Unit := do
  let db := trial / "work.egg"
  let snapshot ← DB.PageMap.pin db
  let frozen ← readJson manifest
  let audit ← storedAudit frozen
  require (audit.getObjValD "head" == toJson snapshot.head) "different source publication"
  checkWarm trial db snapshot
  let (documents,base) ← loadEvidence snapshot
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let hashes ← IO.ofExcept (frozen.getObjValAs? (Array String) "followupPromptSha256")
  let records ← IO.ofExcept (fromJson? (α := Array Json) (← readJson (wave / "turns.json")))
  let mut results := #[]
  for record in records do
    let topicNumber ← IO.ofExcept (record.getObjValAs? Nat "topic")
    let #[topic] := topics.filter (fun item => item.getObjValD "topic" == toJson topicNumber)
      | throw (IO.userError "no frozen requirements for this prompt")
    let turn ← IO.ofExcept (record.getObjValAs? String "turn")
    let prompt ← IO.ofExcept (record.getObjValAs? String "prompt")
    require (hashes[topicNumber-1]? == some (Sha256.hex prompt.toUTF8)) "different frozen inquiry"
    let label ← IO.ofExcept (record.getObjValAs? String "label")
    let file ← IO.ofExcept (record.getObjValAs? String "request")
    require (file.startsWith "request-" && file.endsWith ".json" && !file.contains '/') "invalid capture name"
    let provider ← readJson (wave / "provider" / file)
    require (provider.getObjValD "condition" == toJson label) "request belongs to a different capture"
    let thread ← IO.ofExcept (record.getObjValAs? String "thread")
    let body := provider.getObjValD "body"
    require (body.getObjValD "prompt_cache_key" == toJson thread) "provider request belongs to a different thread"
    let (texts,latestUserText) ← providerTexts body
    require (latestUserText == some prompt) "latest user message differs from the frozen prompt"
    let #[run] ← IO.ofExcept (record.getObjValAs? (Array Json) "promptHooks")
      | throw (IO.userError "expected one actual prompt callback")
    require (run.getObjValD "eventName" == toJson "userPromptSubmit" &&
      run.getObjValD "status" == toJson "completed") "captured prompt callback did not complete"
    let entries ← IO.ofExcept (run.getObjValAs? (Array Json) "entries")
    let contexts := entries.filterMap fun item =>
      if item.getObjValD "kind" != toJson "context" then none else (item.getObjValAs? String "text").toOption
    let native ← promptPublication dataRoot snapshot turn
    let hook ← coverageOf workspace snapshot topic documents base native
    let (_,onWire,_) ← streamCoverage workspace snapshot topic documents base texts ""
    results := results.push (Json.mkObj [("label",toJson label),("status",record.getObjValD "status"),
      ("turn",toJson turn),("hookMs",run.getObjValD "durationMs"),("nativeBytes",toJson native.utf8ByteSize),
      ("nativeSha256",toJson (Sha256.hex native.toUTF8)),
      ("callbackContainsNative",toJson (!native.isEmpty && contexts.any (·.contains native))),
      ("inputContainsNative",toJson (!native.isEmpty && texts.any (·.contains native))),
      ("direct",hook),("actualProviderInput",onWire)])
  require ((← DB.PageMap.pin db).head == snapshot.head) "source changed during provider audit"
  IO.println (toJson results).compress

private def auditFrozenProbeOffers (trial manifest : FilePath) (cells : List String) : IO Unit := do
  let source ← DB.PageMap.pin (trial / "work.egg")
  let frozen ← storedAudit (← readJson manifest)
  require (frozen.getObjValD "head" == toJson source.head) "different frozen source"
  let topics ← IO.ofExcept (frozen.getObjValAs? (Array Json) "topics")
  let rows ← cells.mapM fun name => do
    let cell : FilePath := .mk name
    let some session := cell.fileName | throw (IO.userError "missing probe session")
    let result ← readJson (cell / "result.json")
    let reply ← readJson (cell / "UserPromptSubmit.json")
    require (result.getObjValD "bodySha256" == toJson (Sha256.hex (context reply).toUTF8))
      "probe result differs from the actual reply"
    let trace ← checkedTrace (cell / "reader") session reply (some source.head.identity)
      (stages := ["source-selection"]) (publicationSources := [source.head.identity])
    let #[topic] := topics.filter (fun item => item.getObjValD "topic" == result.getObjValD "topic")
      | throw (IO.userError "unrecognized frozen topic")
    let selection ← auditOfferCoverage source topic trace
    let provenance := trace.getObjValD "source-selection"
    return Json.mkObj [("result", result), ("selection", selection),
      ("focusedOwners", provenance.getObjValD "choices"), ("nominatedOwners", provenance.getObjValD "nominated")]
  require ((← DB.PageMap.pin source.directory).head == source.head) "source moved during offer audit"
  IO.println (toJson rows).compress

def main (args : List String) : IO Unit := do
  if let "audit-frozen-probe-offers" :: trial :: manifest :: cells := args then
    return ← auditFrozenProbeOffers (.mk trial) (.mk manifest) cells
  if let [mode,trial,workspace,manifest,installation,digest,count,output] := args then
    if ["frozen-shared-readers","frozen-independent-readers"].contains mode then
      return ← frozenReadWave trial workspace manifest installation digest count output
        (mode == "frozen-independent-readers")
  if let [mode,count,installation,digest,output] := args then if
      mode == "project-cases" || mode == "project-cases-concurrent" then
    let some users := count.toNat? | throw (IO.userError "invalid case user count")
    return ← projectCases users installation digest output (mode == "project-cases-concurrent")
  if let ["audit-provider-replay",trial,workspace,manifest,wave,dataRoot] := args then
    return ← auditProviderReplay (.mk trial) (.mk workspace) (.mk manifest) (.mk wave) (.mk dataRoot)
  if let ["audit-original-append",trial,workspace,manifest,receipt,topic,name] := args then
    let some number := topic.toNat? | throw (IO.userError "invalid frozen topic number")
    return ← auditOriginalAppend (.mk trial) (.mk workspace) (.mk manifest) (.mk receipt) number name
  if let [mode,trial,workspace,manifest,wave,count] := args then if
      ["audit-burst","audit-stored-burst","audit-stored-offers"].contains mode then
    let some clients := count.toNat? | throw (IO.userError "invalid client count")
    require (0 < clients && clients ≤ 16) "invalid local wave size"
    let t := FilePath.mk trial
    let db := t / "work.egg"
    let snapshot ← DB.PageMap.pin db
    let frozen ← readJson (.mk manifest)
    let audit ← if mode == "audit-burst" then frozenAudit frozen false else storedAudit frozen
    let inspectOffers := mode == "audit-stored-offers"
    require (audit.getObjValD "head" == toJson snapshot.head) "different source publication"
    checkWarm t db snapshot
    let (documents,reads) ← loadEvidence snapshot
    let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
    let root := FilePath.mk wave
    let stages := if inspectOffers then ["source-selection"] else []
    let mut rows := #[]
    for i in [:clients] do
      let session := s!"llvm-client-{i}"
      let n := i % 3 + 1
      let #[topic] := topics.filter (fun item => item.getObjValD "topic" == toJson n)
        | throw (IO.userError "missing or ambiguous topic")
      let path := root / session / "UserPromptSubmit.json"
      let base := Json.mkObj [("client",toJson i),("topic",toJson n)]
      if !(← path.pathExists) then
        require (!inspectOffers) "offer audit requires actual hook stdout"
        rows := rows.push (base.setObjVal! "stdout" (toJson false))
        continue
      let reply ← readJson path
      let trace ← checkedTrace (root / "reader") session reply (some snapshot.head.identity) (stages := stages)
      let body ← if inspectOffers then
        IO.ofExcept ((reply.getObjValD "hookSpecificOutput").getObjValAs? String "additionalContext")
        else pure (context reply)
      let report := Json.mergeObj base (Json.mkObj [("stdout",toJson true),
        ("semantic",trace.getObjValD "semantic"),("warmRequests",trace.getObjValD "warmRequests"),
        ("coverage",← coverageOf (.mk workspace) snapshot topic documents reads body),("bodySha256",toJson (Sha256.hex body.toUTF8))])
      let report ← if inspectOffers then do
        let targets ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
        let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
        let originals ← OriginalEvidence.displayedOriginals (.mk workspace) snapshot.head.identity
          documents targets bindings body
        let report := report.setObjVal! "offerCoverage" (← auditOfferCoverage snapshot topic trace)
        pure (report.setObjVal! "displayedOriginalBindings" (toJson originals.bindings))
      else pure report
      rows := rows.push report
    require ((← DB.PageMap.pin db).head == snapshot.head) "source changed during review"
    IO.println (toJson rows).compress
    return
  if let ["verify-warm-reader",db,cell] := args then
    let path := FilePath.mk cell
    let some session := path.fileName | throw (IO.userError "expected a probe directory")
    let source ← DB.PageMap.pin (.mk db)
    discard <| checkedTrace (path / "reader") session (← readJson (path / "UserPromptSubmit.json")) source.head.identity
    IO.println "verified"
    return
  let (interrupted,args) := match args with
    | "interrupted-prefix" :: rest => (true,rest)
    | _ => (false,args)
  let (paraphrases,args) := match args with
    | "paraphrase" :: path :: sha :: rest => (some (FilePath.mk path,sha),rest)
    | _ => (none,args)
  if let ["stored-mixed-projects",trial,workspace,manifest,installation,digest,count,other,output] := args then
    let some companion := other.toNat? | throw (IO.userError "invalid companion client count")
    require (!interrupted && 0 < companion) "expected a companion project with readers"
    return ← burst trial workspace manifest installation digest count output false true true true paraphrases companion
  if let ["stored-project-waves",trial,workspace,manifest,installation,digest,count,other,repeats,output] := args then
    require (!interrupted && paraphrases.isNone) "project waves require the frozen original prompts"
    return ← sustained trial workspace manifest installation digest count other repeats output
  if let ["stored-continuous-traffic",trial,workspace,manifest,installation,digest,rounds,gap,output] := args then
    require (!interrupted && paraphrases.isNone) "continuous traffic requires frozen original prompts"
    return ← continuous trial workspace manifest installation digest rounds gap output
  if let ["stored-continuous-durable-probes",trial,workspace,manifest,installation,digest,rounds,gap,output] := args then
    require (!interrupted && paraphrases.isNone) "durable probes require frozen original prompts"
    return ← continuous trial workspace manifest installation digest rounds gap output (probeDurable := true)
  if let [mode,trial,workspace,manifest,installation,digest,rounds,gap,output] := args then
    if ["stored-continuous-projects-durable","stored-team-chats"].contains mode then
      require (!interrupted) "continuous durable probes require a stored-publication freeze"
      return ← continuous trial workspace manifest installation digest rounds gap output
        (twoProjects := true) (exerciseLifecycle := true) (probeDurable := true) (paraphrases := paraphrases)
        (conversations := mode == "stored-team-chats")
  if let ["audit-durable-probe-cuts",trial,output] := args then
    return ← auditDurableCuts (.mk trial) (.mk output)
  if let ["audit-team-writes",run,primary] := args then
    return ← auditTeamWrites (.mk run) (.mk primary)
  if let ["audit-shared-probe-cuts",trial,output] := args then
    return ← auditSharedCuts (.mk trial) (.mk output)
  if let ["audit-recent-packet-loads",output] := args then
    return ← auditRecentPacketLoads (.mk output)
  if let [mode,trial,workspace,manifest,installation,digest,rounds,gap,output] := args then
    if mode == "stored-continuous-projects" || mode == "stored-continuous-projects-lifecycle" then
      require (!interrupted && paraphrases.isNone) "continuous projects require frozen original prompts"
      return ← continuous trial workspace manifest installation digest rounds gap output true
        (mode == "stored-continuous-projects-lifecycle")
  if let ["inspect-shared-write-burst",trial,installation,digest,output,count] := args then
    return ← inspectWriteBurst trial installation digest output count
  if let ["stored-scheduled-write-waves",trial,workspace,manifest,installation,digest,count,writers,groups,gap,repeats,output] := args then
    let some simultaneous := writers.toNat? | throw (IO.userError "invalid simultaneous writer count")
    let some groupCount := groups.toNat? | throw (IO.userError "invalid writer group count")
    let some gapMs := gap.toNat? | throw (IO.userError "invalid group interval")
    require (!interrupted && paraphrases.isNone && simultaneous > 0 && groupCount > 1 &&
      simultaneous*groupCount < 16 && gapMs > 0 && (groupCount-1)*gapMs < 30000)
      "scheduled writes require bounded, clocked groups and the frozen original prompts"
    return ← sustained trial workspace manifest installation digest count "0" repeats output
      (some (WriteBurst.groups simultaneous groupCount gapMs))
  if let [mode,trial,workspace,manifest,installation,digest,count,writers,gap,output] := args then
    if mode == "stored-shared-write-burst" || mode == "stored-shared-write-transition" then
      let some simultaneous := writers.toNat? | throw (IO.userError "invalid simultaneous writer count")
      let some gapMs := gap.toNat? | throw (IO.userError "invalid second group offset")
      require (!interrupted && paraphrases.isNone && 1 < simultaneous && gapMs < 30000 && 0 < gapMs)
        "shared write bursts need two competing groups and the frozen original prompts"
      return ← burst trial workspace manifest installation digest count output false true true true none 0 none
        (some (WriteBurst.groups simultaneous 2 gapMs (mode == "stored-shared-write-transition")))
  if let [mode,trial,workspace,manifest,installation,digest,count,output] := args then
    if mode == "burst" || mode == "burst-resident" || mode == "stored-burst" || mode == "stored-mixed" then
      let mixed := mode == "stored-mixed"
      let stored := mode == "stored-burst" || mixed
      require (!stored || !interrupted) "stored-burst uses its own diagnostic freeze"
      return ← burst trial workspace manifest installation digest count output
        interrupted (mode != "burst") stored mixed paraphrases
  let compactProbe := args.head? == some "stored-context-reset"
  let stored := args.head? == some "stored-publication" || compactProbe
  let diagnostic := args.head? == some "inspect-delivery" || stored
  let (answerPreflight,args) := match args with
    | "stored-publication" :: rest | "inspect-delivery" :: rest | "answer-preflight" :: rest => (true,rest)
    | "stored-context-reset" :: rest => (false,rest)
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
  let audit ← if stored then do
      require (!interrupted) "stored-publication uses its own diagnostic freeze"
      storedAudit frozen
    else if diagnostic then do
      let audit := frozen.getObjValD "storageInspection"
      require (!interrupted && frozen.getObjValD "audit" == Json.null &&
        audit.getObjValD "accepted" == toJson false && audit.getObjValD "terminalOriginalsVerified" == toJson true)
        "diagnostic needs verified terminal originals in a separate rejected-seed inspection"
      pure audit
    else frozenAudit frozen interrupted
  let db := t / "work.egg"
  let snapshot ← DB.PageMap.pin db
  require (audit.getObjValD "head" == toJson snapshot.head) "different seed snapshot"
  checkWarm t db snapshot
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let #[topic] := topics.filter (fun v => v.getObjValD "topic" == toJson n) | throw (IO.userError "ambiguous topic")
  let prompt ← IO.FS.readFile (t / "questions" / (number ++ ".txt"))
  let expected ← IO.ofExcept (frozen.getObjValAs? (Array String) "followupPromptSha256")
  require (expected[n-1]? == some (Sha256.hex prompt.toUTF8)) "different follow-up prompt"
  let (prompt,sessionPrefix) ← wording paraphrases snapshot n prompt
  let session := (if diagnostic then "inspect-" else "") ++ sessionPrefix ++ number ++ "-" ++ rep
  let results := if runtime.isEmpty then t else t / actualRuntime
  IO.FS.createDirAll results
  let cell := results / session
  IO.FS.createDir cell
  let privateDir := cell / "reader"
  let (probeDb,profileText) ← if answerPreflight then answeringView t cell db snapshot.head else pure (db,none)
  let process ← hookProcess cell exe installation privateDir probeDb workspace profileText
  let call := nativeHook process workspace session cell
  let ((reply,ms),continuation) ← try
      discard <| call "SessionStart" []
      try
        let started ← call "UserPromptSubmit" [("prompt",toJson prompt)]
        let continued ← if compactProbe then do
          discard <| call "PostCompact" [("trigger",toJson "auto")]
          let resume := cell / "compact"
          IO.FS.createDir resume
          some <$> nativeHook process workspace session resume "SessionStart"
            [("source",toJson "compact")] (omitTurn := true)
        else pure none
        pure (started,continued)
      finally discard <| call "SessionEnd" []
    finally
      shutdown process
  let identity := (← IO.getEnv "EGGSHELL_STUDY_WARM_RECEIPTS").map (fun _ => snapshot.head.identity)
  let trace ← checkedTrace privateDir session reply identity
  let body := (reply.getObjVal? "hookSpecificOutput" >>= (·.getObjValAs? String "additionalContext")).toOption.getD ""
  IO.FS.writeFile (cell / "body.txt") body
  let (documents,reads) ← loadEvidence snapshot
  let coverage ← coverageOf (.mk workspace) snapshot topic documents reads body
  if answerPreflight then
    require ((← DB.PageMap.pin probeDb).head == snapshot.head) "preflight changed the pinned input"
  require ((← DB.PageMap.pin db).head == snapshot.head) "read-only probe altered the publication"
  let result := Json.mkObj [("topic",toJson n),("rep",toJson rep),("elapsedMs",toJson ms),("bytes",toJson body.utf8ByteSize),
    ("handoffChars",toJson (← promptBudget)),("runtimeSha256",toJson actualRuntime),
    ("bodySha256",toJson (Sha256.hex body.toUTF8)),("promptSha256",toJson (Sha256.hex prompt.toUTF8)),
    ("sourceRoot",toJson (snapshot.head.root.map (·.checksum))),("semantic",trace.getObjValD "semantic"),
    ("warmRequests",trace.getObjValD "warmRequests"),("coverage",toJson coverage),
    ("withinDeadline",toJson (decide (ms < 30000))),("answerModelCalls",toJson (0 : Nat))]
  let result := if interrupted then result.setObjVal! "interruptedPrefix" (toJson true) else result
  let result := if diagnostic then result.setObjVal! "storageInspectionOnly" (toJson true) else result
  let result ← match continuation with
    | none => pure result
    | some (continued,elapsed) => do
      let search ← checkedCompactReceipt privateDir session continued
      let after := context continued
      let coverage ← coverageOf (.mk workspace) snapshot topic documents reads after
      pure (result.setObjVal! "compactionContinuation" (Json.mkObj [
        ("elapsedMs",toJson elapsed),("bodySha256",toJson (Sha256.hex after.toUTF8)),
        ("bytes",toJson after.utf8ByteSize),("coverage",coverage),("search",search)]))
  IO.FS.writeFile (cell / "result.json") result.compress
  IO.println result.compress

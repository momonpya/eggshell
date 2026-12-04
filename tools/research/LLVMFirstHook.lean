import Eggshell.SynapseBuild
import Eggshell.SynapseUsage
import Eggshell.Numerical
import Eggshell.Daemon
import Eggshell.Config
import Eggshell.Warm
import tools.research.OriginalEvidence
import tools.research.ArtifactHash

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction Eggshell.Research
open OriginalEvidence (loadEvidence)

private def require (b : Bool) (msg : String) : IO Unit := unless b do throw (IO.userError msg)

private def requireWriterFile (snapshot : DB.PageMap.Snapshot) : IO Unit := do
  let path := snapshot.directory / "writer"
  require (← FileSystem.regularMetadata? path).isSome
    s!"write traffic requires a writable project copy with its writer file: {snapshot.directory}"

private def readJson (p : FilePath) : IO Json := do IO.ofExcept (Json.parse (← IO.FS.readFile p))

private abbrev PromptReceipts := Std.HashMap (String × String) (Array FilePath)

private def promptReceipts (root : FilePath) : IO PromptReceipts := do
  let mut found : PromptReceipts := {}
  for entry in ← (root / "receipts").readDir do
    let req := (← readJson (entry.path / "request.json")).getObjValD "data"
    if req.getObjValD "event" != toJson "UserPromptSubmit" then continue
    let session ← IO.ofExcept (req.getObjValAs? String "session")
    let turn ← IO.ofExcept (req.getObjValAs? String "turn")
    let key := (session,turn)
    found := found.insert key ((found.getD key #[]).push entry.path)
  return found

private def checkedTrace (root : FilePath) (session : String) (reply : Json)
    (database : Option String := none) (turn : String := "first") (allowUnprepared := false)
    (recordFailure := false) (keyedSources : List String := []) (stages : List String := [])
    (receipts : Option PromptReceipts := none) : IO Json := do
  let directories ← match receipts with
    | some index => pure (index.getD (session,turn) #[])
    | none => pure ((← (root / "receipts").readDir).map (·.path))
  let mut traces := #[]
  for directory in directories do
    let readStage := fun (name : String) => do return (← readJson (directory / (name ++ ".json"))).getObjValD "data"
    let req ← readStage "request"
    if req.getObjValD "session" != toJson session || req.getObjValD "turn" != toJson turn ||
        req.getObjValD "event" != toJson "UserPromptSubmit" then continue
    let published ← readStage "published"
    let raw ← IO.ofExcept (published.getObjValAs? String "output")
    require (published.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) && (Json.parse raw).toOption == some reply)
      "published hook receipt differs from stdout"
    if recordFailure && !(← (directory / "search.json").pathExists) then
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
    let window := directory / "window-evidence.json"
    let trace ← if ← window.pathExists then
      pure (trace.setObjVal! "sourcePublications" ((← readStage "window-evidence").getObjValD "publications"))
      else pure trace
    let trace ← if ← (directory / "publication-readiness.json").pathExists then
      pure (trace.setObjVal! "publicationReadiness" (← readStage "publication-readiness"))
      else pure trace
    let trace ← if keyedSources.isEmpty then pure trace else do
      let readOptional := fun stage => do
        if ← (directory / (stage ++ ".json")).pathExists then readStage stage else pure Json.null
      let views ← keyedSources.mapM fun source => do
        let view ← readOptional ("keyed-vector-view-" ++ source)
        let delta ← readOptional ("keyed-source-delta-" ++ source)
        return Json.mkObj [("database",toJson source),("readView",view),("publicationDelta",delta)]
      pure (trace.setObjVal! "keyedViews" (toJson views))
    let trace ← stages.foldlM (fun trace stage => do
      if ← (directory / (stage ++ ".json")).pathExists then
        pure (trace.setObjVal! stage (← readStage stage))
      else pure trace) trace
    traces := traces.push trace
  let #[trace] := traces | throw (IO.userError "expected one native search receipt")
  return trace

private def promptBudget : IO Nat := do
  if let some specified ← IO.getEnv "EGGSHELL_STUDY_PACKET_CHARS" then
    let some budget := specified.toNat? | throw (IO.userError "invalid research packet allowance")
    require (budget > 0) "the research packet allowance must be positive"
    return budget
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
      ("HF_HUB_OFFLINE",some "1"),("PLUGIN_ROOT",none),("CODEX_THREAD_ID",none),("CODEX_TURN_ID",none)] }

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
private def withPrimedModel (process : IO.Process.SpawnArgs) (installation privateDir : FilePath)
    (action : Plugin.Daemon.Endpoint → Nat → IO α) : IO α := do
  let layout := MiniLM.layout installation
  let some python ← MiniLM.runtimePython? layout | throw (IO.userError "missing numerical runtime")
  let config : Numerical.Config := ⟨MiniLM.model,layout.models,python⟩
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
    let path := privateDir / "numerical" / config.key / "endpoint.json"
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
  file : File
  tool : Plugin.ToolEvent
  fields : List (String × Json)
  optionParts : List String
  query : String
  originalLine : String

private def captureTraffic (process : IO.Process.SpawnArgs) (workspace cell : FilePath)
    (session useId path : String) (optionParts : List String) (originalLine : String) : IO TrafficWriter := do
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
  let call := nativeHook process workspace.toString session cell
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
  return ⟨process,workspace,cell,session,⟨path,ObservedSourceImage.fingerprint source.toUTF8,source.utf8ByteSize⟩,
    tool,fields ++ [("tool_response",response)],optionParts,query,originalLine⟩

private def startTrafficWriter (writer exe installation privateDir db : FilePath) :
    IO (IO.Process.SpawnArgs × String) := do
  IO.FS.createDir writer
  let session := "llvm-writer-" ++ Sha256.hex writer.toString.toUTF8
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
  ⟨writer.session,"first",writer.tool.useId⟩

private def TrafficWriter.matches (writer : TrafficWriter) (doc : Document) : Bool :=
  doc.workText == some (Plugin.canonicalToolWork writer.tool) && doc.source == some writer.tool.response &&
    doc.occurrences.contains writer.occurrence

private def TrafficWriter.post (writer : TrafficWriter) : IO (Json × Nat) :=
  nativeHook writer.process writer.workspace.toString writer.session writer.cell "PostToolUse" writer.fields

private def waitForView (db : FilePath) (deadline : Nat)
    (accept : DB.PageMap.Snapshot → IO Bool) : IO (Option DB.PageMap.Snapshot) := do
  repeat
    if (← IO.monoMsNow) ≥ deadline then return none
    let current ← DB.PageMap.pin db
    if ← accept current then return some current
    IO.sleep 50
  return none

/-- The question's required lines are the option and result. A checked
enclosing block may also include the observed closing line. -/
private def coversTrafficLines (hit : ObservedLineIndex.OptionBlock) : Bool :=
  hit.first == 2 && 3 ≤ hit.last && hit.last ≤ 4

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
      if !hits.any coversTrafficLines then return false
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
    let writer : TrafficWriter := ⟨client,workspace,workspace,session,file,tool,[],parts,query,line⟩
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
  if writerCount > 0 then requireWriterFile snapshot
  let frozen ← readJson (.mk manifest)
  let audit ← if stored then storedAudit frozen else frozenAudit frozen interrupted
  if interrupted || stored then
    -- The independent oracle can inspect the frozen checkout even when the
    -- native client deliberately runs from an empty workspace.
    let oracle := (← IO.getEnv "EGGSHELL_STUDY_ORACLE_WORKSPACE").getD workspace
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
          | none => withPrimedModel process installation privateDir fun endpoint pid => pure (endpoint,pid)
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
          let trace ← checkedTrace privateDir session reply identity (if resumed then "after-prelude" else "first")
          let (covered,visible,_) ← streamCoverage (.mk workspace) snapshot topic documents reads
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
  let endpoint ← withPrimedModel process installation privateDir fun endpoint modelPid => do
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

/-- An atomic head replacement can change the old handle's metadata between
the two checks of a bounded read. Retry just that race, retaining the last
verified observations and propagating other storage failures. -/
private def samplePublishedMetadata (read : IO α) : IO α := do
  for _ in [:3] do
    try return ← read
    catch error =>
      match error with
      | .userError message =>
        unless message == "storage object mutated during read" do throw error
      | _ => throw error
    IO.sleep 5
  read

/-- Sample one lineage for all writers. Searching a prepared prefix is useful
even if another writer has already advanced the durable head. -/
private def observeStream (snapshot : DB.PageMap.Snapshot) (target : Plugin.IndexTarget)
    (posts : IO.Ref (Array StreamPost)) (drainBy : IO.Ref (Option Nat))
    (live : Option (IO.Ref StreamObservations) := none) : IO StreamObservations := do
  let mut previous := snapshot.head
  let mut writes : Std.HashMap Occurrence StreamWrite := {}
  let mut cursor := 0
  let mut unpublished : Std.HashMap Occurrence StreamPost := {}
  let mut unindexed : Std.HashMap Occurrence StreamPost := {}
  repeat
    let current ← samplePublishedMetadata (DB.PageMap.pin snapshot.directory)
    let submitted ← posts.get
    for post in submitted.extract cursor submitted.size do
      if post.database != snapshot.head.identity then continue
      let occurrence := post.writer.occurrence
      require (!writes.contains occurrence && !unpublished.contains occurrence) "duplicate traffic observation"
      unpublished := unpublished.insert occurrence post
    cursor := submitted.size
    if current.head != previous then
      let some change ← SourceDelta.read? current previous |
        throw (IO.userError "writer stream changed publication lineage")
      let reader ← Persistence.Store.NodeReader.new current
      for document in ← SourceDelta.documents current change.owners do
        let doc ← Build.document reader document.owner
        for occurrence in doc.occurrences do
          let some post := unpublished[occurrence]? | continue
          if post.writer.matches doc then
            writes := writes.insert occurrence ⟨← IO.monoMsNow,current.head.revision,none⟩
            unpublished := unpublished.erase occurrence
            unindexed := unindexed.insert occurrence post
      previous := current.head
      for observer in live do observer.set writes
    if !unindexed.isEmpty then
      let checkpoint ← Warm.checkpointPath target current
      if let some saved ← (try some <$> (Plugin.readBoundedJson checkpoint 65536 : IO Warm.Checkpoint)
          catch _ => pure none) then
        if let some history ← DB.PageMap.HistoryReader.make? current saved.source then
          let source := history.snapshot
          let operations ← samplePublishedMetadata do
            if (← Warm.required target source) || (← Build.required source .database) then pure none
            else ObservedOperationCache.openAt? source .database
          if let some operations := operations then
            let sampled ← IO.monoMsNow
            for (occurrence,post) in unindexed.toArray do
              let some written := writes[occurrence]? | throw (IO.userError "missing durable observation")
              if written.revision ≤ source.head.revision then
                let hits ← ObservedOperationCache.optionBlocks operations.index post.writer.file
                  post.writer.optionParts 64 (sampled+1000)
                if hits.any coversTrafficLines then
                  writes := writes.insert occurrence {written with ready := some (sampled,source.head.revision)}
                  unindexed := unindexed.erase occurrence
    if let some expiry ← drainBy.get then
      if (cursor == (← posts.get).size && unpublished.isEmpty && unindexed.isEmpty) ||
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

private def projectProbe (lane round : Nat) : Option Nat :=
  let prior := 6*(2*round-2)
  if lane == 3 then some (if round == 0 then 0 else prior+4)
  else if lane == 1 && round%2 == 1 then some (prior+4)
  else if lane == 2 && round > 0 then some (prior+1)
  else none

private def streamOriginalQuestion (number : Nat) : String :=
  if number == 0 then "What does -companion-initial return in CompanionInitial.cpp? Use the checked source."
  else s!"What does -{"-".intercalate (continuousParts number)} return in {continuousFile number}? Use the checked source."

private structure StreamPace where
  rounds : Nat
  gapMs : Nat
  burstRounds : Nat := 0
  burstGapMs : Nat := 0
  deriving ToJson

private def StreamPace.offset (pace : StreamPace) (round : Nat) : Nat :=
  if pace.burstRounds == 0 then round*pace.gapMs else
  let opening := min round pace.burstRounds
  let middle := min (round-opening) (pace.rounds-2*pace.burstRounds)
  let closing := round-opening-middle
  (opening+closing)*pace.burstGapMs+middle*pace.gapMs

private def StreamPace.lifecycleRound (pace : StreamPace) (readRound : Nat) : Nat :=
  let closing := (pace.rounds-pace.burstRounds)/2
  if pace.burstRounds > 0 && closing ≤ readRound then readRound-closing else readRound

#guard (⟨12,8000,0,0⟩ : StreamPace).offset 12 == 96000
#guard (⟨84,30000,16,8000⟩ : StreamPace).offset 16 == 128000
#guard (⟨84,30000,16,8000⟩ : StreamPace).offset 68 == 1688000
#guard (⟨84,30000,16,8000⟩ : StreamPace).offset 84 == 1816000

private def streamWriter (root : FilePath) (process : IO.Process.SpawnArgs) (session : String)
    (database : String) (lane : Nat) (pace : StreamPace) (start : Nat)
    (posts : IO.Ref (Array StreamPost)) : IO Unit := do
  for round in [:pace.rounds] do
    let offset := pace.offset round
    let gap := pace.offset (round+1)-offset
    let planned := start+offset+gap*lane/6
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

private def retireStreamChat (privateDir : FilePath) (session : String) : IO Unit := do
  let safe ← IO.ofExcept (Plugin.safeSession session)
  let path := privateDir / "sessions" / safe / "daemon.json"
  if let some endpoint ← (Plugin.readJson? path Plugin.Daemon.endpointJsonDefaults : IO (Option Plugin.Daemon.Endpoint)) then
    require (endpoint.session == session) "retiring a different chat manager"
    let _ ← Plugin.Daemon.exchange endpoint "shutdown" (budget := 500)
    Plugin.Daemon.awaitStopped endpoint

private def streamReader (root privateDir : FilePath) (process : IO.Process.SpawnArgs) (workspace : String)
    (questions : Array (Json × String)) (databases : List String)
    (seed : Option TrafficWriter) (lane : Nat) (pace : StreamPace) (start : Nat)
    (exerciseLifecycle : Bool) (posts : IO.Ref (Array StreamPost))
    (live : Option (IO.Ref StreamObservations)) : IO (Array StreamRead) := do
  let continued := lane < 2
  let session := s!"continuous-reader-{lane}"
  let mut reads := #[]
  let mut lastProbe := 0
  for round in [:pace.rounds/2] do
    waitForSlot (start+pace.offset (2*round))
    let cell := root / s!"read-{lane}-{round}"
    IO.FS.createDir cell
    let chat := if continued then session else s!"{session}-{round}"
    let turn := s!"turn-{round}"
    let call := fun event fields => nativeHook process workspace chat cell event fields turn
    let lifecycleRound := pace.lifecycleRound round
    let resumed := exerciseLifecycle && continued && lifecycleRound == 2
    let compacted := exerciseLifecycle && continued && lifecycleRound == 4
    if !continued || round == 0 then discard <| call "SessionStart" []
    if resumed then discard <| call "SessionStart" [("source",toJson "resume")]
    if compacted then discard <| call "PostCompact" []
    let topic := (lane+round)%questions.size
    let prior := 6*(2*round-2)
    let scheduled := if seed.isSome then projectProbe lane round
      else if lane == 3 && round > 0 then some (prior+1) else none
    let observation ← match live, scheduled with
      | some observer, some (.succ _) =>
        let remaining := pace.rounds/2-(round+1)
        some <$> awaitStreamWrite posts observer (max (12*round) (lastProbe+1)) (6*pace.rounds-remaining)
      | _, _ => pure scheduled
    lastProbe := observation.getD lastProbe
    let prompt := match observation with
      | some 0 => (seed.map TrafficWriter.query).getD questions[topic]!.2
      | some number => streamOriginalQuestion number
      | none => questions[topic]!.2
    let began ← IO.monoMsNow
    let (_,elapsed) ← call "UserPromptSubmit" [("prompt",toJson prompt)]
    reads := reads.push ⟨cell,chat,turn,topic+1,observation,databases,continued && round>0,
      resumed,compacted,began,elapsed⟩
    if exerciseLifecycle && continued && lifecycleRound == 1 then
      discard <| call "Interrupt" []
      retireStreamChat privateDir chat
    else
      discard <| call "Stop" []
    if !continued || round+1 == pace.rounds/2 then
      discard <| call "SessionEnd" []
      retireStreamChat privateDir chat
  return reads

private def streamReadResult (privateDir workspace : FilePath) (documents : Array Document) (reads : Array Read)
    (topics : Array Json) (initial current : DB.PageMap.Snapshot) (posts : Array StreamPost)
    (companion : Option (DB.PageMap.Snapshot × TrafficWriter))
    (timed : StreamObservations) (earlier : Array String) (sample : StreamRead)
    (started : Nat) (captureViews compareRefill : Bool) (receipts : PromptReceipts) : IO (Json × String) := do
  let sources := if captureViews && sample.observation.isSome then sample.databases else []
  let reply ← readJson (sample.cell / "UserPromptSubmit.json")
  let trace ← checkedTrace privateDir sample.session reply none sample.turn
    (recordFailure := true) (keyedSources := sources) (receipts := some receipts)
    (stages := if compareRefill && sample.observation.isNone then ["shared-refill-shadow"] else [])
  let body := context reply
  let foreign := (sharedSpellings body).any (fun spelling =>
    spelling.origins.any (fun (database,_,_,_) => !sample.databases.contains database)) ||
    posts.any (fun post => !sample.databases.contains post.database &&
      body.contains post.writer.originalLine.trimAscii.toString) ||
    companion.any (fun (snapshot,seed) => !sample.databases.contains snapshot.head.identity &&
      body.contains seed.originalLine.trimAscii.toString)
  let (coverage, visibleCoverage, earlierOnly) ← match sample.observation with
    | none => do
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
  let result ← if compareRefill && sample.observation.isNone &&
      trace.getObjValD "semantic" == toJson "completed" then do
    let shadow := trace.getObjValD "shared-refill-shadow"
    let chars ← IO.ofExcept (shadow.getObjValAs? Nat "chars")
    let bytes ← IO.ofExcept (shadow.getObjValAs? Nat "bytes")
    let accepted ← IO.ofExcept (shadow.getObjValAs? (List Nat) "accepted")
    let alternative ← IO.ofExcept (shadow.getObjValAs? (Option String) "alternative")
    let digest ← IO.ofExcept (shadow.getObjValAs? (Option String) "alternativeSha256")
    require (shadow.getObjValD "baseSha256" == toJson (Sha256.hex body.toUTF8) &&
      digest == alternative.map (fun text => Sha256.hex text.toUTF8) &&
      (alternative.isSome == !accepted.isEmpty)) "shadow receipt does not match the published baseline"
    let (counterfactual,visible) ← if let some text := alternative then do
      require (text.length ≤ chars && text.utf8ByteSize ≤ bytes && bytes == Eggshell.Config.nativeHandoffBytes)
        "shadow body exceeds the native frame budget"
      let #[topic] := topics.filter (fun item => item.getObjValD "topic" == toJson sample.topic) |
        throw (IO.userError "missing or ambiguous shadow question")
      let (candidate,visible,_) ← streamCoverage workspace initial topic documents reads earlier text
      pure (candidate,visible)
    else pure (coverage,visibleCoverage)
    pure (result.setObjVal! "shadowRefill" (Json.mkObj [
      ("coverage",counterfactual),("visibleCoverage",visible),("accepted",toJson accepted),
      ("bodySha256",toJson digest),("bodyBytes",toJson (alternative.map (·.utf8ByteSize))),
      ("baseBodyBytes",toJson body.utf8ByteSize)]))
  else pure result
  IO.FS.writeFile (sample.cell / "body.txt") body
  IO.FS.writeFile (sample.cell / "result.json") result.compress
  return (result,body)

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
    (bursts : Option (String × String) := none) : IO Unit := do
  let some rounds := rounds.toNat? | throw (IO.userError "invalid round count")
  let some gap := gap.toNat? | throw (IO.userError "invalid round interval")
  let pace : StreamPace ← match bursts with
    | none => pure ⟨rounds,gap,0,0⟩
    | some (count,interval) => do
      let some count := count.toNat? | throw (IO.userError "invalid burst round count")
      let some interval := interval.toNat? | throw (IO.userError "invalid burst interval")
      require (10 ≤ count && count%2 == 0 && 2*count < rounds && 4000 ≤ interval && interval < gap)
        "expected two even bursts of at least ten rounds and a faster interval"
      pure ⟨rounds,gap,count,interval⟩
  require (4 ≤ rounds && rounds%2 == 0 && 4000 ≤ gap && gap ≤ 30000 && pace.offset rounds ≤ 3600000)
    "expected an even number of at least four rounds, a 4 to 30 second interval and at most one scheduled hour"
  require (!exerciseLifecycle || rounds ≥ 10) "lifecycle traffic must reach the post-compaction question"
  let t ← IO.FS.realPath (.mk trial)
  let initial ← DB.PageMap.pin (t / "work.egg")
  requireWriterFile initial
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
    questions := questions.push (topic,prompt)
  let installation ← IO.FS.realPath (.mk prefixPath)
  let exe := installation / "libexec/eggshell"
  require ((← ArtifactHash.hex exe) == digest) "different native runtime"
  let some command ← MiniLM.command installation | throw (IO.userError "missing numerical provider")
  let target : Plugin.IndexTarget := ⟨DB.Sidecar.Owner.ofSnapshot initial,command,.database⟩
  let compareRefill := (← IO.getEnv "EGGSHELL_STUDY_SHARED_REFILL") == some "shadow"
  let root := FilePath.mk output
  IO.FS.createDir root
  let privateDir := root / "reader"
  let process ← hookProcess root exe installation privateDir initial.directory workspace
  let posts ← IO.mkRef #[]
  let live ← if probeDurable then some <$> IO.mkRef ({} : StreamObservations) else pure none
  let companionLive ← if twoProjects && probeDurable then some <$> IO.mkRef ({} : StreamObservations) else pure none
  let drainBy ← IO.mkRef none
  let endpoint ← withPrimedModel process installation privateDir fun endpoint pid => do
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
      let writers ← (Array.range 6).mapM fun lane => do
        let cell := root / s!"writer-{lane}"
        let source := if lane < 3 then initial else (companion.map Prod.fst).getD initial
        let (client,session) ← startTrafficWriter cell exe installation privateDir source.directory
        return (cell,client,session,source.head.identity)
      let start := (← IO.monoMsNow)+500
      let observation ← IO.asTask (observeStream initial target posts drainBy live) .dedicated
      let otherObservation ← companion.mapM fun (source,_) => do
        let target : Plugin.IndexTarget := ⟨DB.Sidecar.Owner.ofSnapshot source,command,.database⟩
        IO.asTask (observeStream source target posts drainBy companionLive) .dedicated
      let readTasks ← (Array.range 4).mapM fun lane => do
        let primaryId := initial.head.identity
        let (client,databases) := match companion,companionReaders with
          | some (source,_),some (single,multiple) =>
            if lane == 3 then (single,[source.head.identity])
            else if lane == 1 then (multiple,[primaryId,source.head.identity])
            else (process,[primaryId])
          | _,_ => (process,[primaryId])
        let observed := if twoProjects && (lane == 1 || lane == 3) then companionLive else live
        IO.asTask (streamReader root privateDir client workspace questions databases
          (companion.map Prod.snd) lane pace start exerciseLifecycle posts observed) .dedicated
      let writeTasks ← writers.zipIdx.mapM fun ((cell,client,session,database),lane) =>
        IO.asTask (streamWriter cell client session database lane pace start posts) .dedicated
      let writeResults ← writeTasks.mapM fun task => do return ← IO.wait task
      for (cell,client,session,_) in writers do
        discard <| nativeHook client cell.toString session cell "SessionEnd" []
      drainBy.set (some ((← IO.monoMsNow)+45000))
      let readResults ← readTasks.mapM fun task => do return ← IO.wait task
      for result in writeResults do IO.ofExcept result
      let timed ← IO.ofExcept (← IO.wait observation)
      let timed ← if let some other := otherObservation then do
          let witnessed ← IO.ofExcept (← IO.wait other)
          pure (witnessed.fold (fun all occurrence result => all.insert occurrence result) timed)
        else pure timed
      let ended ← IO.monoMsNow
      let (documents,reads) ← loadEvidence initial
      let submitted ← posts.get
      let current ← DB.PageMap.pin initial.directory
      let companionCurrent ← companion.mapM fun (source,seed) =>
        return (← DB.PageMap.pin source.directory,seed)
      let receipts ← promptReceipts privateDir
      let mut results := #[]
      for result in readResults do
        let mut earlier := #[]
        for sample in ← IO.ofExcept result do
          if !sample.existing || sample.compacted then earlier := #[]
          let (summary,body) ← streamReadResult privateDir (.mk workspace) documents reads topics initial current submitted
            companionCurrent timed earlier sample start probeDurable compareRefill receipts
          results := results.push summary
          earlier := earlier.push body
      let writes := submitted.map fun post =>
        let time := timed[post.writer.occurrence]?
        Json.mkObj [("database",toJson post.database),("use",toJson post.writer.tool.useId),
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
      let report := Json.mkObj [("runtimeSha256",toJson digest),
        ("initialRevision",toJson initial.head.revision),("initialRoot",toJson (initial.head.root.map (·.checksum))),
        ("primary",toJson initial.head),("companion",toJson (companion.map (·.1.head))),
        ("misroutedWrites",toJson (misrouted+otherMisrouted)),
        ("rounds",toJson rounds),("roundMs",toJson gap),("elapsedMs",toJson (ended-start)),
        ("schedule",toJson pace),("plannedDurationMs",toJson (pace.offset rounds)),
        ("expectedPosts",toJson (6*rounds)),("writes",toJson writes),("reads",toJson results)]
      IO.FS.writeFile (root / "result.json") report.compress
      IO.println report.compress
    finally
      drainBy.set (some 0)
      shutdown process
    return endpoint
  Plugin.Daemon.awaitStopped endpoint

/-- Run the frozen questions twice on the exact same publication. Each chat
gets two different questions so the second wave exercises prior delivery. -/
private def storedTurnPairs (trial workspace manifest prefixPath digest output : String) : IO Unit := do
  let t ← IO.FS.realPath (.mk trial)
  let db := t / "work.egg"
  let snapshot ← DB.PageMap.pin db
  let frozen ← readJson (.mk manifest)
  let audit ← storedAudit frozen
  require (audit.getObjValD "head" == toJson snapshot.head) "different frozen publication"
  checkWarm t db snapshot
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let hashes ← IO.ofExcept (frozen.getObjValAs? (Array String) "followupPromptSha256")
  let queries ← (Array.range 3).mapM fun i => do
    let number := i+1
    let prompt ← IO.FS.readFile (t / "questions" / s!"{number}.txt")
    require (hashes[i]? == some (Sha256.hex prompt.toUTF8)) "different frozen question"
    let #[topic] := topics.filter (fun row => row.getObjValD "topic" == toJson number) |
      throw (IO.userError "missing or ambiguous frozen question")
    pure (topic,prompt)
  let installation ← IO.FS.realPath (.mk prefixPath)
  let exe := installation / "libexec/eggshell"
  require ((← ArtifactHash.hex exe) == digest) "different native runtime"
  let root := FilePath.mk output
  IO.FS.createDir root
  let privateDir := root / "reader"
  let process ← hookProcess root exe installation privateDir db workspace
  let (documents,reads) ← loadEvidence snapshot
  let endpoint ← withPrimedModel process installation privateDir fun endpoint pid => do
    try
      let lanes ← (Array.range 3).mapM fun i => do
        let cell := root / s!"session-{i}"
        IO.FS.createDir cell
        let session := s!"turn-pair-{i}"
        discard <| nativeHook process workspace session cell "SessionStart" []
        pure session
      let mut earlier : Array (Array String) := #[#[],#[],#[]]
      let mut results := #[]
      for round in [:2] do
        let turn := s!"turn-{round}"
        let tasks ← lanes.zipIdx.mapM fun (session,i) => do
          let cell := root / s!"read-{i}-{round}"
          IO.FS.createDir cell
          let call := fun event fields => nativeHook process workspace session cell event fields turn
          let (topic,prompt) := queries[(i+round)%queries.size]!
          IO.asTask (do
            let (reply,ms) ← call "UserPromptSubmit" [("prompt",toJson prompt)]
            discard <| call "Stop" []
            if round == 1 then discard <| call "SessionEnd" []
            return (topic,reply,ms)) .dedicated
        let replies ← tasks.mapM fun task => do IO.ofExcept (← IO.wait task)
        for ((topic,reply,ms),i) in replies.zipIdx do
          let trace ← checkedTrace privateDir lanes[i]! reply (some snapshot.head.identity) turn
          let source := snapshot.head.root.map (·.checksum)
          require (trace.getObjValD "sourcePublications" == toJson source.toArray) "different reply publication"
          let body := context reply
          let (coverage,visible,_) ← streamCoverage (.mk workspace) snapshot topic documents reads earlier[i]! body
          earlier := earlier.modify i (·.push body)
          let printed := (sharedSpellings body).map fun row => (row.file,row.number,row.code,row.origins)
          let raw := ((body.splitOn "\nWORK GRAPH ").drop 1).map fun graph =>
            (graph.splitOn "\nEND WORK GRAPH").head!
          let checkedSources := Eggshell.Plugin.FinalAdvisoryLayout.compactStatuses
            ((body.splitOn "EGGSHELL PRIOR WORK\n").head!)
          results := results.push (Json.mkObj [
            ("lane",toJson i),("round",toJson round),("topic",topic.getObjValD "topic"),
            ("semantic",trace.getObjValD "semantic"),("elapsedMs",toJson ms),
            ("coverage",coverage),("visibleCoverage",visible),("bodyBytes",toJson body.utf8ByteSize),
            ("sharedRowsSha256",toJson (Sha256.hex (toJson printed).compress.toUTF8)),
            ("workGraphsSha256",toJson (Sha256.hex (toJson raw).compress.toUTF8)),
            ("freshnessSha256",toJson (Sha256.hex checkedSources.toUTF8)),
            ("bodySha256",toJson (Sha256.hex body.toUTF8))])
      require ((← DB.PageMap.pin db).head == snapshot.head) "read-only wave altered the original publication"
      require ((← residentModel endpoint) == pid) "encoder changed during the measured turns"
      let report := Json.mkObj [("runtimeSha256",toJson digest),("source",toJson snapshot.head),
        ("questionSha256s",toJson hashes),("results",toJson results)]
      IO.FS.writeFile (root / "result.json") report.compress
    finally shutdown process
    return endpoint
  Plugin.Daemon.awaitStopped endpoint

private def recordedObservation (cell : FilePath) : IO (Plugin.ToolEvent × Occurrence) := do
  let call ← readJson (cell / "PostToolUse.input.json")
  let text := fun name => IO.ofExcept (call.getObjValAs? String name)
  let tool : Plugin.ToolEvent := {
    name := ← text "tool_name", useId := ← text "tool_use_id",
    input := (call.getObjValD "tool_input").compress, response := (call.getObjValD "tool_response").compress }
  let occurrence : Occurrence := ⟨← text "session_id",← text "turn_id",tool.useId⟩
  return (tool,occurrence)

private def recordedProbe (run : FilePath) (number : Nat) : IO (Plugin.ToolEvent × Occurrence) :=
  recordedObservation (run / s!"writer-{(number-1)%6}" / s!"observation-{number}")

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
receipt, including probes where the other project advanced concurrently.
Source-only audits can also verify runs without the optional vector-view trace. -/
private def auditSharedCuts (trial run : FilePath) (checkPrepared := true) : IO Unit := do
  let report ← readJson (run / "result.json")
  let primary ← DB.PageMap.pin (trial / "work.egg")
  let companion ← DB.PageMap.pin (run / "companion" / "work.egg")
  let primaryBasis ← IO.ofExcept (report.getObjValAs? DB.PageMap.Head "primary")
  let companionBasis ← IO.ofExcept (report.getObjValAs? DB.PageMap.Head "companion")
  let reads ← IO.ofExcept (report.getObjValAs? (Array Json) "reads")
  let writes ← IO.ofExcept (report.getObjValAs? (Array Json) "writes")
  let receipts ← promptReceipts (run / "reader")
  let mut audited := #[]
  for cell in ← run.readDir do
    unless cell.fileName.startsWith "read-" do continue
    let saved ← readJson (cell.path / "result.json")
    let .ok number := saved.getObjValAs? Nat "observation" | continue
    require (reads.contains saved) "observation was not part of the recorded probe set"
    let (db,writer,input,relative) ← if number == 0 then
        let seed := run / "companion" / "seed"
        pure (companionBasis.identity,seed,seed,"CompanionInitial.cpp")
      else do
        let useId := toJson s!"traffic-{number}"
        let #[write] := writes.filter (fun row => row.getObjValD "use" == useId)
          | throw (IO.userError "ambiguous observed operation")
        let db ← IO.ofExcept (write.getObjValAs? String "database")
        let writer := run / s!"writer-{(number-1)%6}"
        pure (db,writer,writer / s!"observation-{number}",continuousFile number)
    let allowed ← IO.ofExcept (saved.getObjValAs? (Array String) "allowedDatabases")
    require (allowed.contains db && !allowed.isEmpty) "probe's observation database was not authorized"
    let (latest,basis) ← if db == primaryBasis.identity then pure (primary,primaryBasis)
      else if db == companionBasis.identity then pure (companion,companionBasis)
      else throw (IO.userError "foreign observation database")
    let reply ← readJson (cell.path / "UserPromptSubmit.json")
    let body := context reply
    let session ← IO.ofExcept (saved.getObjValAs? String "session")
    let turn ← IO.ofExcept (saved.getObjValAs? String "turn")
    let trace ← checkedTrace (run / "reader") session reply none turn (receipts := some receipts)
    let roots ← IO.ofExcept (trace.getObjValAs? (Array String) "sourcePublications")
    require (saved.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) &&
      saved.getObjValD "sourcePublications" == toJson roots) "probe summary differs from the actual hook reply"
    let snapshot ← receiptCut latest basis roots
    let (tool,occurrence) ← recordedObservation input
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
    let views := (saved.getObjValAs? (Array Json) "keyedViews").toOption.getD #[]
    let prepared ← if !checkPrepared then pure none
      else if let #[view] := views.filter (fun view => view.getObjValD "database" == toJson db) then do
        let delta := view.getObjValD "publicationDelta"
        let .ok basis := delta.getObjValAs? DB.PageMap.Head "preparedSource" | pure none
        let source ← IO.ofExcept (delta.getObjValAs? DB.PageMap.Head "source")
        let readView := view.getObjValD "readView"
        require (source == snapshot.head && basis.identity == db &&
          readView.getObjValD "numerical" == toJson true &&
          readView.getObjValD "selectedRevision" == toJson basis.revision)
          "prepared numerical view differs from the probe's receipt cut"
        let some before ← DB.PageMap.HistoryReader.make? snapshot basis |
          throw (IO.userError "prepared numerical publication is unavailable")
        let prior ← observedRows before.snapshot image occurrence accepts ""
        pure (some (basis.revision,prior.isSome))
      else pure none
    audited := audited.push (Json.mkObj [("observation",toJson number),("database",toJson db),
      ("revision",toJson snapshot.head.revision),("root",toJson (snapshot.head.root.map (·.checksum))),
      ("originalPresent",toJson seen.isSome),("verifiedRows",toJson (seen.getD 0)),
      ("preparedRevision",toJson (prepared.map Prod.fst)),
      ("presentInPrepared",toJson (prepared.map Prod.snd))])
  require (audited.size == (reads.filter (fun row => row.getObjValD "observation" != Json.null)).size)
    "some recorded observation probes were missing"
  IO.println (toJson audited).compress

/-- Recover cuts from committed parent links when no live timing summary was
written. Each captured receipt must identify one cut for each authorized DB. -/
private def recoveryCuts (latest : DB.PageMap.Snapshot) (basis : Option DB.PageMap.Head) :
    IO (Std.HashMap String DB.PageMap.Snapshot) := do
  let stop := (basis.map (·.revision)).getD 0
  let mut current := latest
  let mut roots : Std.HashMap String DB.PageMap.Snapshot := {}
  for _ in [:latest.head.revision-stop+1] do
    if let some root := current.head.root then
      require (!roots.contains root.checksum) "ambiguous committed root in recovery history"
      roots := roots.insert root.checksum current
    if current.head.revision ≤ stop then break
    let publication ← Persistence.Store.readPublication current current.head.revision
    current := {current with head := publication.parent}
  require (basis.map (· == current.head) |>.getD (current.head.revision == 0 && current.head.root.isNone))
    "retained database does not descend from the expected publication"
  return roots

private def auditRetainedProjectTraffic (basis trial workspace schedule : String) : IO Unit := do
  let some rounds := schedule.toNat? | throw (IO.userError "invalid retained round count")
  require (4 ≤ rounds && rounds%2 == 0) "expected an even round count"
  let trial := FilePath.mk trial
  let run := trial / "traffic"
  let initial ← DB.PageMap.pin (.mk basis)
  let manifest ← readJson (trial / "freeze.json")
  let frozen ← storedAudit manifest
  require (frozen.getObjValD "head" == toJson initial.head) "different frozen recovery publication"
  let topics ← IO.ofExcept (frozen.getObjValAs? (Array Json) "topics")
  let hashes ← IO.ofExcept (manifest.getObjValAs? (Array String) "followupPromptSha256")
  let primary ← DB.PageMap.pin (trial / "work.egg")
  let companion ← DB.PageMap.pin (run / "companion" / "work.egg")
  let primaryCuts ← recoveryCuts primary (some initial.head)
  let companionCuts ← recoveryCuts companion none
  let (documents,reads) ← loadEvidence initial
  let (primaryDocs,_) ← loadEvidence primary
  let (companionDocs,_) ← loadEvidence companion
  let mut writes := #[]
  let mut foreignLines : Std.HashMap String (Array String) := {}
  for number in [0:6*rounds+1] do
    let lane := (number-1)%6
    let writer := if number == 0 then run / "companion" / "seed" else run / s!"writer-{lane}"
    let input := if number == 0 then writer else writer / s!"observation-{number}"
    let primaryWrite := number != 0 && lane < 3
    let (tool,occurrence) ← recordedObservation input
    let command := Plugin.canonicalToolWork tool
    let same := fun (doc : Document) =>
      doc.workText == some command && doc.source == some tool.response && doc.occurrences.contains occurrence
    let present := (if primaryWrite then primaryDocs else companionDocs).any same
    let foreign := (if primaryWrite then companionDocs else primaryDocs).any same
    let database := if primaryWrite then primary.head.identity else companion.head.identity
    let line := if number == 0 then "return 5713;" else s!"return {7100+number};"
    foreignLines := foreignLines.insert database ((foreignLines.getD database #[]).push line)
    writes := writes.push (Json.mkObj [("observation",toJson number),("database",toJson database),
      ("present",toJson present),("wrongDatabase",toJson foreign)])
  let receipts ← promptReceipts (run / "reader")
  let mut recovered := #[]
  for lane in [:4] do
    for round in [:rounds/2] do
      let cell := run / s!"read-{lane}-{round}"
      let input ← readJson (cell / "UserPromptSubmit.input.json")
      let reply ← readJson (cell / "UserPromptSubmit.json")
      let session ← IO.ofExcept (input.getObjValAs? String "session_id")
      let turn ← IO.ofExcept (input.getObjValAs? String "turn_id")
      let prompt ← IO.ofExcept (input.getObjValAs? String "prompt")
      let probe := projectProbe lane round
      let topicNumber := (lane+round)%3+1
      let promptMatched := match probe with
        | some number => prompt == streamOriginalQuestion number
        | none => hashes[topicNumber-1]? == some (Sha256.hex prompt.toUTF8)
      require promptMatched "retained prompt differs from its expected question"
      let trace ← checkedTrace (run / "reader") session reply none turn (receipts := some receipts)
        (recordFailure := true)
      let #[receipt] := receipts.getD (session,turn) #[] | throw (IO.userError "ambiguous recovery receipt")
      let published := (← readJson (receipt / "published.json")).getObjValD "data"
      let time := fun key => IO.ofExcept (published.getObjValAs? Nat key)
      let started ← time "startedMs"
      let flushed ← time "flushedMs"
      let deadline ← time "deadlineMs"
      let body := context reply
      let allowed := if lane == 3 then [companion.head.identity] else if lane == 1 then
        [primary.head.identity,companion.head.identity] else [primary.head.identity]
      let foreign := (sharedSpellings body).any (fun spelling =>
        spelling.origins.any (fun (database,_,_,_) => !allowed.contains database)) ||
        foreignLines.toArray.any (fun (db,lines) => !allowed.contains db && lines.any (fun line => body.contains line))
      let coverage : Json ← match probe with
        | none => do
          let #[topic] := topics.filter (fun topic => topic.getObjValD "topic" == toJson topicNumber) |
            throw (IO.userError "missing retained topic")
          coverageOf (.mk workspace) initial topic documents reads body
        | some number => do
          let roots ← IO.ofExcept (trace.getObjValAs? (Array String) "sourcePublications")
          let primaryWrite := number != 0 && (number-1)%6 < 3
          let cuts := if primaryWrite then primaryCuts else companionCuts
          let db := if primaryWrite then primary.head.identity else companion.head.identity
          let #[snapshot] := roots.filterMap (fun digest => cuts[digest]?) |
            throw (IO.userError "recovered original has no unique queried publication")
          require (allowed.contains db) "recovered original was outside the authorized project"
          let writer := if number == 0 then run / "companion" / "seed" else run / s!"writer-{(number-1)%6}"
          let input := if number == 0 then writer else writer / s!"observation-{number}"
          let (tool,occurrence) ← recordedObservation input
          let work := Plugin.canonicalToolWork tool
          let payload ← IO.ofExcept (Json.parse tool.response >>= (·.getObjValAs? String "output"))
          let bytes := payload.toUTF8
          let relative := if number == 0 then "CompanionInitial.cpp" else continuousFile number
          let image ← OriginalEvidence.load writer ⟨relative,OriginalEvidence.fingerprint bytes,bytes.size⟩
          let verified ← observedRows snapshot image occurrence (fun doc =>
            doc.workText == some work && doc.source == some tool.response && doc.occurrences.contains occurrence) body
          pure (Json.mkObj [("delivered",toJson (verified.getD 0)),("eligible",toJson (2 : Nat)),
            ("originalPresent",toJson verified.isSome),("database",toJson db),
            ("revision",toJson snapshot.head.revision),("root",toJson (snapshot.head.root.map (·.checksum)))])
      recovered := recovered.push (Json.mkObj [
        ("lane",toJson lane),("round",toJson round),("session",toJson session),("turn",toJson turn),
        ("topic",toJson topicNumber),("observation",toJson probe),("coverage",coverage),
        ("semantic",trace.getObjValD "semantic"),("failure",trace.getObjValD "failure"),
        ("foreignProjectVisible",toJson foreign),("bodySha256",toJson (Sha256.hex body.toUTF8)),
        ("receiptMs",toJson (flushed-started)),("withinDeadline",toJson
          (started ≤ flushed && flushed ≤ deadline && published.getObjValD "replyComplete" == toJson true))])
  IO.println (Json.mkObj [("initial",toJson initial.head),("primary",toJson primary.head),
    ("companion",toJson companion.head),("reads",toJson recovered),("writes",toJson writes)]).compress

/-- Verify that the original was present in the queried cut and absent from
the exact prepared cut supplied by the provider. A sampling timestamp alone
does not establish absence from a publication. -/
private def auditDurableCuts (trial run : FilePath) : IO Unit := do
  let report ← readJson (run / "result.json")
  let extent ← DB.PageMap.pin (trial / "work.egg")
  let requests ← IO.ofExcept (report.getObjValAs? (Array Json) "reads")
  let mut checked := #[]
  for request in requests do
    let .ok number := request.getObjValAs? Nat "observation" | continue
    let #[view] ← IO.ofExcept (request.getObjValAs? (Array Json) "keyedViews") |
      throw (IO.userError "durable probe must have one source view")
    let delta := view.getObjValD "publicationDelta"
    if delta == Json.null then continue
    let basis ← IO.ofExcept (delta.getObjValAs? DB.PageMap.Head "preparedSource")
    let cut ← IO.ofExcept (delta.getObjValAs? DB.PageMap.Head "source")
    let readView := view.getObjValD "readView"
    require (readView.getObjValD "numerical" == toJson true &&
      readView.getObjValD "selectedRevision" == toJson basis.revision &&
      readView.getObjValD "sourceRevision" == toJson cut.revision) "inconsistent numerical receipt"
    let some old ← DB.PageMap.HistoryReader.make? extent basis |
      throw (IO.userError "prepared probe head is unavailable")
    let some requested ← DB.PageMap.HistoryReader.make? extent cut |
      throw (IO.userError "requested probe head is unavailable")
    let some change ← SourceDelta.read? requested.snapshot basis |
      throw (IO.userError "unverified probe lineage")
    let (tool,occurrence) ← recordedProbe run number
    let work := Plugin.canonicalToolWork tool
    let reader ← Persistence.Store.NodeReader.new requested.snapshot
    let mut originals := #[]
    for candidate in ← SourceDelta.documents requested.snapshot change.owners do
      let doc ← Build.document reader candidate.owner
      if doc.occurrences.contains occurrence && doc.workText == some work && doc.source == some tool.response then
        if (← old.snapshot.get (Persistence.Store.key "candidate" candidate.owner)).isNone then
          originals := originals.push candidate.owner
    checked := checked.push (Json.mkObj [("number",toJson number),("basis",toJson basis.revision),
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

def main (args : List String) : IO Unit := do
  if let ["publication-delta-audit",beforePath,afterPath] := args then
    let before ← DB.PageMap.pin (.mk beforePath)
    let after ← DB.PageMap.pin (.mk afterPath)
    let some delta ← SourceDelta.read? after before.head |
      throw (IO.userError "input DBs are not snapshots of one lineage")
    IO.println (Json.mkObj [("records",toJson delta.records),("changedOwners",toJson delta.owners.length),
      ("neutral",toJson (← SourceDelta.sameSources after before.head))]).compress
    return
  if let [mode,trial,workspace,manifest,wave,count] := args then if mode == "audit-burst" || mode == "audit-stored-burst" then
    let some clients := count.toNat? | throw (IO.userError "invalid client count")
    require (0 < clients && clients ≤ 16) "invalid local wave size"
    let t := FilePath.mk trial
    let db := t / "work.egg"
    let snapshot ← DB.PageMap.pin db
    let frozen ← readJson (.mk manifest)
    let audit ← if mode == "audit-stored-burst" then storedAudit frozen else frozenAudit frozen false
    require (audit.getObjValD "head" == toJson snapshot.head) "different source publication"
    checkWarm t db snapshot
    let (documents,reads) ← loadEvidence snapshot
    let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
    let root := FilePath.mk wave
    let mut rows := #[]
    for i in [:clients] do
      let session := s!"llvm-client-{i}"
      let n := i % 3 + 1
      let #[topic] := topics.filter (fun item => item.getObjValD "topic" == toJson n)
        | throw (IO.userError "missing or ambiguous topic")
      let path := root / session / "UserPromptSubmit.json"
      let base := Json.mkObj [("client",toJson i),("topic",toJson n)]
      if !(← path.pathExists) then
        rows := rows.push (base.setObjVal! "stdout" (toJson false))
        continue
      let reply ← readJson path
      let trace ← checkedTrace (root / "reader") session reply (some snapshot.head.identity)
      let body ← IO.ofExcept ((reply.getObjValD "hookSpecificOutput").getObjValAs? String "additionalContext")
      rows := rows.push <| Json.mergeObj base (Json.mkObj [("stdout",toJson true),
        ("semantic",trace.getObjValD "semantic"),("warmRequests",trace.getObjValD "warmRequests"),
        ("coverage",← coverageOf (.mk workspace) snapshot topic documents reads body),("bodySha256",toJson (Sha256.hex body.toUTF8))])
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
  if let ["stored-turn-pairs",trial,workspace,manifest,installation,digest,output] := args then
    require (!interrupted && paraphrases.isNone) "paired turns require frozen original prompts"
    return ← storedTurnPairs trial workspace manifest installation digest output
  if let ["stored-continuous-durable-probes",trial,workspace,manifest,installation,digest,rounds,gap,output] := args then
    require (!interrupted && paraphrases.isNone) "durable probes require frozen original prompts"
    return ← continuous trial workspace manifest installation digest rounds gap output (probeDurable := true)
  if let ["stored-continuous-projects-durable-probes",trial,workspace,manifest,installation,digest,rounds,gap,output] := args then
    require (!interrupted && paraphrases.isNone) "durable probes require frozen original prompts"
    return ← continuous trial workspace manifest installation digest rounds gap output true true (probeDurable := true)
  if let ["stored-phased-projects",trial,workspace,manifest,installation,digest,rounds,gap,burstRounds,burstGap,output] := args then
    require (!interrupted && paraphrases.isNone) "phased projects require frozen original prompts"
    return ← continuous trial workspace manifest installation digest rounds gap output true true
      (bursts := some (burstRounds,burstGap))
  if let ["audit-durable-probe-cuts",trial,output] := args then
    return ← auditDurableCuts (.mk trial) (.mk output)
  if let ["audit-shared-probe-cuts",trial,output] := args then
    return ← auditSharedCuts (.mk trial) (.mk output)
  if let ["audit-shared-source-cuts",trial,output] := args then
    return ← auditSharedCuts (.mk trial) (.mk output) (checkPrepared := false)
  if let ["audit-retained-project-traffic",basis,trial,workspace,rounds] := args then
    return ← auditRetainedProjectTraffic basis trial workspace rounds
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

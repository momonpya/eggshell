module

public import Eggshell.Hosts.Runtime
public import Eggshell.Hosts.Install
import Eggshell.Hosts.ContractAudit

@[expose] public section

open Lean Eggshell Eggshell.Plugin Eggshell.Hosts

def check (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

def pureTests : IO Unit := do
  for (input, expected) in [
      ("", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
      ("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
      ("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq", "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1") ] do
    check (Sha256.hex input.toUTF8 == expected) "SHA-256 known-answer mismatch"
  let identity : Identity := ⟨.gemini, "test"⟩
  let state : Correlation := { owner := identity, turn := some "turn" }
  let raw := Json.mkObj [("session_id", .str "test"), ("cwd", .str "/tmp"),
    ("hook_event_name", .str "BeforeTool"), ("tool_name", .str "shell"),
    ("tool_input", Json.mkObj [("command", .str "cat a")])]
  let .event _ first ← IO.ofExcept (normalize .gemini .before raw state "first") |
    throw (IO.userError "first tool not normalized")
  let .event _ second ← IO.ofExcept (normalize .gemini .before raw first "second") |
    throw (IO.userError "second tool not normalized")
  check (second.calls.length == 2) "identical operations collapsed"
  let after := raw.setObjVal! "hook_event_name" (.str "AfterTool")
    |>.setObjVal! "tool_response" (.str "observed")
  let .event result finished ← IO.ofExcept (normalize .gemini .after after second "ignored") |
    throw (IO.userError "same-turn parallel result not attributed")
  check (result.getObjValD "tool_use_id" == .str "first" && finished.calls.head?.any (·.finished))
    "parallel result did not retain its occurrence"
  let conflicting := { second with calls := second.calls.map fun call =>
    if call.id == "second" then { call with turn := "another", writable := true } else { call with writable := true } }
  let .unattributed ambiguous true ← IO.ofExcept (normalize .gemini .after after conflicting "ignored") |
    throw (IO.userError "cross-turn ambiguity was incorrectly attributed")
  check (!(ambiguous.getObjVal? "turn_id").isOk) "ambiguous result got a parent"
  let alien := { state with owner := ⟨.claude, "test"⟩ }
  check (!(normalize .gemini .before raw alien "id").isOk) "foreign owner was accepted"
  -- Turn state must clear on Stop so late untagged tools cannot attach to a sealed turn
  let stopRaw := Json.mkObj [("session_id", .str "test"), ("cwd", .str "/tmp"), ("hook_event_name", .str "AfterAgent")]
  let .event _ cleared ← IO.ofExcept (normalize .gemini .stop stopRaw finished "ignored") |
    throw (IO.userError "stop was not normalized")
  check cleared.turn.isNone "Correlation.turn was not cleared after Stop"
  -- Antigravity PreInvocation debouncing, Stop terminationReason, and Transcript safety checks
  let agyId : Identity := ⟨.agy, "conv-1"⟩
  let agyState : Correlation := { owner := agyId, turn := some "prev-turn", turnStartStep := some 10 }
  let agyPrompt1 := Json.mkObj [("conversationId", .str "conv-1"), ("cwd", .str "/tmp"),
    ("hookEventName", .str "PreInvocation"), ("invocationNum", toJson (1 : Nat)),
    ("lastUserInput", .str "follow-up")]
  match ← IO.ofExcept (normalize .agy .prompt agyPrompt1 agyState "turn-1") with
  | .ignore _ => pure ()
  | _ => throw (IO.userError "agy PreInvocation with invocationNum != 0 was not ignored")
  let agyPrompt0 := agyPrompt1.setObjVal! "invocationNum" (toJson (0 : Nat))
    |>.setObjVal! "initialNumSteps" (toJson (12 : Nat))
  let .event agyNorm agyAfterPrompt ← IO.ofExcept (normalize .agy .prompt agyPrompt0 agyState "turn-0") |
    throw (IO.userError "agy PreInvocation invocationNum=0 was not normalized")
  check (agyNorm.getObjValD "prompt" == .str "follow-up") "agy prompt missing lastUserInput"
  check (agyAfterPrompt.turnStartStep == some 12) "agy turnStartStep not captured from initialNumSteps"
  let agyCustomStop := Json.mkObj [("conversationId", .str "conv-1"), ("cwd", .str "/tmp"),
    ("hookEventName", .str "Stop"), ("terminationReason", .str "TERMINAL_CUSTOM_HOOK")]
  match ← IO.ofExcept (normalize .agy .stop agyCustomStop agyAfterPrompt "ignored") with
  | .ignore _ => pure ()
  | _ => throw (IO.userError "agy TERMINAL_CUSTOM_HOOK should be ignored")
  let agyMaxStop := agyCustomStop.setObjVal! "terminationReason" (.str "MAX_INVOCATIONS")
  let .event agyMaxNorm agyMaxState ← IO.ofExcept (normalize .agy .stop agyMaxStop agyAfterPrompt "ignored") |
    throw (IO.userError "agy MAX_INVOCATIONS not normalized")
  check (agyMaxNorm.getObjValD "hook_event_name" == .str "Interrupt" && agyMaxState.turn.isNone)
    "agy MAX_INVOCATIONS must downgrade to Interrupt and clear turn"
  -- Inline !egg allowlist and zero-token agy systemMessage check
  check (parseInlineControl "!egg" == .allowed []) "inline !egg failed"
  check (parseInlineControl "  !egg   graph  " == .allowed ["graph"]) "inline !egg graph failed"
  check (parseInlineControl "explain !egg" == .none) "non-prefix !egg parsed as control"
  for forbidden in ["!egg uninstall claude", "!egg install cursor --project /x", "!egg warm", "!egg init"] do
    match parseInlineControl forbidden with
    | .rejected _ => pure ()
    | _ => throw (IO.userError ("dangerous inline !egg command was not rejected: " ++ forbidden))
  let ctrlAgy := agyControlReplyJson "status ok"
  check (ctrlAgy.getObjValD "terminationBehavior" == .str "terminate") "agy control reply missing terminate"
  check (ctrlAgy.compress.contains "\"systemMessage\":\"\"") "agy control reply must keep systemMessage empty for zero-token follow-ups"
  -- Transcript safety checks: PLANNER_RESPONSE never matches tool, truncated_fields detected, minStep respected
  let plannerEntry := Json.mkObj [("step_index", toJson (2 : Nat)), ("type", .str "PLANNER_RESPONSE"), ("content", .str "old answer")]
  check (!Transcript.lineMatchesTool plannerEntry (some 2)) "PLANNER_RESPONSE falsely matched as tool output"
  check ((Transcript.extractAssistantText plannerEntry 5).isNone) "prior-turn assistant text leaked past minStep"
  check (Transcript.extractAssistantText plannerEntry 2 == some "old answer") "in-turn assistant text missed"
  let truncEntry := Json.mkObj [("step_index", toJson (2 : Nat)), ("type", .str "GENERIC"),
    ("content", .str "partial"), ("truncated_fields", .arr #[.str "content"])]
  check (Transcript.hasTruncatedFields truncEntry) "truncated_fields not detected"
  for host in [Host.claude, .gemini, .cursor, .opencode, .pi, .agy] do
    for event in [Event.stop, .interrupt, .finish, .compact] do
      check (projectReply host event (some "context") (some "deny") == .quiet) "terminal hook was not quiet"
  IO.println "Pure host contracts: passed (plus kernel-checked universal theorems)"

structure Fixture where
  root : System.FilePath
  binary : System.FilePath

def Fixture.env (f : Fixture) : Array (String × Option String) := #[
  ("EGGSHELL_PREFIX", some (f.root / "runtime").toString),
  ("EGGSHELL_DATA_ROOT", some (f.root / "data").toString),
  ("EGGSHELL_CONFIG", some (f.root / ".eggshell.toml").toString),
  ("PLUGIN_ROOT", none), ("CODEX_THREAD_ID", none), ("EGGSHELL_SESSION_ID", none)]

def Fixture.run (f : Fixture) (args : Array String) (input : Option Json := none) : IO Json := do
  let output ← IO.Process.output { cmd := f.binary.toString, args, cwd := some f.root, env := f.env }
    (input.map Json.compress)
  check (output.exitCode == 0) ("command failed: " ++ output.stderr)
  if output.stdout.trimAscii.isEmpty then return Json.mkObj []
  IO.ofExcept (Json.parse output.stdout)

def Fixture.hook (f : Fixture) (host : Host) (event : Event) (session := "chat")
    (turn := "turn") (fields : List (String × Json) := []) : IO Json := do
  let name := (events host).find? (·.2 == event) |>.map (·.1) |>.getD ""
  let base :=
    if host == .agy then
      [("hookEventName", .str name), ("conversationId", .str session), ("cwd", .str f.root.toString)]
    else
      [("hook_event_name", .str name), ("cwd", .str f.root.toString)] ++
      (if host == .cursor then [("conversation_id", .str session), ("generation_id", .str turn)]
       else [("session_id", .str session)] ++
         if host == .opencode || host == .pi then [("turn_id", .str turn)] else [])
  f.run #["hook", host.name] (some (Json.mkObj (base ++ fields)))

def Fixture.egg (f : Fixture) : IO String := do
  match ← Persistence.loadExisting? (f.root / "work.egg") with
  | none => pure ""
  | some graph => IO.ofExcept (Persistence.encode graph)

def Fixture.waitFor (f : Fixture) (marker : String) : IO Unit := do
  for _ in [0:320] do
    if ((← f.egg).splitOn marker).length > 1 then return
    IO.sleep 25
  throw (IO.userError ("missing saved outcome: " ++ marker))

def Fixture.state (f : Fixture) (host : Host) (session := "chat") : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile (f.root / "data" / "sessions" /
    sessionKey ⟨host, session⟩ / "state.json")))

def Fixture.control (f : Fixture) (host : Host) (session : String) (args : Array String) : IO Unit := do
  let result ← IO.Process.output {
    cmd := f.binary.toString
    args := #["control", host.name, "--session", session] ++ args
    cwd := some f.root
    env := f.env }
  check (result.exitCode == 0) result.stderr

def Fixture.answerDrafts (f : Fixture) (session : String) : IO Bool := do
  let path := f.root / "data" / "sessions" / sessionKey ⟨.cursor, session⟩ / "adapter-drafts"
  if !(← path.isDir) then return false
  return !(← path.readDir).isEmpty

def agyTests (f : Fixture) : IO Unit := do
  let transcript := f.root / "agy-transcript.jsonl"
  let session := "agy-writer"
  let _ ← f.hook .agy .start session
  -- Seed a prior-turn assistant message at step 1 to verify turnStartStep isolation
  let oldAnswer := Json.mkObj [("step_index", toJson (1 : Nat)), ("type", .str "PLANNER_RESPONSE"),
    ("content", .str "STALE_PRIOR_TURN_ANSWER")]
  IO.FS.writeFile transcript (oldAnswer.compress ++ "\n")
  let _ ← f.hook .agy .prompt session "turn" [
    ("invocationNum", toJson (0 : Nat)),
    ("initialNumSteps", toJson (2 : Nat)),
    ("lastUserInput", .str "Inspect the clock in agy")]
  let toolCall := Json.mkObj [
    ("id", .str "toolu_agy_1"),
    ("name", .str "run_command"),
    ("args", Json.mkObj [("CommandLine", .str "cat agy_clock.c")])]
  let truncCall := Json.mkObj [
    ("id", .str "toolu_agy_trunc"),
    ("name", .str "run_command"),
    ("args", Json.mkObj [("CommandLine", .str "cat big.c")])]
  let missingCall := Json.mkObj [
    ("id", .str "toolu_agy_missing"),
    ("name", .str "run_command"),
    ("args", Json.mkObj [("CommandLine", .str "cat missing.c")])]
  let _ ← f.hook .agy .before session "turn" [("toolCall", toolCall), ("stepIdx", toJson (3 : Nat))]
  let _ ← f.hook .agy .before session "turn" [("toolCall", truncCall), ("stepIdx", toJson (4 : Nat))]
  let _ ← f.hook .agy .before session "turn" [("toolCall", missingCall), ("stepIdx", toJson (5 : Nat))]
  -- PostToolUse fires BEFORE transcript.jsonl flushes steps 3..5
  let afterReply ← f.hook .agy .after session "turn" [
    ("toolCall", toolCall), ("stepIdx", toJson (3 : Nat)),
    ("transcriptPath", .str transcript.toString)]
  check (afterReply.compress == "{}") "agy PostToolUse reply must be empty protojson"
  let _ ← f.hook .agy .after session "turn" [
    ("toolCall", truncCall), ("stepIdx", toJson (4 : Nat)),
    ("transcriptPath", .str transcript.toString)]
  let _ ← f.hook .agy .after session "turn" [
    ("toolCall", missingCall), ("stepIdx", toJson (5 : Nat)),
    ("transcriptPath", .str transcript.toString)]
  -- Flush step 3 (complete), step 4 (truncated compact entry), leave step 5 missing,
  -- and write step 6 (current-turn PLANNER_RESPONSE).
  let line := Json.mkObj [("step_index", toJson (3 : Nat)), ("type", .str "GENERIC"),
    ("content", .str "AGY_TRANSCRIPT_PROGRESS")]
  let truncLine := Json.mkObj [("step_index", toJson (4 : Nat)), ("type", .str "GENERIC"),
    ("content", .str "TRUNCATED_SHOULD_NOT_SAVE"), ("truncated_fields", .arr #[.str "content"])]
  let answerLine := Json.mkObj [("step_index", toJson (6 : Nat)), ("type", .str "PLANNER_RESPONSE"),
    ("content", .str "AGY_FINAL_ANSWER")]
  IO.FS.writeFile transcript (oldAnswer.compress ++ "\n" ++ line.compress ++ "\n" ++
    truncLine.compress ++ "\n" ++ answerLine.compress ++ "\n")
  -- Concurrent PreInvocation (invocationNum=1) calls must atomically claim deferred items
  let flushTasks ← [1, 2].mapM fun _ =>
    IO.asTask (f.hook .agy .prompt session "turn" [
      ("invocationNum", toJson (1 : Nat)),
      ("lastUserInput", .str "Inspect the clock in agy"),
      ("transcriptPath", .str transcript.toString)]) .dedicated
  for t in flushTasks do
    let reply ← IO.ofExcept (← IO.wait t)
    check (reply.compress == "{}") "agy invocationNum=1 should stay quiet"
  f.waitFor "AGY_TRANSCRIPT_PROGRESS"
  let _ ← f.hook .agy .stop session "turn" [
    ("terminationReason", .str "NO_TOOL_CALL"),
    ("transcriptPath", .str transcript.toString)]
  f.waitFor "AGY_FINAL_ANSWER"
  let savedGraph ← f.egg
  check (((savedGraph.splitOn "TRUNCATED_SHOULD_NOT_SAVE").length == 1))
    "truncated compact transcript entry was sealed into work.egg"
  check (((savedGraph.splitOn "STALE_PRIOR_TURN_ANSWER").length == 1))
    "prior-turn assistant message leaked into work.egg"
  check (((savedGraph.splitOn "toolu_agy_missing").length == 1))
    "missing deferred tool output was sealed as empty placeholder"
  -- Inline !egg doctor terminates with empty systemMessage, and subsequent TERMINAL_CUSTOM_HOOK is ignored
  let ctrlReply ← f.hook .agy .prompt session "ctrl" [
    ("invocationNum", toJson (0 : Nat)),
    ("lastUserInput", .str "!egg doctor")]
  check (ctrlReply.getObjValD "terminationBehavior" == .str "terminate") "agy !egg did not terminate"
  check (ctrlReply.compress.contains "\"systemMessage\":\"\"") "agy !egg must keep systemMessage empty"
  check (ctrlReply.compress.contains "user_markdown") "agy !egg missing user_markdown"
  let customStopReply ← f.hook .agy .stop session "ctrl" [
    ("terminationReason", .str "TERMINAL_CUSTOM_HOOK"),
    ("transcriptPath", .str transcript.toString)]
  check (customStopReply.compress == "{}") "agy TERMINAL_CUSTOM_HOOK Stop not quiet"
  -- Cross-chat reuse in a fresh agy conversation
  let reader := "agy-reader"
  let initial ← f.hook .agy .prompt reader "turn" [
    ("invocationNum", toJson (0 : Nat)),
    ("lastUserInput", .str "Inspect the clock in agy")]
  let beforeReply ← f.hook .agy .before reader "turn" [("toolCall", toolCall), ("stepIdx", toJson (1 : Nat))]
  check ((initial.compress ++ beforeReply.compress).contains "AGY_TRANSCRIPT_PROGRESS")
    "new agy chat did not reuse transcript-captured evidence"
  -- N1 regression: >2MiB transcript with multi-byte CJK lines where the 2 MiB
  -- tail slice MUST land on a UTF-8 continuation byte (0x80..0xBF).
  let cjkTranscript := f.root / "agy-cjk-big.jsonl"
  let padChunk := String.ofList (List.replicate 64 'あ') -- 192 UTF-8 bytes of 3-byte CJK chars
  let padLine := (Json.mkObj [("step_index", toJson (1 : Nat)), ("type", .str "GENERIC"), ("content", .str padChunk)]).compress ++ "\n"
  let padLineBytes := padLine.toUTF8
  let repeats := (Transcript.maxTranscriptBytes / padLineBytes.size) + 4
  let tailLine := (Json.mkObj [("step_index", toJson (99 : Nat)), ("type", .str "GENERIC"), ("content", .str "CJK_TAIL_OK!")]).compress ++ "\n"
  do
    let h ← IO.FS.Handle.mk cjkTranscript .write
    for _ in [0:repeats] do
      h.write padLineBytes
    h.write tailLine.toUTF8
    h.flush
  -- Assert the exact 2 MiB slice offset lands inside a multi-byte UTF-8 sequence (0x80..0xBF)
  -- so this regression test can never silently become vacuous.
  let cjkHandle ← FileSystem.openRead cjkTranscript.toString
  let cjkVer ← FileSystem.readVersion cjkHandle
  check (cjkVer.bytes > Transcript.maxTranscriptBytes) "N1 fixture must exceed maxTranscriptBytes"
  let sliceStart := cjkVer.bytes - Transcript.maxTranscriptBytes
  let firstByte ← FileSystem.readPage cjkHandle sliceStart.toUInt64 ⟨1, by decide⟩
  let b := firstByte.get! 0
  check (b ≥ (0x80 : UInt8) && b ≤ (0xBF : UInt8))
    s!"N1 fixture slice did not land on a UTF-8 continuation byte (got {b})"
  match ← Transcript.readToolResponse cjkTranscript.toString (some 99) with
  | .found (.str "CJK_TAIL_OK!") => pure ()
  | _ => throw (IO.userError "N1 regression: >2MiB CJK transcript tail failed to decode")
  -- N2 regression: when the latest PLANNER_RESPONSE is truncated, do not fall back
  -- to an earlier intermediate PLANNER_RESPONSE from the same turn.
  let truncAnsTranscript := f.root / "agy-trunc-answer.jsonl"
  let midPlanner := (Json.mkObj [("step_index", toJson (2 : Nat)), ("type", .str "PLANNER_RESPONSE"),
    ("content", .str "INTERMEDIATE_PLANNER_MSG")]).compress
  let finalTrunc := (Json.mkObj [("step_index", toJson (3 : Nat)), ("type", .str "PLANNER_RESPONSE"),
    ("content", .str "PARTIAL_FINAL"), ("truncated_fields", .arr #[.str "content"])]).compress
  IO.FS.writeFile truncAnsTranscript (midPlanner ++ "\n" ++ finalTrunc ++ "\n")
  check ((← Transcript.readLastAssistantMessage truncAnsTranscript.toString 2).isNone)
    "N2 regression: truncated final PLANNER_RESPONSE fell back to earlier message"
  -- Verify PostToolUse without transcriptPath does not seal empty `{}`
  let noPathSession := "agy-no-transcript"
  let _ ← f.hook .agy .prompt noPathSession "turn" [
    ("invocationNum", toJson (0 : Nat)), ("lastUserInput", .str "No transcript path test")]
  let noPathCall := Json.mkObj [("id", .str "toolu_no_path"), ("name", .str "run_command"),
    ("args", Json.mkObj [("CommandLine", .str "echo hi")])]
  let _ ← f.hook .agy .before noPathSession "turn" [("toolCall", noPathCall), ("stepIdx", toJson (1 : Nat))]
  let _ ← f.hook .agy .after noPathSession "turn" [("toolCall", noPathCall), ("stepIdx", toJson (1 : Nat))]
  check (((← f.egg).splitOn "toolu_no_path").length == 1)
    "PostToolUse without transcriptPath sealed empty placeholder"
  IO.println "Antigravity (agy) host: deferred flush, truncation/missing rejection, >2MiB CJK tail, turn boundary, inline !egg, and cross-chat reuse passed"

def moreLifecycleTests (f : Fixture) : IO Unit := do
  for session in ["aborted", "completed", "private", "off"] do
    let _ ← f.hook .cursor .start session
    if session == "private" then f.control .cursor session #["next", "private"]
    let _ ← f.hook .cursor .prompt session "turn" [("prompt", .str "Investigate a clock edge case")]
    if session == "off" then f.control .cursor session #["off"]
    let marker := "FINAL_" ++ session
    let _ ← f.hook .cursor .answer session "turn" [("text", .str marker)]
    if session == "private" || session == "off" then
      check (!(← f.answerDrafts session)) "unwritable turn stored an answer candidate"
    let _ ← f.hook .cursor .stop session "turn" [("status", .str (if session == "aborted" then "aborted" else "completed"))]
    if session == "completed" then f.waitFor marker
    else check (((← f.egg).splitOn marker).length == 1) "incomplete/private final answer was saved"
  let session := "late-origin"
  let _ ← f.hook .claude .prompt session "turn" [("prompt", .str "Original task")]
  let fields := [("tool_name", .str "shell"), ("tool_use_id", .str "late"),
    ("tool_input", Json.mkObj [("command", .str "cat late.c")])]
  let _ ← f.hook .claude .before session "turn" fields
  let _ ← f.hook .claude .stop session "turn" [("last_assistant_message", .str "Original task is closed")]
  let _ ← f.hook .claude .prompt session "new" [("prompt", .str "Different new task")]
  let _ ← f.hook .claude .after session "turn" (fields ++ [("tool_response", .str "LATE_ORIGINAL_RECEIPT")])
  f.waitFor "LATE_ORIGINAL_RECEIPT"
  let session := "parallel-tools"
  let _ ← f.hook .gemini .prompt session "turn" [("prompt", .str "Parallel clock investigation")]
  let fields := [("tool_name", .str "run_shell_command"),
    ("tool_input", Json.mkObj [("command", .str "cat parallel.c")])]
  let tasks ← ["one", "two"].mapM fun _ => IO.asTask (f.hook .gemini .before session "turn" fields) .dedicated
  for task in tasks do let _ ← IO.ofExcept (← IO.wait task); pure ()
  let tasks ← ["PARALLEL_ONE", "PARALLEL_TWO"].mapM fun marker =>
    IO.asTask (f.hook .gemini .after session "turn" (fields ++ [("tool_response", .str marker)])) .dedicated
  for task in tasks do let _ ← IO.ofExcept (← IO.wait task); pure ()
  f.waitFor "PARALLEL_ONE"
  f.waitFor "PARALLEL_TWO"
  let session := "ambiguous-tools"
  let _ ← f.hook .gemini .prompt session "turn" [("prompt", .str "First origin")]
  let _ ← f.hook .gemini .before session "turn" fields
  let _ ← f.hook .gemini .prompt session "next" [("prompt", .str "Second origin")]
  let _ ← f.hook .gemini .before session "next" fields
  let _ ← f.hook .gemini .after session "next" (fields ++ [("tool_response", .str "AMBIGUOUS_RECEIPT")])
  let root := f.root / "data" / "adapters" / "unattributed" / sessionKey ⟨.gemini, session⟩
  let saved ← root.readDir
  check (saved.size == 1) "ambiguous result was lost"
  let some entry := saved[0]? | throw (IO.userError "missing ambiguous receipt")
  let receipt ← IO.ofExcept (Json.parse (← IO.FS.readFile entry.path))
  check (!(receipt.getObjVal? "turn_id").isOk) "ambiguous result was assigned a parent"
  check (((← f.egg).splitOn "AMBIGUOUS_RECEIPT").length == 1)
    "ambiguous result promoted into the graph"
  IO.println "Native lifecycle: aborted/private/off answers, late origin, parallel and ambiguous results passed"

def Fixture.cleanup (f : Fixture) : IO Unit := do
  let close (endpoint : Daemon.Endpoint) := do
    let _ ← Daemon.exchange endpoint "shutdown" .null (budget := 5000)
    let deadline := (← IO.monoMsNow) + 5000
    while ← Numerical.alive endpoint.pid do
      unless (← IO.monoMsNow) < deadline do throw (IO.userError "host fixture service did not exit")
      IO.sleep 10
  let sessions := f.root / "data" / "sessions"
  if ← sessions.isDir then
    for entry in ← sessions.readDir do
      let path := entry.path / "daemon.json"
      if ← path.pathExists then
        try
          let endpoint ← IO.ofExcept (fromJson? (← IO.ofExcept (Json.parse (← IO.FS.readFile path))) : Except String Daemon.Endpoint)
          close endpoint
        catch _ => pure ()
  if let some publisher ← Publication.endpointAt? (f.root / "data" / "publisher") then
    close publisher

def integrationTests (binary : System.FilePath) : IO Unit := do
  let root ← IO.FS.createTempDir
  let root ← IO.FS.realPath root
  let f : Fixture := ⟨root, binary⟩
  IO.FS.writeFile (root / ".eggshell.toml") "semantic_matcher = false\ndefault = \"work\"\n[eggs]\nproject = \"work.egg\"\n[profiles.work]\nread = [\"project\"]\nwrite = \"project\"\n[profiles.private]\nread = [\"project\"]\n"
  try
    for host in [Host.claude, .gemini, .cursor, .opencode, .pi] do
      let session := host.name ++ "-writer"
      let _ ← f.hook host .start session
      let _ ← f.hook host .prompt session "turn" [("prompt", .str "Inspect the clock")]
      let fields := [("tool_name", .str "shell"), ("tool_input", Json.mkObj [("command", .str ("cat " ++ host.name ++ ".c"))])] ++
        if host == .gemini then [] else [("tool_use_id", .str "call")]
      let _ ← f.hook host .before session "turn" fields
      let marker := host.name ++ "_SAVED_PROGRESS"
      let _ ← f.hook host .after session "turn" (fields ++
        [(if host == .cursor then "tool_output" else "tool_response", .str marker)])
      f.waitFor marker
      let reader := host.name ++ "-reader"
      let initial ← f.hook host .prompt reader "turn" [("prompt", .str "Inspect the clock")]
      let reply ← f.hook host .before reader "turn" fields
      let output := if usesEnvelope host then reply.getObjValD "output" else reply
      check ((initial.compress ++ output.compress).contains marker) "new chat did not reuse saved work"
      if usesEnvelope host then
        check ((← f.state host reader).getObjValD "lastHandoff" == .str "") "delivery acknowledged before JS insertion"
        let _ ← f.hook host .compact reader
        let _ ← f.run #["ack", host.name] (some reply)
        check ((← f.state host reader).getObjValD "lastHandoff" == .str "") "obsolete receipt was accepted"
    IO.println "Native engine integration: claude/gemini/cursor/opencode/pi save before Stop and reuse in a new chat"
    agyTests f
    moreLifecycleTests f
    -- Verify codex rejects unsupported extra flags instead of silently ignoring them
    let badCodex ← IO.Process.output {
      cmd := binary.toString
      args := #["install", "codex", "--project", root.toString]
      cwd := some root
      env := f.env }
    check (badCodex.exitCode != 0) "codex install silently ignored --project flag"
    -- N4 regression: an existing owned runtime binary lacking unified `hook <host>`
    -- must fail loudly and prompt `eggshell install runtime`.
    let oldPrefix := root / "old-runtime-prefix"
    let oldLayout := Eggshell.Install.Layout.at oldPrefix
    IO.FS.createDirAll oldLayout.executable.parent.get!
    IO.FS.createDirAll oldLayout.payloadMarker.parent.get!
    IO.FS.writeFile oldLayout.executable "#!/bin/sh\necho 'usage: eggshell install codex'\n"
    IO.setAccessRights oldLayout.executable {
      user := { read := true, write := true, execution := true }
      group := { read := true, execution := true }
      other := { read := true, execution := true } }
    IO.FS.writeFile oldLayout.payloadMarker Eggshell.Install.ownerMarkerContents
    IO.FS.writeFile oldLayout.bootstrapMarker Eggshell.Install.ownerMarkerContents
    let oldProj := root / "old-proj"
    IO.FS.createDirAll oldProj
    let oldInstall ← IO.Process.output {
      cmd := binary.toString
      args := #["install", "claude", "--project", oldProj.toString, "--prefix", oldPrefix.toString]
      cwd := some root
      env := f.env }
    check (oldInstall.exitCode != 0 && oldInstall.stderr.contains "install runtime")
      ("N4 regression: installer accepted pre-unification binary without error: " ++ oldInstall.stderr)
    -- Also check host-specific advertising: a runtime that knows claude but not pi
    -- must reject `install pi` without substring false positives (e.g. "pipe").
    IO.FS.writeFile oldLayout.executable "#!/bin/sh\necho 'usage: eggshell hook <claude|gemini> (pipe)'\n"
    let missingPi ← IO.Process.output {
      cmd := binary.toString
      args := #["install", "pi", "--project", oldProj.toString, "--prefix", oldPrefix.toString]
      cwd := some root
      env := f.env }
    check (missingPi.exitCode != 0 && missingPi.stderr.contains "install runtime")
      ("N4 regression: installer accepted runtime missing requested host pi: " ++ missingPi.stderr)
    -- Verify shared runtimeRoot permissions are not tightened to 0700
    let sharedPrefix := root / "prefix's space"
    IO.FS.createDirAll sharedPrefix
    IO.setAccessRights sharedPrefix {
      user := { read := true, write := true, execution := true }
      group := { read := true, execution := true }
      other := { read := true, execution := true } }
    for host in [Host.claude, .gemini, .cursor, .opencode, .pi, .agy] do
      let project := root / ("install-" ++ host.name)
      IO.FS.createDirAll project
      let config := project / Eggshell.Hosts.Install.configPath host
      let initial :=
        if host == .agy then
          Json.mkObj [("other-hook", Json.mkObj [("Stop", .arr #[Json.mkObj [("command", .str "keep")]])])]
        else
          Json.mkObj [("otherSetting", .bool true), ("hooks", Json.mkObj [
            ("otherEvent", .arr #[Json.mkObj [("command", .str "keep")]])])]
      if !Eggshell.Hosts.Install.isModuleHost host then
        IO.FS.createDirAll config.parent.get!
        IO.FS.writeFile config initial.compress
      -- Also exercise relative --project resolution on claude
      let projectArg := if host == .claude then "install-" ++ host.name else project.toString
      let args := #["install", host.name, "--project", projectArg, "--prefix", sharedPrefix.toString]
      let _ ← f.run args
      let first ← IO.FS.readFile config
      let _ ← f.run args
      check ((← IO.FS.readFile config) == first) "installer not idempotent"
      -- Reproduce a process exit after writing the new receipt but before
      -- replacing the old project config. Both owned versions must recover.
      let support := sharedPrefix / "share" / "eggshell-adapters"
      let key := Sha256.hex (host.name ++ "\n" ++ config.toString).toUTF8
      let receiptPath := support / "receipts" / (key ++ ".json")
      let previous ← IO.ofExcept (Json.parse (← IO.FS.readFile receiptPath))
      let future := if Eggshell.Hosts.Install.isModuleHost host then
          Json.mkObj [("contents", .str "interrupted version")]
        else if host == .agy then
          Json.mkObj [("entry", Eggshell.Hosts.Install.agyEntry "interrupted-command")]
        else
          Json.mkObj [("entries", Eggshell.Hosts.Install.entries host "interrupted-command")]
      IO.FS.writeFile receiptPath (future.setObjVal! "previous" previous).compress
      let _ ← f.run args
      check ((← IO.FS.readFile config) == first) "interrupted installation orphaned an owned hook"
      let _ ← f.run (args.push "--uninstall")
      if Eggshell.Hosts.Install.isModuleHost host then check (!(← config.pathExists)) "module host entry not removed"
      else if host == .agy then
        let value ← IO.ofExcept (Json.parse (← IO.FS.readFile config))
        check (!(value.getObjVal? "eggshell").isOk && value.getObjValD "other-hook" == initial.getObjValD "other-hook")
          "agy unrelated hooks changed"
      else
        let value ← IO.ofExcept (Json.parse (← IO.FS.readFile config))
        check (value.getObjValD "otherSetting" == .bool true &&
          (value.getObjValD "hooks").getObjValD "otherEvent" == (initial.getObjValD "hooks").getObjValD "otherEvent")
          "unrelated settings changed"
    IO.println "Native installer: idempotence, relative --project, interrupted receipt recovery and ownership passed for all six harnesses"
  finally
    f.cleanup
    IO.FS.removeDirAll root

def main (args : List String) : IO UInt32 := do
  pureTests
  let binary := System.FilePath.mk (args.headD ".lake/build/bin/eggshell")
  integrationTests (← IO.FS.realPath binary)
  pure 0

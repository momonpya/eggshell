module

public import Eggshell.Hosts.Protocol
public import Eggshell.Hosts.Bridge
public import Eggshell.Hosts.Transcript

@[expose] public section

namespace Eggshell.Hosts
open Lean Eggshell.Plugin

def correlationRoot : IO System.FilePath := do
  pure ((← Paths.dataRoot) / "adapters")

def freshId : IO String := do
  pure (Blake3.hex (← IO.getRandomBytes 16))

def maxUnattributedPerSession : Nat := 64

/-- The reducer is pure. Authorized terminal receipts are journaled before
    committing consumed call IDs. No RPC, model, or search runs under this lock. -/
def transaction (identity : Identity)
    (reduce : Correlation → Except String (α × Correlation))
    (journal : α → Option Json := fun _ => none) : IO α := do
  let root ← correlationRoot
  Persistence.privateDirectory root
  let file := root / (sessionKey identity ++ ".json")
  Persistence.rejectSymlinkAncestors file
  let lockPath := Persistence.lockPath file
  let guard ← IO.FS.Handle.mk lockPath .append
  Persistence.privateFile lockPath
  guard.lock
  try
    if !(← file.pathExists) && (← (root / (sessionKey identity ++ ".sqlite3")).pathExists) then
      throw (IO.userError "this chat has legacy adapter correlation state; start a new chat after upgrading (saved eggs are preserved)")
    let state := (← readJson? file : Option Correlation).getD { owner := identity }
    if !ownerMatches state.owner identity then throw (IO.userError "adapter session identity mismatch")
    let (result, next) ← IO.ofExcept (reduce state)
    if !ownerMatches next.owner identity then throw (IO.userError "adapter reducer changed session identity")
    let terminal := journal result
    for step in commitPlan terminal.isSome do
      match step with
      | .journal =>
        if let some input := terminal then
          captureTerminal input
          Bridge.captureLateResult input
      | .consume => writeJson file next
    pure result
  finally guard.unlock

def emit (value : Json) : IO Unit := do
  let stdout ← IO.getStdout
  stdout.putStrLn value.compress
  stdout.flush

/-- The returned capability is created after write+flush, never before them. -/
def publish (value : Json) (receipt : String) : IO Published := do
  emit value
  pure ⟨receipt⟩

def writableNow (input : Json) : IO Bool := do
  let session ← IO.ofExcept (requiredText input "session_id")
  withSession session fun files => do
    let state ← readState? files
    let pending ← readPendingBase? files
    pure (state.any (·.enabled) && pending.any (·.write.isSome))

def retainUnattributed (input : Json) (permitted : Bool) : IO Unit := do
  if !permitted || !(← writableNow input) then return
  let session ← IO.ofExcept (requiredText input "session_id")
  let dir := (← correlationRoot) / "unattributed" / session
  if ← dir.isDir then
    let existing ← dir.readDir
    if existing.size ≥ maxUnattributedPerSession then return
  writeJson (dir / ((← freshId) ++ ".json")) input

def hostSessionEnv (host : Host) (session : String) : Array (String × Option String) := #[
  ("EGGSHELL_SESSION_ID", some (sessionKey ⟨host, session⟩)),
  ("CODEX_THREAD_ID", none),
  ("PLUGIN_ROOT", none)
]

def formatDoctorOutput (host : Host) (raw : String) : String :=
  match Json.parse raw with
  | .ok report =>
      (report.setObjVal! "hook_trust" (.str ("Review hooks in " ++ host.name))
        |>.setObjVal! "next_step" (.str "Restart the agent and verify saving and delivery with the two-chat example.")
        |>.compress)
  | .error _ => raw

def controlCapture (host : Host) (session : String) (cwd : String) (args : List String) : IO String := do
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString
    args := ("egg" :: args).toArray
    cwd := some (.mk cwd)
    env := hostSessionEnv host session
    stdin := .null
    stdout := .piped
    stderr := .piped }
  let deadline := (← IO.monoMsNow) + 5000
  let outTask ← IO.asTask child.stdout.readToEnd .dedicated
  let errTask ← IO.asTask child.stderr.readToEnd .dedicated
  let mut exitCode : Option UInt32 := none
  while (← IO.monoMsNow) < deadline do
    match ← child.tryWait with
    | some code =>
        exitCode := some code
        break
    | none => IO.sleep 10
  let some code := exitCode | do
    try child.kill catch _ => pure ()
    let _ ← child.wait
    return "egg: inline control command timed out; run it from a terminal instead"
  let stdout := (← IO.wait outTask).toOption.getD ""
  let stderr := (← IO.wait errTask).toOption.getD ""
  let text := if !stdout.trimAscii.isEmpty then stdout.trimAscii.toString
    else stderr.trimAscii.toString
  if args == ["doctor"] && code == 0 then
    pure (formatDoctorOutput host text)
  else pure text

/-- Antigravity omits raw tool output and assistant text from hook stdin.
    Enrich from `transcriptPath` before normalization when complete (untruncated)
    entries are available. -/
def enrichAgy (event : Event) (raw : Json) (turnStartStep : Nat) : IO (Json × Bool) := do
  let some transcript := (optionalString raw "transcriptPath").filter (!·.isEmpty) | return (raw, false)
  match event with
  | .after =>
      if (raw.getObjVal? "tool_response").isOk then return (raw, false)
      let stepIdx := (raw.getObjValAs? Nat "stepIdx").toOption
      match ← Transcript.readToolResponse transcript stepIdx with
      | .found resp => pure (raw.setObjVal! "tool_response" resp, false)
      | .truncated => pure (raw, true)
      | .missing => pure (raw, false)
  | .stop =>
      if (optionalString raw "last_assistant_message").isSome then return (raw, false)
      if optionalString raw "terminationReason" == some "NO_TOOL_CALL" then
        match ← Transcript.readLastAssistantMessage transcript turnStartStep with
        | some text => pure (raw.setObjVal! "last_assistant_message" (toJson text), false)
        | none => pure (raw, false)
      else pure (raw, false)
  | _ => pure (raw, false)

/-- Atomically claim and flush deferred Antigravity tool results whose GENERIC
    transcript entries have now been flushed. Truncated or permanently missing
    entries are dropped rather than sealing `{}` into immutable tool records.
    Runs within a strict total budget so hooks never exceed host timeouts. -/
def flushDeferredAgy (identity : Identity) (transcriptPath : String)
    (dropMissing : Bool := false) : IO Unit := do
  -- Fast unlocked existence check to avoid lock overhead on every PreInvocation
  -- when no deferred entries exist.
  let file := (← correlationRoot) / (sessionKey identity ++ ".json")
  let hasDeferred ← match (← readJson? file : Option Correlation) with
    | some s => pure (!s.deferred.isEmpty)
    | none => pure false
  if !hasDeferred then return
  -- Atomically claim all deferred items so concurrent hooks cannot double-deliver.
  let claimed ← transaction identity fun state =>
    pure (state.deferred, { state with deferred := [] })
  if claimed.isEmpty then return
  let totalDeadline := (← IO.monoMsNow) + 2500
  let mut keep : List DeferredTool := []
  for item in claimed do
    let now ← IO.monoMsNow
    if now ≥ totalDeadline then
      IO.eprintln s!"Eggshell agy: deferred flush budget exhausted for {item.callId}; retaining for next hook"
      keep := keep ++ [item]
      continue
    match ← Transcript.readToolResponse transcriptPath item.stepIdx with
    | .found resp =>
        let payload := Json.mkObj [
          ("session_id", toJson (sessionKey identity)),
          ("cwd", toJson item.cwd),
          ("hook_event_name", .str "PostToolUse"),
          ("turn_id", toJson item.turnId),
          ("tool_name", toJson item.toolName),
          ("tool_input", item.toolInput),
          ("tool_use_id", toJson item.callId),
          ("tool_response", resp)]
        let remaining := totalDeadline - now
        let perCallBudget := min remaining 1500
        try
          let _ ← Bridge.deliver payload (alreadyCaptured := false) (budgetOverrideMs := some perCallBudget)
        catch error =>
          IO.eprintln s!"Eggshell agy deferred tool delivery ({item.callId}): {error}"
    | .truncated =>
        IO.eprintln s!"Eggshell agy: omitted truncated transcript output for {item.callId} to protect immutable originals"
    | .missing =>
        if !dropMissing then
          keep := keep ++ [item]
        else
          IO.eprintln s!"Eggshell agy: transcript output unavailable at Stop for {item.callId}; omitted rather than sealing empty placeholder"
  if !keep.isEmpty then
    transaction identity fun state =>
      pure ((), { state with deferred := keep ++ state.deferred })

def usesEnvelope (host : Host) : Bool :=
  host == .opencode || host == .pi

def runHook (host : Host) (raw : Json) : IO Unit := do
  let some event := nativeEvent host raw | emit (Json.mkObj [])
  let identity ← IO.ofExcept (identify host raw)
  if host == .agy then
    if let some transcript := (optionalString raw "transcriptPath").filter (!·.isEmpty) then
      flushDeferredAgy identity transcript (dropMissing := (event == .stop))
  let turnStartStep ←
    if host == .agy && event == .stop then
      let file := (← correlationRoot) / (sessionKey identity ++ ".json")
      match (← readJson? file : Option Correlation) with
      | some s => pure (s.turnStartStep.getD 0)
      | none => pure 0
    else pure 0
  let (raw, wasTruncated) ← if host == .agy then enrichAgy event raw turnStartStep else pure (raw, false)
  if wasTruncated then
    IO.eprintln "Eggshell agy: omitted truncated compact transcript output to protect immutable originals"
    if event == .after then
      let callId := (raw.getObjVal? "toolCall").toOption.bind fun tc => optionalString tc "id"
      if let some id := callId then
        transaction identity fun state =>
          pure ((), { state with calls := state.calls.map fun c => if c.id == id then { c with finished := true } else c })
    emit (Json.mkObj [])
    return
  -- Inline `!egg` control commands run directly on Antigravity (where PreInvocation
  -- supports zero-token termination with `user_markdown` + empty `systemMessage`).
  -- Other hosts use native commands (Codex `!`, Pi `/egg`) or `egg control`.
  if host == .agy && event == .prompt then
    if (raw.getObjValAs? Nat "invocationNum").toOption.getD 0 == 0 then
      if let some prompt := promptText? .agy raw then
        match parseInlineControl prompt with
        | .none => pure ()
        | .rejected reason =>
            emit (agyControlReplyJson ("egg: " ++ reason))
            return
        | .allowed controlArgs =>
            let cwd ← IO.ofExcept (directory raw)
            let result ← controlCapture .agy identity.native cwd controlArgs
            emit (agyControlReplyJson result)
            return
  -- If Antigravity PostToolUse has no tool_response and no error:
  -- - when transcriptPath is present, defer until transcript.jsonl flushes the step;
  -- - when transcriptPath is absent, omit rather than sealing an empty `{}`.
  let agyMissingOutput := host == .agy && event == .after &&
    !(raw.getObjVal? "tool_response").isOk &&
    !(optionalString raw "error").any (!·.isEmpty)
  if agyMissingOutput && !(optionalString raw "transcriptPath").any (!·.isEmpty) then
    IO.eprintln "Eggshell agy: PostToolUse had no tool_response or transcriptPath; omitted rather than sealing empty placeholder"
    let callId := (raw.getObjVal? "toolCall").toOption.bind fun tc => optionalString tc "id"
    if let some id := callId then
      transaction identity fun state =>
        pure ((), { state with calls := state.calls.map fun c => if c.id == id then { c with finished := true } else c })
    emit (Json.mkObj [])
    return
  let deferAgyAfter := agyMissingOutput &&
    (optionalString raw "transcriptPath").any (!·.isEmpty)
  let fresh ← freshId
  let stepIdx := (raw.getObjValAs? Nat "stepIdx").toOption
  let journaledHere := event == .after && !deferAgyAfter
  let normalized ← transaction identity (journal := fun result =>
      match result with
      | .event input _ => if journaledHere then some input else none
      | .unattributed .. | .ignore .. => none) fun state => do
    let result ← normalize host event raw state fresh
    match result with
    | .event input next =>
        if deferAgyAfter then
          let entry : DeferredTool := {
            callId := (optionalString input "tool_use_id").getD ""
            turnId := (optionalString input "turn_id").getD ""
            stepIdx
            toolName := (optionalString input "tool_name").getD ""
            toolInput := input.getObjValD "tool_input"
            cwd := (optionalString input "cwd").getD ""
          }
          let deduped := next.deferred.filter (·.callId != entry.callId)
          pure (result, { next with deferred := deduped ++ [entry] })
        else
          pure (result, next)
    | .unattributed .. => pure (result, state)
    | .ignore next => pure (result, next)
  if deferAgyAfter then
    emit (Json.mkObj [])
    return
  let input ← match normalized with
    | .event input _ => pure input
    | .ignore _ =>
      emit (Json.mkObj [])
      return
    | .unattributed input recordable =>
      retainUnattributed input recordable
      IO.eprintln "Eggshell: ambiguous result retained only when authorized; no task was invented"
      emit (Json.mkObj [])
      return
  if host == .cursor && event == .answer then
    if let some text := optionalString raw "text" then
      Bridge.draftAnswer (input.setObjVal! "text" (toJson text))
    return ← emit (Json.mkObj [])
  let input := if host == .cursor && event == .stop then
    input.setObjVal! "_adapter_use_draft" (toJson (optionalString raw "status" == some "completed"))
    else input
  let receipt ← Bridge.deliver input (alreadyCaptured := journaledHere)
  let reply := proposal host event (receipt.getObjValD "output")
  if event == .before then
    let id := optionalString input "tool_use_id" |>.getD ""
    let denied := match reply with | .deny _ => true | _ => false
    let writable := receipt.getObjValD "writable" == true
    transaction identity fun state => pure ((), { state with calls := state.calls.map fun call =>
      if call.id == id then { call with finished := denied, writable } else call })
  let wire := replyJson host event reply
  let id ← IO.ofExcept (requiredText receipt "receipt")
  if usesEnvelope host then
    emit (Json.mkObj [("output", wire), ("receipt", .str id),
      ("session_id", .str (sessionKey identity))])
  else
    let published ← publish wire id
    if let some acknowledged := receiptToAck reply published then
      -- Output has already been written. A receipt error must never write a
      -- second JSON object into the host response.
      try Bridge.acknowledgeDelivery (Json.mkObj [
        ("session_id", .str (sessionKey identity)), ("receipt", .str acknowledged)])
      catch error => IO.eprintln s!"Eggshell delivery receipt: {error}"

def hook (host : Host) : IO UInt32 := do
  try
    runHook host (← IO.ofExcept (Json.parse (← (← IO.getStdin).readToEnd)))
  catch error =>
    IO.eprintln s!"Eggshell host ({host.name}): {error}"
    emit (Json.mkObj [])
  pure 0

def acknowledge (host : Host) : IO UInt32 := do
  let input ← IO.ofExcept (Json.parse (← (← IO.getStdin).readToEnd))
  let session ← IO.ofExcept (requiredText input "session_id")
  if !(session.startsWith (host.name ++ "-")) then throw (IO.userError "receipt belongs to another harness")
  Bridge.acknowledgeDelivery input
  pure 0

/-- Controls execute in a fresh native process with the explicit host chat.
    Inherited plugin discovery cannot select a different manager binary. -/
def control (host : Host) (session : String) (args : List String) : IO UInt32 := do
  let env := hostSessionEnv host session
  if args == ["doctor"] then
    let output ← IO.Process.output {
      cmd := (← IO.appPath).toString
      args := #["egg", "doctor"]
      env }
    if output.exitCode != 0 then throw (IO.userError output.stderr)
    emit (← IO.ofExcept (Json.parse (formatDoctorOutput host output.stdout)))
    return 0
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString, args := ("egg" :: args).toArray, env }
  child.wait

end Eggshell.Hosts

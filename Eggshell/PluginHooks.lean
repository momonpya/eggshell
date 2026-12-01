module

public import Eggshell.Worker
public import Eggshell.MiniLM
public import Eggshell.SemanticMatcher

@[expose] public section

namespace Eggshell.Plugin

open Lean

def requiredString (json : Json) (name : String) : Except String String := do
  (json.getObjVal? name).bind Json.getStr?

def optionalString (json : Json) (name : String) : Option String :=
  (json.getObjVal? name).toOption.bind (Json.getStr? · |>.toOption)

def jsonField (json : Json) (name : String) : String :=
  json.getObjValD name |>.compress

def emptyHook : String := "{}"

def systemMessage (message : String) : String :=
  Json.mkObj [("systemMessage", message)] |>.compress

def defaultState (config : Config.Config) : ThreadState :=
  { profile := config.defaultProfile }

def configFromHook (input : Json) (cwd : System.FilePath) : IO (Option Config.Config) := do
  let config? ← Config.loadWith cwd (optionalString input "_eggshell_config")
  config?.mapM fun config => do
    if config.semanticMatcherWasSet then pure config
    else
      pure { config with
        semanticMatcher := ← MiniLM.command (← Paths.installRoot)
          (← sessionFiles ((optionalString input "session_id").getD "cli")).directory }

def addDeliveredGraphs (state : ThreadState) (keys : List String) : ThreadState :=
  { state with deliveredGraphs := (state.deliveredGraphs ++ keys).eraseDups }

def rememberObserved (state : ThreadState) (capturedEpoch : Option Nat)
    (keys : List String) : ThreadState :=
  if capturedEpoch == some state.epoch then addDeliveredGraphs state keys else state

/-- A result processed after compaction remains saved, but cannot assert that
the newly compacted native context still contains its old bytes. -/
theorem stale_observation_does_not_mark_visible (state : ThreadState)
    (capturedEpoch : Option Nat) (keys : List String)
    (stale : capturedEpoch ≠ some state.epoch) :
    rememberObserved state capturedEpoch keys = state := by
  simp [rememberObserved, stale]

/-- Compaction forgets context delivery but retains evidence-specific checkpoints. -/
def compactState (state : ThreadState) : ThreadState := {
  state with
      epoch := state.epoch + 1
      offers := []
      deliveredGraphs := state.deliveredGraphs.filter (·.startsWith "d:")
      validity := []
      afterCompaction := true
      lastHandoff := ""
      lastReason := "compacted; graph may be resent without repeating a checkpoint" }

theorem compaction_preserves_checkpoint (state : ThreadState) (key : String)
    (present : key ∈ state.deliveredGraphs) (checkpoint : key.startsWith "d:" = true) :
    key ∈ (compactState state).deliveredGraphs := by
  simp [compactState, present, checkpoint]

def hookDeadline (input : Json) (budget : Nat := 20000) : IO Nat := do
  let now ← IO.monoMsNow
  pure <| min (now + budget)
    ((input.getObjValAs? Nat "_eggshell_deadline").toOption.getD (now + budget))

/-- Archive only metadata while holding the session lock. Receipts stay in place. -/
def deferPending (files : SessionFiles) (pending : PendingTurn) : IO Unit := do
  let pending ← reconcileFinal files pending
  let key := SemanticMatcher.contentKey (.text pending.turnId)
  writeJson (files.directory / "deferred" / (key ++ ".json")) pending
  removeIfExists files.pending

/-- The journal is authoritative for observed events even if the native hook
    exits between recording a receipt and registering its save. This cursor is
    only an optimization: restarting a manager safely replays all receipts. -/
def reconcileToolReceipts (session : String) (files : SessionFiles)
    (cursor : IO.Ref (String × List String)) : IO Unit := do
  let pending ← withSession session fun files => do
    let some state ← readState? files | return none
    if !state.enabled then return none
    readPendingBase? files
  let some pending := pending | return
  let (turn, seen) ← cursor.get
  let mut seen := if turn == pending.turnId then seen else []
  let directory := toolDirectory files pending.turnId
  if ← directory.pathExists then
    for entry in ← directory.readDir do
      if !entry.fileName.endsWith ".json" || seen.contains entry.fileName then continue
      try
        if let some source ← ObservationJournal.readEntry entry.path then
          queueCheckpoint files (source.checkpoint pending)
          seen := entry.fileName :: seen
          cursor.set (pending.turnId, seen)
      catch error => IO.eprintln s!"Eggshell retained an unqueued tool receipt: {error}"

/-- Saving is isolated from search and never holds the session state lock.
The one-chat manager owns at most one background flush, and the chat-local
save slot rejects a concurrent worker.  Queue files are the durable retry
boundary, so an additional file lock here can only delay their consumption. -/
def flushDeferred (session : String) (deadline : Nat)
    (cursor : Option (IO.Ref (String × List String)) := none) : IO Maintenance.Pulse := do
  let files ← sessionFiles session
  try
    if let some cursor := cursor then reconcileToolReceipts session files cursor
    let mut entries := []
    let mut retained := false
    for name in ["deferred", "checkpoints"] do
      let directory := files.directory / name
      if ← directory.pathExists then entries := entries ++ (← directory.readDir).toList
    for entry in entries.take 8 do
      if (← IO.monoMsNow) ≥ deadline then return .progress
      if !entry.fileName.endsWith ".json" then continue
      let state ← withSession session fun files => readState? files
      if state.any (! ·.enabled) then return .idle
      let epoch := state.map (·.epoch)
      let payload := Json.mkObj [("session", session), ("path", entry.path.toString)]
      let some result ← Worker.exchange session "save" payload deadline | return .deferred
      let .ok keys := (fromJson? result : Except String (List String)) |
        IO.eprintln s!"Eggshell retained uncommitted work: {result.compress}"
        retained := true
        continue
      -- A save can finish after compaction. Its graph remains valid on disk,
      -- but is not thereby evidence that the new native context contains it.
      withSession session fun files => do
        if let some state ← readState? files then
          if state.enabled && !state.afterCompaction && epoch == some state.epoch then
            writeJson files.state (addDeliveredGraphs state keys)
    let state ← withSession session fun files => readState? files
    if state.any (! ·.enabled) then return .idle
    let mut pulse := Maintenance.Pulse.idle
    if ← Maintenance.hasAuthorityTargets files then
      let payload := Json.mkObj [("kind", .str "maintain"), ("lane", .str "authority"),
        ("session", .str session)]
      let some result ← Worker.exchange session "save" payload deadline | return .deferred
      pulse ← match fromJson? result with
        | .ok value => pure value
        | .error _ =>
          IO.eprintln s!"Eggshell retained maintenance work: {result.compress}"
          pure .deferred
    return if entries.length > 8 || pulse == .progress then .progress
      else if retained then .deferred else pulse
  catch error =>
    IO.eprintln s!"Eggshell retained queued work: {error}"
    pure .deferred

/-- Search-cache reclamation is scheduled independently from graph saves and
authority maintenance.  Foreground search owns the same search slot and may
preempt this work without losing its persisted cursor. -/
def flushSourceMaintenance (session : String) (deadline : Nat) : IO Maintenance.Pulse := do
  let files ← sessionFiles session
  try
    let state ← withSession session fun files => readState? files
    if state.any (! ·.enabled) || !(← Maintenance.hasSourceTarget files) then return .idle
    let some result ← Worker.exchangeSourceMaintenance session deadline | return .deferred
    match fromJson? result with
    | .ok value => pure value
    | .error _ =>
        IO.eprintln s!"Eggshell retained source maintenance work: {result.compress}"
        pure .deferred
  catch error =>
    IO.eprintln s!"Eggshell retained source maintenance work: {error}"
    pure .deferred

def sessionStart (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  if optionalString input "source" = some "compact" then
    Worker.cancel session "search"
    withSession session fun files => do
      if let some state ← readState? files then
        if state.enabled then writeJson files.state (compactState state)
    return emptyHook
  else
    let cwd := System.FilePath.mk ((optionalString input "cwd").getD ".")
    let config ← configFromHook input cwd
    let state ← withSession session fun files => do
      let state ← readState? files
      if state.isNone then
        if let some config := config then
          let state := defaultState config
          writeJson files.state state
          return some state
      pure state
    let some config := config |
      return systemMessage "Eggshell memory is not configured for this project. Ask Codex: Set up Eggshell for this project."
    let some state := state | return emptyHook
    if !state.enabled then
      return systemMessage "Eggshell memory is off for this chat. Use !egg on only if you want to enable it."
    let selection ← IO.ofExcept (Config.resolve config state.profile)
    for target in selection.write do let _ ← IndexedAuthority.ensure target.path
    for source in selection.read do let _ ← IndexedAuthority.require source.path
    let mode := if selection.read.isEmpty && selection.write.isNone then "off"
      else if selection.write.isNone then "read-only" else "read/write"
    return systemMessage (s!"Eggshell session hook connected: memory {mode}, profile {state.profile}. " ++
      "Use !egg doctor to check setup; !egg graph shows context actually delivered.")

def acceptOffer (state : ThreadState) (turn : String) (now : Nat)
    (offer : DeliveryOffer) : ThreadState :=
  if state.enabled && offer.stamp.accepts turn state.epoch now then
    { (addDeliveredGraphs state offer.graphs) with
      validity := DeliveryValidity.merge state.validity offer.validity
      lastHandoff := offer.text, lastReason := offer.reason }
  else state

theorem rejected_offer_changes_nothing (state : ThreadState) (turn : String)
    (now : Nat) (offer : DeliveryOffer)
    (rejected : offer.stamp.accepts turn state.epoch now = false) :
    acceptOffer state turn now offer = state := by
  simp [acceptOffer, rejected]

theorem disabled_memory_rejects_delivery (state : ThreadState) (turn : String)
    (now : Nat) (offer : DeliveryOffer) (disabled : state.enabled = false) :
    acceptOffer state turn now offer = state := by
  simp [acceptOffer, disabled]

def acknowledge (session id : String) : IO Unit := withSession session fun files => do
  let some state ← readState? files | return
  let some pending ← readPendingBase? files | return
  let now ← IO.monoMsNow
  let some offer := state.offers.find? (·.id == id) | return
  let state := { state with offers := state.offers.filter (·.id != id) }
  writeJson files.state (acceptOffer state pending.turnId now offer)

/-- Search results become offers only after checking the current turn and epoch. -/
def deliverForWork (input : Json) (pending : PendingTurn) (work : String)
    (enforce : Bool) (evidenceText : Option String := none) (staged : Bool := false)
    (observation : Option ToolReceipt := none) :
    IO (Option Handoff) := do
  let session := pending.sessionId
  let deadline ← hookDeadline input
  let snapshot ← withSession session fun files => do
    let some state ← readState? files | return none
    let some current ← readPendingBase? files | return none
    if !state.enabled || current.turnId != pending.turnId || (current.closed || current.finalMessage.isSome) then
      return none
    pure (some state)
  let some initial := snapshot | return none
  if pending.projection == .none || pending.read.isEmpty then return none
  let stamp : RequestStamp := { turn := pending.turnId, epoch := initial.epoch, deadline }
  let query : Worker.Search := {
    pending, state := initial, work, enforce, evidence := evidenceText, staged,
    deadline := some deadline, observation }
  let some result ← Worker.exchange session "search" (toJson query) deadline | return none
  let some handoff ← IO.ofExcept (Worker.decodeSearchReply result) | return none
  if handoff.text.length > pending.handoffChars then return none
  withSession session fun files => do
    let some state ← readState? files | return none
    let some current ← readPendingBase? files | return none
    let now ← IO.monoMsNow
    if !state.enabled || (current.closed || current.finalMessage.isSome) ||
        !stamp.accepts current.turnId state.epoch now then return none
    -- Reserve only newly grounded evidence, rechecking under the state lock
    -- in case another hook used it during this search. Context delivery itself
    -- still requires the client's receipt.
    let checkpoints := handoff.deliveredGraphs.filter (·.startsWith "d:")
    let blocks := handoff.blocksCurrent &&
      checkpoints.any (!state.deliveredGraphs.contains ·)
    let handoff := { handoff with
      blocksCurrent := blocks
      reason := handoff.reason.replace "blocks-current=true" s!"blocks-current={blocks}" }
    let id := (optionalString input "_eggshell_receipt").getD "direct"
    let offer : DeliveryOffer := {
      id, stamp, graphs := handoff.deliveredGraphs, text := handoff.text, reason := handoff.reason,
      validity := handoff.validity }
    writeJson files.state {
      (addDeliveredGraphs state checkpoints) with
      offers := offer :: (state.offers.filter fun (offer : DeliveryOffer) =>
        offer.id != id && offer.stamp.accepts current.turnId state.epoch now).take 15 }
    pure (some handoff)

def userPromptSubmit (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  let turn ← IO.ofExcept (requiredString input "turn_id")
  let cwd := System.FilePath.mk (← IO.ofExcept (requiredString input "cwd"))
  let prompt ← IO.ofExcept (requiredString input "prompt")
  let some config ← configFromHook input cwd | return emptyHook
  let prepared ← withSession session fun files => do
    let mut state := (← readState? files).getD (defaultState config)
    if !state.enabled then return none
    if let some pending ← readPendingBase? files then
      if pending.turnId == turn then return none
      deferPending files pending
    let selection ← IO.ofExcept (Config.resolve config (state.nextProfile.getD state.profile))
    for target in selection.write do let _ ← IndexedAuthority.ensure target.path
    for source in selection.read do let _ ← IndexedAuthority.require source.path
    let pending : PendingTurn := {
      sessionId := session, turnId := turn, cwd := cwd.toString, prompt,
      profile := selection.label, semanticMatcher := selection.semanticMatcher,
      read := selection.read.map (·.path.toString), write := selection.write.map (·.path.toString),
      handoffChars := selection.handoffChars, localUnion := selection.localUnion,
      projection := state.nextProjection.getD .automatic }
    state := { state with
      epoch := state.epoch + 1
      offers := []
      deliveredGraphs := state.deliveredGraphs.filter (fun key => !key.startsWith "d:"),
      nextProfile := none, nextProjection := none }
    writeJson files.state state
    writeJson files.pending pending
    pure (some pending)
  let some pending := prepared | return emptyHook
  Worker.cancel session "search"
  let handoff ← deliverForWork input pending prompt false
  let context := handoff.map (·.text) |>.getD ""
  pure <| if context == "" then emptyHook else hookContext "UserPromptSubmit" context

def toolFromHook (input : Json) (withResponse : Bool) : Except String ToolEvent :=
  ToolEvent.fromHook input withResponse

inductive PreToolState where
  | ignore
  | reserved (pending : PendingTurn)

inductive PostToolState where
  | ignore
  | completed (pending : PendingTurn)

def preToolUse (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  let turn ← IO.ofExcept (requiredString input "turn_id")
  let tool ← IO.ofExcept (toolFromHook input false)
  let preflight ← withSession session fun files => do
    let some state ← readState? files |
      pure PreToolState.ignore
    if !state.enabled then
      do
        removeIfExists files.pending
        pure PreToolState.ignore
    else
      let some pending ← readPendingBase? files |
        pure PreToolState.ignore
      if pending.turnId != turn || (pending.closed || pending.finalMessage.isSome) then
        pure PreToolState.ignore
      else
        let reserved := reserveTool pending tool
        writeJson files.pending reserved
        pure (.reserved reserved)
  match preflight with
  | .ignore => pure emptyHook
  | .reserved pending =>
      try
        let handoff ← deliverForWork input pending
          (canonicalToolWork tool) true none true
        if handoff.any (·.blocksCurrent) then
          withSession session fun files => do
            if let some current ← readPendingBase? files then
              if current.turnId = turn then
                writeJson files.pending (cancelTool current tool.useId)
          let text := handoff.map (·.text) |>.getD ""
          let fragments := handoff.map (fun candidate =>
            candidate.coveredFragments)
            |>.getD [] |>.map fun fragment =>
            "- " ++ treeWork (.text fragment)
          let matched := if fragments.isEmpty then "" else
            "\n\nREMOVE ONLY THESE COMPLETED FRAGMENTS:\n" ++
              "\n".intercalate fragments ++
              "\nEVERY OTHER SUBCOMMAND, PATH, SYMBOL, RANGE, AND REQUESTED FACT REMAINS OPEN."
          let instruction :=
            "Eggshell found completed prior native Work before this operation ran. Replan " ++
            "the call to omit only the covered Work and issue any genuinely uncovered " ++
            "remainder. Do not repeat covered Work merely to verify, cite, narrow, " ++
            "reformat, or reconstruct it."
          pure <| hookDeny (instruction ++ matched ++ "\n\n" ++
            (if text = "" then
              "The Outcome is already present in this native context; Eggshell did not resend it."
            else "Newly connected prior graph:\n\n" ++ text))
        else
          let text := handoff.map (·.text) |>.getD ""
          pure <| if text = "" then emptyHook else hookContext "PreToolUse" text
      catch error =>
        withSession session fun files => do
          if let some current ← readPendingBase? files then
            if current.turnId = turn then
              writeJson files.pending (cancelTool current tool.useId)
        throw error

/-- Buffered Stop input uses the same durable completion protocol. The actual
CLI only buffers small inputs; large bodies arrive through captureFinalOwned. -/
def captureBufferedFinal (input : Json) : IO Json := do
  let session ← IO.ofExcept (requiredString input "session_id")
  let files ← sessionFiles session
  let control := input.setObjVal! "last_assistant_message" Json.null
    |>.setObjVal! "_eggshell_stop_turn" Json.null
  let state ← (readJson? files.state stateJsonDefaults : IO (Option ThreadState))
  if state.any (! ·.enabled) then return control
  let some pending ← readPendingBase? files | return control
  unless matchesHookTurn pending (optionalString input "turn_id") do return control
  let control := control.setObjVal! "_eggshell_stop_turn" (.str pending.turnId)
  if let some message := optionalString input "last_assistant_message" then
    let sealed := {pending with
      finalMessage := some message
      finalCapture := none
      closed := true
      inFlight := []}
    queueCheckpoint files sealed
    recordFinalWitness files sealed
  pure control

/-- Captured final answers are enqueued before contacting the manager. The
Stop control message contains no answer body; an older captured turn cannot
seal a newly started turn. Non-string final fields keep optionalString semantics. -/
def captureFinalOwned (input : Json) (source : Storage.Ingress.Reference)
    (index : Storage.JsonFields.Index) : IO (Json × Bool) := do
  let session ← IO.ofExcept (requiredString input "session_id")
  let files ← sessionFiles session
  unless index.source == source.root && index.valid && index.fields.map Prod.fst == hookFieldKeys do
    throw (IO.userError "final field index does not belong to the captured input")
  let control := input.setObjVal! "last_assistant_message" Json.null
    |>.setObjVal! "_eggshell_stop_turn" Json.null
  let state ← (readJson? files.state stateJsonDefaults : IO (Option ThreadState))
  if state.any (! ·.enabled) then return (control, false)
  let some pending ← readPendingBase? files | return (control, false)
  unless pending.sessionId == session && matchesHookTurn pending (optionalString input "turn_id") do
    return (control, false)
  let control := control.setObjVal! "_eggshell_stop_turn" (.str pending.turnId)
  let some (_, some span) := index.fields.find? (·.1 == "last_assistant_message") |
    return (control, false)
  let objects ← IO.ofExcept (source.objects (← files.ingressObjects))
  let reader ← Storage.JsonFields.Reader.createRange objects.store source.root span
  unless (← reader.peek) == some 34 do return (control, false)
  let capture : CapturedFinal := {
    source, fields := (index.select finalFieldKeys).fields, session, turn := pending.turnId }
  let sealed ← IO.ofExcept (pending.sealCaptured capture)
  queueCheckpoint files sealed
  recordFinalWitness files sealed
  pure (control, true)

/-- Journal native results before contacting the manager or doing any search. -/
def captureTerminalOwned (input : Json) (source : Option Storage.Ingress.Reference := none)
    (index : Option Storage.JsonFields.Index := none) : IO (Json × Bool) := do
  if optionalString input "hook_event_name" == some "Stop" then
    if let some source := source then
      let some index := index | throw (IO.userError "captured Stop has no validated field index")
      return ← captureFinalOwned input source index
    return (← captureBufferedFinal input, false)
  if optionalString input "hook_event_name" != some "PostToolUse" then return (input, false)
  let session ← IO.ofExcept (requiredString input "session_id")
  let turn ← IO.ofExcept (requiredString input "turn_id")
  let files ← sessionFiles session
  -- These reads observe atomic metadata snapshots; no parser repair is done
  -- outside the state lock. Failure leaves the native receipt available.
  let state ← (readJson? files.state stateJsonDefaults : IO (Option ThreadState))
  if let some state := state then
    if !state.enabled then return (input, false)
  let receipt ← match source with
    | none => storeToolReceipt files (← IO.ofExcept (toolFromHook input true))
    | some reference =>
      let _ ← IO.ofExcept (requiredString input "tool_name")
      let useId ← IO.ofExcept (requiredString input "tool_use_id")
      storeHookReceipt files useId reference index
  registerToolReceipt files turn receipt
  if let some pending ← (readJson? files.pending pendingJsonDefaults : IO (Option PendingTurn)) then
    if pending.turnId == turn && !pending.closed && pending.finalMessage.isNone then
      queueCheckpoint files { pending with tools := [], toolReceipts := [receipt], inFlight := [] }
  -- The local body is durable before contacting the manager. Only its
  -- immutable identity crosses the bounded control channel.
  let control := input.setObjVal! "tool_input" Json.null
    |>.setObjVal! "tool_response" Json.null
    |>.setObjVal! "_eggshell_tool_receipt" (toJson receipt)
    |>.setObjVal! "_eggshell_capture_epoch" (toJson (state.map (·.epoch)))
  return (control, source.isSome)

def captureTerminal (input : Json) : IO Json := do
  pure (← captureTerminalOwned input).1

def terminalTool (input : Json) (files : SessionFiles) : IO (ToolEvent × Option ToolReceipt) := do
  match (input.getObjVal? "_eggshell_tool_receipt").toOption with
  | none => pure (← IO.ofExcept (toolFromHook input true), none)
  | some value =>
    let receipt ← IO.ofExcept (fromJson? value : Except String ToolReceipt)
    let tool ← loadToolReceipt files receipt
    unless optionalString input "tool_use_id" == some tool.useId &&
        optionalString input "tool_name" == some tool.name do
      throw (IO.userError "captured result does not belong to this hook")
    pure (tool, some receipt)

/-- Materialize the body-dependent key before entering the metadata lock.
The IO function boundary prevents inlining this work into the lock callback. -/
@[noinline] def observedHistoryKeys (session turn cwd : String) (tool : ToolEvent) : IO (List String) :=
  pure [nativeHistoryKey (compileOperationOutcomes (.text session) (.text turn) tool cwd).2]

/-- Indexed terminal hooks keep the captured result opaque. Only its control
identity enters the session transition and search RPC. Invocation/evidence
interpretation belongs to the independently admitted search worker. -/
def postToolReference (input : Json) (files : SessionFiles) (snapshot : PendingTurn)
    (capturedEpoch : Option Nat) : IO String := do
  let receipt ← match (input.getObjVal? "_eggshell_tool_receipt").toOption with
    | some value => IO.ofExcept (fromJson? value : Except String ToolReceipt)
    | none => storeToolReceipt files (← IO.ofExcept (toolFromHook input true))
  let prepared ← ObservationRequest.prepare files receipt
  unless optionalString input "tool_use_id" == some prepared.useId &&
      optionalString input "tool_name" == some prepared.name do
    throw (IO.userError "captured result does not belong to this hook")
  registerToolReceipt files snapshot.turnId receipt
  let postflight ← withSession snapshot.sessionId fun files => do
    let some state ← readState? files | return none
    let some pending ← readPendingBase? files | return none
    unless state.enabled && pending.sessionId == snapshot.sessionId &&
        pending.turnId == snapshot.turnId && !pending.closed && pending.finalMessage.isNone do
      return none
    queueCheckpoint files {pending with tools := [], toolReceipts := [receipt], inFlight := []}
    let pending := cancelTool pending prepared.useId
    writeJson files.pending pending
    let keys := if snapshot.cwd == pending.cwd then
        [ObservationRequest.historyKey receipt pending.sessionId pending.turnId pending.cwd] else []
    writeJson files.state (rememberObserved state capturedEpoch keys)
    pure (some pending)
  let some pending := postflight | return emptyHook
  try
    let handoff ← deliverForWork input pending "" false (observation := some receipt)
    let text := handoff.map (·.text) |>.getD ""
    pure <| if text == "" then emptyHook else hookContext "PostToolUse" text
  catch error =>
    IO.eprintln s!"Eggshell recorded the native result but omitted its handoff: {error}"
    pure emptyHook

def postToolUse (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  let turn ← IO.ofExcept (requiredString input "turn_id")
  let files ← sessionFiles session
  let capturedEpoch ← match (input.getObjVal? "_eggshell_capture_epoch").toOption with
    | some value => IO.ofExcept (fromJson? value : Except String (Option Nat))
    | none => pure ((← (readJson? files.state stateJsonDefaults : IO (Option ThreadState))).map (·.epoch))
  if let some pending ← readPendingBase? files then
    if pending.sessionId == session && pending.turnId == turn then
      return ← postToolReference input files pending capturedEpoch
  pure emptyHook

def postCompact (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  withSession session fun files => do
    if let some state ← readState? files then
      if state.enabled then writeJson files.state (compactState state)
  Worker.cancel session "search"
  pure emptyHook

def stop (input : Json) : IO String := do
  -- Direct callers and the CLI share the same pre-lock publication. A delayed
  -- RPC then observes completion; it cannot restore its old control payload.
  let input ← if (input.getObjVal? "_eggshell_stop_turn").isOk then pure input
    else captureBufferedFinal input
  let session ← IO.ofExcept (requiredString input "session_id")
  let turn := optionalString input "turn_id"
  let capturedTurn := (input.getObjVal? "_eggshell_stop_turn").toOption
  withSession session fun files => do
    let some state ← readState? files | return
    if !state.enabled then return
    if let some pending ← readPendingBase? files then
      if matchesHookTurn pending turn then
        if capturedTurn.any (· != .str pending.turnId) then return
        let sealed := {pending with closed := true, inFlight := []}
        writeJson files.pending sealed
        queueCheckpoint files sealed
        writeJson files.state { state with epoch := state.epoch + 1, offers := [] }
  Worker.cancel session "search"
  pure emptyHook

def interrupt (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  withSession session fun files => do
    if let some state ← readState? files then
      writeJson files.state { state with epoch := state.epoch + 1, offers := [] }
  Worker.cancel session "search"
  pure emptyHook

def sessionEnd (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  withSession session fun files => do
    if let some pending ← readPendingBase? files then deferPending files pending
    if let some state ← readState? files then
      writeJson files.state { state with epoch := state.epoch + 1, offers := [] }
  Worker.cancel session "search"
  pure emptyHook

def dispatchHook (input : Json) : IO String := do
  let event ← IO.ofExcept (requiredString input "hook_event_name")
  match event with
  | "SessionStart" => sessionStart input
  | "UserPromptSubmit" => userPromptSubmit input
  | "PreToolUse" => preToolUse input
  | "PostToolUse" => postToolUse input
  | "PostCompact" => postCompact input
  | "Stop" => stop input
  | "Interrupt" => interrupt input
  | "SessionEnd" => sessionEnd input
  | other => throw (IO.userError s!"unsupported Codex hook {other}")

end Eggshell.Plugin

module

public import Eggshell.Handoff
public import Eggshell.Continuation
public import Eggshell.MiniLM
public import Eggshell.Recovery
public import Eggshell.WorkValidity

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

def blockPrompt (reason : String) : String :=
  Json.mkObj [("decision", "block"), ("reason", reason)] |>.compress

def defaultState (config : Config.Config) : ThreadState :=
  { profile := config.defaultProfile }

def configFromHook (input : Json) (cwd : System.FilePath) : IO (Option Config.Config) := do
  let config? ← Config.loadWith cwd (optionalString input "_eggshell_config")
  config?.mapM fun config => do
    if config.semanticMatcherWasSet then pure config
    else
      pure { config with
        semanticMatcher := ← MiniLM.command (← Paths.installRoot) (← dataRoot) }

def pendingSelection (pending : PendingTurn) : Config.Selection :=
  let eggs := pending.read.map fun raw => {
    name := raw
    path := System.FilePath.mk raw
  }
  {
    label := pending.profile
    semanticMatcher := pending.semanticMatcher
    read := eggs
    write := pending.write.map fun raw => {
      name := raw
      path := System.FilePath.mk raw
    }
    handoffChars := pending.handoffChars
    localUnion := pending.localUnion
    episodeMode := pending.episodeMode
    rollingRpmLimit := pending.rollingRpmLimit
    rollingTpmLimit := pending.rollingTpmLimit
    softLimitPercent := pending.softLimitPercent
    maxEpisodeTokens := pending.maxEpisodeTokens
    maxEpisodeModelSteps := pending.maxEpisodeModelSteps
    continuationHandoffChars := pending.continuationHandoffChars
  }

def addDeliveredGraphs (state : ThreadState) (keys : List String) : ThreadState :=
  { state with deliveredGraphs := (state.deliveredGraphs ++ keys).eraseDups }

def addVisibleRoots (state : ThreadState) (roots : List Value) : ThreadState :=
  { state with visibleRoots :=
      (state.visibleRoots ++ roots.map valueEncoding).eraseDups }

/-- Promotion does not prove visibility after native-history compaction. The
    promoted graph remains eligible for the next handoff in that delivery epoch. -/
def rememberNativePromotion (state : ThreadState) (relations : List Value) : ThreadState :=
  if state.afterCompaction then state else
    addVisibleRoots (addDeliveredGraphs state
      (relations.map nativeHistoryKey)) relations

@[simp] theorem compacted_promotion_stays_undelivered
    (state : ThreadState) (compacted : state.afterCompaction = true)
    (relations : List Value) :
    (rememberNativePromotion state relations).deliveredGraphs = state.deliveredGraphs ∧
      (rememberNativePromotion state relations).visibleRoots = state.visibleRoots := by
  simp [rememberNativePromotion, compacted]

def recordHandoff (state : ThreadState) (handoff : Handoff) : ThreadState :=
  { (addVisibleRoots (addDeliveredGraphs state handoff.deliveredGraphs)
      handoff.roots) with
    lastHandoff := handoff.text
    lastReason := handoff.reason }

/-- Every semi-naive delta has its own transport budget. -/
def recordHandoffWithin (limit : Nat) (state : ThreadState)
    (handoff : Handoff) : Option ThreadState :=
  if handoff.text.length ≤ limit then some (recordHandoff state handoff) else none

theorem recordHandoffWithin_is_per_delta (limit : Nat) (state : ThreadState)
    (handoff : Handoff) :
    (recordHandoffWithin limit state handoff).isSome =
      decide (handoff.text.length ≤ limit) := by
  unfold recordHandoffWithin
  split <;> simp_all

/-- The current stage is native history, not an imported dependency of itself. -/
def importedRoots (staged roots : List Value) : List Value :=
  roots.filter fun root => !staged.contains root

theorem importedRoot_is_external {staged roots : List Value} {root : Value}
    (imported : root ∈ importedRoots staged roots) : root ∉ staged := by
  simpa [importedRoots] using (List.mem_filter.mp imported).2

def resolveDefault (files : SessionFiles) (state : ThreadState)
    (pending : PendingTurn) : IO ThreadState := do
  match pending.finalMessage with
  | none =>
      /-
      A disconnected turn has no parent result, but every terminal PostToolUse
      already recorded a real Work→Outcome edge. Preserve those observations
      with their open remainder; unresolved in-flight calls never enter the
      compiler. They remain delivered for this Codex thread because reconnect
      and automatic continuation resume that same native history. Compaction
      clears `deliveredGraphs`, while a different session has independent state.
      -/
      let nextState ← if !pending.tools.isEmpty then
        if let some target := pending.write then
          let promotion ← promote pending (System.FilePath.mk target)
          let _ ← Continuation.write files pending promotion
          pure (rememberNativePromotion state promotion.outcomeRelations)
        else pure state
      else pure state
      removeIfExists files.pending
      pure nextState
  | some _ =>
      let nextState ← match pending.write with
        | none => pure state
        | some target =>
            let promotion ← promote pending (System.FilePath.mk target)
            let _ ← Continuation.write files pending promotion
            pure (rememberNativePromotion state promotion.outcomeRelations)
      removeIfExists files.pending
      pure nextState

def sessionStart (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  if optionalString input "source" = some "compact" then
    withSession session fun files => do
      if let some state ← (readJson? files.state : IO (Option ThreadState)) then
        writeJson files.state {
          state with
          deliveredGraphs := []
          visibleRoots := []
          afterCompaction := true
          lastHandoff := ""
          lastReason := "compacted; graph may be resent"
        }
      pure emptyHook
  else do
    let output ← withSession session fun files => do
      let cwd := System.FilePath.mk ((optionalString input "cwd").getD ".")
      let config ← configFromHook input cwd
      if let some config := config then
        if !(← files.state.pathExists) then
          writeJson files.state (defaultState config)
      let pending ← (readJson? files.pending : IO (Option PendingTurn))
      pure <| match pending with
        | some pending =>
            if pending.finalMessage.isSome then
              systemMessage "Eggshell recovered a sealed staged turn; use !egg keep or !egg drop."
            else emptyHook
        | none => emptyHook
    Recovery.register session input
    pure output

def userPromptSubmit (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  let turn ← IO.ofExcept (requiredString input "turn_id")
  let cwd := System.FilePath.mk (← IO.ofExcept (requiredString input "cwd"))
  let prompt ← IO.ofExcept (requiredString input "prompt")
  /-
  Automatic recovery wraps the original request in a transport instruction.
  That envelope is control data, not a new Work.  Matching, open-remainder
  construction, and persistence therefore share the recovered root surface.
  -/
  let workPrompt := Recovery.originalPrompt prompt
  withSession session fun files => do
    let config? ← configFromHook input cwd
    let some config := config? | pure emptyHook
    let mut state := (← (readJson? files.state : IO (Option ThreadState))).getD
      (defaultState config)
    let episodeInvestigation := state.nextInvestigationId
    let episodeGeneration := state.nextEpisodeGeneration.getD 0
    let inheritedPriorContext := state.nextPriorContext
    let inheritedProjectedRoots := state.nextProjectedRoots
    let inheritedProgress := state.nextProgressMessages
    let previous ← (readJson? files.pending : IO (Option PendingTurn))
    let recovery ← Recovery.readStatus files
    let continuation := previous.any fun pending =>
      recovery.ticket.any fun ticket => ticket.acceptsContinuation pending prompt
    let investigation := episodeInvestigation.orElse fun _ =>
      if continuation then
        previous.map (fun pending => pending.investigationId) |>.filter (!·.isEmpty)
      else none
    if let some pending := previous then
      /-
      A repeated hook for the same turn is idempotent. A distinct turn proves
      that the previous one can no longer receive a final response here, so its
      observed outcomes are recovered before extracting the new handoff.
      -/
      if pending.turnId == turn then return emptyHook
      state ← resolveDefault files state pending
    if !continuation then
      state := { state with retryGeneration := state.retryGeneration + 1 }
      Recovery.noteUserWork files
    else
      Recovery.noteContinuationStarted files turn
    let profileName := state.nextProfile.getD state.profile
    let selection ← match Config.resolve config profileName with
      | .ok selection => pure selection
      | .error message => throw (IO.userError message)
    let projection := state.nextProjection.getD .automatic
    let handoff ← match projection with
      | .automatic =>
          automaticHandoff selection workPrompt state.deliveredGraphs false
            (enableLocalUnion := selection.localUnion)
      | .none => pure none
      | .roots keys => manualHandoff selection workPrompt keys
    let handoff := handoff.bind fun candidate =>
      (recordHandoffWithin selection.handoffChars state candidate).map fun next =>
        (candidate, next)
    let context := handoff.map (·.1.text) |>.getD ""
    let contextRoots := handoff.map (fun selected =>
      selected.1.roots.map valueEncoding) |>.getD []
    if let some (_, next) := handoff then state := next
    state := {
      state with
      nextProfile := none
      nextProjection := none
      nextInvestigationId := none
      nextEpisodeGeneration := none
      nextPriorContext := none
      nextProjectedRoots := []
      nextProgressMessages := []
      afterCompaction := false
      lastReason := handoff.map (·.1.reason) |>.getD "no graph matched"
    }
    let pending : PendingTurn := {
      sessionId := session
      turnId := turn
      investigationId := investigation.getD
        (Continuation.investigationId session turn)
      episodeId := session
      episodeGeneration
      cwd := cwd.toString
      prompt := workPrompt
      profile := selection.label
      semanticMatcher := selection.semanticMatcher
      read := selection.read.map (·.path.toString)
      write := selection.write.map (·.path.toString)
      handoffChars := selection.handoffChars
      localUnion := selection.localUnion
      episodeMode := selection.episodeMode
      rollingRpmLimit := selection.rollingRpmLimit
      rollingTpmLimit := selection.rollingTpmLimit
      softLimitPercent := selection.softLimitPercent
      maxEpisodeTokens := selection.maxEpisodeTokens
      maxEpisodeModelSteps := selection.maxEpisodeModelSteps
      continuationHandoffChars := selection.continuationHandoffChars
      projection
      priorContext := inheritedPriorContext.getD context
      projectedRoots := match inheritedPriorContext with
        | some _ => inheritedProjectedRoots
        | none => contextRoots
      progressMessages := inheritedProgress
      /- Unknown evidence remains advisory across a fresh episode; it is not
         erased merely because it cannot block current Work. -/
      upstreamRoots := state.visibleRoots.filter
        (Continuation.operatorIs .outcome)
    }
    writeJson files.state state
    writeJson files.pending pending
    pure <| if context = "" then emptyHook
      else hookContext "UserPromptSubmit" context

def toolFromHook (input : Json) (withResponse : Bool) : Except String ToolEvent := do
  pure {
    name := ← requiredString input "tool_name"
    useId := ← requiredString input "tool_use_id"
    input := jsonField input "tool_input"
    response := if withResponse then jsonField input "tool_response" else ""
  }

def deliverForWork (session : String) (pending : PendingTurn)
    (work : String) (enforce : Bool)
    (evidenceText : Option String := none) (staged : List Value := [])
    (currentTool : Option ToolEvent := none) :
    IO (Option Handoff) :=
  /-
  Matching may be expensive, but the lock is per Codex session. This makes
  graph novelty, byte-budget admission, and state publication one atomic
  semi-naive step while unrelated sessions remain fully parallel.
  -/
  withSession session fun files => do
    let some initial ← (readJson? files.state : IO (Option ThreadState)) |
      pure none
    if pending.projection != .automatic || pending.read.isEmpty then pure none
    else
      let handoff ← automaticHandoff (pendingSelection pending) work
        initial.deliveredGraphs enforce evidenceText staged (!initial.afterCompaction)
        pending.localUnion (validateCurrent := fun edge =>
          match currentTool with
          | some tool => WorkValidity.completedCurrent
              (System.FilePath.mk pending.cwd) tool edge
          | none => pure false)
      match handoff with
      | none => pure none
      | some handoff =>
          match recordHandoffWithin pending.handoffChars initial handoff with
          | none => pure none
          | some next =>
              writeJson files.state next
              if let some current ←
                  (readJson? files.pending : IO (Option PendingTurn)) then
                if current.turnId = pending.turnId then
                  let imported := (importedRoots staged handoff.roots).map valueEncoding
                    |>.filter (Continuation.operatorIs .outcome) |>.eraseDups
                  writeJson files.pending {
                    current with
                    upstreamRoots := current.upstreamRoots ++
                      imported.filter (fun root => !current.upstreamRoots.contains root)
                  }
              pure (some handoff)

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
    let some pending ← (readJson? files.pending : IO (Option PendingTurn)) |
      pure PreToolState.ignore
    if pending.turnId != turn || pending.finalMessage.isSome then
      pure PreToolState.ignore
    else
      let reserved := reserveTool pending tool
      writeJson files.pending reserved
      pure (.reserved reserved)
  match preflight with
  | .ignore => pure emptyHook
  | .reserved pending =>
      try
        let staged ← IO.ofExcept (stagedGraphValues pending)
        let handoff ← deliverForWork session pending
          (canonicalToolWork tool) true none staged (some tool)
        if handoff.any (·.blocksCurrent) then
          withSession session fun files => do
            if let some current ← (readJson? files.pending : IO (Option PendingTurn)) then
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
          if let some current ← (readJson? files.pending : IO (Option PendingTurn)) then
            if current.turnId = turn then
              writeJson files.pending (cancelTool current tool.useId)
        throw error

def postToolUse (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  let turn ← IO.ofExcept (requiredString input "turn_id")
  let tool ← IO.ofExcept (toolFromHook input true)
  let postflight ← withSession session fun files => do
    let some pending ← (readJson? files.pending : IO (Option PendingTurn)) |
      pure PostToolState.ignore
    if pending.turnId != turn || pending.finalMessage.isSome then
      pure PostToolState.ignore
    else
      let evidence ← WorkValidity.capture (System.FilePath.mk pending.cwd) tool
      let pending := finishTool pending { tool with evidence }
      writeJson files.pending pending
      pure (.completed pending)
  match postflight with
  | .ignore => pure emptyHook
  | .completed pending =>
      try
        let handoff ← deliverForWork session pending
          (canonicalToolWork tool) false
          (if tool.response.trimAscii.isEmpty then none else some (canonicalJson tool.response))
        let text := handoff.map (·.text) |>.getD ""
        pure <| if text = "" then emptyHook else hookContext "PostToolUse" text
      catch error =>
        IO.eprintln s!"Eggshell recorded the native result but omitted its handoff: {error}"
        pure emptyHook

def postCompact (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  withSession session fun files => do
    if let some state ← (readJson? files.state : IO (Option ThreadState)) then
      writeJson files.state {
        state with
        deliveredGraphs := []
        visibleRoots := []
        afterCompaction := true
        lastHandoff := ""
        lastReason := "compacted; graph may be resent"
      }
    pure emptyHook

def stop (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  let turn := optionalString input "turn_id"
  let finalMessage ← IO.ofExcept (requiredString input "last_assistant_message")
  let sealed ← withSession session fun files => do
    if let some pending ← (readJson? files.pending : IO (Option PendingTurn)) then
      if matchesHookTurn pending turn then
        let pending := {
          pending with
          finalMessage := some finalMessage
          /-
          PreToolUse is only a transient duplicate-execution reservation.
          A missing PostToolUse has no observed result and therefore contributes
          no Outcome, but it cannot invalidate completed siblings or the parent
          turn.  Stop discards precisely those unresolved reservations.
          -/
          inFlight := []
        }
        writeJson files.pending pending
        return some pending
    pure none
  if let some pending := sealed then
    if let some command := pending.semanticMatcher then
      SemanticMatcher.enqueueWork command (.text pending.prompt) pending.prompt
  pure emptyHook

def sessionEnd (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  withSession session fun files => do
    let some state ← (readJson? files.state : IO (Option ThreadState)) | pure emptyHook
    let some pending ← (readJson? files.pending : IO (Option PendingTurn)) | pure emptyHook
    let state ← resolveDefault files state pending
    writeJson files.state state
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
  | "SessionEnd" => sessionEnd input
  | other => throw (IO.userError s!"unsupported Codex hook {other}")

def codexHook : IO UInt32 := do
  let inputText ← (← IO.getStdin).readToEnd
  match Json.parse inputText with
  | .error message =>
      IO.eprintln s!"Eggshell ignored malformed hook input: {message}"
      IO.println emptyHook
      pure 0
  | .ok input =>
      try
        IO.println (← dispatchHook input)
        pure 0
      catch error =>
        IO.eprintln s!"Eggshell hook failed open: {error}"
        IO.println emptyHook
        pure 0

end Eggshell.Plugin

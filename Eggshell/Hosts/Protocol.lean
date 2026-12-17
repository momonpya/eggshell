module

public import Eggshell.Hosts.Contracts
public import Eggshell.Util.Sha256
public import Eggshell.Codex.PluginModel
public import Eggshell.Codex.PluginHooks

@[expose] public section

namespace Eggshell.Hosts
open Lean Eggshell.Plugin

def sessionKey (identity : Identity) : String :=
  identity.host.name ++ "-" ++ Sha256.hex identity.native.toUTF8

/-- Bound retained finished call/receipt history to prevent unbounded O(n^2) growth. -/
def maxRetainedHistory : Nat := 64

structure Receipt where
  stamp : String
  call : Call
  deriving Repr, ToJson, FromJson

structure DeferredTool where
  callId : String
  turnId : String
  stepIdx : Option Nat := none
  toolName : String
  toolInput : Json
  cwd : String
  deriving ToJson, FromJson

structure Correlation where
  owner : Identity
  turn : Option String := none
  turnStartStep : Option Nat := none
  calls : List Call := []
  receipts : List Receipt := []
  deferred : List DeferredTool := []
  deriving ToJson

instance : FromJson Correlation where
  fromJson? json := do
    let owner ← fromJson? (← json.getObjVal? "owner")
    let turn ← match json.getObjVal? "turn" with
      | .ok .null | .error _ => pure none
      | .ok v => fromJson? v
    let turnStartStep ← match json.getObjVal? "turnStartStep" with
      | .ok .null | .error _ => pure none
      | .ok v => fromJson? v
    let calls ← match json.getObjVal? "calls" with
      | .ok v => fromJson? v
      | .error _ => pure []
    let receipts ← match json.getObjVal? "receipts" with
      | .ok v => fromJson? v
      | .error _ => pure []
    let deferred ← match json.getObjVal? "deferred" with
      | .ok v => fromJson? v
      | .error _ => pure []
    pure { owner, turn, turnStartStep, calls, receipts, deferred }

def pruneCorrelation (state : Correlation) (closedTurn : Option String := none) : Correlation :=
  -- Retain unfinished calls with explicit native tool IDs (c.id == c.native) so
  -- late PostToolUse hooks arriving after Stop still attribute to their original
  -- turn, while dropping closed-turn signature-only calls (c.id != c.native) that
  -- could otherwise collide with later turns. Bound all buckets to maxRetainedHistory.
  let active := state.calls.filter fun c =>
    !c.finished && (closedTurn.all (· != c.turn) || c.id == c.native)
  let keptActive := active.drop (active.length - maxRetainedHistory)
  let finished := state.calls.filter (·.finished)
  let keptFinished := finished.drop (finished.length - maxRetainedHistory)
  let keptReceipts := state.receipts.drop (state.receipts.length - maxRetainedHistory)
  { state with calls := keptActive ++ keptFinished, receipts := keptReceipts }

def requiredText (raw : Json) (key : String) : Except String String := do
  let value ← requiredString raw key
  if value.isEmpty then throw ("hook must provide nonempty " ++ key)
  pure value

def optionalText (raw : Json) (key : String) : Except String (Option String) := do
  if !(raw.getObjVal? key).isOk || raw.getObjValD key == .null then return none
  some <$> requiredText raw key

def identify (host : Host) (raw : Json) : Except String Identity := do
  let key := match host with
    | .cursor => "conversation_id"
    | .agy => "conversationId"
    | _ => "session_id"
  pure ⟨host, ← requiredText raw key⟩

def directory (raw : Json) : Except String String := do
  let cwd := optionalString raw "cwd" |>.filter (!·.isEmpty)
  let cwd ← match cwd with
    | some value => pure value
    | none => match raw.getObjValD "workspace_roots" with
      | .arr #[.str path] => pure path
      | _ => match raw.getObjValD "workspacePaths" with
        | .arr #[.str path] => pure path
        | _ => throw "hook must identify one project working directory"
  if !(System.FilePath.mk cwd).isAbsolute then throw "hook working directory must be absolute"
  pure cwd

def nativeEventName (host : Host) (raw : Json) : Option String :=
  if host == .agy then
    (optionalString raw "hookEventName").orElse fun _ => optionalString raw "hook_event_name"
  else
    optionalString raw "hook_event_name"

def nativeEvent (host : Host) (raw : Json) : Option Event :=
  (events host).find? (fun pair => some pair.1 == nativeEventName host raw) |>.map (·.2)

def bindCall (state : Correlation) (id native turn : String) : Except String Correlation := do
  match state.calls.find? (·.id == id) with
  | some old =>
      if old.turn != turn then throw "native tool ID was reused across different turns"
      return state
  | none => return { state with calls := state.calls ++ [⟨id, native, turn, false, false⟩] }

/-- Canonical JSON objects are sorted by Lean's JSON representation. -/
def signature (name : String) (args : Json) : String :=
  Sha256.hex (Json.arr #[.str name, args] |>.compress.toUTF8)

inductive Normalized where
  | event (input : Json) (state : Correlation)
  | unattributed (input : Json) (recordable : Bool)
  | ignore (state : Correlation)

inductive InlineControl where
  | none
  | allowed (args : List String)
  | rejected (reason : String)
  deriving BEq, DecidableEq

/-- Allowlist of safe, fast session-control commands executable from inline chat `!egg`.
    Filesystem/config mutators (`install`, `uninstall`, `init`) and long-running `warm`
    are rejected inline and must be invoked from a terminal. -/
def isAllowedInlineArgs : List String → Bool
  | [] => true
  | ["on"] | ["off"] | ["drop"] | ["graph"] | ["why"] | ["inspect"] | ["doctor"] => true
  | ["keep"] | ["keep", _] | ["diff"] | ["diff", _] => true
  | ["use", _] | ["next", _] | ["next", "graph", _] | ["class", _] => true
  | "find" :: _ :: _ => true
  | _ => false

def parseInlineControl (prompt : String) : InlineControl :=
  let trimmed := prompt.trimAscii.toString
  if trimmed == "!egg" then .allowed []
  else if trimmed.startsWith "!egg " then
    let args := (trimmed.drop 5).toString.splitOn " " |>.filter (!·.isEmpty)
    if isAllowedInlineArgs args then .allowed args
    else .rejected "inline !egg only permits session inspection/control commands (use `egg` in a terminal for install, uninstall, init, warm, union, or split)"
  else .none

def promptText? (host : Host) (raw : Json) : Option String :=
  if host == .agy then
    (optionalString raw "lastUserInput").filter (!·.isEmpty)
  else
    (optionalString raw "prompt").filter (!·.isEmpty)

/-- Map Antigravity's read_file/write_file/edit_file camelCase path keys to `path`
    at the host boundary so SourceObservation tracks local files without changing
    core Codex Matcher/SourceEvidence rules. -/
def normalizeAgyToolArgs (name : String) (args : Json) : Json :=
  if ["read_file", "write_file", "edit_file", "view_file", "write_to_file", "replace_file_content"].contains name then
    if (args.getObjVal? "path").isOk then args
    else
      let found := ["Path", "AbsolutePath", "TargetFile"].findSome? fun key =>
        (args.getObjValAs? String key).toOption
      match found with
      | some p => args.setObjVal! "path" (toJson p)
      | none => args
  else args

def normalize (host : Host) (event : Event) (raw : Json) (state : Correlation)
    (fresh : String) : Except String Normalized := do
  let identity ← identify host raw
  if !ownerMatches state.owner identity then throw "adapter session identity mismatch"
  let cwd ← directory raw
  -- Antigravity PreInvocation fires before every model call in a turn; only
  -- invocationNum == 0 starts a new user turn.
  if host == .agy && event == .prompt then
    let invocation := (raw.getObjValAs? Nat "invocationNum").toOption.getD 0
    if invocation != 0 then
      return .ignore state
  -- For Antigravity Stop, TERMINAL_CUSTOM_HOOK (e.g. after inline !egg) must not
  -- touch the prior turn; only NO_TOOL_CALL is a normal completed Stop; all other
  -- reasons (USER_CANCELED, ERROR, MAX_INVOCATIONS, MAX_TOKEN_BUDGET_EXCEEDED, etc.)
  -- downgrade to Interrupt so partial/aborted output is not promoted.
  if host == .agy && event == .stop then
    if optionalString raw "terminationReason" == some "TERMINAL_CUSTOM_HOOK" then
      return .ignore state
  let effectiveEvent :=
    if host == .agy && event == .stop then
      if optionalString raw "terminationReason" == some "NO_TOOL_CALL" then .stop
      else .interrupt
    else event
  let mut result := Json.mkObj [("session_id", toJson (sessionKey identity)),
    ("cwd", toJson cwd), ("hook_event_name", toJson effectiveEvent.engineName)]
  for key in ["source", "prompt", "tool_name", "tool_input", "tool_response"] do
    if let .ok value := raw.getObjVal? key then result := result.setObjVal! key value
  let explicitTurn ← optionalText raw (if host == .cursor then "generation_id" else "turn_id")
  if event == .prompt then
    let prompt ← match promptText? host raw with
      | some text => pure text
      | none =>
          if host == .agy then return .ignore state
          else throw "hook must provide nonempty prompt"
    let turn := explicitTurn.getD fresh
    let startStep := if host == .agy then (raw.getObjValAs? Nat "initialNumSteps").toOption else none
    result := result.setObjVal! "prompt" (toJson prompt) |>.setObjVal! "turn_id" (toJson turn)
    return .event result { state with turn := some turn, turnStartStep := startStep }
  let turn := explicitTurn.or state.turn
  if let some turn := turn then result := result.setObjVal! "turn_id" (toJson turn)
  let mut state := state
  if event == .before || event == .after then
    let (name, args, explicitCall) ←
      if host == .agy then
        let toolCall ← raw.getObjVal? "toolCall"
        let name ← requiredText toolCall "name"
        let rawArgs := (toolCall.getObjVal? "args").toOption.getD (Json.mkObj [])
        let args := normalizeAgyToolArgs name rawArgs
        let explicitCall ← optionalText toolCall "id"
        pure (name, args, explicitCall)
      else
        let name ← requiredText raw "tool_name"
        let args ← raw.getObjVal? "tool_input"
        let explicitCall ← optionalText raw "tool_use_id"
        pure (name, args, explicitCall)
    result := result.setObjVal! "tool_name" (toJson name) |>.setObjVal! "tool_input" args
    let native := explicitCall.getD (signature name args)
    let stamp := (optionalString raw "timestamp" |>.filter (!·.isEmpty)).map fun time =>
      Sha256.hex (Json.arr #[.str ((nativeEventName host raw).getD ""), .str native, .str time] |>.compress.toUTF8)
    if event == .before then
      let some turn := turn | throw "tool arrived before a user turn"
      let id := explicitCall.or stamp |>.getD fresh
      state ← bindCall state id native turn
      result := result.setObjVal! "tool_use_id" (toJson id)
    else
      let failed := ["PostToolUseFailure", "postToolUseFailure"].contains
        ((nativeEventName host raw).getD "") ||
        (host == .agy && (optionalString raw "error").any (!·.isEmpty))
      let response ← if failed then pure (Json.mkObj [("error", raw.getObjValD "error"), ("is_error", .bool true)])
        else if host == .cursor then
          let response := raw.getObjValD "tool_output"
          pure <| match response with
            | .str text => (Json.parse text).toOption.getD response
            | _ => response
        else if host == .agy then
          pure ((raw.getObjVal? "tool_response").toOption.getD (Json.mkObj []))
        else raw.getObjVal? "tool_response"
      result := result.setObjVal! "tool_response" response
      let previous := stamp.bind fun stamp => state.receipts.find? (·.stamp == stamp)
      let chosen ← match previous with
        | some receipt => pure (some receipt.call)
        | none =>
          let eligible := state.calls.filter fun c =>
            (match explicitCall with
             | some id => c.id == id
             | none => c.native == native && !c.finished) &&
            (explicitTurn.all (· == c.turn))
          if eligible.isEmpty && explicitCall.isSome && explicitTurn.isSome then
            let id := explicitCall.getD ""
            let origin := explicitTurn.getD ""
            state ← bindCall state id native origin
            pure (state.calls.find? (·.id == id))
          else pure ((chooseCall eligible).map (·.val))
      let some call := chosen |
        let candidates := state.calls.filter (·.native == native)
        let body := Json.mkObj ((result.getObj?.toOption.map (·.toList) |>.getD [])
          |>.filter (·.1 != "turn_id"))
        return .unattributed body (!candidates.isEmpty && candidates.all (·.writable))
      state := { state with calls := state.calls.map fun c =>
        if c.id == call.id then { c with finished := true } else c }
      if let some stamp := stamp then
        if !(state.receipts.any (·.stamp == stamp)) then
          state := { state with receipts := state.receipts ++ [⟨stamp, call⟩] }
      result := result.setObjVal! "tool_use_id" (toJson call.id)
        |>.setObjVal! "turn_id" (toJson call.turn)
  if effectiveEvent == .stop then
    if let some text := optionalString raw (if host == .gemini then "prompt_response" else "last_assistant_message") then
      result := result.setObjVal! "last_assistant_message" (toJson text)
  if effectiveEvent == .stop || effectiveEvent == .interrupt || effectiveEvent == .finish then
    state := pruneCorrelation { state with turn := none, turnStartStep := none } turn
  return .event result state

def proposal (host : Host) (event : Event) (output : Json) : Reply :=
  let fields := output.getObjValD "hookSpecificOutput"
  let context := optionalString fields "additionalContext" |>.filter (!·.isEmpty)
  let denial := if optionalString fields "permissionDecision" == some "deny" then
    optionalString fields "permissionDecisionReason" |>.filter (!·.isEmpty) else none
  projectReply host event context denial

def replyJson (host : Host) (event : Event) : Reply → Json
  | .quiet => Json.mkObj []
  | .deny reason =>
    match host with
    | .claude | .opencode | .pi => Json.mkObj [("hookSpecificOutput", Json.mkObj [
        ("hookEventName", .str "PreToolUse"), ("permissionDecision", .str "deny"),
        ("permissionDecisionReason", .str reason)])]
    | .gemini | .agy => Json.mkObj [("decision", .str "deny"), ("reason", .str reason)]
    | .cursor => Json.mkObj [("permission", .str "deny"), ("agent_message", .str reason)]
  | .context text =>
    match host with
    | .cursor => Json.mkObj [("additional_context", .str text)]
    | .agy => Json.mkObj [("injectSteps", .arr #[Json.mkObj [
        ("systemMessage", Json.mkObj [("systemMessage", .str text)])]])]
    | _ => Json.mkObj [("hookSpecificOutput", Json.mkObj [
        ("hookEventName", .str (if host == .gemini then
          if event == .prompt then "BeforeAgent" else "AfterTool" else event.engineName)),
        ("additionalContext", .str text)])]

/-- Wire response for an Antigravity inline `!egg` control command issued in chat.
    `systemMessage` stays empty (`""`) so subsequent turns never spend model
    tokens on control output; `metadata.user_markdown` renders the output
    directly in the UI and `terminationBehavior: "terminate"` skips the model call. -/
def agyControlReplyJson (text : String) : Json :=
  Json.mkObj [
    ("injectSteps", .arr #[Json.mkObj [
      ("systemMessage", Json.mkObj [
        ("systemMessage", .str ""),
        ("metadata", Json.mkObj [("user_markdown", .str ("```\n" ++ text ++ "\n```"))])])]]),
    ("terminationBehavior", .str "terminate")]

theorem stop_wire_is_empty (host : Host) (output : Json) :
    replyJson host .stop (proposal host .stop output) = Json.mkObj [] := by
  simp [proposal, stop_is_quiet, replyJson]

end Eggshell.Hosts

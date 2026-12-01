module

public import Eggshell.Config
public import Eggshell.Blake3
public import Eggshell.FileSystem
public import Eggshell.ValueHash
public import Eggshell.ValueJson
public import Eggshell.Freshness
public import Eggshell.DeliveryValidity
public import Eggshell.Lifecycle
public import Eggshell.Storage.Ingress
public import Lean.Data.Json.FromToJson

@[expose] public section

namespace Eggshell.Plugin

open Lean

inductive Projection where
  | automatic
  | none
  | roots (values : List String)
  deriving Repr, DecidableEq, ToJson, FromJson

structure DeliveryOffer where
  id : String
  stamp : RequestStamp
  graphs : List String
  text : String
  reason : String
  validity : List DeliveryValidity.Notice := []
  deriving Repr, ToJson

/-- Pending offers from before validity tracking retain their normal receipt
fence. Only an absent field gets a default; malformed values are rejected. -/
instance : FromJson DeliveryOffer where
  fromJson? json := do
    let validity ← match json.getObjVal? "validity" with
      | .ok value => fromJson? value
      | .error _ => pure []
    pure {
      id := ← json.getObjValAs? String "id"
      stamp := ← json.getObjValAs? RequestStamp "stamp"
      graphs := ← json.getObjValAs? (List String) "graphs"
      text := ← json.getObjValAs? String "text"
      reason := ← json.getObjValAs? String "reason"
      validity }

structure ThreadState where
  profile : String
  /-- When false, hooks neither stage work nor read or send graph context. -/
  enabled : Bool := true
  nextProfile : Option String := none
  nextProjection : Option Projection := none
  deliveredGraphs : List String := []
  validity : List DeliveryValidity.Notice := []
  /-- Native history may have discarded previously visible staged Outcomes. -/
  afterCompaction : Bool := false
  lastHandoff : String := ""
  lastReason : String := ""
  epoch : Nat := 0
  offers : List DeliveryOffer := []
  deriving Repr, ToJson, FromJson

structure ToolEvent where
  name : String
  useId : String
  input : String
  response : String
  deriving Repr, DecidableEq, BEq, ToJson, FromJson

/-- Shared interpretation of an original native hook, used by direct hooks
and by a chunk-backed receipt. Only transport representation differs. -/
def ToolEvent.fromHook (input : Json) (withResponse : Bool) : Except String ToolEvent := do
  pure {
    name := ← input.getObjVal? "tool_name" >>= Json.getStr?
    useId := ← input.getObjVal? "tool_use_id" >>= Json.getStr?
    input := input.getObjValD "tool_input" |>.compress
    response := if withResponse then input.getObjValD "tool_response" |>.compress else "" }

/-- A queue or transport carries this reference, never another copy of a dump. -/
structure ToolReceipt where
  id : String
  useId : String
  bytes : Nat
  deriving Repr, DecidableEq, BEq, ToJson, FromJson

def ToolReceipt.accepts (receipt : ToolReceipt) (tool : ToolEvent) : Bool :=
  receipt.useId == tool.useId

theorem accepted_receipt_keeps_operation (receipt : ToolReceipt) (tool : ToolEvent)
    (accepted : receipt.accepts tool = true) : receipt.useId = tool.useId := by
  simpa [ToolReceipt.accepts] using accepted

/-- A final answer retains only an immutable input capability and its small
field index. Session/turn ownership is checked again by the saving worker. -/
structure CapturedFinal where
  source : Storage.Ingress.Reference
  fields : Storage.JsonFields.Fields
  session : String
  turn : String
  deriving Repr, ToJson, FromJson

structure PendingTurn where
  sessionId : String
  turnId : String
  cwd : String
  prompt : String
  profile : String
  semanticMatcher : Option (List String)
  read : List String
  write : Option String
  handoffChars : Nat
  localUnion : Bool := true
  projection : Projection
  /--
  Native occurrences awaiting a possible PostToolUse result. Codex may omit the
  terminal hook, so this state is correlation only and never execution authority.
  -/
  inFlight : List ToolEvent := []
  tools : List ToolEvent := []
  /-- Immutable observed bodies awaiting promotion; independent of journal updates. -/
  toolReceipts : List ToolReceipt := []
  finalMessage : Option String := none
  finalCapture : Option CapturedFinal := none
  closed : Bool := false
  deriving Repr, ToJson, FromJson

def PendingTurn.hasFinal (pending : PendingTurn) : Bool :=
  pending.finalMessage.isSome || pending.finalCapture.isSome

def PendingTurn.sealCaptured (pending : PendingTurn) (capture : CapturedFinal) :
    Except String PendingTurn :=
  if capture.session == pending.sessionId && capture.turn == pending.turnId then
    .ok {pending with
      finalMessage := none
      finalCapture := some capture
      closed := true
      inFlight := []}
  else .error "captured final response belongs to another turn"

theorem captured_final_sealed (pending sealed : PendingTurn) (capture : CapturedFinal)
    (accepted : pending.sealCaptured capture = .ok sealed) :
    capture.session = pending.sessionId ∧ capture.turn = pending.turnId ∧
      sealed.finalMessage = none ∧ sealed.finalCapture = some capture ∧ sealed.closed = true := by
  unfold PendingTurn.sealCaptured at accepted
  split at accepted
  · rename_i valid
    have ownership : capture.session = pending.sessionId ∧ capture.turn = pending.turnId := by
      simpa using valid
    cases accepted
    exact ⟨ownership.1, ownership.2, rfl, rfl, rfl⟩
  · contradiction

/-- A completion witness records that a final answer was durably queued. It
does not select the newest of several answers: each queued answer keeps its own
payload, and reconciliation never overwrites one already present in a turn. -/
inductive FinalValue where
  | inline (message : String)
  | captured (capture : CapturedFinal)
  deriving Repr, ToJson, FromJson

structure FinalWitness where
  session : String
  turn : String
  value : FinalValue
  deriving Repr, ToJson, FromJson

def FinalWitness.validFor (witness : FinalWitness) (pending : PendingTurn) : Bool :=
  witness.session == pending.sessionId && witness.turn == pending.turnId &&
    match witness.value with
    | .inline _ => true
    | .captured capture => capture.session == witness.session && capture.turn == witness.turn

def FinalWitness.reconcile (witness : FinalWitness) (pending : PendingTurn) :
    Except String PendingTurn :=
  if witness.validFor pending then
    let selected := if pending.hasFinal then pending else
      match witness.value with
      | .inline message => {pending with finalMessage := some message, finalCapture := none}
      | .captured capture => {pending with finalMessage := none, finalCapture := some capture}
    .ok {selected with closed := true, inFlight := []}
  else .error "final witness belongs to another session or turn"

theorem final_witness_closed (witness : FinalWitness) (before after : PendingTurn)
    (accepted : witness.reconcile before = .ok after) :
    after.closed = true ∧ after.hasFinal = true ∧ after.inFlight = [] := by
  unfold FinalWitness.reconcile at accepted
  split at accepted
  · split at accepted
    · cases accepted
      simp_all [PendingTurn.hasFinal]
    · cases value : witness.value <;> simp only [value] at accepted <;>
        cases accepted <;> simp [PendingTurn.hasFinal]
  · contradiction

theorem final_witness_preserves_answer (witness : FinalWitness) (before after : PendingTurn)
    (already : before.hasFinal = true) (accepted : witness.reconcile before = .ok after) :
    after.finalMessage = before.finalMessage ∧ after.finalCapture = before.finalCapture := by
  unfold FinalWitness.reconcile at accepted
  simp only [already, ↓reduceIte] at accepted
  split at accepted
  · cases accepted; exact ⟨rfl, rfl⟩
  · contradiction

theorem final_witness_preserves_context (witness : FinalWitness) (before after : PendingTurn)
    (accepted : witness.reconcile before = .ok after) :
    after.sessionId = before.sessionId ∧ after.turnId = before.turnId ∧
    after.cwd = before.cwd ∧ after.prompt = before.prompt ∧ after.tools = before.tools ∧
    after.toolReceipts = before.toolReceipts ∧ after.write = before.write := by
  unfold FinalWitness.reconcile at accepted
  split at accepted
  · split at accepted
    · cases accepted; exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
    · cases value : witness.value <;> simp only [value] at accepted <;>
        cases accepted <;> exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  · contradiction

theorem final_witness_owned (witness : FinalWitness) (before after : PendingTurn)
    (accepted : witness.reconcile before = .ok after) :
    witness.session = before.sessionId ∧ witness.turn = before.turnId := by
  unfold FinalWitness.reconcile at accepted
  split at accepted
  · rename_i valid
    simp only [FinalWitness.validFor, Bool.and_eq_true, beq_iff_eq] at valid
    exact valid.1
  · contradiction

theorem final_witness_idempotent (witness : FinalWitness) (before after : PendingTurn)
    (accepted : witness.reconcile before = .ok after) :
    witness.reconcile after = .ok after := by
  have completed := (final_witness_closed witness before after accepted).2.1
  have closed := (final_witness_closed witness before after accepted).1
  have empty := (final_witness_closed witness before after accepted).2.2
  have context := final_witness_preserves_context witness before after accepted
  have valid : witness.validFor before = true := by
    unfold FinalWitness.reconcile at accepted
    split at accepted
    · assumption
    · contradiction
  have stillValid : witness.validFor after = true := by
    simpa only [FinalWitness.validFor, context.1, context.2.1] using valid
  simp only [FinalWitness.reconcile, stillValid, completed, ↓reduceIte]
  congr 1
  cases after
  simp_all

def PendingTurn.finalWitness (pending : PendingTurn) : Except String (Option FinalWitness) :=
  match pending.finalMessage, pending.finalCapture with
  | some _, some _ => .error "ambiguous final response representation"
  | some message, none => .ok (some ⟨pending.sessionId, pending.turnId, .inline message⟩)
  | none, some capture => .ok (some ⟨pending.sessionId, pending.turnId, .captured capture⟩)
  | none, none => .ok none

structure Promotion where
  outcomeRelations : List Value

structure SessionFiles where
  directory : System.FilePath
  state : System.FilePath
  pending : System.FilePath
  lock : System.FilePath

def safeSession (session : String) : Except String String :=
  if session != "" && session.toList.all fun character =>
      character.isAlphanum || character == '-' || character == '_' then
    pure session
  else throw "Codex session ID contains a path-unsafe character"

/--
Shared control-plane state must be visible to both Codex hooks and `!egg`.
`PLUGIN_DATA` is hook-only on some hosts, so using it would split one session
across two directories. This root stores session state, daemon coordination,
and disposable matcher data; project-selected `.egg` authorities remain the
per-turn paths snapshotted in `PendingTurn`.
-/
def dataRoot : IO System.FilePath := do
  Paths.dataRoot

def sessionFiles (session : String) : IO SessionFiles := do
  let safe ← match safeSession session with
    | .ok safe => pure safe
    | .error message => throw (IO.userError message)
  let directory := (← dataRoot) / "sessions" / safe
  pure {
    directory
    state := directory / "state.json"
    pending := directory / "pending.json"
    lock := directory / "state"
  }

def stateJsonDefaults : List (String × Json) :=
  [("epoch", toJson (0 : Nat)), ("offers", toJson ([] : List DeliveryOffer)),
    ("validity", toJson ([] : List DeliveryValidity.Notice))]

def pendingJsonDefaults : List (String × Json) :=
  [("closed", toJson false), ("toolReceipts", toJson ([] : List ToolReceipt)),
    ("finalCapture", Json.null)]

/-- Add only fields introduced by this runtime. Existing malformed fields must
    still fail validation rather than being silently replaced. -/
def readJson? [FromJson α] (path : System.FilePath)
    (defaults : List (String × Json) := []) : IO (Option α) := do
  if !(← path.pathExists) then pure none
  else
    let text ← IO.FS.readFile path
    let parsed ← match Json.parse text with
      | .ok json => pure json
      | .error message => throw (IO.userError s!"{path}: {message}")
    let parsed := match parsed with
      | .obj _ => defaults.foldl (fun json (key, value) =>
          if (json.getObjVal? key).isOk then json else json.setObjVal! key value) parsed
      | _ => parsed
    match fromJson? parsed with
    | .ok value => pure (some value)
    | .error message => throw (IO.userError s!"{path}: {message}")

def writeJson [ToJson α] (path : System.FilePath) (value : α) : IO Unit := do
  FileSystem.atomicBytes path (toJson value |>.compress |>.toUTF8)

def removeIfExists (path : System.FilePath) : IO Unit := do
  if ← path.pathExists then IO.FS.removeFile path

def withSession (session : String) (action : SessionFiles → IO α) : IO α := do
  let files ← sessionFiles session
  FileSystem.privateDirectory files.directory
  FileSystem.withLock files.lock (action files)

/-- Corrupt control state is retained for diagnosis, never repeatedly parsed. -/
def quarantine (path : System.FilePath) : IO Unit := do
  if ← path.pathExists then
    let suffix := toString (← IO.monoNanosNow)
    IO.FS.rename path (.mk (path.toString ++ ".corrupt-" ++ suffix))

def readState? (files : SessionFiles) : IO (Option ThreadState) := do
  try readJson? files.state stateJsonDefaults
  catch error =>
    quarantine files.state
    let disabled : ThreadState := {
      profile := "work", enabled := false,
      lastReason := s!"memory disabled after invalid session state: {error}" }
    writeJson files.state disabled
    pure (some disabled)

def finalWitnessPath (files : SessionFiles) (turn : String) : System.FilePath :=
  files.directory / "final-witnesses" /
    (Blake3.hex (Blake3.digest "eggshell.final-witness.v1".toUTF8 [turn.toUTF8]) ++ ".json")

/-- Direct per-turn lookup, without enumerating prior turns. A corrupt or
foreign witness is an error; it cannot quarantine or erase valid pending data. -/
def reconcileFinal (files : SessionFiles) (pending : PendingTurn) : IO PendingTurn := do
  unless files.directory.fileName == some pending.sessionId do
    throw (IO.userError "final reconciliation belongs to another session")
  let some witness ← (readJson? (finalWitnessPath files pending.turnId) [] : IO (Option FinalWitness)) |
    return pending
  IO.ofExcept (witness.reconcile pending)

/-- The caller has already durably queued this answer. Creation is atomic and
non-waiting; later answers keep the first completion witness and their own queue
entries. A witness is never removed when a save queue entry is acknowledged. -/
def recordFinalWitness (files : SessionFiles) (pending : PendingTurn) : IO Unit := do
  unless files.directory.fileName == some pending.sessionId do
    throw (IO.userError "final publication belongs to another session")
  let some witness ← IO.ofExcept pending.finalWitness | return
  let _ ← IO.ofExcept (witness.reconcile pending)
  let path := finalWitnessPath files pending.turnId
  if (← (readJson? path [] : IO (Option FinalWitness))).isNone then
    try FileSystem.immutableBytes path (toJson witness).compress.toUTF8
    catch error =>
      -- Another publisher may have won with a different valid answer. Its
      -- existence is sufficient for completion; this answer remains queued.
      let some existing ← (readJson? path [] : IO (Option FinalWitness)) | throw error
      let _ ← IO.ofExcept (existing.reconcile pending)
      pure ()
  let _ ← reconcileFinal files pending
  pure ()

def readPendingBase? (files : SessionFiles) : IO (Option PendingTurn) := do
  let pending ← try readJson? files.pending pendingJsonDefaults
    catch error =>
      quarantine files.pending
      IO.eprintln s!"Eggshell preserved an unreadable staged turn: {error}"
      pure none
  pending.mapM (reconcileFinal files)

def toolDirectory (files : SessionFiles) (turn : String) : System.FilePath :=
  files.directory / "tools" / (Blake3.hex (Blake3.digest "eggshell.turn".toUTF8 [turn.toUTF8]))

def toolReceiptId (bytes : ByteArray) : String :=
  Blake3.hex (Blake3.digest "eggshell.native-receipt.v1".toUTF8 [bytes])

def toolReceiptPath (files : SessionFiles) (receipt : ToolReceipt) : IO System.FilePath := do
  unless receipt.id.length == 64 && receipt.id.toList.all (fun c =>
      c.isDigit || ('a' ≤ c && c ≤ 'f')) do
    throw (IO.userError "invalid native receipt reference")
  pure (files.directory / "observed" / (receipt.id ++ ".json"))

def ingressObjects : IO Storage.Objects := do
  pure ⟨(← dataRoot) / "incoming" / "objects", 65536⟩

/-- Resolve captured inputs from the supplied session store, not the caller's
current environment. A recovery reader may inspect another isolated store. -/
def SessionFiles.ingressObjects (files : SessionFiles) : IO Storage.Objects := do
  let some sessions := files.directory.parent | throw (IO.userError "session has no storage parent")
  unless sessions.fileName == some "sessions" do throw (IO.userError "invalid session storage layout")
  let some root := sessions.parent | throw (IO.userError "session has no data root")
  pure ⟨root / "incoming" / "objects", 65536⟩

def ingressInbox : IO System.FilePath := do
  pure ((← dataRoot) / "incoming" / "checkpoints")

def hookFieldKeys : List String :=
  ["hook_event_name", "session_id", "turn_id", "tool_name", "tool_use_id", "tool_input",
    "tool_response", "cwd", "prompt", "source", "last_assistant_message", "_eggshell_config"]

def receiptFieldKeys : List String :=
  ["session_id", "tool_name", "tool_use_id", "tool_input", "tool_response"]

def finalFieldKeys : List String :=
  ["hook_event_name", "session_id", "turn_id", "last_assistant_message"]

/-- Large terminal results are fully syntax-validated but only their control
fields are decoded. The immutable field index accompanies the native receipt. -/
def decodeHookInput (objects : Storage.Objects) (input : Storage.Ingress.Input) :
    IO (Json × Option Storage.JsonFields.Index) := do
  match input with
  | .buffered bytes => pure (← Storage.Ingress.parseBytes bytes, none)
  | .stored capture =>
    let owned ← IO.ofExcept (({root := capture.root, job := capture.job} : Storage.Ingress.Reference).objects objects)
    let index ← Storage.JsonFields.scan owned.store capture.root hookFieldKeys
    let event ← index.read owned.store "hook_event_name"
    let selected := if event == some (.str "PostToolUse") then
      hookFieldKeys.filter (fun key => key != "tool_input" && key != "tool_response")
      else if event == some (.str "Stop") then
        hookFieldKeys.filter (· != "last_assistant_message")
      else hookFieldKeys
    pure (← index.project owned.store selected, some index)

def CapturedFinal.open (capture : CapturedFinal) (files : SessionFiles)
    (turn : String) : IO (Storage.Objects × Storage.JsonFields.Index × Storage.JsonFields.Span) := do
  unless files.directory.fileName == some capture.session && capture.turn == turn do
    throw (IO.userError "captured final response belongs to another turn")
  let objects ← IO.ofExcept (capture.source.objects (← files.ingressObjects))
  let index : Storage.JsonFields.Index := ⟨capture.source.root, capture.fields⟩
  unless index.valid && capture.fields.map Prod.fst == finalFieldKeys do
    throw (IO.userError "invalid captured final field index")
  let event ← index.read objects.store "hook_event_name" (some 65536)
  let session ← index.read objects.store "session_id" (some 65536)
  let originalTurn ← index.read objects.store "turn_id" (some 65536)
  unless event == some (.str "Stop") && session == some (.str capture.session) &&
      (originalTurn.bind (fun value => value.getStr?.toOption)).all (· == turn) do
    throw (IO.userError "captured final input identity differs")
  let some (_, some span) := capture.fields.find? (·.1 == "last_assistant_message") |
    throw (IO.userError "captured final response is missing")
  let reader ← Storage.JsonFields.Reader.createRange objects.store capture.source.root span
  unless (← reader.peek) == some 34 do throw (IO.userError "captured final response is not a string")
  pure (objects, index, span)

/-- Only the legacy Value compiler hydrates a final answer. Native save uses
the field capability directly, outside the session-state lock. -/
def hydrateFinal (files : SessionFiles) (pending : PendingTurn) : IO PendingTurn := do
  let some capture := pending.finalCapture | return pending
  unless pending.finalMessage.isNone do throw (IO.userError "ambiguous final response representation")
  let (objects, index, _) ← capture.open files pending.turnId
  let some value ← index.read objects.store "last_assistant_message" |
    throw (IO.userError "captured final response is missing")
  let message ← IO.ofExcept value.getStr?
  pure {pending with finalMessage := some message, finalCapture := none}

def hookReceiptJson (reference : Storage.Ingress.Reference)
    (index : Option Storage.JsonFields.Index := none) : Json :=
  let header := Json.mkObj [("format", .str "eggshell.hook-receipt.v1"), ("source", toJson reference)]
  match index with
  | none => header
  | some index => header.setObjVal! "fields" (toJson (index.select receiptFieldKeys).fields)

/-- The large original hook is already durable. Publish only its small
immutable reference, without serializing tool_input/tool_response again. -/
def storeHookReceipt (files : SessionFiles) (useId : String)
    (reference : Storage.Ingress.Reference) (index : Option Storage.JsonFields.Index := none) : IO ToolReceipt := do
  let _ ← IO.ofExcept (reference.objects (← files.ingressObjects))
  if let some index := index then
    unless index.source == reference.root && index.valid && index.fields.map Prod.fst == hookFieldKeys do
      throw (IO.userError "hook field index does not belong to the complete input")
  let bytes := (hookReceiptJson reference index).compress.toUTF8
  let receipt : ToolReceipt := {id := toolReceiptId bytes, useId, bytes := bytes.size}
  FileSystem.immutableBytes (← toolReceiptPath files receipt) bytes
  pure receipt

def storeToolReceipt (files : SessionFiles) (tool : ToolEvent) : IO ToolReceipt := do
  let bytes := (toJson tool).compress.toUTF8
  let receipt : ToolReceipt := { id := toolReceiptId bytes, useId := tool.useId, bytes := bytes.size }
  FileSystem.immutableBytes (← toolReceiptPath files receipt) bytes
  pure receipt

/-- Opening an indexed capture validates ownership without restoring its body.
Reference-based consumers and the legacy ToolEvent reader share this boundary. -/
inductive ReceiptContent where
  | inline (tool : ToolEvent)
  | captured (name useId : String) (objects : Storage.Objects) (index : Storage.JsonFields.Index)

def openToolReceipt (files : SessionFiles) (receipt : ToolReceipt)
    (maxBytes : Option Nat := none) : IO ReceiptContent := do
  for limit in maxBytes do
    unless receipt.bytes ≤ limit do
      throw (IO.userError "indexed search unresolved: inline receipt needs streaming interpretation")
  let bytes ← FileSystem.boundedBytes (← toolReceiptPath files receipt) receipt.bytes
  unless bytes.size == receipt.bytes && toolReceiptId bytes == receipt.id do
    throw (IO.userError "native receipt content changed")
  let some text := String.fromUTF8? bytes | throw (IO.userError "native receipt is not UTF-8")
  let json ← IO.ofExcept (Json.parse text)
  if (json.getObjValAs? String "format").toOption == some "eggshell.hook-receipt.v1" then do
      let reference ← IO.ofExcept (json.getObjValAs? Storage.Ingress.Reference "source")
      let objects ← IO.ofExcept (reference.objects (← files.ingressObjects))
      let index ← match (json.getObjVal? "fields").toOption with
        | none => Storage.JsonFields.scan objects.store reference.root receiptFieldKeys
        | some value => do
          let fields ← IO.ofExcept (fromJson? value : Except String Storage.JsonFields.Fields)
          let index : Storage.JsonFields.Index := ⟨reference.root, fields⟩
          unless index.valid && fields.map Prod.fst == receiptFieldKeys do
            throw (IO.userError "invalid native receipt field index")
          pure index
      let session ← IO.ofExcept (((← index.read objects.store "session_id" maxBytes).getD .null).getStr?)
      unless files.directory.fileName == some session do
        throw (IO.userError "captured hook belongs to another session")
      let name ← IO.ofExcept (((← index.read objects.store "tool_name" maxBytes).getD .null).getStr?)
      let useId ← IO.ofExcept (((← index.read objects.store "tool_use_id" maxBytes).getD .null).getStr?)
      unless useId == receipt.useId do throw (IO.userError "native receipt belongs to another operation")
      pure (.captured name useId objects index)
  else do
    let tool ← IO.ofExcept (fromJson? json : Except String ToolEvent)
    unless receipt.accepts tool do throw (IO.userError "native receipt belongs to another operation")
    pure (.inline tool)

def loadToolReceipt (files : SessionFiles) (receipt : ToolReceipt) : IO ToolEvent := do
  let tool ← match ← openToolReceipt files receipt with
    | .inline tool => pure tool
    | .captured name useId objects index => do
      let input := ((← index.read objects.store "tool_input").getD .null).compress
      let response := ((← index.read objects.store "tool_response").getD .null).compress
      pure {name, useId, input, response}
  unless receipt.accepts tool do throw (IO.userError "native receipt belongs to another operation")
  pure tool

/-- The journal points to an immutable version. Reusing a native use ID cannot
change the body of a previously queued checkpoint or in-flight RPC. -/
def registerToolReceipt (files : SessionFiles) (turn : String) (receipt : ToolReceipt) : IO Unit :=
  writeJson (toolDirectory files turn /
    (Blake3.hex (Blake3.digest "eggshell.tool".toUTF8 [receipt.useId.toUTF8]) ++ ".json")) receipt

def recordTool (files : SessionFiles) (turn : String) (tool : ToolEvent) : IO Unit := do
  registerToolReceipt files turn (← storeToolReceipt files tool)

/-- Legacy inline receipts remain readable during upgrade. -/
def readJournalTool? (files : SessionFiles) (path : System.FilePath) : IO (Option ToolEvent) := do
  let some json ← (readJson? path : IO (Option Json)) | return none
  if (json.getObjVal? "id").isOk then
    return some (← loadToolReceipt files (← IO.ofExcept (fromJson? json)))
  return some (← IO.ofExcept (fromJson? json))

def hydratePending (files : SessionFiles) (pending : PendingTurn) : IO PendingTurn := do
  let pending ← hydrateFinal files pending
  let tools ← pending.toolReceipts.mapM (loadToolReceipt files)
  pure { pending with tools := pending.tools ++ tools, toolReceipts := [] }

/-- Tool bodies are separate immutable receipts, not a growing JSON rewrite per hook. -/
def loadToolReceipts (files : SessionFiles) (pending : PendingTurn) : IO PendingTurn := do
  let pending ← hydratePending files pending
  let directory := toolDirectory files pending.turnId
  let mut tools := pending.tools
  if ← directory.pathExists then
    let entries := (← directory.readDir).toList.mergeSort (fun a b => a.fileName ≤ b.fileName)
    for entry in entries do
      if entry.fileName.endsWith ".json" then
        try
          if let some tool ← readJournalTool? files entry.path then
            tools := tools.filter (·.useId != tool.useId) ++ [tool]
        catch error =>
          IO.eprintln s!"Eggshell retained an unreadable tool receipt: {error}"
  pure { pending with tools }

def readPending? (files : SessionFiles) : IO (Option PendingTurn) := do
  (← readPendingBase? files).mapM (loadToolReceipts files)

/-- Immutable queue entries are removed only after the native authority commit succeeds. -/
def queueCheckpoint (files : SessionFiles) (pending : PendingTurn) : IO Unit := do
  let receipts ← pending.tools.mapM (storeToolReceipt files)
  let pending := { pending with tools := [], toolReceipts := pending.toolReceipts ++ receipts }
  let key := Blake3.hex (Blake3.digest "eggshell.checkpoint".toUTF8
    [(toJson pending).compress.toUTF8])
  writeJson (files.directory / "checkpoints" / (key ++ ".json")) pending

def pendingSelection (pending : PendingTurn) : Config.Selection := {
  label := pending.profile
  semanticMatcher := pending.semanticMatcher
  read := pending.read.map fun raw => { name := raw, path := System.FilePath.mk raw }
  write := pending.write.map fun raw => { name := raw, path := System.FilePath.mk raw }
  handoffChars := pending.handoffChars
  localUnion := pending.localUnion
}

def valueEncoding (value : Value) : String :=
  ValueJson.encode value

def valueKey (value : Value) : String :=
  "v" ++ toString (ValueHash.value value)

/-
Native JSON is identity-bearing data, not display framing. Lean's JSON object is
an ordered map, so parse-and-compress preserves keys, types, containers, array
order, and null while making object-key order irrelevant.
-/
def canonicalJson (encoded : String) : String :=
  match Json.parse encoded with
  | .ok json => json.compress
  | .error _ => encoded

/--
The whole native invocation remains the reservation identity. Object-key order
is normalized, while every semantic distinction in the native input is retained.
-/
def canonicalToolWork (tool : ToolEvent) : String :=
  tool.name ++ "\n" ++ canonicalJson tool.input

/--
Remember an admitted native occurrence for later PostToolUse correlation.
Reservations never control execution because Codex does not emit a terminal
hook for every failed or externally blocked tool.
-/
def reserveTool (pending : PendingTurn) (tool : ToolEvent) : PendingTurn :=
  { pending with
    inFlight := pending.inFlight.filter (·.useId != tool.useId) ++ [tool] }

/-- Close exactly one native occurrence and retain one completed tool record. -/
def finishTool (pending : PendingTurn) (tool : ToolEvent) : PendingTurn :=
  { pending with
    inFlight := pending.inFlight.filter (fun current => current.useId != tool.useId)
    tools := pending.tools.filter (fun current => current.useId != tool.useId) ++ [tool] }

/-- A denied or failed PreToolUse releases only its own transient reservation. -/
def cancelTool (pending : PendingTurn) (useId : String) : PendingTurn :=
  { pending with inFlight := pending.inFlight.filter (·.useId != useId) }

/-- A session owns one pending turn; an omitted hook turn ID denotes that turn. -/
def matchesHookTurn (pending : PendingTurn) : Option String → Bool
  | none => true
  | some turn => turn == pending.turnId

@[simp] theorem matchesHookTurn_omitted (pending : PendingTurn) :
    matchesHookTurn pending none = true := rfl

theorem cancelTool_removes_useId (pending : PendingTurn) (useId : String) :
    (cancelTool pending useId).inFlight.all (·.useId != useId) := by
  simp [cancelTool]

def relation? (operator : Operator) (arguments : List Ref) : Except String Value :=
  match Relation.apply? operator arguments with
  | some relation => pure relation
  | none => throw s!"invalid {Operator.name operator} relation"

/-- One native invocation owns exactly one observed Work→Outcome edge. -/
def observedWorkOutcome (work observed occurrence : Value) : Value × Value :=
  let edge := OutcomeEdge.make work observed [occurrence]
    (by simp) (by simp [maxOutcomeObservations])
  (work, edge.relation)

@[simp]
theorem observedWorkOutcome_work (work observed occurrence : Value) :
    (observedWorkOutcome work observed occurrence).1 = work := rfl

/--
One native occurrence cites its Work and Outcome once. Session, turn, the
native tool-use ID, and the operation's base directory are Exact identity.
Repeating the raw input
and response here would retain the same payload twice without adding authority.
-/
def nativeFreshness (tool : ToolEvent) (cwd : String) : Option Value :=
  (Freshness.observed cwd tool.name tool.input tool.response).map
    (fun certificate => .text (toJson certificate).compress)

def nativeOccurrenceArguments (session turn : Value) (tool : ToolEvent)
    (cwd : String) : List Ref :=
  [
    .semantic (.text (canonicalJson tool.response)),
    .semantic (.text (canonicalToolWork tool)),
    .exact session,
    .exact turn,
    .exact (.text tool.useId),
    .exact (.text cwd)] ++ (nativeFreshness tool cwd).toList.map Ref.exact

def nativeOccurrence (session turn : Value) (tool : ToolEvent)
    (cwd : String) : Value :=
  .applyList .occurrence (nativeOccurrenceArguments session turn tool cwd)

theorem nativeOccurrence_valid (session turn : Value) (tool : ToolEvent) (cwd : String) :
    Relation.validArguments .occurrence
      (nativeOccurrenceArguments session turn tool cwd) := by
  have semantic : (Authority.semantic == Authority.semantic) = true := by decide
  have exact : (Authority.exact == Authority.semantic) = false := by decide
  cases evidence : nativeFreshness tool cwd <;>
    simp [nativeOccurrenceArguments, evidence, Relation.validArguments,
    Relation.splitOccurrence, Relation.semanticValues, Relation.exactValues,
    Ref.semantic, Ref.exact, List.takeWhile, semantic, exact]

theorem nativeOccurrence_exactFootprint (session turn : Value) (tool : ToolEvent) (cwd : String) :
    (nativeOccurrence session turn tool cwd).exactFootprint =
      session :: session.exactFootprint ++
      turn :: turn.exactFootprint ++ [.text tool.useId, .text cwd] ++
      (nativeFreshness tool cwd).toList.flatMap (fun value => value :: value.exactFootprint) := by
  cases evidence : nativeFreshness tool cwd <;>
    simp [nativeOccurrence, nativeOccurrenceArguments, evidence, Value.applyList,
    Refs.ofList, Value.exactFootprint, Value.refsExactFootprint,
    Ref.semantic, Ref.exact, Value.text]

/-
Native tool facts have one compiler regardless of whether they are still
staged or are being promoted.  The active turn can therefore join the same
run-local WorkGraph as committed `.egg` authorities without inventing a
second trace format or granting the stage persistent authority.
-/
def compileOperationOutcomes (session turn : Value) (tool : ToolEvent) (cwd : String) :
    Value × Value :=
  let work := Value.text (canonicalToolWork tool)
  let observed := Value.text (canonicalJson tool.response)
  observedWorkOutcome work observed (nativeOccurrence session turn tool cwd)

def operationWork (tool : ToolEvent) : Value := .text (canonicalToolWork tool)

theorem operationWork_exact (session turn : Value) (tool : ToolEvent) (cwd : String) :
    (compileOperationOutcomes session turn tool cwd).1 = operationWork tool := rfl

/-- The parent plan depends on invocations, never on their response bodies. -/
def ToolEvent.invocation (tool : ToolEvent) : ToolEvent := { tool with response := "" }

/-- A retained invocation has no response field. Saving progress cannot
accidentally retain or serialize a previously loaded tool-output body. -/
structure ToolInvocation where
  name : String
  useId : String
  input : String
  deriving ToJson, FromJson

def ToolInvocation.ofTool (tool : ToolEvent) : ToolInvocation :=
  ⟨tool.name, tool.useId, tool.input⟩

def ToolInvocation.toTool (invocation : ToolInvocation) : ToolEvent :=
  ⟨invocation.name, invocation.useId, invocation.input, ""⟩

theorem invocation_roundtrip (tool : ToolEvent) :
    (ToolInvocation.ofTool tool).toTool = tool.invocation := rfl

theorem invocation_preserves_work (tool : ToolEvent) :
    operationWork tool.invocation = operationWork tool := rfl

def operationChildren (pending : PendingTurn) : List Value :=
  (pending.tools.map operationWork).eraseDups ++
    [HandoffRemainder.value pending.prompt]

theorem invocations_preserve_children (pending : PendingTurn) :
    operationChildren { pending with tools := pending.tools.map ToolEvent.invocation } =
      operationChildren pending := by
  simp [operationChildren, List.map_map, Function.comp_def, invocation_preserves_work]

theorem operation_checkpoint_keeps_open_remainder (pending : PendingTurn) :
    HandoffRemainder.value pending.prompt ∈ operationChildren pending := by
  simp [operationChildren]

def compileOperationGraph (pending : PendingTurn) : Except String (List Value × Value) := do
  let facts := pending.tools.map fun tool =>
    compileOperationOutcomes (.text pending.sessionId) (.text pending.turnId) tool pending.cwd
  let all ← relation? .all
    (.semantic (.text pending.prompt) :: (operationChildren pending).map Ref.semantic)
  pure (facts.map (·.2), all)

/--
An unresolved native occurrence and a missing final message cannot affect the
observed operation graph.  Recovery may therefore retain exactly the terminal
tool outcomes while leaving the parent Work open.
-/
theorem compileOperationGraph_ignores_unobserved (pending : PendingTurn)
    (inFlight : List ToolEvent) (finalMessage : Option String) :
    compileOperationGraph {
      pending with inFlight := inFlight, finalMessage := finalMessage
    } = compileOperationGraph pending := by
  rfl

/-- The active turn joins the same positive graph shape later promoted to `.egg`. -/
def stagedGraphValues (pending : PendingTurn) : Except String (List Value) := do
  let (outcomes, all) ← compileOperationGraph pending
  pure (outcomes ++ [all])

/-- Outcome roots in a live checkpoint come only from observed native operations. -/
def observedRoots (pending : PendingTurn) : List Value :=
  pending.tools.map fun tool =>
    (compileOperationOutcomes (.text pending.sessionId) (.text pending.turnId) tool pending.cwd).2

/-- The checkpoint's open parent depends only on the invocation metadata. -/
def checkpointParent (pending : PendingTurn) : Except String Value :=
  relation? .all (.semantic (.text pending.prompt) :: (operationChildren pending).map Ref.semantic)

theorem checkpointParent_without_responses (pending : PendingTurn) :
    checkpointParent { pending with tools := pending.tools.map ToolEvent.invocation } =
      checkpointParent pending := by
  simp only [checkpointParent, invocations_preserve_children]

theorem stagedGraphValues_decomposes (pending : PendingTurn) :
    stagedGraphValues pending = (do
      let parent ← checkpointParent pending
      pure (observedRoots pending ++ [parent])) := by
  simp only [stagedGraphValues, compileOperationGraph, checkpointParent, observedRoots,
    List.map_map]
  cases relation? Operator.all
    (.semantic (.text pending.prompt) :: (operationChildren pending).map Ref.semantic) <;> rfl

def compileClosure (pending : PendingTurn) (target : String) (all : Value) :
    Except String (List Value × Promotion) := do
  let session := Value.text pending.sessionId
  let turn := Value.text pending.turnId
  let cwd := Value.text pending.cwd
  let task := Value.text pending.prompt
  let targetValue := Value.text target
  let (values, promotedOutcomes) ← match pending.finalMessage with
    | some finalMessage =>
        let result := Value.text finalMessage
        let turnOccurrence ← relation? .occurrence [
          .semantic task, .semantic result, .exact session, .exact turn, .exact cwd]
        let parentOutcome ← relation? .outcome [
          .semantic task, .semantic result, .exact turnOccurrence]
        let receipt ← relation? .receipt [
          .exact session, .exact turn, .exact task, .exact result,
          .exact parentOutcome, .exact all, .exact targetValue]
        pure
          ([all, parentOutcome, receipt], [parentOutcome])
    | none =>
        if pending.tools.isEmpty then
          throw "cannot promote an interrupted turn without observed outcomes"
        let receipt ← relation? .receipt [
          .exact session, .exact turn, .exact task, .exact cwd,
          .exact all, .exact targetValue, .exact (.text "interrupted before final response")]
        pure ([all, receipt], [])
  /-
  Only authoritative relation roots are stored. Their structural Values contain
  every Atom and occurrence, so duplicating that closure as top-level records
  changes no semantics and only inflates `.egg`.
  -/
  pure (values, { outcomeRelations := promotedOutcomes })

def compileRoots (pending : PendingTurn) (target : String) :
    Except String (List Value × Promotion) := do
  let (outcomes, all) ← compileOperationGraph pending
  let (closure, promotion) ← compileClosure pending target all
  pure ((outcomes ++ closure).eraseDups,
    { outcomeRelations := outcomes ++ promotion.outcomeRelations })

/-- Clearing already-persisted response bodies cannot alter the closing roots
or their parent outcome. This is used by the streaming save path. -/
theorem invocations_preserve_closure (pending : PendingTurn) (target : String) (all : Value) :
    compileClosure { pending with tools := pending.tools.map ToolEvent.invocation } target all =
      compileClosure pending target all := by
  simp [compileClosure]

/-- Publishing each observed fact followed by the closure has exactly the
same root order and duplicate elimination as the batch compiler. -/
theorem compileRoots_decomposes (pending : PendingTurn) (target : String)
    (outcomes : List Value) (all : Value) (closure : List Value) (promotion : Promotion)
    (operations : compileOperationGraph pending = .ok (outcomes, all))
    (closed : compileClosure pending target all = .ok (closure, promotion)) :
    compileRoots pending target = .ok ((outcomes ++ closure).eraseDups,
      { outcomeRelations := outcomes ++ promotion.outcomeRelations }) := by
  unfold compileRoots
  rw [operations]
  change (do
    let (tail, promoted) ← compileClosure pending target all
    pure ((outcomes ++ tail).eraseDups,
      ({ outcomeRelations := outcomes ++ promoted.outcomeRelations } : Promotion)) :
      Except String (List Value × Promotion)) = _
  rw [closed]
  rfl

theorem checkpoint_ignores_parent_status (pending : PendingTurn)
    (finalMessage : Option String) (inFlight : List ToolEvent) :
    observedRoots { pending with finalMessage, inFlight } = observedRoots pending := by
  rfl

theorem checkpoint_has_only_observed_roots (pending : PendingTurn) (root : Value)
    (present : root ∈ observedRoots pending) :
    ∃ tool ∈ pending.tools,
      (compileOperationOutcomes (.text pending.sessionId) (.text pending.turnId) tool pending.cwd).2 = root := by
  simpa [observedRoots] using present

end Eggshell.Plugin

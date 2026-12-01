module

public import Eggshell.Config
public import Eggshell.Evidence
public import Lean.Data.Json.FromToJson

@[expose] public section

namespace Eggshell.Plugin

open Lean

inductive Projection where
  | automatic
  | none
  | roots (values : List String)
  deriving Repr, DecidableEq, ToJson, FromJson

structure ThreadState where
  profile : String
  nextProfile : Option String := none
  nextProjection : Option Projection := none
  /-- Logical investigation retained when the next physical thread is fresh. -/
  nextInvestigationId : Option String := none
  /-- Monotone physical-episode generation used to prevent rollover starvation. -/
  nextEpisodeGeneration : Option Nat := none
  /-- Exact model-visible graph projection inherited by the next fresh episode. -/
  nextPriorContext : Option String := none
  /-- Exact roots already represented by inherited graph or visible progress. -/
  nextProjectedRoots : List String := []
  /-- Visible assistant progress inherited by the next fresh episode. -/
  nextProgressMessages : List String := []
  deliveredGraphs : List String := []
  /-- Lossless relation roots currently visible in native history. -/
  visibleRoots : List String := []
  /-- Native history may have discarded previously visible staged Outcomes. -/
  afterCompaction : Bool := false
  lastHandoff : String := ""
  lastReason : String := ""
  /-- Retry terminal App Server limit failures unless this thread opts out. -/
  retryAutomatically : Bool := true
  /-- Every ordinary user turn or explicit cancellation invalidates an older retry lease. -/
  retryGeneration : Nat := 0
  deriving Repr, ToJson, FromJson

structure ToolEvent where
  name : String
  useId : String
  input : String
  response : String
  /-- Exact external-state evidence observed for this completed native Work. -/
  evidence : Option Evidence.Receipt := none
  /-- Prefix of the turn's append-only evidence pool seen at admission. -/
  upstreamCount : Option Nat := none
  deriving Repr, ToJson, FromJson

structure PendingTurn where
  sessionId : String
  turnId : String
  /-- Stable logical investigation across physical Codex episodes. -/
  investigationId : String := ""
  /-- Current physical Codex episode. -/
  episodeId : String := ""
  /-- Zero for the original thread; incremented after each verified transport. -/
  episodeGeneration : Nat := 0
  cwd : String
  prompt : String
  profile : String
  semanticMatcher : Option (List String)
  read : List String
  write : Option String
  handoffChars : Nat
  localUnion : Bool := true
  episodeMode : String := "observe"
  rollingRpmLimit : Nat := 100
  rollingTpmLimit : Nat := 20000000
  softLimitPercent : Nat := 90
  maxEpisodeTokens : Nat := 16000000
  maxEpisodeModelSteps : Nat := 80
  continuationHandoffChars : Nat := 48000
  projection : Projection
  /-- The selected graph projection actually shown to this physical episode. -/
  priorContext : String := ""
  /-- Exact roots represented by an explicitly rendered graph projection. -/
  projectedRoots : List String := []
  /-- Exact relation encodings actually visible to this turn. -/
  upstreamRoots : List String := []
  /-- Native visible assistant prose; control-plane progress, never authority. -/
  progressMessages : List String := []
  /--
  Native occurrences awaiting a possible PostToolUse result. Codex may omit the
  terminal hook, so this state is correlation only and never execution authority.
  -/
  inFlight : List ToolEvent := []
  tools : List ToolEvent := []
  finalMessage : Option String := none
  deriving Repr, ToJson, FromJson

structure Promotion where
  outcomeRelations : List Value
  receipt : Value
  parentOutcome : Option Value
  decomposition : Value

structure SessionFiles where
  directory : System.FilePath
  state : System.FilePath
  pending : System.FilePath
  /-- Non-authoritative rolling App Server telemetry. -/
  usage : System.FilePath
  /-- Last promoted, non-semantic continuation checkpoint. -/
  continuation : System.FilePath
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
    usage := directory / "usage.json"
    continuation := directory / "continuation.json"
    lock := directory / "state"
  }

def readJson? [FromJson α] (path : System.FilePath) : IO (Option α) := do
  if !(← path.pathExists) then pure none
  else
    let text ← IO.FS.readFile path
    let parsed ← match Json.parse text with
      | .ok json => pure json
      | .error message => throw (IO.userError s!"{path}: {message}")
    match fromJson? parsed with
    | .ok value => pure (some value)
    | .error message => throw (IO.userError s!"{path}: {message}")

def writeJson [ToJson α] (path : System.FilePath) (value : α) : IO Unit := do
  if let some parent := path.parent then Persistence.privateDirectory parent
  let temporary := System.FilePath.mk (path.toString ++ ".tmp")
  IO.FS.writeFile temporary (toJson value |>.compress)
  Persistence.privateFile temporary
  IO.FS.rename temporary path
  Persistence.privateFile path

def removeIfExists (path : System.FilePath) : IO Unit := do
  if ← path.pathExists then IO.FS.removeFile path

def withSession (session : String) (action : SessionFiles → IO α) : IO α := do
  let files ← sessionFiles session
  Persistence.privateDirectory files.directory
  Persistence.withLock files.lock (action files)

def valueEncoding (value : Value) : String :=
  Persistence.valueToJson value |>.compress

def valueFromEncoding? (encoded : String) : Option Value := do
  let json ← (Json.parse encoded).toOption
  (Persistence.valueFromJson 4096 json).toOption

def valueKey (value : Value) : String :=
  "v" ++ toString (hash (Persistence.valueToJson value))

def allNodes (composite : Persistence.Composite) : List Value :=
  composite.values.flatMap Value.nodes |>.eraseDups

def resolveKey (composite : Persistence.Composite) (key : String) : Except String Value :=
  match (allNodes composite).filter (valueKey · == key) with
  | [value] => pure value
  | [] => throw s!"unknown Value {key}"
  | _ => throw s!"ambiguous display key {key}; inspect the full graph"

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
  let upstream := (pending.inFlight.find? (·.useId == tool.useId)).map
    (·.upstreamCount) |>.getD (some pending.upstreamRoots.length)
  { pending with
    inFlight := pending.inFlight.filter (·.useId != tool.useId) ++
      [{ tool with upstreamCount := upstream }] }

/-- Close exactly one native occurrence and retain one completed tool record. -/
def finishTool (pending : PendingTurn) (tool : ToolEvent) : PendingTurn :=
  let upstream := (pending.inFlight.find? (·.useId == tool.useId)).map
    (·.upstreamCount) |>.getD (some pending.upstreamRoots.length)
  { pending with
    inFlight := pending.inFlight.filter (fun current => current.useId != tool.useId)
    tools := if pending.tools.any (·.useId == tool.useId) then pending.tools
      else pending.tools ++ [{ tool with upstreamCount := upstream }] }

theorem finishTool_preserves_completed {pending : PendingTurn} {tool : ToolEvent}
    (known : pending.tools.any (·.useId == tool.useId) = true) :
    (finishTool pending tool).tools = pending.tools := by
  simp [finishTool, known]

theorem finishTool_retains_observed {pending : PendingTurn} {tool prior : ToolEvent}
    (observed : prior ∈ pending.tools) : prior ∈ (finishTool pending tool).tools := by
  simp only [finishTool]
  split <;> simp_all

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
  | none => throw s!"invalid {Persistence.operatorName operator} relation"

/-- One native invocation owns exactly one observed Work→Outcome edge. -/
def observedWorkOutcome (work observed occurrence : Value) : Value × Value :=
  let edge := OutcomeEdge.make work observed [occurrence]
    (by simp) (by simp [maxOutcomeObservations])
  (work, edge.relation)

@[simp]
theorem observedWorkOutcome_work (work observed occurrence : Value) :
    (observedWorkOutcome work observed occurrence).1 = work := rfl

/--
One native occurrence cites its Work and Outcome once. Session, turn, and the
native tool-use ID are the exact occurrence identity; repeating the raw input
and response here would retain the same payload twice without adding authority.
-/
def nativeOccurrenceArguments (session turn : Value) (tool : ToolEvent) : List Ref :=
  [
    .semantic (.text (canonicalJson tool.response)),
    .semantic (.text (canonicalToolWork tool)),
    .exact session,
    .exact turn,
    .exact (.text tool.useId)]

def nativeOccurrence (session turn : Value) (tool : ToolEvent) : Value :=
  .applyList .occurrence (nativeOccurrenceArguments session turn tool)

theorem nativeOccurrence_valid (session turn : Value) (tool : ToolEvent) :
    Relation.validArguments .occurrence
      (nativeOccurrenceArguments session turn tool) := by
  have semantic : (Authority.semantic == Authority.semantic) = true := by decide
  have exact : (Authority.exact == Authority.semantic) = false := by decide
  simp [nativeOccurrenceArguments, Relation.validArguments,
    Relation.splitOccurrence, Relation.semanticValues, Relation.exactValues,
    Ref.semantic, Ref.exact, List.takeWhile, semantic, exact]

theorem nativeOccurrence_exactFootprint (session turn : Value) (tool : ToolEvent) :
    (nativeOccurrence session turn tool).exactFootprint =
      session :: session.exactFootprint ++
      turn :: turn.exactFootprint ++ [.text tool.useId] := by
  simp [nativeOccurrence, nativeOccurrenceArguments, Value.applyList,
    Refs.ofList, Value.exactFootprint, Value.refsExactFootprint,
    Ref.semantic, Ref.exact, Value.text]

def operationEvidenceTag : Value := .text "eggshell.native-evidence"

/--
The evidence receipt is an Exact observation attached to one native Outcome.
Its first seven fields are fixed; later fields are the exact imported Outcome
roots snapshotted for this invocation. Later deliveries cannot rewrite its
causal inputs. The receipt does not create semantic Work.
-/
def operationEvidence? (session turn work observed : Value)
    (upstreamPool : List (Option Value)) (tool : ToolEvent) : Option Value := do
  let evidence ← tool.evidence
  let count ← tool.upstreamCount
  if count > upstreamPool.length then none else do
  let upstream ← (upstreamPool.take count).mapM id
  Relation.apply? .receipt <|
    [operationEvidenceTag, .text (toJson evidence).compress,
      session, turn, .text tool.useId, work, observed].map Ref.exact ++
      upstream.eraseDups.map Ref.exact

theorem operationEvidence_is_receipt {session turn work observed pool tool value}
    (created : operationEvidence? session turn work observed pool tool = some value) :
    ∃ arguments, value = .applyList .receipt arguments ∧
      Relation.validArguments .receipt arguments := by
  cases evidence : tool.evidence with
  | none => simp [operationEvidence?, evidence] at created
  | some receipt =>
      cases roots : tool.upstreamCount with
      | none => simp [operationEvidence?, evidence, roots] at created
      | some count =>
          by_cases exceeded : count > pool.length
          · simp [operationEvidence?, evidence, roots, exceeded] at created
          · cases decoded : (pool.take count).mapM id with
            | none => simp [operationEvidence?, evidence, roots, exceeded, decoded] at created
            | some upstream =>
                simp [operationEvidence?, evidence, roots, exceeded, decoded] at created
                let sound := Relation.apply?_sound created
                exact ⟨_, sound.1, sound.2⟩

theorem unknown_operation_inputs_have_no_receipt {session turn work observed : Value}
    {pool : List (Option Value)} {tool : ToolEvent} (unknown : tool.upstreamCount = none) :
    operationEvidence? session turn work observed pool tool = none := by
  cases evidence : tool.evidence <;> simp [operationEvidence?, unknown, evidence]

/-- Appending future evidence cannot change an admitted operation's snapshot. -/
theorem operationEvidence_append_pool {session turn work observed : Value}
    {pool : List (Option Value)} {tool : ToolEvent} (later : List (Option Value))
    (bounded : ∀ count, tool.upstreamCount = some count → count ≤ pool.length) :
    operationEvidence? session turn work observed (pool ++ later) tool =
      operationEvidence? session turn work observed pool tool := by
  cases snapshot : tool.upstreamCount with
  | none => simp [operationEvidence?, snapshot]
  | some count =>
      have bound := bounded count snapshot
      have longer : ¬pool.length + later.length < count := by omega
      have original : ¬count > pool.length := by omega
      have frozen : (pool ++ later).take count = pool.take count := by
        simp [List.take_append, Nat.sub_eq_zero_of_le bound]
      simp [operationEvidence?, snapshot, longer, original, frozen]

/-
Native tool facts have one compiler regardless of whether they are still
staged or are being promoted.  The active turn can therefore join the same
run-local WorkGraph as committed `.egg` authorities without inventing a
second trace format or granting the stage persistent authority.
-/
def compileOperationOutcomes (session turn : Value)
    (upstreamPool : List (Option Value)) (tool : ToolEvent) :
    Value × Value :=
  let work := Value.text (canonicalToolWork tool)
  let observed := Value.text (canonicalJson tool.response)
  let occurrence := nativeOccurrence session turn tool
  let observations := occurrence ::
    (operationEvidence? session turn work observed upstreamPool tool).toList
  (work, .applyList .outcome
    ((.semantic, work) :: (.semantic, observed) :: observations.map Ref.exact))

def compileOperationGraph (pending : PendingTurn) : Except String (List Value × Value) := do
  let session := Value.text pending.sessionId
  let turn := Value.text pending.turnId
  let upstreamPool := pending.upstreamRoots.map valueFromEncoding?
  let facts := pending.tools.map (compileOperationOutcomes session turn upstreamPool)
  let task := Value.text pending.prompt
  let remainder := HandoffRemainder.value pending.prompt
  let works := facts.map (·.1) |>.eraseDups
  let all ← relation? .all
    (.semantic task :: (works ++ [remainder]).map Ref.semantic)
  pure (facts.map (·.2), all)

/-- Later graph deliveries cannot rewrite or recursively grow a past receipt. -/
theorem compileOperationGraph_preserves_appended_upstream (pending : PendingTurn)
    (later : List String)
    (bounded : ∀ tool ∈ pending.tools, ∀ count,
      tool.upstreamCount = some count → count ≤ pending.upstreamRoots.length) :
    compileOperationGraph { pending with upstreamRoots := pending.upstreamRoots ++ later } =
      compileOperationGraph pending := by
  have same : pending.tools.map (compileOperationOutcomes (.text pending.sessionId)
      (.text pending.turnId) ((pending.upstreamRoots ++ later).map valueFromEncoding?)) =
      pending.tools.map (compileOperationOutcomes (.text pending.sessionId)
        (.text pending.turnId) (pending.upstreamRoots.map valueFromEncoding?)) := by
    apply List.map_congr_left
    intro tool member
    simp only [List.map_append, compileOperationOutcomes]
    rw [operationEvidence_append_pool (later.map valueFromEncoding?)
      (fun count known => by simpa using bounded tool member count known)]
  unfold compileOperationGraph
  dsimp only
  rw [same]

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

/-- Visible prose may help a successor resume but cannot change the Work graph. -/
theorem compileOperationGraph_ignores_progress (pending : PendingTurn)
    (progressMessages : List String) :
    compileOperationGraph { pending with progressMessages := progressMessages } =
      compileOperationGraph pending := by
  rfl

/-- The active turn joins the same positive graph shape later promoted to `.egg`. -/
def stagedGraphValues (pending : PendingTurn) : Except String (List Value) := do
  let (outcomes, all) ← compileOperationGraph pending
  pure (outcomes ++ [all])

structure CompiledTurn (source : Graph) where
  transaction : Transaction
  promotion : Promotion
  transaction_authority : transaction.authority = source.authority
  transaction_revision : transaction.baseRevision = source.revision

def compile (graph : Graph) (pending : PendingTurn) (target : String) :
    Except String (CompiledTurn graph) := do
  let session := Value.text pending.sessionId
  let turn := Value.text pending.turnId
  let cwd := Value.text pending.cwd
  let task := Value.text pending.prompt
  let (outcomeRelations, all) ← compileOperationGraph pending
  let targetValue := Value.text target
  let (values, promotedOutcomes, receipt, parentOutcome) ← match pending.finalMessage with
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
          ((outcomeRelations ++ [all, parentOutcome, receipt]).eraseDups,
            outcomeRelations ++ [parentOutcome], receipt, some parentOutcome)
    | none =>
        if pending.tools.isEmpty then
          throw "cannot promote an interrupted turn without observed outcomes"
        let receipt ← relation? .receipt [
          .exact session, .exact turn, .exact task, .exact cwd,
          .exact all, .exact targetValue, .exact (.text "interrupted before final response")]
        pure ((outcomeRelations ++ [all, receipt]).eraseDups,
          outcomeRelations, receipt, none)
  /-
  Only authoritative relation roots are stored. Their structural Values contain
  every Atom and occurrence, so duplicating that closure as top-level records
  changes no semantics and only inflates `.egg`.
  -/
  match accepted : (Transaction.begin graph).stageValues? values with
  | none => throw "turn compiler produced an invalid Value"
  | some transaction =>
      have source := Transaction.stageValues?_preserves_source accepted
      pure {
        transaction
        promotion := {
          outcomeRelations := promotedOutcomes
          receipt
          parentOutcome
          decomposition := all
        }
        transaction_authority := source.1
        transaction_revision := source.2
      }

theorem compiled_transaction_belongs_to_source {graph pending target compiled}
    (_accepted : compile graph pending target = .ok compiled) :
    compiled.transaction.authority = graph.authority ∧
      compiled.transaction.baseRevision = graph.revision :=
  ⟨compiled.transaction_authority, compiled.transaction_revision⟩

theorem compiled_values_are_well_formed {graph : Graph}
    (compiled : CompiledTurn graph) :
    ∀ value, value ∈ compiled.transaction.stagedValues →
      Relation.wellFormed value :=
  compiled.transaction.stagedValues_wellFormed

def promote (pending : PendingTurn) (target : System.FilePath) : IO Promotion := do
  let (_, promotion) ← Persistence.update target fun graph => do
    let compiled ← compile graph pending target.toString
    pure (compiled.transaction, compiled.promotion)
  pure promotion

end Eggshell.Plugin

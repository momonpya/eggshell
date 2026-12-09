import Eggshell.Util.Sha256
import Lean.Data.Json

open Lean

namespace Eggshell.Research.StudyAccounting

structure Counters where
  totalTokens : Nat
  inputTokens : Nat
  outputTokens : Nat
  cachedInputTokens : Nat
  reasoningOutputTokens : Nat
  deriving FromJson, ToJson

/-- Cached input and reasoning are components, never additional charges. -/
structure Usage where
  counters : Counters
  exact : counters.totalTokens = counters.inputTokens + counters.outputTokens
  cacheBound : counters.cachedInputTokens ≤ counters.inputTokens
  reasoningBound : counters.reasoningOutputTokens ≤ counters.outputTokens

def Usage.inclusive (usage : Usage) : Nat :=
  usage.counters.inputTokens + usage.counters.outputTokens

theorem Usage.declared_eq_inclusive (usage : Usage) :
    usage.counters.totalTokens = usage.inclusive := usage.exact

def usage (json : Json) : Except String Usage := do
  let counters ← fromJson? (α := Counters) json
  if exact : counters.totalTokens = counters.inputTokens + counters.outputTokens then
    if cacheBound : counters.cachedInputTokens ≤ counters.inputTokens then
      if reasoningBound : counters.reasoningOutputTokens ≤ counters.outputTokens then
        return ⟨counters,exact,cacheBound,reasoningBound⟩
  throw "invalid inclusive token counters"

structure Scope where
  threadId : String
  turnId : String
  expectedBodySha256 : String
  deriving FromJson, ToJson

structure Packet where
  event : String
  sha256 : String
  bytes : Nat
  elapsedMs : Nat
  status : String
  deriving ToJson

structure State where
  lastUsage : Option Usage := none
  usageEvents : Nat := 0
  /-- Input charged by each distinct increase in cumulative usage. Multiple
      identical notifications can describe one increase. -/
  inputSteps : Array Nat := #[]
  clientThreadSettings : Array String := #[]
  clientTurnRequests : Array String := #[]
  textPrompts : Array String := #[]
  hookSignals : Array (String × String) := #[]
  terminal : Option String := none
  hookIds : Std.HashMap String String := {}
  hookCount : Nat := 0
  emptyPromptCompletions : Nat := 0
  hookFailures : Array Json := #[]
  packets : Array Packet := #[]
  answer : Option String := none
  errors : Array Json := #[]
  reroutes : Array Json := #[]
  issues : Array String := #[]

private def sameScope (scope : Scope) (params : Json) : Bool :=
  (params.getObjValAs? String "threadId").toOption == some scope.threadId &&
  (params.getObjValAs? String "turnId").toOption == some scope.turnId

/-- Consume cumulative totals once. A malformed event cannot erase a known
cost; the caller retains it and records an issue instead of substituting zero. -/
def consume (scope : Scope) (state : State) (record : Json) : Except String State := do
  let direction ← record.getObjValAs? String "direction"
  if direction == "client" then
    let message ← record.getObjVal? "message"
    match (message.getObjValAs? String "method").toOption with
    | some "thread/start" =>
      let params ← message.getObjVal? "params"
      return {state with clientThreadSettings := state.clientThreadSettings.push (Sha256.hex params.compress.toUTF8)}
    | some "turn/start" =>
      let params ← message.getObjVal? "params"
      unless params.getObjValD "threadId" == toJson scope.threadId do return state
      let normalized := params.setObjVal! "threadId" .null
      let prompts := match (params.getObjValAs? (Array Json) "input").toOption with
        | some #[part] => if part.getObjValD "type" == toJson "text" then
            (part.getObjValAs? String "text").toOption.map (fun (text : String) => Sha256.hex text.toUTF8)
          else none
        | _ => none
      return {state with
        clientTurnRequests := state.clientTurnRequests.push (Sha256.hex normalized.compress.toUTF8)
        textPrompts := state.textPrompts ++ prompts.toArray}
    | _ => return state
  unless direction == "server" do throw "unknown exchange direction"
  let message ← record.getObjVal? "message"
  let some method := (message.getObjValAs? String "method").toOption | return state
  let params ← message.getObjVal? "params"
  if method == "error" then return {state with errors := state.errors.push message}
  if method == "model/rerouted" then return {state with reroutes := state.reroutes.push message}
  if method == "turn/completed" then
    if (params.getObjValAs? String "threadId").toOption != some scope.threadId then return state
    let turn ← params.getObjVal? "turn"
    if (turn.getObjValAs? String "id").toOption != some scope.turnId then return state
    let status ← turn.getObjValAs? String "status"
    unless #["completed","failed","interrupted"].contains status do throw "invalid terminal turn status"
    if state.terminal.isSome then throw "duplicate terminal turn notification"
    return {state with terminal := some status}
  if !sameScope scope params then return state
  if method == "thread/tokenUsage/updated" then
    let current ← usage (← (← params.getObjVal? "tokenUsage").getObjVal? "total")
    if let some previous := state.lastUsage then
      unless previous.counters.inputTokens ≤ current.counters.inputTokens &&
          previous.counters.outputTokens ≤ current.counters.outputTokens do
        throw "cumulative token counters decreased"
    let prevInput := (state.lastUsage.map (·.counters.inputTokens)).getD 0
    let prevTotal := (state.lastUsage.map Usage.inclusive).getD 0
    let steps := if current.inclusive > prevTotal then state.inputSteps.push (current.counters.inputTokens - prevInput)
      else state.inputSteps
    return {state with lastUsage := some current, usageEvents := state.usageEvents + 1, inputSteps := steps}
  if method == "item/completed" then
    let item ← params.getObjVal? "item"
    if (item.getObjValAs? String "type").toOption == some "agentMessage" &&
        (item.getObjValAs? String "phase").toOption == some "final_answer" then
      let text ← item.getObjValAs? String "text"
      if state.answer.isSome then throw "multiple final answers in a single-turn trial"
      return {state with answer := some text}
    return state
  if method != "hook/completed" then return state
  let run ← params.getObjVal? "run"
  let id ← run.getObjValAs? String "id"
  let digest := Sha256.hex run.compress.toUTF8
  if let some previous := state.hookIds[id]? then
    unless previous == digest do throw "conflicting repeated hook result"
    return state
  let event ← run.getObjValAs? String "eventName"
  let status ← run.getObjValAs? String "status"
  let duration ← run.getObjValAs? Nat "durationMs"
  let mut state := {state with hookIds := state.hookIds.insert id digest, hookCount := state.hookCount + 1}
  if status != "completed" || duration ≥ 30000 then
    let failure := Json.mkObj [("event",toJson event),("status",toJson status),("elapsedMs",toJson duration)]
    state := {state with hookFailures := state.hookFailures.push failure}
  let entries ← run.getObjValAs? (Array Json) "entries"
  if event == "userPromptSubmit" && status == "completed" && duration < 30000 &&
      entries.isEmpty && run.getObjValD "statusMessage" == .null then
    state := {state with emptyPromptCompletions := state.emptyPromptCompletions + 1}
  if !entries.isEmpty || status != "completed" || run.getObjValD "statusMessage" != .null then
    let content := Json.arr #[toJson status, run.getObjValD "statusMessage", toJson entries]
    state := {state with hookSignals := state.hookSignals.push (event, Sha256.hex content.compress.toUTF8)}
  for entry in entries do
    if (entry.getObjValAs? String "kind").toOption != some "context" then continue
    let text ← entry.getObjValAs? String "text"
    let packet := Packet.mk event (Sha256.hex text.toUTF8) text.utf8ByteSize duration status
    state := {state with packets := state.packets.push packet}
  return state

def generationFinished (state : State) : Bool :=
  state.terminal == some "completed" && state.lastUsage.isSome && state.issues.isEmpty &&
  state.answer.isSome && state.errors.isEmpty && state.reroutes.isEmpty && state.hookFailures.isEmpty

def report (scope : Scope) (state : State) : Json := Id.run do
  let finalKnown := state.terminal == some "completed" && state.lastUsage.isSome && state.issues.isEmpty
  let promptPackets := state.packets.filter (·.event == "userPromptSubmit")
  let initialMatched := if promptPackets.isEmpty then
    scope.expectedBodySha256 == Sha256.hex ByteArray.empty && state.emptyPromptCompletions == 1
    else promptPackets.size == 1 && promptPackets[0]?.any (·.sha256 == scope.expectedBodySha256)
  return Json.mkObj [
    ("scope",toJson scope),("total",state.lastUsage.map (toJson ·.counters) |>.getD .null),
    ("observedInclusiveTokens",toJson (state.lastUsage.map Usage.inclusive)),
    ("usageEvents",toJson state.usageEvents),("usageIncrements",toJson state.inputSteps.size),
    ("inputPerIncrement",toJson state.inputSteps),("finalUsageKnown",toJson finalKnown),
    ("unknownFinalUsage",toJson (!finalKnown)),("terminalStatus",toJson state.terminal),
    ("hookCount",toJson state.hookCount),("hookFailures",toJson state.hookFailures),
    ("packets",toJson state.packets),("initialBodyMatched",toJson initialMatched),
    ("answerSha256",toJson (state.answer.map (Sha256.hex ·.toUTF8))),
    ("errors",toJson state.errors),("reroutes",toJson state.reroutes),("issues",toJson state.issues),
    ("protocolPassed",toJson (generationFinished state && initialMatched))]

inductive Acquisition where
  | seed | fresh
  deriving BEq

/-- A seed starts with no saved memory but must run its prompt hook. A fresh
control runs no hooks. Neither policy weakens the completed-generation gate. -/
def acquisitionContext (kind : Acquisition) (observedPromptHook : Bool) (state : State) : Bool :=
  match kind with
  | .seed => observedPromptHook && state.packets.all (fun packet =>
      packet.event != "userPromptSubmit" || packet.bytes == 0)
  | .fresh => state.hookCount == 0 && state.packets.isEmpty

def acquisitionAccepted (kind : Acquisition) (observedPromptHook : Bool) (state : State) : Bool :=
  generationFinished state && acquisitionContext kind observedPromptHook state

theorem acquisition_requires_completed (kind : Acquisition) (observedPromptHook : Bool) (state : State)
    (accepted : acquisitionAccepted kind observedPromptHook state = true) : generationFinished state = true := by
  simp only [acquisitionAccepted, Bool.and_eq_true] at accepted
  exact accepted.1

def acquisitionReport (scope : Scope) (state : State) (kind : Acquisition) (observedPromptHook : Bool) : Json :=
  report scope state
    |>.setObjVal! "initialContextPolicy" (toJson (if kind == .seed then "empty-seed" else "fresh-no-hooks"))
    |>.setObjVal! "initialBodyMatched" (toJson (acquisitionContext kind observedPromptHook state))
    |>.setObjVal! "observedPromptHook" (toJson observedPromptHook)
    |>.setObjVal! "protocolPassed" (toJson (acquisitionAccepted kind observedPromptHook state))

def replay (scope : Scope) (path : System.FilePath) : IO State := do
  unless (← path.metadata).byteSize ≤ 256 * 1024 * 1024 do
    throw (IO.userError "exchange exceeds the 256 MiB research trace bound")
  let file ← IO.FS.Handle.mk path .read
  let mut state : State := {}
  let mut lineNumber := 0
  repeat
    let line ← file.getLine
    if line.isEmpty then break
    lineNumber := lineNumber + 1
    let parsed := do
      unless line.utf8ByteSize ≤ 32 * 1024 * 1024 do throw "message exceeds 32 MiB"
      unless line.endsWith "\n" do throw "unfinished exchange record"
      consume scope state (← Json.parse line)
    match parsed with
    | .ok next => state := next
    | .error error => state := {state with issues := state.issues.push s!"line {lineNumber}: {error}"}
  return state

/-- Recover a turn identity even when the turn/start response was lost.
Ambiguous traces stay ambiguous; the trial controller must not guess. -/
def discover (path : System.FilePath) : IO (Array (String × String)) := do
  unless (← path.metadata).byteSize ≤ 256*1024*1024 do
    throw (IO.userError "exchange exceeds the research trace bound")
  let file ← IO.FS.Handle.mk path .read
  let mut result := #[]
  repeat
    let line ← file.getLine
    if line.isEmpty then break
    let .ok row := Json.parse line | continue
    if (row.getObjValAs? String "direction").toOption != some "server" then continue
    let .ok message := row.getObjVal? "message" | continue
    if (message.getObjValAs? String "method").toOption != some "thread/tokenUsage/updated" then continue
    let .ok params := message.getObjVal? "params" | continue
    let .ok thread := params.getObjValAs? String "threadId" | continue
    let .ok turn := params.getObjValAs? String "turnId" | continue
    if !result.contains (thread,turn) then result := result.push (thread,turn)
  return result

def savePackets (scope : Scope) (path directory : System.FilePath) : IO Unit := do
  let file ← IO.FS.Handle.mk path .read
  let mut index := 0
  let mut seen : Std.HashSet String := {}
  repeat
    let line ← file.getLine
    if line.isEmpty then break
    let .ok row := Json.parse line | continue
    if (row.getObjValAs? String "direction").toOption != some "server" then continue
    let .ok message := row.getObjVal? "message" | continue
    if (message.getObjValAs? String "method").toOption != some "hook/completed" then continue
    let .ok params := message.getObjVal? "params" | continue
    if !sameScope scope params then continue
    let .ok run := params.getObjVal? "run" | continue
    let .ok id := run.getObjValAs? String "id" | continue
    if seen.contains id then continue
    seen := seen.insert id
    for entry in (run.getObjValAs? (Array Json) "entries").toOption.getD #[] do
      if (entry.getObjValAs? String "kind").toOption != some "context" then continue
      let text ← IO.ofExcept (entry.getObjValAs? String "text")
      let target := directory / s!"packet-{index}.txt"
      if ← target.pathExists then throw (IO.userError "keep the previous delivered body")
      IO.FS.writeFile target text
      index := index + 1

/-- Additive accounting by ordinal only. These terms describe where the
    tokens were charged; they do not identify the cause of a model decision. -/
theorem split_steps (steps : List Nat) (atIndex : Nat) :
    (steps.take atIndex).sum + (steps.drop atIndex).sum = steps.sum := by
  rw [← List.sum_append, List.take_append_drop]

private def checkedTrial (directory : System.FilePath) : IO (State × Counters × Json) := do
  let read := fun (name : String) => do IO.ofExcept (Json.parse (← IO.FS.readFile (directory / name)))
  let plan ← read "cell.json"
  let exchange := directory / "exchange.jsonl"
  let #[(thread, turn)] ← discover exchange | throw (IO.userError "expected one scoped generating turn")
  let expected ← IO.ofExcept (plan.getObjValAs? String "bodySha256")
  let scope : Scope := ⟨thread,turn,expected⟩
  let state ← replay scope exchange
  let fresh ← IO.ofExcept (plan.getObjValAs? Bool "fresh")
  let accepted := if fresh then acquisitionAccepted .fresh false state
    else (report scope state).getObjValD "protocolPassed" == toJson true
  unless accepted do
    throw (IO.userError "incomplete trial; retain its usage receipt separately")
  let expectedPrompt ← IO.ofExcept (plan.getObjValAs? String "promptSha256")
  unless state.textPrompts == #[expectedPrompt] do throw (IO.userError "recorded prompt differs from the frozen prompt")
  let some u := state.lastUsage | throw (IO.userError "missing terminal usage")
  unless state.inputSteps.toList.sum == u.counters.inputTokens do throw (IO.userError "input increments do not reconcile")
  return (state,u.counters,plan)

def compareTrials (base candidate : System.FilePath) (corpusStudy := false) : IO Json := do
  let (b, bu, bp) ← checkedTrial base
  let (c, cu, cp) ← checkedTrial candidate
  if corpusStudy then
    let pin := fun (dir : System.FilePath) => do
      IO.ofExcept (Json.parse (← IO.FS.readFile (dir / "corpus.json")))
    let left ← pin base
    unless left == (← pin candidate) && (← IO.ofExcept (left.getObjValAs? (Array Json) "files")).size > 0 do
      throw (IO.userError "different or empty frozen corpora")
    if cp.getObjValD "fresh" == toJson true then throw (IO.userError "place the memory treatment second")
    if bp.getObjValD "fresh" == toJson true && bp.getObjValD "runtimeSha256" != cp.getObjValD "runtimeSha256" then
      throw (IO.userError "fresh and full comparison must use the same native binary")
  for field in (if corpusStudy then ["head","topic","promptSha256","readOnly"] else
      ["head","topic","promptSha256","fresh","readOnly"]) do
    let left ← IO.ofExcept (bp.getObjVal? field)
    let right ← IO.ofExcept (cp.getObjVal? field)
    unless left == right do throw (IO.userError s!"different frozen field: {field}")
  unless b.clientThreadSettings.size == 1 && b.clientTurnRequests.size == 1 &&
    b.clientThreadSettings == c.clientThreadSettings && b.clientTurnRequests == c.clientTurnRequests do
    throw (IO.userError "different or ambiguous recorded model settings or turn requests")
  let n := min b.inputSteps.size c.inputSteps.size
  let lane := fun (s : State) (u : Counters) => Json.mkObj [
    ("usageNotifications", toJson s.usageEvents), ("usageIncrements", toJson s.inputSteps.size),
    ("firstInput", toJson s.inputSteps[0]?), ("commonOrdinalInput", toJson (s.inputSteps.toList.take n).sum),
    ("laterInput", toJson (s.inputSteps.toList.drop n).sum), ("total", toJson u)]
  return Json.mkObj [("reference",lane b bu),("candidate",lane c cu),
    ("sameHookSignals",toJson (b.hookSignals == c.hookSignals)), ("commonIncrements",toJson n)]

def cliMain (args : List String) : IO UInt32 := do
  try
    let [specification,exchange,output] := args |
      throw (IO.userError "StudyAccounting SCOPE.json EXCHANGE.jsonl REPORT.json")
    let output := System.FilePath.mk output
    if ← output.pathExists then throw (IO.userError "keep the existing accounting report")
    let scope ← IO.ofExcept (fromJson? (α := Eggshell.Research.StudyAccounting.Scope)
      (← IO.ofExcept (Json.parse (← IO.FS.readFile (.mk specification)))))
    let state ← Eggshell.Research.StudyAccounting.replay scope (.mk exchange)
    let result := Eggshell.Research.StudyAccounting.report scope state
    IO.FS.writeFile output (result.compress ++ "\n")
    return 0
  catch error =>
    IO.eprintln error.toString
    return 1

end Eggshell.Research.StudyAccounting

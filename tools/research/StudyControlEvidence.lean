import tools.research.StudyAccounting

open Lean System

namespace Eggshell.Research.StudyControlEvidence

open StudyAccounting

structure Denial where
  receipt : String
  scope : StudyAccounting.Scope
  feedback : String
  outputSha256 : String
  controllingBranches : Nat

def matchesCallback (denial : Denial) (params : Json) : Bool :=
  params.getObjValD "threadId" == toJson denial.scope.threadId &&
  params.getObjValD "turnId" == toJson denial.scope.turnId &&
  let run := params.getObjValD "run"
  run.getObjValD "eventName" == toJson "preToolUse" &&
  run.getObjValD "status" == toJson "blocked" &&
  ((run.getObjValAs? Nat "durationMs").toOption.any (· < 30000)) &&
  ((run.getObjValAs? (Array Json) "entries").toOption.any fun entries =>
    entries.any fun entry => entry.getObjValD "kind" == toJson "feedback" &&
      entry.getObjValD "text" == toJson denial.feedback)

theorem matches_scope (denial : Denial) (params : Json)
    (matched : matchesCallback denial params = true) :
    (params.getObjValD "threadId" == toJson denial.scope.threadId) = true ∧
    (params.getObjValD "turnId" == toJson denial.scope.turnId) = true := by
  simp only [matchesCallback, Bool.and_eq_true] at matched
  exact matched.1

def validate (scope : StudyAccounting.Scope) (request audit : Json) : Except String Denial := do
  let receipt ← audit.getObjValAs? String "receipt"
  let origin ← request.getObjVal? "data"
  unless request.getObjValD "receipt" == toJson receipt && request.getObjValD "stage" == toJson "request" &&
      origin.getObjValD "session" == toJson scope.threadId && origin.getObjValD "turn" == toJson scope.turnId &&
      origin.getObjValD "event" == toJson "PreToolUse" do
    throw "native request belongs to another receipt, thread, turn or hook"
  let search ← audit.getObjVal? "search"
  unless search.getObjValD "turn" == toJson scope.turnId do
    throw "native search belongs to another turn"
  let publication ← audit.getObjVal? "published"
  let started ← publication.getObjValAs? Nat "startedMs"
  let flushed ← publication.getObjValAs? Nat "flushedMs"
  let deadline ← publication.getObjValAs? Nat "deadlineMs"
  let output ← publication.getObjValAs? String "output"
  let sha256 := Sha256.hex output.toUTF8
  unless publication.getObjValD "replyComplete" == toJson true && started ≤ flushed &&
      flushed < deadline && flushed - started < 30000 &&
      publication.getObjValD "sha256" == toJson sha256 &&
      publication.getObjValD "bytes" == toJson output.utf8ByteSize do
    throw "native stdout is incomplete, late, or differs from the receipt"
  let response ← Json.parse output
  let decision ← response.getObjVal? "hookSpecificOutput"
  unless decision.getObjValD "hookEventName" == toJson "PreToolUse" &&
      decision.getObjValD "permissionDecision" == toJson "deny" do
    throw "native stdout does not deny this PreToolUse"
  let feedback ← decision.getObjValAs? String "permissionDecisionReason"
  let acknowledgement ← audit.getObjVal? "acknowledgement"
  unless !feedback.isEmpty && acknowledgement.getObjValD "rpcCompleted" == toJson true &&
      acknowledgement.getObjValD "offerAccepted" == toJson true do
    throw "native denial is missing its body or delivery acknowledgement"
  let selection ← audit.getObjVal? "selection"
  let selected ← selection.getObjValAs? (Array Json) "completedBranches"
  let controls := selected.filter (fun branch => branch.getObjValD "ownerControls" == toJson true)
  unless !controls.isEmpty && (["untrackedCompletedOwners", "untrackedAdmissionBranches",
      "untrackedSourceChildBranches"].all fun field => selection.getObjValD field == .arr #[]) do
    throw "equality inspection lacks an admitted completed controlling branch"
  return ⟨receipt, scope, feedback, sha256, controls.size⟩

private def readJson (path : FilePath) : IO Json := do
  unless (← path.metadata).byteSize ≤ 8 * 1024 * 1024 do
    throw (IO.userError "receipt exceeds the research frame bound")
  IO.ofExcept (Json.parse (← IO.FS.readFile path))

private def receiptName (name : String) : Bool :=
  name.length == 64 && name.toList.all fun c =>
    ('0' ≤ c && c ≤ '9') || ('a' ≤ c && c ≤ 'f')

private def inspect (scope : Scope) (runtime dataRoot path : FilePath)
    (receipt : String) : IO (Option Denial) := do
  let request ← readJson (path / "request.json")
  let origin := request.getObjValD "data"
  unless origin.getObjValD "session" == toJson scope.threadId &&
      origin.getObjValD "turn" == toJson scope.turnId &&
      origin.getObjValD "event" == toJson "PreToolUse" do return none
  let search := (← readJson (path / "search.json")).getObjValD "data"
  let selection := (search.getObjValD "equalityOrigin").getObjValD "selection"
  unless (selection.getObjValAs? (Array String) "controls").toOption.any (fun controls => !controls.isEmpty) do
    return none
  let result ← IO.Process.output {
    cmd := runtime.toString
    args := #["inspect-equality", receipt]
    env := #[("EGGSHELL_DATA_ROOT", some dataRoot.toString)]
    stdin := .null }
  unless result.exitCode == 0 do return none
  let audit ← IO.ofExcept (Json.parse result.stdout)
  unless audit.getObjValD "receipt" == toJson receipt do return none
  return some (← IO.ofExcept (validate scope request audit))

private structure ConfirmedStop where
  callbackId : String
  receipt : String
  elapsedMs : Nat
  outputSha256 : String
  controllingBranches : Nat

private def ConfirmedStop.summary (stop : ConfirmedStop) : Json :=
  Json.mkObj [("receipt",toJson stop.receipt),("elapsedMs",toJson stop.elapsedMs),
    ("outputSha256",toJson stop.outputSha256),("controllingBranches",toJson stop.controllingBranches)]

/-- The frozen native inspector checks the receipt, then the recorded host
callback must match it uniquely on both sides. Unconfirmed blocks remain
failures. Terminal status, usage and the initial delivered body are unchanged. -/
def report (scope : Scope) (state : State) (runtime dataRoot : FilePath) : IO Json := do
  let blocked := state.hookFailures.filter fun failure =>
    failure.event == "preToolUse" && failure.status == "blocked" && failure.elapsedMs < 30000
  let mut matchedStops := #[]
  if !blocked.isEmpty then
    let entries ← try (dataRoot / "receipts").readDir catch _ => pure #[]
    for entry in entries do
      unless receiptName entry.fileName do continue
      let denial ← try inspect scope runtime dataRoot entry.path entry.fileName catch _ => pure none
      let some denial := denial | continue
      let #[callback] := blocked.filter (matchesCallback denial ·.callback) | continue
      matchedStops := matchedStops.push (⟨callback.id,denial.receipt,callback.elapsedMs,
        denial.outputSha256,denial.controllingBranches⟩ : ConfirmedStop)
  let confirmed := blocked.filterMap fun failure =>
    match matchedStops.filter (·.callbackId == failure.id) with
    | #[stop] => some stop
    | _ => none
  let remaining := state.hookFailures.filter fun failure => !confirmed.any (·.callbackId == failure.id)
  let reconciled := {state with hookFailures := remaining}
  return (StudyAccounting.report scope reconciled).setObjVal! "verifiedNativeStops"
    (toJson (confirmed.map ConfirmedStop.summary))

def findCallback (denial : Denial) (exchange : FilePath) : IO Json := do
  unless (← exchange.metadata).byteSize ≤ 256 * 1024 * 1024 do
    throw (IO.userError "exchange exceeds the research trace bound")
  let file ← IO.FS.Handle.mk exchange .read
  let mut found : Option Json := none
  repeat
    let line ← file.getLine
    if line.isEmpty then break
    unless line.endsWith "\n" && line.utf8ByteSize ≤ 32 * 1024 * 1024 do
      throw (IO.userError "unfinished or oversized exchange record")
    let row ← IO.ofExcept (Json.parse line)
    if row.getObjValD "direction" != toJson "server" then continue
    let message := row.getObjValD "message"
    if message.getObjValD "method" != toJson "hook/completed" then continue
    let params := message.getObjValD "params"
    if !matchesCallback denial params then continue
    let run := params.getObjValD "run"
    if let some prior := found then
      unless prior == run do throw (IO.userError "native denial matches multiple host callbacks")
    found := some run
  match found with
  | some run => return run
  | none => throw (IO.userError "no host callback matches the native denial")

def cliMain (args : List String) : IO Unit := do
  let [usage, request, audit, exchange] := args |
    throw (IO.userError "inspect-native-control USAGE REQUEST INSPECT-EQUALITY EXCHANGE")
  let scope ← IO.ofExcept ((← readJson (.mk usage)).getObjVal? "scope" >>= fromJson?)
  let denial ← IO.ofExcept (validate scope (← readJson (.mk request)) (← readJson (.mk audit)))
  let run ← findCallback denial (.mk exchange)
  let callback ← IO.ofExcept (run.getObjValAs? String "id")
  IO.println (Json.mkObj [("receipt", toJson denial.receipt),
    ("callback", toJson callback), ("callbackMs", run.getObjValD "durationMs"),
    ("outputSha256", toJson denial.outputSha256),
    ("controllingBranches", toJson denial.controllingBranches)]).compress

end Eggshell.Research.StudyControlEvidence

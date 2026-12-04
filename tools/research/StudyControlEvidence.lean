import tools.research.StudyAccounting

open Lean System

namespace Eggshell.Research.StudyControlEvidence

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
  let completed ← search.getObjValAs? Nat "completed"
  unless search.getObjValD "turn" == toJson scope.turnId && completed > 0 do
    throw "native search has no completed Work in this turn"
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

end Eggshell.Research.StudyControlEvidence

open Eggshell.Research.StudyControlEvidence in
def main (args : List String) : IO Unit := do
  let [usage, request, audit, exchange] := args |
    throw (IO.userError "StudyControlEvidence USAGE REQUEST INSPECT-EQUALITY EXCHANGE")
  let read path := do
    unless (← (FilePath.mk path).metadata).byteSize ≤ 8 * 1024 * 1024 do
      throw (IO.userError "receipt exceeds the research frame bound")
    IO.ofExcept (Json.parse (← IO.FS.readFile path))
  let scope ← IO.ofExcept ((← read usage).getObjVal? "scope" >>= fromJson?)
  let denial ← IO.ofExcept (validate scope (← read request) (← read audit))
  let run ← findCallback denial (.mk exchange)
  let callback ← IO.ofExcept (run.getObjValAs? String "id")
  IO.println (Json.mkObj [("receipt", toJson denial.receipt),
    ("callback", toJson callback), ("callbackMs", run.getObjValD "durationMs"),
    ("outputSha256", toJson denial.outputSha256),
    ("controllingBranches", toJson denial.controllingBranches)]).compress

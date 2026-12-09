import benchmarks.Runner.StudyAccounting

open Lean Eggshell.Research.StudyAccounting

private def scope : Scope := ⟨"thread", "turn", "unused"⟩

private def record (thread : String) (i o : Nat) : Json :=
  let counters : Counters := ⟨i + o, i, o, i / 2, o / 2⟩
  let usage := Json.mkObj [("total", toJson counters), ("last", toJson counters)]
  let params := Json.mkObj [("threadId",toJson thread), ("turnId",toJson scope.turnId), ("tokenUsage",usage)]
  Json.mkObj [("direction",toJson "server"), ("message", Json.mkObj [
    ("method",toJson "thread/tokenUsage/updated"), ("params",params)])]

def main : IO Unit := do
  let rows := #[record "thread" 0 0, record "thread" 10 4, record "thread" 10 4,
    record "other" 500 200, record "thread" 17 8, record "thread" 17 10]
  let state ← IO.ofExcept (rows.foldlM (consume scope) ({} : State))
  unless state.usageEvents == 5 && state.inputSteps == #[10,7,0] &&
      state.lastUsage.map Usage.inclusive == some 27 do
    throw (IO.userError "repeated, out-of-scope or output-only usage miscounted")
  if (consume scope state (record "thread" 15 16)).isOk then
    throw (IO.userError "a regressing cumulative input was accepted")
  let empty := {scope with expectedBodySha256 := Eggshell.Sha256.hex ByteArray.empty}
  let matched := fun (s : State) => (report empty s).getObjValD "initialBodyMatched" == toJson true
  let complete := fun (duration : Nat) (message : Json) => Json.mkObj [
    ("direction",toJson "server"),("message",Json.mkObj [("method",toJson "hook/completed"),
    ("params",Json.mkObj [("threadId",toJson scope.threadId),("turnId",toJson scope.turnId),
      ("run", Json.mkObj [("id",toJson "h"),("eventName",toJson "userPromptSubmit"),
        ("status",toJson "completed"),("durationMs",toJson duration),("statusMessage",message),("entries",.arr #[])])])])]
  unless !(matched {}) && matched (← IO.ofExcept (consume empty {} (complete 50 .null))) &&
      !(matched (← IO.ofExcept (consume empty {} (complete 30000 .null)))) &&
      !(matched (← IO.ofExcept (consume empty {} (complete 50 (toJson "incomplete"))))) do
    throw (IO.userError "missing, late or diagnostic hook confused with a successful empty one")
  IO.println "StudyAccounting cumulative usage tests passed"

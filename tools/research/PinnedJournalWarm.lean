import Eggshell.Warm

open Lean Eggshell Eggshell.DB Eggshell.Synapses

/-- Time the unchanged production event replayer on one fixed project
publication, independently of the prompt deadline and numerical warm. -/
def main (args : List String) : IO Unit := do
  let [database,budget] := args | throw (IO.userError "expected DB and maintenance budget in milliseconds")
  let some ms := budget.toNat? | throw (IO.userError "invalid maintenance budget")
  let source ← PageMap.pin database
  let start ← IO.monoMsNow
  let pending ← Journal.required source
  IO.eprintln s!"replay pid={(← IO.Process.getPID).toNat} revision={source.head.revision} required={pending}"
  let (same,result) ← Warm.refreshSource source .database (start+ms)
  let current ← PageMap.pin database
  let debt ← Journal.required current
  IO.println (Json.mkObj [("source",toJson source.head),("unchanged",toJson (current.head == source.head)),
    ("elapsedMs",toJson ((← IO.monoMsNow)-start)),("result",toJson result),("debt",toJson debt)]).compress
  unless current.head == source.head && same.head == source.head && result.complete && !debt do
    throw (IO.userError "replay did not finish against the pinned publication")

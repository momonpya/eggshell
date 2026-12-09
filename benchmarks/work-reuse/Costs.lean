import Lean
open Lean System

/-- Read existing receipts, never infer zero from an absent terminal counter.
The caller assigns a distinct external directory per physical attempt before
launch, including retries. An unfinished schedule stays visibly unfinished. -/
private def count (path : FilePath) : IO (Nat × Bool × Bool) := do
  if !(← path.pathExists) then return (0,false,false)
  let json ← IO.ofExcept (Json.parse (← IO.FS.readFile path))
  let known := json.getObjValD "finalUsageKnown" == toJson true
  let passed := json.getObjValD "protocolPassed" == toJson true
  let observed := (json.getObjValAs? Nat "observedInclusiveTokens").toOption
  if known || passed || observed.isSome then
    let some tokens := observed | throw (IO.userError s!"missing observed counter: {path}")
    let totals := json.getObjValD "total"
    let i ← IO.ofExcept (totals.getObjValAs? Nat "inputTokens")
    let o ← IO.ofExcept (totals.getObjValAs? Nat "outputTokens")
    let t ← IO.ofExcept (totals.getObjValAs? Nat "totalTokens")
    unless tokens == i+o && tokens == t && (!passed || known) do
      throw (IO.userError s!"inconsistent receipt: {path}")
    return (tokens,known,passed)
  return (0,false,false)

def main : List String → IO Unit
  | [design,root] => do
    let lines := (← IO.FS.readFile (.mk design)).splitOn "\n"
    unless lines.head? == some "project\tseed\thistory\twording\trepetition\tperiod\ttreatment" do
      throw (IO.userError "invalid schedule header")
    let mut expected : Std.HashSet String := {}
    let mut totals : Std.TreeMap String (Nat × Nat × Nat × Nat × Nat × Nat) := {}
    for line in lines.drop 1 do
      if line.isEmpty then continue
      let [p,s,h,q,r,_,arm] := line.splitOn "\t" | throw (IO.userError "bad schedule row")
      let fields := [p,s,h,q,r,arm]
      unless fields.all (fun k => !k.isEmpty && k.toList.all (fun c => c.isAlphanum || c == '-')) do
        throw (IO.userError "invalid cell key")
      let key := "-".intercalate fields
      if expected.contains key then throw (IO.userError "duplicate planned cell")
      expected := expected.insert key
      let dir := FilePath.mk root / key
      let (n,charged,complete,missing,unknown,attempts) := totals.getD arm (0,0,0,0,0,0)
      let entries ← if ← dir.isDir then dir.readDir else pure #[]
      let mut used := 0
      let mut passed := 0
      let mut unavailable := 0
      for e in entries do
        unless (← e.path.isDir) && e.fileName.startsWith "attempt-" do throw (IO.userError s!"unregistered entry: {e.path}")
        let (t,k,ok) ← count (e.path / "usage.json")
        used := used+t
        if ok then passed := passed+1
        if !k then unavailable := unavailable+1
      if passed > 1 then throw (IO.userError s!"more than one completed attempt for {key}")
      totals := totals.insert arm (n+1,charged+used,complete+passed,missing+(if entries.isEmpty then 1 else 0),
        unknown+unavailable,attempts+entries.size)
    for e in ← (FilePath.mk root).readDir do
      unless expected.contains e.fileName && (← e.path.isDir) do throw (IO.userError s!"unplanned cell under ledger: {e.path}")
    for (arm,(n,lower,complete,unrun,unknown,attempts)) in totals.toList do
      IO.println (Json.mkObj [("treatment",toJson arm),("plannedCells",toJson n),("completedCells",toJson complete),
        ("unrunCells",toJson unrun),("attempts",toJson attempts),("unknownFinalCosts",toJson unknown),
        ("observedTokenLowerBound",toJson lower),
        ("allAttemptTokens",if complete == n && unknown == 0 then toJson lower else .null)]).compress
  | _ => throw (IO.userError "Costs.lean DESIGN.tsv ATTEMPT_LEDGER_DIR")

import benchmarks.Runner.OriginalEvidence

open Lean System Eggshell Eggshell.DB Eggshell.Synapses

/-- An offline audit of the shared index for a pinned publication. A matching
    support or tool-consumption fact witnesses a recorded relation; neither
    entails that the online ranker used that relation. -/
def Eggshell.Research.auditTransportSupport (db manifest : String) : IO Unit := do
  let snap ← PageMap.pin (.mk db)
  let j ← IO.ofExcept <| Json.parse (← IO.FS.readFile (.mk manifest))
  let freeze := j.getObjValD "storedOriginals"
  unless freeze.getObjValD "head" == toJson snap.head do throw (IO.userError "different frozen head")
  let some reader ← Index.openShared? snap | throw (IO.userError "no compatible shared index")
  let facts ← Index.allFacts reader.index
  let supports := facts.filterMap fun f => match f with | .supports s => some s | _ => none
  let uses := facts.filterMap fun f => match f with | .consumed e => some e | _ => none
  let topics ← IO.ofExcept <| freeze.getObjValAs? (Array Json) "topics"
  let mut results := #[]
  for topic in topics do
    let basis ← IO.ofExcept <| topic.getObjValAs? Research.RequiredDelivery.Frozen "items"
    let mut units := #[]
    for u in basis.units do
      let overlap := fun (a b : Synapses.Range) => a.subject == b.subject && a.first ≤ b.last && b.first ≤ a.last
      let cited := supports.filter fun s => u.alternatives.any (overlap s.source)
      let edges := uses.filter fun e => e.rows.any (fun r => u.alternatives.any (overlap r))
      units := units.push <| Json.mkObj [("names",toJson u.names),("overlappingSupportFacts",toJson cited.size),
        ("coveredBySupport",toJson (u.alternatives.any (fun r => covered r (cited.map (·.source))))),
        ("overlappingConsumedRowFacts",toJson edges.size)]
    results := results.push <| Json.mkObj [("topic",topic.getObjValD "topic"),
      ("units",toJson units),("absent",toJson basis.initiallyUnavailable)]
  unless (← PageMap.pin (.mk db)).head == snap.head do throw (IO.userError "snapshot moved")
  IO.println (Json.mkObj [("revision",toJson snap.head.revision),("supportFacts",toJson supports.size),
    ("consumedFacts",toJson uses.size),("topics",toJson results)]).compress

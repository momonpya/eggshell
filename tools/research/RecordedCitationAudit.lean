import Eggshell.SynapseIndex
import tools.research.RequiredDelivery

open Lean Eggshell Eggshell.Synapses

/-- Offline reachability through stored support edges, independently of which
edges were reached, ranked or rendered by a particular query. -/
def main (args : List String) : IO Unit := do
  let [db,report] := args | throw (IO.userError "expected a pinned DB and frozen source audit")
  let snapshot ← DB.PageMap.pin (.mk db)
  let frozen ← IO.ofExcept (Json.parse (← IO.FS.readFile (.mk report)))
  unless frozen.getObjValD "head" == toJson snapshot.head do throw (IO.userError "wrong source snapshot")
  let some shared ← Index.openShared? snapshot | throw (IO.userError "published synapse index unavailable")
  let supports := (← Index.allFacts shared.index).filterMap fun fact =>
    match fact with | .supports support => some support | _ => none
  let rows := supports.map (·.source)
  let mut topics := #[]
  for topic in ← IO.ofExcept (frozen.getObjValAs? (Array Json) "topics") do
    let required ← IO.ofExcept (topic.getObjValAs? Research.RequiredDelivery.Frozen "items")
    topics := topics.push (Json.mkObj [("topic",topic.getObjValD "topic"),
      ("recordedSupport",toJson (Research.RequiredDelivery.assess required rows))])
  IO.println (Json.mkObj [("head",toJson snapshot.head),("index",toJson shared.index.head),
    ("supports",toJson supports.size),("topics",toJson topics)]).compress

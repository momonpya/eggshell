import Eggshell.SynapseRecommend
import tools.research.RequiredDelivery

open Lean System Eggshell Eggshell.Synapses Eggshell.Research

private structure Inventory where
  reads : Array Range := #[]
  support : Array Range := #[]
  consumption : Array Range := #[]
  coquotation : Array Range := #[]
  wholeProducers : Std.HashSet Occurrence := {}

/-- Count only intervals carried by a checked fact. An edge to an invocation
without a location is reported separately from evidence for a specific range. -/
private def Inventory.add (acc : Inventory) : Fact → Inventory
  | .read row => {acc with reads := acc.reads.push row.source}
  | .supports edge => {acc with support := acc.support.push edge.source}
  | .coquoted _ range => {acc with coquotation := acc.coquotation.push range}
  | .consumed edge => {acc with
      consumption := acc.consumption ++ edge.rows,
      wholeProducers := if edge.rows.isEmpty then acc.wholeProducers.insert edge.producer else acc.wholeProducers}
  | .used _ => acc

private def coverage (unit : RequiredDelivery.EvidenceUnit) (ranges : Array Range) : Json := Id.run do
  -- Only emit file coordinates here. The full test also checks every frozen
  -- original-output alternative under its immutable Work and content hash.
  let mut files := #[]
  for target in unit.alternatives do
    if target.file?.isNone then continue
    let parts := ranges.filterMap (target.intersection? ·)
    let lines := (Array.range (target.last+1-target.first)).filterMap fun offset =>
      let line := target.first+offset
      if parts.any (fun r => r.first ≤ line && line ≤ r.last) then some line else none
    files := files.push <| Json.mkObj [("target",toJson target),("lines",toJson lines)]
  return Json.mkObj [("complete",toJson (unit.alternatives.any (covered · ranges))),("fileEvidence",toJson files)]

def main (args : List String) : IO Unit := do
  let [db,seed,output] := args | throw (IO.userError "frozen_synaptic_evidence PROJECT SEED-RESULT NEW-REPORT")
  unless !(← (FilePath.mk output).pathExists) do throw (IO.userError "report exists")
  let source ← DB.PageMap.pin (.mk db)
  let manifest ← IO.ofExcept (Json.parse (← IO.FS.readFile (.mk seed)))
  let audit := manifest.getObjValD "audit"
  unless audit.getObjValD "accepted" == toJson true && audit.getObjValD "head" == toJson source.head do
    throw (IO.userError "seed publication differs")
  let some shared ← Index.openShared? source | throw (IO.userError "no checked shared recommendation index")
  let some canonical ← CanonicalSource.Cache.openShared? source | throw (IO.userError "no checked row registry")
  let facts ← Index.allFacts shared.index
  Index.checkFacts source.head.identity .shared facts
  let inventory := facts.foldl Inventory.add {}
  let advisory := inventory.support ++ inventory.consumption ++ inventory.coquotation
  let canonicalRanges := canonical.registry.atoms.toArray.map fun (key,_) => Range.mk (.file key.file) key.line key.line
  let mut topics := #[]
  for topic in ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics") do
    let targets ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
    let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
    let mut evidence := #[]
    for unit in targets.units do
      let mut wholeProducer := false
      for binding in bindings do
        let name ← IO.ofExcept (binding.getObjValAs? String "name")
        if unit.names.contains name then
          let row ← IO.ofExcept (binding.getObjValAs? Read "read")
          if inventory.wholeProducers.contains row.occurrence then wholeProducer := true
      evidence := evidence.push (Json.mkObj [("names",toJson unit.names),("reads",coverage unit inventory.reads),
        ("registry",coverage unit canonicalRanges),("support",coverage unit inventory.support),
        ("consumption",coverage unit inventory.consumption),("coquotation",coverage unit inventory.coquotation),
        ("anySharedRecommendation",coverage unit advisory),("wholeProducerNominated",toJson wholeProducer)])
    topics := topics.push (Json.mkObj [("topic",topic.getObjValD "topic"),("evidence",toJson evidence)])
  unless (← DB.PageMap.pin (.mk db)).head == source.head do throw (IO.userError "source changed")
  IO.FS.writeFile (.mk output) (Json.mkObj [("source",toJson source.head.root),("index",toJson shared.index.head.root),
    ("checkedFacts",toJson facts.size),("canonicalRows",toJson canonicalRanges.size),("topics",toJson topics)]).compress

import Eggshell.CrossCaseContrast
import tools.research.RequiredDelivery

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction Eggshell.Research

/-- Offline upper bound on this mechanism: grant it *every* eligible pair
even if no query could recommend it. Count only original ranges with a
frozen occurrence/Work binding under one of these owners. No hook score. -/
def main (args : List String) : IO Unit := do
  let [db,manifest,sectionName] := args | throw (IO.userError "contrast_reach DB FROZEN-MANIFEST AUDIT-KEY")
  let source ← DB.PageMap.pin (← IO.FS.realPath (.mk db))
  let frozen ← IO.ofExcept (Json.parse (← IO.FS.readFile (.mk manifest)))
  let audit ← IO.ofExcept (frozen.getObjVal? sectionName)
  unless audit.getObjValD "head" == toJson source.head do throw (IO.userError "different frozen source")
  let methods ← CrossCaseContrast.inventory source
  let all := methods.targets.values.flatten
  let owners := Std.HashSet.ofList (all.flatMap fun t => [t.pair.leftOwner,t.pair.rightOwner])
  let reader ← Persistence.Store.NodeReader.new source
  let docs ← (← Build.entries source).mapM fun e => Build.document reader e.id
  let byOwner := Std.HashMap.ofList (docs.toList.map fun doc => (doc.owner,doc))
  let mut real := #[]
  let mut totals := #[]
  let mut alternatives := #[]
  for topic in ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics") do
    let items ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
    -- Whole raw outcomes give a more generous upper bound than the actual
    -- fitter. Treat a recorded file range as available only when the frozen
    -- binding points into a verified occurrence of an included native owner.
    let mut ranges := #[]
    for owner in owners do
      let some doc := byOwner[owner]? | throw (IO.userError "pair owner is not live")
      let some raw := doc.source | throw (IO.userError "missing original")
      if !raw.isEmpty then ranges := ranges.push (Range.original (ObservationContext.originalSubject doc.work raw) 0 raw.length)
    for binding in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
      let read ← IO.ofExcept (binding.getObjValAs? Read "read")
      if owners.contains read.binding.owner then
        let some doc := byOwner[read.binding.owner]? | throw (IO.userError "missing bound owner")
        unless doc.work == read.binding.work && read.binding.database == source.head.identity &&
            doc.occurrences.contains read.occurrence && read.binding.limit ≤ (doc.source.getD "").length do
          throw (IO.userError "frozen binding differs from the original operation")
        ranges := ranges.push read.source
    let result := RequiredDelivery.assess items ranges
    real := real.push result.delivered
    totals := totals.push result.eligible
    alternatives := alternatives.push (items.units.map (·.alternatives.size))
  unless (← DB.PageMap.pin (← IO.FS.realPath (.mk db))).head == source.head do throw (IO.userError "source changed")
  IO.println (Json.mkObj [("revision",toJson source.head.revision),("root",toJson (source.head.root.map (·.checksum))),
    ("documents",toJson docs.size),("nativeOperations",toJson (docs.filter fun d => !d.occurrences.isEmpty).size),
    ("allComparisonOwners",toJson owners.size),("sourceTurns",toJson methods.episodes),
    ("familiesWithPriorCase",toJson methods.examples.size),("required",toJson totals),
    ("coveredIfAllPairsSent",toJson real),("frozenAlternatives",toJson alternatives)]).compress

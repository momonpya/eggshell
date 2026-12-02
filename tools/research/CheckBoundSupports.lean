import Eggshell.SynapseIndex
import Eggshell.CanonicalSourceCache
import Eggshell.CanonicalSourcePacket
import tools.research.RequiredDelivery

open Lean System Eggshell Eggshell.Synapses

private def supports (snapshot : DB.PageMap.Snapshot) : IO (Array Support) := do
  let path ← Index.directory snapshot .database .shared
  let derived ← DB.PageMap.pin path
  let some manifest ← Index.manifest? derived | throw (IO.userError "missing synaptic publication")
  unless manifest.source == snapshot.head do
    throw (IO.userError "the synaptic publication uses a different source head")
  let facts ← Index.allFacts derived
  Index.checkFacts snapshot.head.identity .shared facts
  unless facts.size == manifest.facts do
    throw (IO.userError "incomplete synaptic publication")
  return facts.filterMap fun fact => match fact with
    | .supports edge => some edge
    | _ => none

def main (args : List String) : IO Unit := do
  let [old,new,freeze] := args | throw (IO.userError "expected old and new DB directories and frozen audit")
  let old ← DB.PageMap.pin (← IO.FS.realPath (.mk old))
  let new ← DB.PageMap.pin (← IO.FS.realPath (.mk new))
  let freeze ← IO.ofExcept (Json.parse (← IO.FS.readFile (.mk freeze)))
  unless old.head == new.head && freeze.getObjValD "accepted" == toJson true &&
      freeze.getObjValD "head" == toJson new.head do
    throw (IO.userError "unmatched project publications")
  let before ← supports old
  let after ← supports new
  let enc := fun (sets : Array Support) => Std.HashSet.ofArray (sets.map (fun edge => (toJson edge).compress))
  let beforeSet := enc before
  let afterSet := enc after
  let removed := before.filter (fun e => !afterSet.contains (toJson e).compress)
  let added := after.filter (fun e => !beforeSet.contains (toJson e).compress)
  unless removed.isEmpty do throw (IO.userError "an existing citation support was lost")
  let some original ← CanonicalSource.Cache.openShared? new |
    throw (IO.userError "missing prepared original file rows")
  let cost := fun (range : Range) => do
    let block ← original.registry.resolve? range
    return block.rows.foldl (fun n row => n + (CanonicalSource.Packet.rowText row).length) 0
  let addedRanges := (added.map (·.cited)).toList.eraseDups.toArray
  let sizes := addedRanges.map (fun range => (range, cost range))
  let topics ← IO.ofExcept (freeze.getObjValAs? (Array Json) "topics")
  let coverage ← topics.mapM fun topic => do
    let frozen ← IO.ofExcept (topic.getObjValAs? Research.RequiredDelivery.Frozen "items")
    let assess := fun (facts : Array Support) =>
      Research.RequiredDelivery.assess frozen (Extraction.compactRanges (facts.map (·.source)))
    return Json.mkObj [("topic",topic.getObjValD "topic"),("before",toJson (assess before)),
      ("after",toJson (assess after))]
  IO.println (Json.mkObj [("before",toJson before.size),("after",toJson after.size),
    ("newSupports",toJson added),("newCitationRangeRowChars",toJson sizes),
    ("coverageBySupportRanges",toJson coverage)]).pretty

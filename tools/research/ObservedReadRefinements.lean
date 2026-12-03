import Eggshell.CanonicalSourceCache
import Eggshell.CanonicalSourceDelivery
import Eggshell.SynapseBuild
import tools.research.RepeatedSourceRuns
import tools.research.RequiredDelivery

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction Eggshell.Synapses.CanonicalSource Eggshell.Research

namespace ReadRefinements

structure View where
  watch : Provenance.Origin
  file : File
  rows : Std.HashSet Nat

/-- A later, strictly smaller set of witnessed rows in the same file. The
published clocks must be comparable, in the same session and turn, with
non-overlapping executions. Unknown portions of tool outputs stay unknown. -/
def refines (later earlier : View) : Bool :=
  later.file == earlier.file && later.watch.domain == earlier.watch.domain &&
  later.watch.occurrence.session == earlier.watch.occurrence.session &&
  later.watch.occurrence.turn == earlier.watch.occurrence.turn &&
  earlier.watch.finished ≤ later.watch.started && !later.rows.isEmpty &&
  later.rows.size < earlier.rows.size && later.rows.toList.all earlier.rows.contains

theorem refinement_is_witnessed (later earlier : View) (ok : refines later earlier = true)
    (n : Nat) (member : n ∈ later.rows.toList) : earlier.rows.contains n = true := by
  simp only [refines, Bool.and_eq_true, List.all_eq_true] at ok
  exact ok.2 n member

def audit (db manifest workspace : FilePath) (kind : String) : IO Json := do
  let source ← DB.PageMap.pin (← IO.FS.realPath db)
  let frozen ← IO.ofExcept (Json.parse (← IO.FS.readFile manifest))
  let baseline := frozen.getObjValD kind
  unless baseline.getObjValD "head" == toJson source.head do throw (IO.userError "wrong publication")
  let some cache ← Cache.openShared? source | throw (IO.userError "missing canonical source cache")
  let some graph ← Index.openShared? source | throw (IO.userError "missing synapses")
  let reader ← Persistence.Store.NodeReader.new source
  let entries ← Build.entries source
  let docs ← entries.mapM fun e => Build.document reader e.id
  let (aliases,skipped) ← RepeatedSourceRuns.corroboratedBindings source.head.identity docs cache.registry workspace
  let mut mapped : Std.HashMap (String × Occurrence × File) (Std.HashSet Nat) := {}
  for (key,atom) in cache.registry.atoms do
    for origin in atom.origins do
      if origin.binding.database != source.head.identity then continue
      let id := (origin.binding.owner,origin.occurrence,key.file)
      mapped := mapped.insert id ((mapped.getD id {}).insert key.line)
  let mut clocks : Std.HashMap Occurrence Provenance.Origin := {}
  for (doc,entry) in docs.zip entries do
    let edge ← reader.outcome (← reader.locateOutcome entry.id)
    for occurrence in doc.occurrences do
      if let some origin ← Provenance.lookup? source edge occurrence then clocks := clocks.insert occurrence origin
      for (key,_,_) in aliases.getD doc.owner #[] do
        let id := (doc.owner,occurrence,key.file)
        mapped := mapped.insert id ((mapped.getD id {}).insert key.line)
  let mut connected : Std.HashSet (Occurrence × Occurrence) := {}
  for fact in ← Index.allFacts graph.index do
    if let .consumed e := fact then connected := connected.insert (e.producer,e.consumer)
  let views : Array View := mapped.toArray.filterMap fun ((_,occurrence,file),rows) =>
    clocks[occurrence]?.map fun watch => ⟨watch,file,rows⟩
  let mut keys : Std.HashSet Key := {}
  let mut linked : Std.HashSet Key := {}
  let mut ordered : Std.HashSet (Occurrence × Occurrence) := {}
  let mut directed : Std.HashSet (Occurrence × Occurrence) := {}
  for later in views do
    for earlier in views do
      if !refines later earlier then continue
      let pair := (earlier.watch.occurrence,later.watch.occurrence)
      ordered := ordered.insert pair
      let isLinked := connected.contains pair
      if isLinked then directed := directed.insert pair
      for n in later.rows do
        keys := keys.insert ⟨later.file,n⟩
        if isLinked then linked := linked.insert ⟨later.file,n⟩
  let mut repeated : Std.HashSet Key := {}
  let mut advances : Std.HashSet Key := {}
  let mut linkedOverlap : Std.HashSet Key := {}
  let mut total : Std.HashSet Key := {}
  for later in views do
    for n in later.rows do total := total.insert ⟨later.file,n⟩
    for earlier in views do
      if later.file != earlier.file || later.watch.domain != earlier.watch.domain ||
          later.watch.occurrence.session != earlier.watch.occurrence.session ||
          later.watch.occurrence.turn != earlier.watch.occurrence.turn ||
          earlier.watch.finished > later.watch.started then continue
      if !later.rows.toList.any earlier.rows.contains then continue
      for n in later.rows do
        let key : Key := ⟨later.file,n⟩
        if earlier.rows.contains n then
          repeated := repeated.insert key
          if connected.contains (earlier.watch.occurrence,later.watch.occurrence) then linkedOverlap := linkedOverlap.insert key
        else advances := advances.insert key
  let assess := fun (keys : Std.HashSet Key) => do
    let mut rows : Array StoredRow := #[]
    for key in keys do
      let some atom := cache.registry.atoms[key]? | throw (IO.userError "missing checked row")
      let some origin := (atom.origins.toArray.filter (·.binding.database == source.head.identity)).toList.head?
        | throw (IO.userError "missing source occurrence")
      rows := rows.push ⟨key,atom.code,#[origin]⟩
    let part : Delivery.Part := {rows := ← IO.ofExcept (Delivery.merge rows)}
    let spans := Delivery.locatorRanges part.rows
    let mut result := #[]
    for topic in ← IO.ofExcept (baseline.getObjValAs? (Array Json) "topics") do
      let required ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
      let matched := RequiredDelivery.assess required spans
      result := result.push (Json.mkObj [("eligible",toJson matched.eligible),("covered",toJson matched.delivered),
        ("missing",toJson matched.missing)])
    pure (Json.mkObj [("rows",toJson rows.size),("originalFrameChars",toJson part.render.length),("topics",toJson result)])
  return Json.mkObj [("root",toJson (source.head.root.map (·.checksum))),("revision",toJson source.head.revision),
    ("views",toJson views.size),("comparableClocks",toJson clocks.size),("unavailableFiles",toJson skipped),
    ("earlierLaterPairs",toJson ordered.size),("consumedPairs",toJson directed.size),
    ("neverRevisitedRows",← assess (total.fold (fun acc k => if repeated.contains k then acc else acc.insert k) ({} : Std.HashSet Key))),
    ("revisitedRows",← assess repeated),("consumedRevisitedRows",← assess linkedOverlap),
    ("newRowsAfterOverlap",← assess advances),("allClockedRows",← assess total),
    ("allRefinements",← assess keys),("consumedRefinements",← assess linked)]

end ReadRefinements

def main (args : List String) : IO Unit := do
  let [db,manifest,sectionName,workspace] := args | throw (IO.userError "DB MANIFEST AUDIT-KEY IMMUTABLE-WORKSPACE")
  IO.println (← ReadRefinements.audit (.mk db) (.mk manifest) (.mk workspace) sectionName).compress

import Eggshell.CanonicalSourceDelivery
import Eggshell.CanonicalSourceCache
import tools.SourceWindow
import tools.research.OriginalEvidence

namespace Eggshell.Research.RepeatedSourceRuns
open Lean System Synapses Synapses.Extraction Synapses.CanonicalSource

private structure Lines where
  text : Array String
  positions : Std.HashMap String (Option Nat)

private def readImage (workspace : FilePath) (file : File) : IO Lines := do
  let root ← IO.FS.realPath workspace
  let path ← IO.FS.realPath (workspace / file.relative)
  unless file.valid && path.toString.startsWith (root.toString ++ "/") do
    throw (IO.userError "source outside the immutable workspace")
  let image ← OriginalEvidence.load root file
  let text := (image.text.splitOn "\n").toArray
  let mut positions := {}
  for i in [:text.size] do
    let code := text[i]!
    if !code.trimAscii.isEmpty then
      positions := positions.insert code (if positions.contains code then none else some (i+1))
  return ⟨text,positions⟩

/-- An ambiguous line cannot independently locate a read, including a line
occurring in multiple dependencies of the same invocation. -/
private def anchor (files : Array (File × Lines)) (code : String) : Option Key := Id.run do
  let mut hit := none
  for (file,lines) in files do
    if let some position := lines.positions[code]? then
      let some n := position | return none
      if hit.isSome then return none
      hit := some ⟨file,n⟩
  return hit

private def extend (images : Std.HashMap File Lines) (prior : Option Key)
    (code : String) (forward : Bool) : Option Key := do
  let old ← prior
  let n := if forward then old.line+1 else old.line-1
  guard (n > 0)
  let lines ← images[old.file]?
  guard (lines.text[n-1]? == some code)
  return ⟨old.file,n⟩

structure Row where
  key : Key
  owner : String
  sources : Array Range

abbrev Windows := Std.HashMap Subject (Array Range)

def runs (docs : Array Document) (registry : Option Registry) (workspace : FilePath) :
    IO (Array (Array Row) × Nat) := do
  let distinct := Std.HashSet.ofArray (docs.flatMap (·.files))
  let mut images : Std.HashMap File Lines := {}
  for file in distinct do
    try images := images.insert file (← readImage workspace file)
    catch _ => pure ()
  let ids := Std.HashMap.ofList (docs.toList.filterMap fun d => d.source.map fun raw =>
    (d.owner,ObservationContext.originalSubject d.work raw))
  let mut result := #[]
  let mut skipped := 0
  for doc in docs do
    if !doc.native || doc.files.isEmpty then continue
    let files := (Std.HashSet.ofArray doc.files).toArray
    let some references := files.mapM (fun f => images[f]?.map (f,·)) | skipped := skipped+1; continue
    let some view := ObservationContext.prepare? doc | continue
    let mut views := #[(view.lines,view.view.offsets)]
    if let some json := view.json then
      for leaf in json.leaves do
        if let some text := leaf.scalar.text then views := views.push (textLines text,leaf.scalar.offsets)
    for (lines,offsets) in views do
      let codes := lines.map OriginalEvidence.normalized
      let anchors := codes.map (anchor references)
      let mut right := Array.replicate lines.size (none : Option Key)
      let mut following := none
      for j in [:lines.size] do
        let i := lines.size-1-j
        following := anchors[i]! <|> extend images following codes[i]! false
        right := right.set! i following
      let mut previous := none
      let mut run : Array Row := #[]
      for i in [:lines.size] do
        previous := anchors[i]! <|> extend images previous codes[i]! true
        let fromRight := right[i]!
        let key := if previous.isSome && fromRight.isSome && previous != fromRight then none else previous <|> fromRight
        let backed := do
          let k ← key
          let outer ← ids[doc.owner]?
          let line ← lines[i]?
          let a ← offsets[line.first]?
          let b ← offsets[line.limit]?
          guard (a < b && b ≤ outer.chars)
          let original := Range.original outer a b
          let some registry := registry | return (⟨k,doc.owner,#[original]⟩ : Row)
          let atom ← registry.atoms[k]?
          guard (atom.code == codes[i]!)
          let other := atom.origins.toArray.filter (fun o => o.binding.work != doc.work)
          guard (!other.isEmpty)
          let sources ← other.mapM fun o => do
            let id ← ids[o.binding.owner]?
            guard (id.work == o.binding.work)
            return Range.original id o.binding.first o.binding.limit
          return (⟨k,doc.owner,#[original] ++ sources⟩ : Row)
        if let some last := run.back? then
          unless backed.any (fun row => row.key.file == last.key.file && row.key.line == last.key.line+1) do
            result := result.push run
            run := #[]
        if let some row := backed then run := run.push row
      if !run.isEmpty then result := result.push run
  return (result,skipped)

private def report (keys : Std.HashSet Key) (registry : Registry) (frozen : RequiredDelivery.Frozen) : IO Json := do
  let rows ← keys.toArray.mapM fun k => do
    let some atom := registry.atoms[k]? | throw (IO.userError "missing recorded row")
    let origins := atom.origins.toArray.qsort fun a b => (toJson a).compress < (toJson b).compress
    return (⟨k,atom.code,origins.extract 0 1⟩ : StoredRow)
  let frame : Delivery.Part := {rows := ← IO.ofExcept (Delivery.merge rows)}
  let fileRanges := keys.toArray.map fun k => Range.mk (.file k.file) k.line k.line
  let represented := frozen.units.filter (fun unit => unit.alternatives.any (fun r => covered r fileRanges))
  return Json.mkObj [("rows",toJson rows.size),("frameChars",toJson (if rows.isEmpty then 0 else frame.render.length)),
    ("represented",toJson (represented.map (·.names)))]

/-- Relate a checked raw-output spelling to an independently recorded canonical row.
The result is advisory. Only the canonical origin can attest the rendered file frame. -/
def rowPostings (docs : Array Document) (registry : Registry) (workspace : FilePath) :
    IO (Std.HashMap String (Std.HashSet Key) × Nat) := do
  let (groups,skipped) ← runs docs registry workspace
  let mut byOwner := {}
  for group in groups do
    for row in group do
      byOwner := byOwner.insert row.owner ((byOwner.getD row.owner {}).insert row.key)
  return (byOwner,skipped)

/-- Raw character intervals of corroborated source lines in the actual
operation. The first interval belongs to this operation; the others attest
the same payload in different Works. -/
def corroboratedBindings (docs : Array Document) (registry : Registry) (workspace : FilePath) :
    IO (Std.HashMap String (Array (Key × Nat × Nat)) × Nat) := do
  let (groups,skipped) ← runs docs registry workspace
  let mut byOwner := {}
  for group in groups do
    for row in group do
      let some original := row.sources[0]? | throw (IO.userError "missing observed line interval")
      byOwner := byOwner.insert row.owner ((byOwner.getD row.owner #[]).push
        (row.key,original.first-1,original.last))
  return (byOwner,skipped)

def audit (docs : Array Document) (registry : Registry) (workspace : FilePath)
    (topics : Array (RequiredDelivery.Frozen × Windows × Presentation × Array Range)) : IO Json := do
  let (found,skipped) ← runs docs registry workspace
  let ids := Std.HashMap.ofList (docs.toList.filterMap fun d => d.source.map fun raw =>
    (d.owner,ObservationContext.originalSubject d.work raw))
  let all := found.foldl (fun keys run => run.foldl (fun set row => set.insert row.key) keys) ({} : Std.HashSet Key)
  let mut reports := #[]
  for (frozen,windows,shown,delivered) in topics do
    let displayed := compactRanges <| (shown.ranges.filter fun r => r.file?.any (fun f => !shown.uncertain.contains f)) ++
      (shown.bindings.filterMap fun (owner,first,limit) => do
        guard (!shown.uncertainOwners.contains owner)
        let id ← ids[owner]?
        return Range.original id first limit)
    let visible := found.foldl (fun keys run => run.foldl (fun keys row =>
      if displayed.any (fun r => r.contains ⟨.file row.key.file,row.key.line,row.key.line⟩ || row.sources.any r.contains)
      then keys.insert row.key else keys) keys) ({} : Std.HashSet Key)
    let mut between : Std.HashSet Key := {}
    let mut newRows : Std.HashSet Key := {}
    let mut projected : Std.HashSet Key := {}
    let mut expanded : Std.HashSet Key := {}
    let mut agreed : Std.HashSet Key := {}
    let mut agreedRuns : Std.HashSet Key := {}
    let overlaps := fun (r : Range) => (windows.getD r.subject #[]).any (fun w => w.first ≤ r.last && r.first ≤ w.last)
    for run in found do
      let hits := run.filter (fun row => row.sources.any overlaps)
      if !hits.isEmpty then
        projected := hits.foldl (fun keys row => keys.insert row.key) projected
        expanded := run.foldl (fun keys row => keys.insert row.key) expanded
        let both := hits.filter fun row => row.sources[0]?.any overlaps && (row.sources.extract 1 row.sources.size).any overlaps
        if !both.isEmpty then
          agreed := both.foldl (fun keys row => keys.insert row.key) agreed
          agreedRuns := run.foldl (fun keys row => keys.insert row.key) agreedRuns
          let literal := run.filter (fun row => visible.contains row.key)
          let first := literal[0]?.map (·.key.line)
          let last := literal.back?.map (·.key.line)
          for row in run do
            unless visible.contains row.key do
              newRows := newRows.insert row.key
              if first.any (· < row.key.line) && last.any (row.key.line < ·) then
                between := between.insert row.key
    let supplement := fun (keys : Std.HashSet Key) => do
      let data ← report keys registry frozen
      let augmented := delivered ++ keys.toArray.map (fun k => Range.mk (.file k.file) k.line k.line)
      return data.setObjVal! "withOriginalPacket" (toJson (RequiredDelivery.assess frozen augmented))
    reports := reports.push (Json.mkObj [("allRepeated",← report all registry frozen),
      ("windowHits",← report projected registry frozen),("wholeRuns",← report expanded registry frozen),
      ("bothWorks",← report agreed registry frozen),("runsWithBothWorks",← report agreedRuns registry frozen),
      ("undeliveredInMatchedRuns",← supplement newRows),("gapsBetweenDeliveredRows",← supplement between)])
  return Json.mkObj [("skippedForUnverifiedDependencies",toJson skipped),("topics",toJson reports)]

end Eggshell.Research.RepeatedSourceRuns

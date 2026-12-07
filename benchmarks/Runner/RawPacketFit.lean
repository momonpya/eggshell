import Eggshell.Retrieval.Handoff
import benchmarks.Runner.RequiredDelivery

namespace Eggshell.Research.RawPacketFit
open Lean Synapses Extraction

private structure Image where
  doc : Document
  bytes : Array Char
  identity : Original

private def frame (img : Image) (spans : Array Range) : Except String String := do
  let mut fragments := #[]
  for r in compactRanges spans do
    unless r.valid && r.subject == .original img.identity && r.last ≤ img.bytes.size do
      throw "foreign original range"
    let f := r.first-1
    let part : Plugin.DeliveryFragment := {first := f, original := String.ofList (img.bytes.extract f r.last).toList}
    fragments := fragments.push (part.render true)
  return "\nWORK GRAPH " ++ img.doc.owner ++ "\n  GROUNDED OUTCOME\n" ++ "\n".intercalate fragments.toList ++ "\n  TRACE\n"

private structure Plan where
  chars : Nat
  owners : List Nat

def renderOriginals (docs : Array Document) (selected : Std.HashMap String (Array Range)) : Except String String := do
  let mut body := ""
  for (owner,spans) in selected.toArray.qsort (fun a b => a.1 < b.1) do
    let some doc := docs.find? (fun d => d.native && d.owner == owner) | throw "foreign original owner"
    let some raw := doc.source | throw "original payload missing"
    let img := ⟨doc,raw.toList.toArray,ObservationContext.originalSubject doc.work raw⟩
    body := body ++ (← frame img spans)
  return body

private def checked (text : String) (docs : Array Document) (reads : Array Read)
    (targets : Array (Nat × RequiredDelivery.Frozen)) : Json := Id.run do
  let shown := presented text docs reads
  let spans := shown.ranges ++ (reads.filter (fun row => shown.coversBinding row.binding)).map (·.source)
  return Json.mkObj [("chars",toJson text.length),("bytes",toJson text.utf8ByteSize),
    ("bodySha256",toJson (Sha256.hex text.toUTF8)),("coverage",toJson (targets.map fun (n,frozen) =>
      Json.mkObj [("topic",toJson n),("result",toJson (RequiredDelivery.assess frozen spans))]))]

/-- Diagnostic packing only. The frozen units are supplied to this oracle.
The minimum is over full originals that individually witness a frozen alternative.
The joint material is identical for all questions in the cohort. -/
def audit (docs : Array Document) (reads : Array Read) (cohort : Array (Nat × RequiredDelivery.Frozen)) : IO Json := do
  let images := docs.filterMap fun doc => do
    guard doc.native
    let raw ← doc.source
    return (⟨doc,raw.toList.toArray,ObservationContext.originalSubject doc.work raw⟩ : Image)
  let units := cohort.flatMap (·.2.units)
  let mut plans : Std.HashMap Nat Plan := {(0,⟨0,[]⟩)}
  let mut records := #[]
  let mut bestSpans : Std.HashMap Nat (Array Range) := {}
  let mut shortest : Std.HashMap Nat (Nat × Range) := {}
  for i in [:images.size] do
    let some img := images[i]? | throw (IO.userError "missing native observation")
    let mut mask := 0
    for j in [:units.size] do
      let some unit := units[j]? | continue
      for r in unit.alternatives do
        if r.subject != .original img.identity then continue
        mask := mask ||| (1 <<< j)
        if (shortest[j]?).all (fun (_,old) => r.last-r.first < old.last-old.first) then
          shortest := shortest.insert j (i,r)
    if mask == 0 then continue
    let rawText ← IO.ofExcept (frame img #[Range.original img.identity 0 img.bytes.size])
    let cost := rawText.length
    records := records.push (Json.mkObj [("owner",toJson img.doc.owner),("mask",toJson mask),("chars",toJson cost)])
    for (before,plan) in plans.toArray do
      let next := before ||| mask
      let total := plan.chars+cost
      if (plans[next]?).all (total < ·.chars) then plans := plans.insert next ⟨total,i::plan.owners⟩
  let some best := plans[(1 <<< units.size)-1]? | throw (IO.userError "no full native alternative for one or more frozen units")
  let mut full := ""
  for i in best.owners.reverse do
    let some img := images[i]? | throw (IO.userError "missing original")
    full := full ++ (← IO.ofExcept (frame img #[Range.original img.identity 0 img.bytes.size]))
  unless full.length == best.chars do throw (IO.userError "whole-record cost differs from rendering")
  for (_, (i,r)) in shortest do bestSpans := bestSpans.insert i ((bestSpans.getD i #[]).push r)
  let mut compact := ""
  for (i,rs) in bestSpans.toArray.qsort (fun a b => a.1 < b.1) do
    let some img := images[i]? | throw (IO.userError "missing original")
    compact := compact ++ (← IO.ofExcept (frame img rs))
  return Json.mkObj [("units",toJson units.size),("records",Json.arr records),("fullOwners",toJson best.owners.length),
    ("whole",checked full docs reads cohort),("spans",checked compact docs reads cohort)]

end Eggshell.Research.RawPacketFit

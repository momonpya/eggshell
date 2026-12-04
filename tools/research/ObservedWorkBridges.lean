import tools.research.QuestionWorkEvidence
import Eggshell.SynapseUsage

namespace Eggshell.Research.ObservedWorkBridges
open Synapses Synapses.Extraction QuestionWorkEvidence

private abbrev Neighbors := Std.HashMap Occurrence (Std.HashSet Occurrence)

structure Prepared (database : String) where
  witnesses : Array (Witness database)
  private forward : Neighbors
  private reverse : Neighbors

/-- Incidence is attached to observed invocations. Shared text, the same file
name, and equivalent Work do not merge distinct occurrences into a path. -/
def prepare (witnesses : Array (Witness database)) : Prepared database := Id.run do
  let mut forward : Neighbors := {}
  let mut reverse : Neighbors := {}
  for w in witnesses do
    let a := w.edge.producer
    let b := w.edge.consumer
    forward := forward.insert a ((forward.getD a {}).insert b)
    reverse := reverse.insert b ((reverse.getD b {}).insert a)
  return ⟨witnesses,forward,reverse⟩

private def distances (adjacent : Neighbors) (seeds : Std.HashSet Occurrence) (limit : Nat) :
    Std.HashMap Occurrence Nat := Id.run do
  let mut queue := seeds.toArray
  let mut found := queue.foldl (fun (dist : Std.HashMap Occurrence Nat) event => dist.insert event 0) {}
  let mut depth := 0
  repeat
    if queue.isEmpty || depth ≥ limit then break
    depth := depth+1
    let mut next := #[]
    for event in queue do
      for neighbor in adjacent.getD event {} do
        if found.contains neighbor then continue
        next := next.push neighbor
        found := found.insert neighbor depth
    queue := next
  return found

structure Seeds where
  visibleInputs : Std.HashSet Occurrence
  visibleResults : Std.HashSet Occurrence

/-- The forward traversal starts *after* a literal consumption with a whole
verified input span present. The reverse traversal starts at an occurrence
whose own output has a verified presented span. -/
def Prepared.seeds (graph : Prepared database) (shown : Presentation) : Seeds := Id.run do
  let mut inputs := {}
  let mut results := {}
  let owners := Std.HashSet.ofArray (shown.bindings.map fun (owner,_,_) => owner)
  for w in graph.witnesses do
    if shown.coversBinding w.condition.binding then
      inputs := inputs.insert w.edge.consumer
    if owners.contains w.consumer.owner && !shown.uncertainOwners.contains w.consumer.owner then
      results := results.insert w.edge.consumer
  return ⟨inputs,results⟩

structure Cut (database : String) where
  forward : Array (Witness database) := #[]
  backward : Array (Witness database) := #[]
  bridge : Array (Witness database) := #[]
  newForward : Nat := 0
  newBackward : Nat := 0

/-- Each proposed bridge lies between two visible observations along the
directions of the checked incidences. A single-sided reach is a control. -/
def Prepared.cut (graph : Prepared database) (seeds : Seeds) (limit : Nat) : Cut database := Id.run do
  let after := distances graph.forward seeds.visibleInputs limit
  let before := distances graph.reverse seeds.visibleResults limit
  let mut selected : Cut database := {
    newForward := after.size-seeds.visibleInputs.size
    newBackward := before.size-seeds.visibleResults.size}
  for w in graph.witnesses do
    let left := after[w.edge.producer]?
    let right := before[w.edge.consumer]?
    if left.any (· < limit) then selected := {selected with forward := selected.forward.push w}
    if right.any (· < limit) then selected := {selected with backward := selected.backward.push w}
    if let (some l,some r) := (left,right) then
      if l+1+r ≤ limit then selected := {selected with bridge := selected.bridge.push w}
  return selected

/-- Output is a literal fragment of the witnessed producer rather than a
copy of a previously generated answer. -/
def supplements (witnesses : Array (Witness database)) (shown : Presentation) : Array Part :=
  (hashDistinct ((witnesses.map (·.conditionPart)).toList.filter
    (fun part => !shown.coversBinding part.binding))).toArray

theorem supplement_has_witness (witnesses : Array (Witness database)) (shown : Presentation)
    (part : Part) (found : part ∈ supplements witnesses shown) :
    ∃ w ∈ witnesses, w.conditionPart = part ∧ w.producer.source = some w.condition.raw := by
  simp only [supplements, List.mem_toArray, HashDistinct.mem,
    List.mem_filter, Array.mem_toList_iff, Array.mem_map] at found
  obtain ⟨⟨w, member, same⟩, _⟩ := found
  exact ⟨w,member,same,w.condition.original⟩

end Eggshell.Research.ObservedWorkBridges

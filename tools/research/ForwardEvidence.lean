module

public import Eggshell.Synapses

@[expose] public section

namespace Eggshell.Research.ForwardEvidence
open Eggshell.Synapses

/-- Two independent nominations meet at a recorded tool invocation. Physical
rows can be shared by multiple occurrences; an occurrence is never merged
with another operation. The publisher supplies facts from one pinned DB. -/
structure Index where
  database : String
  consumers : Std.HashMap Range (Std.HashSet Occurrence) := {}
  citations : Std.HashMap Claim (Std.HashMap Occurrence (Std.HashSet Range)) := {}

def insertMember [BEq α] [Hashable α] [BEq β] [Hashable β]
    (table : Std.HashMap α (Std.HashSet β)) (key : α) (item : β) :=
  table.insert key ((table[key]?.getD {}).insert item)

/-- Delta insertion stores each incidence separately. A popular input never
materializes a cross product of downstream observations and citations. -/
def Index.add (index : Index) (fact : Fact) : Index :=
  match fact with
  | .consumed edge =>
    if edge.valid then
      {index with consumers := edge.rows.foldl (fun table row =>
        insertMember table row edge.consumer) index.consumers}
    else index
  | .supports support =>
    if support.valid && support.claim.database == index.database &&
        support.read.binding.database == index.database then
      let cited := index.citations[support.claim]?.getD {}
      let updated := insertMember cited support.read.occurrence support.source
      {index with citations := index.citations.insert support.claim updated}
    else index
  | _ => index

def Index.extend (index : Index) (facts : List Fact) : Index := facts.foldl Index.add index

theorem extend_append (index : Index) (previous delta : List Fact) :
    index.extend (previous ++ delta) = (index.extend previous).extend delta := by
  simp [Index.extend]

/-- An immutable, question-local intersection. Only ranges already attributed
to the nominated claim in the same occurrence can enter the result. -/
def Index.targets (index : Index) (sources : Array Range) (claim : Claim) : Std.HashSet Range := Id.run do
  if claim.database != index.database then return {}
  let some citations := index.citations[claim]? | return {}
  let mut targets : Std.HashSet Range := {}
  let mut seen : Std.HashSet Occurrence := {}
  for source in sources do
    let some consumers := index.consumers[source]? | continue
    -- Either side can have extreme fan-out. Visit the smaller key set.
    if consumers.size ≤ citations.size then
      for event in consumers do
        if seen.contains event then continue
        if let some ranges := citations[event]? then
          seen := seen.insert event
          targets := targets.union ranges
    else
      for (event, ranges) in citations do
        if !seen.contains event && consumers.contains event then
          seen := seen.insert event
          targets := targets.union ranges
  return targets

theorem different_database (index : Index) (sources : Array Range) (claim : Claim)
    (different : claim.database ≠ index.database) : index.targets sources claim = {} := by
  simp [Index.targets, different]

end Eggshell.Research.ForwardEvidence

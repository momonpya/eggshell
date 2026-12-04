import Eggshell.CanonicalSourceCache

namespace Eggshell.Research.ObservedReadRefinement
open Synapses Synapses.CanonicalSource

/-- A contiguous source interval of one actual execution, with only that
execution's original provenance retained in the rows. -/
structure Extent where
  time : Provenance.Checked
  owner : String
  work : String
  source : Range
  rows : Array StoredRow
  valid : source.valid = true
  complete : rows.map (·.key.line) = (Array.range (source.last+1-source.first)).map (source.first+·)

private abbrev Observation := StoredRow × Origin

private def extent? (time : Provenance.Checked) (doc : Extraction.Document)
    (run : Array Observation) : Option Extent := do
  let first ← run[0]?
  let last ← run.back?
  let source : Range := ⟨first.1.key.file,first.1.key.line,last.1.key.line⟩
  let rows := run.map fun (row,origin) => {row with origins := #[origin]}
  if valid : source.valid = true then
    if complete : rows.map (·.key.line) = (Array.range (source.last+1-source.first)).map (source.first+·) then
      some ⟨time,doc.owner,doc.work,source,rows,valid,complete⟩
    else none
  else none

/-- Project the already checked canonical rows onto actual occurrences. A
new extent cannot jump a line hole, a raw output gap, or a file boundary. -/
def extents (source : DB.PageMap.Snapshot) (registry : Registry) : IO (Array Extent) := do
  let byOccurrence := registry.unorderedRows.foldl
    (fun (table : Std.HashMap Occurrence (Array Observation)) row =>
      row.origins.foldl (fun found origin =>
        found.insert origin.occurrence ((found.getD origin.occurrence #[]).push (row,origin))) table) {}
  let reader ← Persistence.Store.NodeReader.new source
  let mut documents : Std.HashMap Nat Extraction.Document := {}
  let mut output := #[]
  for saved in ← Provenance.records source do
    let some time := saved.origin.check? | continue
    let some rows := byOccurrence[saved.origin.occurrence]? | continue
    if (← source.get (Persistence.Store.key "member" saved.origin.owner)).isNone then continue
    let doc ← match documents[saved.origin.owner]? with
      | some old => pure old
      | none => Provenance.checkedDocument reader saved.origin
    documents := documents.insert saved.origin.owner doc
    unless doc.occurrences.contains saved.origin.occurrence && rows.all (fun (_,origin) =>
      origin.binding.database == source.head.identity && origin.binding.owner == doc.owner &&
        origin.binding.work == doc.work && origin.binding.valid) do
      throw (IO.userError "source extent has foreign native provenance")
    let ordered := rows.qsort (fun a b => a.2.binding.first < b.2.binding.first)
    let mut run := #[]
    for item@(row,origin) in ordered do
      if let some (previous,old) := run.back? then
        if previous.key.file != row.key.file || previous.key.line+1 != row.key.line ||
            old.binding.limit != origin.binding.first then
          if let some extent := extent? time doc run then output := output.push extent
          run := #[]
      run := run.push item
    if let some extent := extent? time doc run then output := output.push extent
  return output

/-- A later observation of a strict subrange carries a narrower advisory
cue. This records a property of the trace, without claiming causal use. -/
structure Refinement where
  wider : Extent
  narrower : Extent
  sameGroup : wider.time.origin.group = narrower.time.origin.group
  ordered : wider.time.origin.finished < narrower.time.origin.started
  distinctWork : wider.work ≠ narrower.work
  contained : wider.source.contains narrower.source = true
  proper : wider.source.first < narrower.source.first ∨ narrower.source.last < wider.source.last

def refine? (wider narrower : Extent) : Option Refinement :=
  if group : wider.time.origin.group = narrower.time.origin.group then
    if ordered : wider.time.origin.finished < narrower.time.origin.started then
      if work : wider.work ≠ narrower.work then
        if contained : wider.source.contains narrower.source = true then
          if proper : wider.source.first < narrower.source.first ∨ narrower.source.last < wider.source.last then
            some ⟨wider,narrower,group,ordered,work,contained,proper⟩
          else none
        else none
      else none
    else none
  else none

theorem Refinement.same_subject (link : Refinement) : link.wider.source.subject = link.narrower.source.subject := by
  have checked := link.contained
  simp only [Range.contains, Bool.and_eq_true, beq_iff_eq] at checked
  exact checked.1.1

/-- Group by file fingerprint and native clock/turn before checking possible
refinements. This is an archival constructor, performed outside the hook. -/
def catalogue (extents : Array Extent) : Array Refinement := Id.run do
  let groups := extents.foldl (fun (table : Std.HashMap (String × Subject) (Array Extent)) span =>
    let key := (span.time.origin.group,span.source.subject)
    table.insert key ((table.getD key #[]).push span)) {}
  let mut output := #[]
  for (_,spans) in groups do
    let ordered := spans.qsort (fun a b =>
      a.time.origin.started < b.time.origin.started ||
      (a.time.origin.started == b.time.origin.started && a.source.first < b.source.first))
    for i in [:ordered.size] do
      let some narrower := ordered[i]? | continue
      for prior in ordered.extract 0 i do
        if let some link := refine? prior narrower then output := output.push link
  return output

end Eggshell.Research.ObservedReadRefinement

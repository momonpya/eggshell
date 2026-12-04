module
public import Eggshell.CanonicalSourceCache

@[expose] public section

namespace Eggshell.Research.ObservedReadRefinement
open Lean DB Synapses Synapses.CanonicalSource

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

abbrev OccurrenceRow := StoredRow × Origin

def extent? (time : Provenance.Checked) (doc : Extraction.Document)
    (run : Array OccurrenceRow) : Option Extent := do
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
    (fun (table : Std.HashMap Occurrence (Array OccurrenceRow)) row =>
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

/-- Only the source address and the exact execution identity cross the
prepared boundary. Text and original bindings belong to the canonical rows. -/
structure Pointer where
  range : Range
  occurrence : Occurrence
  work : String
  deriving FromJson, ToJson, DecidableEq, BEq, ReflBEq, LawfulBEq, Hashable

def directory (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO System.FilePath := do
  return (← Sidecar.locate source storage).directory / "read-refinements" /
    (source.head.root.map (·.checksum)).getD "empty"

def authority (source : PageMap.Snapshot) := "read-refinements:" ++ source.head.identity

def implementationDigest := Sha256.hex (include_str "ObservedReadRefinement.lean").toUTF8

def manifest (source : PageMap.Snapshot) (canonical : Cache.Manifest) : ByteArray :=
  (toJson (source.head,canonical.payload,implementationDigest)).compress.toUTF8

def openAt? (source : PageMap.Snapshot) (canonical : Cache.Manifest) (storage : Sidecar.Storage) :
    IO (Option PageMap.Snapshot) := do
  let some index ← PageMap.open? (← directory source storage) | return none
  if index.head.authority == authority source && (← index.get "source") == some (manifest source canonical) then
    return some index
  return none

/-- Archived chronology is handled at preparation. The point index stores
one address per narrower observation, even with multiple earlier reads. -/
def prepare (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO Json := do
  let some pinned ← Cache.pinShared? source | throw (IO.userError "refinements require ready canonical rows")
  if (← openAt? source pinned.metadata storage).isSome then return Json.mkObj [("ready",toJson true)]
  let materialized ← pinned.materialize
  let runs ← extents source materialized.registry
  let links := catalogue runs
  let grouped := links.foldl (fun (table : Std.HashMap String (Std.HashSet Pointer)) link =>
    let owner := link.narrower.owner
    let pointer : Pointer := ⟨link.narrower.source,link.narrower.time.origin.occurrence,link.narrower.work⟩
    table.insert owner ((table.getD owner {}).insert pointer)) {}
  let path ← directory source storage
  let index ← match ← PageMap.open? path with
    | some old => pure old
    | none => PageMap.create path (authority source)
  unless index.head.authority == authority source do throw (IO.userError "foreign refinement index")
  let _ ← PageMap.withWriter index fun writer => do
    for (owner,values) in grouped do
      let ordered := values.toArray.qsort (fun a b => (toJson a).compress < (toJson b).compress)
      Persistence.Store.putChunks writer ("owner:" ++ owner) 0 (toJson ordered).compress.toUTF8
    writer.put "source" (some (manifest source pinned.metadata))
  return Json.mkObj [("ready",toJson true),("groups",toJson grouped.size),("links",toJson links.size),
    ("pointers",toJson (grouped.fold (fun count _ pointers => count+pointers.size) 0))]

def lookup (index : PageMap.Snapshot) (owner : String) : IO (Array Pointer) := do
  let tag := "owner:" ++ owner
  let key := Persistence.Store.key tag 0
  let some size ← index.get key | return #[]
  unless (← IO.ofExcept (Persistence.Store.payloadSize (some size))) ≤ 1048576 do
    return #[]
  let bytes ← Persistence.Store.readChunks index (fun next => if next == key then pure (some size) else index.get next) tag 0
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid refinement address encoding")
  IO.ofExcept (Json.parse text >>= fromJson?)

/-- At selection, a hydrated offer must have every original line and the
stored occurrence must witness each one in the same project. -/
structure Offer where
  range : Range
  priority : Nat
  rows : Array StoredRow
  complete : rows.map (·.key.line) = (Array.range (range.last+1-range.first)).map (range.first+·)

def offer? (database owner : String) (priority : Nat) (pointer : Pointer) (rows : Array StoredRow) : Option Offer := do
  guard (pointer.range.valid && pointer.occurrence.valid)
  let rows := rows.filterMap fun row => do
    guard (pointer.range.contains ⟨row.key.file,row.key.line,row.key.line⟩)
    let origins := row.origins.filter fun origin => origin.occurrence == pointer.occurrence &&
      origin.binding.database == database && origin.binding.owner == owner && origin.binding.work == pointer.work &&
      origin.binding.valid
    guard (!origins.isEmpty)
    return {row with origins}
  if complete : rows.map (·.key.line) = (Array.range (pointer.range.last+1-pointer.range.first)).map (pointer.range.first+·) then
    some ⟨pointer.range,priority,rows,complete⟩
  else none

end Eggshell.Research.ObservedReadRefinement

module
public import Eggshell.CanonicalSourceRows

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

/-- Project checked canonical rows onto original occurrences by point lookup.
This only reads intervals whose file rows belong to the publication plan. -/
def readExtents (source : PageMap.Snapshot) (atRoot : Provenance.State)
    (rows : Array StoredRow) : IO (Array Extent) := do
  let byOccurrence := rows.foldl
    (fun (table : Std.HashMap Occurrence (Array OccurrenceRow)) row =>
      row.origins.foldl (fun found origin =>
        found.insert origin.occurrence ((found.getD origin.occurrence #[]).push (row,origin))) table) {}
  let reader ← Persistence.Store.NodeReader.new source
  let mut documents : Std.HashMap Nat Extraction.Document := {}
  let mut output := #[]
  for (occurrence,rows) in byOccurrence do
    let some time ← Provenance.checkedAt? source atRoot occurrence | continue
    if (← source.get (Persistence.Store.key "member" time.origin.owner)).isNone then continue
    let doc ← match documents[time.origin.owner]? with
      | some old => pure old
      | none => Provenance.checkedDocument reader time.origin
    documents := documents.insert time.origin.owner doc
    unless doc.occurrences.contains occurrence && rows.all (fun (_,origin) =>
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

def extents (source : PageMap.Snapshot) (registry : Registry) : IO (Array Extent) := do
  readExtents source (← Provenance.state source) registry.unorderedRows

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

def orderedGroups (extents : Array Extent) : Array (Array Extent) :=
  let groups := extents.foldl (fun (table : Std.HashMap (String × Subject) (Array Extent)) span =>
    let key := (span.time.origin.group,span.source.subject)
    table.insert key ((table.getD key #[]).push span)) {}
  groups.toArray.map fun (_,spans) => spans.qsort (fun a b =>
    a.time.origin.started < b.time.origin.started ||
    (a.time.origin.started == b.time.origin.started && a.source.first < b.source.first))

/-- The archival oracle retains all witness pairs for independent audits. -/
def catalogue (extents : Array Extent) : Array Refinement := Id.run do
  let mut output := #[]
  for ordered in orderedGroups extents do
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

def fileStem (space : String) (file : File) :=
  space ++ ":read-refinement:" ++ Index.contentKey file

def postingKey (space : String) (file : File) (owner : String) :=
  fileStem space file ++ ":" ++ Index.contentKey owner

def bodyTag (space name : String) := space ++ ":refinement-body:" ++ Index.contentKey name

def postings (space : String) (extents : Array Extent) :
    Std.HashMap String (Std.HashSet Pointer) := Id.run do
  let mut output : Std.HashMap String (Std.HashSet Pointer) := {}
  for ordered in orderedGroups extents do
    for i in [:ordered.size] do
      let some span := ordered[i]? | continue
      let some file := span.source.file? | continue
      let witnessed : Bool := Id.run do
        for j in [:i] do
          if ordered[j]?.any (fun prior => (refine? prior span).isSome) then return true
        return false
      unless witnessed do continue
      let name := postingKey space file span.owner
      output := output.insert name ((output.getD name {}).insert
        ⟨span.source,span.time.origin.occurrence,span.work⟩)
  return output

def writePosting (writer : PageMap.Writer) (space name : String)
    (previous : Option (Blocks.Reader × ByteArray)) (pointers : Std.HashSet Pointer) : IO Unit := do
  let tag := bodyTag space name
  let bytes := if pointers.isEmpty then ByteArray.empty else
    let tokens := pointers.toArray.map fun pointer => (toJson pointer).compress
    ("[" ++ String.intercalate "," (tokens.qsort (· < ·)).toList ++ "]").toUTF8
  let checksum := (Sha256.hex bytes).toUTF8
  let mut previousChunks := 0
  if let some (prior,digest) := previous then
    let size ← IO.ofExcept (Persistence.Store.payloadSize (← prior.snapshot.get (Persistence.Store.key tag 0)))
    if checksum == digest && (← Persistence.Store.chunksEqual prior.snapshot prior.snapshot.get tag 0 bytes) then
      return
    previousChunks := (size+4095)/4096
  if bytes.isEmpty then
    writer.put name none
    writer.put (Persistence.Store.key tag 0) none
  else
    Persistence.Store.putChunks writer tag 0 bytes
    writer.put name (some checksum)
  for chunk in [(bytes.size+4095)/4096:previousChunks] do
    writer.put (Persistence.Store.key (Persistence.Store.key tag 0) chunk) none

/-- Install only replacement postings for affected file fingerprints.
The original source rows and pointers share one immutable block root. -/
def stage (writer : PageMap.Writer) (space : String) (extents : Array Extent)
    (delta : Option (Blocks.Reader × Std.HashSet File)) : IO Unit := do
  let mut next := postings space extents
  if let some (prior,files) := delta then
    for file in files do
      for (name,digest) in ← Rows.headers prior (fileStem space file) do
        writePosting writer space name (some (prior,digest)) (next.getD name {})
        next := next.erase name
  for (name,pointers) in next do
    writePosting writer space name none pointers

def lookup (reader : Blocks.Reader) (file : File) (owner : String) : IO (Array Pointer) := do
  let name := postingKey reader.space file owner
  let some digest ← reader.snapshot.get name | return #[]
  let tag := bodyTag reader.space name
  let key := Persistence.Store.key tag 0
  let some size ← reader.snapshot.get key | throw (IO.userError "missing read refinement body")
  unless (← IO.ofExcept (Persistence.Store.payloadSize (some size))) ≤ 1048576 do
    return #[]
  let bytes ← Persistence.Store.readChunks reader.snapshot
    (fun next => if next == key then pure (some size) else reader.snapshot.get next) tag 0
  unless (Sha256.hex bytes).toUTF8 == digest do throw (IO.userError "read refinement digest mismatch")
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid refinement address encoding")
  let pointers ← IO.ofExcept (Json.parse text >>= fromJson? (α := Array Pointer))
  unless pointers.all (fun pointer => pointer.range.file? == some file) do
    throw (IO.userError "read refinement posting has another file fingerprint")
  return pointers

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

module
public import Eggshell.ObservedReferences

@[expose] public section
namespace Eggshell.Synapses.ObservedCallers
open Lean DB CanonicalSource

/-- Half-open character coordinates in the original Work/outcome search
text. The file coordinate in a Region is a separate display address. -/
structure SearchExtent where
  first : Nat
  limit : Nat
  deriving BEq, Hashable, ToJson, FromJson

def SearchExtent.overlaps (extent : SearchExtent) (slot : Nat) : Bool :=
  extent.first < extent.limit && slot*384 < extent.limit && extent.first < slot*384+512

theorem SearchExtent.checked_overlap (extent : SearchExtent) (slot : Nat)
    (checked : extent.overlaps slot = true) :
    extent.first < extent.limit ∧ slot*384 < extent.limit ∧ extent.first < slot*384+512 := by
  simpa [SearchExtent.overlaps, Bool.and_eq_true, and_assoc] using checked

structure Region where
  source : Range
  owner : String
  node : Nat
  searchExtent : Option SearchExtent := none
  deriving BEq, Hashable, ToJson, FromJson

def bucket (callee : String) : String := "observed-caller:" ++ Index.contentKey callee

def opensRegion (line : String) : Bool :=
  line.endsWith "{" && !line.startsWith "//" && !line.startsWith "/*" &&
    !line.startsWith "*" && !line.startsWith "#"

/-- Save original, bounded brace-delimited regions with at least two observed
calls. A closing row can also start the alternative of an if/else. -/
def originalSearchExtent (workChars : Nat) (rows : Array ObservedFileRuns.Row) : Option SearchExtent := do
  let first ← rows[0]?.bind (·.sources[0]?)
  let .original original := first.subject | none
  let mut lower := first.first
  let mut upper := first.last
  for row in rows do
    let #[span] := row.sources | none
    guard (span.valid && span.subject == .original original)
    lower := min lower span.first
    upper := max upper span.last
  return ⟨workChars + lower,workChars + 1 + upper⟩

def prepareRun (node : Nat) (rows : Array ObservedFileRuns.Row) (workChars : Nat := 0) :
    Array (String × Region) := Id.run do
  let mut openings : List (Nat × Nat) := []
  let mut result := #[]
  for (row,position) in rows.zipIdx do
    let text := row.code.trimAscii.toString
    if text.isEmpty then continue
    let level := Records.indentation row.code
    while let (start,indent) :: rest := openings do
      if indent < level then break
      openings := rest
      unless indent == level && text.startsWith "}" && position-start < 32 do continue
      let span := rows.extract start (position+1)
      let some first := span[0]? | continue
      unless span.zipIdx.all (fun (r,offset) => r.key.file == first.key.file &&
          r.owner == first.owner && r.key.line == first.key.line+offset && r.sources.size == 1) do continue
      let names := (span.toList.flatMap (ObservedCalls.callNames ∘ (·.code))).eraseDups
      unless names.length ≥ 2 do continue
      let region : Region := ⟨⟨.file first.key.file,first.key.line,row.key.line⟩,first.owner,node,
        originalSearchExtent workChars span⟩
      result := result ++ (names.map fun name => (name,region)).toArray
    if opensRegion text then openings := (position,level) :: openings
  return result

def prepare (node workChars : Nat) (runs : Array (Array ObservedFileRuns.Row)) : Array (String × Region) :=
  runs.flatMap (fun run => prepareRun node run workChars)

def lookup (table : PageMap.Snapshot) (callee : String) (deadline : Nat) : IO (Array Region) :=
  ObservedReferences.postings table (bucket callee) deadline fun owner region =>
    region.owner == owner && region.source.valid && region.source.file?.isSome &&
      region.source.last-region.source.first < 32

structure Cues where
  file : File
  callees : Std.HashSet String
  values : Std.HashSet String

def callableAt (row : StoredRow) (next : Option StoredRow) : Option String := do
  if let some name := ObservedDefinitions.header? row.code then return name
  let next ← next
  let text := row.code.trimAscii.toString
  guard (text.endsWith ")" && next.code.trimAscii.toString == "{" &&
    row.key.file == next.key.file && row.key.line+1 == next.key.line &&
    Records.indentation row.code == Records.indentation next.code)
  if let some name := ObservedDefinitions.headerName? row.code then return name
  let name ← (text.splitOn "(").head?
  guard ((ObservedCalls.callNames row.code).contains name)
  return name

def collectCues (rows : Array StoredRow) (valueAllowed : String → Bool) : Array Cues := Id.run do
  let byLine := Std.HashMap.ofArray (rows.map fun row => (row.key,row))
  let mut byFile : Std.HashMap File (Std.HashSet String × Std.HashSet String) := {}
  for row in rows do
    let (callees,values) := byFile.getD row.key.file ({},{})
    let nextKey : Key := ⟨row.key.file,row.key.line+1⟩
    let next := byLine[nextKey]?
    let callees := (callableAt row next).elim callees (callees.insert ·)
    let used := (ObservedReferences.valueUses row.code).filter valueAllowed
    byFile := byFile.insert row.key.file (callees,used.foldl (·.insert ·) values)
  return byFile.toArray.map fun (file,callees,values) => ⟨file,callees,values⟩

def Cues.eligible (cue : Cues) : Bool := cue.callees.size ≥ 2 && !cue.values.isEmpty

def cues (visible : Array StoredRow) : Array Cues :=
  let declarations := Std.HashSet.ofArray (visible.filterMap (ObservedReferences.namedValue? ∘ (·.code)))
  (collectCues visible declarations.contains).filter Cues.eligible

/-- Contributions from one original observation. Apply query admission
before combining contributions, preserving each distinct file image. -/
structure Anchor where
  file : File
  callees : Array String
  values : Array String
  deriving ToJson, FromJson

def anchorKey (owner : String) : String := "caller-anchors:" ++ owner

def prepareAnchors (runs : Array (Array ObservedFileRuns.Row)) : Array Anchor :=
  let rows := runs.flatten.map fun row => ({key := row.key,code := row.code,origins := #[]} : StoredRow)
  (collectCues rows (fun _ => true)).filterMap fun cue =>
    if cue.callees.isEmpty && cue.values.isEmpty then none
    else some ⟨cue.file,cue.callees.toArray.qsortOrd,cue.values.toArray.qsortOrd⟩

def mergeAnchors (anchors : Array Anchor) : Array Cues := Id.run do
  let mut merged : Std.HashMap File Cues := {}
  for anchor in anchors do
    let prior := merged.getD anchor.file ⟨anchor.file,{},{}⟩
    merged := merged.insert anchor.file {
      prior with
      callees := anchor.callees.foldl (·.insert ·) prior.callees
      values := anchor.values.foldl (·.insert ·) prior.values }
  return merged.toArray.map Prod.snd |>.filter Cues.eligible

def corroborated (cue : Cues) (file : File) (calls values : Std.HashSet String) : Bool :=
  cue.file.relative != file.relative && 2 ≤ (calls.filter cue.callees.contains).size &&
    values.any cue.values.contains

theorem corroborated_has_independent_anchors (cue : Cues) (file : File)
    (calls values : Std.HashSet String) (accepted : corroborated cue file calls values = true) :
    2 ≤ (calls.filter cue.callees.contains).size ∧ values.any cue.values.contains = true := by
  simp only [corroborated, Bool.and_eq_true, decide_eq_true_eq] at accepted
  exact ⟨accepted.1.2,accepted.2⟩

def supportingValues (anchors : Array Cues) (file : File) (rows : Array StoredRow) : Std.HashSet String :=
  let calls := Std.HashSet.ofArray (rows.flatMap (fun row => (ObservedCalls.callNames row.code).toArray))
  let values := Std.HashSet.ofArray (rows.flatMap (fun row => (ObservedReferences.valueUses row.code).toArray))
  anchors.foldl (fun found cue =>
    if corroborated cue file calls values then
      values.fold (fun found value => if cue.values.contains value then found.insert value else found) found
    else found) {}

def supported (anchors : Array Cues) (file : File) (rows : Array StoredRow) : Bool :=
  !(supportingValues anchors file rows).isEmpty

end Eggshell.Synapses.ObservedCallers

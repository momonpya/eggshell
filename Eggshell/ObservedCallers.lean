module
public import Eggshell.ObservedReferences

@[expose] public section
namespace Eggshell.Synapses.ObservedCallers
open Lean DB CanonicalSource

structure Region where
  source : Range
  owner : String
  node : Nat
  deriving BEq, Hashable, ToJson, FromJson

def bucket (callee : String) : String := "observed-caller:" ++ Index.contentKey callee

def opensRegion (line : String) : Bool :=
  line.endsWith "{" && !line.startsWith "//" && !line.startsWith "/*" &&
    !line.startsWith "*" && !line.startsWith "#"

/-- Save original, bounded brace-delimited regions with at least two observed
calls. A closing row can also start the alternative of an if/else. -/
def prepareRun (node : Nat) (rows : Array ObservedFileRuns.Row) : Array (String × Region) := Id.run do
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
      let region : Region := ⟨⟨.file first.key.file,first.key.line,row.key.line⟩,first.owner,node⟩
      result := result ++ (names.map fun name => (name,region)).toArray
    if opensRegion text then openings := (position,level) :: openings
  return result

def prepare (node : Nat) (runs : Array (Array ObservedFileRuns.Row)) : Array (String × Region) :=
  runs.flatMap (prepareRun node)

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

/-- A candidate can combine only declaration and value evidence already
delivered from this project. Keep the anchor sources separate by file image. -/
def cues (visible : Array StoredRow) : Array Cues := Id.run do
  let printed := Std.HashMap.ofArray (visible.map fun row => (row.key,row))
  let declarations := Std.HashSet.ofArray (visible.filterMap (ObservedReferences.namedValue? ∘ (·.code)))
  let mut byFile : Std.HashMap File (Std.HashSet String × Std.HashSet String) := {}
  for row in visible do
    let (callees,values) := byFile.getD row.key.file ({},{})
    let nextKey : Key := ⟨row.key.file,row.key.line+1⟩
    let next := printed[nextKey]?
    let callees := (callableAt row next).elim callees (callees.insert ·)
    let used := (ObservedReferences.valueUses row.code).filter declarations.contains
    byFile := byFile.insert row.key.file (callees,used.foldl (·.insert ·) values)
  return byFile.toArray.filterMap fun (file,callees,values) =>
    if callees.size ≥ 2 && !values.isEmpty then some ⟨file,callees,values⟩ else none

def corroborated (cue : Cues) (file : File) (calls values : Std.HashSet String) : Bool :=
  cue.file.relative != file.relative && 2 ≤ (calls.filter cue.callees.contains).size &&
    values.any cue.values.contains

theorem corroborated_has_independent_anchors (cue : Cues) (file : File)
    (calls values : Std.HashSet String) (accepted : corroborated cue file calls values = true) :
    2 ≤ (calls.filter cue.callees.contains).size ∧ values.any cue.values.contains = true := by
  simp only [corroborated, Bool.and_eq_true, decide_eq_true_eq] at accepted
  exact ⟨accepted.1.2,accepted.2⟩

def supported (anchors : Array Cues) (file : File) (rows : Array StoredRow) : Bool :=
  let calls := Std.HashSet.ofArray (rows.flatMap (fun row => (ObservedCalls.callNames row.code).toArray))
  let values := Std.HashSet.ofArray (rows.flatMap (fun row => (ObservedReferences.valueUses row.code).toArray))
  anchors.any (fun cue => corroborated cue file calls values)

end Eggshell.Synapses.ObservedCallers

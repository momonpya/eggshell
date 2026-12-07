import Eggshell.Retrieval.Source.ObservedSourceImage
import Eggshell.Retrieval.Synapses.SynapseBuild
import benchmarks.Runner.RequiredDelivery

open Lean Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction

namespace Eggshell.Research.OriginalEvidence

structure Reference where
  name : String
  path : String
  first : Nat
  last : Nat
  deriving FromJson, ToJson

export Eggshell.Synapses.ObservedSourceImage (Image fingerprint image? load normalized)

/-- A literal match binds the real original-output interval. It makes no claim
that a shell command has certified file coordinates or that Work is reusable. -/
structure Witness (doc : Document) (image : Image) (expected : Array String) where
  read : Read
  native : doc.native = true
  dependency : doc.files.contains image.file = true
  raw : String
  original : doc.source = some raw
  observed : Array String
  literal : observed = expected
  source : read.source.subject = .original (ObservationContext.originalSubject doc.work raw)
  owner : read.binding.owner = doc.owner
  work : read.binding.work = doc.work
  valid : read.valid = true

theorem Witness.original_output (witness : Witness doc image expected) :
    ∃ original, witness.read.source.subject = .original original :=
  ⟨_,witness.source⟩

theorem Witness.exact_reference (witness : Witness doc image expected) :
    witness.observed = expected := witness.literal

def locate (database : String) (doc : Document) (image : Image)
    (expected : Array String) : Array (Witness doc image expected) := Id.run do
  if expected.isEmpty || !expected.any (fun line => !line.trimAscii.isEmpty) then return #[]
  if native : doc.native = true then
    if dependency : doc.files.contains image.file = true then
      let some prepared := ObservationContext.prepare? doc | return #[]
      let some occurrence := doc.occurrences[0]? | return #[]
      let mut found : Array (Witness doc image expected) := #[]
      let mut views := #[(prepared.lines,prepared.view.offsets)]
      if let some index := prepared.json then
        for leaf in index.leaves do
          if let some text := leaf.scalar.text then
            views := views.push (textLines text,leaf.scalar.offsets)
      for (lines,offsets) in views do
        for start in [:lines.size] do
          if start+expected.size > lines.size then break
          let observed := (lines.extract start (start+expected.size)).map normalized
          if literal : observed = expected then
            let some firstLine := lines[start]? | continue
            let some lastLine := lines[start+expected.size-1]? | continue
            let some first := offsets[firstLine.first]? | continue
            let some limit := offsets[lastLine.limit]? | continue
            if !(first < limit && limit ≤ prepared.raw.length) then continue
            if found.any (fun prior => prior.read.binding.first == first && prior.read.binding.limit == limit) then continue
            let read : Read := {
              occurrence := occurrence
              source := Range.original prepared.identity first limit
              binding := ⟨database,doc.owner,doc.work,first,limit⟩ }
            if valid : read.valid = true then
              found := found.push {
                read := read
                native := native
                dependency := dependency
                raw := prepared.raw
                original := prepared.original
                observed := observed
                literal := literal
                source := by simp only [read,Range.original]; rw [prepared.identityExact]
                owner := rfl
                work := rfl
                valid := valid }
      return found
    else return #[]
  else return #[]

structure Resolved where
  reads : Array Read
  requirements : Array RequiredDelivery.Requirement
  bindings : Array Json

/-- Resolve a survey reference against the bytes of its named checkout once.
Several saved file dependencies can legally have the same relative path. -/
private def referenceImage (workspace : System.FilePath) (path : String) : IO Image := do
  let bytes ← Eggshell.FileSystem.boundedBytes (workspace / path) (16*1024*1024)
  let file : File := ⟨path, fingerprint bytes, bytes.size⟩
  let some image := image? file bytes | throw (IO.userError s!"invalid reference image: {path}")
  return image

/-- Resolve all alternatives before opening a handoff. Unknown command syntax
cannot remove literal DB evidence from the denominator. No source bytes are
copied into a candidate, DB, index or delivery packet by this function. -/
def resolve (workspace : System.FilePath) (database : String)
    (docs : Array Document) (rows : Array Read) (required : Array Reference) : IO Resolved := do
  let mut images : Std.HashMap String Image := {}
  let mut result : Resolved := ⟨rows,#[],#[]⟩
  for item in required do
    unless safeRelative item.path && 0 < item.first && item.first ≤ item.last do
      throw (IO.userError "invalid original reference range")
    let image ← match images[item.path]? with
      | some known => pure known
      | none => do
        let loaded ← referenceImage workspace item.path
        images := images.insert item.path loaded
        pure loaded
    let file := image.file
    let lines := (image.text.splitOn "\n").toArray
    unless item.last ≤ lines.size do throw (IO.userError "reference extends beyond source file")
    let expected := lines.extract (item.first-1) item.last
    let mut alternatives := if rows.any (fun row => row.source.file? == some file)
      then #[Range.mk (.file file) item.first item.last] else #[]
    for doc in docs do
      for witness in locate database doc image expected do
        result := {result with
          reads := result.reads.push witness.read
          bindings := result.bindings.push (Json.mkObj [("name",toJson item.name),
            ("file",toJson file),("read",toJson witness.read),
            ("referenceFirst",toJson item.first),("referenceLast",toJson item.last)])}
        alternatives := alternatives.push witness.read.source
    result := {result with requirements := result.requirements.push ⟨item.name,alternatives⟩}
  return result

structure DisplayedOriginals where
  ranges : Array Range := #[]
  bindings : Array Json := #[]

def loadEvidence (snapshot : DB.PageMap.Snapshot) : IO (Array Document × Array Read) := do
  let reader ← Persistence.Store.NodeReader.new snapshot
  let mut documents := #[]
  let mut reads := #[]
  for entry in ← Build.entries snapshot do
    let doc ← Build.document reader entry.id
    documents := documents.push doc
    if let .ok rows := recordedRows snapshot.head.identity doc then reads := reads ++ rows
  return (documents,reads)

def groundedRanges (body : String) (documents : Array Document) (reads : Array Read) : Array Range :=
  let shown := presented body documents reads
  shown.ranges ++ (reads.filter (fun row => shown.coversBinding row.binding)).map (·.source)

def hasSpelling (spellings : Array SharedSpelling) (read : Read) (file : File)
    (number : Nat) (code : String) : Bool :=
  spellings.any fun spelling =>
    spelling.file == file && spelling.number == number && spelling.code == code &&
      spelling.origins.contains (read.binding.database,read.binding.owner,read.binding.work,read.occurrence)

theorem spelling_witness (spellings : Array SharedSpelling) (read : Read) (file : File)
    (number : Nat) (code : String) (found : hasSpelling spellings read file number code = true) :
    ∃ spelling ∈ spellings, spelling.file = file ∧ spelling.number = number ∧
      spelling.code = code ∧
      (read.binding.database,read.binding.owner,read.binding.work,read.occurrence) ∈ spelling.origins := by
  simpa only [hasSpelling,Array.any_eq_true',Bool.and_eq_true,beq_iff_eq,
    Array.contains_iff_mem,and_assoc] using found

/-- The reference is first matched against saved tool output at the exact frozen
character interval. Each printed row must then name that same occurrence. -/
def verifyBinding (database : String) (doc : Document) (image : Image) (first last : Nat)
    (read : Read) (spellings : Array SharedSpelling) : Option (Array Nat) := do
  let lines := (image.text.splitOn "\n").toArray
  guard (0 < first && first ≤ last && last ≤ lines.size)
  let expected := lines.extract (first-1) last
  guard ((locate database doc image expected).any (·.read == read))
  return expected.zipIdx.filterMap fun (code,offset) =>
    let number := first+offset
    if hasSpelling spellings read image.file number code then some number else none

/-- Recheck frozen original intervals using the saved observation and the
fingerprinted file image. Retrieval's derived indexes play no role. -/
def displayedOriginals (workspace : System.FilePath) (database : String) (docs : Array Document)
    (frozen : RequiredDelivery.Frozen) (bindings : Array Json) (body : String) : IO DisplayedOriginals := do
  let spellings := sharedSpellings body
  if spellings.isEmpty then return {}
  let mut images : Std.HashMap File Image := {}
  let mut result : DisplayedOriginals := {}
  for item in bindings do
    let name ← IO.ofExcept (item.getObjValAs? String "name")
    let file ← IO.ofExcept (item.getObjValAs? File "file")
    let first ← IO.ofExcept (item.getObjValAs? Nat "referenceFirst")
    let last ← IO.ofExcept (item.getObjValAs? Nat "referenceLast")
    let read ← IO.ofExcept (item.getObjValAs? Read "read")
    let bound := read.binding
    unless first > 0 && first ≤ last && read.valid && bound.database == database &&
        frozen.units.any (fun unit => unit.names.contains name && unit.alternatives.contains read.source) do
      continue
    let some doc := docs.find? (fun doc => doc.owner == bound.owner) | continue
    let image ← match images[file]? with
      | some image => pure image
      | none => do
        let image ← load workspace file
        images := images.insert file image
        pure image
    let verified := verifyBinding database doc image first last read spellings
    let shown := verified.getD #[]
    let printed := shown.size == last-first+1
    if printed then
      result := {result with ranges := result.ranges.push read.source}
    let missing := verified.map fun shown =>
      let shown := Std.HashSet.ofArray shown
      let lines := (image.text.splitOn "\n").toArray
      (lines.extract (first-1) last).zipIdx.filterMap fun (code, offset) =>
        let number := first+offset
        if shown.contains number then none else some (number,code.trimAscii.isEmpty)
    result := {result with bindings := result.bindings.push (Json.mkObj [
      ("name",toJson name),("owner",toJson bound.owner),("first",toJson first),
      ("last",toJson last),("displayedSharedRows",toJson shown),
      ("undisplayedWhitespaceRows",toJson (missing.map (·.filterMap fun (number, blank) =>
        if blank then some number else none))),
      ("undisplayedNonblankRows",toJson (missing.map (·.filterMap fun (number, blank) =>
        if blank then none else some number))),
      ("rawIntervalCovered",toJson verified.isSome),
      ("displayedOriginalInterval",toJson printed)])}
  return result

end Eggshell.Research.OriginalEvidence

import Eggshell.ObservedSourceImage
import Eggshell.ObservedOperationCache
import tools.research.RequiredDelivery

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

/-- Resolve all alternatives before opening a handoff. Unknown command syntax
cannot remove literal DB evidence from the denominator. No source bytes are
copied into a candidate, DB, index or delivery packet by this function. -/
def resolve (workspace : System.FilePath) (database : String)
    (docs : Array Document) (rows : Array Read) (required : Array Reference) : IO Resolved := do
  let mut images : Std.HashMap File Image := {}
  let mut result : Resolved := ⟨rows,#[],#[]⟩
  for item in required do
    unless safeRelative item.path && 0 < item.first && item.first ≤ item.last do
      throw (IO.userError "invalid original reference range")
    let files := rows.foldl (fun files row => match row.source.file? with
      | some file => if file.relative == item.path then files.insert file else files
      | none => files) ({} : Std.HashSet File)
    let mut alternatives := files.toArray.map (fun file => Range.mk (.file file) item.first item.last)
    for doc in docs do
      if !doc.native then continue
      for file in doc.files do
        if file.relative != item.path then continue
        let image ← match images[file]? with
          | some image => pure image
          | none => do
            let image ← load workspace file
            images := images.insert file image
            pure image
        let lines := (image.text.splitOn "\n").toArray
        unless item.last ≤ lines.size do throw (IO.userError "reference extends beyond source file")
        let expected := lines.extract (item.first-1) item.last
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

/-- Check shared source frames against the numbered rows of their saved
occurrences, including observations whose original output had no line
numbers. Only complete frozen original intervals count. -/
def displayedOriginals (source : DB.PageMap.Snapshot)
    (frozen : RequiredDelivery.Frozen) (bindings : Array Json) (body : String)
    (legacy : Option CanonicalSource.Registry := none) : IO (Option DisplayedOriginals) := do
  let published ← ObservedOperationCache.openAt? source .database
  let table ← match published with
    | some prepared => pure (some prepared.index)
    | none => ObservedLineIndex.openAt? source .database
  let some table := table | return none
  let spellings := sharedSpellings body
  let mut owners : Std.HashMap String (Array CanonicalSource.StoredRow) := {}
  let mut result : DisplayedOriginals := {}
  for item in bindings do
    let name ← IO.ofExcept (item.getObjValAs? String "name")
    let file ← IO.ofExcept (item.getObjValAs? File "file")
    let first ← IO.ofExcept (item.getObjValAs? Nat "referenceFirst")
    let last ← IO.ofExcept (item.getObjValAs? Nat "referenceLast")
    let read ← IO.ofExcept (item.getObjValAs? Read "read")
    let bound := read.binding
    unless first > 0 && first ≤ last && read.valid && bound.database == source.head.identity &&
        frozen.units.any (fun unit => unit.names.contains name && unit.alternatives.contains read.source) do
      continue
    unless owners.contains bound.owner do
      owners := owners.insert bound.owner (← ObservedLineIndex.readOwner table bound.database bound.owner)
    let rows := owners.getD bound.owner #[]
    let mut observed := 0
    let mut canonical := 0
    let mut shown := #[]
    let mut ranges := #[]
    let mut printedRanges := #[]
    for number in [first:last+1] do
      let key : CanonicalSource.Key := ⟨file,number⟩
      if legacy.any (·.atoms.contains key) then canonical := canonical + 1
      let some row := rows.find? (·.key == key) | continue
      let accepted := row.origins.filter fun origin =>
        origin.occurrence == read.occurrence && origin.binding.database == bound.database &&
        origin.binding.owner == bound.owner && origin.binding.work == bound.work &&
        bound.first ≤ origin.binding.first && origin.binding.limit ≤ bound.limit
      if accepted.isEmpty then continue
      observed := observed + 1
      let extents := accepted.map fun origin =>
        Range.mk read.source.subject (origin.binding.first+1) origin.binding.limit
      ranges := ranges ++ extents
      if spellings.any (fun spelling => spelling.file == file && spelling.number == number &&
          spelling.code == row.code &&
          spelling.origins.contains (bound.database,bound.owner,bound.work,read.occurrence)) then
        shown := shown.push number
        printedRanges := printedRanges ++ extents
    let printed := shown.size == last-first+1 && covered read.source (compactRanges printedRanges)
    if printed then
      result := {result with ranges := result.ranges.push read.source}
    result := {result with bindings := result.bindings.push (Json.mkObj [
      ("name",toJson name),("owner",toJson bound.owner),("first",toJson first),
      ("last",toJson last),("oldIndexRows",toJson (legacy.map fun _ => canonical)),
      ("boundRows",toJson observed),("displayedSharedRows",toJson shown),
      ("rawIntervalCovered",toJson (covered read.source (compactRanges ranges))),
      ("displayedOriginalInterval",toJson printed)])}
  return some result

end Eggshell.Research.OriginalEvidence

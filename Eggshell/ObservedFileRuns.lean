module
public import Eggshell.ObservedSourceImage
public import Eggshell.CanonicalSource
@[expose] public section

namespace Eggshell.Synapses.ObservedFileRuns
open Lean System _root_.Eggshell.Synapses.Extraction CanonicalSource

structure Lines where
  text : Array String
  positions : Std.HashMap String (Option Nat)

def Lines.ofImage (image : ObservedSourceImage.Image) : Lines := Id.run do
  let text := (image.text.splitOn "\n").toArray
  let mut positions := {}
  for i in [:text.size] do
    let code := text[i]!
    if !code.trimAscii.isEmpty then
      positions := positions.insert code (if positions.contains code then none else some (i+1))
  return ⟨text,positions⟩

def readImage (workspace : FilePath) (file : File) : IO Lines := do
  let root ← IO.FS.realPath workspace
  let path ← IO.FS.realPath (workspace / file.relative)
  unless file.valid && path.toString.startsWith (root.toString ++ "/") do
    throw (IO.userError "source outside the immutable workspace")
  return .ofImage (← ObservedSourceImage.load root file)

/-- A native observation can supply complete bytes for one of its own recorded
dependencies. Paths in output and the current writer's checkout are immaterial. -/
def archivedImages (docs : Array Document) (missing : Std.HashSet File) :
    Std.HashMap File ObservedSourceImage.Image := Id.run do
  let mut found := {}
  for doc in docs do
    if !doc.native || doc.occurrences.isEmpty then continue
    let files := doc.files.filter fun f => missing.contains f && !found.contains f
    if files.isEmpty then continue
    let some raw := doc.source | continue
    let mut views := #[]
    if let .ok view := layout raw then views := views.push view.text
    if let some json := JsonScalars.prepare? raw then
      for leaf in json.leaves do
        if let some text := leaf.scalar.text then views := views.push text
    for text in views do
      let files := files.filter (·.bytes == text.utf8ByteSize)
      if files.isEmpty then continue
      let bytes := text.toUTF8
      for file in files do
        if found.contains file then continue
        if let some image := ObservedSourceImage.image? file bytes then
          found := found.insert file image
  return found

/-- An ambiguous line cannot independently locate a read, including a line
occurring in multiple dependencies of the same invocation. -/
def anchor (files : Array (File × Lines)) (code : String) : Option Key := Id.run do
  let mut hit := none
  for (file,lines) in files do
    if let some position := lines.positions[code]? then
      let some n := position | return none
      if hit.isSome then return none
      hit := some ⟨file,n⟩
  return hit

def extend (images : Std.HashMap File Lines) (prior : Option Key)
    (code : String) (forward : Bool) : Option Key := do
  let old ← prior
  let n := if forward then old.line+1 else old.line-1
  guard (n > 0)
  let lines ← images[old.file]?
  guard (lines.text[n-1]? == some code)
  return ⟨old.file,n⟩

structure Row where
  key : Key
  owner : String
  sources : Array Range
  code : String

abbrev Windows := Std.HashMap Subject (Array Range)

def collect (docs : Array Document) (registry : Option Registry) (workspace : FilePath) :
    IO (Array (Array Row) × Array String) := do
  let distinct := Std.HashSet.ofArray (docs.flatMap (·.files))
  let mut images : Std.HashMap File Lines := {}
  let mut missing : Std.HashSet File := {}
  for file in distinct do
    try images := images.insert file (← readImage workspace file)
    catch _ => missing := missing.insert file
  unless missing.isEmpty do
    for (file,image) in archivedImages docs missing do
      images := images.insert file (.ofImage image)
  let ids := Std.HashMap.ofList (docs.toList.filterMap fun d => d.source.map fun raw =>
    (d.owner,ObservationContext.originalSubject d.work raw))
  let mut result := #[]
  let mut skipped := #[]
  for doc in docs do
    if !doc.native || doc.files.isEmpty then continue
    let files := (Std.HashSet.ofArray doc.files).toArray
    let some references := files.mapM (fun f => images[f]?.map (f,·)) | skipped := skipped.push doc.owner; continue
    let some view := ObservationContext.prepare? doc | continue
    let mut views := #[(view.lines,view.view.offsets)]
    if let some json := view.json then
      for leaf in json.leaves do
        if let some text := leaf.scalar.text then views := views.push (textLines text,leaf.scalar.offsets)
    for (lines,offsets) in views do
      let codes := lines.map ObservedSourceImage.normalized
      let anchors := codes.map (anchor references)
      let mut right := Array.replicate lines.size (none : Option Key)
      let mut following := none
      for j in [:lines.size] do
        let i := lines.size-1-j
        following := anchors[i]! <|> extend images following codes[i]! false
        right := right.set! i following
      let mut previous := none
      let mut run : Array Row := #[]
      for i in [:lines.size] do
        previous := anchors[i]! <|> extend images previous codes[i]! true
        let fromRight := right[i]!
        let key := if previous.isSome && fromRight.isSome && previous != fromRight then none else previous <|> fromRight
        let backed := do
          let k ← key
          let outer ← ids[doc.owner]?
          let line ← lines[i]?
          let a ← offsets[line.first]?
          let b ← offsets[line.limit]?
          guard (a < b && b ≤ outer.chars)
          let original := Range.original outer a b
          let some registry := registry | return (⟨k,doc.owner,#[original],codes[i]!⟩ : Row)
          let atom ← registry.atoms[k]?
          guard (atom.code == codes[i]!)
          let other := atom.origins.toArray.filter (fun o => o.binding.work != doc.work)
          guard (!other.isEmpty)
          let sources ← other.mapM fun o => do
            let id ← ids[o.binding.owner]?
            guard (id.work == o.binding.work)
            return Range.original id o.binding.first o.binding.limit
          return (⟨k,doc.owner,#[original] ++ sources,codes[i]!⟩ : Row)
        if let some last := run.back? then
          unless backed.any (fun row => row.key.file == last.key.file && row.key.line == last.key.line+1) do
            result := result.push run
            run := #[]
        if let some row := backed then run := run.push row
      if !run.isEmpty then result := result.push run
  return (result,skipped)

def runs (docs : Array Document) (registry : Option Registry) (workspace : FilePath) :
    IO (Array (Array Row) × Nat) := do
  let (rows,missing) ← collect docs registry workspace
  return (rows,missing.size)

end Eggshell.Synapses.ObservedFileRuns

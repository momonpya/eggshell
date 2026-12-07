module
public import Eggshell.Retrieval.Source.OutputSourceClaims
public import Eggshell.Retrieval.Source.CanonicalSource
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
  let image ← ObservedSourceImage.loadText? root file
  return (image.map Lines.ofImage).getD ⟨#[],{}⟩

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

def Row.ofObservation {document : Document} {prepared : Prepared database document}
    (original : Original) (row : Observation prepared) : Row :=
  let binding := row.origin.binding
  ⟨row.key,document.owner,#[Range.original original binding.first binding.limit],row.code⟩

theorem Row.keeps_original_extent {document : Document} {prepared : Prepared database document}
    (original : Original) (row : Observation prepared) :
    (ofObservation original row).sources =
      #[Range.original original row.origin.binding.first row.origin.binding.limit] := rfl

def corroborate (registry : Option Registry) (ids : Std.HashMap String Original)
    (doc : Document) (row : Row) : Option Row := do
  let some registry := registry | return row
  let atom ← registry.atoms[row.key]?
  guard (atom.code == row.code)
  let other := atom.origins.toArray.filter (fun o => o.binding.work != doc.work)
  guard (!other.isEmpty)
  let sources ← other.mapM fun o => do
    let original ← ids[o.binding.owner]?
    guard (original.work == o.binding.work)
    return Range.original original o.binding.first o.binding.limit
  return {row with sources := row.sources ++ sources}

def appendRow (groups : Array (Array Row) × Array Row) (next : Option Row) :
    Array (Array Row) × Array Row := Id.run do
  let mut completed := groups.1
  let mut current := groups.2
  if let some last := current.back? then
    unless next.any (fun row => row.key.file == last.key.file && row.key.line == last.key.line+1) do
      completed := completed.push current
      current := #[]
  if let some row := next then current := current.push row
  return (completed,current)

/-- Reuse a saved, checked numbered read without opening a checkout. Each
line carries its own original scalar extent. A hole terminates the run. -/
def savedNumberedRuns (database : String) (doc : Document) (original : Original)
    (registry : Option Registry) (ids : Std.HashMap String Original) :
    Array (Array Row) × Bool := Id.run do
  let .ok prepared := CanonicalSource.prepare database doc | return (#[],false)
  let .ok decoded := decodeOutput (doc.source.getD "") | return (#[],false)
  let mut positions : Std.HashMap (Nat × Nat) (Fin prepared.rows.size) := {}
  for index in List.finRange prepared.rows.size do
    let binding := prepared.rows[index].binding
    let range := (binding.first,binding.limit)
    if positions.contains range then return (#[],false)
    positions := positions.insert range index
  let mut groups := (#[],#[])
  let mut complete := !decoded.lines.isEmpty
  for line in decoded.lines do
    let checked := do
      let first ← decoded.view.offsets[line.first]?
      let limit ← decoded.view.offsets[line.limit]?
      let index ← positions[(first,limit)]?
      CanonicalSource.observe? prepared index line.text
    complete := complete && checked.isSome
    groups := appendRow groups (checked.bind fun row =>
      corroborate registry ids doc (Row.ofObservation original row))
  let (completed,last) := groups
  return (if last.isEmpty then completed else completed.push last,complete)

def plainPlan (files : Array File) (segment : String) : Option Range := do
  let ["sed","-n",program,path] := ((← (shellWords segment).toOption).toList) | none
  guard (!path.toList.any (fun c => "$\x60*?{}~".contains c))
  let [file] := (files.filter (fun f => f.valid && (path == f.relative ||
    path.endsWith ("/" ++ f.relative)))).toList | none
  guard (program.endsWith "p")
  let bounds := (program.dropEnd 1).toString
  guard (bounds.toList.all (fun c => c.isDigit || c == ','))
  let (first,last) ← parseBounds (bounds.replace "," "-")
  guard (last ≤ file.bytes)
  return ⟨.file file,first,last⟩

structure PlainRead (doc : Document) where
  raw : String
  original : doc.source = some raw
  decoded : DecodedOutput raw
  intervals : List Range
  complete : (intervals.map (fun interval => interval.last+1-interval.first)).sum = decoded.lines.size

def stdoutProjection (raw visible : String) : Bool :=
  match Json.parse raw with
  | .ok (.str text) => visible == text
  | .ok (.obj fields) =>
    let value := Json.obj fields
    let status := ["exit_code","exitCode"].filterMap fun field => (value.getObjVal? field).toOption
    let stderr := (value.getObjVal? "stderr").toOption
    !status.isEmpty && status.all (· == toJson (0 : Nat)) &&
      (stderr.isNone || stderr == some (.str "")) &&
      (!(value.getObjValAs? Bool "truncated").toOption.getD false) &&
      ["stdout","output","aggregatedOutput"].any fun field =>
        (value.getObjValAs? String field).toOption == some visible
  | _ => false

def completeDisplayLine (line : TextLine) : Bool :=
  !outputElision line.text &&
    !(["sed:","sed.exe:","sh:","bash:","zsh:"].any fun marker => line.text.startsWith marker)

/-- Literal unnumbered reads are positional only when the entire output has
the exact planned row count. Refuse control syntax, incomplete output and
elided rows. This recovers advisory coordinates, not certified file contents. -/
def plainRead? (doc : Document) : Option (PlainRead doc) := do
  guard (doc.native && doc.occurrences.any Occurrence.valid)
  let some raw := doc.source | none
  let command ← (workCommand (doc.workText.getD "")).toOption
  let segments ← SourceEvidence.sequenceSegments? command
  let intervals ← segments.mapM (plainPlan doc.files)
  guard (!intervals.isEmpty)
  let decoded ← (decodeOutput raw).toOption
  guard (stdoutProjection raw decoded.view.text && decoded.lines.all completeDisplayLine)
  if original : doc.source = some raw then
    if complete : (intervals.map (fun interval => interval.last+1-interval.first)).sum = decoded.lines.size then
      some ⟨raw,original,decoded,intervals,complete⟩
    else none
  else none

theorem PlainRead.keeps_original_output {doc : Document} (read : PlainRead doc) :
    doc.source = some read.raw ∧ layout read.raw = .ok read.decoded.view :=
  ⟨read.original,read.decoded.mapped⟩

def PlainRead.runs {doc : Document} (read : PlainRead doc) (original : Original)
    (registry : Option Registry) (ids : Std.HashMap String Original) : Option (Array (Array Row)) := do
  let mut position := 0
  let mut result := #[]
  for interval in read.intervals do
    let file ← interval.file?
    let mut groups := (result,#[])
    for number in [interval.first:interval.last+1] do
      let line ← read.decoded.lines[position]?
      let first ← read.decoded.view.offsets[line.first]?
      let limit ← read.decoded.view.offsets[line.limit]?
      guard (first < limit && limit ≤ original.chars)
      let row : Row := ⟨⟨file,number⟩,doc.owner,#[Range.original original first limit],line.text⟩
      groups := appendRow groups (corroborate registry ids doc row)
      position := position+1
    let (completed,last) := groups
    result := if last.isEmpty then completed else completed.push last
  return result

def savedRuns (database : String) (doc : Document) (original : Original)
    (registry : Option Registry) (ids : Std.HashMap String Original) : Array (Array Row) × Bool :=
  if let some runs := (plainRead? doc).bind (·.runs original registry ids) then
    (runs,true)
  else savedNumberedRuns database doc original registry ids

def collectUsingImages (database : String) (docs : Array Document) (registry : Option Registry)
    (images : Std.HashMap File Lines) : Array (Array Row) × Array String := Id.run do
  let ids := Std.HashMap.ofList (docs.toList.filterMap fun d => d.source.map fun raw =>
    (d.owner,ObservationContext.originalSubject d.work raw))
  let mut result := #[]
  let mut skipped := #[]
  for doc in docs do
    if !doc.native || doc.files.isEmpty then continue
    let some outer := ids[doc.owner]? | continue
    let files := (Std.HashSet.ofArray doc.files).toArray
    let some references := files.mapM (fun f => images[f]?.map (f,·)) | do
      let (saved,complete) := savedRuns database doc outer registry ids
      result := result ++ saved
      if !complete then skipped := skipped.push doc.owner
      continue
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
      let mut groups := (result,#[])
      for i in [:lines.size] do
        previous := anchors[i]! <|> extend images previous codes[i]! true
        let fromRight := right[i]!
        let key := if previous.isSome && fromRight.isSome && previous != fromRight then none else previous <|> fromRight
        let backed := do
          let k ← key
          let line ← lines[i]?
          let a ← offsets[line.first]?
          let b ← offsets[line.limit]?
          guard (a < b && b ≤ outer.chars)
          corroborate registry ids doc ⟨k,doc.owner,#[Range.original outer a b],codes[i]!⟩
        groups := appendRow groups backed
      let (completed,last) := groups
      result := if last.isEmpty then completed else completed.push last
  return (result,skipped)

/-- Complete archived file payloads and explicitly positioned reads use the
same extraction as background publication, with no checkout access. -/
def portable (database : String) (docs : Array Document) : Array (Array Row) × Array String :=
  let files := Std.HashSet.ofArray (docs.flatMap (·.files))
  collectUsingImages database docs none ((archivedImages docs files).map (fun _ image => .ofImage image))

/-- Preserve a line printed under an explicit file heading when its claimed
coordinate agrees with a checked image. These rows remain original-output
observations. They never add a captured dependency to the originating Work. -/
def hintedRuns (workspace : FilePath) (docs : Array Document) : IO (Array (Array Row)) := do
  let mut images : Std.HashMap String (Option OutputSourceClaims.Image) := {}
  let mut result := #[]
  for doc in docs do
    if !doc.native || doc.occurrences.isEmpty then continue
    let some raw := doc.source | continue
    let original := ObservationContext.originalSubject doc.work raw
    let known := Std.HashSet.ofArray (doc.files.map (·.relative))
    let mut groups := (result, #[])
    for claim in OutputSourceClaims.claims raw do
      if known.contains claim.file.text then continue
      let cached ← match images[claim.file.text]? with
        | some saved => pure saved
        | none => OutputSourceClaims.read? workspace claim.file
      images := images.insert claim.file.text cached
      let row := do
        let image ← cached
        let _ ← OutputSourceClaims.match? claim image
        return ⟨⟨image.original.file,claim.line⟩,doc.owner,
          #[Range.original original claim.first claim.limit],claim.code⟩
      groups := appendRow groups row
    let (complete,last) := groups
    result := if last.isEmpty then complete else complete.push last
  return result

def collect (database : String) (docs : Array Document) (registry : Option Registry) (workspace : FilePath) :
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
  let (recorded,skipped) := collectUsingImages database docs registry images
  return (recorded ++ (← hintedRuns workspace docs),skipped)

def runs (database : String) (docs : Array Document) (registry : Option Registry) (workspace : FilePath) :
    IO (Array (Array Row) × Nat) := do
  let (rows,missing) ← collect database docs registry workspace
  return (rows,missing.size)

end Eggshell.Synapses.ObservedFileRuns

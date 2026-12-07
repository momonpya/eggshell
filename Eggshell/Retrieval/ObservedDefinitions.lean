module
public import Eggshell.Retrieval.Source.ObservedFileRuns
public import Eggshell.Retrieval.ObservedCalls
public import Eggshell.Retrieval.Source.CanonicalSourceRecords
@[expose] public section

namespace Eggshell.Synapses.ObservedDefinitions
open Lean System DB _root_.Eggshell.Synapses.Extraction CanonicalSource

structure Definition where
  file : File
  first : Nat
  last : Nat
  name : String
  owner : String
  extent : Range
  entry : Option Range := none
  deriving BEq, Hashable, ToJson, FromJson

def headerName? (line : String) : Option String := do
  let text := line.trimAscii.toString
  let before ← (text.splitOn "(").head?
  let reversed := before.trimAsciiEnd.toString.toList.reverse
  let name := String.ofList (reversed.takeWhile QueryLiterals.nameChar).reverse
  let prefixText := (String.ofList (reversed.dropWhile QueryLiterals.nameChar).reverse).trimAscii.toString
  guard (!prefixText.isEmpty && !prefixText.contains '=' && !prefixText.contains ';' &&
    !prefixText.contains "->" && !prefixText.contains '.' && (ObservedCalls.callNames line).contains name)
  return name

def header? (line : String) : Option String := do
  guard (line.trimAscii.endsWith "{")
  headerName? line

/-- Join a recorded declaration's indented continuation. The rows must stay
within the same read and the join cannot run into a new statement. -/
def headerEnd? (run : Array ObservedFileRuns.Row) (first : Nat) : Option (String × Nat) := Id.run do
  let some start := run[first]? | return none
  if let some name := header? start.code then return some (name,first)
  let some name := headerName? start.code | return none
  if start.code.contains ';' || start.code.contains '{' then return none
  let indent := Records.indentation start.code
  let mut signature := start.code
  for next in [first+1:run.size] do
    let some row := run[next]? | return none
    let text := row.code.trimAscii.toString
    if row.key.file != start.key.file || row.owner != start.owner ||
        row.key.line != start.key.line+(next-first) || text.isEmpty || text.contains ';' ||
        (Records.indentation row.code ≤ indent && text != "{") ||
        signature.length+text.length+1 > 2048 then return none
    signature := signature ++ " " ++ text
    if text.endsWith "{" then
      return if header? signature == some name then some (name,next) else none
    if text.contains '{' then return none
  return none

/-- A bounded entry is an excerpt of the definition and has the same start.
Consumers that require a closing delimiter still use the full extent. -/
def Definition.deliveryExtent (d : Definition) :
    {range : Range // range = d.extent ∨ d.extent.contains range = true} :=
  match d.entry with
  | none => ⟨d.extent,Or.inl rfl⟩
  | some entry =>
    if inside : d.extent.contains entry = true then
      if d.extent.last-d.extent.first+1 > 2048 && entry.first == d.extent.first &&
          entry.last-entry.first+1 ≤ 2048 then ⟨entry,Or.inr inside⟩
      else ⟨d.extent,Or.inl rfl⟩
    else ⟨d.extent,Or.inl rfl⟩

def definitions (runs : Array (Array ObservedFileRuns.Row)) : Array Definition := Id.run do
  let mut found : Std.HashSet Definition := {}
  for run in runs do
    for i in [:run.size] do
      let some row := run[i]? | continue
      let some (name,headerEnd) := headerEnd? run i | continue
      let #[start] := row.sources | continue
      let indent := row.code.takeWhile Char.isWhitespace |>.toString
      let mut bodyIndent := none
      let mut entry := none
      for j in [headerEnd+1:run.size] do
        let some endRow := run[j]? | break
        if endRow.code.trimAscii.isEmpty then
          if let (some body,some previous,some next) := (bodyIndent,run[j-1]?,run[j+1]?) then
            let #[stop] := previous.sources | continue
            if !next.code.trimAscii.isEmpty && Records.indentation next.code == body &&
                stop.subject == start.subject && start.first ≤ stop.last && stop.last-start.first+1 ≤ 2048 then
              entry := some {start with last := stop.last}
          continue
        if endRow.code.trimAsciiEnd.toString == indent ++ "}" then
          let #[stop] := endRow.sources | break
          if start.subject == stop.subject && start.first ≤ stop.last then
            found := found.insert ⟨row.key.file,row.key.line,endRow.key.line,name,row.owner,
              {start with last := stop.last},entry⟩
          break
        if !(endRow.code.startsWith indent) || (header? endRow.code).isSome &&
            (endRow.code.takeWhile Char.isWhitespace).toString == indent then break
        if bodyIndent.isNone then bodyIndent := some (Records.indentation endRow.code)
  return found.toArray

def prefer (a b : Definition) : Bool :=
  let x := a.extent.last-a.extent.first
  let y := b.extent.last-b.extent.first
  if x != y then x < y else if a.owner != b.owner then a.owner < b.owner else a.extent.first < b.extent.first


abbrev Calls := Std.HashMap (File × String) (Std.HashSet Nat)

def choose (defs : Array Definition) (printed : Std.HashSet Key) (calls : Calls)
    (owners : Std.HashSet String) : Array Definition := Id.run do
  let mut selectedDefs := #[]
  for ((file,name),sites) in calls do
    let candidates := defs.filter (fun d => d.file == file && d.name == name)
    let some first := candidates[0]? | continue
    unless candidates.all (fun d => d.first == first.first && d.last == first.last) do continue
    unless sites.toArray.any (fun n => n < first.first || first.last < n) do continue
    if (Array.range (first.last-first.first+1)).all (fun n => printed.contains ⟨file,first.first+n⟩) then continue
    let some best := ((candidates.filter fun d => owners.contains d.owner).qsort prefer)[0]? | continue
    selectedDefs := selectedDefs.push best
  return selectedDefs.qsort fun a b => if a.file.relative == b.file.relative then
    a.first < b.first else a.file.relative < b.file.relative


def schema := Sha256.hex ((include_str "ObservedDefinitions.lean") ++ (include_str "ObservedCalls.lean") ++
  (include_str "Source/ObservedFileRuns.lean") ++ (include_str "Source/ObservedSourceImage.lean") ++
  (include_str "Source/ObservationContext.lean") ++ (include_str "Synapses/SynapseSource.lean")).toUTF8

def directory (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO FilePath := do
  return (← Sidecar.locate source storage).directory / "observed-definitions" / schema /
    (source.head.root.map (·.checksum)).getD "empty"

def authority (source : PageMap.Snapshot) := "observed-definitions:" ++ source.head.identity

def openAt? (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO (Option PageMap.Snapshot) := do
  let some table ← PageMap.open? (← directory source storage) | return none
  if table.head.authority == authority source && (← table.get "source") == some (toJson source.head).compress.toUTF8 then
    return some table
  return none

def prepare (source : PageMap.Snapshot) (workspace : FilePath) : IO Json := do
  if (← openAt? source .database).isSome then return Json.mkObj [("ready",toJson true)]
  let reader ← Persistence.Store.NodeReader.new source
  let docs ← (← Build.entries source).mapM fun entry => Build.document reader entry.id
  let (runs,skipped) ← ObservedFileRuns.runs source.head.identity docs none workspace
  let defs := definitions runs
  let mut files : Std.HashMap File (Array Definition) := {}
  for d in defs do files := files.insert d.file ((files.getD d.file #[]).push d)
  let path ← directory source .database
  let table ← match ← PageMap.open? path with
    | some t => pure t
    | none =>
      try PageMap.create path (authority source) catch error =>
        let some t ← PageMap.open? path | throw error
        pure t
  unless table.head.authority == authority source do throw (IO.userError "foreign definition table")
  let _ ← PageMap.withWriter table fun w => do
    for (file,entries) in files do
      Persistence.Store.putChunks w (Index.contentKey file) 0 (toJson (entries.qsort prefer)).compress.toUTF8
    w.put "source" (some (toJson source.head).compress.toUTF8)
  return Json.mkObj [("definitions",toJson defs.size),("files",toJson files.size),("skipped",toJson skipped)]

def lookup (table : PageMap.Snapshot) (database : String) (shown : Array StoredRow)
    (owners : Std.HashSet String) : IO (Array Definition) := do
  let mut calls : Calls := {}
  let mut printed : Std.HashSet Key := {}
  let mut files : Std.HashSet File := {}
  for row in shown do
    unless row.origins.any (fun o => o.binding.database == database && owners.contains o.binding.owner) do continue
    printed := printed.insert row.key
    for name in ObservedCalls.callNames row.code do
      files := files.insert row.key.file
      let tag := (row.key.file,name)
      calls := calls.insert tag ((calls.getD tag {}).insert row.key.line)
  let mut defs := #[]
  for file in files do
    let tag := Index.contentKey file
    let some size ← table.get (Persistence.Store.key tag 0) | continue
    let bytes ← Persistence.Store.readChunks table (fun k =>
      if k == Persistence.Store.key tag 0 then pure (some size) else table.get k) tag 0
    let some text := String.fromUTF8? bytes | throw (IO.userError "invalid definition table encoding")
    let entries ← IO.ofExcept (Json.parse text >>= fromJson? (α := Array Definition))
    unless entries.all (fun d => d.file == file && d.extent.valid && d.first > 0 && d.first ≤ d.last) do
      throw (IO.userError "foreign source definition")
    defs := defs ++ entries
  return choose defs printed calls owners

end Eggshell.Synapses.ObservedDefinitions

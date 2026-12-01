import Eggshell.ObservedCalls
import Eggshell.ObservedFileRuns
import tools.research.RawPacketFit

namespace ObservedCallStudy
open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.CanonicalSource Eggshell.Synapses.Extraction
open Eggshell.Research

structure Definition where
  file : File
  first : Nat
  last : Nat
  name : String
  owner : String
  extent : Range
  deriving BEq, Hashable, ToJson

private def header? (line : String) : Option String := do
  let text := line.trimAscii.toString
  guard (text.endsWith "{")
  let before ← (text.splitOn "(").head?
  let reversed := before.trimAsciiEnd.toString.toList.reverse
  let name := String.ofList (reversed.takeWhile QueryLiterals.nameChar).reverse
  let prefixText := (String.ofList (reversed.dropWhile QueryLiterals.nameChar).reverse).trimAscii.toString
  guard (!prefixText.isEmpty && !prefixText.contains '=' && !prefixText.contains ';' &&
    !prefixText.contains "->" && !prefixText.contains '.' && (ObservedCalls.callNames line).contains name)
  return name

private def definitions (runs : Array (Array ObservedFileRuns.Row)) : Array Definition := Id.run do
  let mut found : Std.HashSet Definition := {}
  for run in runs do
    for i in [:run.size] do
      let some row := run[i]? | continue
      let some name := header? row.code | continue
      let #[start] := row.sources | continue
      let indent := row.code.takeWhile Char.isWhitespace |>.toString
      for j in [i+1:run.size] do
        let some endRow := run[j]? | break
        if endRow.code.trimAscii.isEmpty then continue
        if endRow.code.trimAsciiEnd.toString == indent ++ "}" then
          let #[stop] := endRow.sources | break
          if start.subject == stop.subject && start.first ≤ stop.last then
            found := found.insert ⟨row.key.file,row.key.line,endRow.key.line,name,row.owner,
              {start with last := stop.last}⟩
          break
        if !(endRow.code.startsWith indent) || (header? endRow.code).isSome &&
            (endRow.code.takeWhile Char.isWhitespace).toString == indent then break
  return found.toArray

private def prefer (a b : Definition) : Bool :=
  let x := a.extent.last-a.extent.first
  let y := b.extent.last-b.extent.first
  if x != y then x < y else if a.owner != b.owner then a.owner < b.owner else a.extent.first < b.extent.first

private abbrev Seen := Std.HashMap (Key × String) (Std.HashSet (String × String × String × Occurrence))

private def witnesses (runs : Array (Array ObservedFileRuns.Row)) (docs : Array Document) (database : String) : Seen := Id.run do
  let byOwner := Std.HashMap.ofList (docs.toList.map fun d => (d.owner,d))
  let mut rows : Seen := {}
  for group in runs do
    let some first := group[0]? | continue
    let some doc := byOwner[first.owner]? | continue
    for row in group do
      let key := (row.key,row.code)
      let hits := doc.occurrences.foldl (fun seen o => seen.insert (database,doc.owner,doc.work,o)) (rows.getD key {})
      rows := rows.insert key hits
  return rows

private def select (defs : Array Definition) (seen : Seen) (body : String) : Array Definition := Id.run do
  let mut printed : Std.HashSet Key := {}
  let mut owners : Std.HashSet String := {}
  let mut calls : Std.HashMap (File × String) (Std.HashSet Nat) := {}
  for row in sharedSpellings body do
    let key : Key := ⟨row.file,row.number⟩
    let some evidence := seen[(key,row.code)]? | continue
    let origins := row.origins.filter evidence.contains
    if origins.isEmpty then continue
    owners := origins.foldl (fun found o => found.insert o.2.1) owners
    printed := printed.insert key
    for name in ObservedCalls.callNames row.code do
      let tag := (row.file,name)
      calls := calls.insert tag ((calls.getD tag {}).insert row.number)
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

private def json (p : FilePath) := IO.FS.readFile p >>= fun t => IO.ofExcept (Json.parse t)

def study (trial workspace cell : FilePath) : IO Json := do
  let source ← DB.PageMap.pin (trial / "work.egg")
  let result ← json (cell / "result.json")
  let body ← IO.FS.readFile (cell / "body.txt")
  unless result.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum)) &&
      result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) do throw (IO.userError "foreign input")
  let reader ← Persistence.Store.NodeReader.new source
  let docs ← (← Build.entries source).mapM fun e => Build.document reader e.id
  let (runs,skipped) ← ObservedFileRuns.runs docs none workspace
  let defs := definitions runs
  let proposed := select defs (witnesses runs docs source.head.identity) body
  let mut selected := {}
  for d in proposed do selected := selected.insert d.owner ((selected.getD d.owner #[]).push d.extent)
  let appendix ← IO.ofExcept (RawPacketFit.renderOriginals docs selected)
  let audit ← json (trial / "verified-audit.json")
  unless audit.getObjValD "head" == toJson source.head do throw (IO.userError "evaluation publication mismatch")
  let #[topic] := (← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")).filter
    (fun t => t.getObjValD "topic" == result.getObjValD "topic") | throw (IO.userError "ambiguous topic")
  let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let mut reads := docs.flatMap fun d => (recordedRows source.head.identity d).toOption.getD #[]
  for b in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
    reads := reads.push (← IO.ofExcept (b.getObjValAs? Read "read"))
  let assess := fun text => Id.run do
    let shown := presented text docs reads
    return RequiredDelivery.assess frozen (shown.ranges ++ (reads.filter (fun r => shown.coversBinding r.binding)).map (·.source))
  unless toJson (assess body) == result.getObjValD "coverage" do throw (IO.userError "original coverage disagrees")
  return Json.mkObj [("topic",result.getObjValD "topic"),("bodySha256",result.getObjValD "bodySha256"),
    ("definitions",toJson defs.size),("skippedDependencyOwners",toJson skipped),("selected",toJson proposed),
    ("appendixChars",toJson appendix.length),("combinedChars",toJson (body++appendix).length),
    ("appendixSha256",toJson (Sha256.hex appendix.toUTF8)),("original",result.getObjValD "coverage"),
    ("includingProposals",toJson (assess (body++appendix)))]

end ObservedCallStudy

def main (args : List String) : IO Unit := do
  let [trial,workspace,cell] := args | throw (IO.userError "expected trial, immutable workspace and hook cell")
  IO.println (← ObservedCallStudy.study (.mk trial) (.mk workspace) (.mk cell)).compress

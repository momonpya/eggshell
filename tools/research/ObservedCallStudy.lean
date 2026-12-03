import Eggshell.ObservedDefinitions
import Eggshell.ObservedFileRuns
import Eggshell.InquiryCalls
import tools.research.RawPacketFit
import Eggshell.ObservedSiblingEffects

namespace ObservedCallStudy
open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.CanonicalSource Eggshell.Synapses.Extraction
open Eggshell.Research

open Eggshell.Synapses.ObservedDefinitions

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

private def select (defs : Array Definition) (seen : Seen) (body : String) (allowed : Option (Std.HashSet String)) : Array Definition := Id.run do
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
  return choose defs printed calls (allowed.getD owners)

private def json (p : FilePath) := IO.FS.readFile p >>= fun t => IO.ofExcept (Json.parse t)

/-- Diagnose the actual selector by varying one source of its witnesses.
Keep the target's own displayed rows fixed in every counterfactual. -/
private def siblingWitnesses (branches : Array ObservedSiblingEffects.Branch)
    (owners : Std.HashSet String) (shown : Std.HashSet Key)
    (calls : Std.HashMap (File × String) (Std.HashSet Nat)) (evidence : Seen) :
    Array Json × Array (String × Range) := Id.run do
  let mut storedCalls := calls
  for ((key,code),origins) in evidence do
    unless origins.isEmpty do
      for name in ObservedCalls.callNames code do
        let tag := (key.file,name)
        storedCalls := storedCalls.insert tag ((storedCalls.getD tag {}).insert key.line)
  let mut rows := #[]
  let mut peerSpans := #[]
  for branch in branches do
    let mut otherRows := shown
    for b in branches do
      if b.file == branch.file then
        for line in [b.first:b.last+1] do
          if line < branch.first || branch.last < line then
            otherRows := otherRows.insert ⟨b.file,line⟩
    let selected := fun visible valueUses =>
      (ObservedSiblingEffects.propose branches visible valueUses owners).contains branch
    let fromStoredPeers := selected otherRows calls
    if fromStoredPeers then peerSpans := peerSpans.push (branch.owner,branch.extent)
    rows := rows.push <| Json.mkObj [("owner",toJson branch.owner),("file",toJson branch.file),
      ("first",toJson branch.first),("last",toJson branch.last),("admitted",toJson (owners.contains branch.owner)),
      ("printedInputs",toJson (selected shown calls)),("storedPeers",toJson fromStoredPeers),
      ("storedUses",toJson (selected shown storedCalls)),("storedBoth",toJson (selected otherRows storedCalls))]
  return (rows,peerSpans)

def study (trial workspace cell : FilePath) (useRenderer : Bool) (inquiry : Bool := false)
    (siblings : Bool := false) : IO Json := do
  let source ← DB.PageMap.pin (trial / "work.egg")
  let result ← json (cell / "result.json")
  let body ← IO.FS.readFile (cell / "body.txt")
  unless result.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum)) &&
      result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) do throw (IO.userError "foreign input")
  let reader ← Persistence.Store.NodeReader.new source
  let docs ← (← Build.entries source).mapM fun e => Build.document reader e.id
  let (runs,skipped) ← ObservedFileRuns.runs source.head.identity docs none workspace
  let defs := definitions runs
  let mut allowed : Option (Std.HashSet String) := none
  if useRenderer then
    for entry in ← (cell / "reader/receipts").readDir do
      let path := entry.path / "window-evidence.json"
      unless ← path.pathExists do continue
      let stdout ← json (cell / "UserPromptSubmit.json")
      let published := (← json (entry.path / "published.json")).getObjValD "data"
      let raw ← IO.ofExcept (published.getObjValAs? String "output")
      unless published.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) &&
          (← IO.ofExcept (Json.parse raw)) == stdout &&
          (stdout.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body do
        throw (IO.userError "renderer belongs to another hook")
      let rows ← IO.ofExcept (((← json path).getObjValD "data").getObjValAs? (Array (String × Array Nat)) "renderer")
      if allowed.isSome then throw (IO.userError "ambiguous renderer")
      allowed := some (Std.HashSet.ofArray (rows.map (·.1)))
    if allowed.isNone then throw (IO.userError "renderer receipt missing")
  let mut witnessTrace := #[]
  let mut peerSpans := #[]
  let (proposed,spans) ← if siblings then do
    let some owners := allowed | throw (IO.userError "missing renderer for sibling effects")
    let evidence := witnesses runs docs source.head.identity
    let mut shown := {}
    let mut names := {}
    for row in sharedSpellings body do
      let key : Key := ⟨row.file,row.number⟩
      let some origins := evidence[(key,row.code)]? | continue
      unless row.origins.any origins.contains do continue
      shown := shown.insert key
      for name in ObservedCalls.callNames row.code do
        let tag := (row.file,name)
        names := names.insert tag ((names.getD tag {}).insert row.number)
    let branches := ObservedSiblingEffects.branches runs
    let hits := ObservedSiblingEffects.propose branches shown names owners
    (witnessTrace,peerSpans) := siblingWitnesses branches owners shown names evidence
    pure (toJson hits, hits.map fun h => (h.owner,h.extent))
  else if inquiry then do
    let some owners := allowed | throw (IO.userError "missing renderer for inquiry")
    let n ← IO.ofExcept (result.getObjValAs? Nat "topic")
    let question ← IO.FS.readFile (trial / "questions" / s!"{n}.txt")
    unless result.getObjValD "promptSha256" == toJson (Sha256.hex question.toUTF8) do
      throw (IO.userError "question differs from the first hook")
    let hits := InquiryCalls.choose (InquiryCalls.sites runs) (InquiryCalls.phrases question) owners
    pure (toJson hits, hits.map fun h => (h.owner,h.extent))
  else do
    let hits := select defs (witnesses runs docs source.head.identity) body allowed
    pure (toJson hits, hits.map fun h => (h.owner,h.extent))
  let mut selected := {}
  for (owner,extent) in spans do selected := selected.insert owner ((selected.getD owner #[]).push extent)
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
  let report := Json.mkObj [("topic",result.getObjValD "topic"),("bodySha256",result.getObjValD "bodySha256"),
    ("definitions",toJson defs.size),("skippedDependencyOwners",toJson skipped),("selected",toJson proposed),
    ("appendixChars",toJson appendix.length),("combinedChars",toJson (body++appendix).length),
    ("appendixSha256",toJson (Sha256.hex appendix.toUTF8)),("original",result.getObjValD "coverage"),
    ("includingProposals",toJson (assess (body++appendix)))]
  unless siblings do return report
  let mut observed := {}
  for (owner,extent) in peerSpans do observed := observed.insert owner ((observed.getD owner #[]).push extent)
  let alternative ← IO.ofExcept (RawPacketFit.renderOriginals docs observed)
  let withPeers := Json.mkObj [("appendixChars",toJson alternative.length),("combinedChars",toJson (body++alternative).length),
    ("appendixSha256",toJson (Sha256.hex alternative.toUTF8)),("strictIncludingProposals",toJson (assess (body++alternative)))]
  return (report.setObjVal! "witnessTrace" (toJson witnessTrace)).setObjVal! "fromStoredPeers" withPeers

end ObservedCallStudy

def main (args : List String) : IO Unit := do
  if let ["prepare-inquiry",database,workspace,location] := args then
    let storage ← match location with
      | "database" => pure Eggshell.DB.Sidecar.Storage.database
      | "user" => pure Eggshell.DB.Sidecar.Storage.user
      | _ => throw (IO.userError "expected database or user index storage")
    let source ← Eggshell.DB.PageMap.pin (.mk database)
    IO.println (← Eggshell.Synapses.InquiryCallIndex.prepare source storage (.mk workspace)).compress
    return
  if let ["prepare",database,workspace] := args then
    let source ← Eggshell.DB.PageMap.pin (.mk database)
    IO.println (← Eggshell.Synapses.ObservedDefinitions.prepare source (.mk workspace)).compress
    return
  let trial :: workspace :: cell :: mode := args | throw (IO.userError "expected trial, immutable workspace and hook cell")
  unless mode.isEmpty || [["renderer"],["inquiry"],["siblings"]].contains mode do throw (IO.userError "unknown owner scope")
  IO.println (← ObservedCallStudy.study (.mk trial) (.mk workspace) (.mk cell) (!mode.isEmpty)
    (mode == ["inquiry"]) (mode == ["siblings"])).compress

import Eggshell.SynapseUsage
import Eggshell.CanonicalSourceCache
import Eggshell.CanonicalSourceDelivery
import tools.research.OriginalEvidence

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction Eggshell.Research

private def json (path : FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile path))

private def containsBinding (outer inner : Binding) : Bool :=
  outer.database == inner.database && outer.work == inner.work && outer.owner == inner.owner &&
    outer.first ≤ inner.first && inner.limit ≤ outer.limit

/-- Count each frozen source line once per file alternative. Source spelling,
project snapshot, evidence manifest and the actual answering packet must agree. -/
def main (args : List String) : IO Unit := do
  let (database,workspace,manifest,answer,probe,receipt) ← match args with
    | ["probe",db,ws,m,p,r] => pure (db,ws,m,none,p,r)
    | [db,ws,m,a,p,r] => pure (db,ws,m,some a,p,r)
    | _ => throw (IO.userError "expected [probe] DB WORKSPACE MANIFEST [ANSWERING-CELL] PROBE RECEIPT")
  let source ← DB.PageMap.pin (.mk database)
  let some ready ← CanonicalSource.Cache.open? source .database |
    throw (IO.userError "canonical row index unavailable")
  let frozenInput ← json (.mk manifest)
  let audit := frozenInput.getObjValD "audit"
  let result ← json (FilePath.mk probe / "result.json")
  let topicNumber ← IO.ofExcept (result.getObjValAs? Nat "topic")
  let prompts ← IO.ofExcept (frozenInput.getObjValAs? (Array String) "followupPromptSha256")
  let dir := FilePath.mk receipt
  let req := (← json (dir / "request.json")).getObjValD "data"
  let published := (← json (dir / "published.json")).getObjValD "data"
  let raw ← IO.ofExcept (published.getObjValAs? String "output")
  let body ← IO.ofExcept (Json.parse raw >>= (·.getObjVal? "hookSpecificOutput") >>= (·.getObjValAs? String "additionalContext"))
  let hash := Sha256.hex body.toUTF8
  unless req.getObjValD "event" == toJson "UserPromptSubmit" &&
      published.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) && result.getObjValD "bodySha256" == toJson hash &&
      body == (← IO.FS.readFile (FilePath.mk probe / "body.txt")) &&
      ready.metadata.source == source.head && audit.getObjValD "accepted" == toJson true &&
      audit.getObjValD "head" == toJson source.head && result.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum)) &&
      topicNumber > 0 && (prompts[topicNumber-1]?).any (fun p => toJson p == result.getObjValD "promptSha256") do
    throw (IO.userError "preflight, prompt, publication or source snapshot differs")
  if let some answer := answer then
    let cell ← json (FilePath.mk answer / "cell.json")
    let scope := (← json (FilePath.mk answer / "usage.json")).getObjValD "scope"
    unless req.getObjValD "session" == scope.getObjValD "threadId" && req.getObjValD "turn" == scope.getObjValD "turnId" &&
        body == (← IO.FS.readFile (FilePath.mk answer / "packet-0.txt")) && cell.getObjValD "head" == toJson source.head &&
        cell.getObjValD "topic" == toJson topicNumber && cell.getObjValD "promptSha256" == result.getObjValD "promptSha256" do
      throw (IO.userError "answering thread or packet differs")
  else
    let rep ← IO.ofExcept (result.getObjValAs? String "rep")
    unless req.getObjValD "session" == toJson s!"probe-{topicNumber}-{rep}" && req.getObjValD "turn" == toJson "first" do
      throw (IO.userError "probe session or turn differs")
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let #[topic] := topics.filter (fun t => t.getObjValD "topic" == toJson topicNumber) |
    throw (IO.userError "ambiguous topic")
  let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let trace := (← json (dir / "synaptic-delivery.json")).getObjValD "data"
  let offers ← IO.ofExcept (trace.getObjValAs? (Array Json) "offers")
  let mut ranges := #[]
  for o in offers do
    let target := (o.getObjValD "offer").getObjValD "target"
    if let .ok r := target.getObjVal? "range" then
      ranges := ranges.push (← IO.ofExcept (r.getObjValAs? Range "source"))
  let mut bindings := #[]
  for item in ← IO.ofExcept (trace.getObjValAs? (Array Json) "originalReferences") do
    bindings := bindings ++ (← IO.ofExcept (item.getObjValAs? (Array Binding) "origins"))
  for item in ← IO.ofExcept (trace.getObjValAs? (Array Json) "originalOutputs") do
    bindings := bindings.push (← IO.ofExcept (item.getObjValAs? Binding "binding"))
  let byFile := ranges.foldl (fun (m : Std.HashMap File (Array Range)) range =>
    match range.subject with
    | .file file => m.insert file ((m.getD file #[]).push range)
    | _ => m) {}
  let byOwner := bindings.foldl (fun (m : Std.HashMap String (Array Binding)) b =>
    m.insert b.owner ((m.getD b.owner #[]).push b)) {}
  let targeted := fun (key : CanonicalSource.Key) (origins : Array CanonicalSource.Origin) =>
    (byFile.getD key.file #[]).any (·.contains ⟨.file key.file,key.line,key.line⟩) ||
      origins.any fun o => (byOwner.getD o.binding.owner #[]).any (containsBinding · o.binding)
  let projected := ready.registry.store.filter fun row => targeted row.key row.origins
  let sharedText := (⟨projected,""⟩ : CanonicalSource.Delivery.Part).render
  let shared := sharedSpellings body
  let mut report := #[]
  let mut images : Std.HashMap File (Array String) := {}
  for unit in frozen.units do
    for wanted in unit.alternatives do
      let .file file := wanted.subject | continue
      unless images.contains file do
        images := images.insert file ((← OriginalEvidence.load (.mk workspace) file).text.splitOn "\n").toArray
      let mut cached := #[]
      let mut nominated := #[]
      let mut displayed := #[]
      let anchors := (projected.filterMap fun row =>
        if row.key.file == file then some row.key.line else none).qsort (· < ·)
      let mut touching : Std.HashSet (Nat × Nat) := {}
      for line in [wanted.first:wanted.last+1] do
        let some atom := ready.registry.atoms.get? (⟨file,line⟩ : CanonicalSource.Key) | continue
        let some code := (images.getD file #[])[line-1]? | throw (IO.userError "range outside source")
        unless atom.code == code do throw (IO.userError "cached code differs from original")
        cached := cached.push line
        for span in ← ready.blocks.enclosing file line line do
          touching := touching.insert span
        if targeted ⟨file,line⟩ atom.origins.toArray then
          nominated := nominated.push line
        if shared.any (fun row => row.file == file && row.number == line && row.code == code &&
            atom.origins.toArray.any (fun o => row.origins.contains
              (o.binding.database,o.binding.owner,o.binding.work,o.occurrence))) then
          displayed := displayed.push line
      let spans := touching.toArray.qsort fun a b => a.1 < b.1 || (a.1 == b.1 && a.2 < b.2)
      let reached := spans.filter fun (lo,hi) => anchors.any (fun n => lo ≤ n && n ≤ hi)
      let entered := reached.filter fun (lo,_) => anchors.contains lo
      let viaSpan := fun (xs : Array (Nat × Nat)) => cached.filter fun n =>
        xs.any (fun (lo,hi) => lo ≤ n && n ≤ hi)
      report := report.push (Json.mkObj [("names",toJson unit.names),("file",toJson file),
        ("first",toJson wanted.first),("last",toJson wanted.last),("cachedLines",toJson cached),
        ("precedingAnchor",toJson ((anchors.filter (· < wanted.first)).back?)),
        ("followingAnchor",toJson (anchors.find? (wanted.last < ·))),
        ("touchingBlocks",toJson spans),("blocksWithTargetedEntry",toJson entered),
        ("linesWithTargetedEntry",toJson (viaSpan entered)),
        ("linesSharingBlockWithTarget",toJson (viaSpan reached)),
        ("directlyTargetedLines",toJson nominated),("sharedFrameLines",toJson displayed)])
  IO.println (Json.mkObj [("answeringChat",toJson answer.isSome),("revision",toJson source.head.revision),("sourceRoot",result.getObjValD "sourceRoot"),
    ("promptSha256",result.getObjValD "promptSha256"),("bodySha256",toJson hash),("payloadSha256",toJson ready.metadata.payload),
    ("rowCount",toJson ready.metadata.rows),("completeTraversal",trace.getObjValD "complete"),
    ("offerCount",toJson offers.size),("sharedSpellings",toJson shared.size),("fileAlternatives",toJson report),
    ("allTargetedRows",toJson projected.size),("standaloneSharedChars",toJson sharedText.length),
    ("standaloneSharedBytes",toJson sharedText.utf8ByteSize),
    ("wholePacketCoverage",result.getObjValD "coverage")]).pretty

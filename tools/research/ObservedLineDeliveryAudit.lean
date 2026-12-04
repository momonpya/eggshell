import tools.research.OriginalEvidence
import tools.research.ObservedSelectionScores
import tools.SourceWindow
import Eggshell.CanonicalSourceCache
import Eggshell.CanonicalSourceDelivery

open Lean System Eggshell Eggshell.Synapses Eggshell.Research

private def readJson (path : FilePath) := IO.FS.readFile path >>= fun text => IO.ofExcept (Json.parse text)

private def checkPublication (basis latest : DB.PageMap.Snapshot) (recorded : String) : IO Unit := do
  let mut current := latest
  for _ in [:latest.head.revision-basis.head.revision+1] do
    if current.head.root.any (·.checksum == recorded) then
      unless (← SourceDelta.read? current basis.head).isSome do
        throw (IO.userError "receipt publication left the frozen source history")
      return
    if current.head.revision ≤ basis.head.revision then break
    let change ← Persistence.Store.readPublication current current.head.revision
    current := {current with head := change.parent}
  throw (IO.userError "receipt publication is absent from the project history")

private def focusedRanges (docs : Array Extraction.Document) (hints : List (String × List Nat)) :
    Array Range := Id.run do
  let owners := Std.HashMap.ofList (docs.toList.map fun doc => (doc.owner,doc))
  let mut ranges := #[]
  for (owner,windows) in hints do
    let some doc := owners[owner]? | continue
    let some raw := doc.source | continue
    let some work := doc.workText | continue
    if !doc.native then continue
    let original := ObservationContext.originalSubject doc.work raw
    for position in windows do
      let some span := SourceWindow.project raw.length (work.length+1) position | continue
      ranges := ranges.push (Range.original original span.first span.last)
  return ranges

private def evidenceStages (frozen : RequiredDelivery.Frozen) (docs : Array Extraction.Document)
    (bindings : Array Read) (window sourceSelection : Json) (blockReplay outcomeReplay : Bool)
    (published : Std.HashSet Original) (includePublished : Bool) :
    Except String (Json × Option (Array Range)) := do
  let stages := ["initial","numericalFocus","refinedFocus","renderer"]
  let projected ← stages.mapM fun stage => do
    let hints ← window.getObjValAs? (List (String × List Nat)) stage
    return (stage,toJson (RequiredDelivery.assess frozen (focusedRanges docs hints)))
  let nominate ← sourceSelection.getObjValAs? (List String) "nominated"
  let families ← sourceSelection.getObjValAs? (List (String × (List Nat × Nat))) "families"
  let nominees := Std.HashSet.ofList nominate
  let votes := docs.foldl (fun (votes : Std.HashMap File (Std.HashSet String)) doc =>
    if !doc.native || !nominees.contains doc.owner then votes else
    doc.files.foldl (fun known file => known.insert file ((known.getD file {}).insert doc.work)) votes) {}
  let fileVotes := (votes.toArray.map fun (file,works) => (file.relative,works.size)).qsort fun a b =>
    a.2 > b.2 || (a.2 == b.2 && a.1 < b.1)
  let membership := fun (owners : List String) =>
    let known := Std.HashSet.ofList owners
    RequiredDelivery.assess frozen ((bindings.filter (known.contains ∘ (·.binding.owner))).map (·.source))
  let scoredFit := sourceSelection.getObjValD "scoredFit"
  let (fitted,witness) ← if scoredFit == Json.null then pure ([],none) else do
    let (offers,retained) ← ObservedSelectionScores.retainedFootprints scoredFit
    let base := [("fitOffers",toJson (RequiredDelivery.assess frozen offers)),
      ("retainedPlan",toJson (RequiredDelivery.assess frozen retained))]
    if outcomeReplay then do
      let (ranges,stats) ← ObservedSelectionScores.outcomeRoundPlan scoredFit (if includePublished then published else {})
      let reasons ← ObservedSelectionScores.outcomeAnchorAudit scoredFit frozen published
      pure (base ++ [("outcomeRoundPlan",toJson (RequiredDelivery.assess frozen ranges)),
        ("outcomeRoundStats",stats),("outcomeAnchorAudit",reasons)],some ranges)
    else if blockReplay then do
      let (reweighted,stats) ← ObservedSelectionScores.blockBalancedPlan scoredFit
      let (ranges,fitting) ← ObservedSelectionScores.frozenFitWitness scoredFit frozen
      pure (base ++ [("blockBalancedPlan",toJson (RequiredDelivery.assess frozen reweighted)),
        ("blockBalancedStats",stats),("frozenFitWitness",fitting)],some ranges)
    else pure (base,none)
  return (Json.mkObj ([("nominatedOwnerOriginals",toJson (membership nominate)),
    ("familyOwnerOriginals",toJson (membership (families.map Prod.fst))),
    ("filesByDistinctNativeWork",toJson fileVotes)] ++ projected ++ fitted),witness)

/-- Render only the known file-row parts of the audit witness. Read the
original index at the frozen root and independently check the printed bytes.
The answer key and the body never enter a hook or an answering session. -/
private def witnessPayload (source : DB.PageMap.Snapshot) (workspace : FilePath)
    (frozen : RequiredDelivery.Frozen) (docs : Array Extraction.Document) (reads : Array Read)
    (bindings : Array Json) (ranges : Array Range) : IO Json := do
  let some cache ← CanonicalSource.Cache.pinShared? source | return .null
  let registry ← cache.registryFor ranges
  let rows ← IO.ofExcept (CanonicalSource.Delivery.merge registry.store)
  let part : CanonicalSource.Delivery.Part := {rows}
  let body := part.render
  let seen := OriginalEvidence.groundedRanges body docs reads
  let additional ← OriginalEvidence.displayedOriginals workspace source.head.identity docs frozen bindings body
  return Json.mkObj [("rows",toJson rows.size),("bytes",toJson body.utf8ByteSize),("characters",toJson body.length),
    ("sha256",toJson (Sha256.hex body.toUTF8)),("coverage",toJson (RequiredDelivery.assess frozen (seen ++ additional.ranges)))]

/-- Serialize a complete missing recipe out of band. Check the appended bytes
against the frozen originals without changing the captured hook reply. -/
private def renderedAddition (database workspace : FilePath) (head : DB.PageMap.Head)
    (publication body : String) (selection trace : Json) (bindings : Array Json) (ranked : Array (Array Range))
    (frozen : RequiredDelivery.Frozen) (missing : Array (Array String))
    (limit : Nat × Nat) : IO Json := do
  if missing.isEmpty then return .null
  let latest ← DB.PageMap.pin database
  let some history ← DB.PageMap.HistoryReader.make? latest head |
    throw (IO.userError "frozen original publication is unavailable")
  let basis := history.snapshot
  checkPublication basis latest publication
  let need : RequiredDelivery.Frozen := {
    units := frozen.units.filter (missing.contains ∘ (·.names))
    initiallyUnavailable := #[] }
  let (ranges,_) ← IO.ofExcept (ObservedSelectionScores.frozenFitWitness trace need)
  let some cache ← CanonicalSource.Cache.pinShared? latest |
    throw (IO.userError "prepared original rows are unavailable")
  let families ← IO.ofExcept (selection.getObjValAs? (List (String × (List Nat × Nat))) "families")
  let allowed := Std.HashSet.ofList (families.map fun family => (head.identity,family.1))
  let (documents,reads) ← OriginalEvidence.loadEvidence basis
  let bound ← bindings.mapM fun item => IO.ofExcept (item.getObjValAs? Read "read")
  let coverage := fun text => do
    let verified ← OriginalEvidence.displayedOriginals workspace head.identity documents frozen bindings text
    return RequiredDelivery.assess frozen
      (OriginalEvidence.groundedRanges text documents (reads ++ bound) ++ verified.ranges)
  let render := fun (base : String) (wanted : Array Range) => do
    if wanted.isEmpty || !wanted.all (·.file?.isSome) then return none
    let registry ← cache.registryFor wanted
    let byOwner := CanonicalSource.Delivery.byOwner registry allowed
    let rows ← IO.ofExcept (CanonicalSource.Delivery.merge (byOwner.toArray.flatMap (·.2)))
    let available := rows.map fun row => (⟨.file row.key.file,row.key.line,row.key.line⟩ : Range)
    unless wanted.all (covered · available) do return none
    let part : CanonicalSource.Delivery.Part := {rows}
    let addition := "\n" ++ part.render
    let combined := base ++ addition
    let fits := combined.length ≤ limit.1 && combined.utf8ByteSize ≤ limit.2
    return some (combined,fits,Json.mkObj [
      ("rows",toJson rows.size),("added",toJson (addition.length,addition.utf8ByteSize)),
      ("combined",toJson (combined.length,combined.utf8ByteSize)),("withinLimit",toJson fits)])
  let some (combined,_,oracle) ← render body ranges |
    throw (IO.userError "missing recipe has no complete shared row serialization")
  let mut replay := body
  let mut accepted : Array Range := #[]
  let mut attempts := #[]
  for (wanted,rank) in ranked.zipIdx do
    let combinedRanges := accepted ++ wanted
    if let some (next,fits,details) ← render body combinedRanges then
      if fits then
        replay := next
        accepted := combinedRanges
      attempts := attempts.push (details.setObjVal! "rank" (toJson (rank+1)))
    else attempts := attempts.push (Json.mkObj [("rank",toJson (rank+1)),("completeSerialization",toJson false)])
  return Json.mkObj [
    ("original",toJson (body.length,body.utf8ByteSize)),
    ("oracle",(oracle.setObjVal! "coverage" (toJson (← coverage combined))).setObjVal!
      "combinedSha256" (toJson (Sha256.hex combined.toUTF8))),
    ("ranked",Json.mkObj [("attempts",toJson attempts),
      ("combined",toJson (replay.length,replay.utf8ByteSize)),("coverage",toJson (← coverage replay)),
      ("sha256",toJson (Sha256.hex replay.toUTF8))])]

private def auditCapturedFit (manifest cell receipt : FilePath)
    (renderFrom : Option (FilePath × FilePath) := none) : IO Unit := do
  let result ← readJson (cell / "result.json")
  let body ← IO.FS.readFile (cell / "body.txt")
  let request ← readJson (receipt / "request.json")
  let published ← readJson (receipt / "published.json")
  let selected ← readJson (receipt / "source-selection.json")
  let window ← readJson (receipt / "window-evidence.json")
  let requestData := request.getObjValD "data"
  let publishedData := published.getObjValD "data"
  let raw ← IO.ofExcept (publishedData.getObjValAs? String "output")
  let parsed ← IO.ofExcept (Json.parse raw)
  unless #[request,published,selected,window].all (fun row => row.getObjValD "receipt" == toJson receipt.fileName) &&
      requestData.getObjValD "event" == toJson "UserPromptSubmit" &&
      requestData.getObjValD "session" == result.getObjValD "session" &&
      requestData.getObjValD "turn" == result.getObjValD "turn" &&
      (window.getObjValD "data").getObjValD "publications" == result.getObjValD "sourcePublications" &&
      publishedData.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) &&
      publishedData.getObjValD "replyComplete" == toJson true &&
      result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) &&
      (parsed.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body do
    throw (IO.userError "foreign publication or selector receipt")
  let freeze ← readJson manifest
  let topics ← IO.ofExcept ((freeze.getObjValD "storedOriginals").getObjValAs? (Array Json) "topics")
  let topicNumber ← IO.ofExcept (result.getObjValAs? Nat "topic")
  let #[topic] := topics.filter (fun row => row.getObjValD "topic" == toJson topicNumber) |
    throw (IO.userError "missing or ambiguous frozen topic")
  let prompt ← IO.ofExcept ((← readJson (cell / "UserPromptSubmit.input.json")).getObjValAs? String "prompt")
  let hashes ← IO.ofExcept (freeze.getObjValAs? (Array String) "followupPromptSha256")
  unless topicNumber > 0 && hashes[topicNumber-1]? == some (Sha256.hex prompt.toUTF8) do
    throw (IO.userError "different frozen question")
  let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let coverage ← IO.ofExcept (result.getObjValAs? RequiredDelivery.Result "coverage")
  unless coverage.eligible == frozen.units.size &&
      coverage.delivered + coverage.missing.size == coverage.eligible do
    throw (IO.userError "inconsistent frozen evidence count")
  let selection := selected.getObjValD "data"
  let scoredFit ← IO.ofExcept (selection.getObjVal? "scoredFit")
  let audit ← IO.ofExcept (ObservedSelectionScores.missingRecipeCosts scoredFit frozen coverage.missing)
  let addition ← if let some (database,workspace) := renderFrom then do
      let #[publication] ← IO.ofExcept (result.getObjValAs? (Array String) "sourcePublications") |
        throw (IO.userError "rendered witness requires one source project")
      let head ← IO.ofExcept ((freeze.getObjValD "storedOriginals").getObjValAs? DB.PageMap.Head "head")
      let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
      let limit ← IO.ofExcept (audit.getObjValAs? (Nat × Nat) "limit")
      let ranked ← IO.ofExcept (audit.getObjValAs? (Array (Array Range)) "firstEstimatedAdditions")
      renderedAddition database workspace head publication body selection scoredFit bindings ranked frozen coverage.missing limit
    else pure .null
  IO.println (Json.mkObj [
    ("bodySha256",result.getObjValD "bodySha256"),
    ("sourcePublications",result.getObjValD "sourcePublications"),
    ("topic",toJson topicNumber),("session",result.getObjValD "session"),
    ("turn",result.getObjValD "turn"),("actualCoverage",toJson coverage),("fit",audit),
    ("renderedAddition",addition)]).compress

def main (args : List String) : IO Unit := do
  if let ["captured-fit",manifest,cell,receipt] := args then
    return ← auditCapturedFit (.mk manifest) (.mk cell) (.mk receipt)
  if let ["captured-fit",manifest,cell,receipt,database,workspace] := args then
    return ← auditCapturedFit (.mk manifest) (.mk cell) (.mk receipt) (some (.mk database,.mk workspace))
  let (database,workspace,report,cell,growing) ← match args with
    | [database,workspace,report,cell] => pure (database,workspace,report,cell,none)
    | [database,workspace,report,cell,growing] => pure (database,workspace,report,cell,some growing)
    | _ => throw (IO.userError "expected DB, source workspace, frozen evidence, first-hook directory and optional growing DB")
  let cell := FilePath.mk cell
  let source ← DB.PageMap.pin (.mk database)
  let audit ← readJson (.mk report)
  let result ← readJson (cell / "result.json")
  let body ← IO.FS.readFile (cell / "body.txt")
  let recorded ← IO.ofExcept (result.getObjValAs? String "sourceRoot")
  unless audit.getObjValD "head" == toJson source.head &&
      result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) do
    throw (IO.userError "foreign source, report or rendered body")
  if let some database := growing then
    checkPublication source (← DB.PageMap.pin (.mk database)) recorded
  else unless source.head.root.any (·.checksum == recorded) do
    throw (IO.userError "different frozen publication")
  let #[topic] := (← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")).filter fun t =>
    t.getObjValD "topic" == result.getObjValD "topic" | throw (IO.userError "ambiguous frozen topic")
  let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let mut offered := Json.null
  let mut windowEvidence := Json.null
  let mut sourceSelection := Json.null
  let mut receiptChecked := false
  for entry in ← (cell / "reader/receipts").readDir do
    let req ← readJson (entry.path / "request.json")
    unless (req.getObjValD "data").getObjValD "event" == toJson "UserPromptSubmit" do continue
    let window ← readJson (entry.path / "window-evidence.json")
    let publication ← readJson (entry.path / "published.json")
    let published := publication.getObjValD "data"
    let raw ← IO.ofExcept (published.getObjValAs? String "output")
    let stdout ← IO.ofExcept (Json.parse raw)
    let receiptId := toJson entry.fileName
    unless !receiptChecked && #[req,window,publication].all (fun row => row.getObjValD "receipt" == receiptId) &&
        (window.getObjValD "data").getObjValD "publications" == toJson #[recorded] &&
        published.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) &&
        published.getObjValD "replyComplete" == toJson true &&
        (stdout.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body do
      throw (IO.userError "foreign source selection receipt")
    receiptChecked := true
    windowEvidence := window.getObjValD "data"
    let path := entry.path / "source-selection.json"
    if ← path.pathExists then
      let receipt ← readJson path
      unless receipt.getObjValD "receipt" == receiptId do throw (IO.userError "foreign source selection receipt")
      sourceSelection := receipt.getObjValD "data"
      if let .ok ranges := sourceSelection.getObjValAs? (Array Range) "offeredRanges" then
        unless ranges.all Range.valid do throw (IO.userError "invalid offered union")
        offered := toJson (RequiredDelivery.assess frozen ranges)
  unless receiptChecked do throw (IO.userError "missing actual hook publication receipt")
  let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
  let outcomeReplay := (← IO.getEnv "EGGSHELL_STUDY_ROUND_OUTCOMES") == some "1"
  let (documents,reads) ← OriginalEvidence.loadEvidence source
  let bound ← bindings.mapM fun item => IO.ofExcept (item.getObjValAs? Read "read")
  let originals := reads ++ bound
  let proven := Synapses.Extraction.presented body documents originals
  let shown := proven.ranges ++ (originals.filter (fun read => proven.coversBinding read.binding)).map (·.source)
  let published := if outcomeReplay then
    let owners := Std.HashSet.ofArray (proven.bindings.map fun (owner,_,_) => owner)
    Std.HashSet.ofArray (documents.filterMap fun doc => do
      guard (doc.native && owners.contains doc.owner && !proven.uncertainOwners.contains doc.owner)
      let raw ← doc.source
      return ObservationContext.originalSubject doc.work raw)
    else {}
  let displayed ← OriginalEvidence.displayedOriginals (.mk workspace) source.head.identity documents frozen bindings body
  let strict := RequiredDelivery.assess frozen shown
  let verified := RequiredDelivery.assess frozen (shown ++ displayed.ranges)
  let (traced,witness) ← if growing.isNone && sourceSelection != Json.null then
    IO.ofExcept (evidenceStages frozen documents bound windowEvidence sourceSelection
      ((← IO.getEnv "EGGSHELL_STUDY_BALANCE_SOURCE_BLOCKS") == some "1")
      outcomeReplay published ((← IO.getEnv "EGGSHELL_STUDY_ROUND_VISIBLE_OUTCOMES") == some "1"))
    else pure (Json.null,none)
  let payload ← match witness with
    | none => pure Json.null
    | some ranges => witnessPayload source (.mk workspace) frozen documents (reads ++ bound) bindings ranges
  IO.println (Json.mkObj [("topic",result.getObjValD "topic"),("bodySha256",result.getObjValD "bodySha256"),
    ("sourceRoot",result.getObjValD "sourceRoot"),("strict",toJson strict),("withDisplayedOriginals",toJson verified),
    ("offeredUnion",offered),
    ("stages",traced),
    ((if outcomeReplay then "outcomeRoundSourcePayload" else "frozenWitnessPayload"),payload),
    ("bindings",toJson displayed.bindings)]).compress

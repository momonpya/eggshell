import benchmarks.Runner.TransportSupport
import benchmarks.Runner.OriginalEvidence
import Eggshell.Retrieval.Synapses.SynapseIndex
import Eggshell.Retrieval.Synapses.SynapseProvenance
import Eggshell.Retrieval.Source.CanonicalSourceDelivery
import Eggshell.Retrieval.Source.CanonicalSourceCache
import benchmarks.Runner.EvidenceGaps

open Lean System Eggshell DB Synapses

private structure ReadSpec where
  path : String
  first : Nat
  last : Nat
  anchor : Option String := none
  deriving FromJson

private structure Capture where
  topic : String
  reads : Array ReadSpec
  checkout : Option String := none
  deriving FromJson

private structure Question where
  prompt : String
  paraphrase : String
  required : Array Research.OriginalEvidence.Reference
  deriving FromJson

private def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

private def load (file : FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile file))

private def checked (process : IO.Process.SpawnArgs) (input : Option String := none) : IO String := do
  let reply ← IO.Process.output process input
  check (reply.exitCode == 0) s!"{process.cmd} {process.args} failed: {reply.stderr} {reply.stdout}"
  return reply.stdout

private def surveyWorkspace (root : FilePath) (subdirectory : Option String) : IO FilePath := do
  let some relative := subdirectory | return root
  check (safeRelative relative) "invalid survey checkout directory"
  let root ← IO.FS.realPath root
  let workspace ← IO.FS.realPath (root / relative)
  check (workspace.toString.startsWith (root.toString ++ "/"))
    "survey checkout leaves the supplied source directory"
  return workspace

private def capture (workspace root executable : FilePath) (plan : Array Capture) : IO Unit := do
  check (!plan.isEmpty && plan.all fun session => !session.topic.trimAscii.isEmpty && !session.reads.isEmpty)
    "capture needs nonempty sessions and reads"
  let config := root / "config.toml"
  let database := root / "work.egg"
  check (!(← database.pathExists) && !(← config.pathExists)) "capture needs a fresh trial directory"
  discard <| PageMap.create database (Persistence.valueToJson (.text "source survey")).compress
  let state := root / "writer"
  IO.FS.createDirAll state
  IO.FS.writeFile config
    ("default = \"work\"\n[eggs]\nproject = " ++ (toJson database.toString).compress ++
      "\n[profiles.work]\nread = [\"project\"]\nwrite = \"project\"\n")
  let process : IO.Process.SpawnArgs := {
    cmd := executable.toString, cwd := some workspace,
    env := #[("EGGSHELL_PREFIX", some executable.parent.get!.parent.get!.toString),
      ("EGGSHELL_CONFIG", some config.toString), ("EGGSHELL_DATA_ROOT", some state.toString),
      ("EGGSHELL_PROFILE", some "work"), ("CODEX_THREAD_ID", none), ("CODEX_TURN_ID", none)] }
  let mut occurrences : Array Occurrence := #[]
  try
    for (session, index) in plan.zipIdx do
      let workspace ← surveyWorkspace workspace session.checkout
      let process := { process with cwd := some workspace }
      let chat := s!"capture-{index}"
      let turn := "source-survey"
      let event := fun name fields => do
        let request := Json.mkObj ([("cwd", toJson workspace.toString), ("session_id", toJson chat),
          ("turn_id", toJson turn), ("hook_event_name", toJson name)] ++ fields)
        let response ← checked {process with args := #["codex-hook"]} (some request.compress)
        IO.ofExcept (Json.parse response)
      discard <| event "SessionStart" []
      discard <| event "UserPromptSubmit" [("prompt", toJson session.topic)]
      let observe := fun id command => do
        let fields := [("tool_name", toJson "functions.exec_command"), ("tool_use_id", toJson (id : String)),
          ("tool_input", Json.mkObj [("cmd", toJson command)])]
        let before ← event "PreToolUse" fields
        check ((before.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" != toJson "deny")
          "capture unexpectedly tried to reuse the exact operation"
        let output ← checked {cmd := "/bin/sh", args := #["-c", command], cwd := some workspace}
        discard <| event "PostToolUse" (fields ++ [("tool_response", Json.mkObj
          [("output", toJson output), ("exit_code", toJson (0 : Nat))])])
        return output
      for (spec, tool) in session.reads.zipIdx do
        let {path, first, last, anchor} := spec
        check (safeRelative path && !path.startsWith "-" && path.toList.all (fun c =>
          c.isAlphanum || "/_.-".contains c) && first > 0 && first ≤ last) "invalid read declaration"
        let start ← match anchor with
          | none => pure first
          | some line => do
            check (!line.isEmpty && line.toList.all fun c => c.isAlphanum || " _.-".contains c)
              "invalid literal locator"
            let id := s!"locate-{tool}"
            let found ← observe id s!"rg -nH --no-config -Fx -e '{line}' -- {path}"
            let [file, row, content] := found.trimAsciiEnd.toString.splitOn ":"
              | throw (IO.userError s!"locator did not return a unique original for {path}")
            let some start := row.toNat? | throw (IO.userError s!"invalid locator position for {path}")
            check (file == path && start == first && content == line)
              s!"locator changed after freezing {path}:{first}"
            occurrences := occurrences.push ⟨chat, turn, id⟩
            pure start
        let id := s!"read-{tool}"
        let output ← observe id s!"nl -ba {path} | sed -n '{start},{last}p'"
        check (!output.isEmpty && (output.splitOn "\n").length == last - first + 2)
          s!"read did not capture every declared line of {path}:{first}-{last}"
        occurrences := occurrences.push ⟨chat, turn, id⟩
      discard <| event "Stop" []
      discard <| event "SessionEnd" []
  finally
    try discard <| checked {process with args := #["codex-daemon", "shutdown"]}
    finally discard <| checked {process with args := #["publication-control", "shutdown"]}
  let snapshot ← PageMap.pin database
  let stored ← Provenance.records snapshot
  let published := Std.HashSet.ofArray (stored.map (·.origin.occurrence))
  check (occurrences.all published.contains) "native capture is missing a portable source observation"
  IO.println ((Json.mkObj [("captured", toJson occurrences.size), ("head", toJson snapshot.head)]).compress)

private def freeze (workspace root file : FilePath) (natural := false) : IO Unit := do
  let database := root / "work.egg"
  let source ← PageMap.pin database
  let questions ← IO.ofExcept ((← load file).getObjValAs? (Array Question) "questions")
  check (if natural then !questions.isEmpty else questions.size == 3) "invalid number of question groups"
  let (documents, reads) ← Research.OriginalEvidence.loadEvidence source
  let output := root / "questions"
  check (!(← output.pathExists) && !(← (root / "freeze.json").pathExists) &&
    !(← (root / "paraphrases.json").pathExists)) "the trial already has frozen questions"
  let mut topics := #[]
  let mut prompts := #[]
  let mut coverage := #[]
  for (question,index) in questions.zipIdx do
    let resolved ← Research.OriginalEvidence.resolve workspace source.head.identity documents reads question.required
    let stored ← IO.ofExcept (Research.RequiredDelivery.freeze resolved.requirements (resolved.reads.map (·.source)))
    check ((natural || (stored.initiallyUnavailable.isEmpty && stored.units.size == question.required.size)) &&
      !question.required.isEmpty && !question.prompt.trimAscii.isEmpty && !question.paraphrase.trimAscii.isEmpty &&
      question.prompt != question.paraphrase)
      s!"question {index+1} does not have all its declared originals"
    let base := Sha256.hex question.prompt.toUTF8
    topics := topics.push (Json.mkObj [("topic", toJson (index+1)), ("items", toJson stored),
      ("bindings", toJson resolved.bindings)])
    prompts := prompts.push (Json.mkObj [("baseSha256", toJson base), ("prompt", toJson question.paraphrase)])
    coverage := coverage.push stored.units.size
  check ((← PageMap.pin database).head == source.head) "coverage audit changed the source publication"
  IO.FS.createDir output
  for (question,index) in questions.zipIdx do
    IO.FS.writeFile (output / s!"{index+1}.txt") question.prompt
  IO.FS.writeFile (root / "freeze.json") (Json.mkObj [
    ("storedOriginals", Json.mkObj [("head", toJson source.head), ("topics", toJson topics)]),
    ("followupPromptSha256", toJson (questions.map fun question => Sha256.hex question.prompt.toUTF8))]).compress
  IO.FS.writeFile (root / "paraphrases.json") (Json.mkObj [
    ("sourceRoot", toJson (source.head.root.map (·.checksum))), ("prompts", toJson prompts)]).compress
  IO.println ((Json.mkObj [("documents", toJson documents.size), ("verifiedOriginals", toJson coverage)]).compress)

private def auditLocators (root : FilePath) (plan : Array Capture) : IO Unit := do
  let source ← PageMap.pin (root / "work.egg")
  let some index ← Synapses.Index.openShared? source
    | throw (IO.userError "missing checked graph for the frozen publication")
  let recorded := Std.HashSet.ofArray ((← Provenance.records source).map (·.origin.occurrence))
  let mut pairs := #[]
  for (session, indexNumber) in plan.zipIdx do
    for (spec, tool) in session.reads.zipIdx do
      unless spec.anchor.isSome do continue
      let start := s!"capture-{indexNumber}"
      let producer : Occurrence := ⟨start, "source-survey", s!"locate-{tool}"⟩
      let consumer : Occurrence := ⟨start, "source-survey", s!"read-{tool}"⟩
      check (recorded.contains producer && recorded.contains consumer)
        "either side of the locator is missing in the publication"
      let facts ← index.maintenanceFacts (.consumer consumer)
      let edges := facts.filterMap fun fact => match fact with
        | .consumed edge => some edge
        | _ => none
      let intended := edges.filter (·.producer == producer)
      pairs := pairs.push (Json.mkObj [("read", toJson consumer),
        ("path", toJson spec.path), ("first", toJson spec.first),
        ("matched", toJson (intended.map (·.kind))),
        ("competing", toJson ((edges.filter (·.producer != producer)).map (·.kind))),
        ("matchedFileRows", toJson (intended.flatMap fun edge =>
          edge.rows.filter fun row => row.file?.any (·.relative == spec.path) &&
            row.first ≤ spec.first && spec.first ≤ row.last))])
  check ((← PageMap.pin source.directory).head == source.head) "the source publication changed"
  IO.println ((Json.mkObj [("source", toJson source.head), ("pairs", toJson pairs)]).compress)

private def scoreBody (workspace database manifest : FilePath) (index : Nat) (path : FilePath) (sha : String) := do
  let body ← IO.FS.readFile path
  let pinned ← PageMap.pin database
  let root := (← load manifest).getObjValD "storedOriginals"
  check (root.getObjValD "head" == toJson pinned.head && Sha256.hex body.toUTF8 == sha)
    "hook body or source publication differs from the receipt"
  let topics ← IO.ofExcept (root.getObjValAs? (Array Json) "topics")
  let #[topic] := topics.filter (fun (item : Json) => item.getObjValD "topic" == toJson index)
    | throw (IO.userError "ambiguous or unknown topic")
  let frozen ← IO.ofExcept (topic.getObjValAs? Research.RequiredDelivery.Frozen "items")
  let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
  let (docs,reads) ← Research.OriginalEvidence.loadEvidence pinned
  let original ← Research.OriginalEvidence.displayedOriginals workspace pinned.head.identity docs frozen bindings body
  let literal ← bindings.mapM fun (entry : Json) => IO.ofExcept (entry.getObjValAs? Read "read")
  check (literal.all (fun (r : Read) => r.valid && r.binding.database == pinned.head.identity))
    "frozen literal binding does not belong to this snapshot"
  let grounded := Research.OriginalEvidence.groundedRanges body docs (reads ++ literal)
  IO.println (toJson (Research.RequiredDelivery.assess frozen (grounded ++ original.ranges))).compress

private structure RouteSample where
  name : String
  topic : Nat
  owners : Array String
  deriving FromJson

/-- Render only previously chosen owners, then inspect that packet against the
frozen originals. No frozen range is an input to the renderer. -/
private def auditRoutedPackets (workspace database freeze choices : FilePath) : IO Unit := do
  let source ← PageMap.pin database
  let frozen := (← load freeze).getObjValD "storedOriginals"
  check (frozen.getObjValD "head" == toJson source.head) "routing used another source publication"
  let topics ← IO.ofExcept (frozen.getObjValAs? (Array Json) "topics")
  let routes ← IO.ofExcept (fromJson? (α := Array RouteSample) (← load choices))
  let some cache ← CanonicalSource.Cache.pinShared? source |
    throw (IO.userError "missing checked original rows for this publication")
  let (documents,_) ← Research.OriginalEvidence.loadEvidence source
  let known := Std.HashSet.ofArray (documents.filter (·.native) |>.map (·.owner))
  let measured ← routes.mapM fun route => do
    let started ← IO.monoMsNow
    check (route.owners.all known.contains) "routing proposed a foreign or non-native owner"
    let registry ← cache.registryForOwners (Std.HashSet.ofArray route.owners)
    let allowed := Std.HashSet.ofArray (route.owners.map (source.head.identity, ·))
    let picked := CanonicalSource.Delivery.byOwner registry allowed
    let rows ← IO.ofExcept (CanonicalSource.Delivery.merge (picked.toArray.flatMap (·.2)))
    let part : CanonicalSource.Delivery.Part := ⟨rows,""⟩
    let text := if rows.isEmpty then "" else part.render
    let fits := text.length ≤ 120000 && text.utf8ByteSize ≤ 480000
    let body := if fits then text else ""
    let renderMs := (← IO.monoMsNow) - started
    let #[topic] := topics.filter (fun item => item.getObjValD "topic" == toJson route.topic) |
      throw (IO.userError "unknown frozen routing question")
    let items ← IO.ofExcept (topic.getObjValAs? Research.RequiredDelivery.Frozen "items")
    let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
    let seen ← Research.OriginalEvidence.displayedOriginals workspace source.head.identity documents
      items bindings body
    let result := Research.RequiredDelivery.assess items seen.ranges
    return Json.mkObj [("name",toJson route.name),("owners",toJson route.owners),
      ("chars",toJson body.length),("bytes",toJson body.utf8ByteSize),("bodySha256",toJson (Sha256.hex body.toUTF8)),
      ("rows",toJson rows.size),("fits",toJson fits),("renderMs",toJson renderMs),("coverage",toJson result)]
  check ((← PageMap.pin database).head == source.head) "route audit changed the source publication"
  IO.println (toJson measured).compress

private def judgmentScores (count : Nat) (body reply : Json) : IO (Array Float) := do
  check (reply.getObjValD "requestSha256" == toJson (Sha256.hex body.compress.toUTF8)) "changed judgment input"
  let rows ← IO.ofExcept ((reply.getObjValD "response").getObjValAs? (Array Json) "results")
  check (rows.size == count) "incomplete gap judgment"
  let mut scores := Array.replicate rows.size (0 : Float)
  let mut seen : Std.HashSet Nat := {}
  for row in rows do
    let index ← IO.ofExcept (row.getObjValAs? Nat "index")
    let value ← IO.ofExcept (row.getObjValAs? Float "relevance_score")
    check (index < rows.size && !seen.contains index && value.isFinite && 0 ≤ value && value ≤ 1) "invalid gap judgment"
    scores := scores.set! index value
    seen := seen.insert index
  return scores

private def rankRepairs (offers : Array Research.EvidenceGaps.Offer) (body reply : Json) :
    IO (Array Research.EvidenceGaps.Offer × Array Research.EvidenceGaps.Offer) := do
  let scores ← judgmentScores (2*offers.size) body reply
  let order := fun (weight : Nat → Float) (accept : Nat → Bool) =>
    ((offers.zipIdx.filter fun (_,i) => accept i).qsort fun (_,a) (_,b) =>
      weight a > weight b || (weight a == weight b && a < b)).map Prod.fst
  let marginal := fun i => scores[2*i]!-scores[2*i+1]!
  return (order (fun i => scores[2*i]!) (fun _ => true), order marginal (fun i => marginal i > 0))

private def rankPieces (groups : Array (Research.EvidenceGaps.Offer × Array String))
    (scores : Array Float) : Array Research.EvidenceGaps.Offer := Id.run do
  let mut first := 0
  let mut weighted := #[]
  for (offer,documents) in groups do
    let limit := first + documents.size
    let best := (scores.extract first limit).foldl max 0
    weighted := weighted.push (offer,best,first)
    first := limit
  return (weighted.qsort fun (_,a,i) (_,b,j) => a > b || (a == b && i < j)).map (·.1)

private def auditEvidenceGaps (workspace database freeze : FilePath) (cells : List String)
    (questions : Array Question := #[]) (judgments : Array Json := #[]) (reach : Bool := false)
    (pieces : Bool := false) : IO Unit := do
  let source ← PageMap.pin database
  let frozen := (← load freeze).getObjValD "storedOriginals"
  check (frozen.getObjValD "head" == toJson source.head) "routing used another source publication"
  let topics ← IO.ofExcept (frozen.getObjValAs? (Array Json) "topics")
  let some cache ← CanonicalSource.Cache.pinShared? source |
    throw (IO.userError "missing checked original rows for this publication")
  let (documents,reads) ← Research.OriginalEvidence.loadEvidence source
  let prompts := questions.flatMap fun question => #[question.prompt,question.paraphrase]
  let measured ← cells.mapM fun directory => do
    let cell : FilePath := .mk directory
    let result ← load (cell / "result.json")
    let hook ← load (cell / "UserPromptSubmit.json")
    let body ← IO.FS.readFile (cell / "body.txt")
    let context ← IO.ofExcept ((hook.getObjValD "hookSpecificOutput").getObjValAs? String "additionalContext")
    check (body == context && result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) &&
      result.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum))) "changed native hook input"
    let allowed := Std.HashSet.ofArray ((Extraction.sharedSpellings body).flatMap fun row =>
      row.origins.filterMap fun (database,owner,_,_) => if database == source.head.identity then some owner else none)
    let started ← IO.monoMsNow
    let registry ← cache.registryForOwners allowed
    let anchors := Research.EvidenceGaps.checkedSpellings registry body
    let repair ← IO.ofExcept (Research.EvidenceGaps.expand anchors registry (6000-1) (24000-1))
    let supplemental := if repair.packet.rows.isEmpty then "" else "\n" ++ repair.packet.render
    let elapsedMs := (← IO.monoMsNow)-started
    let #[topic] := topics.filter (fun item => item.getObjValD "topic" == result.getObjValD "topic") |
      throw (IO.userError "unknown frozen question")
    let items ← IO.ofExcept (topic.getObjValAs? Research.RequiredDelivery.Frozen "items")
    let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
    let inspect := fun text => do
      let verified ← Research.OriginalEvidence.displayedOriginals workspace source.head.identity documents items bindings text
      return Research.RequiredDelivery.assess items (Research.OriginalEvidence.groundedRanges text documents reads ++ verified.ranges)
    let before ← inspect body
    check (toJson before == result.getObjValD "coverage") "baseline coverage differs from the captured audit"
    if reach then do
      let inspectRows := fun (rows : Array (Array CanonicalSource.StoredRow)) => do
        let rows ← IO.ofExcept (CanonicalSource.Delivery.merge rows.flatten)
        let part : CanonicalSource.Delivery.Part := ⟨rows,""⟩
        inspect (body ++ "\n" ++ part.render)
      let fullGaps := Research.EvidenceGaps.locateWithin anchors (fun _ _ => true)
      let localGaps := Research.EvidenceGaps.locate anchors
      let originals := Research.EvidenceGaps.offers (localGaps.extract 0 64) registry
      let scorable := originals.filter fun offer =>
        (Research.EvidenceGaps.readingPair anchors offer).1.utf8ByteSize ≤ 3400
      let gapRows := fun (offers : Array Research.EvidenceGaps.Offer) => offers.map (·.originalRows.rows)
      let fullOffers := Research.EvidenceGaps.offers fullGaps registry
      let localOffers := Research.EvidenceGaps.offers localGaps registry
      let seen := Std.HashSet.ofArray <| anchors.flatMap fun row => row.origins.map fun origin =>
        (row.key.file,CanonicalSource.Packet.readOrigin origin)
      let sameReads := registry.store.filterMap fun row =>
        let origins := row.origins.filter fun origin =>
          seen.contains (row.key.file,CanonicalSource.Packet.readOrigin origin)
        if origins.isEmpty then none else some {row with origins}
      let withScorable ← inspectRows (gapRows scorable)
      let withLocal ← inspectRows (gapRows localOffers)
      let withFull ← inspectRows (gapRows fullOffers)
      let withRead ← inspectRows #[sameReads]
      let withOwner ← inspectRows #[registry.store]
      return Json.mkObj [("topic",result.getObjValD "topic"),("promptSha256",result.getObjValD "promptSha256"),
        ("bodySha256",result.getObjValD "bodySha256"),("baseline",toJson before),
        ("scorableCount",toJson scorable.size),("localCount",toJson localOffers.size),
        ("twoAnchorCount",toJson fullOffers.size),("visibleReadRows",toJson sameReads.size),
        ("scorable",toJson withScorable),("pageBounded",toJson withLocal),("allTwoAnchors",toJson withFull),
        ("visibleReads",toJson withRead),("visibleOwners",toJson withOwner)]
    let after ← inspect (body ++ supplemental)
    let compact := Research.EvidenceGaps.compact body
    let compactCoverage ← inspect compact
    check (toJson compactCoverage == toJson before) "numbering rewrite changed verified original evidence"
    let fits := fun (text : String) => compact.length+text.length ≤ 120000 &&
      compact.utf8ByteSize+text.utf8ByteSize ≤ 480000
    let grade (offers : Array Research.EvidenceGaps.Offer) := do
      let chosen ← IO.ofExcept (Research.EvidenceGaps.fit anchors repair.considered offers (6000-1) (24000-1))
      let text := if chosen.packet.rows.isEmpty then "" else "\n" ++ chosen.packet.render
      let fitted ← if fits text then pure chosen else
        IO.ofExcept (Research.EvidenceGaps.fit anchors repair.considered offers
          (min (6000-1) (120000-compact.length-1)) (min (24000-1) (480000-compact.utf8ByteSize-1)))
      let combined := compact ++ (if fitted.packet.rows.isEmpty then "" else "\n" ++ fitted.packet.render)
      check (combined.length ≤ 120000 && combined.utf8ByteSize ≤ 480000) "ranked gaps exceed the original envelope"
      return Json.mkObj [("chosen",toJson chosen.chosen),("rows",toJson chosen.packet.rows.size),
        ("supplementalChars",toJson text.length),("fitsAfterCompaction",toJson (fits text)),
        ("coverage",toJson (← inspect (compact ++ text))),("fittedChars",toJson combined.length),
        ("fittedCoverage",toJson (← inspect combined)),("fittedGaps",toJson fitted.gaps)]
    let numerical ← if prompts.isEmpty then pure [] else do
      let digest ← IO.ofExcept (result.getObjValAs? String "promptSha256")
      let some question := prompts.find? (fun text => Sha256.hex text.toUTF8 == digest) |
        throw (IO.userError "unknown recorded question wording")
      check (question.utf8ByteSize ≤ 512) "question exceeds research judgment input"
      if pieces then do
        let intervals := (Research.EvidenceGaps.locate anchors).extract 0 64
        let offers := Research.EvidenceGaps.offers intervals registry
        let groups := offers.filterMap fun offer =>
          (Research.EvidenceGaps.judgmentPieces anchors offer 3400).map ((offer,·))
        let candidates := groups.flatMap (·.2)
        check (!candidates.isEmpty && candidates.size ≤ 64 &&
          candidates.all (·.utf8ByteSize ≤ 3400)) "piece judgment candidate domain is out of bounds"
        let request := Json.mkObj [("query",toJson question),("documents",toJson candidates),
          ("top_n",toJson candidates.size)]
        if judgments.isEmpty then
          pure [("request",Json.mkObj [("name",toJson digest),("body",request),("wire",toJson request.compress)])]
        else do
          let #[result] := judgments.filter (fun row => row.getObjValD "name" == toJson digest) |
            throw (IO.userError "missing numerical piece judgment")
          let scores ← judgmentScores candidates.size request result
          let ranked := rankPieces groups scores
          let split := groups.filter (fun (_,docs) => docs.size > 1)
          pure [("documents",toJson candidates.size),("intervals",toJson groups.size),
            ("splitIntervals",toJson (split.map fun (offer,docs) =>
              (offer.gap,docs.size,ranked.findIdx? (fun (candidate : Research.EvidenceGaps.Offer) =>
                candidate.gap == offer.gap)))),
            ("numericalMs",result.getObjValD "elapsedMs"),("joint",← grade ranked)]
      else do
        let offers := Research.EvidenceGaps.offers (Research.EvidenceGaps.locate anchors) registry
        let pairs := (offers.map fun offer => (offer,Research.EvidenceGaps.readingPair anchors offer)).filter fun (_,a,b) =>
          a.utf8ByteSize ≤ 3400 && b.utf8ByteSize ≤ 3400
        let originals := pairs.map Prod.fst
        let candidates := pairs.flatMap fun (_,a,b) => #[a,b]
        check (!candidates.isEmpty && candidates.size ≤ 128) "gap judgment candidate domain is out of bounds"
        let request := Json.mkObj [("query",toJson question),("documents",toJson candidates), ("top_n",toJson candidates.size)]
        if judgments.isEmpty then
          pure [("request",Json.mkObj [("name",toJson digest),("body",request)])]
        else do
          let #[result] := judgments.filter (fun row => row.getObjValD "name" == toJson digest) |
            throw (IO.userError "missing numerical gap judgment")
          let (joint,marginal) ← rankRepairs originals request result
          pure [("rankedGaps",toJson originals.size),("numericalMs",result.getObjValD "elapsedMs"),
            ("joint",← grade joint),("marginal",← grade marginal)]
    return Json.mkObj ([("topic",result.getObjValD "topic"),("promptSha256",result.getObjValD "promptSha256"),
      ("baselineSha256",result.getObjValD "bodySha256"),("considered",toJson repair.considered),
      ("checked",toJson repair.checked),("chosen",toJson repair.chosen),("rows",toJson repair.packet.rows.size),
      ("elapsedMs",toJson elapsedMs),("supplementalChars",toJson supplemental.length),
      ("freedChars",toJson (body.length-compact.length)),("fitsAfterCompaction",toJson (fits supplemental)),
      ("fitsCombined",toJson (decide (body.length+supplemental.length ≤ 120000 &&
        body.utf8ByteSize+supplemental.utf8ByteSize ≤ 480000))),("baseline",toJson before),("combinedCoverage",toJson after)] ++ numerical)
  check ((← PageMap.pin database).head == source.head) "gap audit changed the source publication"
  IO.println (toJson measured).compress

def main (arguments : List String) : IO Unit := do
  match arguments with
  | ["audit-transport-support", db, manifest] => Research.auditTransportSupport db manifest
  | ["capture", workspace, trial, executable, plan] =>
    capture (.mk workspace) (.mk trial) (.mk executable)
      (← IO.ofExcept ((← load (.mk plan)).getObjValAs? (Array Capture) "sessions"))
  | ["freeze", workspace, trial, questions] => freeze (.mk workspace) (.mk trial) (.mk questions)
  | ["freeze-natural", workspace, trial, questions] => freeze (.mk workspace) (.mk trial) (.mk questions) true
  | ["score-body", ws, db, manifest, topic, path, sha] => do
    let some index := topic.toNat? | throw (IO.userError "invalid topic")
    scoreBody (.mk ws) (.mk db) (.mk manifest) index (.mk path) sha
  | ["audit-locators", trial, plan] =>
    auditLocators (.mk trial) (← IO.ofExcept ((← load (.mk plan)).getObjValAs? (Array Capture) "sessions"))
  | ["audit-routed-packets", workspace, database, freeze, choices] =>
    auditRoutedPackets (.mk workspace) (.mk database) (.mk freeze) (.mk choices)
  | "audit-evidence-gaps" :: workspace :: database :: freeze :: cells =>
    auditEvidenceGaps (.mk workspace) (.mk database) (.mk freeze) cells
  | "audit-evidence-gap-reach" :: workspace :: database :: freeze :: cells =>
    auditEvidenceGaps (.mk workspace) (.mk database) (.mk freeze) cells (reach := true)
  | "audit-evidence-gap-pieces" :: workspace :: database :: freeze :: fixture :: numerical :: cells => do
    let questions ← IO.ofExcept ((← load (.mk fixture)).getObjValAs? (Array Question) "questions")
    let replies ← if numerical == "-" then pure #[] else
      IO.ofExcept ((← load (.mk numerical)).getObjValAs? (Array Json) "measurements")
    auditEvidenceGaps (.mk workspace) (.mk database) (.mk freeze) cells questions replies (pieces := true)
  | "audit-evidence-gap-judgment" :: workspace :: database :: freeze :: fixture :: numerical :: cells =>
    let questions ← IO.ofExcept ((← load (.mk fixture)).getObjValAs? (Array Question) "questions")
    let replies ← if numerical == "-" then pure #[] else
      IO.ofExcept ((← load (.mk numerical)).getObjValAs? (Array Json) "measurements")
    auditEvidenceGaps (.mk workspace) (.mk database) (.mk freeze) cells questions replies
  | _ => throw (IO.userError
    "capture WORKSPACE TRIAL EXECUTABLE PLAN, freeze WORKSPACE TRIAL QUESTIONS, audit-locators TRIAL PLAN, audit-routed-packets WORKSPACE DB FREEZE CHOICES, audit-evidence-gaps WORKSPACE DB FREEZE CELL..., or audit-evidence-gap-judgment WORKSPACE DB FREEZE FIXTURE NUMERICAL_OR_DASH CELL...")

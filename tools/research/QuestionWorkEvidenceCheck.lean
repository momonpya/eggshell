import Eggshell.Handoff
import Eggshell.KeyedSearchClient
import Eggshell.NativePublication
import Eggshell.SynapseLive
import tools.research.OriginalEvidence
import tools.research.QuestionWorkEvidence
import tools.research.StructuredWorkContrasts
import tools.research.ObservedWorkBridges
import Eggshell.ObservedReadRefinement
import tools.research.ObservedSelectionScores

namespace Eggshell.Research.QuestionWorkEvidenceCheck
open Lean System DB Synapses Synapses.Extraction Persistence.Store
open Eggshell.Research.QuestionWorkEvidence
open Eggshell.Research.StructuredWorkContrasts (Contrast)

private def assert (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

private def input (key value : String) : Json := Json.mkObj [(key,toJson value)]

private def runTool (root : FilePath) (name command : String) (args : Array String)
    (invocation : String) : IO Plugin.ToolEvent := do
  let executed ← IO.Process.output {cmd := command,args,cwd := some root}
  assert (executed.exitCode == 0) ("fixture source tool failed: " ++ executed.stderr)
  return {
    name := "shell",useId := name,input := (input "command" invocation).compress
    response := (Json.mkObj [("output",toJson executed.stdout),("exit_code",toJson (0 : Nat))]).compress}

private def publish (snapshot : PageMap.Snapshot) (root : FilePath) (session : String)
    (tools : List Plugin.ToolEvent) (offset : Nat := 0) (timed : Bool := true) : IO PageMap.Snapshot := do
  let turn := "seed"
  let inquiry := Sha256.hex session.toUTF8
  let domain := Sha256.hex (session ++ ":clock").toUTF8
  let knowledge ← Journal.knowledge snapshot [] false
  for (tool,localIndex) in tools.zipIdx do
    unless timed do continue
    let index := offset+localIndex
    let occurrence : Occurrence := ⟨session,turn,tool.useId⟩
    let start : Journal.Entry := ⟨⟨domain,2*index+1⟩,
      .start occurrence (Plugin.canonicalToolWork tool) inquiry knowledge,none⟩
    let finish : Journal.Entry := ⟨⟨domain,2*index+2⟩,
      .finish occurrence tool.name (Plugin.canonicalJson tool.input) (Plugin.canonicalJson tool.response) none,none⟩
    assert (← Journal.append snapshot start) "source start was not recorded"
    assert (← Journal.append snapshot finish) "source finish was not recorded"
  let pending : Plugin.PendingTurn := {
    sessionId := session,turnId := turn,cwd := root.toString,prompt := inquiry,profile := "work",
    semanticMatcher := none,read := [],write := some snapshot.directory.toString,
    handoffChars := 8000,projection := .automatic,tools}
  let planned ← Plugin.NativePublication.plan pending snapshot.directory
  let _ ← PageMap.withWriter snapshot fun writer => do
    let intern : Intern := ⟨writer,← IO.mkRef {}⟩
    let roots := tools.map (fun tool => (Plugin.compileOperationOutcomes (.text session) (.text turn) tool).2) ++
      Plugin.operationSourceReceipts pending
    let mut added := []
    for root in roots do
      let id ← intern.value root
      if (← writer.get (key "member" id)).isNone then added := id :: added
      discard <| intern.root root
    let provenanceChanged ← Plugin.NativePublication.stage planned intern
    if !added.isEmpty || provenanceChanged then writeChange writer ⟨added.reverse,[],false⟩
  return ← PageMap.pin snapshot.directory

private structure SourceExcerpt where
  path : String
  first : Nat
  last : Nat
  deriving FromJson

private structure CaptureSession where
  name : String
  reads : Array SourceExcerpt
  deriving FromJson

private structure SourceQuestion where
  prompt : String
  required : Array OriginalEvidence.Reference
  deriving FromJson

/-- Capture inputs and evaluation labels are two different files. Only the
capture plan can enter the work graph. Each read executes against the local
source tree and publishes its original tool result and source receipt. -/
private def captureSources (workspace database plan : FilePath) : IO Unit := do
  let json ← IO.ofExcept (Json.parse (← IO.FS.readFile plan))
  let sessions ← IO.ofExcept (json.getObjValAs? (Array CaptureSession) "sessions")
  assert (!sessions.isEmpty) "the capture plan contains no observations"
  let source ← PageMap.create database (Persistence.valueToJson (.text "source delivery study")).compress
  let mut current := source
  let mut seen : Std.HashSet String := {}
  for session in sessions do
    assert (!session.name.isEmpty && !seen.contains session.name && !session.reads.isEmpty)
      "empty or duplicate observation session"
    seen := seen.insert session.name
    let mut events := #[]
    for (excerpt,index) in session.reads.zipIdx do
      assert (safeRelative excerpt.path && excerpt.path.toList.all (fun c =>
        c.isAlphanum || "/_.-".contains c) && 0 < excerpt.first && excerpt.first ≤ excerpt.last)
        "invalid source excerpt"
      let command := s!"nl -ba {excerpt.path} | sed -n '{excerpt.first},{excerpt.last}p'"
      let evidence ← SourceEvidence.capture workspace (input "command" command) ((← IO.monoMsNow)+5000)
      assert (evidence.record.valid && evidence.record.files.length == 1)
        "original source fingerprint was not captured"
      let event ← runTool workspace s!"read-{index}" "/bin/sh" #["-c",command] command
      events := events.push {event with source := some evidence}
    current ← publish current workspace session.name events.toList
  IO.println (toJson current.head).compress

private def freezeSources (workspace database questions output : FilePath) : IO Unit := do
  let source ← PageMap.pin database
  let json ← IO.ofExcept (Json.parse (← IO.FS.readFile questions))
  let prompts ← IO.ofExcept (json.getObjValAs? (Array SourceQuestion) "questions")
  assert (prompts.size == 3 && prompts.all (fun question => !question.prompt.isEmpty && !question.required.isEmpty))
    "expected three declared source questions"
  let (documents,rows) ← OriginalEvidence.loadEvidence source
  let mut topics := #[]
  let directory := database.parent.get! / "questions"
  IO.FS.createDir directory
  for (question,index) in prompts.zipIdx do
    let resolved ← OriginalEvidence.resolve workspace source.head.identity documents rows question.required
    let frozen ← IO.ofExcept (RequiredDelivery.freeze resolved.requirements (resolved.reads.map (·.source)))
    assert (frozen.initiallyUnavailable.isEmpty && frozen.units.size == question.required.size)
      "some predeclared evidence lacks an independently verified original"
    topics := topics.push (Json.mkObj [("topic",toJson (index+1)),("items",toJson frozen),
      ("bindings",toJson resolved.bindings)])
    IO.FS.writeFile (directory / s!"{index+1}.txt") question.prompt
  assert ((← PageMap.pin database).head == source.head) "the evidence oracle altered the source DB"
  IO.FS.writeFile output (Json.mkObj [
    ("audit",Json.mkObj [("accepted",toJson true),("head",toJson source.head),("topics",toJson topics)]),
    ("followupPromptSha256",toJson (prompts.map fun question => Sha256.hex question.prompt.toUTF8))]).compress

/-- Compare each missing original against the recorded fit and admission.
Replay the provider against the pinned source to recover the order before
admission. Resolve original bodies only for origins of the missing ranges. -/
private def auditSourceStudy (root : FilePath) : IO Json := do
  let read := fun name => do
    IO.ofExcept (Json.parse (← IO.FS.readFile (root / name)))
  let trial := root / "trial"
  let source ← PageMap.pin (trial / "work.egg")
  let some canonical ← CanonicalSource.Cache.pin? source .database |
    throw (IO.userError "missing prepared original source")
  let manifest ← read "frozen.json"
  let frozen := manifest.getObjValD "audit"
  assert (frozen.getObjValD "head" == toJson source.head) "source differs from the frozen delivery study"
  let topics ← IO.ofExcept (frozen.getObjValAs? (Array Json) "topics")
  let prompts ← IO.ofExcept (manifest.getObjValAs? (Array String) "followupPromptSha256")
  let installation := trial / "prefix"
  let some (_ :: arguments) ← MiniLM.command installation |
    throw (IO.userError "missing installed numerical provider")
  let command := (installation / "libexec/eggshell").toString :: arguments
  let reader ← NodeReader.new source
  let provenance ← Provenance.state source
  let mut results := #[]
  for (entry,index) in topics.zipIdx do
    let topic := index+1
    let targets ← IO.ofExcept (entry.getObjValAs? RequiredDelivery.Frozen "items")
    let actual ← IO.ofExcept ((← read s!"hook-{topic}-1.json").getObjValAs? RequiredDelivery.Result "coverage")
    let active ← read s!"offers-{topic}.json"
    let admitted ← IO.ofExcept (active.getObjValAs? (Array Range) "ranges")
    let chosen ← read s!"selection-{topic}-1.json"
    let chosenFit ← IO.ofExcept (chosen.getObjVal? "scoredFit")
    let chosenFiles ← IO.ofExcept (chosenFit.getObjValAs? (Array File) "files")
    let chosenOriginals ← IO.ofExcept (chosenFit.getObjValAs? (Array (Option Original)) "originals")
    let nominated ← IO.ofExcept (chosen.getObjValAs? (Array String) "nominated")
    let transportable ← IO.ofExcept (chosen.getObjValAs? (Array String) "transportable")
    let measure := fun ranges => toJson (RequiredDelivery.assess targets ranges)
    let mut arms := #[]
    for arm in [0,1] do
      let fit ← if arm == 1 then pure chosen else read s!"selection-{topic}-0.json"
      let trace ← IO.ofExcept (fit.getObjVal? "scoredFit")
      let (offered,retained) ← IO.ofExcept (ObservedSelectionScores.retainedFootprints trace)
      arms := arms.push (Json.mkObj [("offered",measure offered),("retained",measure retained)])
    let mut rankByOwner : Std.HashMap Nat Nat := {}
    let mut replayNominations : Std.HashSet Nat := {}
    unless actual.missing.isEmpty do
      let question ← IO.FS.readFile (trial / "questions" / s!"{topic}.txt")
      assert (prompts[index]? == some (Sha256.hex question.toUTF8)) "source study question differs from the freeze"
      let some ranking ← KeyedSearchClient.nominate command #[source] question |
        throw (IO.userError "failed to replay the installed source-scoped provider")
      rankByOwner := Std.HashMap.ofList (ranking.ranked.zipIdx.map (fun (item,rank) => (item.choice.owner,rank+1)))
      replayNominations := Std.HashSet.ofList (ranking.related.map (·.choice.owner))
    let mut missing := #[]
    for unit in targets.units do
      unless actual.missing.contains unit.names do continue
      let expected := unit.alternatives.filter (·.file?.isSome)
      let registry ← canonical.registryFor expected
      let mut seen : Std.HashMap (File × String) Occurrence := {}
      for row in registry.unorderedRows do
        for origin in row.origins do seen := seen.insert (row.key.file,origin.binding.owner) origin.occurrence
      let mut pointers := #[]
      for ((file,owner),_) in seen do
        for pointer in ← ObservedReadRefinement.lookup canonical.blocks file owner do
          if expected.any (pointer.range.contains ·) then pointers := pointers.push (owner,pointer)
      let visibleFile := expected.any (fun range => range.file?.any chosenFiles.contains)
      let visibleWork := pointers.any (fun (_,pointer) =>
        chosenOriginals.any (fun original => original.any (·.work == pointer.work)))
      let stages ← (seen.toList.mergeSort (fun a b => a.1.2 ≤ b.1.2)).mapM fun ((_,owner),occurrence) => do
        let original ← Provenance.checkedAt? source provenance occurrence
        let node := original.map (·.origin.owner)
        if let some id := node then
          assert (Persistence.selectionKey (← reader.read id) == owner) "source provenance names a different owner"
        return Json.mkObj [("owner",toJson owner),("provenanceResolved",toJson node.isSome),
          ("providerReplayRank",toJson (node.bind fun id => rankByOwner[id]?)),
          ("providerReplayNominated",toJson (node.any replayNominations.contains)),
          ("hookNominated",toJson (nominated.contains owner)),("transportable",toJson (transportable.contains owner))]
      missing := missing.push (Json.mkObj [("names",toJson unit.names),("canonicalRows",toJson registry.atoms.size),
        ("ownerCount",toJson seen.size),("fileInFit",toJson visibleFile),
        ("refinementWorkInFit",toJson visibleWork),("publishedCoveringRefinements",toJson pointers),
        ("ownerStages",toJson stages)])
    results := results.push (Json.mkObj [("topic",toJson topic),("admittedRefinements",measure admitted),
      ("fit",toJson arms),("missing",toJson missing)])
  assert ((← PageMap.pin source.directory).head == source.head) "the source study audit changed the frozen publication"
  return toJson results

/-- Reachable native occurrences in either orientation of the frozen
consumption graph. Keep directions separate so chronology is visible. -/
private def consumptionReach (byOccurrence : Std.HashMap Occurrence (Array Occurrence))
    (roots : Array Occurrence) : Std.HashSet Occurrence := Id.run do
  let mut seen := Std.HashSet.ofArray roots
  let mut queue := seen.toArray
  let mut next := 0
  while next < queue.size do
    let occurrence := queue[next]!
    next := next+1
    for neighbor in byOccurrence.getD occurrence #[] do
      if !seen.contains neighbor then
        seen := seen.insert neighbor
        queue := queue.push neighbor
  return seen

/-- Inspect a small prepared publication and the exact first-hook receipts.
Global graph coverage, occurrence reach and offered ranges are independent
signals. Only the stored-context auditor establishes actual delivery. -/
private def auditPublishedLinks (database manifest : FilePath) (cells : List FilePath) : IO Json := do
  let read := fun (path : FilePath) => do IO.ofExcept (Json.parse (← IO.FS.readFile path))
  let source ← PageMap.pin database
  let frozen := (← read manifest).getObjValD "storedOriginals"
  assert (frozen.getObjValD "head" == toJson source.head) "different frozen publication"
  let some graph ← Index.openShared? source | throw (IO.userError "shared graph is unprepared")
  assert (graph.manifest.source == source.head && graph.manifest.facts ≤ 32768)
    "expected the exact prepared small publication"
  let facts ← Index.allFacts graph.index
  assert (facts.size == graph.manifest.facts) "fact count differs from the manifest"
  let (documents,reads) ← OriginalEvidence.loadEvidence source
  let roots := documents.foldl (fun found doc =>
    found.insert doc.owner ((found.getD doc.owner #[]) ++ doc.occurrences)) ({} : Std.HashMap String (Array Occurrence))
  let mut incoming : Std.HashMap Occurrence (Array Occurrence) := {}
  let mut outgoing : Std.HashMap Occurrence (Array Occurrence) := {}
  let mut rangeFacts := #[]
  let mut counts : Std.HashMap String Nat := {}
  for fact in facts do
    let (label,ranges) ← match fact with
      | .consumed edge => do
        incoming := incoming.insert edge.consumer ((incoming.getD edge.consumer #[]).push edge.producer)
        outgoing := outgoing.insert edge.producer ((outgoing.getD edge.producer #[]).push edge.consumer)
        pure ("consumed",edge.rows)
      | .supports support => pure ("supports",#[support.source])
      | .coquoted _ source => pure ("coquoted",#[source])
      | .read _ => pure ("read",#[])
      | .used _ => throw (IO.userError "private feedback in the shared graph")
    counts := counts.insert label (counts.getD label 0+1)
    rangeFacts := rangeFacts ++ ranges
  let topics ← IO.ofExcept (frozen.getObjValAs? (Array Json) "topics")
  let mut results := #[]
  for cell in cells do
    let result ← read (cell / "result.json")
    assert (result.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum)))
      "delivery is from another publication"
    let topic ← IO.ofExcept (result.getObjValAs? Nat "topic")
    let #[entry] := topics.filter (fun row => row.getObjValD "topic" == toJson topic)
      | throw (IO.userError "missing or ambiguous frozen topic")
    let required ← IO.ofExcept (entry.getObjValAs? RequiredDelivery.Frozen "items")
    let coverage ← IO.ofExcept (result.getObjValAs? RequiredDelivery.Result "coverage")
    let mut first := #[]
    for receipt in ← (cell / "reader" / "receipts").readDir do
      let request ← read (receipt.path / "request.json")
      if (request.getObjValD "data").getObjValD "event" == toJson "UserPromptSubmit" then
        first := first.push receipt.path
    let #[receipt] := first | throw (IO.userError "expected exactly one first-hook receipt")
    let selection := (← read (receipt / "source-selection.json")).getObjValD "data"
    let nominees ← IO.ofExcept (selection.getObjValAs? (Array String) "nominated")
    let starts := nominees.flatMap (fun owner => roots.getD owner #[])
    let nominated := Std.HashSet.ofArray starts
    let backward := consumptionReach incoming starts
    let forward := consumptionReach outgoing starts
    let checked := (← read (receipt / "synaptic-checked-prefix.json")).getObjValD "data"
    let #[walk] ← IO.ofExcept (checked.getObjValAs? (Array Json) "inputs")
      | throw (IO.userError "expected exactly one checked graph")
    assert (walk.getObjValD "index" == toJson graph.index.head) "hook used a different synaptic index"
    let offers ← IO.ofExcept (walk.getObjValAs? (Array Json) "checkedOffers")
    let offered := offers.filterMap fun offer => (offer.getObjValAs? Range "source").toOption
    let remaining := required.units.filterMap fun unit => do
      guard (coverage.missing.contains unit.names)
      let originals := reads.filter fun row => unit.alternatives.any (·.contains row.source)
      let coversFrom := fun (reachable : Std.HashSet Occurrence) =>
        unit.alternatives.any (fun target =>
          covered target ((originals.filter fun row => reachable.contains row.occurrence).map (·.source)))
      return Json.mkObj [("names",toJson unit.names),("savedRows",toJson originals.size),
        ("nominatedOccurrence",toJson (coversFrom nominated)),
        ("reverseConsumption",toJson (coversFrom backward)),("forwardConsumption",toJson (coversFrom forward)),
        ("globalSourceFact",toJson (unit.alternatives.any (covered · rangeFacts))),
        ("checkedHookOffer",toJson (unit.alternatives.any (covered · offered)))]
    results := results.push (Json.mkObj [("topic",toJson topic),("nominated",toJson nominees.size),
      ("nativeRoots",toJson starts.size),("reverseReach",toJson backward.size),("forwardReach",toJson forward.size),
      ("synapticComplete",walk.getObjValD "complete"),("checkedOffers",toJson offers.size),("undelivered",toJson remaining)])
  assert ((← PageMap.pin database).head == source.head) "publication changed during the graph audit"
  return Json.mkObj [("source",toJson source.head),("synapticIndex",toJson graph.index.head),
    ("factCounts",toJson (counts.toArray.qsort fun a b => a.1 < b.1)),("cases",toJson results)]

private def linkedProducerFixture (root workspace : FilePath) : IO Json := do
  assert (!(← root.pathExists) && workspace.isAbsolute) "expected a new linked-producer trial"
  IO.FS.createDirAll root
  IO.FS.createDirAll (workspace / "fixtures")
  IO.FS.writeFile (workspace / "fixtures/continuity.txt")
    "DRAIN_EVIDENCE: the old queue must stay mapped until drain latch N73 is observed.\n"
  let source ← PageMap.create (root / "work.egg")
    (Persistence.valueToJson (.text "literal producer evidence")).compress
  let jsonCall := fun name identifier (arguments response : Json) =>
    ({name,useId := identifier,input := arguments.compress,response := response.compress} : Plugin.ToolEvent)
  let checkResult := fun subject value =>
    Json.mkObj [("review",toJson subject),("outcome",toJson value)]
  let file ← runTool workspace "record-location" "rg" #["-n","--no-heading","DRAIN_EVIDENCE","fixtures"]
    "rg -n --no-heading DRAIN_EVIDENCE fixtures"
  let reviewFile : Plugin.ToolEvent := {
    name := "shell", useId := "inspect-queue-transition"
    input := (input "command" "inspect-queue-transition fixtures/continuity.txt:1").compress
    response := (checkResult "queue continuity and safe handover review"
      "The previous queue is retained through the validation window.").compress }
  let receipt := "peak.Q718!registered"
  let registered := jsonCall "mcp__catalog__registration" "catalog-record" Json.null (input "receipt" receipt)
  let reviewReceipt := jsonCall "mcp__rollover__audit" "review-rollover" (input "registration" receipt)
    (checkResult "midnight observability archive rollover audit" "The registered archive passed the rollover audit.")
  let marker := "edge.V310!accepted"
  let recorded := jsonCall "mcp__inventory__candidate" "observed-ref" Json.null (input "candidate" marker)
  let verify := jsonCall "mcp__sandbox__isolation" "inspect-isolation" (input "inventory_entry" marker)
    (checkResult "sandbox distinction and isolated build verification"
      "The isolated environment matched the inventory entry.")
  let cases := #[
    ("recorded queue work", file, reviewFile, "DRAIN_EVIDENCE: the old queue",
      "During the queue continuity and safe handover review, what was the original evidence about retaining the old queue?"),
    ("recorded rollover work", registered, reviewReceipt, receipt,
      "What original registration receipt was used in the midnight observability archive rollover audit?"),
    ("recorded isolation work", recorded, verify, marker,
      "Which observed inventory entry was checked in the sandbox distinction and isolated build verification?")]
  let mut source := source
  for (name,producer,consumer,_,_) in cases do
    source ← publish source workspace name [producer,consumer]
  let colliding := "same.REF!ambiguous"
  let first := jsonCall "mcp__synthetic__one" "ambiguous-1" Json.null (input "first" colliding)
  let second := jsonCall "mcp__synthetic__two" "ambiguous-2" Json.null (input "second" colliding)
  let ambiguous := jsonCall "mcp__synthetic__use" "ambiguous-use" (input "ref" colliding) (input "result" "recorded")
  source ← publish source workspace "ambiguous inputs" [first,second,ambiguous]
  for i in [:18] do
    let noise := jsonCall "mcp__daily__report" s!"other-report-{i}" (input "archive" s!"unrelated-{i}")
      (checkResult "daily queue continuity, archive rollover and isolated build checks" s!"control entry {i}")
    source ← publish source workspace s!"independent controls {i}" [noise]
  let replay ← Journal.refresh source .database ((← IO.monoMsNow)+10000) 64
  assert (replay.complete && replay.pending == 0)
    ("observed consumption was not published: " ++ (toJson replay).compress)
  let ready ← Recommend.prepare source
  let reader ← NodeReader.new source
  let readOwner := fun name (tool : Plugin.ToolEvent) => do
    let value := (Plugin.compileOperationOutcomes (.text name) (.text "seed") tool).2
    let some id ← findNode? source value | throw (IO.userError "missing recorded endpoint")
    let original ← reader.outcome (← reader.locateOutcome id)
    pure ({database := source.head.identity,original,provenance := []} : Transport.Owner)
  let directory := root / "questions"
  IO.FS.createDir directory
  let mut topics := #[]
  let mut prompts := #[]
  let mut addressed := 0
  for ((name,producer,consumer,literal,question),index) in cases.zipIdx do
    let anchor ← readOwner name consumer
    let owner ← readOwner name producer
    let doc ← IO.ofExcept owner.document
    let some raw := doc.source | throw (IO.userError "missing original output")
    let [before,_] := raw.splitOn literal | throw (IO.userError "fixture literal is missing or ambiguous")
    let first := before.length
    let limit := first+literal.length
    let occurrence : Occurrence := ⟨name,"seed",producer.useId⟩
    let range := Range.original (ObservationContext.originalSubject doc.work raw) first limit
    let witness : Read := {
      occurrence,source := range,binding := ⟨source.head.identity,doc.owner,doc.work,first,limit⟩}
    assert witness.valid "invalid fixture source interval"
    let frozen ← IO.ofExcept (RequiredDelivery.freeze #[⟨literal,#[range]⟩] #[range])
    let deadline := (← IO.monoMsNow)+8000
    let linked ← Transport.linkedOriginals ready #[(anchor,0)] {} none deadline
    assert (linked.any fun original => original.1.owner == doc.owner &&
      original.2.fragment.occurrence == occurrence &&
      original.2.fragment.binding.first ≤ first && limit ≤ original.2.fragment.binding.limit)
      "no exact linked excerpt covered the frozen original"
    addressed := addressed+linked.countP (fun original => original.2.fragment.address.isSome)
    assert ((← Transport.linkedOriginals ready #[(anchor,0)] (Std.HashSet.ofArray #[doc.owner]) none deadline).isEmpty)
      "an already admitted producer was offered again"
    assert ((← Transport.linkedOriginals ready #[(anchor,0)] {} (some 10000) deadline).isEmpty)
      "a previously accepted producer crossed the advisory frontier"
    topics := topics.push (Json.mkObj [("topic",toJson (index+1)),("items",toJson frozen),
      ("bindings",toJson #[Json.mkObj [("read",toJson witness)]])])
    prompts := prompts.push (Sha256.hex question.toUTF8)
    IO.FS.writeFile (directory / s!"{index+1}.txt") question
  let rejected ← readOwner "ambiguous inputs" ambiguous
  let some graph := ready.shared | throw (IO.userError "missing published consumption index")
  let ambiguousOccurrence : Occurrence := ⟨"ambiguous inputs","seed",ambiguous.useId⟩
  let ambiguousDeadline := (← IO.monoMsNow)+5000
  let alternatives ← graph.lookup (.consumer ambiguousOccurrence) 256 ambiguousDeadline
  let producers := alternatives.checked.foldl (fun (known : Std.HashSet Occurrence) fact =>
    match fact.fact with
    | .consumed edge => if edge.kind == .value then known.insert edge.producer else known
    | _ => known) {}
  assert (alternatives.complete && producers.size == 2) "the negative control has no two exact producers"
  assert ((← Transport.linkedOriginals ready #[(rejected,0)] {} none ((← IO.monoMsNow)+5000)).isEmpty)
    "competing original producers were treated as a unique dependency"
  IO.FS.writeFile (root / "frozen.json") (Json.mkObj [
    ("audit",Json.mkObj [("accepted",toJson true),("head",toJson source.head),("topics",toJson topics)]),
    ("followupPromptSha256",toJson prompts)]).compress
  assert ((← PageMap.pin source.directory).head == source.head) "linked lookup wrote to the original DB"
  return Json.mkObj [("topics",toJson topics.size),("jsonAddresses",toJson addressed),
    ("recordedConsumptions",toJson replay.consumed),("ambiguousSlotRejected",toJson true),
    ("acceptedFrontierRespected",toJson true)]

private def render (part : Part) : String :=
  let fragment : Plugin.DeliveryFragment := {
    first := part.binding.first, original := part.payload}
  "\nWORK GRAPH " ++ part.binding.owner ++ "\n  GROUNDED OUTCOME\n" ++ fragment.render true ++ "\n  TRACE\n"

private def referenceIndexFixture (path : FilePath) : IO Json := do
  assert (ObservedReferences.namedValue? "#define LIMIT_VALUE 24" == some "LIMIT_VALUE" &&
    ObservedReferences.namedValue? "const retryLimit: u32 = 4;" == some "retryLimit" &&
    (ObservedReferences.namedValue? "#define COMPUTE(x) (x)").isNone &&
    ObservedReferences.valueUses "trace(\"LIMIT_VALUE\") // LIMIT_VALUE" == ["trace"])
    "a quoted value or function-like directive changed reference extraction"
  let binding := "record(\"retry.max-count\", limits.retry.max_count, 3);"
  let field := "limits.retry.max_count"
  assert (ObservedReferences.labelledField? binding == some field &&
    (ObservedReferences.labelledField? "record(\"retry.min-count\", limits.retry.max_count, 3);").isNone &&
    (ObservedReferences.labelledField? "record(\"retry.max-count\", limits.retry.max_count, backup.retry.max_count);").isNone &&
    (ObservedReferences.labelledField? ("// " ++ binding)).isNone)
    "an absent or ambiguous association was indexed as a labelled field"
  assert ((ObservedReferences.observedUses "limits.retry.max_count; \"backup.retry.max_count\"" true).contains
      (.labelledField field) &&
    !(ObservedReferences.observedUses "limits.retry.max_count; \"backup.retry.max_count\" // other.retry.max_count" true).any
      (fun name => name == .labelledField "backup.retry.max_count" || name == .labelledField "other.retry.max_count"))
    "a quoted or commented path acquired source authority"
  let file : File := ⟨"config.h",String.ofList (List.replicate 64 'a'),32⟩
  let source : Range := ⟨.file file,1,1⟩
  let original : ObservedReferences.Target := ⟨.value "LIMIT_VALUE",source,"original",1⟩
  let row : ObservedFileRuns.Row := ⟨⟨file,2⟩,"label",#[source],binding⟩
  let #[target] := ObservedReferences.prepare 5 #[#[row]] #[] |
    throw (IO.userError "labelled field association was not indexed")
  assert (target.name == .labelledField field && target.source == ⟨.file file,2,2⟩ &&
    ObservedReferences.stillDeclares target.name binding)
    "indexed association did not retain the exact original row"
  let duplicate := {original with owner := "duplicate",node := 2}
  let changed := {file with fingerprint := String.ofList (List.replicate 64 'b')}
  let conflict := {original with source := ⟨.file changed,1,1⟩,owner := "conflict",node := 3}
  let index ← PageMap.create path "observed-reference-fixture"
  let post := fun w (target : ObservedReferences.Target) => do
    let term := ObservedReferences.bucket target.name
    ObservedOperationCache.storeRows w (term ++ ":" ++ target.owner) #[target]
    ObservedOperationCache.membership w term true
    let owner : ObservedOperationCache.OwnerKeys := ⟨target.owner,#[term],#[],#[],"work",#[],#[]⟩
    ObservedOperationCache.storeRows w "owner" #[owner] target.node
  let _ ← PageMap.withWriter index fun w => do
    post w original
    post w duplicate
    post w target
  let pinned ← PageMap.pin path
  let _ ← PageMap.withWriter pinned fun w => post w conflict
  let current ← PageMap.pin path
  let deadline := (← IO.monoMsNow)+5000
  assert ((← ObservedReferences.lookup pinned original.name deadline) == some original)
    "duplicate observations or the later publication changed the pinned declaration"
  assert ((← ObservedReferences.lookup pinned (.labelledField field) deadline) == some target &&
    (← ObservedReferences.lookup pinned (.labelledField "backup.retry.max_count") deadline).isNone)
    "a field reference resolved outside its recorded path"
  assert ((← ObservedReferences.lookup current original.name deadline).isNone)
    "two different immutable files were treated as one declaration"
  let _ ← PageMap.withWriter current fun w => ObservedOperationCache.eraseOwner w conflict.node
  let retracted ← PageMap.pin path
  assert ((← ObservedReferences.lookup retracted original.name deadline) == some original &&
      (← ObservedReferences.lookup current original.name deadline).isNone)
    "retraction changed an old reader or left a live ambiguous posting"
  let code := #["if (running) {","  int batch = LIMIT_VALUE;","  save_record(batch);",
    "  commit_record();","} else {","}"]
  let run := code.zipIdx.map fun (line,index) =>
    (⟨⟨file,index+1⟩,"caller",#[source],line⟩ : ObservedFileRuns.Row)
  let callers := ObservedCallers.prepareRun 4 run
  assert (callers.size == 2 && callers.all (fun (_,region) =>
    region.source.first == 1 && region.source.last == 5))
    "a closed caller range must include its value use and both calls"
  assert ((ObservedCallers.prepareRun 4 (run.extract 0 1 ++ run.extract 2 run.size)).isEmpty)
    "a caller range crossed an unobserved line"
  let visible := run.map fun row => (⟨row.key,row.code,#[]⟩ : CanonicalSource.StoredRow)
  let anchor := {file with relative := "storage.c"}
  let values := Std.HashSet.ofList ["LIMIT_VALUE"]
  let cues : ObservedCallers.Cues := ⟨anchor,Std.HashSet.ofList ["save_record","commit_record"],values⟩
  assert (ObservedCallers.supported #[cues] file visible &&
    !ObservedCallers.supported #[{cues with callees := Std.HashSet.ofList ["save_record"]}] file visible)
    "a single call substituted for independent saved caller evidence"
  let observed := #[
    "void save_record() {","  use(LIMIT_VALUE);","}","void commit_record() {","}"]
  let owned := observed.zipIdx.map fun (line,index) =>
    (⟨⟨anchor,index+1⟩,"published",#[source],line⟩ : ObservedFileRuns.Row)
  let first := ObservedCallers.prepareAnchors #[owned.extract 0 3]
  let second := ObservedCallers.prepareAnchors #[owned.extract 3 owned.size]
  assert ((ObservedCallers.mergeAnchors first).isEmpty &&
    ObservedCallers.supported (ObservedCallers.mergeAnchors (first ++ second)) file visible)
    "published observations did not corroborate a caller independently of the rendered rows"
  let newer := second.map fun row => {row with file := {row.file with fingerprint := changed.fingerprint}}
  assert ((ObservedCallers.mergeAnchors (first ++ newer)).isEmpty)
    "anchor fragments from different source images merged"
  let output : Original := ⟨"captured work",file.fingerprint,768⟩
  let some firstRow := run[0]? | throw (IO.userError "missing first sample row")
  let some secondRow := run[1]? | throw (IO.userError "missing second sample row")
  let original := #[{firstRow with sources := #[Range.original output 8 12]},
    {secondRow with sources := #[Range.original output 522 530]}]
  let some extent := ObservedCallers.originalSearchExtent 11 original |
    throw (IO.userError "original caller span lost its character coordinates")
  assert (extent.first == 20 && extent.limit == 542 && extent.overlaps 0 && extent.overlaps 1 &&
    !extent.overlaps 2 && !(ObservedCallers.SearchExtent.mk 512 513).overlaps 0)
    "caller span crossed a window boundary or forgot its Work prefix"
  return Json.mkObj [("literalExtraction",toJson true),("pinnedDeclaration",toJson true),
    ("competingFileImagesRejected",toJson true),("retractionKeepsPinnedView",toJson true),
    ("callerRangeAndCorroboration",toJson true),("publishedAnchors",toJson true),("originalWindowExtent",toJson true)]

private structure Case where
  label : String
  question : String
  includeText : Array String
  excludeText : Array String
  clauses : Nat
  deriving ToJson, Inhabited

private def cases : Array Case := #[
  ⟨"source-restart", "Which restart accumulator threshold takes effect?",
    #["guard_restart_accumulator","return 7183"],#["return 6241","4367","3929"],1⟩,
  ⟨"source-power", "Find the power hysteresis setting.",
    #["guard_power_hysteresis","return 6241"],#["return 7183","4367","3929"],1⟩,
  ⟨"log-sampling", "What did passive sampling calibration report?",
    #["passive sampling calibration","4367"],#["3929","return 7183","return 6241"],1⟩,
  ⟨"log-drain", "Find the observed active drain backpressure result.",
    #["active drain backpressure","3929"],#["4367","return 7183","return 6241"],1⟩,
  ⟨"mixed", "Which restart accumulator threshold takes effect? What did active drain backpressure report?",
    #["guard_restart_accumulator","return 7183","active drain backpressure","3929"],
    #["return 6241","4367"],2⟩]

private def containsText (body part : String) : Bool := (body.splitOn part).length > 1

private def compare (source : PageMap.Snapshot) (results : FilePath)
    (docs : Array Document) (catalogue : Catalogue source.head.identity) : IO (Array Json) := do
  let mut report := #[]
  for sample in cases do
    let start ← IO.monoMsNow
    let selected := select catalogue sample.question render (8000,24000)
    let actual := presented selected.body docs #[]
    assert (selected.clauses == sample.clauses && selected.covered == sample.clauses &&
      selected.parts.size == 2*sample.clauses)
      ("one or more conditions/results missing: " ++ sample.label ++ " visible=" ++ toString selected.covered)
    assert (selected.parts.all (actual.coversBinding ∘ (·.binding)) &&
      sample.includeText.all (containsText selected.body) &&
      sample.excludeText.all (fun text => !containsText selected.body text))
      ("literal observation packet does not distinguish the requested work: " ++ sample.label)
    let key := Sha256.hex selected.body.toUTF8
    IO.FS.writeFile (results / (sample.label ++ ".txt")) selected.body
    report := report.push (Json.mkObj [("case",toJson sample.label),
      ("elapsedMs",toJson ((← IO.monoMsNow)-start)),("bodySha256",toJson key),
      ("clauses",toJson selected.clauses),("parts",toJson selected.parts.size),
      ("bytes",toJson selected.body.utf8ByteSize)])
  let insufficient := select catalogue cases[0]!.question render (100,100)
  assert (insufficient.withWitness == 1 && insufficient.covered == 0 && insufficient.body.isEmpty)
    "a partial pair was delivered as covered"
  return report

private def archived (source : PageMap.Snapshot) :
    IO (Array Document × Array Fact × Catalogue source.head.identity) := do
  let some index ← Index.openShared? source | throw (IO.userError "no indexed native observations")
  let facts ← Index.allFacts index.index
  let reader ← NodeReader.new source
  let docs ← (← Build.entries source).mapM fun entry => Build.document reader entry.id
  let witnesses := prepare source.head.identity docs facts
  return (docs,facts,compile witnesses)

/-- Diagnostic only. Match the frozen original bindings against all paired
spans, without query admission or a delivery budget. -/
private def pairedSpans (catalogue : Catalogue database) : Presentation :=
  let bindings := (catalogue.witnesses.zip catalogue.signatures).flatMap fun (witness,signature) =>
    let condition := witness.condition.binding
    #[(condition.owner,condition.first,condition.limit),(witness.consumer.owner,0,signature.chars)]
  {bindings}

private def numericWindows (source : PageMap.Snapshot) (entries : Std.HashMap Nat Document)
    (choice : KeyedProtocol.Choice) : List Part := Id.run do
  let some doc := entries[choice.owner]? | return []
  let some raw := doc.source | return []
  if !doc.native then return []
  return (Plugin.meaningContextGroups raw ((doc.workText.getD "").length+1)
      (choice.windows.map (·.position))).map fun context =>
      let first := context.span.start
      let limit := context.span.stop
      ⟨⟨source.head.identity,doc.owner,doc.work,first,limit⟩,
        (raw.drop first |>.take (limit-first)).toString⟩

private def frames (parts : List Part) : Presentation :=
  {bindings := parts.toArray.map fun part => (part.binding.owner,part.binding.first,part.binding.limit)}

private def alternate : List α → List α → List α
  | [],right => right
  | left,[] => left
  | first :: left,second :: right => first :: second :: alternate left right

private def fitBundles (bundles : List (List Part)) (limit : Nat × Nat) : String := Id.run do
  let mut used : Std.HashSet Part := {}
  let mut fronts := #[]
  let mut chars := 0
  let mut bytes := 0
  for group in bundles do
    let novel := (hashDistinct group).filter (!used.contains ·)
    let body := String.join (novel.map render)
    let nextChars := chars+body.length
    let nextBytes := bytes+body.utf8ByteSize
    if nextChars ≤ limit.1 && nextBytes ≤ limit.2 then
      used := novel.foldl (·.insert ·) used
      fronts := fronts.push body
      chars := nextChars
      bytes := nextBytes
  return String.join fronts.toList

/-- The audit may choose from the same complete candidate bundles using a
frozen answer key. The requested ranges never enter a retrieval or fit arm. -/
private def fittingWitness (targets : RequiredDelivery.Frozen) (reads : Array Read)
    (bundles : List (List Part)) (limit : Nat × Nat) : String := Id.run do
  let indexed := bundles.map fun parts =>
    let text := String.join ((hashDistinct parts).map render)
    (text.length,text.utf8ByteSize,parts)
  let ranked := indexed.mergeSort fun (chars,bytes,_) (otherChars,otherBytes,_) =>
    chars < otherChars || (chars == otherChars && bytes ≤ otherBytes)
  let mut selected := []
  for unit in targets.units do
    let bindings := (reads.filter fun read => unit.alternatives.contains read.source).map (·.binding)
    if bindings.any ((frames selected.flatten).coversBinding ·) then continue
    let some (_,_,parts) := ranked.find? (fun (_,_,parts) => bindings.any ((frames parts).coversBinding ·)) |
      continue
    selected := selected ++ [parts]
  return fitBundles selected limit

private def witnessNeighbors (catalogue : Catalogue database) : Std.HashMap String (Array Nat) := Id.run do
  let mut directory := {}
  for (witness,index) in catalogue.witnesses.zipIdx do
    for owner in [witness.producer.owner,witness.consumer.owner] do
      directory := directory.insert owner ((directory.getD owner #[]).push index)
  return directory

/-- Expand by an actual source span used by another native Work, or by the
recorded premise of a Work already retrieved. There are no fresh executions. -/
private def expand (catalogue : Catalogue database) (neighbors : Std.HashMap String (Array Nat))
    (direct : List Part) : List (List Part) := Id.run do
  let shown := frames direct
  let owners := hashDistinct (direct.map (·.binding.owner))
  let roots := Std.HashSet.ofList owners
  let mut emitted : Std.HashSet (Binding × Original) := {}
  let mut groups := #[]
  for owner in owners do
    for index in neighbors.getD owner #[] do
      let some witness := catalogue.witnesses[index]? | continue
      let some signature := catalogue.signatures[index]? | continue
      let premise := witness.conditionPart
      let usedHere := owner == witness.producer.owner && shown.coversBinding premise.binding
      let resultHere := owner == witness.consumer.owner && roots.contains witness.consumer.owner
      if !usedHere && !resultHere then continue
      let edge := (premise.binding,signature)
      if emitted.contains edge then continue
      emitted := emitted.insert edge
      if usedHere && !roots.contains witness.consumer.owner then
        groups := groups.push [premise,witness.resultPart]
      else
        groups := groups.push [premise]
  return groups.toList

private def queryOwners (running : SemanticMatcher.Running) (source : PageMap.Snapshot)
    (query : String) : IO (List KeyedProtocol.Choice) := do
  let request : KeyedProtocol.Request := {query,sources := #[KeyedProtocol.Scope.ofSnapshot source]}
  running.child.stdin.putStrLn (toJson request).compress
  running.child.stdin.flush
  let result ← IO.ofExcept (Json.parse (← SemanticMatcher.readLine running))
  if let .ok error := result.getObjValAs? String "error" then throw (IO.userError error)
  let response ← IO.ofExcept (fromJson? (α := KeyedProtocol.Response) result)
  let checked ← IO.ofExcept (KeyedProtocol.check #[source] response)
  let nominations := {checked with related := checked.ranked.take 8}
  KeyedProtocol.validateRelated #[source] nominations
  return nominations.related.map (·.choice)

private def frontier (provider : FilePath) (source : PageMap.Snapshot)
    (questions manifest out : FilePath) : IO Json := do
  let frozen ← IO.ofExcept (Json.parse (← IO.FS.readFile manifest))
  let audit := frozen.getObjValD "audit"
  assert (audit.getObjValD "head" == toJson source.head && audit.getObjValD "accepted" == toJson true)
    "not the frozen source"
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let expected ← IO.ofExcept (frozen.getObjValAs? (Array String) "followupPromptSha256")
  let start ← IO.monoMsNow
  let (documents,_,catalogue) ← archived source
  let entries ← Build.entries source
  assert (entries.size == documents.size) "incomplete original owner directory"
  let owners := Std.HashMap.ofList (entries.toList.zip documents.toList |>.map fun (e,doc) => (e.id,doc))
  let neighbors := witnessNeighbors catalogue
  let preparationMs := (← IO.monoMsNow)-start
  IO.FS.createDir out
  SemanticMatcher.withProvider [provider.toString,"keyed-search-provider","--mode","hybrid"] fun running => do
    let mut results := #[]
    for topic in topics do
      let label ← IO.ofExcept (topic.getObjValAs? Nat "topic")
      let targets ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
      let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
      let reads ← bindings.mapM fun binding => IO.ofExcept (binding.getObjValAs? Read "read")
      let question ← IO.FS.readFile (questions / s!"{label}.txt")
      assert (expected[label-1]? == some (Sha256.hex question.toUTF8)) "foreign question"
      let began ← IO.monoMsNow
      let whole ← queryOwners running source question
      let wholeMs := (← IO.monoMsNow)-began
      let queries := clauses question
      let localStarted ← IO.monoMsNow
      let localRanks ← queries.toList.mapM (queryOwners running source)
      let localMs := (← IO.monoMsNow)-localStarted
      let wholeParts := whole.flatMap (numericWindows source owners)
      let clauseParts := hashDistinct (wholeParts ++ localRanks.flatMap (·.flatMap (numericWindows source owners)))
      let advanced ← IO.monoMsNow
      let connected := expand catalogue neighbors clauseParts
      let expandedMs := (← IO.monoMsNow)-advanced
      let direct := clauseParts.map ([·])
      let limit := (120000,128000)
      let arms := [("whole",wholeParts.map ([·])),("clauses",direct),
        ("clauses-and-edges",direct ++ connected),("interleaved",alternate direct connected)]
      let runs ← arms.mapM fun (name,bundles) => do
        let begin ← IO.monoMsNow
        let body := fitBundles bundles limit
        let fitMs := (← IO.monoMsNow)-begin
        let coverage := RequiredDelivery.assess targets (OriginalEvidence.groundedRanges body documents reads)
        IO.FS.writeFile (out / s!"{label}-{name}.txt") body
        return Json.mkObj [("arm",toJson name),("bundles",toJson bundles.length),
          ("bytes",toJson body.utf8ByteSize),("fitMs",toJson fitMs),
          ("bodySha256",toJson (Sha256.hex body.toUTF8)),("coverage",toJson coverage)]
      let possible := frames (clauseParts ++ connected.flatten)
      let spanAudit := RequiredDelivery.assess targets
        ((reads.filter (fun read => possible.coversBinding read.binding)).map (·.source))
      let individuallyFits := connected.filter fun bundle =>
        let rendered := String.join ((hashDistinct bundle).map render)
        rendered.length ≤ limit.1 && rendered.utf8ByteSize ≤ limit.2
      let affordable := frames (clauseParts ++ individuallyFits.flatten)
      let fitAudit := RequiredDelivery.assess targets
        ((reads.filter (fun read => affordable.coversBinding read.binding)).map (·.source))
      let witnessBody := fittingWitness targets reads (direct ++ individuallyFits) limit
      let fitting := RequiredDelivery.assess targets (OriginalEvidence.groundedRanges witnessBody documents reads)
      let result := Json.mkObj [("topic",toJson label),("wholeMs",toJson wholeMs),
        ("clauseQueries",toJson queries.size),("clauseMs",toJson localMs),
        ("expansionMs",toJson expandedMs),("synapseBundles",toJson connected.length),
        ("reachableBeforeFit",toJson spanAudit.delivered),("individuallyAffordableBundles",toJson individuallyFits.length),
        ("reachableWithinIndividuallyAffordableBundles",toJson fitAudit.delivered),
        ("fittingWitness",Json.mkObj [("bytes",toJson witnessBody.utf8ByteSize),
          ("sha256",toJson (Sha256.hex witnessBody.toUTF8)),("coverage",toJson fitting)]),
        ("arms",toJson runs)]
      IO.eprintln s!"topic {label}: {result.compress}"
      results := results.push result
    assert ((← PageMap.pin source.directory).head == source.head) "source changed"
    return Json.mkObj [("revision",toJson source.head.revision),("root",toJson (source.head.root.map (·.checksum))),
      ("preparationMs",toJson preparationMs),("answerCalls",toJson (0 : Nat)),("results",toJson results)]

private def qualify (source : PageMap.Snapshot) (questions manifest out : FilePath) : IO Json := do
  let frozen ← IO.ofExcept (Json.parse (← IO.FS.readFile manifest))
  let audit := frozen.getObjValD "audit"
  assert (audit.getObjValD "head" == toJson source.head && audit.getObjValD "accepted" == toJson true)
    "not the frozen source"
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let expected ← IO.ofExcept (frozen.getObjValAs? (Array String) "followupPromptSha256")
  let started ← IO.monoMsNow
  let (docs,facts,catalogue) ← archived source
  let preparedMs := (← IO.monoMsNow) - started
  let spans := pairedSpans catalogue
  let mut results := #[]
  IO.FS.createDir out
  for topic in topics do
    let label ← IO.ofExcept (topic.getObjValAs? Nat "topic")
    let targets ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
    let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
    let reads ← bindings.mapM fun binding => IO.ofExcept (binding.getObjValAs? Read "read")
    let question ← IO.FS.readFile (questions / s!"{label}.txt")
    assert (expected[label-1]? == some (Sha256.hex question.toUTF8)) "foreign question"
    let begin ← IO.monoMsNow
    let chosen := select catalogue question render (120000,128000)
    let bytes := chosen.body.utf8ByteSize
    let selectionMs := (← IO.monoMsNow)-begin
    let grounded := OriginalEvidence.groundedRanges chosen.body docs reads
    let coverage := RequiredDelivery.assess targets grounded
    let reachable := RequiredDelivery.assess targets
      ((reads.filter (fun read => spans.coversBinding read.binding)).map (·.source))
    IO.FS.writeFile (out / s!"{label}.txt") chosen.body
    results := results.push (Json.mkObj [("topic",toJson label),("bytes",toJson bytes),
      ("clauseCount",toJson chosen.clauses),("withWitness",toJson chosen.withWitness),
      ("coveredAdvisoryClauses",toJson chosen.covered),("elapsedMs",toJson selectionMs),
      ("bodySha256",toJson (Sha256.hex chosen.body.toUTF8)),("independentCoverage",toJson coverage),
      ("frozenBindingsInPairedSpans",Json.mkObj [("reachable",toJson reachable.delivered),
        ("eligible",toJson reachable.eligible),("withoutPairedSpan",toJson reachable.missing)])])
  assert ((← PageMap.pin source.directory).head == source.head) "selector wrote to the frozen DB"
  return Json.mkObj [("sourceRevision",toJson source.head.revision),("sourceRoot",toJson source.head.root),
    ("facts",toJson facts.size),("witnessPairs",toJson catalogue.witnesses.size),
    ("preparationMs",toJson preparedMs),("cases",toJson results),("nativeHooks",toJson (0 : Nat)),
    ("answerCalls",toJson (0 : Nat))]

private def scenario (root : FilePath) : IO Json := do
  let fixtures := root / "src"
  IO.FS.createDirAll fixtures
  IO.FS.writeFile (fixtures / "limits_active.cc") "int guard_restart_accumulator() {\n  return 7183;\n}\n"
  IO.FS.writeFile (fixtures / "limits_reserve.cc") "int guard_power_hysteresis() {\n  return 6241;\n}\n"
  let storage ← PageMap.create (root / "work.egg") (Persistence.valueToJson (.text "read-only-evidence-trial")).compress
  IO.FS.writeFile (root / "frozen-questions.json") (toJson cases).compress
  let listed ← runTool root "source-list" "rg" #["-n","--no-heading","guard_","src"]
    "rg -n --no-heading guard_ src"
  let restart ← runTool root "source-restart" "cat" #["src/limits_active.cc"] "cat src/limits_active.cc"
  let power ← runTool root "source-power" "cat" #["src/limits_reserve.cc"] "cat src/limits_reserve.cc"
  let record : Plugin.ToolEvent := {
    name := "mcp__metrics__inventory",useId := "inventory",input := "{}"
    response := (Json.mkObj [("records",toJson #[
      "passive sampling calibration /metrics/snapshots/A72",
      "active drain backpressure /metrics/snapshots/B63"])]).compress}
  let sampling : Plugin.ToolEvent := {
    name := "mcp__metrics__details",useId := "sampling"
    input := (input "path" "/metrics/snapshots/A72").compress
    response := "{\"duration_ms\":4367,\"observed\":true}"}
  let drain : Plugin.ToolEvent := {
    name := "mcp__metrics__details",useId := "drain"
    input := (input "path" "/metrics/snapshots/B63").compress
    response := "{\"duration_ms\":3929,\"observed\":true}"}
  let source ← publish storage root "source-investigation" [listed,restart,power]
  let source ← publish source root "metrics-investigation" [record,sampling,drain]
  let audit ← Journal.refresh source .database ((← IO.monoMsNow)+5000)
  let source ← PageMap.pin source.directory
  assert (audit.complete && audit.pending == 0 && audit.consumed > 0) "native replay did not prepare consumption"
  let (docs,facts,catalogue) ← archived source
  let outcomes ← compare source root docs catalogue
  let duplicate := compile (prepare source.head.identity docs (facts++facts))
  assert ((select duplicate cases[4]!.question render (8000,24000)).body ==
    (select catalogue cases[4]!.question render (8000,24000)).body) "duplicate facts changed the packet"
  let bad := docs.map fun doc => {doc with native := false}
  assert ((prepare source.head.identity bad facts).isEmpty) "unwitnessed outcome was admitted"
  assert ((← PageMap.pin source.directory).head == source.head) "selector wrote to the underlying source"
  return Json.mkObj [("head",toJson source.head),("witnessPairs",toJson catalogue.witnesses.size),
    ("cases",toJson outcomes),("sameDatabase",toJson true),("answersCalled",toJson (0 : Nat)),
    ("duplicateAndInvalidWitnessTests",toJson true)]

private def contrastPacket (pair : Contrast database) (limit : Nat) : Option (String × Binding × Binding) := do
  let (left,first) := StructuredWorkContrasts.resultPiece pair.left pair.leftEffect
  let (right,second) := StructuredWorkContrasts.resultPiece pair.right pair.rightEffect
  let renderOne := fun (run : StructuredWorkContrasts.Run database) span result =>
    render ⟨span,result⟩ ++ s!"  OBSERVED INPUT {run.argument.label} {run.value}\n"
  let body := renderOne pair.left left first ++ renderOne pair.right right second
  guard (body.utf8ByteSize ≤ limit)
  return (body,left,right)

private def nativeDocuments (source : PageMap.Snapshot) : IO (Array Document) := do
  let reader ← NodeReader.new source
  (← Build.entries source).mapM fun entry => Build.document reader entry.id

private def commandReading (root : FilePath) (tool identifier resource field variant effect : String)
    (command : String) (args : Array String) : IO Plugin.ToolEvent := do
  let result ← IO.Process.output {cmd := command,args,cwd := some root}
  assert (result.exitCode == 0) "contrast fixture command failed"
  let fields := (result.stdout.splitToList Char.isWhitespace).filter (!·.isEmpty)
  let some value := fields.head?.bind String.toNat? | throw (IO.userError "invalid measured output")
  let arguments := Json.mkObj [("resource",toJson resource),("settings",input field variant)]
  return {
    name := tool
    useId := identifier
    input := arguments.compress
    response := (Json.mkObj [("measurement",Json.mkObj [(effect,toJson value)])]).compress }

private def contrastScenario (root : FilePath) : IO Json := do
  assert (root.isAbsolute && !(← root.pathExists) &&
    (← IO.getEnv "EGGSHELL_DATA_ROOT") == some (root / "private").toString) "expected a separate new trial directory"
  IO.FS.createDir root
  let questions := #[("harbor", "For harbor-ledger, what count did the count mode produce?", 2, 5),
    ("ridge", "How did the value vary with aggregation in ridge-metrics?", 6, 10),
    ("harbor-explicit", "For harbor-ledger, compare lines and words.", 2, 5)]
  let negative := #["What count was recorded?", "What happened to count mode for a different resource?",
    "Compare the count mode for harbor-ledger and the aggregation for ridge-metrics."]
  IO.FS.writeFile (root / "frozen.json") (toJson (questions,negative)).compress
  IO.FS.writeFile (root / "ledger.txt") "north quay records\nsouth quay\n"
  IO.FS.writeFile (root / "metrics.txt") "1\n3\n6\n"
  let baseline ← PageMap.create (root / "work.egg") (Persistence.valueToJson (.text "contrast trial")).compress
  let ledger identifier variant := commandReading root "mcp__ledger__count" identifier
    "harbor-ledger" "count_mode" variant "count" "/usr/bin/wc"
  let metrics identifier variant := commandReading root "mcp__metrics__aggregate" identifier
    "ridge-metrics" "aggregation" variant "value" "/usr/bin/awk"
  let row ← ledger "ledger-lines" "lines" #["-l","ledger.txt"]
  let word ← ledger "ledger-words" "words" #["-w","ledger.txt"]
  let mx ← metrics "queue-max" "max" #["$1>v { v=$1 } END { print v }","metrics.txt"]
  let sum ← metrics "queue-sum" "sum" #["{ v+=$1 } END { print v }","metrics.txt"]
  let source ← publish baseline root "measured-local-files" [row,word,mx,sum]
  let repeated ← publish source root "same-input-repeat" [row]
  let docs ← nativeDocuments repeated
  let catalogue := StructuredWorkContrasts.prepare repeated.head.identity docs
  assert (catalogue.contrasts.size == 2) "expected one comparison per measured resource"
  let mut results := #[]
  for (name,question,a,b) in questions do
    let some pair := StructuredWorkContrasts.choose? catalogue question |
      throw (IO.userError s!"no determined contrast for {name}")
    let wanted := [a,b].mergeSort (· ≤ ·)
    let selected : List Nat ← IO.ofExcept ([pair.leftEffect.leaf.value,pair.rightEffect.leaf.value].mapM fromJson?)
    assert (selected.mergeSort (· ≤ ·) == wanted) "contrast selected a competing source"
    let some (body,left,right) := contrastPacket pair 4096 | throw (IO.userError "fixture did not fit")
    let shown := presented body docs #[]
    assert (shown.coversBinding left && shown.coversBinding right && (contrastPacket pair 1).isNone)
      "presented body lost an original or emitted an incomplete pair"
    IO.FS.writeFile (root / s!"{name}.txt") body
    results := results.push (Json.mkObj [("case",toJson name),("bodySha256",toJson (Sha256.hex body.toUTF8)),
      ("bytes",toJson body.utf8ByteSize),("measuredOriginals",toJson 2)])
  for question in negative do
    assert (StructuredWorkContrasts.choose? catalogue question).isNone s!"unexpected contrast for {question}"
  IO.FS.writeFile (root / "ledger.txt") "north quay records\nsouth quay\nwest quay\n"
  let changed ← ledger "ledger-lines-conflict" "lines" #["-l","ledger.txt"]
  let conflict ← publish repeated root "changed-but-same-invocation" [changed]
  let disputed ← nativeDocuments conflict
  let checked := StructuredWorkContrasts.prepare conflict.head.identity disputed
  assert (checked.contradictionsOrNoEffect == 1 &&
    (StructuredWorkContrasts.choose? checked questions[0]!.2.1).isNone &&
    (StructuredWorkContrasts.choose? checked questions[1]!.2.1).isSome)
    "a repeated but inconsistent observation was promoted as a contrast"
  return Json.mkObj [("fixturePublication",toJson repeated.head.revision),("cases",toJson results),
    ("abstentions",toJson negative.size),("conflictRejected",toJson true),("retainedIndependentContrast",toJson true)]

private def bridgePacket (witnesses : Array (Witness database)) (shown : Presentation)
    (docs : Array Document) (reads : Array Read) (targets : RequiredDelivery.Frozen) (baseline : Array Range)
    (limit : Nat × Nat) : Json := Id.run do
  let parts := ObservedWorkBridges.supplements witnesses shown
  let possible := frames parts.toList
  let available := (reads.filter (fun read => possible.coversBinding read.binding)).map (·.source)
  let bundles := parts.toList.map ([·])
  let packet := fitBundles bundles limit
  let grounded := OriginalEvidence.groundedRanges packet docs reads
  return Json.mkObj [("edges",toJson witnesses.size),("distinctSpans",toJson parts.size),
    ("unboundedCoverage",toJson (RequiredDelivery.assess targets (baseline ++ available))),
    ("printedCoverage",toJson (RequiredDelivery.assess targets (baseline ++ grounded))),
    ("printedBytes",toJson packet.utf8ByteSize),("packetSha256",toJson (Sha256.hex packet.toUTF8))]

private def resultBody (source : PageMap.Snapshot) (cell : FilePath) (topic : Nat) (prompt : String) :
    IO (String × String × FilePath) := do
  let result ← IO.ofExcept (Json.parse (← IO.FS.readFile (cell / "result.json")))
  let body ← IO.FS.readFile (cell / "body.txt")
  let digest := Sha256.hex body.toUTF8
  let root ← IO.ofExcept (result.getObjValAs? String "sourceRoot")
  assert (result.getObjValD "topic" == toJson topic && result.getObjValD "promptSha256" == toJson prompt &&
    result.getObjValD "bodySha256" == toJson digest && source.head.root.any (·.checksum == root))
    "different hook source or inquiry"
  let mut matched : Array FilePath := #[]
  for receipt in ← (cell / "reader/receipts").readDir do
    let request ← IO.ofExcept (Json.parse (← IO.FS.readFile (receipt.path / "request.json")))
    if (request.getObjValD "data").getObjValD "event" != toJson "UserPromptSubmit" then continue
    let publication ← IO.ofExcept (Json.parse (← IO.FS.readFile (receipt.path / "published.json")))
    let data := publication.getObjValD "data"
    let stdout ← IO.ofExcept (data.getObjValAs? String "output")
    let response ← IO.ofExcept (Json.parse stdout)
    assert (publication.getObjValD "receipt" == toJson receipt.fileName &&
      data.getObjValD "sha256" == toJson (Sha256.hex stdout.toUTF8) &&
      data.getObjValD "replyComplete" == toJson true &&
      (response.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body)
      "hook stdout and source receipt differ"
    matched := matched.push receipt.path
  let #[receipt] := matched | throw (IO.userError "expected a single UserPromptSubmit receipt")
  return (body,digest,receipt)

private def verifiedSharedRows (registry : CanonicalSource.Registry) (body : String) :
    Std.HashSet Synapses.CanonicalSource.Origin × Array Range := Id.run do
  let mut origins := {}
  let mut ranges := #[]
  for spelling in sharedSpellings body do
    let key : Synapses.CanonicalSource.Key := ⟨spelling.file,spelling.number⟩
    let some atom := registry.atoms[key]? | continue
    if atom.code != spelling.code then continue
    let matching := atom.origins.filter fun origin =>
      spelling.origins.contains (origin.binding.database,origin.binding.owner,origin.binding.work,origin.occurrence)
    if matching.isEmpty then continue
    origins := origins.union matching
    ranges := ranges.push ⟨spelling.file,spelling.number,spelling.number⟩
  return (origins,ranges)

private def refinementSupplement (registry : CanonicalSource.Registry) (body : String) (paid : Array Range)
    (links : Array ObservedReadRefinement.Refinement) : IO (Array Range × Json) := do
  let mut packet := ""
  let mut rows : Array CanonicalSource.StoredRow := #[]
  let mut selected : Std.HashSet Range := {}
  let ordered := links.qsort fun a b =>
    a.narrower.rows.size < b.narrower.rows.size ||
    (a.narrower.rows.size == b.narrower.rows.size &&
      (a.narrower.time.origin.started < b.narrower.time.origin.started ||
        (a.narrower.time.origin.started == b.narrower.time.origin.started && a.narrower.owner < b.narrower.owner)))
  for link in ordered do
    let range := link.narrower.source
    if selected.contains range || covered range paid then continue
    let newRows := link.narrower.rows.filter fun row =>
      !covered ⟨row.key.file,row.key.line,row.key.line⟩ paid
    let merged ← IO.ofExcept (CanonicalSource.Delivery.merge (rows ++ newRows))
    let part : CanonicalSource.Delivery.Part := {rows := merged}
    let next := part.render
    if body.length+next.length ≤ 120000 && body.utf8ByteSize+next.utf8ByteSize ≤ 128000 then
      packet := next
      rows := merged
      selected := selected.insert range
  let printed := (verifiedSharedRows registry packet).2
  assert (selected.toArray.all (fun range => covered range (paid ++ printed)))
    "supplement lost a selected original interval"
  return (printed,Json.mkObj [("bytes",toJson packet.utf8ByteSize),("characters",toJson packet.length),
    ("keptRefinements",toJson selected.size),("sha256",toJson (Sha256.hex packet.toUTF8))])

private def refinementArchive (source : PageMap.Snapshot) (workspace manifest : FilePath)
    (cells : List FilePath) : IO Json := do
  let frozen ← IO.ofExcept (Json.parse (← IO.FS.readFile manifest))
  let audit := frozen.getObjValD "audit"
  assert (audit.getObjValD "head" == toJson source.head && audit.getObjValD "accepted" == toJson true)
    "not a verified frozen publication"
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let expected ← IO.ofExcept (frozen.getObjValAs? (Array String) "followupPromptSha256")
  assert (topics.size == cells.length) "expected one receipt directory for each frozen topic"
  let some prepared ← CanonicalSource.Cache.openShared? source |
    throw (IO.userError "no verified original file rows for the frozen source")
  let extents ← ObservedReadRefinement.extents source prepared.registry
  let refinements := ObservedReadRefinement.catalogue extents
  let (docs,reads) ← OriginalEvidence.loadEvidence source
  let mut results := #[]
  for (topic,cell) in topics.toList.zip cells do
    let label ← IO.ofExcept (topic.getObjValAs? Nat "topic")
    let targets ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
    let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
    let bound ← bindings.mapM fun item => IO.ofExcept (item.getObjValAs? Read "read")
    let some prompt := expected[label-1]? | throw (IO.userError "missing frozen prompt")
    let (body,digest,receipt) ← resultBody source cell label prompt
    let shown := presented body docs reads
    let (shared,fileRows) := verifiedSharedRows prepared.registry body
    let paid := shown.ranges ++ fileRows
    let supplemental ← OriginalEvidence.displayedOriginals workspace source.head.identity docs targets bindings body
    let baseline := paid ++ (bound.filter (fun read => shown.coversBinding read.binding)).map (·.source) ++
      supplemental.ranges
    let attached := refinements.filter fun link =>
      link.wider.rows.any fun row => row.origins.any (fun origin =>
        shared.contains origin || shown.coversBinding origin.binding)
    let fileAnchored := refinements.filter fun link => paid.any (fun range =>
      (range.intersection? link.wider.source).isSome)
    let measure := fun (links : Array ObservedReadRefinement.Refinement) => Id.run do
      let ranges := (hashDistinct (links.map (·.narrower.source)).toList).toArray
      return Json.mkObj [("links",toJson links.size),("distinctRefinements",toJson ranges.size),
        ("coverage",toJson (RequiredDelivery.assess targets (baseline ++ ranges)))]
    let (fromObservation,observationPacket) ← refinementSupplement prepared.registry body paid attached
    let (fromFile,filePacket) ← refinementSupplement prepared.registry body paid fileAnchored
    let selected ← IO.ofExcept (Json.parse (← IO.FS.readFile (receipt / "source-selection.json")))
    assert (selected.getObjValD "receipt" == toJson receipt.fileName) "foreign source selection receipt"
    let captured := (selected.getObjValD "data").getObjValD "scoredFit"
    let (_,currentPlan) ← IO.ofExcept (ObservedSelectionScores.retainedFootprints captured)
    let (revised,available,revisedPlan) ← IO.ofExcept
      (ObservedSelectionScores.refinementFirstPlan captured (fileAnchored.map (·.narrower.source)))
    assert (revisedPlan.getObjValD "plannedCost" == revisedPlan.getObjValD "originalCost")
      "the candidate changed the original recipe costs"
    results := results.push (Json.mkObj [("topic",toJson label),("bodySha256",toJson digest),
      ("actualDelivery",toJson (RequiredDelivery.assess targets baseline)),
      ("allRefinements",measure refinements),("anchoredInFile",measure fileAnchored),
      ("anchoredInSameObservation",measure attached),
      ("observationSupplement",observationPacket.setObjVal! "coverage" <|
        toJson (RequiredDelivery.assess targets (baseline ++ fromObservation))),
      ("fileSupplement",filePacket.setObjVal! "coverage" <|
        toJson (RequiredDelivery.assess targets (baseline ++ fromFile))),
      ("currentPlan",toJson (RequiredDelivery.assess targets currentPlan)),
      ("allAvailableRefinements",toJson (RequiredDelivery.assess targets (baseline ++ available))),
      ("refinementPlan",revisedPlan.setObjVal! "coverage" <| toJson (RequiredDelivery.assess targets revised))])
  assert ((← PageMap.pin source.directory).head == source.head) "source changed during refinement audit"
  return Json.mkObj [("sourceRevision",toJson source.head.revision),("sourceRoot",toJson (source.head.root.map (·.checksum))),
    ("verifiedFileRows",toJson prepared.registry.atoms.size),("extents",toJson extents.size),
    ("refinementLinks",toJson refinements.size),("cases",toJson results)]

private def refinementScenario (root : FilePath) : IO Json := do
  assert (root.isAbsolute && !(← root.pathExists) &&
    (← IO.getEnv "EGGSHELL_DATA_ROOT") == some (root / "private").toString) "expected a new fixture directory"
  IO.FS.createDir root
  IO.FS.writeFile (root / "events.txt") "arrival\ntrigger\nreset edge\nverified restart\nidle\nfinal sample\n"
  let source ← PageMap.create (root / "work.egg") (Persistence.valueToJson (.text "narrowed observation")).compress
  let savedRead := fun (name : String) (first last : Nat) => do
    let command := s!"nl -ba events.txt | sed -n '{first},{last}p'"
    let evidence ← SourceEvidence.capture root (input "command" command) ((← IO.monoMsNow)+5000)
    assert (evidence.record.valid && evidence.record.files.length == 1) "fixture has no captured file version"
    let event ← runTool root name "/bin/sh" #["-c",command] command
    pure {event with source := some evidence}
  let first ← savedRead "broad" 1 6
  let second ← savedRead "focused" 3 4
  let otherTurn ← savedRead "elsewhere" 2 2
  IO.FS.writeFile (root / "events.txt") "arrival\ntrigger\nchanged edge\nverified restart\nidle\nfinal sample\n"
  let changed ← savedRead "changed" 3 3
  let source ← publish source root "ordered investigation" [first,changed] 2
  let source ← publish source root "independent investigation" [otherTurn]
  let before ← publish source root "ordered investigation" [second] 4 false
  let initial ← CanonicalSource.Cache.refresh before .database
  let some old ← CanonicalSource.Cache.pin? before .database |
    throw (IO.userError "initial canonical root missing")
  let source ← publish before root "ordered investigation" [second] 4
  assert (← SourceDelta.sameSources source before.head) "late interval unexpectedly changed the original graph"
  assert (!(← CanonicalSource.Cache.ready source)) "an unpublished refinement root was reported ready"
  let advanced ← CanonicalSource.Cache.refresh source .database
  let some prepared ← CanonicalSource.Cache.pin? source .database |
    throw (IO.userError "incremental canonical root missing")
  let (registry,_) ← CanonicalSource.build source
  let extents ← ObservedReadRefinement.extents source registry
  let links := ObservedReadRefinement.catalogue extents
  let #[link] := links | throw (IO.userError s!"expected one checked subrange, got {links.size} from {extents.size} extents")
  assert (extents.size == 4 && link.wider.time.origin.occurrence.useId == "broad" &&
    link.narrower.time.origin.occurrence.useId == "focused" && link.narrower.source.first == 3 &&
    link.narrower.source.last == 4 && (ObservedReadRefinement.refine? link.narrower link.wider).isNone &&
    (link.narrower.rows.map (·.code)) == #["reset edge","verified restart"])
    "the observed sequence, exact file version or contiguous original bytes were lost"
  let pointer : ObservedReadRefinement.Pointer :=
    ⟨link.narrower.source,link.narrower.time.origin.occurrence,link.narrower.work⟩
  let some file := pointer.range.file? | throw (IO.userError "fixture refinement has no source file")
  let read := fun (cache : CanonicalSource.Cache.Pinned) =>
    ObservedReadRefinement.lookup cache.blocks file link.narrower.owner
  assert (initial.mode == "rebuilt" && advanced.mode == "publication-delta" &&
    advanced.changedOwners == 1 && advanced.changedFiles == 1 &&
    (← read old).isEmpty && (← read prepared) == #[pointer])
    "late provenance did not publish exactly one changed file while retaining the old reader"
  let forward := fun (cache : CanonicalSource.Cache.Pinned) =>
    ObservedReadRefinement.successors cache.blocks file link.wider.owner
  let #[route] ← forward prepared | throw (IO.userError "original predecessor has no exact successor")
  let onlyAnchor ← prepared.registryForOwners (Std.HashSet.ofArray #[link.wider.owner])
  let follow := ObservedReadRefinement.following? source.head.identity link.wider.owner 1
  let some followed := follow route onlyAnchor |
    throw (IO.userError "admitted anchor did not bind the successor's original rows")
  assert ((← forward old).isEmpty && route.pointer == pointer && route.target == link.narrower.owner &&
    followed.rows == link.narrower.rows &&
    followed.coordinates == ObservedReadRefinement.coordinates (link.wider.rows.extract 2 4) &&
    (follow {route with anchor := pointer.occurrence} onlyAnchor).isNone)
    "the successor reused the wrong observation or its offsets changed the selector coordinates"
  discard <| CanonicalSource.Cache.refresh source .user
  let some rebuilt ← CanonicalSource.Cache.pin? source .user |
    throw (IO.userError "independently rebuilt canonical root missing")
  assert ((← read rebuilt) == (← read prepared) && (← forward rebuilt) == #[route])
    "incremental refinement differs from full preparation"
  let hydrate := ObservedReadRefinement.offer? source.head.identity link.narrower.owner 1
  assert ((hydrate pointer link.narrower.rows).isSome &&
    (hydrate pointer (link.narrower.rows.extract 1 2)).isNone &&
    (hydrate {pointer with occurrence := link.wider.time.origin.occurrence} link.wider.rows).isNone &&
    extents.all (fun extent => extent.time.origin.occurrence.useId != "changed" ||
      (hydrate pointer extent.rows).isNone))
    "a refinement offer accepted partial bytes or foreign provenance"
  let removedOwner := link.wider.time.origin.owner
  let _ ← PageMap.withWriter source fun writer => do
    removeRoot writer removedOwner
    writeChange writer ⟨[],[removedOwner],false⟩
  let retired ← PageMap.pin source.directory
  let afterRetirement ← CanonicalSource.Cache.refresh retired .database
  let some active ← CanonicalSource.Cache.pin? retired .database |
    throw (IO.userError "canonical root after retirement missing")
  assert (afterRetirement.mode == "publication-delta" && afterRetirement.changedFiles == 1 &&
    (← read active).isEmpty && (← read prepared) == #[pointer] &&
    (← forward active).isEmpty && (← forward prepared) == #[route])
    "retirement left an unsupported refinement in the new root or changed a pinned reader"
  return Json.mkObj [("extents",toJson extents.size),("links",toJson links.size),
    ("originalRows",toJson link.narrower.rows.size),("otherSessionAndVersionRejected",toJson true),
    ("partialAndForeignRowsRejected",toJson true),("latePublicationChangedOwners",toJson advanced.changedOwners),
    ("latePublicationChangedFiles",toJson advanced.changedFiles),("matchesFullRebuild",toJson true),
    ("followedFromAnchorOnly",toJson true),
    ("oldRootStayedEmpty",toJson true),("retirementRemovedOnlyNewRoot",toJson true)]

private def bridgeArchive (source : PageMap.Snapshot) (workspace manifest : FilePath)
    (cells : List FilePath) : IO Json := do
  let frozen ← IO.ofExcept (Json.parse (← IO.FS.readFile manifest))
  let audit := frozen.getObjValD "audit"
  assert (audit.getObjValD "head" == toJson source.head && audit.getObjValD "accepted" == toJson true)
    "not a verified frozen publication"
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let expected ← IO.ofExcept (frozen.getObjValAs? (Array String) "followupPromptSha256")
  assert (topics.size == cells.length) "expected one receipt directory for each frozen topic"
  let started ← IO.monoMsNow
  let rebuilt ← Build.refresh source .user
  let refreshed ← IO.monoMsNow
  let (docs,facts,all) ← archived source
  let reads := docs.flatMap fun doc => (recordedRows source.head.identity doc).toOption.getD #[]
  let exactFacts := facts.filter fun fact => match fact with
    | .consumed w => w.kind == .value || w.kind == .pathLine
    | _ => false
  let arms : List (String × ObservedWorkBridges.Prepared source.head.identity) :=
    [("all", ObservedWorkBridges.prepare all.witnesses),
    ("specific", ObservedWorkBridges.prepare (prepare source.head.identity docs exactFacts))]
  let preparedMs := (← IO.monoMsNow)-started
  let mut results := #[]
  for (topic,cell) in topics.toList.zip cells do
    let label ← IO.ofExcept (topic.getObjValAs? Nat "topic")
    let targets ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
    let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
    let bound ← bindings.mapM fun binding => IO.ofExcept (binding.getObjValAs? Read "read")
    let some prompt := expected[label-1]? | throw (IO.userError "missing frozen prompt")
    let (body,digest,_) ← resultBody source cell label prompt
    let proven := reads ++ bound
    let shown := presented body docs proven
    let supplemental ← OriginalEvidence.displayedOriginals workspace source.head.identity docs targets bindings body
    let baseline := (OriginalEvidence.groundedRanges body docs proven) ++ supplemental.ranges
    let limits := (120000,128000)
    let free := (limits.1-body.length, limits.2-body.utf8ByteSize)
    let began ← IO.monoMsNow
    let origins := Std.HashSet.ofArray (bound.map (·.binding.owner))
    let auditedDocs := docs.filter (origins.contains ∘ (·.owner))
    let crossed := arms.map fun (name,graph) => Id.run do
      let seeds := graph.seeds shown
      let allInputs := frames (hashDistinct (graph.witnesses.map Witness.conditionPart).toList)
      let reachable := (bound.filter (fun read : Read => allInputs.coversBinding read.binding)).map Read.source
      let outcomes := fun (ws : Array (Witness source.head.identity)) =>
        let owners := Std.HashSet.ofArray (ws.map (fun w : Witness source.head.identity =>
          (w.edge.consumer,w.consumer.owner,w.consumer.work)))
        let supported := bound.filter fun (read : Read) =>
          owners.contains (read.occurrence,read.binding.owner,read.binding.work)
        RequiredDelivery.assess targets (baseline ++ supported.map Read.source)
      let depths := [1,2,4,2*graph.witnesses.size+1]
      let sweeps := depths.map fun depth => Id.run do
        let cut := graph.cut seeds depth
        let score := fun ws => bridgePacket ws shown auditedDocs bound targets baseline limits
        return Json.mkObj [("depth",toJson depth),("forward",score cut.forward),
          ("backward",score cut.backward),("bridge",score cut.bridge),
          ("forwardOutcomes",toJson (outcomes cut.forward)),("backwardOutcomes",toJson (outcomes cut.backward)),
          ("bridgeOutcomes",toJson (outcomes cut.bridge)),
          ("bridgeWithinRemainingBudget",bridgePacket cut.bridge shown auditedDocs bound targets baseline free)]
      return Json.mkObj [("mode",toJson name),("checkedEdges",toJson graph.witnesses.size),
        ("visibleInputConsumers",toJson seeds.visibleInputs.size),("visibleResultConsumers",toJson seeds.visibleResults.size),
        ("allInputSpansCoverage",toJson (RequiredDelivery.assess targets (baseline ++ reachable))),
        ("allConsumerOutcomes",toJson (outcomes graph.witnesses)),
        ("sweeps",toJson sweeps)]
    results := results.push (Json.mkObj [("topic",toJson label),("bodySha256",toJson digest),
      ("baseline",toJson (RequiredDelivery.assess targets baseline)),("remainingBytes",toJson free.2),
      ("remainingCharacters",toJson free.1),("elapsedMs",toJson ((← IO.monoMsNow)-began)),("arms",toJson crossed)])
  assert ((← PageMap.pin source.directory).head == source.head) "source changed during readback"
  return Json.mkObj [("sourceRoot",toJson (source.head.root.map (·.checksum))),
    ("sourceRevision",toJson source.head.revision),("documents",toJson docs.size),
    ("facts",toJson facts.size),("indexMode",toJson rebuilt.mode),
    ("indexMs",toJson (refreshed-started)),("preparationMs",toJson (preparedMs-(refreshed-started))),
    ("results",toJson results)]

private def bridgeScenario (root : FilePath) : IO Json := do
  assert (root.isAbsolute && !(← root.pathExists) &&
    (← IO.getEnv "EGGSHELL_DATA_ROOT") == some (root / "private").toString) "expected a new fixture directory"
  IO.FS.createDir root
  let snapshot ← PageMap.create (root / "work.egg") (Persistence.valueToJson (.text "observed path fixture")).compress
  let event := fun (name : String) (request response : List (String × String)) =>
    ({name := "mcp__archive__resource",useId := name,
      input := (Json.mkObj (request.map fun (k,v) => (k,toJson v))).compress,
      response := (Json.mkObj (response.map fun (k,v) => (k,toJson v))).compress} : Plugin.ToolEvent)
  let catalogueKey := "/inventory/readings/atlas-17"
  let recordKey := "/inventory/originals/mesa-32"
  let neighbourKey := "/inventory/datelogs/bay-58"
  let auxiliaryKey := "/inventory/cases/plains-95"
  let calls := [event "read-catalogue" [("input","observation names")] [("resource",catalogueKey)],
    event "joined-measurement" [("resource",catalogueKey)] [("reading",recordKey),("nearby",neighbourKey)],
    event "independent-origin" [("input","other cases")] [("resource",auxiliaryKey)],
    event "neighbour" [("resource",neighbourKey)] [("direction","west")],
    event "read-result" [("original",recordKey),("extra",auxiliaryKey)] [("status","observed")]]
  let source ← publish snapshot root "fixed observation chain" calls
  let replayed ← Journal.refresh source .database ((← IO.monoMsNow)+5000)
  assert (replayed.complete && replayed.pending == 0) "fixture did not index the original calls"
  let source ← PageMap.pin source.directory
  let (docs,_,catalogue) ← archived source
  let mut endpoint := #[]
  for name in ["read-catalogue","read-result"] do
    let some doc := docs.find? (fun d => d.occurrences.any (·.useId == name)) |
      throw (IO.userError "missing native fixture endpoint")
    let some raw := doc.source | throw (IO.userError "missing native fixture payload")
    endpoint := endpoint.push (render ⟨⟨source.head.identity,doc.owner,doc.work,0,raw.length⟩,raw⟩)
  let shown := presented (String.join endpoint.toList) docs #[]
  let graph := ObservedWorkBridges.prepare catalogue.witnesses
  let cut := graph.cut (graph.seeds shown) 1
  let connects := fun (w : Witness source.head.identity) (a b : String) =>
    w.edge.producer.useId == a && w.edge.consumer.useId == b
  assert (cut.bridge.any (fun w => connects w "joined-measurement" "read-result") &&
    !cut.bridge.any (fun w => connects w "independent-origin" "read-result" ||
      connects w "joined-measurement" "neighbour") &&
    cut.forward.any (fun w => connects w "joined-measurement" "neighbour") &&
    cut.backward.any (fun w => connects w "independent-origin" "read-result"))
    "the bridge must have both visible endpoints through the chosen occurrences"
  let parts := ObservedWorkBridges.supplements cut.bridge shown
  let packet := String.join (parts.toList.map render)
  let actual := presented packet docs #[]
  assert (parts.all (actual.coversBinding ∘ (·.binding)) && containsText packet recordKey)
    "expected the original intermediate observation to be printed"
  return Json.mkObj [("checkedEdges",toJson graph.witnesses.size),("bridgeEdges",toJson cut.bridge.size),
    ("forwardEdges",toJson cut.forward.size),("backwardEdges",toJson cut.backward.size),
    ("supplementVerified",toJson true),("supplementBytes",toJson packet.utf8ByteSize)]

private def contrastArchive (source : PageMap.Snapshot) (questions manifest : FilePath) : IO Json := do
  let frozen ← IO.ofExcept (Json.parse (← IO.FS.readFile manifest))
  let audit := frozen.getObjValD "audit"
  assert (audit.getObjValD "head" == toJson source.head && audit.getObjValD "accepted" == toJson true)
    "not a verified frozen publication"
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let expected ← IO.ofExcept (frozen.getObjValAs? (Array String) "followupPromptSha256")
  let started ← IO.monoMsNow
  let docs ← nativeDocuments source
  let catalogue := StructuredWorkContrasts.prepare source.head.identity docs
  let pairs := catalogue.contrasts
  let preparedMs := (← IO.monoMsNow)-started
  let allOwners := Std.HashSet.ofArray (pairs.flatMap fun pair =>
    #[pair.left.original.document.owner,pair.right.original.document.owner])
  let mut results := #[]
  for topic in topics do
    let label ← IO.ofExcept (topic.getObjValAs? Nat "topic")
    let targets ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
    let bindings ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
    let reads ← bindings.mapM fun binding => IO.ofExcept (binding.getObjValAs? Read "read")
    let question ← IO.FS.readFile (questions / s!"{label}.txt")
    assert (expected[label-1]? == some (Sha256.hex question.toUTF8)) "foreign question"
    let selected := StructuredWorkContrasts.choose? catalogue question
    let body := ((selected.bind (contrastPacket · 128000)).map (·.1)).getD ""
    let possible := (reads.filter (allOwners.contains ∘ (·.binding.owner))).map (·.source)
    let reached := RequiredDelivery.assess targets possible
    let delivered := RequiredDelivery.assess targets (OriginalEvidence.groundedRanges body docs reads)
    results := results.push (Json.mkObj [("topic",toJson label),
      ("specifiedContrast",toJson selected.isSome),("reachableFromAnyPairedOwner",toJson reached),
      ("printedOriginals",toJson delivered),("printedBytes",toJson body.utf8ByteSize)])
  assert ((← PageMap.pin source.directory).head == source.head) "source mutated during contrast readback"
  return Json.mkObj [("sourceRoot",toJson (source.head.root.map (·.checksum))),
    ("sourceRevision",toJson source.head.revision),("documents",toJson docs.size),("preparedMs",toJson preparedMs),
    ("structuredObservations",toJson catalogue.observations),("inputAxes",toJson catalogue.axes),
    ("comparableAxes",toJson catalogue.comparableAxes),("contrasts",toJson pairs.size),("cases",toJson results)]

def main (args : List String) : IO Unit := do
  if let ["reference-index-fixture",path] := args then
    IO.println (← referenceIndexFixture (.mk path)).compress
    return
  if let ["linked-producer-fixture",root,workspace] := args then
    IO.println (← linkedProducerFixture (.mk root) (.mk workspace)).compress
    return
  if let ["capture-source-study",workspace,database,plan] := args then
    return ← captureSources (.mk workspace) (.mk database) (.mk plan)
  if let ["freeze-source-study",workspace,database,questions,output] := args then
    return ← freezeSources (.mk workspace) (.mk database) (.mk questions) (.mk output)
  if let ["audit-source-study",root] := args then
    IO.println (← auditSourceStudy (.mk root)).compress
    return
  if let "audit-published-links" :: database :: manifest :: cells := args then
    IO.println (← auditPublishedLinks (.mk database) (.mk manifest) (cells.map .mk)).compress
    return
  if let ["observed-read-refinement-fixture",path] := args then
    IO.println (← refinementScenario (.mk path)).compress
    return
  if let "observed-read-refinement" :: database :: workspace :: manifest :: cells := args then
    IO.println (← refinementArchive (← PageMap.pin (.mk database)) (.mk workspace) (.mk manifest) (cells.map .mk)).compress
    return
  if let ["observed-work-bridges-fixture",path] := args then
    IO.println (← bridgeScenario (.mk path)).compress
    return
  if let "observed-work-bridges" :: database :: workspace :: manifest :: cells := args then
    IO.println (← bridgeArchive (← PageMap.pin (.mk database)) (.mk workspace) (.mk manifest) (cells.map .mk)).compress
    return
  if let ["structured-contrasts",root] := args then
    IO.println (← contrastScenario (.mk root)).compress
    return
  if let ["structured-contrasts-archived",database,questions,manifest] := args then
    IO.println (← contrastArchive (← PageMap.pin (.mk database)) (.mk questions) (.mk manifest)).compress
    return
  if let ["frontier",provider,database,questions,manifest,out] := args then
    let source ← PageMap.pin (.mk database)
    IO.println (← frontier (.mk provider) source (.mk questions) (.mk manifest) (.mk out)).compress
    return
  if let ["inspect",database] := args then
    let snapshot ← PageMap.pin (.mk database)
    let (_,facts,catalogue) ← archived snapshot
    IO.println ((Json.mkObj [("facts",toJson facts.size),("witnesses",toJson (catalogue.witnesses.map fun w =>
      Json.mkObj [("producer",toJson w.edge.producer.useId),("consumer",toJson w.edge.consumer.useId),
        ("condition",toJson w.condition.payload),("term",toJson w.edge.term)]))]).compress)
    return
  if let ["frozen",database,questions,manifest,out] := args then
    let source ← PageMap.pin (.mk database)
    IO.println (← qualify source (.mk questions) (.mk manifest) (.mk out)).compress
    return
  let [path] := args | throw (IO.userError "expected new scratch directory")
  let root := FilePath.mk path
  assert (root.isAbsolute && (← IO.getEnv "EGGSHELL_DATA_ROOT") == some (root / "private").toString)
    "set EGGSHELL_DATA_ROOT to the private directory in a new scratch directory"
  IO.FS.createDir root
  IO.println (← scenario root).compress

end Eggshell.Research.QuestionWorkEvidenceCheck

def main := Eggshell.Research.QuestionWorkEvidenceCheck.main

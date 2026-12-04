import Eggshell.SynapseLive
import Eggshell.ConsumedWindows
import Eggshell.CanonicalSourceCache
import Eggshell.CanonicalSourceDelivery
import tools.SourceWindow
import tools.research.RepeatedSourceRuns
import tools.research.EdgeSourceIntersection
import tools.research.ConsumerResultPassages
import tools.research.RawPacketFit
import tools.research.WitnessedFileCover
import tools.research.InvestigationTransitions
import tools.research.OriginalEvidence
import tools.research.ObservedReadAudit
import tools.research.StudyAccounting

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction Eggshell.Research

private structure Topic where
  topic : Nat
  required : Array OriginalEvidence.Reference
  deriving FromJson

private def require (b : Bool) (msg : String) : IO Unit := unless b do throw (IO.userError msg)

private def jsonFile (p : FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile p))

private def nativeOutput? (response : String) : Option String :=
  match Json.parse response with
  | .ok (.str s) => some s
  | .ok object@(.obj _) => (object.getObjValAs? String "output").toOption
  | _ => none

private structure CommandOutput where
  text : Option String
  streamed : String
  succeeded : Bool

private def visibleExcerpt? (terminal captured : String) : Option Nat := do
  let heading :: lineCount :: "" :: lines := captured.splitOn "\n" | none
  let count ← heading.dropPrefix? "Warning: truncated output (original token count: "
  let total ← (← count.toString.dropSuffix? ")").toString.toNat?
  let expectedLines := (terminal.splitOn "\n").length - (if terminal.endsWith "\n" then 1 else 0)
  guard (lineCount == "Total output lines: " ++ toString expectedLines)
  let [left,right] := (String.intercalate "\n" lines).splitOn " tokens truncated…" | none
  let amount :: parts := (left.splitOn "…").reverse | none
  let omittedTokens ← amount.toNat?
  let prefixText := String.intercalate "…" parts.reverse
  guard (0 < omittedTokens && omittedTokens < total && !prefixText.isEmpty && !right.isEmpty)
  guard (terminal.startsWith prefixText && terminal.endsWith right)
  let visibleBytes := prefixText.utf8ByteSize + right.utf8ByteSize
  guard (visibleBytes < terminal.utf8ByteSize)
  return terminal.utf8ByteSize - visibleBytes

private def sampleExcerpt := "Warning: truncated output (original token count: 9)\nTotal output lines: 2\n\n前…2 tokens truncated…後\n"
#guard visibleExcerpt? "前中\n段後\n" sampleExcerpt == some 7
#guard (visibleExcerpt? "別中\n段後\n" sampleExcerpt).isNone
#guard (visibleExcerpt? "前中\n段外\n" sampleExcerpt).isNone
#guard (visibleExcerpt? "前中段後\n" sampleExcerpt).isNone

private def terminalOutputs (file : FilePath) (thread turn : String) : IO (Std.HashMap String CommandOutput) := do
  let stream ← IO.FS.Handle.mk file .read
  let mut deltas : Std.HashMap String String := {}
  let mut result := {}
  repeat
    let line ← stream.getLine
    if line.isEmpty then break
    let record ← IO.ofExcept (Json.parse line)
    let message := record.getObjValD "message"
    let p := message.getObjValD "params"
    if record.getObjValD "direction" != toJson "server" ||
        p.getObjValD "threadId" != toJson thread || p.getObjValD "turnId" != toJson turn then continue
    let method := message.getObjValD "method"
    if method == toJson "item/commandExecution/outputDelta" then
      let id ← IO.ofExcept (p.getObjValAs? String "itemId")
      let delta ← IO.ofExcept (p.getObjValAs? String "delta")
      require (!result.contains id) "command output arrived after completion"
      deltas := deltas.insert id (deltas.getD id "" ++ delta)
    if method != toJson "item/completed" then continue
    let item := p.getObjValD "item"
    if item.getObjValD "type" != toJson "commandExecution" then continue
    let id ← IO.ofExcept (item.getObjValAs? String "id")
    require (!result.contains id) "duplicate terminal command ID"
    let output ← IO.ofExcept (item.getObjValAs? (Option String) "aggregatedOutput")
    let succeeded := item.getObjValD "status" == toJson "completed" && item.getObjValD "exitCode" == toJson 0
    result := result.insert id ⟨output, deltas.getD id "", succeeded⟩
    deltas := deltas.erase id
  require deltas.isEmpty "command output without completion"
  return result

/-- Correlate an incomplete native operation with the host trace. A host can
start a Pre hook and never report its completion. This observation does not
establish whether the command ran or why the host stopped reporting it. -/
private def hostEventsForOpenStarts (exchange : FilePath) (thread turn : String)
    (ids : Array String) : IO (Array Json) := do
  if ids.isEmpty then return #[]
  let stream ← IO.FS.Handle.mk exchange .read
  let mut observations : Std.HashMap String (Array Json) := {}
  repeat
    let line ← stream.getLine
    if line.isEmpty then break
    let row ← IO.ofExcept (Json.parse line)
    let message := row.getObjValD "message"
    let params := message.getObjValD "params"
    unless row.getObjValD "direction" == toJson "server" &&
        params.getObjValD "threadId" == toJson thread && params.getObjValD "turnId" == toJson turn do continue
    let method := message.getObjValD "method"
    unless method == toJson "hook/started" || method == toJson "hook/completed" do continue
    let run := params.getObjValD "run"
    let runId ← IO.ofExcept (run.getObjValAs? String "id")
    let some id := ids.find? (fun id => runId.endsWith (":" ++ id)) | continue
    let record := Json.mkObj [("event",run.getObjValD "eventName"),("method",method),
      ("status",run.getObjValD "status"),("startedAt",run.getObjValD "startedAt"),
      ("completedAt",run.getObjValD "completedAt")]
    observations := observations.insert id ((observations.getD id #[]).push record)
  return ids.map (fun id => Json.mkObj [("useId",toJson id),("host",toJson (observations.getD id #[]))])

private def originalDocuments (snapshot : DB.PageMap.Snapshot) : IO (Array Document × Array Read) := do
  let reader ← Persistence.Store.NodeReader.new snapshot
  let mut documents := #[]
  let mut reads := #[]
  for entry in ← Build.entries snapshot do
    let doc ← Build.document reader entry.id
    documents := documents.push doc
    if let .ok rs := recordedRows snapshot.head.identity doc then reads := reads ++ rs
  return (documents,reads)

private def freeze (snapshot : DB.PageMap.Snapshot) (documents : Array Document) (reads : Array Read)
    (workspace references : String) : IO (Array Json) := do
  let topics ← IO.ofExcept (fromJson? (α := Array Topic) (← jsonFile (.mk references)))
  let mut availability := #[]
  for topic in topics do
    let resolved ← OriginalEvidence.resolve (.mk workspace) snapshot.head.identity documents reads topic.required
    let frozen ← IO.ofExcept (RequiredDelivery.freeze resolved.requirements (resolved.reads.map (·.source)))
    availability := availability.push (Json.mkObj [("topic",toJson topic.topic),("eligible",toJson frozen.units.size),
      ("items",toJson frozen),("bindings",toJson resolved.bindings)])
  return availability

/-- An interrupted investigation has no completed seed answer. Audit its
durable tool observations separately so it cannot enter an answering cohort. -/
private def interruptedPrefix (root : FilePath) (workspace references : String) : IO Unit := do
  require ((← IO.getEnv "EGGSHELL_DATA_ROOT") == some (root / "private").toString) "wrong reader data root"
  let run := root / "seed-run"
  let usage ← jsonFile (run / "usage.json")
  require (usage.getObjValD "terminalStatus" == toJson "interrupted" &&
    usage.getObjValD "protocolPassed" == toJson false && !(← (run / "answer.txt").pathExists))
    "expected an interrupted investigation without a final answer"
  let exchange := run / "exchange.jsonl"
  let #[(thread,turn)] ← StudyAccounting.discover exchange | throw (IO.userError "ambiguous interrupted turn")
  let scope := usage.getObjValD "scope"
  require (scope.getObjValD "threadId" == toJson thread && scope.getObjValD "turnId" == toJson turn)
    "usage belongs to a different turn"
  let terminal ← terminalOutputs exchange thread turn
  let stream ← IO.FS.Handle.mk exchange .read
  let mut pre := 0
  let mut post := 0
  repeat
    let line ← stream.getLine
    if line.isEmpty then break
    let row ← IO.ofExcept (Json.parse line)
    let msg := row.getObjValD "message"
    let p := msg.getObjValD "params"
    unless row.getObjValD "direction" == toJson "server" && msg.getObjValD "method" == toJson "hook/completed" &&
        p.getObjValD "threadId" == toJson thread && p.getObjValD "turnId" == toJson turn do continue
    let hook := p.getObjValD "run"
    if hook.getObjValD "eventName" == toJson "preToolUse" then pre := pre+1
    if hook.getObjValD "eventName" == toJson "postToolUse" then post := post+1
  let source ← DB.PageMap.pin (root / "work.egg")
  let some journal ← Journal.open? source | throw (IO.userError "missing published journal")
  let events ← Journal.turnEntries journal ⟨thread,turn⟩
  let records ← Provenance.records source
  let reader ← Persistence.Store.NodeReader.new source
  let mut starts : Std.HashSet String := {}
  let mut finishes : Std.HashSet String := {}
  let mut answers := 0
  for event in events do
    match event.payload with
    | .start occurrence .. =>
      require (!starts.contains occurrence.useId) "duplicate start"
      starts := starts.insert occurrence.useId
    | .finish occurrence name input output _ =>
      require (!finishes.contains occurrence.useId) "duplicate finish"
      finishes := finishes.insert occurrence.useId
      let #[record] := records.filter (·.origin.occurrence == occurrence) | throw (IO.userError "ambiguous original")
      let doc ← Provenance.checkedDocument reader record.origin
      require (doc.workText == some (name ++ "\n" ++ input) && doc.source == some output)
        "stored Work or original output differs from its PostToolUse journal event"
    | .answer .. => answers := answers+1
  let commandsFound := terminal.toArray.countP fun (id,_) => finishes.contains id
  let (documents,reads) ← originalDocuments source
  let topics ← freeze source documents reads workspace references
  let intact := pre == starts.size && post == finishes.size && starts == finishes && answers == 0 &&
    commandsFound == terminal.size && post > 0 && (← DB.PageMap.pin (root / "work.egg")).head == source.head
  IO.println (Json.mkObj [("interruptedWorkIntact",toJson intact),("head",toJson source.head),("topics",toJson topics),
    ("referencesSha256",toJson (Sha256.hex (← IO.FS.readBinFile (.mk references)))),("revision",toJson source.head.revision),
    ("sourceRoot",toJson (source.head.root.map (·.checksum))),("preToolHooks",toJson pre),("postToolHooks",toJson post),
    ("starts",toJson starts.size),("verifiedWorkAndOutputs",toJson finishes.size),("answerEvents",toJson answers),
    ("terminalCommandIdsFound",toJson commandsFound),("terminalCommands",toJson terminal.size)]).compress
  require intact "interrupted tool history is incomplete"

/-- Locate the first possible loss before ranking: does the warmed file-line
registry represent a complete frozen alternative? This is an index audit,
independent of hook output and of which model generated the investigation. -/
private def fileIndexCoverage (root report : FilePath) : IO Unit := do
  let source ← DB.PageMap.pin (root / "work.egg")
  let audit ← jsonFile report
  require (audit.getObjValD "head" == toJson source.head) "frozen evidence belongs to another publication"
  let some ready ← CanonicalSource.Cache.openShared? source | throw (IO.userError "source line index unavailable")
  let ranges := ready.registry.store.map fun row => Range.mk (.file row.key.file) row.key.line row.key.line
  let mut topics := #[]
  for topic in ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics") do
    let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
    let missing := frozen.units.filter fun unit => !unit.alternatives.any (fun target => covered target ranges)
    topics := topics.push (Json.mkObj [("topic",topic.getObjValD "topic"),("eligible",toJson frozen.units.size),
      ("represented",toJson (frozen.units.size-missing.size)),("missingFromFileIndex",toJson (missing.map (·.names)))])
  require ((← DB.PageMap.pin (root / "work.egg")).head == source.head) "publication changed during index audit"
  IO.println (Json.mkObj [("sourceRoot",toJson (source.head.root.map (·.checksum))),("rows",toJson ranges.size),
    ("payloadSha256",toJson ready.metadata.payload),("topics",toJson topics)]).compress


private def projectWindows (slots : Array (String × Array Nat)) (docs : Std.HashMap String Document)
    (ids : Std.HashMap String Original) : IO (Array Range) := do
  let mut ranges := #[]
  for (owner,indices) in slots do
    let some doc := docs[owner]? | throw (IO.userError "unknown vector-window owner")
    let prefixChars := (doc.workText.getD "").length+1
    let sourceLength := (ids[owner]?.map (·.chars)).getD 0
    let windowCount := (max 1 (sourceLength+prefixChars)+383)/384
    for index in indices do
      require (index < windowCount) "window index beyond immutable Work and output"
      if let some span := SourceWindow.project sourceLength prefixChars index then
        let some original := ids[owner]? | throw (IO.userError "window has no original bytes")
        ranges := ranges.push (Range.original original span.first span.last)
  return compactRanges ranges

private def traceWindowStage (slots : Array (String × Array Nat)) (docs : Std.HashMap String Document)
    (ids : Std.HashMap String Original) (registry : CanonicalSource.Registry)
    (frozen : RequiredDelivery.Frozen) : IO Json := do
  let raw ← projectWindows slots docs ids
  let touches := fun (r : Range) => raw.any (fun p => p.subject == r.subject && p.first ≤ r.last && r.first ≤ p.last)
  let mut units := #[]
  for unit in frozen.units do
    let mut complete := false
    let mut touched := false
    let mut bestRows := 0
    for r in unit.alternatives do
      match r.subject with
      | .original _ =>
        complete := complete || covered r raw
        touched := touched || touches r
      | .file _ =>
        let some block := registry.resolve? r | continue
        let mut count := 0
        for row in block.rows do
          let mut hasRow := false
          for origin in row.origins do
            let some original := ids[origin.binding.owner]? | throw (IO.userError "file row with unknown origin")
            let path := Range.original original origin.binding.first origin.binding.limit
            hasRow := hasRow || covered path raw
            touched := touched || touches path
          if hasRow then count := count+1
        bestRows := max bestRows count
        complete := complete || count == block.rows.size
    units := units.push (Json.mkObj [("names",toJson unit.names),("touched",toJson touched),
      ("complete",toJson complete),("completeFileRows",toJson bestRows)])
  return Json.mkObj [("owners",toJson slots.size),("slots",toJson (slots.map (·.2.size)).sum),
    ("originalChars",toJson (raw.map (fun r => r.last-r.first+1)).sum),("units",toJson units)]

private def consumerSourcePacket (consumers : Std.HashSet Occurrence) (registry : CanonicalSource.Registry)
    (database : String) (docs : Array Document) (reads : Array Read) (frozen : RequiredDelivery.Frozen) : IO Json := do
  let mut rows := #[]
  for row in registry.store do
    let origins := row.origins.filter (fun o => o.binding.database == database && consumers.contains o.occurrence)
    unless origins.isEmpty do rows := rows.push {row with origins}
  let part : CanonicalSource.Delivery.Part := {rows := ← IO.ofExcept (CanonicalSource.Delivery.merge rows)}
  let body := part.render
  let seen := presented body docs reads
  let complete := seen.ranges ++ (reads.filter (fun r => seen.coversBinding r.binding)).map (·.source)
  let fileRanges := part.rows.map fun row => Range.mk (.file row.key.file) row.key.line row.key.line
  return Json.mkObj [("rows",toJson part.rows.size),("chars",toJson body.length),("bytes",toJson body.utf8ByteSize),
    ("bodySha256",toJson (Sha256.hex body.toUTF8)),("coverage",toJson (RequiredDelivery.assess frozen complete)),
    ("fileRangeCoverage",toJson (RequiredDelivery.assess frozen fileRanges))]

private def alignmentDomain (source : DB.PageMap.Snapshot) (receipt : Json)
    (docs : Array Document) (ids : Std.HashMap String Original)
    (registry : CanonicalSource.Registry) (reads : Array Read) (frozen : RequiredDelivery.Frozen) : IO Json := do
  let some links ← ConsumedWindows.openAt? source | throw (IO.userError "no matching alignment index")
  let some graph ← Index.openShared? source | throw (IO.userError "no matching consumption index")
  let mut evidence : Std.HashSet String := {}
  for entry in ← IO.ofExcept (receipt.getObjValAs? (Array Json) "offers") do
    let offer := entry.getObjValD "offer"
    if offer.getObjValD "kind" != toJson "consumption" then continue
    let id ← IO.ofExcept (offer.getObjValAs? String "evidence")
    evidence := evidence.insert id
  let tables ← links.foldRange ⟨"0","g"⟩ (fun (admitted,total) (id,value) => do
    let some bytes := value | return (admitted,total)
    let some text := String.fromUTF8? bytes | throw (IO.userError "invalid alignment posting")
    let mut admitted := admitted
    let mut total := total
    for link in ← IO.ofExcept (Json.parse text >>= fromJson? (α := Array ConsumedWindows.Link)) do
      total := total.insert link.consumer (link.toSlot :: total.getD link.consumer [])
      if evidence.contains id then
        admitted := admitted.insert link.consumer (link.toSlot :: admitted.getD link.consumer [])
    return (admitted,total)) (({} : Std.HashMap String (List Nat)),({} : Std.HashMap String (List Nat)))
  let docsById := Std.HashMap.ofList (docs.toList.map fun d => (d.owner,d))
  let mut producers : Std.HashSet Occurrence := {}
  let mut consumers : Std.HashSet Occurrence := {}
  let mut resolved : Std.HashSet String := {}
  for doc in docs do
    for occurrence in doc.occurrences do
      let found ← graph.lookup (.consumer occurrence) 65536 ((← IO.monoMsNow)+30000)
      require found.complete "incomplete consumer audit"
      for e in found.checked do
        if !evidence.contains e.identity then continue
        let .consumed edge := e.fact | throw (IO.userError "unwitnessed consumption")
        producers := producers.insert edge.producer
        consumers := consumers.insert edge.consumer
        resolved := resolved.insert e.identity
  require (resolved.size == evidence.size) "admitted edge missing from immutable graph"
  let allWindows := fun (occurrences : Std.HashSet Occurrence) => docs.filterMap fun d => do
    guard (d.occurrences.any occurrences.contains)
    let count := (max 1 ((d.workText.getD "").length+1+(d.source.getD "").length)+383)/384
    return (d.owner,Array.range count)
  let assess := fun slots => traceWindowStage slots docsById ids registry frozen
  let selected := fun (table : Std.HashMap String (List Nat)) =>
    table.toArray.map fun (owner,ns) => (owner,(hashDistinct ns).toArray)
  return Json.mkObj [("facts",toJson resolved.size),
    ("consumerSourcePacket",← consumerSourcePacket consumers registry source.head.identity docs reads frozen),
    ("allAlignedWindows",← assess (selected tables.1)),("allPublishedLinks",← assess (selected tables.2)),
    ("allProducerWindows",← assess (allWindows producers)),("allConsumerWindows",← assess (allWindows consumers))]

private def fileDeliveryTrace (root report cell : FilePath) (windows : Bool := false) (alignment : Bool := false)
    (edgeWorkspace : Option FilePath := none) (middle : Bool := false)
    (operationChannel : Option ConsumerAliasRows.Channel := none) (consumerResults := false)
    (fileCover : Option FilePath := none) (sourceRanking : Option FilePath := none) : IO Unit := do
  let source ← DB.PageMap.pin (root / "work.egg")
  let audit ← jsonFile report
  require (audit.getObjValD "head" == toJson source.head) "frozen evidence belongs to another publication"
  let result ← jsonFile (cell / "result.json")
  require (result.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum))) "foreign hook result"
  let some topic := (← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")).find?
    (fun t => t.getObjValD "topic" == result.getObjValD "topic") | throw (IO.userError "unknown topic")
  let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let body ← IO.FS.readFile (cell / "body.txt")
  require (toJson (Sha256.hex body.toUTF8) == result.getObjValD "bodySha256") "altered body"
  let mut receipts := #[]
  let mut windowReceipt := Json.null
  for entry in ← (cell / "reader/receipts").readDir do
    if !(← (entry.path / "synaptic-delivery.json").pathExists) then continue
    let published := (← jsonFile (entry.path / "published.json")).getObjValD "data"
    let raw ← IO.ofExcept (published.getObjValAs? String "output")
    let stdout ← IO.ofExcept (Json.parse raw)
    require (published.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) &&
      (stdout.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body) "foreign published body"
    receipts := receipts.push ((← jsonFile (entry.path / "synaptic-delivery.json")).getObjValD "data")
    if windows then
      let logged ← jsonFile (entry.path / "window-evidence.json")
      require (logged.getObjValD "receipt" == toJson entry.fileName) "foreign window receipt"
      windowReceipt := logged.getObjValD "data"
  let #[receipt] := receipts | throw (IO.userError "ambiguous traversal receipt")
  let complete ← IO.ofExcept (receipt.getObjValAs? Bool "complete")
  if !windows && !complete then
    -- A truncated walk can still bound what every stored operation could
    -- supply. Keep the admitted set tied to the actual, empty receipt.
    require (operationChannel.isSome &&
      receipt.getObjValD "offers" == Json.arr #[] && receipt.getObjValD "bundles" == Json.arr #[])
      "incomplete traversal"
  let mut located := #[]
  for bundle in ← IO.ofExcept (receipt.getObjValAs? (Array Json) "bundles") do
    if bundle.getObjValD "located" == toJson true then
      located := located ++ (← IO.ofExcept (bundle.getObjValAs? (Array Range) "members"))
  let (docs,reads) ← originalDocuments source
  let identities := docs.foldl (fun found doc => match doc.source with
    | some raw => found.insert doc.owner (ObservationContext.originalSubject doc.work raw)
    | none => found) ({} : Std.HashMap String Original)
  let mut reads := reads
  for binding in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
    reads := reads.push (← IO.ofExcept (binding.getObjValAs? Read "read"))
  let shown := presented body docs reads
  let delivered := shown.ranges ++ (reads.filter (fun row => shown.coversBinding row.binding)).map (·.source)
  require (toJson (RequiredDelivery.assess frozen delivered) == result.getObjValD "coverage") "delivery replay differs"
  if let some workspace := fileCover then
    require (windowReceipt.getObjValD "publications" == toJson #[source.head.root.map (·.checksum)]) "foreign window publication"
    let scores ← sourceRanking.mapM fun path => do
      let data ← jsonFile path
      require (data.getObjValD "sourceRoot" == result.getObjValD "sourceRoot") "foreign score publication"
      return (data,← IO.ofExcept (result.getObjValAs? String "promptSha256"))
    let report ← WitnessedFileCover.audit source.head.identity docs reads delivered frozen workspace windowReceipt body scores
    require ((← DB.PageMap.pin (root / "work.egg")).head == source.head) "source changed during file audit"
    IO.println (Json.mkObj [("topic",result.getObjValD "topic"),("actual",result.getObjValD "coverage"),
      ("sourceRoot",result.getObjValD "sourceRoot"),("bodySha256",result.getObjValD "bodySha256"),("fileCover",report)]).compress
    return
  if consumerResults then
    let measures ← ConsumerResultPassages.audit source docs reads delivered frozen windowReceipt
    require ((← DB.PageMap.pin (root / "work.egg")).head == source.head) "source changed during consumer audit"
    IO.println (Json.mkObj [("topic",result.getObjValD "topic"),("bodySha256",result.getObjValD "bodySha256"),
      ("sourceRoot",result.getObjValD "sourceRoot"),("actual",result.getObjValD "coverage"),("measures",measures)]).compress
    return
  let some ready ← CanonicalSource.Cache.openShared? source | throw (IO.userError "source index unavailable")
  if edgeWorkspace.isSome || operationChannel.isSome then
    let cohort ← if middle then do
        let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
        some <$> topics.mapM (fun q => IO.ofExcept (q.getObjValAs? RequiredDelivery.Frozen "items"))
      else pure none
    let measures ← EdgeSourceIntersection.audit source receipt docs ready.registry reads delivered frozen
      (edgeWorkspace.getD root) cohort operationChannel
    require ((← DB.PageMap.pin (root / "work.egg")).head == source.head) "publication moved during source audit"
    IO.println (Json.mkObj [("topic",result.getObjValD "topic"),("sourceRoot",result.getObjValD "sourceRoot"),
      ("promptSha256",result.getObjValD "promptSha256"),("bodySha256",result.getObjValD "bodySha256"),
      ("actual",result.getObjValD "coverage"),("completeGraph",toJson complete),("measures",measures)]).compress
    return
  if alignment then
    let domain ← alignmentDomain source receipt docs identities ready.registry reads frozen
    require ((← DB.PageMap.pin (root / "work.egg")).head == source.head) "source changed during audit"
    IO.println (Json.mkObj [("topic",result.getObjValD "topic"),("sourceRoot",result.getObjValD "sourceRoot"),
      ("bodySha256",result.getObjValD "bodySha256"),("actual",result.getObjValD "coverage"),("domain",domain)]).compress
    return
  if windows then
    require (windowReceipt.getObjValD "publications" == toJson #[source.head.root.map (·.checksum)]) "window receipt belongs to other publications"
    let documents := Std.HashMap.ofList (docs.toList.map (fun doc => (doc.owner,doc)))
    let mut stages := #[]
    for stage in ["initial","numericalFocus","refinedFocus","renderer"] do
      let field ← IO.ofExcept (windowReceipt.getObjVal? stage)
      if stage == "numericalFocus" && field == Json.null then
        stages := stages.push (stage,Json.null)
      else
        let slots ← IO.ofExcept (fromJson? (α := Array (String × Array Nat)) field)
        stages := stages.push (stage,← traceWindowStage slots documents identities ready.registry frozen)
    require ((← DB.PageMap.pin (root / "work.egg")).head == source.head) "publication changed during window audit"
    IO.println (Json.mkObj [("topic",result.getObjValD "topic"),("sourceRoot",result.getObjValD "sourceRoot"),
      ("promptSha256",result.getObjValD "promptSha256"),("bodySha256",result.getObjValD "bodySha256"),
      ("synapticComplete",receipt.getObjValD "complete"),("delivered",result.getObjValD "coverage"),
      ("stages",Json.mkObj stages.toList)]).compress
    return
  let mut items := #[]
  for unit in frozen.units do
    let locatedAlternatives := unit.alternatives.map fun path => Json.mkObj [
      ("subject",toJson (if path.file?.isSome then "file" else "original-output")),
      ("touched",toJson (located.any (fun q => path.subject == q.subject && path.first ≤ q.last && q.first ≤ path.last))),
      ("complete",toJson (covered path located))]
    let mut alternatives := #[]
    for target in unit.alternatives do
      let some file := target.file? | continue
      let some block := ready.registry.resolve? target | throw (IO.userError "frozen file interval missing from registry")
      let mut owned := #[]
      let mut reached := #[]
      let mut touched := #[]
      let mut inBody := #[]
      let mut owners : Std.HashSet String := {}
      for row in block.rows do
        let atFile := Range.mk (.file file) row.key.line row.key.line
        let mut paths := #[atFile]
        for origin in row.origins do
          let some id := identities[origin.binding.owner]? | throw (IO.userError "unknown row origin")
          paths := paths.push (Range.original id origin.binding.first origin.binding.limit)
          owners := owners.insert origin.binding.owner
        if row.origins.any (fun o => shown.bindings.any (fun (owner,_,_) => owner == o.binding.owner)) then
          owned := owned.push row.key.line
        if paths.any (fun path => covered path located) then reached := reached.push row.key.line
        if paths.any (fun p => located.any (fun q => p.subject == q.subject && p.first ≤ q.last && q.first ≤ p.last)) then
          touched := touched.push row.key.line
        if covered atFile delivered || row.origins.any (fun o => shown.coversBinding o.binding) then
          inBody := inBody.push row.key.line
      alternatives := alternatives.push (Json.mkObj [("file",toJson file),("first",toJson target.first),("last",toJson target.last),
        ("owners",toJson owners.toArray.qsortOrd),("linesFromRepresentedOwners",toJson owned),
        ("linesTouchedByLocatedBundles",toJson touched),("wholeLinesInLocatedBundles",toJson reached),
        ("wholeFileLinesInBody",toJson inBody)])
    items := items.push (Json.mkObj [("names",toJson unit.names),("delivered",toJson (unit.alternatives.any (fun r => covered r delivered))),
      ("locatedAlternatives",toJson locatedAlternatives),("fileAlternatives",toJson alternatives)])
  let witnessed := Std.HashSet.ofArray (shown.bindings.map (·.1))
  let mut pool := #[]
  for row in ready.registry.store do
    let some origin := row.origins.find? (fun o => witnessed.contains o.binding.owner) | continue
    pool := pool.push {row with origins := #[origin]}
  let frame : CanonicalSource.Delivery.Part := {rows := ← IO.ofExcept (CanonicalSource.Delivery.merge pool)}
  let rendered := frame.render
  let poolRanges := pool.map fun row => Range.mk (.file row.key.file) row.key.line row.key.line
  let fullReads := Json.mkObj [("verifiedBodyOwners",toJson witnessed.size),("rows",toJson pool.size),
    ("frameChars",toJson rendered.length),("frameBytes",toJson rendered.utf8ByteSize),
    ("representedUnits",toJson (frozen.units.countP fun unit => unit.alternatives.any (fun r => covered r poolRanges)))]
  require ((← DB.PageMap.pin (root / "work.egg")).head == source.head) "publication changed during replay"
  IO.println (Json.mkObj [("topic",result.getObjValD "topic"),("sourceRoot",result.getObjValD "sourceRoot"),
    ("bodySha256",result.getObjValD "bodySha256"),("allFileRowsOfRepresentedOwners",fullReads),("items",toJson items)]).compress

@[noinline] private def recordPresentation (result : IO.Ref Presentation)
    (body : String) (docs : Array Document) (reads : Array Read) : BaseIO Unit :=
  result.set (presented body docs reads)

def main (args : List String) : IO Unit := do
  if let ["observed-reads",database,workspace,candidate,reference,after] := args then
    let some cutoff := after.toNat? | throw (IO.userError "invalid usage update cutoff")
    IO.println (← ObservedReadAudit.run (.mk database) (.mk workspace) (.mk candidate) (.mk reference) cutoff).compress
    return
  if let "observed-read-probes" :: database :: workspace :: candidate :: reference :: after :: plan :: [] := args then
    let some cutoff := after.toNat? | throw (IO.userError "invalid usage update cutoff")
    let probes ← IO.ofExcept (fromJson? (α := Array (String × String)) (← jsonFile (.mk plan)))
    require (!probes.isEmpty) "no probe to compare"
    let paths := probes.map fun (db,cell) => (FilePath.mk db,FilePath.mk cell)
    IO.println (← ObservedReadAudit.run (.mk database) (.mk workspace) (.mk candidate)
      (.mk reference) cutoff paths).compress
    return
  if let ["freeze-publication",trial,workspace,references,manifest] := args then
    let database := FilePath.mk trial / "work.egg"
    let snapshot ← DB.PageMap.pin database
    let prior ← jsonFile (.mk manifest)
    let audit := prior.getObjValD "audit"
    let referenceHash := Sha256.hex (← IO.FS.readBinFile (.mk references))
    require (audit.getObjValD "accepted" == toJson true &&
      audit.getObjValD "referencesSha256" == toJson referenceHash) "unverified parent or changed references"
    let parent ← IO.ofExcept (audit.getObjValAs? DB.PageMap.Head "head")
    require (parent.revision < snapshot.head.revision && (← SourceDelta.read? snapshot parent).isSome)
      "publication must extend the accepted input"
    let (documents,reads) ← originalDocuments snapshot
    let topics ← freeze snapshot documents reads workspace references
    require ((← DB.PageMap.pin database).head == snapshot.head) "source changed during inspection"
    let prompts ← IO.ofExcept (prior.getObjValAs? (Array String) "followupPromptSha256")
    IO.println (Json.mkObj [
      ("followupPromptSha256",toJson prompts),("audit",Json.null),
      ("storedOriginals",Json.mkObj [("head",toJson snapshot.head),("parent",toJson parent),
        ("referencesSha256",toJson referenceHash),("topics",toJson topics)])]).compress
    return
  if let ["terminal-ranges",trial,workspace,references,report] := args then
    let root := FilePath.mk trial
    let audit ← jsonFile (.mk report)
    let snapshot ← DB.PageMap.pin (root / "work.egg")
    require (audit.getObjValD "accepted" == toJson true &&
      audit.getObjValD "head" == toJson snapshot.head &&
      audit.getObjValD "referencesSha256" == toJson (Sha256.hex (← IO.FS.readBinFile (.mk references))))
      "wrong publication or reference list"
    let (documents,_) ← originalDocuments snapshot
    let dependencies := Std.HashSet.ofArray (documents.flatMap (·.files))
    let thread ← IO.ofExcept (audit.getObjValAs? String "thread")
    let turn ← IO.ofExcept (audit.getObjValAs? String "turn")
    let commands ← terminalOutputs (root / "seed-run/exchange.jsonl") thread turn
    let views := commands.toArray.filterMap fun (id,output) =>
      output.text.map fun text => (id,(textLines text).map OriginalEvidence.normalized)
    let topics ← IO.ofExcept (fromJson? (α := Array Topic) (← jsonFile (.mk references)))
    let mut images : Std.HashMap String (String × Array String) := {}
    let mut rows := #[]
    for topic in topics do
      for item in topic.required do
        require (SourceEvidence.safeRelative item.path && 0 < item.first && item.first ≤ item.last)
          "invalid source range"
        if !images.contains item.path then
          let bytes ← FileSystem.boundedBytes (FilePath.mk workspace / item.path) (16*1024*1024)
          let some source := String.fromUTF8? bytes | throw (IO.userError "invalid source text")
          let fingerprint := OriginalEvidence.fingerprint bytes
          require (dependencies.contains ⟨item.path,fingerprint,bytes.size⟩)
            s!"terminal comparison source has no matching saved fingerprint: {item.path}"
          images := images.insert item.path (fingerprint,(source.splitOn "\n").toArray)
        let some (fingerprint,lines) := images[item.path]? | throw (IO.userError "missing source file")
        require (item.last ≤ lines.size) "range outside the source"
        let expected := lines.extract (item.first-1) item.last
        let mut found := #[]
        for (id,view) in views do
          if view.size < expected.size then continue
          for i in [:view.size-expected.size+1] do
            if view[i]? == expected[0]? && view.extract i (i+expected.size) == expected then
              found := found.push id
              break
        rows := rows.push (Json.mkObj [("topic",toJson topic.topic),("name",toJson item.name),
          ("file",toJson item.path),("fingerprint",toJson fingerprint),
          ("terminalCommands",toJson (found.qsort (· < ·)))])
    IO.println (toJson rows).compress
    return
  if let ["export-transitions",trial,workspace,mode] := args then
    require (["reference","target"].contains mode) "invalid transition export mode"
    IO.println (← InvestigationTransitions.exportTrace (.mk trial) (.mk workspace) (mode == "reference")).compress
    return
  if let ["prefix-scores",installation,lease,reference,target] := args then
    IO.println (← InvestigationTransitions.score (.mk installation) (.mk lease) (.mk reference) (some (.mk target)) #[]).compress
    return
  if let "inquiry-scores" :: installation :: lease :: reference :: questions := args then
    require (!questions.isEmpty) "expected inquiry files"
    IO.println (← InvestigationTransitions.score (.mk installation) (.mk lease) (.mk reference) none (questions.toArray.map FilePath.mk)).compress
    return
  if let ["replay-transitions",reference,target,scores] := args then
    IO.println (← InvestigationTransitions.replay (.mk reference) (.mk target) (.mk scores)).compress
    return
  if let ["initial-transitions",trial,report,cell,trace,scores] := args then
    let root := FilePath.mk trial
    let snapshot ← DB.PageMap.pin (root / "work.egg")
    let audit ← jsonFile (.mk report)
    require (audit.getObjValD "head" == toJson snapshot.head) "foreign frozen requirements"
    let result ← jsonFile (FilePath.mk cell / "result.json")
    let sha ← IO.ofExcept (result.getObjValAs? String "sourceRoot")
    require (some sha == snapshot.head.root.map (·.checksum)) "foreign ordinary first hook"
    let n ← IO.ofExcept (result.getObjValAs? Nat "topic")
    let q ← IO.FS.readFile (root / "questions" / s!"{n}.txt")
    require (result.getObjValD "promptSha256" == toJson (Sha256.hex q.toUTF8)) "different inquiry"
    let some t := (← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")).find? (fun x => x.getObjValD "topic" == toJson n)
      | throw (IO.userError "missing topic")
    let frozen ← IO.ofExcept (t.getObjValAs? RequiredDelivery.Frozen "items")
    let (docs,reads) ← originalDocuments snapshot
    let binds ← (← IO.ofExcept (t.getObjValAs? (Array Json) "bindings")).mapM (fun b => IO.ofExcept (b.getObjValAs? Read "read"))
    let arms ← InvestigationTransitions.initial (.mk trace) (.mk scores) sha q docs (reads ++ binds) frozen
    require ((← DB.PageMap.pin (root / "work.egg")).head == snapshot.head) "changed publication"
    IO.println (Json.mkObj [("topic",toJson n),("root",toJson sha),("arms",arms),("ordinary",result)]).compress
    return
  if let "score-regions" :: trial :: workspace :: queryFiles := args then
    require (!queryFiles.isEmpty) "expected one or more inquiry files"
    let root := FilePath.mk trial
    let snapshot ← DB.PageMap.pin (root / "work.egg")
    let (docs,_) ← originalDocuments snapshot
    let scores ← WitnessedFileCover.scoreSource snapshot.head.identity docs (.mk workspace) (root / "prefix") (root / "region-encoder.lease")
      (← queryFiles.toArray.mapM (fun file => IO.FS.readFile (.mk file)))
    require ((← DB.PageMap.pin (root / "work.egg")).head == snapshot.head) "source changed during scoring"
    IO.println ((scores.setObjVal! "sourceRoot" (toJson (snapshot.head.root.map (·.checksum)))).compress)
    return
  if let ["scored-file-cover",trial,report,cell,workspace,scores] := args then
    return ← fileDeliveryTrace (.mk trial) (.mk report) (.mk cell) true (fileCover := some (.mk workspace))
      (sourceRanking := some (.mk scores))
  if let ["raw-fit",trial,report] := args then
    let root := FilePath.mk trial
    let snapshot ← DB.PageMap.pin (root / "work.egg")
    let audit ← jsonFile (.mk report)
    require (audit.getObjValD "head" == toJson snapshot.head) "foreign frozen source"
    let (docs,originalReads) ← originalDocuments snapshot
    let mut reads := originalReads
    let mut cohort := #[]
    for t in ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics") do
      cohort := cohort.push (← IO.ofExcept (t.getObjValAs? Nat "topic"),← IO.ofExcept (t.getObjValAs? RequiredDelivery.Frozen "items"))
      for b in ← IO.ofExcept (t.getObjValAs? (Array Json) "bindings") do
        reads := reads.push (← IO.ofExcept (b.getObjValAs? Read "read"))
    let byTopic ← cohort.mapM fun t => RawPacketFit.audit docs reads #[t]
    let joint ← RawPacketFit.audit docs reads cohort
    require ((← DB.PageMap.pin (root / "work.egg")).head == snapshot.head) "source changed during packing audit"
    IO.println (Json.mkObj [("sourceRoot",toJson (snapshot.head.root.map (·.checksum))),("byTopic",toJson byTopic),("joint",joint)]).compress
    return
  if let ["repeated-runs",trial,report,workspace] := args then
    let root := FilePath.mk trial
    let source ← DB.PageMap.pin (root / "work.egg")
    let audit ← jsonFile (.mk report)
    require (audit.getObjValD "head" == toJson source.head) "foreign frozen evidence"
    let some ready ← CanonicalSource.Cache.openShared? source | throw (IO.userError "unavailable source index")
    let (docs,reads) ← originalDocuments source
    let documents := Std.HashMap.ofList (docs.toList.map (fun doc => (doc.owner,doc)))
    let identities := Std.HashMap.ofList (docs.toList.filterMap fun d => d.source.map fun raw =>
      (d.owner,ObservationContext.originalSubject d.work raw))
    let mut topics := #[]
    for topic in ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics") do
      let n ← IO.ofExcept (topic.getObjValAs? Nat "topic")
      let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
      let result ← jsonFile (root / s!"probe-{n}.json")
      let digest ← IO.ofExcept (result.getObjValAs? String "runtimeSha256")
      let cell := root / digest / s!"probe-{n}-0"
      let mut captures := #[]
      for entry in ← (cell / "reader/receipts").readDir do
        if !(← (entry.path / "window-evidence.json").pathExists) then continue
        let published := (← jsonFile (entry.path / "published.json")).getObjValD "data"
        let raw ← IO.ofExcept (published.getObjValAs? String "output")
        let body ← IO.ofExcept ((← IO.ofExcept (Json.parse raw)).getObjValD "hookSpecificOutput" |>.getObjValAs? String "additionalContext")
        require (published.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) &&
          result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8)) "foreign published hook"
        let trace ← jsonFile (entry.path / "window-evidence.json")
        require (trace.getObjValD "receipt" == toJson entry.fileName &&
          result.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum)) &&
          result.getObjValD "topic" == toJson n) "unrelated window receipt"
        let data := trace.getObjValD "data"
        require (data.getObjValD "publications" == toJson #[source.head.root.map (·.checksum)]) "foreign window source"
        let slots ← IO.ofExcept (data.getObjValAs? (Array (String × Array Nat)) "renderer")
        let shown := presented body docs reads
        let observations ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
        let requiredReads ← observations.mapM fun o => IO.ofExcept (o.getObjValAs? Read "read")
        let delivered := shown.ranges ++ ((reads ++ requiredReads).filter (fun r => shown.coversBinding r.binding)).map (·.source)
        require (toJson (RequiredDelivery.assess frozen delivered) == result.getObjValD "coverage") "different original evidence in packet"
        captures := captures.push (← projectWindows slots documents identities, shown, delivered)
      let #[(ranges,shown,delivered)] := captures | throw (IO.userError "ambiguous window receipt")
      let bySubject := ranges.foldl (fun m r => m.insert r.subject ((m.getD r.subject #[]).push r))
        ({} : RepeatedSourceRuns.Windows)
      topics := topics.push (frozen,bySubject,shown,delivered)
    let data ← RepeatedSourceRuns.audit source.head.identity docs ready.registry (.mk workspace) topics
    require ((← DB.PageMap.pin (root / "work.egg")).head == source.head) "publication changed during audit"
    IO.println ((data.setObjVal! "sourceRoot" (toJson (source.head.root.map (·.checksum)))).compress)
    return
  if let ["consumer-result-reach",trial,report,cell] := args then
    return ← fileDeliveryTrace (.mk trial) (.mk report) (.mk cell) true (consumerResults := true)
  if let ["witnessed-file-cover",trial,report,cell,workspace] := args then
    return ← fileDeliveryTrace (.mk trial) (.mk report) (.mk cell) true (fileCover := some (.mk workspace))
  if let ["window-trace",trial,report,cell] := args then
    return ← fileDeliveryTrace (.mk trial) (.mk report) (.mk cell) true
  if let ["alignment-domain",trial,report,cell] := args then
    return ← fileDeliveryTrace (.mk trial) (.mk report) (.mk cell) false true
  if let ["edge-source",trial,report,cell,workspace] := args then
    return ← fileDeliveryTrace (.mk trial) (.mk report) (.mk cell) false false (some (.mk workspace))
  if let ["middle-reach",trial,report,cell,workspace] := args then
    return ← fileDeliveryTrace (.mk trial) (.mk report) (.mk cell) false false (some (.mk workspace)) true
  if let ["operation-reach",trial,report,cell] := args then
    return ← fileDeliveryTrace (.mk trial) (.mk report) (.mk cell) (operationChannel := some .operation)
  if let ["result-use-reach",trial,report,cell] := args then
    return ← fileDeliveryTrace (.mk trial) (.mk report) (.mk cell) (operationChannel := some .operationUse)
  if let ["packet-witness",trial,cellPath] := args then
    let cell := FilePath.mk cellPath
    let source ← DB.PageMap.pin (FilePath.mk trial / "work.egg")
    let result ← jsonFile (cell / "result.json")
    require (result.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum))) "foreign source"
    let body ← IO.FS.readFile (cell / "body.txt")
    require (result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8)) "altered body"
    let (docs,reads) ← originalDocuments source
    let measured ← IO.mkRef ({} : Presentation)
    let start ← IO.monoNanosNow
    recordPresentation measured body docs reads
    let stop ← IO.monoNanosNow
    let shown ← measured.get
    let signature := Json.mkObj [("ranges",toJson shown.ranges),("bindings",toJson shown.bindings),
      ("addressed",toJson shown.addressed),("uncertainOwners",toJson shown.uncertainOwners.toArray.qsortOrd),
      ("uncertainFiles",toJson ((shown.uncertain.toArray.map (fun f => (toJson f).compress)).qsortOrd))]
    IO.println (Json.mkObj [("bodySha256",result.getObjValD "bodySha256"),("topic",result.getObjValD "topic"),
      ("sourceRoot",result.getObjValD "sourceRoot"),("reads",toJson reads.size),("elapsedUs",toJson ((stop-start)/1000)),
      ("presentationSha256",toJson (Sha256.hex signature.compress.toUTF8))]).compress
    return
  if let ["file-delivery-trace",trial,report,cell] := args then
    return ← fileDeliveryTrace (.mk trial) (.mk report) (.mk cell)
  if let ["file-index-coverage",trial,report] := args then
    return ← fileIndexCoverage (.mk trial) (.mk report)
  if let ["interrupted-prefix",trial,workspace,references] := args then
    return ← interruptedPrefix (.mk trial) workspace references
  let inspectOnly := args.head? == some "inspect-seed" || args.head? == some "inspect-answer"
  let measured := args.head? == some "answer-publication" || args.head? == some "inspect-answer"
  let [trial,workspace,references,out] := (if inspectOnly || measured then args.drop 1 else args) |
    throw (IO.userError "llvm_seed_evidence [answer-publication|inspect-seed|inspect-answer] TRIAL LLVM REFERENCES NEW-REPORT")
  let root := FilePath.mk trial
  let run := root / (if measured then "answer" else "seed-run")
  require (!(← (FilePath.mk out).pathExists)) "result already exists"
  require ((← IO.getEnv "EGGSHELL_DATA_ROOT") == some (root / "private").toString) "wrong reader data root"
  let received ← jsonFile (run / "usage.json")
  let protocolPassed := received.getObjValD "protocolPassed" == toJson true
  require (protocolPassed || inspectOnly) "generation was not accepted"
  let exchange := run / "exchange.jsonl"
  let #[(thread,turn)] ← StudyAccounting.discover exchange | throw (IO.userError "expected exactly one generating turn")
  let terminal ← terminalOutputs exchange thread turn
  let snapshot ← DB.PageMap.pin (root / "work.egg")
  let question ← if measured then do
      let cell ← jsonFile (run / "cell.json")
      require (cell == (← jsonFile (root / "cell.json")) && cell.getObjValD "fresh" == toJson false)
        "measured publication requires the recorded memory arm"
      let topic ← IO.ofExcept (cell.getObjValAs? Nat "topic")
      require ([1,2,3].contains topic) "invalid measured topic"
      let input ← IO.FS.readFile (root / "questions" / s!"{topic}.txt")
      require (cell.getObjValD "promptSha256" == toJson (Sha256.hex input.toUTF8))
        "measured question differs from the captured input"
      let parent ← IO.ofExcept (cell.getObjValAs? DB.PageMap.Head "head")
      require (parent.revision < snapshot.head.revision && (← SourceDelta.read? snapshot parent).isSome)
        "measured publication does not extend its captured input"
      pure input
    else IO.FS.readFile (root / "questions/0.txt")
  let some journal ← Journal.open? snapshot | throw (IO.userError "missing native journal")
  let events ← Journal.turnEntries journal ⟨thread,turn⟩
  let origins ← Provenance.records snapshot
  let reader ← Persistence.Store.NodeReader.new snapshot
  let mut starts : Std.HashSet String := {}
  let mut finishes : Std.HashSet String := {}
  let mut nativeExact := 0
  let mut startedWorks : Std.HashMap String (String × Journal.Clock) := {}
  let mut observedWorks : Array (String × String × Journal.Clock) := #[]
  let mut terminalSuffixes := 0
  let mut excerpts : Array Json := #[]
  let mut emptyCommands := 0
  let mut originalExact := 0
  let mut answerEvents := 0
  let mut issues : Array String := #[]
  let modelAnswer ← IO.FS.readFile (run / "answer.txt")
  for event in events do
    match event.payload with
    | .start occurrence work .. =>
      if starts.contains occurrence.useId then issues := issues.push s!"duplicate start {occurrence.useId}"
      starts := starts.insert occurrence.useId
      startedWorks := startedWorks.insert occurrence.useId (work,event.clock)
    | .finish occurrence name input response _ =>
      let id := occurrence.useId
      if finishes.contains id then issues := issues.push s!"duplicate finish {id}"
      finishes := finishes.insert id
      let records := origins.filter (·.origin.occurrence == occurrence)
      if let #[record] := records then
        let doc ← Provenance.checkedDocument reader record.origin
        if doc.source == some response && doc.workText == some (name ++ "\n" ++ input) then
          originalExact := originalExact + 1
          if (terminal[id]?.map (·.succeeded)) == some true then
            observedWorks := observedWorks.push (id,name ++ "\n" ++ Plugin.canonicalJson input,event.clock)
        else issues := issues.push s!"stored Work or output differs for {id}"
      else issues := issues.push s!"expected one stored occurrence for {id}"
      if let some command := terminal[id]? then
        if let some stored := nativeOutput? response then
          match command.text with
          | some text =>
            if text == stored && (command.streamed.isEmpty || command.streamed == text) then
              nativeExact := nativeExact + 1
            else if !text.isEmpty && stored != text && stored.endsWith text && command.streamed == text then
              terminalSuffixes := terminalSuffixes + 1
            else if let some omitted := visibleExcerpt? text stored then
              if command.streamed.isEmpty || command.streamed == text then
                excerpts := excerpts.push (Json.mkObj [("useId",toJson id),
                  ("terminalSha256",toJson (Sha256.hex text.toUTF8)),
                  ("capturedSha256",toJson (Sha256.hex stored.toUTF8)),("omittedTerminalBytes",toJson omitted)])
              else issues := issues.push s!"stream disagrees with completed output for {id}"
            else issues := issues.push s!"terminal transcript disagrees with captured output for {id}"
          | none =>
            if stored.isEmpty && command.succeeded && command.streamed.isEmpty then emptyCommands := emptyCommands + 1
            else issues := issues.push s!"terminal transcript cannot establish empty output for {id}"
        else issues := issues.push s!"terminal output unavailable or differs for {id}"
    | .answer _ q a .. =>
      if q == Sha256.hex question.toUTF8 && a == modelAnswer then answerEvents := answerEvents + 1
  for (id,_) in terminal do
    unless starts.contains id && finishes.contains id do issues := issues.push s!"missing journal entry for {id}"
  for (id,work,_) in observedWorks do
    unless (startedWorks[id]?.map Prod.fst) == some work do issues := issues.push s!"invocation changed for {id}"
  let openStarts := (starts.toArray.filter (!finishes.contains ·)).qsortOrd
  for id in finishes do
    unless starts.contains id do issues := issues.push s!"finish without a start {id}"
  let (documents,reads) ← originalDocuments snapshot
  let savedAnswer := documents.any (fun doc => doc.source == some modelAnswer && doc.workText == some question)
  let availability ← freeze snapshot documents reads workspace references
  require ((← DB.PageMap.pin (root / "work.egg")).head == snapshot.head) "source changed during audit"
  let finishedVerified := (measured || !terminal.isEmpty) && originalExact == finishes.size &&
    nativeExact + terminalSuffixes + emptyCommands + excerpts.size == terminal.size &&
    answerEvents == 1 && savedAnswer && issues.isEmpty
  let terminalOriginalsVerified := finishedVerified && terminal.size == finishes.size
  let contentVerified := finishedVerified && openStarts.isEmpty
  for id in openStarts do issues := issues.push s!"unclosed tool {id}"
  let accepted := contentVerified && protocolPassed
  let openHostEvents ← (← hostEventsForOpenStarts exchange thread turn openStarts).mapM fun row => do
    let id ← IO.ofExcept (row.getObjValAs? String "useId")
    let some (work,clock) := startedWorks[id]? | throw (IO.userError "unknown open work")
    let matching := observedWorks.filter (fun (_,other,time) => work == other && clock.domain == time.domain)
    let related := matching.map fun (other,_,time) => Json.mkObj [("useId",toJson other),
      ("order",toJson (match compare time.nanos clock.nanos with
        | .lt => "before" | .gt => "after" | .eq => "simultaneous"))]
    return (row.setObjVal! "workSha256" (toJson (Sha256.hex work.toUTF8))).setObjVal! "sameWorkFinished" (toJson related)
  let report := Json.mkObj [("thread",toJson thread),("turn",toJson turn),("head",toJson snapshot.head),
    ("openToolStarts",toJson openHostEvents),
    ("terminalOriginalsVerified",toJson terminalOriginalsVerified),
    ("contentVerified",toJson contentVerified),("acquisitionProtocolPassed",toJson protocolPassed),
    ("terminalCommands",toJson terminal.size),("terminalOutputsExact",toJson nativeExact),("starts",toJson starts.size),
    ("terminalStreamedSuffixes",toJson terminalSuffixes),("terminalNullWithEmptyCapture",toJson emptyCommands),
    ("terminalVisibleExcerpts",toJson excerpts),
    ("finishes",toJson finishes.size),("storedWorkAndOutputExact",toJson originalExact),("answerEvents",toJson answerEvents),
    ("originalAnswerAndPromptExact",toJson savedAnswer),("issues",toJson issues),("accepted",toJson accepted),
    ("topics",toJson availability),("referencesSha256",toJson (Sha256.hex (← IO.FS.readBinFile (.mk references))))]
  IO.FS.writeFile (.mk out) report.compress
  unless inspectOnly do
    require accepted "source integrity audit failed; inspect the result before using this seed"

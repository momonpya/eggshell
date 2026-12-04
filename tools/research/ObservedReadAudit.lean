import tools.research.OriginalEvidence
import tools.research.StudyAccounting
import tools.research.ObservedSelectionScores
import Eggshell.ObservedFileRuns

namespace Eggshell.Research.ObservedReadAudit
open Lean System Synapses Synapses.Extraction
open Synapses.CanonicalSource (Key)

private def require (condition : Bool) (failure : String) : IO Unit := do
  unless condition do throw (IO.userError failure)

/-- A displayed coordinate is only a hint. It will be joined to the exact
line in the immutable file before scoring presence or delivery. -/
private def coordinate (text : String) : Option (Option String × Nat × String) := do
  guard (!outputElision text)
  if let some (number,code) := numbered text then return (none,number,code)
  match text.splitOn ":" with
  | number :: code@(_ :: _) =>
    if let some n := number.toNat? then return (none,n,":".intercalate code)
    if let next :: code@(_ :: _) := code then
      if let some n := next.toNat? then
        if safeRelative number then return (some number,n,":".intercalate code)
  | _ => pure ()
  let number :: code@(_ :: _) := text.splitOn "-" | none
  return (none,← number.toNat?, "-".intercalate code)

#guard coordinate "dir/a.c:23:\tstd::string x" == some (some "dir/a.c",23,"\tstd::string x")
#guard coordinate "23-  x--; // context: foo" == some (none,23,"  x--; // context: foo")
#guard (coordinate "23:head…3 tokens truncated…tail").isNone

private def json (file : FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile file))

private structure Command where
  output : String
  paths : Array String

private structure Answer where
  body : String
  final : String
  scope : StudyAccounting.Scope
  commands : Array Command
  usageUpdates : Nat

private def auditAnswer (source : DB.PageMap.Snapshot) (dir : FilePath) (cutoff : Option Nat) : IO Answer := do
  let cell ← json (dir / "cell.json")
  let receipt ← json (dir / "usage.json")
  let scope ← IO.ofExcept (receipt.getObjValAs? StudyAccounting.Scope "scope")
  let exchange := dir / "exchange.jsonl"
  let state ← StudyAccounting.replay scope exchange
  let body ← IO.FS.readFile (dir / "packet-0.txt")
  let digest := Sha256.hex body.toUTF8
  let #[packet] := state.packets.filter (·.event == "userPromptSubmit") |
    throw (IO.userError "expected exactly one actual answering packet")
  require (cell.getObjValD "head" == toJson source.head && cell.getObjValD "bodySha256" == toJson digest &&
    digest == scope.expectedBodySha256 && digest == packet.sha256 && state.terminal == some "completed" &&
    state.lastUsage.any (fun count => toJson count.counters == receipt.getObjValD "total"))
    "answer is not bound to the frozen DB, initial packet and terminal usage"
  let some final := state.answer | throw (IO.userError "missing final answer")
  require (receipt.getObjValD "answerSha256" == toJson (Sha256.hex final.toUTF8)) "final answer differs"
  let some after := cutoff | return ⟨body,final,scope,#[],state.usageEvents⟩
  require (after ≤ state.usageEvents) "usage cutoff exceeds the recorded updates"
  let stream ← IO.FS.Handle.mk exchange .read
  let mut updates := 0
  let mut commands := #[]
  repeat
    let line ← stream.getLine
    if line.isEmpty then break
    let record ← IO.ofExcept (Json.parse line)
    let message := record.getObjValD "message"
    let params := message.getObjValD "params"
    if record.getObjValD "direction" != toJson "server" ||
      params.getObjValD "threadId" != toJson scope.threadId ||
      params.getObjValD "turnId" != toJson scope.turnId then continue
    let event := message.getObjValD "method"
    if event == toJson "thread/tokenUsage/updated" then updates := updates+1
    if event != toJson "item/completed" || updates < after then continue
    let item := params.getObjValD "item"
    if item.getObjValD "type" != toJson "commandExecution" then continue
    let output ← IO.ofExcept (item.getObjValAs? (Option String) "aggregatedOutput")
    let actions ← IO.ofExcept (item.getObjValAs? (Array Json) "commandActions")
    let paths := actions.filterMap fun a => (a.getObjValAs? String "path").toOption
    commands := commands.push ⟨output.getD "",paths⟩
  require (state.usageEvents == updates) "usage update count changed"
  return ⟨body,final,scope,commands,updates⟩

private structure Selection where
  offered : Array Range
  checkedSynaptic : Array Range
  summary : Json
  reservation : Json
  scoredFit : Json

private def selection (source : DB.PageMap.Snapshot) (receiptRoot : FilePath)
    (session turn body : String) : IO Selection := do
  let mut receipts := #[]
  for entry in ← receiptRoot.readDir do
    let path := entry.path / "request.json"
    if !(← path.pathExists) then continue
    let raw ← json path
    let req := raw.getObjValD "data"
    if req.getObjValD "event" == toJson "UserPromptSubmit" &&
        req.getObjValD "session" == toJson session && req.getObjValD "turn" == toJson turn then
      receipts := receipts.push (entry.fileName,entry.path)
  let #[(receipt,directory)] := receipts | throw (IO.userError "expected one native first-hook receipt")
  let load := fun name => do
    let raw ← json (directory / (name ++ ".json"))
    require (raw.getObjValD "receipt" == toJson receipt) "foreign first-hook trace"
    return raw.getObjValD "data"
  let pub ← load "published"
  let output ← IO.ofExcept (pub.getObjValAs? String "output")
  let reply ← IO.ofExcept (Json.parse output)
  let windows ← load "window-evidence"
  require (pub.getObjValD "replyComplete" == toJson true &&
    pub.getObjValD "sha256" == toJson (Sha256.hex output.toUTF8) &&
    (reply.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body &&
    windows.getObjValD "publications" == toJson #[source.head.root.map (·.checksum)])
    "native receipt belongs to another publication or packet"
  let selector ← load "source-selection"
  let offered ← IO.ofExcept (selector.getObjValAs? (Array Range) "offeredRanges")
  let checked ← load "synaptic-checked-prefix"
  let inputs ← IO.ofExcept (checked.getObjValAs? (Array Json) "inputs")
  let offers := inputs.flatMap (fun input =>
    (input.getObjValAs? (Array Json) "checkedOffers").toOption.getD #[])
  let checkedSynaptic := offers.filterMap fun offer =>
    (((offer.getObjValD "target").getObjValD "range").getObjValAs? Range "source").toOption
  let admitted ← load "synaptic-delivery"
  let finalOffers ← IO.ofExcept (admitted.getObjValAs? (Array Json) "offers")
  require (offered.all Range.valid && checkedSynaptic.all Range.valid) "invalid source footprint"
  let direct ← if ← (directory / "direct-work-evidence.json").pathExists then load "direct-work-evidence"
    else pure Json.null
  return ⟨offered,checkedSynaptic,Json.mkObj [
    ("complete",admitted.getObjValD "complete"),("checkedOffers",toJson offers.size),
    ("checkedRangeOffers",toJson checkedSynaptic.size),("admittedOffers",toJson finalOffers.size)],
    Json.mkObj [("reservedChars",direct.getObjValD "reservedChars"),("directRows",direct.getObjValD "directRows"),
      ("includedRows",direct.getObjValD "rows"),("included",direct.getObjValD "included")],
    selector.getObjValD "scoredFit"⟩

private def originalReceipt (source : DB.PageMap.Snapshot) (dir : FilePath) (answer : Answer) : IO Selection := do
  let some trial := dir.parent | throw (IO.userError "expected answer trial directory")
  selection source (trial / "private/receipts") answer.scope.threadId answer.scope.turnId answer.body

private def relative (workspace raw : String) : Option String := do
  let path := ((raw.dropPrefix? (workspace ++ "/")).map (·.toString)).getD raw
  guard (safeRelative path)
  return path

private def lines (workspace : FilePath) (path : String) : IO (File × ObservedFileRuns.Lines) := do
  require (safeRelative path) "invalid output path"
  let resolved ← IO.FS.realPath (workspace / path)
  require (resolved.toString.startsWith (workspace.toString ++ "/")) "output path left the frozen source workspace"
  let bytes ← FileSystem.boundedBytes resolved (16*1024*1024)
  let file : File := ⟨path,ObservedSourceImage.fingerprint bytes,bytes.size⟩
  let some image := ObservedSourceImage.image? file bytes | throw (IO.userError "not UTF-8 source")
  return (file,.ofImage image)

private def distinct [BEq α] [Hashable α] (values : Array α) : Array α :=
  (Std.HashSet.ofArray values).toArray

private def outputRows (workspace : FilePath) (commands : Array Command) :
    IO (Array (Array Key × Nat) × Std.HashMap File ObservedFileRuns.Lines) := do
  let known := distinct (commands.flatMap (·.paths) |>.filterMap (relative workspace.toString))
  let mut images : Std.HashMap String (File × ObservedFileRuns.Lines) := {}
  let mut results := #[]
  for command in commands do
    let defaults := distinct (command.paths.filterMap fun raw => do
      let path ← relative workspace.toString raw
      if path.contains '/' then return path
      let #[full] := known.filter (·.endsWith ("/" ++ path)) | none
      return full)
    let mut rows := #[]
    let mut unmatched := 0
    for line in (command.output.splitOn "\n") do
      if line.isEmpty || line == "--" then continue
      let some (path,number,code) := coordinate line | unmatched := unmatched+1; continue
      let mut matchingFiles := #[]
      for candidate in (path.map (#[·])).getD defaults do
        let image ← match images[candidate]? with
          | some image => pure image
          | none => do
            let image ← lines workspace candidate
            images := images.insert candidate image
            pure image
        if 0 < number && image.2.text[number-1]? == some code then matchingFiles := matchingFiles.push image.1
      if let #[file] := matchingFiles then
        if !code.trimAscii.isEmpty then rows := rows.push (⟨file,number⟩ : Key)
      else unmatched := unmatched+1
    results := results.push (rows,unmatched)
  return (results,images.fold (fun result _ (file,code) => result.insert file code) {})

/-- In addition to anchored file runs, check saved path/line output directly
against a dependency with the same content fingerprint. An echoed path or
line number alone cannot create a witness. -/
private def positioned (doc : Document) (images : Std.HashMap File ObservedFileRuns.Lines) :
    Array ObservedFileRuns.Row := Id.run do
  if !doc.native then return #[]
  let some original := ObservationContext.prepare? doc | return #[]
  let mut found := #[]
  for line in original.lines do
    let some (path,n,code) := coordinate line.text | continue
    if n == 0 || code.trimAscii.isEmpty then continue
    let #[file] := doc.files.filter (fun f => path.all (· == f.relative) &&
      (images[f]?.bind (fun image => image.text[n-1]?)) == some code) | continue
    if path.isNone && doc.files.size != 1 then continue
    let some a := original.view.offsets[line.first]? | continue
    let some b := original.view.offsets[line.limit]? | continue
    if a < b && b ≤ original.identity.chars then
      found := found.push ⟨⟨file,n⟩,doc.owner,#[Range.original original.identity a b],code⟩
  return found

private def delivery (database : String) (documents : Array Document) (rows : Array ObservedFileRuns.Row)
    (body : String) : Std.HashSet Key := Id.run do
  let shown := presented body documents #[]
  let mut shared : Std.HashMap (File × Nat × String) (Std.HashSet (String × String × String × Occurrence)) := {}
  for s in sharedSpellings body do
    let key := (s.file,s.number,s.code)
    shared := shared.insert key (s.origins.foldl Std.HashSet.insert (shared.getD key {}))
  let docs := Std.HashMap.ofList (documents.toList.map (fun d => (d.owner,d)))
  let mut seen : Std.HashSet Key := {}
  for row in rows do
    let some doc := docs[row.owner]? | continue
    let original := row.sources.any (fun r =>
      shown.coversBinding ⟨database,doc.owner,doc.work,r.first-1,r.last⟩)
    let origins := shared.getD (row.key.file,row.key.line,row.code) {}
    if original || doc.occurrences.any (fun occurrence =>
        origins.contains (database,doc.owner,doc.work,occurrence)) then
      seen := seen.insert row.key
  return seen

private def originalRows (source : DB.PageMap.Snapshot) (workspace : FilePath)
    (images : Std.HashMap File ObservedFileRuns.Lines) (wanted : Std.HashSet Key) :
    IO (Array Document × Array ObservedFileRuns.Row) := do
  let (docs,_) ← OriginalEvidence.loadEvidence source
  let targeted := docs.filter (fun d =>
    d.native && d.occurrences.any Occurrence.valid && d.files.any images.contains)
  let (runs,_) ← ObservedFileRuns.collect source.head.identity targeted none workspace
  let stored := (runs.flatten ++ targeted.flatMap (positioned · images)).filter fun row =>
    wanted.contains row.key &&
      (images[row.key.file]?.bind (fun image => image.text[row.key.line-1]?)) == some row.code
  return (docs,stored)

private def offeredRows (stored : Array ObservedFileRuns.Row) (sources : Array Range) : Std.HashSet Key :=
  let covered := compactRanges sources
  Std.HashSet.ofArray (stored.filterMap fun row =>
    if covered.any (fun range => range.contains ⟨.file row.key.file,row.key.line,row.key.line⟩ ||
        row.sources.any range.contains) then some row.key else none)

private def probeDelivery (source : DB.PageMap.Snapshot) (cell : FilePath)
    (docs : Array Document) (stored : Array ObservedFileRuns.Row)
    (expectedPrompt : String) (common : Std.HashSet Key) (cited : Array Key) : IO Json := do
  let hook ← json (cell / "UserPromptSubmit.json")
  let input ← json (cell / "UserPromptSubmit.input.json")
  let body ← IO.FS.readFile (cell / "body.txt")
  let result ← json (cell / "result.json")
  let session ← IO.ofExcept (input.getObjValAs? String "session_id")
  let turn ← IO.ofExcept (input.getObjValAs? String "turn_id")
  let prompt ← IO.ofExcept (input.getObjValAs? String "prompt")
  let sha := Sha256.hex body.toUTF8
  require (result.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum)) &&
    result.getObjValD "bodySha256" == toJson sha &&
    result.getObjValD "promptSha256" == toJson expectedPrompt &&
    Sha256.hex prompt.toUTF8 == expectedPrompt &&
    (hook.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body &&
    result.getObjValD "topic" == toJson (3 : Nat))
    "probe is not bound to the input snapshot, topic and actual stdout"
  let trace ← selection source (cell / "reader/receipts") session turn body
  let found := delivery source.head.identity docs stored body
  let offered := offeredRows stored trace.offered
  let archived := Std.HashSet.ofArray (stored.map (·.key))
  let cited := cited.filter archived.contains
  let commonCited := cited.filter common.contains
  let paths := (distinct (common.toArray.map (fun key => key.file.relative))).qsort (· < ·)
  let byFile := paths.map fun path =>
    let rows := common.toArray.filter (·.file.relative == path)
    Json.mkObj [("path",toJson path),("archivedInBoth",toJson rows.size),
      ("offered",toJson (rows.filter offered.contains).size),
      ("delivered",toJson (rows.filter found.contains).size)]
  let scored ← if trace.scoredFit == Json.null then pure Json.null else
    IO.ofExcept (ObservedSelectionScores.run trace.scoredFit stored cited)
  return Json.mkObj [("result",result),("revision",toJson source.head.revision),
    ("synapticTraversal",trace.summary),("directEvidence",trace.reservation),("archivedLateRows",toJson archived.size),
    ("deliveredLateRows",toJson found.size),("archivedAcrossAllProbes",toJson common.size),
    ("offeredFromCommonRows",toJson (common.toArray.filter offered.contains).size),
    ("deliveredFromCommonRows",toJson (common.toArray.filter found.contains).size),
    ("commonRowsByFile",toJson byFile),("citedArchivedRows",toJson cited.size),
    ("citedDeliveredRows",toJson (cited.filter found.contains).size),
    ("citedCommonRows",toJson commonCited.size),("citedCommonDeliveredRows",toJson (commonCited.filter found.contains).size),
    ("scoredFit",scored)]

def run (database workspace candidateDir referenceDir : FilePath) (after : Nat)
    (probes : Array (FilePath × FilePath) := #[]) : IO Json := do
  let source ← DB.PageMap.pin database
  let candidate ← auditAnswer source candidateDir (some after)
  let reference ← auditAnswer source referenceDir none
  let selection ← originalReceipt source candidateDir candidate
  let workspace ← IO.FS.realPath workspace
  let (commands,images) ← outputRows workspace candidate.commands
  let wanted := Std.HashSet.ofArray (commands.flatMap (·.1))
  let (docs,stored) ← originalRows source workspace images wanted
  let archived := Std.HashSet.ofArray (stored.map (·.key))
  let offered := offeredRows stored selection.offered
  let checkedSynaptic := offeredRows stored selection.checkedSynaptic
  let candidateShown := delivery source.head.identity docs stored candidate.body
  let referenceShown := delivery source.head.identity docs stored reference.body
  let cited := paragraphCitations candidate.final (images.toArray.map (·.1))
  let inFinalCitations := fun (key : Key) => cited.any (·.contains ⟨.file key.file,key.line,key.line⟩)
  let citedRows := (wanted.toArray.filter inFinalCitations).qsort fun a b =>
    a.file.relative < b.file.relative || (a.file.relative == b.file.relative && a.line < b.line)
  let counts := fun (keys : Array Key) => Json.mkObj [
    ("distinctSourceRows",toJson keys.size),
    ("archived",toJson (keys.filter archived.contains).size),
    ("candidateSourceSelectionOffered",toJson (keys.filter offered.contains).size),
    ("candidateCheckedSynapticPrefix",toJson (keys.filter checkedSynaptic.contains).size),
    ("candidateDelivered",toJson (keys.filter candidateShown.contains).size),
    ("referenceDelivered",toJson (keys.filter referenceShown.contains).size)]
  let report := commands.map fun (keys,unmatched) => Json.mkObj [
    ("coverage",counts (distinct keys)),("unresolvedOutputRows",toJson unmatched),
    ("paths",toJson ((distinct (keys.map (fun key : Key => key.file.relative))).qsort (· < ·)))]
  let files : Array String := (distinct (wanted.toArray.map (fun key => key.file.relative))).qsort (· < ·)
  let report := Json.mkObj [("sourceRevision",toJson source.head.revision),
    ("sourceRoot",toJson (source.head.root.map (·.checksum))),("afterUsageUpdates",toJson after),
    ("candidateUsageUpdates",toJson candidate.usageUpdates),("referenceUsageUpdates",toJson reference.usageUpdates),
    ("candidateBodySha256",toJson (Sha256.hex candidate.body.toUTF8)),
    ("referenceBodySha256",toJson (Sha256.hex reference.body.toUTF8)),("total",counts wanted.toArray),
    ("candidateSynapticTraversal",selection.summary),
    ("candidateFinalCitedLateRows",counts citedRows),
    ("citedRows",toJson (citedRows.map fun key => Json.mkObj [
      ("path",toJson key.file.relative),("line",toJson key.line),("archived",toJson (archived.contains key)),
      ("offered",toJson (offered.contains key)),("delivered",toJson (candidateShown.contains key))])),
    ("files",toJson (files.map (fun file => Json.mkObj [("path",toJson file),
      ("coverage",counts (wanted.toArray.filter (·.file.relative == file)))]))),
    ("commands",toJson report),("answerModelCalls",toJson (0 : Nat))]
  if probes.isEmpty then return report
  let expectedPrompt ← IO.ofExcept ((← json (candidateDir / "cell.json")).getObjValAs? String "promptSha256")
  let pinned ← probes.mapM fun (db,cell) => do
    let observed ← DB.PageMap.pin db
    require (source.head.identity == observed.head.identity) "probe belongs to another project"
    if source.head != observed.head then
      require ((← SourceDelta.read? source observed.head).isSome) "probe predates a different publication history"
    let (docs,rows) ← if observed.head == source.head then pure (docs,stored) else
      originalRows observed workspace images wanted
    return (observed,cell,docs,rows)
  let common := pinned.foldl (fun common (_,_,_,rows) =>
    let keys := Std.HashSet.ofArray (rows.map (·.key))
    Std.HashSet.ofArray (common.toArray.filter keys.contains)) archived
  let measurements ← pinned.mapM fun (observed,cell,docs,rows) =>
    probeDelivery observed cell docs rows expectedPrompt common citedRows
  return report.setObjVal! "probes" (toJson measurements)

end Eggshell.Research.ObservedReadAudit

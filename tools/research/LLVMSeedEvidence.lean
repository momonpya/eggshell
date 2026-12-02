import Eggshell.SynapseLive
import Eggshell.SourceDelta
import Eggshell.PluginModel
import tools.research.OriginalEvidence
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
  action : Option String

/-- A completed command may have no body in the App Server transcript. The
immutable PostToolUse receipt is a separate witness for the bytes supplied to
Eggshell. Require an unambiguous native command and matching captured arguments. -/
private def sameNativeAction (action : Option String) (tool : Plugin.ToolEvent) : Bool :=
  match action, Json.parse tool.input with
  | some command, .ok args => tool.name == "Bash" && !command.isEmpty &&
      args == Json.mkObj [("command", toJson command)]
  | _, _ => false

private structure VisibleExcerpt where
  lines : Nat
  leading : String
  trailing : String

private def outputLines (output : String) : Nat :=
  (output.splitOn "\n").length - (if output.endsWith "\n" then 1 else 0)

private def excerpt? (captured : String) : Option VisibleExcerpt := do
  let heading :: lineHeader :: "" :: lines := captured.splitOn "\n" | none
  let count ← heading.dropPrefix? "Warning: truncated output (original token count: "
  let total ← (← count.toString.dropSuffix? ")").toString.toNat?
  let lineCount ← (← lineHeader.dropPrefix? "Total output lines: ").toString.toNat?
  guard (lineHeader == "Total output lines: " ++ toString lineCount)
  let [left,right] := (String.intercalate "\n" lines).splitOn " tokens truncated…" | none
  let amount :: parts := (left.splitOn "…").reverse | none
  let omittedTokens ← amount.toNat?
  let prefixText := String.intercalate "…" parts.reverse
  guard (0 < omittedTokens && omittedTokens < total && !prefixText.isEmpty && !right.isEmpty)
  return ⟨lineCount,prefixText,right⟩

/-- Both visible slices must match exactly and the omitted middle must exist. -/
private def VisibleExcerpt.missingBytes? (excerpt : VisibleExcerpt) (terminal : String) : Option Nat := do
  guard (outputLines terminal == excerpt.lines &&
    terminal.startsWith excerpt.leading && terminal.endsWith excerpt.trailing)
  let visibleBytes := excerpt.leading.utf8ByteSize + excerpt.trailing.utf8ByteSize
  guard (visibleBytes < terminal.utf8ByteSize)
  return terminal.utf8ByteSize - visibleBytes

private def visibleExcerpt? (terminal captured : String) : Option Nat := do
  (← excerpt? captured).missingBytes? terminal

/-- The host can retain only a terminal suffix while PostToolUse retains a
head and tail. Join them only at a unique overlap that corroborates a
complete line as well as the declared line count and both visible slices. -/
private def overlappingTerminal? (terminal captured : String) : Option (String × Nat × Nat) := do
  let excerpt ← excerpt? captured
  let firstPart :: whole :: _ :: _ := terminal.splitOn "\n" | none
  let anchor := firstPart ++ "\n" ++ whole ++ "\n"
  let terminalLines := outputLines terminal
  guard (terminalLines ≤ excerpt.lines && terminal.endsWith excerpt.trailing &&
    excerpt.trailing.utf8ByteSize < terminal.utf8ByteSize)
  let missingLines := excerpt.lines - terminalLines
  let mut previousLines := 0
  let mut resolved := none
  for (char, index) in excerpt.leading.toList.zipIdx do
    if index > 0 && previousLines == missingLines then
      let overlap := (excerpt.leading.drop index).toString
      if overlap.startsWith anchor && terminal.startsWith overlap then
        let joined := (excerpt.leading.take index).toString ++ terminal
        if let some omitted := excerpt.missingBytes? joined then
          guard resolved.isNone
          resolved := some (joined,overlap.utf8ByteSize,omitted)
    if char == '\n' then previousLines := previousLines + 1
  resolved

private def sampleExcerpt := "Warning: truncated output (original token count: 9)\nTotal output lines: 2\n\n前…2 tokens truncated…後\n"
#guard visibleExcerpt? "前中\n段後\n" sampleExcerpt == some 7
#guard (visibleExcerpt? "別中\n段後\n" sampleExcerpt).isNone
#guard (visibleExcerpt? "前中\n段外\n" sampleExcerpt).isNone
#guard (visibleExcerpt? "前中段後\n" sampleExcerpt).isNone

private def sampleOverlap :=
  "Warning: truncated output (original token count: 9)\nTotal output lines: 5\n\nfirst\npartial\nshared\n…2 tokens truncated…tail\n"
#guard overlappingTerminal? "partial\nshared\nmissing\ntail\n" sampleOverlap ==
  some ("first\npartial\nshared\nmissing\ntail\n",15,8)
#guard (overlappingTerminal? "partial\nwrong\nmissing\ntail\n" sampleOverlap).isNone
#guard (overlappingTerminal? "partial\nshared\nextra\nmissing\ntail\n" sampleOverlap).isNone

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
    let action := match item.getObjValAs? (Array Json) "commandActions" with
      | .ok #[a] => (a.getObjValAs? String "command").toOption
      | _ => none
    result := result.insert id ⟨output, deltas.getD id "", succeeded, action⟩
    deltas := deltas.erase id
  require deltas.isEmpty "command output without completion"
  return result

def main (args : List String) : IO Unit := do
  let (trial,workspace,references,out,stage) ← match args with
    | [trial,workspace,references,out] => pure (trial,workspace,references,out,none)
    | ["stage",trial,workspace,references,seed,cell,out] => pure (trial,workspace,references,out,some (seed,cell))
    | _ => throw (IO.userError "llvm_seed_evidence [stage] TRIAL LLVM REFERENCES [SEED-MANIFEST COMPLETED-CELL] NEW-REPORT")
  let root := FilePath.mk trial
  let run := root / (stage.map (·.2) |>.getD "seed-run")
  require (!(← (FilePath.mk out).pathExists)) "result already exists"
  require ((← IO.getEnv "EGGSHELL_DATA_ROOT") == some (root / "private").toString) "wrong reader data root"
  let received ← jsonFile (run / "usage.json")
  require (received.getObjValD "protocolPassed" == toJson true) "seed generation was not accepted"
  let exchange := run / "exchange.jsonl"
  let #[(thread,turn)] ← StudyAccounting.discover exchange | throw (IO.userError "expected exactly one generating turn")
  let terminal ← terminalOutputs exchange thread turn
  let snapshot ← DB.PageMap.pin (root / "work.egg")
  let (seed,topic) ← match stage with
    | none => pure (Json.null,0)
    | some (manifest,cell) => do
      require (SourceEvidence.safeRelative cell && !cell.contains '/') "invalid stage output"
      let seed ← jsonFile (.mk manifest)
      let frozen := seed.getObjValD "audit"
      let expected ← IO.ofExcept (frozen.getObjValAs? DB.PageMap.Head "head")
      require (frozen.getObjValD "accepted" == toJson true &&
        frozen.getObjValD "referencesSha256" == toJson (Sha256.hex (← IO.FS.readBinFile (.mk references))) &&
        (← SourceDelta.read? snapshot expected).isSome) "stage does not extend the frozen LLVM seed"
      let plan ← jsonFile (run / "cell.json")
      let previous ← IO.ofExcept (plan.getObjValAs? DB.PageMap.Head "head")
      let topic ← IO.ofExcept (plan.getObjValAs? Nat "topic")
      require (plan.getObjValD "output" == toJson cell && plan.getObjValD "fresh" == toJson false &&
        [1,2,3].contains topic && previous.revision < snapshot.head.revision &&
        (← SourceDelta.read? snapshot previous).isSome) "missing stage publication or different input"
      pure (seed,topic)
  let some journal ← Journal.open? snapshot | throw (IO.userError "missing native journal")
  let events ← Journal.turnEntries journal ⟨thread,turn⟩
  let origins ← Provenance.records snapshot
  let reader ← Persistence.Store.NodeReader.new snapshot
  let mut starts : Std.HashSet String := {}
  let mut finishes : Std.HashSet String := {}
  let mut nativeExact := 0
  let mut terminalSuffixes := 0
  let mut excerpts := #[]
  let mut overlappingViews := #[]
  let mut emptyCommands := 0
  let mut hookOnly : Array Json := #[]
  let mut hookOnlyOwners : Std.HashSet String := {}
  let mut originalExact := 0
  let mut answerEvents := 0
  let mut issues : Array String := #[]
  let modelAnswer ← IO.FS.readFile (run / "answer.txt")
  let question ← IO.FS.readFile (root / "questions" / s!"{topic}.txt")
  for event in events do
    match event.payload with
    | .start occurrence .. =>
      if starts.contains occurrence.useId then issues := issues.push s!"duplicate start {occurrence.useId}"
      starts := starts.insert occurrence.useId
    | .finish occurrence name input response _ =>
      let id := occurrence.useId
      if finishes.contains id then issues := issues.push s!"duplicate finish {id}"
      finishes := finishes.insert id
      let records := origins.filter (·.origin.occurrence == occurrence)
      if let #[record] := records then
        let doc ← Provenance.checkedDocument reader record.origin
        if doc.source == some response && doc.workText == some (name ++ "\n" ++ input) then
          originalExact := originalExact + 1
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
                excerpts := excerpts.push (Json.mkObj [("useId",toJson id),("terminalSha256",toJson (Sha256.hex text.toUTF8)),
                  ("capturedSha256",toJson (Sha256.hex stored.toUTF8)),("omittedTerminalBytes",toJson omitted)])
              else issues := issues.push s!"stream disagrees with completed output for {id}"
            else if let some (joined, overlap, omitted) := overlappingTerminal? text stored then
              let tool : Plugin.ToolEvent := {name, useId := id, input, response}
              let files ← Plugin.sessionFiles thread
              let retained ← Plugin.recordedTool? files turn tool
              if command.succeeded && command.streamed == text && retained.isSome then
                overlappingViews := overlappingViews.push (Json.mkObj [
                  ("useId", toJson id), ("streamedSuffixBytes", toJson text.utf8ByteSize),
                  ("streamedSha256", toJson (Sha256.hex text.toUTF8)),
                  ("capturedSha256", toJson (Sha256.hex stored.toUTF8)),
                  ("reconstructedSha256", toJson (Sha256.hex joined.toUTF8)),
                  ("reconstructedBytes", toJson joined.utf8ByteSize),
                  ("overlapBytes", toJson overlap), ("omittedCaptureBytes", toJson omitted)])
              else issues := issues.push s!"overlapping output lacks an exact capture and stream for {id}"
            else issues := issues.push s!"terminal transcript disagrees with captured output for {id}"
          | none =>
            if stored.isEmpty && command.succeeded && command.streamed.isEmpty then emptyCommands := emptyCommands + 1
            else if stage.isSome && command.succeeded && command.streamed.isEmpty && !stored.isEmpty then
              let tool : Plugin.ToolEvent := {name, useId := id, input, response}
              let files ← Plugin.sessionFiles thread
              let retained ← Plugin.recordedTool? files turn tool
              if sameNativeAction command.action tool && retained.isSome then
                let #[record] := records | throw (IO.userError "missing original Work for retained hook")
                let doc ← Provenance.checkedDocument reader record.origin
                hookOnlyOwners := hookOnlyOwners.insert doc.owner
                hookOnly := hookOnly.push (Json.mkObj [("useId",toJson id),("owner",toJson doc.owner),
                  ("capturedBytes",toJson stored.utf8ByteSize),("capturedSha256",toJson (Sha256.hex stored.toUTF8))])
              else issues := issues.push s!"no matching native hook receipt and terminal command for {id}"
            else issues := issues.push s!"terminal transcript cannot establish empty output for {id}"
        else issues := issues.push s!"terminal output unavailable or differs for {id}"
    | .answer _ q a .. =>
      if q == Sha256.hex question.toUTF8 && a == modelAnswer then answerEvents := answerEvents + 1
  for (id,_) in terminal do
    unless starts.contains id && finishes.contains id do issues := issues.push s!"missing journal entry for {id}"
  for id in starts do
    unless finishes.contains id do issues := issues.push s!"unclosed tool {id}"
  for id in finishes do
    unless starts.contains id do issues := issues.push s!"finish without a start {id}"
  let mut documents := #[]
  let mut reads := #[]
  for entry in ← Build.entries snapshot do
    let doc ← Build.document reader entry.id
    documents := documents.push doc
    if let .ok rs := recordedRows snapshot.head.identity doc then reads := reads ++ rs
  let savedAnswer := documents.any (fun doc => doc.source == some modelAnswer && doc.workText == some question)
  let topics ← IO.ofExcept (fromJson? (α := Array Topic) (← jsonFile (.mk references)))
  let mut availability := #[]
  for topic in topics do
    let resolved ← OriginalEvidence.resolve (.mk workspace) snapshot.head.identity documents reads topic.required
    let frozen ← IO.ofExcept (RequiredDelivery.freeze resolved.requirements (resolved.reads.map (·.source)))
    if !hookOnlyOwners.isEmpty then
      let independent ← OriginalEvidence.resolve (.mk workspace) snapshot.head.identity
        (documents.filter (fun doc => !hookOnlyOwners.contains doc.owner))
        (reads.filter (fun r => !hookOnlyOwners.contains r.binding.owner)) topic.required
      let checked ← IO.ofExcept (RequiredDelivery.freeze independent.requirements (independent.reads.map (·.source)))
      if toJson checked != toJson frozen then
        issues := issues.push s!"frozen topic {topic.topic} depends on an output absent from the terminal transcript"
    availability := availability.push (Json.mkObj [("topic",toJson topic.topic),("eligible",toJson frozen.units.size),
      ("items",toJson frozen),("bindings",toJson resolved.bindings)])
  require ((← DB.PageMap.pin (root / "work.egg")).head == snapshot.head) "source changed during audit"
  let accepted := (stage.isSome || !terminal.isEmpty) && originalExact == finishes.size &&
    nativeExact + terminalSuffixes + emptyCommands + excerpts.size + overlappingViews.size + hookOnly.size == terminal.size &&
    answerEvents == 1 && savedAnswer && issues.isEmpty
  let report := Json.mkObj [("thread",toJson thread),("turn",toJson turn),("head",toJson snapshot.head),
    ("terminalCommands",toJson terminal.size),("terminalOutputsExact",toJson nativeExact),("starts",toJson starts.size),
    ("terminalStreamedSuffixes",toJson terminalSuffixes),("terminalNullWithEmptyCapture",toJson emptyCommands),
    ("terminalVisibleExcerpts",Json.arr excerpts),
    ("overlappingTerminalViews",Json.arr overlappingViews),
    ("nonemptyHookReceiptsWithoutTerminalBody",Json.arr hookOnly),
    ("finishes",toJson finishes.size),("storedWorkAndOutputExact",toJson originalExact),("answerEvents",toJson answerEvents),
    ("originalAnswerAndPromptExact",toJson savedAnswer),("issues",toJson issues),("accepted",toJson accepted),
    ("topics",toJson availability),("referencesSha256",toJson (Sha256.hex (← IO.FS.readBinFile (.mk references))))]
  let result := if stage.isSome then seed.setObjVal! "audit" report else report
  IO.FS.writeFile (.mk out) result.compress
  require accepted "source integrity audit failed; inspect the result before using this seed"

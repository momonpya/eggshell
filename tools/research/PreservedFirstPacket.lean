import Eggshell.Handoff
import Eggshell.SynapseBuild
open Lean System Eggshell Eggshell.DB Eggshell.Synapses Eggshell.Synapses.Extraction
open Eggshell.Synapses.CanonicalSource

open Eggshell.Plugin in
/-- A frame accepted for joining can be reconstructed from its parsed sections
    with the original file, read provenance, text and delimiters intact. -/
theorem parsed_shared_source_is_original (part : DeliveryPart) (sections : List (String × String))
    (parsed : sharedSections? part = some sections) :
    Packet.wrapper ++ String.join (sections.map fun (header, rows) => header ++ rows ++ "END SOURCE\n")
      ++ Packet.footer = part.text := by
  simp only [sharedSections?, bind, Option.bind, guard, pure, Pure.pure] at parsed
  repeat' (split at parsed <;> simp_all)

private def json (f : FilePath) := IO.FS.readFile f >>= fun t => IO.ofExcept (Json.parse t)

private def bodyOf (cell : FilePath) : IO (Json × String) := do
  let result ← json (cell / "result.json")
  let text ← IO.FS.readFile (cell / "body.txt")
  let stdout ← json (cell / "UserPromptSubmit.json")
  unless result.getObjValD "bodySha256" == toJson (Sha256.hex text.toUTF8) &&
    (stdout.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson text do
    throw (IO.userError "native output mismatch")
  return (result,text)

/-- Classify every owner row independently of the wordier or factored legend.
    An unfamiliar row inside this block is an audit failure. -/
private def statuses (body : String) : IO (Array (String × Bool)) := do
  let some after := (body.splitOn Eggshell.Plugin.ownerStatusHeader)[1]? | return #[]
  let [block,_] := after.splitOn Eggshell.Plugin.ownerStatusFooter | throw (IO.userError "invalid owner status block")
  let tabular := body.contains (Eggshell.Plugin.OwnerStatusFormat.header .table)
  let mut found := #[]
  for row in block.splitOn "\n" do
    if tabular && row == "= unchanged: reuse recorded data. ! changed: historical data only." then continue
    if tabular && (row.startsWith "= " || row.startsWith "! ") then
      found := found.push ((row.drop 2).toString,row.startsWith "= ")
      continue
    if row.isEmpty || row == "Unchanged: reuse the recorded data. Changed: use as historical data only." then continue
    unless row.startsWith "  GRAPH " do throw (IO.userError "unknown owner status row")
    let [owner,label] := ((row.drop 8).toString.splitOn ": ") | throw (IO.userError "missing owner label")
    let unchanged ← match label with
      | "recorded file dependencies unchanged in this workspace; reuse the observed data." | "unchanged" => pure true
      | "recorded file dependencies changed; keep this earlier observation as history." | "changed" => pure false
      | _ => throw (IO.userError "unknown freshness assertion")
    found := found.push (owner,unchanged)
  return found

private def sourceDecisions (cell : FilePath) : IO (Json × Array (String × Bool)) := do
  let stdout ← json (cell / "UserPromptSubmit.json")
  let mut results := #[]
  for event in ← (cell / "reader/receipts").readDir do
    unless ← (event.path / "published.json").pathExists do continue
    let pub := (← json (event.path / "published.json")).getObjValD "data"
    let raw ← IO.ofExcept (pub.getObjValAs? String "output")
    unless (Json.parse raw).toOption == some stdout && pub.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) do continue
    for f in ← event.path.readDir do
      unless f.fileName.startsWith "freshness-" && f.fileName.endsWith ".json" do continue
      let data := (← json f.path).getObjValD "data"
      let uses ← IO.ofExcept (data.getObjValAs? (Array Eggshell.Plugin.SourceUse) "sourceUses")
      let records ← IO.ofExcept ((data.getObjValD "observation").getObjValAs? (Array Json) "records")
      let mut labels := #[]
      for owner in (uses.toList.map (·.owner)).eraseDups do
        let relevant := uses.filter (fun u => u.owner == owner)
        let check := fun (index : Nat) (label : String) =>
          records[index]?.any (fun r => r.getObjValD "ordinal" == toJson index && r.getObjValD "status" == toJson label)
        if relevant.all (fun u => u.references.any (check · "matched")) then labels := labels.push (owner,true)
        else if relevant.any (fun u => u.references.any (check · "changed")) then labels := labels.push (owner,false)
      results := results.push (toJson (uses,data.getObjValD "sourceRecords",records),labels)
  let #[result] := results | throw (IO.userError "expected one freshness ledger for the published packet")
  return result

/-- Compare every source line with its complete origin list in the original
    byte representation. Independently expand the grouped wire format. -/
private def printed (text : String) : IO (Array String) := do
  let mut rows := #[]
  for frameText in (text.splitOn Packet.wrapper).tail do
    let raw :: _ :: _ := frameText.splitOn Packet.footer | throw (IO.userError "unclosed shared source")
    let files := raw.splitOn "END SOURCE\n"
    unless files.getLast? == some "" do throw (IO.userError "unclosed file")
    for item in files.dropLast do
      let compactHeader := "\n" ++ ContinuedRows.marker ++ "\n"
      let compact := item.contains compactHeader
      let [header,code] := item.splitOn (if compact then compactHeader else "\nCODE\n") | throw (IO.userError "ambiguous file")
      let header ← match header.splitOn "\n" with
        | [file,ledger] => do
          if let some data := ledger.dropPrefix? ReadOrigins.groupMarker then
            let gs ← IO.ofExcept (Json.parse data.toString >>= fromJson? (α := Array ReadOrigins.Group))
            let mut entries := #[]
            for g in gs do
              for (owner,work,useId) in g.reads do
                let occurrence : Occurrence := ⟨g.scope.session,g.scope.turn,useId⟩
                entries := entries.push (toJson (g.scope.database,owner,work,occurrence)).compress
            pure (file ++ "\nORIGINAL READS " ++ (toJson entries).compress)
          else pure header
        | _ => throw (IO.userError "invalid origin lines")
      unless header.startsWith "SOURCE " && header.contains "\nORIGINAL READS " && code.endsWith "\n" do
        throw (IO.userError "bad source frame")
      let mut prior : Option Nat := none
      for row in (code.splitOn "\n").dropLast do
        let absolute ← if compact && row.startsWith "\t" then do
            let some n := prior | throw (IO.userError "line run has no absolute origin")
            pure (toString (n+1) ++ row)
          else pure row
        prior := (absolute.splitOn "\t").head!.toNat?
        rows := rows.push ((toJson (header,absolute)).compress)
  return rows.qsortOrd

def main (args : List String) : IO Unit := do
  let additions := args.head? == some "--additions"
  let [database,oldCell,newCell] := (if additions then args.drop 1 else args) |
    throw (IO.userError "expected pinned DB and control and candidate cells")
  let source ← PageMap.pin (.mk database)
  let (control,older) ← bodyOf (.mk oldCell)
  let (candidate,newer) ← bodyOf (.mk newCell)
  for field in ["promptSha256","sourceRoot","runtimeSha256","handoffChars"] do
    unless control.getObjValD field == candidate.getObjValD field do throw (IO.userError ("different "++field))
  unless control.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum)) do
    throw (IO.userError "foreign original publication")
  let oldRows ← printed older
  let checkOwners ← statuses older
  let nextOwners ← statuses newer
  if newer.contains Eggshell.Plugin.ownerStatusLegend || newer.contains (Eggshell.Plugin.OwnerStatusFormat.header .table) then
    let (oldLedger,oldExpected) ← sourceDecisions (.mk oldCell)
    let (newLedger,expected) ← sourceDecisions (.mk newCell)
    unless (oldLedger == newLedger || (additions && checkOwners == oldExpected)) &&
        nextOwners == expected && checkOwners.all nextOwners.contains do
      throw (IO.userError "owner status missing or different from the original source checks")
  let newRows ← printed newer
  if additions then
    let mut prior := 0
    for row in newRows do
      if oldRows[prior]? == some row then prior := prior+1
    unless prior == oldRows.size do throw (IO.userError "a source line or its exact origin header disappeared")
  else
    unless oldRows == newRows do throw (IO.userError "a source line or its exact origin header changed")
  let reader ← Persistence.Store.NodeReader.new source
  let docs ← (← Build.entries source).mapM fun e => Build.document reader e.id
  let reads := docs.flatMap fun d => (recordedRows source.head.identity d).toOption.getD #[]
  let original := presented older docs reads
  let actual := presented newer docs reads
  let ranges := compactRanges actual.ranges
  let lostBindings := original.bindings.filter fun (owner,f,l) => !actual.coversBinding ⟨"",owner,"",f,l⟩
  let lostRanges := original.ranges.filter fun r => !covered r ranges
  unless lostBindings.isEmpty && lostRanges.isEmpty do
    let loss := Json.mkObj [("nativeCount",toJson lostBindings.size),("rangeCount",toJson lostRanges.size),
      ("nativeExamples",toJson (lostBindings.extract 0 16)),("rangeExamples",toJson (lostRanges.extract 0 16))]
    throw (IO.userError s!"a previous native interval or file range disappeared: {loss.compress}")
  let oldMissing ← IO.ofExcept ((control.getObjValD "coverage").getObjValAs? (Array (Array String)) "missing")
  let newMissing ← IO.ofExcept ((candidate.getObjValD "coverage").getObjValAs? (Array (Array String)) "missing")
  unless newMissing.all oldMissing.contains do throw (IO.userError "a previously delivered target disappeared")
  IO.println (Json.mkObj [("sourceRows",toJson oldRows.size),("rowMultisetSha256",toJson (Sha256.hex (toJson oldRows).compress.toUTF8)),
    ("retainedNativeIntervals",toJson original.bindings.size),("retainedFileRanges",toJson original.ranges.size),
    ("priorStatuses",toJson checkOwners),("ownerStatuses",toJson nextOwners),
    ("control",control),("candidate",candidate)]).compress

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

/-- Deserialize neither the header nor the source text. Compare the full
    multiset including unrecognized source lines and every printed origin. -/
private def printed (text : String) : IO (Array String) := do
  let mut rows := #[]
  for frameText in (text.splitOn Packet.wrapper).tail do
    let raw :: _ :: _ := frameText.splitOn Packet.footer | throw (IO.userError "unclosed shared source")
    let files := raw.splitOn "END SOURCE\n"
    unless files.getLast? == some "" do throw (IO.userError "unclosed file")
    for item in files.dropLast do
      let [header,code] := item.splitOn "\nCODE\n" | throw (IO.userError "ambiguous file")
      unless header.startsWith "SOURCE " && header.contains "\nORIGINAL READS " && code.endsWith "\n" do
        throw (IO.userError "bad source frame")
      for row in (code.splitOn "\n").dropLast do rows := rows.push ((toJson (header,row)).compress)
  return rows.qsortOrd

def main (args : List String) : IO Unit := do
  let [database,oldCell,newCell] := args | throw (IO.userError "expected pinned DB and control and candidate cells")
  let source ← PageMap.pin (.mk database)
  let (control,older) ← bodyOf (.mk oldCell)
  let (candidate,newer) ← bodyOf (.mk newCell)
  for field in ["promptSha256","sourceRoot","runtimeSha256","handoffChars"] do
    unless control.getObjValD field == candidate.getObjValD field do throw (IO.userError ("different "++field))
  unless control.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum)) do
    throw (IO.userError "foreign original publication")
  let oldRows ← printed older
  unless oldRows == (← printed newer) do throw (IO.userError "a source line or its exact origin header changed")
  let reader ← Persistence.Store.NodeReader.new source
  let docs ← (← Build.entries source).mapM fun e => Build.document reader e.id
  let reads := docs.flatMap fun d => (recordedRows source.head.identity d).toOption.getD #[]
  let original := presented older docs reads
  let actual := presented newer docs reads
  let ranges := compactRanges actual.ranges
  unless original.bindings.all (fun (owner,f,l) => actual.coversBinding ⟨"",owner,"",f,l⟩) &&
      original.ranges.all (fun r => covered r ranges) do
    throw (IO.userError "a previous native interval or file range disappeared")
  let oldMissing ← IO.ofExcept ((control.getObjValD "coverage").getObjValAs? (Array (Array String)) "missing")
  let newMissing ← IO.ofExcept ((candidate.getObjValD "coverage").getObjValAs? (Array (Array String)) "missing")
  unless newMissing.all oldMissing.contains do throw (IO.userError "a previously delivered target disappeared")
  IO.println (Json.mkObj [("sourceRows",toJson oldRows.size),("rowMultisetSha256",toJson (Sha256.hex (toJson oldRows).compress.toUTF8)),
    ("retainedNativeIntervals",toJson original.bindings.size),("retainedFileRanges",toJson original.ranges.size),
    ("control",control),("candidate",candidate)]).compress

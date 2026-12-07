import Eggshell.Retrieval.Synapses.SynapseUsage
import Eggshell.Retrieval.AnchoredCitations
import Eggshell.Retrieval.Source.ObservedFileRuns

open Lean Eggshell.Synapses Eggshell.Synapses.Extraction

private def check (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

private def file : File := ⟨"src/日本語.cpp", String.ofList (List.replicate 64 'a'), 100⟩
private def query : String := String.ofList (List.replicate 64 'b')
private def occurrence (name : String) : Occurrence := ⟨"session", "turn", name⟩
private def command := "nl -ba src/日本語.cpp | sed -n '10,12p'"
private def output := "    10\t日本語 α\n    11\tbeta\n    12\tgamma\n"

private def doc : Document := {
  owner := "observation", work := "work", workText := some ("shell\n" ++
    (Json.mkObj [("command", toJson command)]).compress)
  source := some (toJson output).compress
  native := true, occurrences := #[occurrence "read"], files := #[file] }

private def checkSource : IO (Array Read × Presentation) := do
  let trace : Trace := {}
  let trace ← IO.ofExcept (trace.start (occurrence "read") 0 command)
  let trace ← IO.ofExcept (trace.finish (occurrence "read") 1 output)
  let reads ← IO.ofExcept (locateReads "database" doc trace)
  let some firstRead := reads[0]? | throw (IO.userError "no located read")
  check (reads.size == 1 && firstRead.read.source.first == 10 &&
    firstRead.read.source.last == 12) "contiguous read did not retain its original rows"
  let rows ← IO.ofExcept (recordedRows "database" doc)
  check (rows.size == 3) "stored scalar rows missing"
  let first := rows[0]!
  let packet := "\nWORK GRAPH observation\n  GROUNDED OUTCOME\n  ORIGINAL CHARS [" ++
    toString first.binding.first ++ "," ++ toString first.binding.limit ++
    ") decoded\n  DECODED JSON STRING DATA\n    10\t日本語 α\n  TRACE\n"
  let presented := presented packet #[doc] rows
  check (presented.ranges == #[first.source] && presented.uncertain.isEmpty)
    "Unicode or JSON escape coordinates changed during delivery verification"
  let bad := Extraction.presented (packet.replace "日本語 α" "wrong text") #[doc] rows
  check (bad.uncertain.contains file && bad.ranges.isEmpty) "tampered packet became missing evidence"
  let some range := citation "日本語.cpp:10–12" "src/%E6%97%A5%E6%9C%AC%E8%AA%9E.cpp:10" #[file] |
    throw (IO.userError "citation missing")
  check (range.first == 10 && range.last == 12) "citation end line lost"
  check ((citation "日本語.cpp:10–12" "src/日本語.cpp:11" #[file]).isNone) "conflicting citation admitted"
  for label in ["日本語.cpp 10–12","src/日本語.cpp\t10—12","`日本語.cpp:10–12`",
      "`` src/日本語.cpp:10-12 ``"] do
    check (citation label "src/日本語.cpp#L10" #[file] == some range) "displayed interval lost its end"
    check ((citation label "src/日本語.cpp#L11" #[file]).isNone &&
      (citation label "src/日本語.cpp#L10-L13" #[file]).isNone) "label overrode explicit link coordinates"
  for label in ["``日本語.cpp:10–12`","`other/日本語.cpp:10–12`","`日本語.cpp`:`10–12`"] do
    check ((citation label "src/日本語.cpp:10" #[file]).map (·.last) == some 10)
      "malformed, mixed, or unrelated label extended the destination"
  check ((citation "other/日本語.cpp 10–12" "src/日本語.cpp:10" #[file]).map (·.last) == some 10)
    "a label naming a different path extended the linked range"
  check ((citation "other/日本語.cpp:10–12" "src/日本語.cpp:10" #[file]).map (·.last) == some 10)
    "a different path in a colon-style label extended the linked range"
  check ((citation "日本語.cpp 10–12" "src/日本語.cpp#L10-L10" #[file]).isNone)
    "an explicit point interval was extended using the label"
  let link := "[日本語.cpp](src/日本語.cpp:10)"
  for following in [" 10–12","\t10—12, 18-22\nparagraph"] do
    check (paragraphCitations (link ++ following) #[file] == #[range]) "adjacent range lost its end"
  for following in ["10–12"," 9–12"," 10–9","\n10–12"," 10–12 milliseconds",
      " 10–12, unavailable"," [other](src/日本語.cpp:10) 8–13"] do
    check ((paragraphCitations (link ++ following) #[file]).map (·.last) == #[10])
      "unrelated following text extended a point citation"
  check ((paragraphCitations "[日本語.cpp](src/日本語.cpp#L10-L10) 10–12" #[file]).map (·.last) == #[10] &&
    (paragraphCitations "[日本語.cpp 10–11](src/日本語.cpp:10) 10–12" #[file]).map (·.last) == #[11])
    "surrounding text overrode explicit coordinates"
  check ((paragraphCitations (link ++ " 10–12") #[file,{file with fingerprint := query}]).isEmpty)
    "ambiguous source fingerprint acquired a support edge"
  let literal := "`src/日本語.cpp:10–12`"
  for text in [literal, "See " ++ literal ++ ".", "[another](elsewhere:1) and " ++ literal,
      "``src/日本語.cpp:10–12``", "~~~text\n\n" ++ literal ++ "\n~~~\n" ++ literal] do
    check (paragraphCitations text #[file] == #[range]) "standalone explicit coordinate lost"
  for text in ["[" ++ literal ++ "](src/日本語.cpp:9)", literal.replace "src/" "other/",
      literal.replace "src/" "../src/", literal.replace "src/" "", literal.replace ":10" ":13",
      "\\" ++ literal, "    " ++ literal, "[x](nested(" ++ literal ++ "))",
      "```text\n\n" ++ literal ++ "\n\n```", "~~~example\n\n" ++ literal ++ "\n~~~~"] do
    check ((paragraphCitations text #[file]).isEmpty) "unbound literal acquired a citation"
  check ((paragraphCitations literal #[file,{file with fingerprint := query}]).isEmpty)
    "literal resolved across conflicting revisions"
  let answer := {doc with
    owner := "answer"
    native := false
    source := some "[日本語.cpp:11](src/日本語.cpp:11)"}
  let supported ← IO.ofExcept (addAnswer "database" answer reads Graph.empty)
  let supports := supported.snapshot.filterMap fun fact =>
    match fact with | .supports value => some value | _ => none
  let some precise := supports[0]? | throw (IO.userError "single-line support missing")
  check (precise.binding.first == rows[1]!.binding.first &&
    precise.binding.limit == rows[1]!.binding.limit)
    "citation retained the whole ancestor read instead of its exact original row"
  let quoted ← IO.ofExcept (addAnswer "database" {answer with source := some "根拠\n\n`src/日本語.cpp:11`"} reads Graph.empty)
  let #[support] := quoted.snapshot.filterMap (fun fact => match fact with | .supports s => some s | _ => none)
    | throw (IO.userError "literal did not produce one recorded support edge")
  check (support.binding == precise.binding && support.claim.first == "根拠\n\n".length &&
    support.cited == precise.cited) "literal did not bind to the exact original row and claim"
  let (registry,_) ← IO.ofExcept (CanonicalSource.addDocument {} {} "database" doc)
  let cited ← IO.ofExcept (addAnswer "database" {answer with source := some literal} reads Graph.empty)
  let owners : ObservedBlocks.Owners := ({} : ObservedBlocks.Owners).insert
    ("database",doc.owner) ⟨doc.work,doc.files,[]⟩
  let seen := ({} : Std.HashSet CanonicalSource.Key).insert ⟨file,11⟩
  let supports := cited.snapshot.filterMap fun | .supports s => some s | _ => none
  let complete := fun registry scope => AnchoredCitations.fromAnswer registry scope answer.owner 0 owners seen supports
  let #[offer] := complete registry "database" | throw (IO.userError "missing partial citation")
  check (offer.tier == 0 && offer.block.rows.map (·.key.line) == #[10,12])
    "the already visible interior row hid the missing boundaries"
  check ((complete registry "other").isEmpty &&
    (complete {atoms := registry.atoms.erase ⟨file,12⟩} "database").isEmpty)
    "a different DB or an incomplete recorded interval supplied a completion"
  return (rows, presented)

private def checkElidedReads : IO Unit := do
  for delimiter in ["…","..."] do
    for unit in ["tokens","chars","bytes","lines"] do
      for count in [1,12,2486,1000000] do
        let marker := delimiter ++ toString count ++ " " ++ unit ++ " truncated" ++ delimiter
        for body in [marker ++ "tail","prefix" ++ marker ++ "tail","prefix" ++ marker] do
          check ((numbered ("    11\t" ++ body)).isNone) "elided fragments became one original source row"
  check (numbered "    11\t// tokens truncated" == some (11,"// tokens truncated") &&
    numbered "    11\treturn x…y;" == some (11,"return x…y;"))
    "ordinary code containing words or ellipsis was discarded"
  let elided := "    10\t日本語 α\n    11\tleft…2486 tokens truncated…unrelated tail\n    12\tgamma\n"
  for raw in [elided,(toJson elided).compress,(Json.mkObj [("output",toJson elided)]).compress] do
    let damaged := {doc with source := some raw}
    let rows ← IO.ofExcept (recordedRows "database" damaged)
    check (rows.map (·.source.first) == #[10,12]) "elision lost intact neighbours or invented the missing row"
    let reads ← IO.ofExcept (recordedReads "database" damaged)
    check (reads.size == 2 && reads.all (fun row => row.read.source.first == row.read.source.last))
      "a source range crossed the elision gap"
    let trace : Trace := {}
    let trace ← IO.ofExcept (trace.start (occurrence "read") 0 command)
    let trace ← IO.ofExcept (trace.finish (occurrence "read") 1 elided)
    let located ← IO.ofExcept (locateReads "database" damaged trace)
    check (located.size == 2 && located.all (fun row => row.read.source.first != 11))
      "native derivation attached an original row to an elided display"

private def checkArchivedReferences : IO Unit := IO.FS.withTempDir fun workspace => do
  let source := "int 開始;\n  return 731;\n}\n"
  let file : File := ⟨"writer.cpp", ObservedSourceImage.fingerprint source.toUTF8, source.utf8ByteSize⟩
  let wrap := fun text => (Json.mkObj [("content", toJson #[Json.mkObj [("text", toJson text)]])]).compress
  let saved := {doc with files := #[file], source := some (wrap source)}
  let expect := fun observed => ObservedFileRuns.collect "database" #[observed] none workspace
  let (runs, skipped) ← expect saved
  check (skipped.isEmpty && runs.any (fun rows => (rows.map (·.key.line)) == #[1,2,3] &&
    rows[1]?.any (fun row => row.key.file == file && row.code == "  return 731;")))
    "a native saved dependency could not be indexed from a different checkout"
  for changed in [{saved with source := some (wrap (source.replace "731" "947"))},
      {saved with source := some (wrap "  return 731;\n")}] do
    let (rows, missing) ← expect changed
    check (rows.isEmpty && missing == #[saved.owner]) "unverified bytes supplied original file coordinates"
  let (derived, _) ← expect {saved with native := false}
  check derived.isEmpty "a derived outcome supplied an archived native reference"

private def checkSavedNumberedRuns : IO Unit := IO.FS.withTempDir fun workspace => do
  let observed := "    10\t日本語 α\n    11\tbeta\n    12\tgamma\n"
  let raw := (toJson observed).compress
  let original := {doc with source := some raw}
  let collect := fun saved => ObservedFileRuns.collect "database" #[saved] none workspace
  let (runs, pending) ← collect original
  let #[rows] := runs | throw (IO.userError "original numbered run unavailable without a checkout")
  let expected ← IO.ofExcept (recordedRows "database" original)
  let outer := ObservationContext.originalSubject original.work raw
  check (pending.isEmpty && (rows.map (·.key.line)) == #[10,11,12] &&
    (rows.map (·.sources)) == expected.map (fun row =>
      #[Range.original outer row.binding.first row.binding.limit]) &&
    rows.all (fun row => row.key.file == file && row.owner == original.owner))
    "portable run changed the original owner, file or scalar extents"
  let elided := {original with source := some ((toJson
    (observed.replace "beta" "prefix…2486 tokens truncated…tail")).compress)}
  let (split, incomplete) ← collect elided
  check ((split.map (·.map (·.key.line))) == #[#[10],#[12]] &&
    incomplete == #[original.owner]) "an elided row was joined into a complete portable run"
  let ambiguous := {original with files := #[file,{file with
    fingerprint := ObservedSourceImage.fingerprint "different".toUTF8}]}
  let (unproven, _) ← collect ambiguous
  check unproven.isEmpty "ambiguous file fingerprints supplied native line coordinates"
  let (derived, _) ← collect {original with native := false}
  check derived.isEmpty "a derived outcome supplied portable native line coordinates"

private def checkSavedUnnumberedRuns : IO Unit := IO.FS.withTempDir fun workspace => do
  let second := {file with relative := "src/driver.c"}
  let command := "sed -n '10,11p' src/日本語.cpp\nsed -n '39,40p' src/driver.c"
  let capture := fun cmd raw =>
    {doc with
      files := #[file,second]
      workText := some ("shell\n" ++ (Json.mkObj [("command",toJson cmd)]).compress)
      source := some raw}
  let body := "開始\n\nreturn x;\n}\n"
  let raw := (toJson body).compress
  let (runs,missing) ← ObservedFileRuns.collect "database" #[capture command raw] none workspace
  check (missing.isEmpty && runs.map (·.map (fun row => (row.key.file,row.key.line,row.code))) ==
    #[#[(file,10,"開始"),(file,11,"")],#[(second,39,"return x;"),(second,40,"}")]])
    "portable unnumbered source changed the file or line through sequential reads"
  let decoded ← IO.ofExcept (decodeOutput raw)
  let expected := decoded.lines.map fun line =>
    #[Range.original (ObservationContext.originalSubject doc.work raw)
      decoded.view.offsets[line.first]! decoded.view.offsets[line.limit]!]
  check ((runs.flatMap id).map (·.sources) == expected)
    "portable unnumbered source changed a Unicode scalar extent"
  for rejected in [
      capture command (toJson "開始\n\nreturn x;\n").compress,
      capture command (toJson "開始\n\nreturn x;\n}\nextra\n").compress,
      capture command (toJson (body.replace "return x;" "…940 lines truncated…")).compress,
      capture (command ++ "; printf extra") raw,
      capture (command.replace "10,11p" "10p;11p") raw,
      capture "sed -n '10p' src/日本語.cpp" (toJson "sed: access denied\n").compress,
      capture command (Json.mkObj [("output",toJson body),("exit_code",toJson (1 : Nat))]).compress] do
    let (rows,pending) ← ObservedFileRuns.collect "database" #[rejected] none workspace
    check (rows.isEmpty && pending == #[doc.owner])
      "an incomplete, failed, or unsupported read received portable coordinates"

private def checkReadPrograms : IO Unit := do
  for joiner in [" && ","&&",";","\n"] do
    let script := "nl -ba src/日本語.cpp | sed -n '10p;12p'" ++ joiner ++
      "nl -ba src/日本語.cpp | sed -n '11p'"
    let plans ← IO.ofExcept (readPlans script #[file])
    check (plans.map (fun plan => (plan.first,plan.last)) == #[(10,10),(12,12),(11,11)])
      "conditional or multi-interval read lost a declared range"
    let observed := "    10\t日本語 α\n    12\tgamma\n    11\tbeta\n"
    let combined := {doc with
      workText := some ("shell\n" ++ (Json.mkObj [("command",toJson script)]).compress)
      source := some (toJson observed).compress}
    let rows ← IO.ofExcept (recordedRows "database" combined)
    check (rows.map (·.source.first) == #[10,12,11]) "original coordinates changed across read clauses"
  let read := "nl -ba src/日本語.cpp | sed -n '10,12p'"
  for script in [read ++ "&",read ++ "&&",read ++ "&&; " ++ read,
      read ++ " & " ++ read,read ++ " || " ++ read,
      read ++ " && printf '10\tfake'",read.replace "10,12p" "10p;12d"] do
    check ((readPlans script #[file]).toOption.isNone) "unsupported control or output generator became an original read"
  check ((shellWords "printf 'a&&b'").toOption == some #["printf","a&&b"])
    "quoted ampersands became shell control"
  let other := {file with relative := "src/other.cpp"}
  let ambiguous := {doc with
    files := #[file,other]
    workText := some ("shell\n" ++ (Json.mkObj [("command",toJson
      (read ++ "&&nl -ba src/other.cpp | sed -n '10,12p'"))]).compress)}
  let rows ← IO.ofExcept (recordedRows "database" ambiguous)
  check rows.isEmpty "overlapping line numbers from distinct files were guessed"

private def checkFeedback (rows : Array Read) (packet : Presentation) : IO Unit := do
  let requested := #[rows[0]!.source]
  let feedback : Feedback := {}
  let feedback := feedback.start (occurrence "before-packet")
  let feedback := feedback.present packet
  let feedback ← IO.ofExcept (feedback.completedRead (occurrence "before-packet") query requested requested)
  check ((feedback.graph.usageCounts requested[0]!).omittedThenRead == 1)
    "later pre-tool context retroactively removed an earlier omission"
  let feedback := feedback.start (occurrence "after-packet")
  let feedback ← IO.ofExcept (feedback.completedRead (occurrence "after-packet") query requested requested)
  check ((feedback.graph.usageCounts requested[0]!).reread == 1)
    "ordinary reread rewarded as an omission"
  let uncertain := feedback.present {uncertain := ({} : Std.HashSet File).insert file}
  let uncertain := uncertain.start (occurrence "uncertain")
  let uncertain ← IO.ofExcept (uncertain.completedRead (occurrence "uncertain") query requested requested)
  check ((uncertain.graph.usageCounts requested[0]!).omittedThenRead == 1)
    "unknown delivery was labelled missing"
  let cited ← IO.ofExcept (feedback.answer (occurrence "answer") query
    "[日本語.cpp:10](src/日本語.cpp:10)")
  check ((cited.graph.usageCounts requested[0]!).deliveredThenCited == 1) "delivered citation not recorded"

private def checkTrace : IO Unit := do
  let trace : Trace := {}
  let trace ← IO.ofExcept (trace.start (occurrence "A") 0 "search")
  let trace ← IO.ofExcept (trace.start (occurrence "B") 1 "src/a.cpp:10")
  let trace ← IO.ofExcept (trace.finish (occurrence "A") 2 "src/a.cpp:10")
  let trace ← IO.ofExcept (trace.finish (occurrence "B") 3 "done")
  check (trace.graph.evidenceCount == 0) "parallel call consumed a future output"
  let trace ← IO.ofExcept (trace.start (occurrence "C") 4 "src/a.cpp:10")
  let trace ← IO.ofExcept (trace.finish (occurrence "C") 5 "done")
  check (trace.graph.evidenceCount == 2) "finished path and path-line witnesses were lost"
  let duplicate ← IO.ofExcept (trace.finish (occurrence "C") 6 "done")
  check (duplicate.graph.snapshot == trace.graph.snapshot) "duplicate notification increased weight"

private def checkRepeatedPositions : IO Unit := do
  let text := "    10\t前😀 NEEDED_SYMBOL\n    11\tother\n    12\tNEEDED_SYMBOL\n"
  let trace : Trace := {}
  let trace ← IO.ofExcept (trace.start (occurrence "producer") 10 command)
  let trace ← IO.ofExcept (trace.finish (occurrence "producer") 20 text)
  let trace ← IO.ofExcept (trace.start (occurrence "consumer") 30 "NEEDED_SYMBOL NEEDED_SYMBOL")
  let some started := trace.starts[occurrence "consumer"]? | throw (IO.userError "missing started consumer")
  check (started.pending.size == 2 && started.pending.all (fun pending =>
    literal pending.input pending.edge.inputFirst pending.edge.inputLimit pending.edge.term &&
    literal pending.output pending.edge.outputFirst pending.edge.outputLimit pending.edge.term))
    "repeated producer positions were lost or duplicate arguments multiplied evidence"
  let original := {doc with source := some (toJson text).compress, occurrences := #[occurrence "producer"]}
  let trace ← IO.ofExcept (trace.finish (occurrence "consumer") 40 "done")
  let reads ← IO.ofExcept (locateReads "database" original trace)
  let trace ← IO.ofExcept (trace.locate (({} : Std.HashMap Occurrence (Array OutputRow)).insert
    (occurrence "producer") (reads.flatMap (·.rows))))
  let consumed := trace.graph.snapshot.filterMap fun fact => match fact with
    | .consumed edge => some edge | _ => none
  check (consumed.size == 2 && consumed.any (·.rows.any (·.first == 10)) &&
    consumed.any (·.rows.any (·.first == 12))) "later original row disappeared behind the first token"
  let repeated ← IO.ofExcept (trace.finish (occurrence "consumer") 50 "done")
  check (repeated.graph.snapshot == trace.graph.snapshot) "repeated completion added token positions again"
  let some pending := started.pending[0]? | throw (IO.userError "missing pending literal witness")
  check ((Pending.check? {pending.edge with outputFirst := pending.edge.outputFirst+1}
    pending.input pending.output).isNone) "shifted output span passed its literal certificate"
  check ((Pending.check? {pending.edge with term := "OTHER_SYMBOL"}
    pending.input pending.output).isNone) "different literal word passed its certificate"

private def checkKinds : IO Unit := do
  for word in ["1", "180", "１２３", "١٢٣", "//", "/", "-", "--flag", "12p"] do
    check ((termKind? word).isNone) s!"non-name became an independent witness: {word}"
  for word in ["X", "_x", "TargetTriple", "clang::driver", "日本語", "한국어", "каталог", "café", "école"] do
    check (termKind? word == some .identifier) s!"named Unicode identifier disappeared: {word}"
  check (termKind? "/123" == some .path && termKind? "src/日本語.cpp:10" == some .pathLine)
    "named/numeric file components or explicit path-line witnesses disappeared"
  let attached := "  src/module.c:23:int"
  let positions := termOccurrences attached
  check (positions.map (fun term => (term.text,term.first,term.limit)) ==
    #[("src/module.c:23:int",2,21),("src/module.c:23",2,17),("src/module.c",2,14)] &&
    positions.all (fun term => literal attached.toList.toArray term.first term.limit term.text))
    "location with adjacent source text lost its exact positions"
  check ((termOccurrences "http://example:opaque:status").size == 1 &&
    (termOccurrences "src/module.c:23:9").any (fun term => term.kind == .path && term.text == "src/module.c"))
    "field parsing misclassified a nonnumeric separator or an all-digit source token"
  let trace : Trace := {}
  let trace ← IO.ofExcept (trace.start (occurrence "punctuation-producer") 10 "read")
  let trace ← IO.ofExcept (trace.finish (occurrence "punctuation-producer") 20 "1 // / -")
  let trace ← IO.ofExcept (trace.start (occurrence "punctuation-consumer") 30 "1 // / -")
  let trace ← IO.ofExcept (trace.finish (occurrence "punctuation-consumer") 40 "done")
  check (trace.graph.snapshot.isEmpty) "numeric literals or delimiters created a consumption relation"

def main : IO Unit := do
  let reads : List ReadOrigins.ReadId := [("db","owner","work",occurrence "α\""),
    ("db","owner","work",occurrence "β"),("db","owner","work",occurrence "β"),
    ("private","owner","work",⟨"other","resume","β"⟩),("db","owner","work",occurrence "δ")]
  let full := ReadOrigins.full reads
  let grouped := ReadOrigins.groupMarker ++ (toJson (ReadOrigins.pack reads)).compress
  check (ReadOrigins.parse? grouped == some reads && ReadOrigins.unpack grouped == full &&
    ReadOrigins.unpack (ReadOrigins.compact full) == full && ReadOrigins.parse? "ORIGINAL READ GROUPS [{}]" == none)
    "origin encoding lost ordering, a distinct scope or a repeated occurrence"
  checkReadPrograms
  checkArchivedReferences
  checkSavedNumberedRuns
  checkSavedUnnumberedRuns
  checkElidedReads
  let (rows, packet) ← checkSource
  checkFeedback rows packet
  checkTrace
  checkRepeatedPositions
  checkKinds
  IO.println "Lean extraction checks passed: literal reads/citations, exact IDs, original Unicode coordinates, actual proposal order and usage labels"

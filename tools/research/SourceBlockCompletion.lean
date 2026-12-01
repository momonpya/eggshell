import Eggshell.CanonicalSourceRecords
import Eggshell.SynapseRecommend
import tools.QueryLiterals
import tools.research.RequiredDelivery

open Lean System Eggshell Eggshell.Research Eggshell.Synapses Eggshell.Synapses.Extraction
open Eggshell.Synapses.CanonicalSource

private def readJson (p : FilePath) : IO Json := do IO.ofExcept (Json.parse (← IO.FS.readFile p))

private def fileRow (key : Key) : Range := ⟨.file key.file,key.line,key.line⟩

/-- Measure a source-only adjunct before giving it any runtime authority or
budget. Recover published record boundaries without using evaluation labels. -/
def main (args : List String) : IO Unit := do
  let [db,manifest,cell,question,output] := args |
    throw (IO.userError "source_block_completion PROJECT MANIFEST NATIVE-HOOK QUESTION NEW-REPORT")
  unless !(← (FilePath.mk output).pathExists) do throw (IO.userError "report exists")
  let snapshot ← DB.PageMap.pin (.mk db)
  let directory := FilePath.mk cell
  let result ← readJson (directory / "result.json")
  let audit := (← readJson (.mk manifest)).getObjValD "audit"
  unless audit.getObjValD "accepted" == toJson true && audit.getObjValD "head" == toJson snapshot.head &&
      result.getObjValD "sourceRoot" == toJson (snapshot.head.root.map (·.checksum)) do throw (IO.userError "source differs")
  let prompt ← IO.FS.readFile (.mk question)
  let hook ← readJson (directory / "UserPromptSubmit.json")
  let body ← IO.ofExcept (hook.getObjVal? "hookSpecificOutput" >>= (·.getObjValAs? String "additionalContext"))
  unless result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) &&
      result.getObjValD "promptSha256" == toJson (Sha256.hex prompt.toUTF8) &&
      body == (← IO.FS.readFile (directory / "body.txt")) do throw (IO.userError "actual prompt or delivered body differs")
  let some graph ← Index.openShared? snapshot | throw (IO.userError "missing checked shared graph")
  let some cache ← Cache.openShared? snapshot | throw (IO.userError "missing checked original rows")
  let facts ← Index.allFacts graph.index
  Index.checkFacts snapshot.head.identity .shared facts
  let supports := facts.filterMap fun | .supports support => some support | _ => none
  let reader ← Persistence.Store.NodeReader.new snapshot
  let mut documents := #[]
  let mut reads := #[]
  for entry in ← Build.entries snapshot do
    let doc ← Build.document reader entry.id
    documents := documents.push doc
    if let .ok rs := recordedRows snapshot.head.identity doc then reads := reads ++ rs
  let shown := presented body documents reads
  let visible := compactRanges (shown.ranges ++ (reads.filter (fun r => shown.coversBinding r.binding)).map (·.source))
  let claims := (supports.filter fun s => covered s.source visible || shown.coversBinding s.binding).foldl
    (fun set s => set.insert s.claim) ({} : Std.HashSet Claim)
  let parents := claims.fold (fun set c => set.insert (c.database,c.answer)) ({} : Std.HashSet (String × String))
  let citations := supports.filterMap fun s =>
    if parents.contains (s.claim.database,s.claim.answer) && s.cited.file?.isSome then some s.cited else none
  let rows := cache.registry.store
  let literals := QueryLiterals.query prompt
  let visibleKeys := rows.foldl (fun found r => if covered (fileRow r.key) visible then found.insert r.key else found)
    ({} : Std.HashSet Key)
  let owners := Std.HashSet.ofArray (shown.bindings.map (·.1))
  let consumers := Std.HashSet.ofArray ((documents.filter fun doc => owners.contains doc.owner).flatMap (·.occurrences))
  let usedLines := facts.flatMap fun fact => match fact with
    | .consumed edge => if consumers.contains edge.consumer then edge.rows.filter (·.file?.isSome) else #[]
    | _ => #[]
  let produced := facts.foldl (fun refs fact => match fact with
    | .consumed edge => if consumers.contains edge.producer then
        edge.rows.foldl (fun refs r => if r.file?.isSome then
          let key := (edge.producer,r)
          refs.insert key (refs.getD key false || !consumers.contains edge.consumer) else refs) refs
      else refs
    | _ => refs) ({} : Std.HashMap (Occurrence × Range) Bool)
  let mut reusedSource : Std.HashSet Key := {}
  let mut crossing : Std.HashSet Key := {}
  for ((producer,ref),outside) in produced do
    let some file := ref.file? | continue
    let some anchor := cache.registry.resolve? ref | continue
    unless anchor.rows.all (fun row => row.origins.any (fun o => o.occurrence == producer &&
        o.binding.database == snapshot.head.identity)) do continue
    let blocks ← cache.blocks.enclosing file ref.first ref.last
    let shortest := blocks.qsort fun (a,b) (c,d) => b-a < d-c || (b-a == d-c && a < c)
    let some (entry,_) := shortest[0]? | continue
    for (start,stop) in blocks do
      unless start == entry do continue
      let some block := cache.registry.resolve? ⟨.file file,start,stop⟩ | continue
      if block.rows.all (fun row => row.origins.any (fun o => owners.contains o.binding.owner)) then
        for row in block.rows do
          reusedSource := reusedSource.insert row.key
          if outside then crossing := crossing.insert row.key
  let mut usedBlocks : Std.HashSet Key := {}
  let mut consumedAlternatives : Std.HashSet Key := {}
  for ref in usedLines.toList.eraseDups do
    let some file := ref.file? | continue
    let blocks ← cache.blocks.enclosing file ref.first ref.last
    let shortest := blocks.qsort fun (a,b) (c,d) => b-a < d-c || (b-a == d-c && a < c)
    let some (first,last) := shortest[0]? | continue
    for (start,stop) in blocks do
      if start != first then continue
      let some alternative := cache.registry.resolve? ⟨.file file,start,stop⟩ | continue
      if alternative.rows.all (fun row => row.origins.any (fun o => owners.contains o.binding.owner)) then
        for row in alternative.rows do
          consumedAlternatives := consumedAlternatives.insert row.key
    let some block := cache.registry.resolve? ⟨.file file,first,last⟩ | continue
    if block.rows.all (fun row => row.origins.any (fun origin => owners.contains origin.binding.owner)) then
      for row in block.rows do
        unless visibleKeys.contains row.key do usedBlocks := usedBlocks.insert row.key
  let supported := compactRanges (supports.filterMap fun s =>
    if parents.contains (s.claim.database,s.claim.answer) && s.source.file?.isSome then some s.source else none)
  let allCited := rows.foldl (fun found row =>
    if row.origins.any (fun o => owners.contains o.binding.owner) &&
        covered (fileRow row.key) supported then found.insert row.key else found) ({} : Std.HashSet Key)
  let citedRemainder := allCited.diff visibleKeys
  let lexicalKeys := rows.foldl (fun found r =>
    if visibleKeys.contains r.key && !literals.isEmpty &&
        (QueryLiterals.identifiers r.code).any (fun name => literals.any (fun q => QueryLiterals.suffix q name)) then found.insert r.key
    else found) ({} : Std.HashSet Key)
  let dark := citations.filter fun r => !(visible.any fun v => (r.intersection? v).isSome)
  let mut unseenBlocks : Std.HashSet Key := {}
  let mut literalBlocks : Std.HashSet Key := {}
  let mut direct : Std.HashSet Key := {}
  for citation in dark do
    if let some witness := cache.registry.resolve? citation then
      for row in witness.rows do direct := direct.insert row.key
  let records := Records.prepare rows
  let visibleFiles := Std.HashSet.ofArray (visibleKeys.toArray.map (·.file))
  let mut queryBlocks : Std.HashSet Key := {}
  let mut namesByFile : Std.HashMap File (Std.HashSet String) := {}
  for doc in documents do
    unless parents.contains (snapshot.head.identity,doc.owner) do continue
    let some raw := doc.source | continue
    let .ok decoded := layout raw | continue
    for paragraph in decoded.text.splitOn "\n\n" do
      let citations := paragraphCitations paragraph visibleFiles.toArray
      for quote in Quotes.extract paragraph do
        let parts := quote.text.splitOn "::"
        unless parts.all (fun part => !part.isEmpty && part.toList.all QueryLiterals.nameChar) do continue
        let some symbol := parts.getLast? | continue
        for cited in citations do
          let some file := cited.file? | continue
          namesByFile := namesByFile.insert file ((namesByFile.getD file {}).insert symbol)
  let mut namedLines : Std.HashSet Key := {}
  for row in rows do
    let some names := namesByFile[row.key.file]? | continue
    if (row.code.toList.splitOnP (fun c => !QueryLiterals.nameChar c)).any (fun chars =>
        !chars.isEmpty && names.contains (String.ofList chars)) then namedLines := namedLines.insert row.key
  for block in records do
    let ids := block.indices
    let some first := ids.head? | continue
    let some last := ids.getLast? | continue
    let source : Range := ⟨.file rows[first].key.file,rows[first].key.line,rows[last].key.line⟩
    if visibleFiles.contains rows[first].key.file && !literals.isEmpty &&
        (QueryLiterals.identifiers rows[first].code).any (fun name => literals.any (fun q => QueryLiterals.suffix q name)) then
      for i in ids do
        queryBlocks := queryBlocks.insert rows[i].key
    let quoted := dark.any (fun r => source.contains r)
    let literal := ids.any fun i => lexicalKeys.contains rows[i].key
    if !quoted && !literal then continue
    for i in ids do
      if visibleKeys.contains rows[i].key then continue
      if quoted then unseenBlocks := unseenBlocks.insert rows[i].key
      if literal then literalBlocks := literalBlocks.insert rows[i].key
  let full := allCited.union consumedAlternatives |>.union namedLines |>.union queryBlocks
  let branches := [("cited", direct),("citedBlocks",unseenBlocks),("literalBlocks",literalBlocks),
    ("either",unseenBlocks.union literalBlocks),("directConsumerBlocks",usedBlocks),
    ("missingCitedRows",citedRemainder),("missingCitedRowsAndConsumerBlocks",citedRemainder.union usedBlocks),
    ("consumedSameEntry",consumedAlternatives.diff visibleKeys),("queryOptionBlocks",queryBlocks.diff visibleKeys),
    ("claimNamedLines",namedLines.diff visibleKeys),("allNamedAndSupported",full.diff visibleKeys),("standalone",full),
    ("rowsUsedFromDisplayedWork",reusedSource.diff visibleKeys),("standaloneWithObservedUses",full.union reusedSource),
    ("standaloneCrossingUses",full.union crossing)]
  -- Independently replay the production point lookups before opening the
  -- frozen labels. Both channels must return exactly the full-scan row keys.
  let fromPages := fun (hints : Array Range) => do
    let mut result : Std.HashSet Key := {}
    for hint in hints do
      let some file := hint.file? | continue
      for (lo,hi) in ← cache.blocks.enclosing file hint.first hint.last do
        for line in [lo:hi+1] do
          let key : Key := ⟨file,line⟩
          unless cache.registry.atoms.contains key do throw (IO.userError "source block has no original row")
          if !visibleKeys.contains key then result := result.insert key
    return result
  let citedPageRows ← fromPages dark
  let literalPageRows ← fromPages (lexicalKeys.toArray.map fileRow)
  unless citedPageRows == unseenBlocks && literalPageRows == literalBlocks do
    throw (IO.userError "prepared source block query differs from the independent complete scan")
  let mut packets : Array (String × Array StoredRow × String × Array Range) := #[]
  for (name,keys) in branches do
    let additions := rows.filter fun r => keys.contains r.key
    let appendix := if additions.isEmpty then "" else (Delivery.Part.mk additions "").render
    let credited := compactRanges ((sharedPresented appendix documents reads).map (·.row.source))
    packets := packets.push (name,additions,appendix,credited)
  -- Evaluate only after freezing all additions, including their wire framing.
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let #[topic] := topics.filter (fun t => t.getObjValD "topic" == result.getObjValD "topic") |
    throw (IO.userError "ambiguous frozen topic")
  let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  for binding in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
    reads := reads.push (← IO.ofExcept (binding.getObjValAs? Read "read"))
  let verified := presented body documents reads
  let actual := verified.ranges ++ (reads.filter (fun r => verified.coversBinding r.binding)).map (·.source)
  unless toJson (RequiredDelivery.assess frozen actual) == result.getObjValD "coverage" do throw (IO.userError "delivery differs")
  let report := packets.map fun (name,additions,appendix,credited) => Json.mkObj [
    ("channel",toJson name),("rows",toJson additions.size),("appendixBytes",toJson appendix.utf8ByteSize),
    ("verified",toJson (additions.filter (fun (r : StoredRow) => covered (fileRow r.key) credited)).size),
    ("sourceChars",toJson appendix.length),("sourceOnlyCoverage",toJson (RequiredDelivery.assess frozen credited)),
    ("combinedChars",toJson (body.length+appendix.length)),("coverage",toJson (RequiredDelivery.assess frozen (actual ++ credited)))]
  let missing := frozen.units.filter (fun u => !u.alternatives.any (covered · actual))
  let detail := missing.map fun u =>
    let fs := u.alternatives.filter (·.file?.isSome)
    Json.mkObj [("items",toJson u.names),("lines",toJson (fs.map fun r => Json.mkObj [
      ("first",toJson r.first),("last",toJson r.last),("consumedWitnesses",toJson (facts.filterMap fun fact => do
        let .consumed edge := fact | none
        let hits := edge.rows.filterMap (r.intersection? ·)
        guard (!hits.isEmpty)
        return Json.mkObj [("coordinates",toJson (hits.map (fun h => (h.first,h.last)))),
          ("kind",toJson edge.kind),("producerShown",toJson (consumers.contains edge.producer)),
          ("consumerShown",toJson (consumers.contains edge.consumer))])),
      ("nearestCitations",toJson ((citations.filter fun c =>
        c.subject == r.subject && (c.intersection? r).isSome).toList.eraseDups.map fun c => (c.first,c.last))),
      ("records",toJson (records.filterMap fun block => do
        let first ← block.indices.head?
        let last ← block.indices.getLast?
        let span : Range := ⟨.file rows[first].key.file,rows[first].key.line,rows[last].key.line⟩
        if span.subject == r.subject && (span.intersection? r).isSome then some (span.first,span.last) else none))]))]
  IO.FS.writeFile (.mk output) (Json.mkObj [("topic",result.getObjValD "topic"),("bodySha256",result.getObjValD "bodySha256"),
    ("actual",result.getObjValD "coverage"),("parents",toJson parents.size),("unseenCitations",toJson dark.toList.eraseDups.length),
    ("preparedBlocks",Json.mkObj [("root",toJson cache.metadata.blocks),("matchesFullScan",toJson true),
      ("citationRows",toJson citedPageRows.size),("literalRows",toJson literalPageRows.size)]),
    ("packets",toJson report),("missingDetail",toJson detail)]).pretty

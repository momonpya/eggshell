import benchmarks.Runner.RepeatedSourceRuns
import Eggshell.Retrieval.Synapses.SynapseLive
import Eggshell.Retrieval.ConsumerAliasRows

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction

namespace Eggshell.Research.EdgeSourceIntersection
open CanonicalSource

private abbrev Postings := Std.HashMap String (Std.HashSet Key)

private structure Edges where
  endpoints : Std.HashSet (String × String) := {}
  consumers : Std.HashSet Occurrence := {}
  producers : Std.HashSet Occurrence := {}
  inputFiles : Std.HashMap String (Std.HashSet File) := {}
  facts : Nat := 0

private def pairs (source : DB.PageMap.Snapshot) (docs : Array Document) (receipt : Json) :
    IO Edges := do
  let some graph ← Index.openShared? source | throw (IO.userError "missing checked graph")
  let mut submitted : Std.HashSet String := {}
  for entry in ← IO.ofExcept (receipt.getObjValAs? (Array Json) "offers") do
    let offer := entry.getObjValD "offer"
    if offer.getObjValD "kind" == toJson "consumption" then
      submitted := submitted.insert (← IO.ofExcept (offer.getObjValAs? String "evidence"))
  let mut work : Std.HashMap Occurrence (String × String) := {}
  for doc in docs do
    for occurrence in doc.occurrences do
      let record := (doc.work,doc.owner)
      if (work[occurrence]?).any (· != record) then throw (IO.userError "ambiguous occurrence")
      work := work.insert occurrence record
  let mut checked : Std.HashSet String := {}
  let files := Std.HashMap.ofList (docs.toList.map fun d => (d.owner,d.files))
  let mut result : Edges := {}
  for (occurrence,consumer) in work.toArray do
    let found ← graph.lookup (.consumer occurrence) 65536 ((← IO.monoMsNow)+30000)
    unless found.complete do throw (IO.userError "incomplete research lookup")
    for row in found.checked do
      unless submitted.contains row.identity do continue
      let .consumed edge := row.fact | throw (IO.userError "unbacked edge")
      unless edge.consumer == occurrence do throw (IO.userError "wrong edge direction")
      let some producer := work[edge.producer]? | throw (IO.userError "missing producer")
      checked := checked.insert row.identity
      result := {result with consumers := result.consumers.insert edge.consumer, producers := result.producers.insert edge.producer}
      if producer.1 == consumer.1 then continue
      result := {result with endpoints := result.endpoints.insert (producer.2,consumer.2)}
      if edge.kind == .path || edge.kind == .pathLine then
        let path := if edge.kind == .path then edge.term else
          ":".intercalate (edge.term.splitOn ":").dropLast
        let matchingFiles := (files.getD consumer.2 #[]).filter (·.relative == path)
        if let [f] := matchingFiles.toList.eraseDups then
          let prior := result.inputFiles.getD consumer.2 {}
          result := {result with inputFiles := result.inputFiles.insert consumer.2 (prior.insert f)}
  unless checked == submitted do throw (IO.userError "unresolved admitted facts")
  return {result with facts := checked.size}

private def packet (keys : Std.HashSet Key) (rows : Std.HashMap Key StoredRow)
    (docs : Array Document) (reads : Array Read) (delivered : Array Range)
    (frozen : RequiredDelivery.Frozen) : IO Json := do
  let mut allRows := #[]
  for key in keys do
    let some row := rows[key]? | throw (IO.userError "unknown original row")
    allRows := allRows.push row
  let part : Delivery.Part := {rows := orderFileRows allRows}
  let body := if part.rows.isEmpty then "" else part.render
  let seen := presented body docs reads
  let ranges := seen.ranges ++ (reads.filter (fun r => seen.coversBinding r.binding)).map (·.source)
  let seenKeys := Std.HashSet.ofArray (seen.ranges.filterMap fun r => do
    let f ← r.file?
    guard (r.first == r.last)
    return (⟨f,r.first⟩ : Key))
  unless keys.all seenKeys.contains do throw (IO.userError "rendered rows failed original-byte audit")
  return Json.mkObj [("rows",toJson keys.size),("chars",toJson body.length),
    ("bytes",toJson body.utf8ByteSize),("bodySha256",toJson (Sha256.hex body.toUTF8)),
    ("standalone",toJson (RequiredDelivery.assess frozen ranges)),
    ("includingActual",toJson (RequiredDelivery.assess frozen (delivered ++ ranges)))]

private def channelKeys (index : DB.PageMap.Snapshot) (occurrences : Std.HashSet Occurrence) :
    IO (Std.HashSet Key) := do
  let mut keys := {}
  for occurrence in occurrences do
    let stem := Index.contentKey occurrence
    keys ← index.foldRange ⟨stem ++ ":",stem ++ ";"⟩ (fun found (_,value) => do
      let some bytes := value | throw (IO.userError "missing source posting")
      let page ← Index.decode (α := ConsumerAliasRows.RowPage) bytes
      return page.offsets.foldl (fun acc o => acc.insert ⟨page.file,ConsumerAliasRows.lineAt page.page o⟩) found) keys
  return keys

def audit (source : DB.PageMap.Snapshot) (receipt : Json) (docs : Array Document)
    (registry : Registry) (reads : Array Read) (actual : Array Range)
    (frozen : RequiredDelivery.Frozen) (workspace : FilePath)
    (middleCohort : Option (Array RequiredDelivery.Frozen) := none)
    (operationChannel : Option ConsumerAliasRows.Channel := none) : IO Json := do
  let graph ← pairs source docs receipt
  let edges := graph.endpoints
  let mut recorded : Postings := {}
  let mut rows := {}
  for row in registry.store do
    let admitted := row.origins.filter (fun origin => origin.binding.database == source.head.identity)
    let some original := admitted[0]? | throw (IO.userError "missing canonical provenance")
    rows := rows.insert row.key {row with origins := #[original]}
    for origin in admitted do
      let owner := origin.binding.owner
      recorded := recorded.insert owner ((recorded.getD owner {}).insert row.key)
  if let some channel := operationChannel then
    let some index ← ConsumerAliasRows.openAt? source channel | throw (IO.userError "missing operation sites")
    let active ← channelKeys index graph.consumers
    let upstream ← channelKeys index graph.producers
    let all ← channelKeys index (Std.HashSet.ofArray (docs.flatMap (·.occurrences)))
    let assess := fun keys => packet keys rows docs reads actual frozen
    let report := Json.mkObj [("consumers",toJson graph.consumers.size),("active",← assess active),
      ("eitherEndpoint",← assess (upstream.union active)),("all",← assess all)]
    if channel == .operationUse then
      let some base ← ConsumerAliasRows.openAt? source .operation | throw (IO.userError "missing direct sites")
      let direct ← channelKeys base graph.consumers
      return report.setObjVal! "oneHopOnly" (← assess (active.filter (!direct.contains ·)))
    return report
  let (aliases,skipped) ← RepeatedSourceRuns.rowPostings source.head.identity docs registry workspace
  let augmented := aliases.fold (fun (table : Postings) work keys =>
    table.insert work ((table.getD work {}).union keys)) recorded
  let common := fun (table : Postings) => edges.fold (fun (all : Std.HashSet Key) (producer,consumer) =>
    all.union ((table.getD producer {}).inter (table.getD consumer {}))) {}
  let allConsumers := edges.fold (fun (all : Std.HashSet Key) (_,consumer) => all.union (augmented.getD consumer {})) {}
  let indexedConsumers := edges.fold (fun (all : Std.HashSet Key) (_,consumer) => all.union (recorded.getD consumer {})) {}
  let aliasDelta := allConsumers.filter (!indexedConsumers.contains ·)
  let inputRows := graph.inputFiles.fold (fun (all : Std.HashSet Key) consumer files =>
    all.union ((augmented.getD consumer {}).filter (fun k => files.contains k.file))) {}
  let pairRows := common augmented
  let shown := compactRanges actual
  let unseen := fun (keys : Std.HashSet Key) =>
    keys.filter fun key => !covered ⟨.file key.file,key.line,key.line⟩ shown
  let evaluate := fun ks => packet ks rows docs reads actual frozen
  if let some cohort := middleCohort then
    let some index ← ConsumerAliasRows.openAt? source .middle | throw (IO.userError "missing middle index")
    let witnessed ← channelKeys index graph.consumers
    let mut literalChars := 0
    for key in inputRows do
      let some row := rows[key]? | throw (IO.userError "missing file operand row")
      literalChars := literalChars+row.code.length+1
    -- Diagnostic after real delivery: one identical original packet for every
    -- inquiry, constructed with the frozen labels from the entire cohort.
    let mut oracle : Std.HashSet Key := {}
    for question in cohort do
      for unit in question.units do
        let mut matched := false
        for ref in unit.alternatives do
          let some file := ref.file? | continue
          let some block := registry.resolve? ref | continue
          if block.rows.isEmpty then continue
          for row in block.rows do
            unless row.key.file == file && rows.contains row.key do throw (IO.userError "foreign oracle row")
            oracle := oracle.insert row.key
          matched := true
          break
        unless matched do throw (IO.userError "unrepresented frozen file alternative")
    return Json.mkObj [("facts",toJson graph.facts),("consumers",toJson graph.consumers.size),
      ("middleRows",← evaluate witnessed),("middleOutsideBody",← evaluate (unseen witnessed)),
      ("allFileOperandRows",← evaluate inputRows),("fileOperandLiteralCharsWithLF",toJson literalChars),
      ("oracleUsingAllQuestions",← evaluate oracle)]
  return Json.mkObj [("facts",toJson graph.facts),("pairs",toJson edges.size),("unavailableDependencyOwners",toJson skipped),
    ("indexedPairRows",← evaluate (common recorded)),("aliasedPairRows",← evaluate pairRows),
    ("unshownPairRows",← evaluate (unseen pairRows)),("aliasedConsumerRows",← evaluate allConsumers),
    ("indexedConsumerRows",← evaluate indexedConsumers),("consumerAliasDelta",← evaluate aliasDelta),
    ("consumersWithFileArgument",toJson graph.inputFiles.size),("fileArgumentRows",← evaluate inputRows),
    ("unshownFileArgumentRows",← evaluate (unseen inputRows))]

end Eggshell.Research.EdgeSourceIntersection

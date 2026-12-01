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
  let citations := supports.filterMap fun s => if claims.contains s.claim && s.source.file?.isSome then some s.source else none
  let rows := cache.registry.store
  let literals := QueryLiterals.query prompt
  let visibleKeys := rows.foldl (fun found r => if covered (fileRow r.key) visible then found.insert r.key else found)
    ({} : Std.HashSet Key)
  let lexicalKeys := rows.foldl (fun found r =>
    if visibleKeys.contains r.key && !literals.isEmpty &&
        (QueryLiterals.identifiers r.code).any (fun name => literals.any (fun q => QueryLiterals.suffix q name)) then found.insert r.key
    else found) ({} : Std.HashSet Key)
  let mut nominated : Std.HashSet Key := {}
  let mut claimRecords := 0
  let mut literalRecords := 0
  for block in Records.prepare rows do
    let ids := block.indices
    let some first := ids.head? | continue
    let some last := ids.getLast? | continue
    let source : Range := ⟨.file rows[first].key.file,rows[first].key.line,rows[last].key.line⟩
    let quoted := citations.any fun r => r.subject == source.subject && source.first ≤ r.first && r.last ≤ source.last
    let literal := ids.any fun i => lexicalKeys.contains rows[i].key
    if !quoted && !literal then continue
    if quoted then claimRecords := claimRecords + 1
    if literal then literalRecords := literalRecords + 1
    for i in ids do
      if !visibleKeys.contains rows[i].key then nominated := nominated.insert rows[i].key
  let additions := rows.filter fun r => nominated.contains r.key
  let appendix := if additions.isEmpty then "" else (Delivery.Part.mk additions "").render
  let signed := sharedPresented appendix documents reads
  let credited := compactRanges (signed.map (·.row.source))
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
  IO.FS.writeFile (.mk output) (Json.mkObj [("topic",result.getObjValD "topic"),("bodySha256",result.getObjValD "bodySha256"),
    ("claimRecords",toJson claimRecords),("literalRecords",toJson literalRecords),("nominatedOriginalRows",toJson additions.size),
    ("verifiedRows",toJson (additions.filter (fun r => covered (fileRow r.key) credited)).size),
    ("appendixBytes",toJson appendix.utf8ByteSize),("combinedChars",toJson (body.length+appendix.length)),
    ("actual",result.getObjValD "coverage"),("offlineWithVerifiedAppendix",toJson (RequiredDelivery.assess frozen (actual ++ credited)))]).pretty

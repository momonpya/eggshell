import tools.research.ForwardEvidence
import Eggshell.ObservationContext
import Eggshell.SearchRank
import Lean.Data.Json.Parser
import tools.research.OriginalEvidence

open Lean Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction
open Eggshell.Research.ForwardEvidence

private def check (p : Bool) (why : String) : IO Unit :=
  unless p do throw (IO.userError why)

/-- Independent nested-loop oracle over the original facts, including
duplicate edges, independently of index layout and join direction. -/
private def scan (db : String) (facts : Array Fact) (sources : Array Range)
    (claim : Claim) : Std.HashSet Range := Id.run do
  let mut answer := {}
  for item in facts do
    let .supports support := item | continue
    if !support.valid || support.claim != claim || claim.database != db ||
        support.read.binding.database != db then continue
    for fact in facts do
      let .consumed edge := fact | continue
      if edge.valid && edge.consumer == support.read.occurrence &&
          edge.rows.any sources.contains then
        answer := answer.insert support.source
  return answer

private def archived (path : String) : IO Unit := do
  let facts ← IO.ofExcept (fromJson? (α := Array Fact) (← IO.ofExcept (Json.parse (← IO.FS.readFile path))))
  let claims := (facts.filterMap fun | .supports s => some s.claim | _ => none).toList.eraseDups
  let sources := (facts.flatMap fun | .consumed e => e.rows | _ => #[]).toList.eraseDups
  check (!claims.isEmpty && !sources.isEmpty) "empty archive domain"
  let mut positive := 0
  let mut checked := 0
  for claim in claims do
    let index := (Index.mk claim.database {} {}).extend facts.toList
    let half := facts.size / 2
    let incremental := (Index.mk claim.database {} {}).extend (facts.toList.take half)
      |>.extend (facts.toList.drop half) |>.extend facts.toList
    for focus in #[(#[] : Array Range), sources.toArray] ++ sources.toArray.map (#[·]) do
      let expected := scan claim.database facts focus claim
      let actual := index.targets focus claim
      check (actual == expected && incremental.targets focus claim == expected) "archive mismatch"
      if !actual.isEmpty then positive := positive + 1
      checked := checked + 1
  IO.println s!"archive claims={claims.length} sourceRanges={sources.length} lookups={checked} positive={positive}"

private def db := String.ofList (List.replicate 64 'a')
private def event (name : String) : Occurrence := ⟨"session","turn",name⟩
private def doc (name input raw : String) : Document :=
  ⟨name, name, some ("inspect\n" ++ input), some raw, true, #[event name], #[]⟩

/-- The producer and both calls use the same native extraction as publication.
Questions can see only producer row text. Neither result literal occurs in a
question. Both results are supported by the very same historical claim. -/
private def paired : IO Unit := do
  let board := doc "directory" "{}" "firmware rollout /case/R17\nsensor calibration /case/S23"
  let first := doc "lookup-1" (Json.mkObj [("key", toJson "/case/R17")]).compress
    "result ALPHA_READY\nsecondary noise"
  let second := doc "lookup-2" (Json.mkObj [("key", toJson "/case/S23")]).compress
    "result BRAVO_PENDING\nsecondary noise"
  let conclusion : Document := ⟨"report","summary",none,
    some "The outputs were `result ALPHA_READY` and `result BRAVO_PENDING`.",false,#[],#[]⟩
  let mut trace : Trace := {}
  let mut locations := {}
  let mut quotations := #[]
  let mut boardRows := #[]
  let mut ordinal := 0
  for item in #[board, first, second] do
    let (input,format) ← IO.ofExcept (invocationData (item.workText.getD ""))
    trace ← IO.ofExcept (trace.start (event item.owner) ordinal input format)
    trace ← IO.ofExcept (trace.finish (event item.owner) (ordinal+1) (item.source.getD "") .text)
    let located := ObservationContext.locate db item trace
    locations := locations.insert (event item.owner) (located.flatMap (·.rows))
    let some catalogue := ObservationContext.recorded db item | throw (IO.userError "catalogue missing")
    quotations := quotations ++ catalogue.quotations
    if item.owner == board.owner then boardRows := catalogue.located
    ordinal := ordinal+2
  let graph ← IO.ofExcept (ObservationContext.addQuotedAnswer db conclusion quotations
    (← IO.ofExcept (trace.locate locations)).graph)
  let facts := graph.snapshot
  let claims := (facts.filterMap fun | .supports s => some s.claim | _ => none).toList.eraseDups
  let [claim] := claims | throw (IO.userError "one shared historical claim expected")
  let initial := (Index.mk db {} {}).extend facts.toList
  let docs := boardRows.toList.map fun row => SearchRank.terms row.text
  let queries := [("Check rollout firmware",first,"result ALPHA_READY"),
    ("Check sensor calibration",second,"result BRAVO_PENDING")]
  for (question, expectedDoc, expectedRow) in queries do
    let ranks := SearchRank.rankDocuments question docs (fun term => docs.countP (·.contains term)) false
    let [winner] := ranks | throw (IO.userError "unique producer row required")
    let some row := boardRows[winner]? | throw (IO.userError "invalid producer rank")
    let targets := initial.targets #[row.read.source] claim
    let some cat := ObservationContext.recorded db expectedDoc | throw (IO.userError "missing outcome")
    let some expected := cat.located.find? (·.text == expectedRow ++ "\n") | throw (IO.userError "missing original")
    check (targets.size == 1 && targets.contains expected.read.source &&
      targets == scan db facts #[row.read.source] claim) "question did not distinguish the cited original"
    check ((initial.targets #[row.read.source] {claim with database := "different"}).isEmpty)
      "foreign claim escaped scope"
    check ((initial.targets #[{row.read.source with first := row.read.source.first + 1}] claim).isEmpty)
      "unindexed range acquired support"
  IO.println "paired questions: 2/2 selected the exact cited result; foreign claim and changed interval rejected"

private structure FrozenTopic where
  topic : Nat
  required : Array Eggshell.Research.OriginalEvidence.Reference
  deriving FromJson

private structure SeedCommand where
  id : String
  command : String
  deriving FromJson

private structure CitationInput where
  answer : String
  answerSha256 : String
  files : Array File
  topics : Array FrozenTopic
  commands : Array SeedCommand
  deriving FromJson

/-- Literal reuse and literal file-read plans are observable opportunities.
Neither a shared identifier nor a planned read proves actual tool dependence. -/
private structure CommandHints where
  id : String
  spellings : Std.HashSet String
  plan : Option (Array Range)

private def commandHints (files : Array File) (cmd : SeedCommand) : CommandHints :=
  ⟨cmd.id, .ofList ((terms cmd.command).toList.map (·.text)), (readPlans cmd.command files).toOption⟩

private def commandMatches (commands : Array CommandHints) (wanted : Range) (snippet : String) :=
  let spellings := (terms snippet).map (·.text)
  commands.filterMap fun cmd => Id.run do
    let shared := spellings.filter cmd.spellings.contains
    let overlaps := (cmd.plan.getD #[]).filterMap (·.intersection? wanted)
    if shared.isEmpty && overlaps.isEmpty then return none
    return some (Json.mkObj [("id", toJson cmd.id), ("terms", toJson shared),
      ("plannedOverlap", toJson (overlaps.map fun r => (r.first, r.last)))])

/-- Optimistically admit every declared coordinate in the original answer.
This tests a necessary condition for the coordinate route without assuming
a retrieval rank, byte budget, owner admission or the existence of a join. -/
private def citationReach (path workspace : String) : IO Unit := do
  let input ← IO.ofExcept (fromJson? (α := CitationInput) (← IO.ofExcept (Json.parse (← IO.FS.readFile path))))
  check (Sha256.hex input.answer.toUTF8 == input.answerSha256) "incomplete or different historical answer"
  check (!input.commands.isEmpty && (input.commands.map (·.id)).toList.Nodup)
    "command trace must contain unique occurrences"
  let commands := input.commands.map (commandHints input.files)
  let paragraphs := (← IO.ofExcept (layout input.answer)).text.splitOn "\n\n"
  let citations := paragraphs.toArray.flatMap (paragraphCitations · input.files)
  let quotes := (paragraphs.flatMap fun text => (Quotes.extract text).toList.map (·.text)).eraseDups
  let mut images : Std.HashMap File (Array String) := {}
  for topic in input.topics do
    let mut reached := #[]
    let mut partialRows := #[]
    let mut words := #[]
    for ref in topic.required do
      let [file] := (input.files.filter (·.relative == ref.path)).toList
        | throw (IO.userError "missing or ambiguous source fingerprint")
      let wanted : Range := ⟨.file file,ref.first,ref.last⟩
      check wanted.valid "invalid frozen range"
      if covered wanted citations then reached := reached.push ref.name
      else if citations.any (fun span => (span.intersection? wanted).isSome) then
        partialRows := partialRows.push ref.name
      let lines ← match images[file]? with
        | some known => pure known
        | none => do
          let image ← Eggshell.Research.OriginalEvidence.load (.mk workspace) file
          pure ((image.text.splitOn "\n").toArray)
      images := images.insert file lines
      check (ref.last ≤ lines.size) "frozen range is outside original file"
      let snippet := "\n".intercalate (lines.extract (ref.first-1) ref.last).toList
      let hits := quotes.filter (fun literal => !literal.isEmpty && snippet.contains literal)
      words := words.push (Json.mkObj [("name",toJson ref.name),("literals",toJson hits),
        ("commands",Json.arr (commandMatches commands wanted snippet))])
    IO.println (Json.mkObj [("topic",toJson topic.topic),("required",toJson topic.required.size),
      ("coveredByCitations",toJson reached),("partial",toJson partialRows),
      ("commandsAudited",toJson commands.size),
      ("recognizedPlans",toJson (commands.filter (·.plan.isSome)).size),
      ("rangeHints",Json.arr words)]).compress

def main (args : List String) : IO Unit := do
  match args with
  | ["--citation-reach",input,workspace] => citationReach input workspace
  | paths =>
    paired
    for path in paths do archived path

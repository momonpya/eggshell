module
public import Eggshell.Worker
public import Eggshell.SearchRank
import Eggshell.ContractAudit
@[expose] public section
open Lean Eggshell Eggshell.Plugin

def requireIncremental (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

/-- The former full frequency rebuild and linear owner-membership check. -/
def rebuildExtension (corpus : Matcher.Corpus) (graph : WorkGraph) : Matcher.Corpus :=
  let unseen := graph.outcomes.filter fun edge => corpus.candidates.all fun candidate =>
    candidate.edge.relation != edge.relation
  Matcher.Corpus.fromCandidates (corpus.candidates ++ unseen.filterMap
    (Matcher.Corpus.compileCandidate LogicalText.logicalNormalizer))
    (corpus.subworks ++ graph.subworks) (corpus.parents ++ graph.all)

/-- Frozen pre-optimization lexical implementation, including Float order,
zero-score filtering and stable index tie breaking. -/
def legacyLexical (query : String) (candidates : List String) (anchors := false) : List Nat := Id.run do
  let wanted := (SearchRank.terms query).filter fun term => !anchors || SearchRank.anchor term
  let documents := candidates.map SearchRank.terms
  let mut scores := []
  for (document, index) in documents.zipIdx do
    let score := wanted.foldl (fun total term =>
      if document.contains term then
        let count := (documents.filter (·.contains term)).length
        total + SearchRank.log1p (documents.length.toFloat / count.toFloat)
      else total) (0 : Float)
    if score > 0 then scores := scores ++ [(score, index)]
  return (scores.mergeSort SearchRank.scoreOrder).map (·.2)

def legacyFused (rankings : List (List Nat)) : List Nat :=
  let ids := rankings.flatten.eraseDups
  let scores := ids.map fun id =>
    (rankings.foldl (fun score ranking => match ranking.zipIdx.find? (·.1 == id) with
      | some (_, rank) => score + 1 / (61 + rank).toFloat
      | none => score) (0 : Float), id)
  (scores.mergeSort SearchRank.scoreOrder).map (·.2)

def observation (n : Nat) : ToolEvent := {
  name := "read_file", useId := s!"operation-{n}",
  input := (Json.mkObj [("path", .str s!"src/clock-{n % 3}.c")]).compress,
  response := s!"clock beta observation {n}; path src/clock-{n % 3}.c; 時計 café" }

def stage (tools : List ToolEvent) : Except String (List Value) :=
  stagedGraphValues {
    sessionId := "incremental", turnId := "turn", cwd := "/workspace",
    prompt := "Inspect independent clock implementations", profile := "work", semanticMatcher := none,
    read := [], write := none, handoffChars := 16000, projection := .automatic, tools }

def compareCorpus (actual expected : Matcher.Corpus) (values : List Value) : IO Unit := do
  requireIncremental (actual.population == expected.population &&
    actual.candidates.map (·.edge.relation) == expected.candidates.map (·.edge.relation) &&
    actual.subworks == expected.subworks &&
    actual.parents.map (·.relation) == expected.parents.map (·.relation))
    "incremental corpus changed the candidate universe, order or All boundary"
  let keys := (actual.candidates.flatMap (·.termKeys) ++ ["unseen-token", "rg", "", "時計"]).eraseDups
  for key in keys do
    requireIncremental (actual.frequencies.getD key 0 == expected.frequencies.getD key 0 &&
      actual.unitWeight key == expected.unitWeight key) "incremental statistics changed a weight"
  for query in [canonicalToolWork (observation 0), canonicalToolWork (observation 2)] do
    let graph := WorkGraph.fromValues values
    let run := fun corpus => (Matcher.discoverIn? LogicalText.logicalNormalizer (.text query)
      values [] graph corpus query none {} true true (SourceBoundary.policy "/workspace" query true)).bind
        (renderAutomatic [] 16000 query [] true true)
    requireIncremental (toJson (run actual) == toJson (run expected))
      "delta update changed saturation, handoff bytes, completion or delivery keys"

def main : IO UInt32 := do
  let normalizer := LogicalText.logicalNormalizer
  let initial ← IO.ofExcept (stage ((List.range 3).map observation))
  let mut values := initial
  let mut actual := Matcher.Corpus.build normalizer (WorkGraph.fromValues initial)
  let mut expected := actual
  for n in [3:9] do
    -- Each delta replays an existing owner and adds one new owner. Neither
    -- replay nor a changed response at the same path may corrupt statistics.
    let delta ← IO.ofExcept (stage [observation 0, observation n])
    let graph := WorkGraph.fromValues delta
    let oldPopulation := actual.population
    let oldAbsentWeight := actual.unitWeight "never-recorded-symbol"
    actual := actual.extend normalizer graph
    expected := rebuildExtension expected graph
    values := (values ++ delta).eraseDups
    requireIncremental (actual.population == oldPopulation + 1 &&
      actual.unitWeight "never-recorded-symbol" == oldAbsentWeight + 1)
      "new documents left a stale global population or stale query weight"
    compareCorpus actual expected values
  let replayGraph := WorkGraph.fromValues values
  let replay := actual.extend normalizer replayGraph
  compareCorpus replay (rebuildExtension actual replayGraph) values
  requireIncremental (replay.population == actual.population) "replay double-counted document frequency"
  IO.println "PASS incremental frequencies, cached population, exact owner lookup, replay and global weight changes"
  IO.println "PASS complete handoff equivalence to full rebuild after every delta"

  let documents := (List.range 24).map fun n =>
    if n % 4 == 0 then "clock beta src/clock.c" else
    if n % 4 == 1 then "alpha beta 時計 café" else
    if n % 4 == 2 then "clock src/clock.c 123 beta" else "unrelated namespace"
  for candidateSet in [[], [""], documents, documents.reverse, ["same", "same", "same"]] do
    for query in ["", "clock", "clock beta", "src/clock.c", "clock clock beta", "時計 café", "absent", "same"] do
      let pair := SearchRank.lexicalPair query candidateSet
      requireIncremental (pair.1 == legacyLexical query candidateSet &&
        pair.2 == legacyLexical query candidateSet true)
        "cached lexical ranking changed Float evaluation or tie order"
  IO.println "PASS both lexical lanes: 80 complete ranking comparisons with the prior implementation"
  let lanes := [[], [0], [4, 4, 2, 9, 2], [9, 2, 4, 4, 4, 0], List.range 128,
    (List.range 128).reverse, [10000, 30000, 2]]
  for left in lanes do
    for right in lanes do
      let rankings := [left, [], right, left]
      requireIncremental (SearchRank.fused rankings == legacyFused rankings)
        "inverse rank index changed fusion, duplicates, lane order or ties"
  IO.println "PASS reciprocal-rank fusion: 49 complete ranking comparisons with duplicate and sparse IDs"
  pure 0

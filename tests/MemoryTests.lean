module

public import Eggshell.Handoff
public import Eggshell.ResidentCache
public import tests.ResourceGuard
public meta import Lean

@[expose] public section
open Eggshell Eggshell.Plugin Lean

run_meta do
  for contract in #[``ValueHash.bytesHash_reference, ``ValueHash.value_reference,
      ``OccurrenceWindow.T.push_exact, ``OccurrenceWindow.T.empty_feed_work,
      ``ContextIndex.scanWindows_lookup, ``ContextIndex.freezeWindows_lookup,
      ``ContextIndex.scanWindows_retained_occurrences, ``ContextIndex.scanWindows_key_count,
      ``Matcher.ContextSummary.consume_exact, ``Matcher.ContextSummary.fold_bucket_bound,
      ``Matcher.ContextSummary.fold_key_count, ``Matcher.reverseContext_corpus_exact,
      ``LogicalText.foldUnits_exact, ``ContextIndex.quotas_exact,
      ``ContextIndex.scan_bounded, ``ContextIndex.scan_lookup,
      ``ContextIndex.scan_query_keys, ``ContextIndex.scan_retained_occurrences,
      ``ContextIndex.scan_key_count, ``Matcher.contextFromText_exact,
      ``ContextIndex.matches_exact, ``ContextIndex.matches_bounded,
      ``SplitFold.fold_exact, ``Matcher.intersectingSourceParts_exact,
      ``ValueJson.bytesFold_map, ``ValueJson.fold_map, ``ValueJson.encode_exact,
      ``ValueHash.references_reference, ``ResidentCache.retained_within_budget,
      ``ResidentCache.oversized_not_retained, ``ResidentCache.hit_is_exact,
      ``ResidentCache.replacement_drops_old_generation,
      ``LogicalText.dropEndWhile_exact, ``LogicalText.canonicalAsciiCompound_exact,
      ``LogicalText.logicalNormalizer_exact, ``LogicalText.build_exact,
      ``LogicalText.build_unitTexts, ``Matcher.termKeys_exact, ``Matcher.Corpus.frequencies_exact,
      ``TestResources.isolation_has_memory_limit] do
    for dependency in ← Lean.collectAxioms contract do
      unless #[``propext, ``Quot.sound, ``Classical.choice].contains dependency do
        throwError "{contract} depends on unapproved axiom {dependency}"

def checkMemory (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

/-- The production folds are checked against their allocation-heavy mathematical
specifications on bounded fixtures. No retired storage encoder participates. -/
def checkKey (value : Value) : IO Unit := do
  let reference := ValueHash.reference value
  checkMemory (ValueHash.value value == reference) "streaming key differs from its reference equations"
  checkMemory (valueKey value == "v" ++ toString reference) "plugin display key uses another hash"
  let encoded := String.join (ValueJson.fold (fun chunks text => chunks ++ [text]) value [])
  checkMemory (ValueJson.encode value == encoded) "streaming JSON differs from its fold specification"

/-- Kept in the test only: the previous character-list pipeline. Small inputs
check offsets and normalized units independently of the new fused emitter. -/
def legacyNormalizer (text : String) : List LogicalText.Piece := Id.run do
  let mut pieces : Array LogicalText.Piece := #[]
  let mut word := ""
  let mut wordStart := 0
  let mut wordBytes := 0
  let mut offset := 0
  for character in text.toList do
    let original := String.singleton character
    let bytes := original.toUTF8.size
    if LogicalText.asciiCompoundCharacter character then
      if word.isEmpty then wordStart := offset
      word := word ++ original.toLower
      wordBytes := wordBytes + bytes
    else
      if !word.isEmpty then
        pieces := pieces.push {
          text := LogicalText.canonicalAsciiCompound word
          source := {start := wordStart, stop := wordStart + wordBytes}}
        word := ""
        wordBytes := 0
      pieces := pieces.push {
        text := if character.val < 128 || character.isWhitespace then " " else original.toLower
        source := {start := offset, stop := offset + bytes}}
    offset := offset + bytes
  if !word.isEmpty then
    pieces := pieces.push {
      text := LogicalText.canonicalAsciiCompound word
      source := {start := wordStart, stop := wordStart + wordBytes}}
  return pieces.toList

def checkNormalizer (text : String) : IO Unit := do
  checkMemory (decide (LogicalText.logicalNormalizer text = legacyNormalizer text))
    "normalizer changed pieces or source byte offsets"
  checkMemory (decide (LogicalText.logical text =
    LogicalText.build (LogicalText.Normalizer.ofFunction legacyNormalizer) text))
    "fused normalization changed logical units"
  let texts := [text, "same word word ./clock.c..."]
  checkMemory (Matcher.termKeys LogicalText.logicalNormalizer texts ==
    hashDistinct (texts.flatMap fun text => (LogicalText.logical text).units.map (·.text)))
    "streamed document terms changed frequencies"
  checkMemory (decide (LogicalText.foldUnits LogicalText.logicalNormalizer text
      (fun units unit => units ++ [unit]) [] = (LogicalText.logical text).units))
    "unit stream changed normalized units or source/logical positions"

def checkContext (queryText target : String) : IO Unit := do
  let normalize := LogicalText.logicalNormalizer
  let query := Matcher.compile normalize queryText
  let previous := Matcher.compile normalize target
  for zeroWeights in [false, true] do
    let weights := query.logical.units.zipIdx |>.map (fun (_, i) => if zeroWeights then 0 else i % 3)
    for native in [false, true] do
      let reference := do
        let coverage ← Matcher.surfaceContextCover query previous weights 4
        pure (Matcher.ContextAlignment.ofCoverage coverage
          (Matcher.materializeContext previous.logical coverage.targetSpans native))
      let actual := Matcher.contextFromText normalize query weights target native
      checkMemory (decide (actual = reference))
        s!"streamed context changed grounding or exact projected source: {queryText}"

/-- Increase unrelated vocabulary within a small host-safe fixture. The
assertion concerns the actual retained map, not just elapsed time or success. -/
def checkContextRetention : IO Unit := do
  let query := LogicalText.logical "clock clock beta"
  for count in [0, 32, 256, 2048] do
    let target := "clock beta clock\n" ++
      String.join ((List.range count).map (fun i => s!"unrelated{i}\n")) ++ "clock\n"
    checkMemory (target.toUTF8.size ≤ 65536) "retention fixture exceeded host-safe size"
    let index := ContextIndex.freezeWindows (ContextIndex.scanWindows LogicalText.logicalNormalizer query.units target)
    checkMemory (index.size == 2 && ContextIndex.retainedOccurrences index == 3)
      "unrelated target vocabulary increased the retained occurrence map"
    let clocks := index.getD "clock" []
    checkMemory ((clocks.head?.map (·.source.start)) == some (target.toUTF8.size - 6))
      "bounded occurrence window lost the last matching source position"

def checkOccurrenceWindows : IO Unit := do
  for capacity in [0, 1, 2, 3, 17, 256] do
    let mut window : OccurrenceWindow.T Nat capacity := {}
    let mut reference : List Nat := []
    let mut maintenance := 0
    for n in [0:4096] do
      maintenance := maintenance + window.work
      window := window.push n
      reference := (n :: reference).take capacity
      checkMemory (window.items == reference) "queue changed last-occurrence ordering"
      checkMemory (window.size ≤ capacity) "queue exceeded its dependent capacity"
      checkMemory (maintenance + window.front.length ≤ 2 * (n + 1))
        "queue maintenance exceeded its amortized bound"

def checkReverseContext : IO Unit := do
  let normalizer := LogicalText.logicalNormalizer
  let corpus := Matcher.Corpus.fromCandidates [] [] []
  for outcome in ["", " ", "clock", "clock clock beta", "123 rg x", "日本語 café", "./a.c...",
      String.join (List.replicate 2048 "clock beta\n")] do
    checkMemory (outcome.utf8ByteSize ≤ 65536) "reverse context fixture exceeded host-safe size"
    let query := Matcher.compile normalizer outcome
    for text in ["", " ", "clock", "clock beta clock", "123 rg x", "日本語 café", "./a.c...", "absent"] do
      let evidence := Matcher.compile normalizer text
      for zero in [false, true] do
        let weight := fun unit : LogicalText.Unit => if zero then 0 else corpus.unitWeight unit.text
        let reference := (Matcher.surfaceContextCover query evidence (query.logical.units.map weight) 1).map
          (fun coverage => Matcher.ContextAlignment.ofCoverage coverage none true)
        checkMemory (decide (Matcher.reverseContext normalizer weight outcome evidence = reference))
          "reverse streaming changed the legacy visibility/grounding decision"
        let summary := LogicalText.foldUnits normalizer outcome
          (fun state unit => Matcher.ContextSummary.step state unit (weight unit))
          ({remaining := evidence.surface} : Matcher.ContextSummary)
        checkMemory (summary.remaining.size == evidence.surface.size)
          "reverse context accumulated Outcome vocabulary"
        for key in summary.remaining.keys do
          checkMemory ((summary.remaining.getD key []).length ≤ (evidence.surface.getD key []).length)
            "reverse context accumulated Outcome occurrences"

def main : IO UInt32 := do
  try
    checkKey (.atom ByteArray.empty)
    for byte in [0:256] do checkKey (.atom (ByteArray.empty.push byte.toUInt8))
    let bytes := ByteArray.mk ((List.range 4096).toArray.map (fun i => (i * 37 + 19).toUInt8))
    checkKey (.atom bytes)
    for operator in Operator.allValues do
      checkKey (.apply operator .nil)
      checkKey (.apply operator (.semantic (.text "日本語 café\n")
        (.exact (.atom bytes) (.semantic (.apply .receipt (.exact (.text "origin") .nil)) .nil))))
    for text in ["", "./", "...", "./dir/FILE.lean...", " 日本語\t café 👩🏽‍💻\nA.B! ",
        "rg -n 'CLOCK.*' ./clock.c", String.ofList (List.replicate 4096 ' '),
        String.ofList (List.replicate 4096 'x')] do
      checkNormalizer text
    let targets := ["", "clock\nold clock\nnew clock\n", "alpha alpha alpha\nbeta alpha",
      "./clock.c...\n日本語 café 👩🏽‍💻\n", "{\"output\":\"clock\\nlate clock\\nbeta\"}",
      String.join (List.replicate 256 "clock beta clock\n")]
    for query in ["", "clock", "clock clock clock", "beta alpha", "日本語", "./clock.c café", "absent"] do
      for target in targets do checkContext query target
    checkContextRetention
    checkOccurrenceWindows
    checkReverseContext
    for source in ["", "aba", "ababacabac", "\n\nclock\n", "日本語日本語", "one\\ntwo\\n",
        String.join (List.replicate 256 "unrelated line\n")] do
      for separator in ["", "aba", "\n", "\\n", "日本"] do
        checkMemory (SplitFold.fold source separator (fun parts part => parts ++ [part]) [] ==
          source.splitOn separator) "streamed source split changed part order or empty parts"
    for limit in [0, 1, 1073741824, 1073741825] do
      checkMemory (TestResources.isolated limit 0 [7] 7 ==
        (0 < limit && limit ≤ 1073741824)) "test memory isolation boundary"
      checkMemory (!TestResources.isolated limit 1 [7] 7 &&
        !TestResources.isolated limit 0 [7, 8] 7) "shared/swap-backed test scope admitted"
    for budget in [0, 1, 128] do
      for charge in [0, 1, 127, 128, 129] do
        let cache := ResidentCache.replace budget "current" "content" charge
        checkMemory (ResidentCache.lookup cache "old" == none) "stale generation hit"
        checkMemory (ResidentCache.lookup cache "current" ==
          (if charge ≤ budget then some "content" else none)) "retention boundary changed"
    let mut cache : ResidentCache.T Nat String 128 := {}
    for generation in [0:100] do
      cache := ResidentCache.replace 128 generation "generation" 1
      for old in [0:generation] do
        checkMemory ((ResidentCache.lookup cache old).isNone) "previous generation retained"
    IO.println "Memory contracts: legacy keys/JSON, normalization/document terms, 168 forward and 128 reverse context comparisons, constant query retention, 24576 queue updates with exact order and amortized cost, source splits, cache budgets and 100 generations passed."
    return 0
  catch error => IO.eprintln s!"memory contracts: {error}"; return 1

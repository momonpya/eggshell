module

public import Eggshell.DB.IndexedWork
public import Eggshell.DB.TextIndex
public import Eggshell.Storage.GraphCodec
public import tests.ResourceGuard
public meta import Lean

@[expose] public section
namespace ReverseContextTests
open Lean Eggshell Eggshell.Storage Eggshell.LogicalText

run_meta do
  for name in #[``ReverseContext.fold_count_zero, ``ReverseContext.fold_weight_zero,
      ``ReverseContext.alignment_exact, ``ReverseContext.fromPresence_exact,
      ``DB.SurfaceLayout.Unit.within_bounds,
      ``DB.IndexedWork.groundingWeight_same_sign, ``DB.IndexedWork.grounding_reverse_exact,
      ``DB.IndexedEvidence.resolved_context_exact, ``DB.IndexedEvidence.withReverseM_keeps_positive,
      ``DB.IndexedEvidence.withReverseM_keeps_unresolved] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

def check (ok : Bool) (message : String) : IO _root_.Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (expected message : String) : IO _root_.Unit := do
  let error ← try let _ ← action; pure none catch error => pure (some error.toString)
  check (error.any (·.contains expected)) s!"{message}: {error}"

def pureComparisons : IO _root_.Unit := do
  let alphabet := ["alpha", "beta", "rg", "時計"]
  let queries := ["", "alpha", "alpha alpha alpha", "alpha beta", "beta alpha", "時計 rg",
    "absent", "alpha\nbeta", "alpha\\nbeta", "alpha.beta"]
  let functions : List (String → Nat) := [fun _ => 0, fun key => if key == "alpha" then 0 else 1,
    fun key => if Matcher.Corpus.identifyingUnit key then key.utf8ByteSize else 0]
  let mut words : List (List String) := [[]]
  let mut comparisons := 0
  for _ in [:5] do
    for word in words do
      let source := String.intercalate " " word
      let units := (build logicalNormalizer source).units
      let occurs := fun key => units.any (fun unit => unit.text == key)
      for query in queries do
        let evidence := Matcher.compile logicalNormalizer query
        for weight in functions do
          let actual := ReverseContext.fromPresence evidence occurs weight
          let expected := Matcher.reverseContext logicalNormalizer (fun unit => weight unit.text) source evidence
          check (decide (actual = expected)) "presence changed reverse-context flags or visibility"
          comparisons := comparisons + 1
    words := words.flatMap (fun word => alphabet.map (word ++ [·]))
  IO.println s!"PASS {comparisons} reverse-context comparisons: zero/positive weights, repetitions, permutations, empty and multilingual text"

def descendants (store : ObjectStore) (root : ObjectRef) : IO (List ObjectRef) := do
  let mut todo := [root]
  let mut found := []
  while !todo.isEmpty do
    let head :: rest := todo | break
    todo := rest
    found := head :: found
    if let .branch left right ← store.get head then todo := left :: right :: todo
  pure found

def prepare (db : DB.Database) (source : String) :
    IO (DB.Snapshot × ObjectRef × DB.MemoryIndex.Document × Matcher.Candidate) := do
  let store := db.objects.store
  let work := "Inspect prior investigation"
  let edge := OutcomeEdge.make (.text work) (.text source) [] (by simp) (by simp [maxOutcomeObservations])
  let document : DB.MemoryIndex.Document := {
    source := ⟨"test", "source", none⟩
    work := ← DB.putBytes store work.toUTF8
    body := ← DB.putBytes store source.toUTF8
    relation := ← GraphCodec.writeValue store (← IO.mkRef {}) edge.relation }
  let job ← (← DB.TextIndex.start (DB.Transaction.begin (← db.snapshot)) document).run
  let some candidate := Matcher.Corpus.compileCandidate logicalNormalizer edge |
    throw (IO.userError "fixture candidate did not compile")
  pure (← job.builder.tx.commit, job.builder.owner, document, candidate)

def indexed (directory : System.FilePath) : IO _root_.Unit :=
  DB.Database.withOpen (directory / "reverse") fun db => do
    let source := String.ofList (List.replicate 8191 ' ') ++ "\n" ++
      String.intercalate " " (List.replicate 32 "alpha") ++ "\nbeta 時計 rg rg"
    let (saved, owner, document, candidate) ← prepare db source
    let store := db.objects.store
    let forbidden ← descendants store document.body
    let links ← IO.mkRef 0
    let guarded : ObjectStore := {store with
      put := fun _ => throw (IO.userError "reverse query attempted to write its source database")
      validate := throw (IO.userError "reverse query attempted a writer validation")
      get := fun ref => do
      check (!forbidden.contains ref) "reverse context read the original source tree or body"
      let object ← store.get ref
      match object with
      | .record metadata _ =>
        if metadata.startsWith "eggshell.anchor.v3:" then links.modify (· + 1)
      | _ => pure ()
      pure object }
    let getKey := fun key => DB.get guarded saved.head.root (DB.bits key.toUTF8)
    let fullCorpus := Matcher.Corpus.fromCandidates [candidate] []
    for text in ["", "alpha alpha alpha", "beta alpha", "rg", "absent", "時計 rg"] do
      let evidence := Matcher.compile logicalNormalizer text
      let actual ← DB.IndexedEvidence.reverseWith guarded getKey owner evidence (pure ∘ fullCorpus.unitWeight)
      let expected := Matcher.reverseContext logicalNormalizer
        (fun unit => fullCorpus.unitWeight unit.text) source evidence
      check (decide (actual = expected)) "indexed reverse context differs from the original source scan"
    links.set 0
    let evidence := Matcher.compile logicalNormalizer "alpha alpha alpha beta absent"
    let _ ← DB.IndexedEvidence.reverseWith guarded getKey owner evidence (pure ∘ fullCorpus.unitWeight)
    check ((← links.get) == 2) "reverse context read old repeated occurrences instead of one per present key"
    IO.println "PASS indexed reverse context: exact flags with zero source-tree reads; 32 repeated terms require one occurrence per present key"

    let quotient : Eggshell.Quotient := ⟨[], {}, RepresentativeIndex.empty_sound⟩
    let evidenceFrequencies ← ["alpha", "beta", "時計", "rg", "absent"].mapM fun term => do
      pure (DB.MemoryIndex.frequencyKey (← DB.putBytes store term.toUTF8))
    let noEvidenceFrequency := fun key => do
      check (!evidenceFrequencies.contains key) "reverse grounding queried a frequency whose magnitude it cannot observe"
      getKey key
    for text in [none, some "", some "alpha alpha beta", some "rg", some "absent"] do
      let currentText := "Inspect prior investigation"
      let current := Value.text currentText
      let result ← DB.IndexedWork.evaluateResolvedWith guarded noEvidenceFrequency owner (fun a b => pure (quotient.toEquality.same a b))
        false candidate.subject current currentText text false false 128
      let reference := Matcher.matchCandidatesIn logicalNormalizer quotient (fullCorpus.environment quotient)
        [candidate] current currentText text
      check (result.hits.length == reference.length && !result.hits.isEmpty)
        "resolved match order or count changed"
      for (actual, expected) in result.hits.zip reference do
        check (decide (actual.aligned.work = expected.work) && actual.aligned.retrieved == expected.retrieved)
          "resolved Work alignment changed"
        match actual.context with
        | .overBudget => throw (IO.userError "reverse-only context incorrectly needs source projection capacity")
        | .complete context => check (decide (context = expected.context)) "complete indexed Match context differs"
      check ((result.statisticReads.map (·.key)).eraseDups.length == result.statisticReads.length)
        "Work and reverse context repeated the same frequency lookup"
    IO.println "PASS complete indexed Match equals production; reverse grounding needs no term-frequency IO"

    let noFallback : String → IO Nat := fun _ => throw (IO.userError "reverse fallback ran after a terminal forward result")
    let visible := some (Matcher.compile logicalNormalizer "alpha beta")
    -- Even a zero-weight forward match must keep its established priority.
    let forwardQuery := Matcher.compile logicalNormalizer "rg"
    match ← DB.IndexedEvidence.resolveWith guarded getKey owner forwardQuery [0] false 0 visible noFallback with
    | .complete (some result) =>
      check (!result.hasWeightedEvidence && !result.alreadyVisible && result.outcomeFragment.isNone)
        "zero-weight forward context was promoted by reverse evidence"
    | _ => throw (IO.userError "positive forward result lost its priority")
    let query := Matcher.compile logicalNormalizer "alpha"
    match ← DB.IndexedEvidence.resolveWith guarded getKey owner query [1] true 8 visible noFallback with
    | .overBudget => pure ()
    | _ => throw (IO.userError "oversized forward evidence was demoted into reverse success")
    IO.println "PASS forward priority and explicit over-budget result; no fallback call or original body read"

    let view ← DB.LineIndex.openView saved owner .body
    let foreign ← DB.putBytes store "different source with enough coordinates".toUTF8
    let forged ← store.put {view.manifest with source := foreign}.encode
    let badSource ← (← (DB.Transaction.begin saved).set
      (DB.MemoryIndex.lineLayoutKey owner .body) (some forged)).commit
    rejects (DB.IndexedEvidence.reverseWith store badSource.get owner evidence (pure ∘ fullCorpus.unitWeight))
      "belongs to a different body"
      "foreign source line manifest passed reverse validation"
    let repaired ← (DB.Transaction.begin badSource).set (DB.MemoryIndex.lineLayoutKey owner .body)
      (← saved.get (DB.MemoryIndex.lineLayoutKey owner .body))
    let invalid ← store.put (.record (toJson ("wrong-layout", (0 : Nat), (0 : Nat))).compress [])
    let invalidLayout ← (← repaired.set (DB.MemoryIndex.layoutKey owner .body) (some invalid)).commit
    rejects (DB.IndexedEvidence.reverseWith store invalidLayout.get owner evidence (pure ∘ fullCorpus.unitWeight))
      "invalid logical layout format"
      "a present but invalid completion record was trusted"
    let tiny ← store.put (DB.SurfaceLayout.Summary.encode ⟨0, 0⟩)
    let invalidBounds ← (← (DB.Transaction.begin invalidLayout).set
      (DB.MemoryIndex.layoutKey owner .body) (some tiny)).commit
    rejects (DB.IndexedEvidence.reverseWith store invalidBounds.get owner evidence (pure ∘ fullCorpus.unitWeight))
      "outside the committed layout or source"
      "unit coordinates outside the declared layout were trusted"
    let missing ← (← (DB.Transaction.begin invalidBounds).set (DB.MemoryIndex.layoutKey owner .body) none).commit
    rejects (DB.IndexedEvidence.reverseWith store missing.get owner evidence (pure ∘ fullCorpus.unitWeight))
      "logical layout is not complete"
      "unfinished layout was accepted as absent reverse evidence"
    let repaired ← (DB.Transaction.begin missing).set (DB.MemoryIndex.layoutKey owner .body)
      (← saved.get (DB.MemoryIndex.layoutKey owner .body))
    let alpha ← DB.putBytes store "alpha".toUTF8
    let beta ← DB.putBytes store "beta".toUTF8
    let alphaLane := DB.MemoryIndex.anchorsTable owner .body alpha
    let betaLane := DB.MemoryIndex.anchorsTable owner .body beta
    let root ← saved.tableRoot DB.MemoryIndex.anchorHeadsTable
    let some other ← DB.TableRoot.get store root (DB.MemoryIndex.anchorHeadAddress betaLane 1) |
      throw (IO.userError "missing beta anchor-head fixture")
    let substituted ← (← repaired.nestedSet (DB.tableKey DB.MemoryIndex.anchorHeadsTable)
      (DB.MemoryIndex.anchorHeadAddress alphaLane 1) (some other)).commit
    rejects (DB.IndexedEvidence.reverseWith store substituted.get owner evidence (pure ∘ fullCorpus.unitWeight))
      "surface anchor head routing collision"
      "another term's routed occurrence was accepted as matching evidence"
    let removed ← (← DB.MemoryIndex.retract (DB.Transaction.begin substituted) owner).commit
    rejects (DB.IndexedEvidence.reverseWith store removed.get owner evidence (pure ∘ fullCorpus.unitWeight))
      "owner is absent or retracted"
      "retracted owner still produced reverse evidence"
    let restored ← DB.IndexedEvidence.reverseWith guarded getKey owner evidence (pure ∘ fullCorpus.unitWeight)
    check (restored.isSome) "later corruption/retraction damaged the known snapshot"
    IO.println "PASS source/routed-term substitution, malformed/missing layout, out-of-range unit and retraction fail explicitly; original snapshot remains usable"

end ReverseContextTests

def main : IO UInt32 := do
  try
    Eggshell.TestResources.requireFixture 16384 256
    let directory ← IO.FS.realPath (← IO.FS.createTempDir)
    try
      ReverseContextTests.pureComparisons
      ReverseContextTests.indexed directory
      pure 0
    finally IO.FS.removeDirAll directory
  catch error => IO.eprintln s!"FAIL {error}"; pure 1

module

public import Eggshell.DB.IndexedWork
public import Eggshell.DB.IndexedEvidence
public import Eggshell.IndexedObservation
public import tests.ResourceGuard
public meta import Lean

@[expose] public section
namespace IndexedWorkTests
open Lean Eggshell Eggshell.Plugin Eggshell.Storage Eggshell.LogicalText

run_meta do
  for name in #[``Matcher.matchCandidatesIn_split_exact, ``Matcher.matchWorkM_pure,
      ``Matcher.matchWork_reference, ``Matcher.finishWorkM_pure,
      ``Matcher.finishWorkM_lift, ``Matcher.alignWorkPairsM_lift, ``Matcher.matchWorkM_lift,
      ``Matcher.finishWorkM_cons, ``Matcher.alignWorkPairsM_cons,
      ``Matcher.matchWorkM_unknown, ``Matcher.finishWorkM_unknown,
      ``Matcher.finishWorkM_unknown_not_complete,
      ``Matcher.Corpus.informationWeights_congr, ``DB.IndexedWork.weights_exact,
      ``DB.IndexedWork.population_dependency, ``DB.IndexedWork.frequency_dependency] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

def check (ok : Bool) (message : String) : IO _root_.Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (message : String) : IO _root_.Unit := do
  let failed ← try let _ ← action; pure false catch _ => pure true
  check failed message

structure Fixture where
  owner : ObjectRef
  document : DB.MemoryIndex.Document
  candidate : Matcher.Candidate

def insert (tx : DB.Transaction) (edge : OutcomeEdge) (version : String) :
    IO (DB.Transaction × Fixture) := do
  let store := tx.base.db.objects.store
  let some workText := Matcher.atomText? edge.work | throw (IO.userError "fixture Work must be an Atom")
  let some bodyText := Matcher.atomText? edge.outcome | throw (IO.userError "fixture Outcome must be an Atom")
  let relation ← GraphCodec.writeValue store (← IO.mkRef {}) edge.relation
  let document : DB.MemoryIndex.Document := {
    source := ⟨"test", "source", some version⟩
    work := ← DB.putBytes store workText.toUTF8
    body := ← DB.putBytes store bodyText.toUTF8
    relation }
  let job ← (← DB.TextIndex.start tx document).run
  let some candidate := Matcher.Corpus.compileCandidate logicalNormalizer edge |
    throw (IO.userError "fixture did not compile")
  pure (job.builder.tx, ⟨job.builder.owner, document, candidate⟩)

def native (command response useId : String) : IO OutcomeEdge := do
  let tool : ToolEvent := {
    name := "Bash", useId
    input := (Json.mkObj [("command", .str command)]).compress
    response := (Json.mkObj [("output", .str response)]).compress }
  let some edge := OutcomeEdge.fromValue?
    (compileOperationOutcomes (.text "session") (.text "turn") tool "/source").2 |
      throw (IO.userError "invalid native fixture")
  pure edge

def parent (work body : String) : OutcomeEdge :=
  .make (.text work) (.text body) [] (by simp) (by simp [maxOutcomeObservations])

def quotient : Eggshell.Quotient := ⟨[], {}, RepresentativeIndex.empty_sound⟩

def corpus (fixtures : List Fixture) (subwork : Bool) : Matcher.Corpus :=
  .fromCandidates (fixtures.map (·.candidate))
    (if subwork then fixtures.map (·.candidate.edge.work) else [])

def bodyObjects (store : ObjectStore) (root : ObjectRef) : IO (List ObjectRef) := do
  let mut todo := [root]
  let mut found := []
  while !todo.isEmpty do
    let head :: rest := todo | break
    todo := rest
    found := head :: found
    if let .branch left right ← store.get head then todo := left :: right :: todo
  pure found

def compare (snapshot : DB.Snapshot) (fixtures : List Fixture) (store : ObjectStore)
    (queryText : String) (subwork currentNative related : Bool) : IO (List DB.IndexedWork.Evaluation) := do
  let fullCorpus := corpus fixtures subwork
  let current : Value := .text queryText
  let query := Matcher.compile logicalNormalizer queryText
  let patterns := Matcher.compileWorkPatterns logicalNormalizer queryText currentNative
  fixtures.mapM fun fixture => do
    let candidate := fixture.candidate
    let getKey := fun key => DB.get store snapshot.head.root (DB.bits key.toUTF8)
    let equalities ← IO.mkRef ([] : List (Value × Value))
    let same := fun a b => do
      equalities.modify ((a, b) :: ·)
      pure (quotient.toEquality.same a b)
    let actual ← DB.IndexedWork.evaluateWith store getKey same subwork
      candidate.subject current query patterns currentNative related
    let semantic : Matcher.SemanticNominations := {
      related := if related then [candidate.edge.relation] else [] }
    let reference := Matcher.matchCandidatesIn logicalNormalizer quotient (fullCorpus.environment quotient)
      [candidate] current queryText none semantic currentNative
    check (decide (actual.hits = reference.map (fun hit => Matcher.WorkMatch.mk hit.work hit.retrieved)))
      "persisted global weights changed production Work alignment/order/multiplicity"
    check ((actual.reads.map (·.key)).eraseDups.length == actual.reads.length)
      "repeated clauses caused duplicate statistic reads"
    check (← snapshot.validateReads actual.reads) "evaluation returned stale statistic dependencies"
    check (decide ((← equalities.get).reverse =
      (current, candidate.subject.value) :: actual.hits.map (fun hit =>
        (hit.work.currentFragment, hit.work.pastFragment))))
      "effectful matching repeated whole equality or queried an unselected fragment"
    pure actual

/-- Equality effects run against one explicit authority. The non-structural
Union fixture ensures that replacing the effect with literal equality would
change the result. Interruption may never become a negative equality answer. -/
def equalityEffects : IO _root_.Unit := do
  let past := Value.text "Inspect alpha sources"
  let current := Value.text "Review alpha sources"
  let edge : UnionEdge := {
    left := past, right := current, scope := .workspace (.text "effect-test")
    exactAuthority := by intro exact; rfl }
  let some union := QuotientBuilder.build? [past, current] [edge] [] |
    throw (IO.userError "could not build scoped Union fixture")
  check (past != current && union.toEquality.same current past) "Union fixture is only literal equality"
  let subject := Matcher.WorkSubject.compile logicalNormalizer "Inspect alpha sources" false
  let pattern := Matcher.compile logicalNormalizer "Review alpha sources"
  let patterns := Matcher.compileWorkPatterns logicalNormalizer "Review alpha sources" false
  let environment : Matcher.MatchEnvironment := ⟨2, fun _ => 1, fun _ => true⟩
  for related in [false, true] do
    let reference := Matcher.referenceMatchWork union.toEquality.same environment subject current pattern patterns false related
    check (!reference.isEmpty && reference.all (·.work.wholeWorkIdentity)) "Union fixture has no positive reference alignment"
    let calls ← IO.mkRef ([] : List (Value × Value))
    let same := fun a b => do
      calls.modify ((a, b) :: ·)
      pure (union.toEquality.same a b)
    let actual ← Matcher.matchWorkM (m := IO) same environment.noveltyCeiling true
      (fun p native => pure (environment.informationWeights p native)) subject current pattern patterns false related
    check (decide (actual = reference)) "effectful Union changed alignment/applicability/order"
    let expectedCalls := (current, past) :: reference.map (fun hit =>
      (hit.work.currentFragment, hit.work.pastFragment))
    check (decide ((← calls.get).reverse = expectedCalls)) "equality effects did not follow demanded geometry"
    for stopAt in [:expectedCalls.length] do
      let count ← IO.mkRef 0
      let same := fun a b => do
        let next ← count.get
        count.set (next + 1)
        if next == stopAt then throw (IO.userError "pending scoped equality")
        pure (union.toEquality.same a b)
      let error ← try
        let _ ← Matcher.matchWorkM (m := IO) same environment.noveltyCeiling true
          (fun p native => pure (environment.informationWeights p native)) subject current pattern patterns false related
        pure none
        catch error => pure (some error.toString)
      check (error.any (·.contains "pending scoped equality") && (← count.get) == stopAt + 1)
        "pending equality became a false/completed answer or evaluated a later comparison"
  IO.println "PASS effectful scoped Union: non-literal identity, intrinsic/retrieval ordering, exact demanded comparison trace and interruption at every comparison"

def run (directory : System.FilePath) : IO _root_.Unit :=
  DB.Database.withOpen (directory / "indexed-work") fun db => do
    let store := db.objects.store
    let initial ← db.snapshot
    let edges := [
      ← native "rg alpha src/clock.c; rg beta src/timer.c"
        (String.ofList (List.replicate 8191 ' ') ++ "\nalpha 時計 clock.c evidence\nbeta timer.c result") "one",
      ← native "rg alpha src/clock.c" "alpha clock.c result\ncommon reference" "two",
      parent "Explain alpha clock sources" "alpha clock sources\nknown design" ]
    let mut tx := DB.Transaction.begin initial
    let mut fixtures := []
    for (edge, i) in edges.zipIdx do
      let (next, fixture) ← insert tx edge s!"v{i}"
      tx := next
      fixtures := fixtures ++ [fixture]
    let saved ← tx.commit
    let mut forbidden := []
    for fixture in fixtures do
      forbidden := forbidden ++ (← bodyObjects store fixture.document.body)
      forbidden := fixture.document.work :: forbidden
    let reads ← IO.mkRef 0
    let guarded : ObjectStore := {store with
      put := fun _ => throw (IO.userError "Work query attempted to write its source database")
      validate := throw (IO.userError "Work query attempted a writer validation")
      get := fun ref => do
      check (!forbidden.contains ref) "Work scoring opened a source Work or Outcome body"
      reads.modify (· + 1)
      store.get ref }
    let queries := ["Bash\nrg alpha src/clock.c", "Bash\nrg beta src/timer.c; rg alpha src/clock.c",
      "Explain alpha clock sources", "novel 時計", ""]
    let mut comparisons := 0
    for query in queries do
      for (subwork, currentNative, related) in [(false, false, false), (true, true, false),
          (true, true, true), (true, false, true)] do
        let result ← compare saved fixtures guarded query subwork currentNative related
        comparisons := comparisons + result.length
    check ((← reads.get) > 0) "guarded counter reader was not used"
    IO.println s!"PASS {comparisons} production Work comparisons: complete/partial/absent matches, native clauses, parent/subwork, retrieval order; zero source-body reads"

    -- Exercise the actual reference prefix and Atom payload boundary before
    -- matching and selective source projection. Native orientation is taken
    -- from the reference candidate here; indexed provenance remains separate.
    let some first := fixtures[0]? | throw (IO.userError "missing first fixture")
    let some envelope ← DB.NativeFrame.load store first.document.relation |
      throw (IO.userError "missing native prefix")
    let some workRef ← DB.NativeFrame.loadAtom store envelope.work |
      throw (IO.userError "missing Work Atom")
    check (workRef == first.document.work) "native prefix points to another Work payload"
    let some workText := String.fromUTF8? (← DB.readRange store workRef 0 workRef.bytes) |
      throw (IO.userError "invalid Work UTF-8")
    let subject := Matcher.WorkSubject.compile logicalNormalizer workText first.candidate.native
    let text := "Bash\nrg alpha src/clock.c"
    let query := Matcher.compile logicalNormalizer text
    let fullCorpus := corpus fixtures true
    let getKey := fun key => DB.get guarded saved.head.root (DB.bits key.toUTF8)
    let actual ← DB.IndexedWork.evaluateWith guarded getKey (fun a b => pure (quotient.toEquality.same a b)) true subject
      (.text text) query (Matcher.compileWorkPatterns logicalNormalizer text true) true false
    check (!actual.hits.isEmpty) "native prefix-to-indexed-Work fixture has no alignment"
    for pendingAt in [0, 1] do
      let compared ← IO.mkRef 0
      let same := fun a b => ExceptT.mk (m := IO) do
        let index ← compared.get
        compared.set (index + 1)
        pure (if index == pendingAt then .error index else .ok (quotient.toEquality.same a b))
      let interrupted ← (DB.IndexedWork.evaluateWith (m := ExceptT Nat IO) guarded getKey same
        true subject (.text text) query (Matcher.compileWorkPatterns logicalNormalizer text true) true false).run
      check (match interrupted with | .error position => position == pendingAt | .ok _ => false)
        "typed pending equality was erased into partial or negative Work results"
      check ((← compared.get) == pendingAt + 1) "matching continued after its typed pending boundary"
    let resumed ← (DB.IndexedWork.evaluateWith (m := ExceptT Nat IO) guarded getKey
      (fun a b => pure (quotient.toEquality.same a b)) true subject (.text text) query
      (Matcher.compileWorkPatterns logicalNormalizer text true) true false).run
    let .ok resumed := resumed | throw (IO.userError "resolved equality remained pending")
    check (decide (resumed.hits = actual.hits) && resumed.reads == actual.reads)
      "resolved typed equality changed Work or statistic dependencies"
    let deferred ← (DB.IndexedWork.evaluateResolvedWith (m := ExceptT Nat IO) guarded getKey first.owner
      (fun _ _ => throw 7) true subject (.text text) text (some "alpha") true false 256).run
    check (match deferred with | .error 7 => true | _ => false)
      "context projection did not preserve the typed equality suspension"
    IO.println "PASS typed indexed equality suspension: whole and fragment pending states propagate, no later comparisons/context reads, resolution preserves exact hits and dependencies"
    for hit in actual.hits do
      let demand := Matcher.atomText? (hit.work.contextDemand (.text text)) |>.getD text
      let pattern := Matcher.compile logicalNormalizer demand
      let weights := fullCorpus.informationWeights pattern true
      let reference := Matcher.contextFromText logicalNormalizer pattern weights
        ((Matcher.atomText? first.candidate.edge.outcome).getD "") true
      match ← DB.IndexedEvidence.read saved first.owner pattern weights true 256 with
      | .overBudget => throw (IO.userError "small native evidence exceeded projection capacity")
      | .complete alignment =>
        check (decide (alignment = reference)) "indexed Work-to-evidence projection changed grounding"
    IO.println "PASS native prefix -> Work payload -> persisted global scoring -> selective evidence matches the production forward-context judgment"

    let before ← compare saved fixtures guarded "novel 時計" true false false
    let some old := fixtures[2]? | throw (IO.userError "missing last fixture")
    let removed ← DB.MemoryIndex.retract (DB.Transaction.begin saved) old.owner
    let (changed, replacement) ← insert removed
      (parent "Explain novel 時計" "new knowledge novel 時計") "replacement"
    let changed ← changed.commit
    check ((← changed.count DB.MemoryIndex.populationKey) == (← saved.count DB.MemoryIndex.populationKey))
      "replacement fixture changed population"
    for evaluation in before do
      check (!(← changed.validateReads evaluation.reads))
        "absent term became present at equal population without invalidating old scoring"
      check (← saved.validateReads evaluation.reads) "later commit mutated the original snapshot"
    let currentFixtures := fixtures.take 2 ++ [replacement]
    let _ ← compare changed currentFixtures guarded "novel 時計" true false false
    IO.println "PASS absence-to-present frequency invalidates scoring at unchanged population; new generation and old snapshot remain exact"

    let baseline ← compare changed currentFixtures guarded "alpha" true false false
    let (added, extra) ← insert (DB.Transaction.begin changed)
      (parent "Unrelated archive" "unrelated archived response") "extra"
    let added ← added.commit
    for evaluation in baseline do
      check (!(← added.validateReads evaluation.reads))
        "unrelated new owner failed to invalidate corpus-wide novelty"
    let _ ← compare added (currentFixtures ++ [extra]) guarded "alpha" true false false
    let alpha ← DB.putBytes store "alpha".toUTF8
    let broken ← (← (DB.Transaction.begin added).setCount (DB.MemoryIndex.frequencyKey alpha) 999).commit
    rejects (compare broken currentFixtures guarded "alpha" true false false)
      "corrupt frequency was silently clamped into a valid score"
    let recovered ← compare added (currentFixtures ++ [extra]) guarded "alpha" true false false
    let some recovered := recovered.head? | throw (IO.userError "missing recovery evaluation")
    check (← added.validateReads recovered.reads)
      "rejected corruption damaged the preceding snapshot"
    IO.println "PASS population-only changes invalidate novelty; inconsistent frequency is rejected without damaging a known snapshot"

end IndexedWorkTests

def main : IO UInt32 := do
  try
    Eggshell.TestResources.requireFixture 16384 256
    IndexedWorkTests.equalityEffects
    let directory ← IO.FS.realPath (← IO.FS.createTempDir)
    try
      IndexedWorkTests.run directory
      pure 0
    finally IO.FS.removeDirAll directory
  catch error => IO.eprintln s!"FAIL {error}"; pure 1

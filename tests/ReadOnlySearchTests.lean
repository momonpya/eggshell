module

public import Eggshell.DB.ReadView
public import Eggshell.DB.IndexedSource
public import Eggshell.IndexedObservation
public import Eggshell.DB.NativeJson
public import Eggshell.DB.NativeSize
public import Eggshell.SourceComparison
public import Eggshell.IndexedHandoff
public import tests.ResourceGuard
public meta import Lean

@[expose] public section
namespace ReadOnlySearchTests
open Lean Eggshell Eggshell.Storage Eggshell.Plugin Eggshell.DB

run_meta do
  for name in #[``Storage.ObjectPlan.run_success, ``Storage.ObjectPlan.run_ignoring_writes,
      ``Storage.bytesReference_matches_writer, ``Storage.verifyExpected_exact,
      ``DB.IndexedSource.apply_exact] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (reason : String) : IO Unit := do
  let error ← try let _ ← action; pure none catch error => pure (some error.toString)
  check (error.any (·.contains reason)) s!"expected {reason}, got {error}"

def run (directory : System.FilePath) : IO Unit :=
  DB.Database.withOpen (directory / "source") fun db => do
    let tool : ToolEvent := {
      name := "Bash", useId := "read-only",
      input := (Json.mkObj [("command", .str "rg clocks src/clock.c"),
        ("description", .str "dormantmetadataonly")]).compress,
      response := (Json.mkObj [("output", .str "clocks src/clock.c evidence\n時計 source result")]).compress }
    let work := canonicalToolWork tool
    let some edge := OutcomeEdge.fromValue?
      (compileOperationOutcomes (.text "session") (.text "turn") tool directory.toString).2 |
        throw (IO.userError "invalid native fixture")
    let store := db.objects.store
    let relation ← GraphCodec.writeValue store (← IO.mkRef {}) edge.relation
    let some envelope ← NativeFrame.load store relation | throw (IO.userError "no native Outcome")
    let some workRef ← NativeFrame.loadAtom store envelope.work | throw (IO.userError "no Work")
    let some bodyRef ← NativeFrame.loadAtom store envelope.outcome | throw (IO.userError "no body")
    let document : MemoryIndex.Document := {
      source := ⟨"session", directory.toString, none⟩, work := workRef, body := bodyRef, relation }
    let job ← (← TextIndex.start (Transaction.begin (← db.snapshot)) document).run
    let measured ← NativeSizeIndex.ensure job.builder.tx ⟨.value, relation⟩
    let saved ← measured.commit
    let owner := job.builder.owner
    let some candidate := Matcher.Corpus.compileCandidate LogicalText.logicalNormalizer edge |
      throw (IO.userError "no reference candidate")
    let corpus := Matcher.Corpus.fromCandidates [candidate] [edge.work]
    let quotient : Eggshell.Quotient := ⟨[], {}, RepresentativeIndex.empty_sound⟩
    let policy := SourceBoundary.policy directory.toString work true none
    let reference := policy.apply (Matcher.matchCandidatesIn LogicalText.logicalNormalizer quotient
      (corpus.environment quotient) [candidate] (.text work) work (some "clocks 時計") {} true)
    let before ← Segment.readManifest db.directory
    let reader : IndexedHandoff.Reader := {
      directory := db.directory, authority := "fixture", session := "session",
      head := saved.head, population := corpus.population }
    let admitted ← IndexedHandoff.loadCandidate reader owner ⟨directory.toString, work, true, none⟩
      (← IO.mkRef ({} : IndexedHandoff.Budget))
    check (admitted.any (·.candidate.edge.relation == edge.relation))
      "native source admission lost its candidate before scoped subwork evaluation"
    let boundary : IndexedHandoff.Boundary := ⟨directory.toString, work, true, none⟩
    let admissionReads ← IO.mkRef 0
    let admissionBudget ← IO.mkRef ({observe := fun ref => do
      check (ref != bodyRef) "reference source admission read the Outcome payload"
      admissionReads.modify (· + 1)} : IndexedHandoff.Budget)
    let some admittedRef ← IndexedHandoff.loadReferenceCandidate reader owner boundary admissionBudget |
      throw (IO.userError "reference source admission lost its owner")
    check ((← admissionReads.get) > 0 && admittedRef.candidate.edge == ⟨saved.head, relation⟩ &&
      admittedRef.candidate.subject.value == edge.work &&
      admittedRef.candidate.subject.native == candidate.native)
      "reference source admission changed owner, Work or native orientation"
    let referencePolicy := admittedRef.policy boundary
    check (referencePolicy.accepts admittedRef.candidate.edge == policy.accepts edge &&
      referencePolicy.certifies admittedRef.candidate.edge == policy.certifies edge)
      "reference admission changed source or freshness decisions"
    for changed in [{boundary with cwd := boundary.cwd ++ "/elsewhere"},
        {boundary with current := boundary.current ++ " changed"}, {boundary with native := false}] do
      check (!(admittedRef.policy changed).accepts admittedRef.candidate.edge &&
        !(admittedRef.policy changed).certifies admittedRef.candidate.edge)
        "reference admission authorized a different request"
    let foreignOwner := {admittedRef.candidate.edge with relation := owner}
    check (!referencePolicy.accepts foreignOwner && !referencePolicy.certifies foreignOwner)
      "reference admission authorized a different owner"
    let foreign ← IndexedHandoff.loadReferenceCandidate reader owner
      {boundary with cwd := directory.toString ++ "/elsewhere"} admissionBudget
    check foreign.isNone "foreign source was admitted by reference"
    let referenceMatches ← IndexedHandoff.matchCandidateWith
      (← IO.mkRef ({} : IndexedHandoff.Budget)) (← IndexedHandoff.FrequencyCache.create [reader])
      (fun _ => pure true) (fun a b => pure (quotient.toEquality.same a b))
      admittedRef.candidate (.text work) work (some "clocks 時計") true
    let some certified := admitted | throw (IO.userError "certified candidate absent")
    check (certified.decision.accepts && !certified.decision.certifies)
      "missing freshness became a certified source decision"
    let owners := #[certified]
    let interpret := fun index : Fin owners.size => owners[index].candidate.edge
    let cached := boundary.policy.cached interpret (fun index => owners[index].decision)
    let index : Fin owners.size := ⟨0, by simp [owners]⟩
    let hits := referenceMatches.map (Matcher.Match.mapOwner (fun _ => index))
    let expected := (boundary.policy.pullback interpret).apply hits
    let beforeChecks ← admissionReads.get
    for _ in [:8] do
      let reviewed := cached.val.check hits
      check (reviewed.hits.length == expected.length && !reviewed.hits.isEmpty &&
        reviewed.hits.all (·.retrieved))
        "cached source checks changed multiplicity or promoted unchecked evidence"
      for (actual, expected) in reviewed.hits.zip expected do
        check (actual.demand == expected.demand && actual.edge == expected.edge &&
          decide (actual.work = expected.work) && decide (actual.context = expected.context) &&
          actual.retrieved == expected.retrieved)
          "cached source checks changed ordered match decisions"
    check ((← admissionReads.get) == beforeChecks) "cached policy re-entered native admission IO"
    IO.println "PASS certified source decisions from production loader: unchanged ordered checks, repeated reuse, no admission IO and missing freshness remains advisory"
    let filtered := referencePolicy.apply referenceMatches
    check (!filtered.isEmpty && filtered.length == reference.length)
      "admitted-reference matching changed source-filtered multiplicity"
    for (actual, expected) in filtered.zip reference do
      check (actual.demand == expected.demand && decide (actual.work = expected.work) &&
        decide (actual.context = expected.context) && actual.retrieved == expected.retrieved &&
        actual.automatic == expected.automatic && decide (actual.applicability = expected.applicability))
        "admitted-reference source policy changed ordered matching or completion"
    IO.println "PASS production reference admission: no Outcome payload, exact source/freshness/orientation, request and owner isolation, full source-filtered matching equivalence"
    let some prototype := referenceMatches.head? | throw (IO.userError "no projection prototype")
    let .atom bodyBytes := edge.outcome | throw (IO.userError "projection fixture Outcome is not an Atom")
    let fragmentMatch := {prototype with
      work := {prototype.work with
        subwork := true
        pastWholeWork := false
        wholeWorkIdentity := false
        currentFragment := edge.work},
      context := some ⟨true, some edge.outcome, false⟩ }
    check (fragmentMatch.outcomeProjection == .fragment edge.outcome)
      "projection fixture did not select its grounded fragment"
    let costBudget ← IO.mkRef ({observe := fun ref => do
      check (ref != bodyRef) "projection cost opened the Outcome payload"} : IndexedHandoff.Budget)
    let measure := fun ref => reader.read costBudget (fun view => do
      let metadata := {view.store with get := fun source => do
        check (source != relation && source != envelope.work && source != envelope.outcome)
          "published measurement reopened a source Value frame"
        check (source != bodyRef && source != workRef) "projection cost opened source payload bytes"
        view.store.get source}
      NativeSizeIndex.requireWith view.head.identity metadata
        (fun key => DB.get metadata view.head.root (DB.bits key.toUTF8)) ⟨.value, ref⟩) .metadata
    let ownerSize ← measure relation
    let outcomeSize ← admittedRef.candidate.outcomeStructuralSize costBudget
    let different := Value.atom (bodyBytes.set! 0 33)
    check (different != edge.outcome) "same-length projection mismatch fixture is unchanged"
    let projectionCases := [
      (prototype, false),
      (fragmentMatch, true),
      ({fragmentMatch with context := some ⟨true, some different, false⟩}, true),
      ({fragmentMatch with context := some ⟨true, some (.text "short"), false⟩}, false),
      ({fragmentMatch with work := {fragmentMatch.work with currentFragment := .text "another Work"}}, false),
      ({fragmentMatch with context := some ⟨true, some (.apply .receipt .nil), false⟩}, false)]
    for (matched, shouldReadBody) in projectionCases do
      let bodyReads ← IO.mkRef 0
      let projectionBudget ← IO.mkRef ({observe := fun ref => do
        if ref == bodyRef then bodyReads.modify (· + 1)} : IndexedHandoff.Budget)
      let projected ← admittedRef.project boundary matched projectionBudget
      let interpreted := projected.resolve (fun _ => edge)
      let expected := (matched.mapOwner (fun _ => edge)).projectedEdge
      check (interpreted.relation == expected.relation && interpreted.work == expected.work &&
        interpreted.outcome == expected.outcome && interpreted.observations == expected.observations)
        "reference projection changed the exact derived relation or provenance"
      check (projected.structuralSize (fun _ => ownerSize) (fun _ => outcomeSize) ==
        expected.relation.structuralSize) "reference projection used handle length as structural cost"
      check (((← bodyReads.get) > 0) == shouldReadBody)
        "reference projection opened irrelevant Outcome bytes or skipped exact equality"
    let stoppedProjection ← IO.mkRef ({observe := fun ref => do
      if ref == bodyRef then throw (IO.userError "projection comparison interrupted")} : IndexedHandoff.Budget)
    rejects (admittedRef.project boundary fragmentMatch stoppedProjection) "projection comparison interrupted"
    rejects (admittedRef.project {boundary with current := work ++ " different"} prototype
      (← IO.mkRef ({} : IndexedHandoff.Budget))) "projection belongs to another source or request"
    IO.println "PASS reference projection: exact derived relations/provenance/costs, whole-owner and unequal-length no-body paths, paged equal/unequal literals, no comparison for changed Work, request binding and interrupted-comparison propagation"
    let batch := projectionCases.map (fun pair => {pair.1 with retrieved := true})
    let batch := batch ++ batch.take 2
    let projectionBudget ← IO.mkRef ({observe := fun ref => do
      check (ref != relation) "projection graph restored its complete owner"} : IndexedHandoff.Budget)
    let projected ← Matcher.projectedMatchesWithM (fun _ => edge) (fun _ => edge.work)
      (fun _ value => admittedRef.candidate.sameOutcomeValue value projectionBudget) batch
    let resident := batch.map (Matcher.Match.mapOwner (fun _ => edge))
    let base : WorkGraph := {outcomes := [edge]}
    let actualGraph := Matcher.graphFromProjections base projected
    let expectedGraph := Matcher.projectMatches base resident
    check (projected.length == batch.length &&
      actualGraph.outcomes.map (·.relation) == expectedGraph.outcomes.map (·.relation))
      "native projection pass changed graph order, exact provenance or duplicate admission count"
    let actualPolicy := OutcomePolicy.admitted (projected.map Matcher.ProjectedMatch.admission)
    let expectedPolicy := OutcomePolicy.admitted (Matcher.admissions resident)
    for row in projected do
      for candidate in actualGraph.outcomes do
        check (actualPolicy.classify row.demand candidate == expectedPolicy.classify row.demand candidate)
          "native graph and delivery admissions used different projections"
    let denied ← IO.mkRef ({observe := fun ref => do
      if ref == bodyRef then throw (IO.userError "projection graph comparison interrupted")} : IndexedHandoff.Budget)
    rejects (Matcher.projectedMatchesWithM (fun _ => edge) (fun _ => edge.work)
      (fun _ value => admittedRef.candidate.sameOutcomeValue value denied)
      [{fragmentMatch with retrieved := true}]) "projection graph comparison interrupted"
    IO.println "PASS production graph projection pass: native comparisons, no owner reconstruction, ordered deduplication, repeated admissions, identical delivery policy and interrupted-comparison propagation"
    let queried := canonicalToolWork {tool with
      input := (Json.mkObj [("command", .str "rg clocks src/clock.c")]).compress}
    let cache ← IndexedHandoff.FrequencyCache.create [reader]
    let reads ← IO.mkRef 0
    let budget ← IO.mkRef ({observe := fun _ => reads.modify (· + 1)} : IndexedHandoff.Budget)
    let item : IndexedHandoff.CandidateRef := {
      reader, owner, relation, outcome := envelope.outcome,
      edge, subject := candidate.subject }
    let view : RunView := {graph := {outcomes := [edge]}, quotient, localUnions := []}
    let demanded ← IndexedHandoff.matchCandidate budget cache
      (fun _ => pure true) view item (.text queried) queried none true
    let eager := Matcher.matchCandidatesIn LogicalText.logicalNormalizer quotient
      (corpus.environment quotient) [candidate] (.text queried) queried none {} true
    check (!demanded.isEmpty && demanded.length == eager.length) "demanded weights changed owner matches"
    for (actual, expected) in demanded.zip eager do
      check (actual.demand == expected.demand && actual.edge.relation == expected.edge.relation &&
        decide (actual.work = expected.work) && decide (actual.context = expected.context) &&
        actual.retrieved == expected.retrieved) "demanded weights changed ordered Work/context matches"
    check (candidate.subject.pattern.logical.units.any (·.text == "dormantmetadataonly"))
      "dormant metadata fixture was not part of the old eager inventory"
    check (!(← cache.counts.get).contains "dormantmetadataonly")
      "indexed Work eagerly read an unused metadata frequency"
    let absent := Matcher.compile LogicalText.logicalNormalizer "neverindexedtoken"
    let weights ← IndexedHandoff.patternWeights budget cache absent false
    check (weights == corpus.informationWeights absent false &&
      (← cache.counts.get).get? "neverindexedtoken" == some 0)
      "missing frequency was not cached as a checked zero"
    let counted ← reads.get
    let again ← IndexedHandoff.patternWeights budget cache absent false
    check (again == weights && (← reads.get) == counted) "warm negative weight reread source pages"
    let fresh ← IndexedHandoff.FrequencyCache.create [reader]
    let _ ← IndexedHandoff.patternWeights budget fresh absent false
    check ((← reads.get) > counted) "new request accidentally reused another request's statistics"
    IO.println "PASS actual indexed matching uses demanded weights only: eager match/context equivalence, dormant metadata untouched, negative frequency reuse without reads, fresh request isolation and native candidate admission"
    -- This candidate has a source-qualified handle, not a reconstructed Value.
    -- Forbid every owner Value frame; selected evidence byte ranges stay legal.
    let referenced : IndexedHandoff.CandidateRef IndexedHandoff.ReferenceOwner := {
      reader, owner, relation, outcome := envelope.outcome,
      edge := ⟨saved.head, relation⟩, subject := candidate.subject }
    let referenceReads ← IO.mkRef 0
    let evidenceReads ← IO.mkRef 0
    let referenceBudget ← IO.mkRef ({observe := fun ref => do
      check (ref != relation && ref != envelope.work && ref != envelope.outcome)
        "reference matcher reconstructed an owner Value"
      referenceReads.modify (· + 1)
      if ref == bodyRef then evidenceReads.modify (· + 1)} : IndexedHandoff.Budget)
    let referenceCache ← IndexedHandoff.FrequencyCache.create [reader]
    for (query, evidence) in [(queried, none), (work, some "clocks 時計")] do
      let nativeMatches ← IndexedHandoff.matchCandidateWith referenceBudget referenceCache
        (fun _ => pure true) (fun a b => pure (quotient.toEquality.same a b))
        referenced (.text query) query evidence true
      let expectedMatches := Matcher.matchCandidatesIn LogicalText.logicalNormalizer quotient
        (corpus.environment quotient) [candidate] (.text query) query evidence {} true
      check (!nativeMatches.isEmpty && nativeMatches.length == expectedMatches.length)
        "reference owner changed match count or multiplicity"
      for (actual, expected) in nativeMatches.zip expectedMatches do
        check (actual.edge == (⟨saved.head, relation⟩ : IndexedHandoff.ReferenceOwner))
          "reference matcher changed the owner source generation"
        let rebound := actual.mapOwner (fun _ => edge)
        check (rebound.demand == expected.demand && rebound.edge.relation == expected.edge.relation &&
          decide (rebound.work = expected.work) && decide (rebound.context = expected.context) &&
          rebound.retrieved == expected.retrieved && actual.automatic == expected.automatic &&
          decide (actual.judgment.direction = expected.judgment.direction) &&
          actual.judgment.reusableOutcome == expected.judgment.reusableOutcome &&
          decide (actual.applicability = expected.applicability) &&
          actual.projectionWork == expected.projectionWork &&
          decide (actual.outcomeProjection = expected.outcomeProjection))
          "reference matcher changed ordered matching, completion or projection"
    check ((← referenceReads.get) > 0 && (← evidenceReads.get) > 0)
      "reference matching fixture did not read required indexed evidence"
    let stopped ← IO.mkRef false
    let stoppedBudget ← IO.mkRef ({observe := fun _ => do
      check (!(← stopped.get)) "reference matcher read after unresolved equality"} : IndexedHandoff.Budget)
    rejects (IndexedHandoff.matchCandidateWith stoppedBudget
      (← IndexedHandoff.FrequencyCache.create [reader]) (fun _ => pure true)
      (fun _ _ => do stopped.set true; throw (IO.userError "pending scoped equality"))
      referenced (.text queried) queried none true) "pending scoped equality"
    check (← stopped.get) "reference matching never requested equality"
    IO.println "PASS reference-owned production matcher: no owner Value reads, exact eager order/multiplicity/decisions, grounded evidence reads, source-qualified handles and unresolved equality propagation"
    let escaped ← try
      ReadView.withOpen db.directory fun view => do
        check (view.head == saved.head) "read-only connection changed the head"
        let admitted ← NativeSource.openOwnerWith view.head view.store view.get owner
        let request : NativeSource.Request := ⟨work, directory.toString, work, none⟩
        let mut cursor := admitted.start request
        let mut assessment := none
        for _ in [:8] do
          match ← NativeSource.sourcePageWith view.head view.store admitted request 4096 1 cursor with
          | .pending next => cursor := next
          | .complete result => assessment := some result; break
          | .blocked .. => throw (IO.userError "small source metadata was blocked")
        let some assessed := assessment | throw (IO.userError "source metadata did not complete")
        check (assessed.accepts == policy.accepts edge && assessed.certifies == policy.certifies edge)
          "read-only source policy differs from production"
        let subject := Matcher.WorkSubject.compile LogicalText.logicalNormalizer work candidate.native
        let matched ← IndexedWork.evaluateResolvedWith view.store view.get owner (fun a b => pure (quotient.toEquality.same a b))
          true subject (.text work) work (some "clocks 時計") true false 256
        let actual := IndexedSource.apply assessed matched.hits
        check (!actual.isEmpty && actual.length == reference.length) "read-only matching lost candidates"
        for (found, expected) in actual.zip reference do
          check (decide (found.aligned.work = expected.work) && found.aligned.retrieved == expected.retrieved)
            "read-only Work result changed"
          let .complete context := found.context | throw (IO.userError "small context unresolved")
          check (decide (context = expected.context)) "read-only context changed"
        let unknown := Matcher.compile LogicalText.logicalNormalizer "unseen unique term"
        let negative ← IndexedEvidence.reverseWith view.store view.get owner unknown
          (fun term => pure (IndexedWork.groundingWeight term))
        check negative.isNone "absent query invented evidence"
        let expectedKey ← IO.ofExcept (bytesReference view.store.blockBytes "clocks".toUTF8)
        let substituted : ObjectStore := {view.store with get := fun ref => do
          if ref == expectedKey then pure (.data "another word".toUTF8) else view.store.get ref }
        rejects (IndexedWork.readWeight substituted view.get 1 (← IO.mkRef {}) "clocks")
          "lookup key content differs"
        rejects (view.store.put (.data "not authorized".toUTF8)) "cannot write"
        pure view.store
    finally db.session.check
    rejects (escaped.get relation) "view is closed"
    let after ← Segment.readManifest db.directory
    check (before == after && (← db.head) == saved.head)
      "read-only search wrote query terms, allocated source pins/leases or changed the head"
    IO.println "PASS read-only source admission, freshness policy, Work and forward/reverse matching under a held source writer; zero source writes/pins/leases"

    let longTerm := String.ofList (List.replicate 4097 'z')
    let written ← store.putBytes longTerm.toUTF8
    let query := Matcher.compile LogicalText.logicalNormalizer longTerm
    ReadView.withOpen db.directory fun view => do
      let terms ← IndexedContext.prepare view.store query.logical.units
      check (terms.length == 1 && terms.head?.any (·.ref == written))
        "multi-block read-only term key differs from its streamed index key"
    IO.println "PASS read-only lookup keys retain canonical multi-block identity; no fake object existence is assumed"

    -- A writer's private append does not obstruct or leak into a reader.
    db.session.stage fun stage => do
      let privateRef ← stage.store.put (.data "private staged source".toUTF8)
      ReadView.withOpen db.directory fun view => do
        check (view.head == saved.head) "staging replaced the known head"
        rejects (view.store.get privateRef) "missing"
    IO.println "PASS reader remains usable during staged writes; private pages stay invisible and escaped capabilities close"

def missing (directory : System.FilePath) : IO Unit := do
  let absent := directory / "not-created"
  rejects (ReadView.withOpen absent fun _ => pure ()) "missing"
  check (!(← absent.pathExists)) "read created a missing authority"
  let foreign := directory / "foreign"
  FileSystem.durableDirectory foreign
  let bytes := Segment.Manifest.encode {format := "foreign-format"}
  IO.FS.writeBinFile (foreign / "pack.json") bytes
  rejects (ReadView.withOpen foreign fun _ => pure ()) "invalid"
  check ((← FileSystem.boundedBytes (foreign / "pack.json") 4096) == bytes) "reader rewrote a foreign format"
  IO.println "PASS missing and foreign databases are not created, adopted or migrated by search"

def nativeRendering (directory : System.FilePath) : IO Unit := do
  DB.Database.withOpen (directory / "render") fun db => do
    let bytes := ByteArray.mk (Array.ofFn (n := 4097) fun i => UInt8.ofNat (i.val % 256))
    let atom := Value.atom bytes
    let values := [Value.text "", atom] ++
      [Value.text "plain text", Value.text "é時計🪺", Value.text
        (String.ofList (List.replicate 1025 '🪺'))] ++
      [Operator.all, .outcome, .occurrence, .inquiry, .receipt].map (fun op =>
        Value.applyList op [.semantic (.text "時計\n\"sample\""), .exact
          (.applyList .receipt [.semantic (.text "nested"), .exact (.text "source")])])
    let store := db.objects.store
    let memo ← IO.mkRef {}
    let refs ← values.mapM (GraphCodec.writeValue store memo)
    let large ← GraphCodec.writeValue store memo (.atom (ByteArray.mk (Array.replicate 4096 97)))
    let some payload ← NativeFrame.loadAtom store large | throw (IO.userError "no rendering payload")
    let mut tx := Transaction.begin (← db.snapshot)
    for (ref, index) in (refs ++ [large]).zipIdx do
      tx ← tx.set ("render-fixture-" ++ toString index) (some ref)
    let snapshot ← tx.commit
    let before ← Segment.readManifest db.directory
    ReadView.withOpen db.directory fun view => do
      check (view.head == snapshot.head) "rendering snapshot changed"
      for (value, ref) in values.zip refs do
        let encoded := ValueJson.encode value
        check ((← NativeJson.render view.store ref encoded.length) == some encoded)
          "native JSON differs from complete ValueJson, including byte-page boundaries"
        check ((← NativeJson.render view.store ref (encoded.length - 1)).isNone)
          "undersized native JSON renderer returned a partial root"
        let readable := Plugin.readable value
        for limit in [0, readable.length - 1, readable.length, readable.length + 1] do
          let shown ← NativeReadable.render view.store ref limit
          let expected := if readable.length ≤ limit then some readable else none
          check (shown.map (·.value) == expected)
            "native readable text differs from full readable encoding or complete-item budgeting"
      let guarded := {view.store with get := fun ref => do
        check (ref != payload) "oversized Atom payload was opened"
        view.store.get ref}
      check ((← NativeJson.render guarded large 512).isNone)
        "oversized Atom was not excluded by its stored length"
      check ((← NativeReadable.render guarded large 512).isNone)
        "oversized readable Atom opened its body or returned a truncated result"
      let some first := refs.head? | throw (IO.userError "missing rendering fixture")
      let corrupt := {view.store with get := fun ref => do
        if ref == first then pure (.record "corrupt" []) else view.store.get ref}
      rejects (NativeJson.render corrupt first 512) "invalid Value record"
      rejects (NativeReadable.render corrupt first 512) "invalid Value record"
    check ((← Segment.readManifest db.directory) == before)
      "native rendering mutated the source database"
    IO.println "PASS bounded native JSON/readable text: every operator, Semantic/Exact order, nested/empty/binary Values, Unicode character budgets, exact/undersized output, 4096-byte range splits, no oversized-body reads, corruption propagation and no writes"

def persistedComparisons (directory : System.FilePath) : IO Unit := do
  Database.withOpen (directory / "compared-source") fun db => do
    let value := Value.text (String.ofList (List.replicate 257 'q') ++ "時計")
    let left ← GraphCodec.writeValue {db.objects.store with blockBytes := 64} (← IO.mkRef {}) value
    let right ← GraphCodec.writeValue {db.objects.store with blockBytes := 96} (← IO.mkRef {}) value
    let different ← GraphCodec.writeValue {db.objects.store with blockBytes := 96} (← IO.mkRef {})
      (.text (String.ofList (List.replicate 257 'q') ++ "時雨"))
    let mut tx := Transaction.begin (← db.snapshot)
    for (ref, index) in [left, right, different].zipIdx do
      tx ← tx.set ("comparison-source-" ++ toString index) (some ref)
    let snapshot ← tx.commit
    let before ← Segment.readManifest db.directory
    let config : SourceComparison.Config := ⟨directory / "comparisons", 1⟩
    let binding : SourceComparison.Binding := ⟨snapshot.head.identity, .value left right⟩
    ReadView.withOpen db.directory fun view => do
      let first ← SourceComparison.compare config view.head.identity view.store left right
      check first.isNone "incomplete source comparison returned a Boolean"
      let saved ← Database.withOpen config.directory fun scratch => SourceComparison.read scratch binding
      let some (.pending cursor) := saved | throw (IO.userError "comparison page was not checkpointed")
      let encoded := (toJson cursor).compress
      check (encoded.utf8ByteSize < 4096) "comparison checkpoint retained a resident worklist"
      let failed : ObjectStore := {view.store with get := fun _ => throw (IO.userError "injected comparison read failure")}
      rejects (SourceComparison.compare config view.head.identity failed left right) "injected comparison read failure"
      let restored ← Database.withOpen config.directory fun scratch => SourceComparison.read scratch binding
      let some (.pending still) := restored | throw (IO.userError "failed page lost the previous checkpoint")
      check ((toJson still).compress == encoded) "failed comparison page replaced known progress"
      let finish := fun (other : ObjectRef) => do
        let mut answer := none
        let mut pages := 0
        while answer.isNone && pages < 256 do
          let reads ← IO.mkRef 0
          let counted : ObjectStore := {view.store with get := fun ref => do
            reads.modify (· + 1)
            view.store.get ref}
          let allowance ← IO.mkRef ({bytes := 0} : IndexedHandoff.Budget)
          let streamed := IndexedHandoff.boundedStore counted allowance .streaming
          answer ← SourceComparison.compare config view.head.identity streamed left other
          check ((← reads.get) ≤ 2) "source comparison exceeded its one-step source-read bound"
          check ((← allowance.get).bytes == 0) "streaming equality consumed retained-Value allowance"
          pages := pages + 1
        let some equal := answer | throw (IO.userError "comparison did not complete")
        check (pages > 1) "partitioned comparison did not resume"
        pure equal
      check (← finish right) "different chunk layouts lost exact equality"
      check (!(← finish different)) "late byte difference was treated as equal"
      let denied : ObjectStore := {view.store with get := fun _ => throw (IO.userError "completed comparison reread source")}
      let warmHead ← Database.withOpen config.directory fun scratch => scratch.head
      check ((← SourceComparison.compare config view.head.identity denied left right) == some true &&
        (← SourceComparison.compare config view.head.identity denied left different) == some false)
        "completed positive/negative decisions did not survive reopen"
      let afterWarm ← Database.withOpen config.directory fun scratch => scratch.head
      check (warmHead == afterWarm) "warm comparison rewrote its checkpoint"
      rejects (SourceComparison.compare config "different-source" denied left right) "completed comparison reread source"
      Database.withOpen config.directory fun scratch => do
        let start ← IO.monoMsNow
        check ((← SourceComparison.compare config view.head.identity denied left right) == some true)
          "warm comparison needed the held scratch writer"
        rejects (SourceComparison.compare config view.head.identity view.store right left) "checkpoint busy"
        check ((← IO.monoMsNow) - start < 1000) "comparison waited for the scratch writer"
        let damaged ← scratch.objects.store.put (.record "bad derived result" [])
        let tx ← (Transaction.begin (← scratch.snapshot)).tableSet SourceComparison.table binding.key (some damaged)
        let _ ← tx.commit
        pure ()
      check ((← SourceComparison.compare config view.head.identity view.store left right).isNone)
        "damaged cache was treated as complete instead of recomputing"
      check (← finish right) "damaged comparison entry permanently prevented recovery"
    check ((← Segment.readManifest db.directory) == before)
      "persistent comparison wrote to its source authority"
    IO.println "PASS per-chat persisted comparisons: exact partitions/late mismatch, bounded pages, reopen/resume, failed-page rollback, positive/negative reuse without source reads, warm reads under held writer, source isolation, non-waiting cold contention and damaged-entry recomputation"

end ReadOnlySearchTests

def main : IO UInt32 := do
  Eggshell.TestResources.requireFixture 32768 128
  let directory ← IO.FS.realPath (← IO.FS.createTempDir)
  try
    ReadOnlySearchTests.run directory
    ReadOnlySearchTests.missing directory
    ReadOnlySearchTests.nativeRendering directory
    ReadOnlySearchTests.persistedComparisons directory
    pure 0
  finally IO.FS.removeDirAll directory

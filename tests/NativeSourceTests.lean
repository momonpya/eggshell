module
public import Eggshell.DB.IndexedSource
public import Eggshell.DB.NativeDirectory
public import Eggshell.DB.SourceMetadata
public import Eggshell.IndexedObservation
public import Eggshell.SourceVerification
public import Eggshell.SourceComparison
public import tests.ResourceGuard
public meta import Lean

public section
namespace NativeSourceTests
open Lean Eggshell Eggshell.Storage Eggshell.Plugin Eggshell.DB
open NativeSource

run_meta do
  for name in #[``NativeSource.prefix_exact, ``NativeSource.prefix_reads_bounded, ``NativeSource.prefix_decode_exact,
      ``NativeSource.native_cwd_exact, ``NativeSource.native_certificate_exact,
      ``NativeSource.readEvidenceM_absent, ``NativeSource.readEvidenceM_unresolved,
      ``NativeSource.readEvidenceM_rejected, ``NativeSource.decode_map,
      ``NativeSource.readEvidenceM_map, ``NativeSource.readEvidenceM_pure,
      ``NativeSource.metadataEvidence_reference, ``NativeSource.readEvidenceM_reference,
      ``NativeSource.readEvidenceM_interpreted, ``NativeSource.prefix_metadata_interpreted,
      ``NativeSource.prefix_evidence_reference, ``NativeSource.sourcePage_metadata_reference,
      ``NativeSource.Summary.fold_exact, ``NativeSource.native_policy_exact,
      ``NativeSource.unknown_cannot_certify, ``NativeSource.cursor_preserves_request,
      ``NativeSource.unchanged_owner_resumes, ``NativeSource.foreign_database_rejected,
      ``NativeSource.different_owner_rejected,
      ``NativeSource.changed_verification_rejected, ``NativeSource.consume_preserves_binding,
      ``NativeSource.sourcePage_zero, ``NativeSource.sourcePage_blocked,
      ``NativeSource.sourcePage_add, ``NativeSource.sourcePage_complete,
      ``NativeDirectory.meet_sound, ``NativeDirectory.State.fold_refines,
      ``NativeDirectory.State.fold_sound, ``NativeDirectory.source_policy_exact,
      ``NativeDirectory.native_policy_exact, ``NativeDirectory.never_certifies,
      ``NativeDirectory.parent_decode_bounded, ``NativeDirectory.parent_prefix_exact,
      ``NativeDirectory.parent_cwd_exact, ``NativeDirectory.directory_precedence,
      ``NativeDirectory.native_directory_wins, ``NativeDirectory.directory_policy_exact,
      ``Matcher.Match.automatic_reference, ``IndexedSource.applyMatch_exact,
      ``IndexedSource.apply_exact, ``IndexedSource.uncertified_is_advisory,
      ``IndexedSource.unresolved_preserved] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (reason : String) : IO Unit := do
  let result ← try let _ ← action; pure none catch error => pure (some error.toString)
  check (result.any (·.contains reason)) s!"expected {reason}, got {result}"

def reader (path contents : String) : ToolEvent := {
  name := "read_file", useId := "use-1",
  input := (Json.mkObj [("path", .str path)]).compress, response := (Json.str contents).compress }

def edgeFor (cwd : String) (tool : ToolEvent) : IO OutcomeEdge := do
  let some edge := OutcomeEdge.fromValue?
    (compileOperationOutcomes (.text "session") (.text "turn") tool cwd).2 |
      throw (IO.userError "invalid native edge")
  pure edge

def pureSchema : IO Unit := do
  let tool := reader "src/clock.c" "clock source evidence"
  let work := canonicalToolWork tool
  let some certificate := Freshness.observed "/old" tool.name tool.input tool.response |
    throw (IO.userError "fixture has no certificate")
  let variants : List Value := [
    .text (toJson certificate).compress,
    .text (toJson {certificate with relative := "src/other.c"}).compress,
    .text (toJson {certificate with reader := "Read"}).compress,
    .text (toJson {certificate with content := {certificate.content with digest := "invalid"}}).compress,
    .text "not JSON", .apply .occurrence .nil]
  let mut count := 0
  for width in [:13] do
    for cert in variants do
      let exact := ((List.replicate width (.text "opaque")).set 3 (.text "/old")).set 4 cert
      let occurrence := NativeSource.nativeOccurrence (.text work) (.text "result") exact
      let edge := OutcomeEdge.make (.text work) (.text "result") [occurrence]
        (by simp) (by simp [maxOutcomeObservations])
      let refs := [.semantic edge.outcome, .semantic edge.work] ++ exact.map Ref.exact
      check (decide ((NativeSource.decode refs).bind (cwdFrom Matcher.atomText?) =
        SourceBoundary.nativeCwd edge occurrence)) "indexed cwd schema differs from production"
      check (decide ((NativeSource.decode refs).bind (certificateFrom Matcher.atomText? work) =
        SourceBoundary.recordedFreshness edge occurrence)) "indexed certificate schema differs from production"
      let parentRefs := [.semantic edge.work, .semantic edge.outcome] ++ exact.map Ref.exact
      let parent := NativeSource.nativeOccurrence edge.outcome edge.work exact
      check (decide ((NativeDirectory.decodeParent parentRefs).bind (fun item => Matcher.atomText? item.cwd) =
        SourceBoundary.parentCwd edge parent)) "indexed parent source schema differs from production"
      for observation in [occurrence, parent, .text "not an occurrence",
          .applyList .occurrence (Ref.exact edge.outcome :: refs.tail),
          .applyList .occurrence (Ref.semantic (.text "foreign result") :: refs.tail),
          .applyList .occurrence (refs ++ [Ref.semantic (.text "extra meaning")])] do
        for certificate in [false, true] do
          let actual ← readEvidenceM (ε := String) (occurrenceMetadata observation) work
            (fun metadata => pure (.ok (orientation edge metadata)))
            (fun value => pure (.ok (Matcher.atomText? value))) certificate
          let expected : Evidence := ⟨SourceBoundary.nativeCwd edge observation,
            if certificate then SourceBoundary.recordedFreshness edge observation else none⟩
          check (match actual with | .ok evidence => evidence == expected | .error _ => false)
            "executed metadata decision differs for malformed/reversed/foreign observation"
      count := count + 1
  IO.println s!"PASS {count} source schemas and {count * 12} executed metadata decisions: legacy/current arities, malformed/reversed/foreign observations, both certificate modes"

structure DecisionCase where
  name : String
  metadata : Option (Metadata Nat) := some ⟨0, 1, some 2, some 3⟩
  orient : Except String Bool := .ok true
  cwd : Except String (Option String) := .ok (some "/old")
  encoded : Except String (Option String) := .ok (some "invalid certificate")
  certificate : Bool := true
  work : String
  expected : Except String Evidence
  effects : List Nat

/-- Pending work must survive exactly at its failing dependency. Also check
that rejected orientation, missing cwd and directory-only admission cannot
read a certificate or any unselected metadata field. -/
def decisionEffects : IO Unit := do
  let tool := reader "src/clock.c" "clock source evidence"
  let work := canonicalToolWork tool
  let some certificate := Freshness.observed "/old" tool.name tool.input tool.response |
    throw (IO.userError "decision fixture has no certificate")
  let empty : Evidence := ⟨none, none⟩
  let directory : Evidence := ⟨some "/old", none⟩
  let cases : List DecisionCase := [
    {name := "missing schema", metadata := none, work, expected := .ok empty, effects := []},
    {name := "pending orientation", orient := .error "pending equality", work,
      expected := .error "pending equality", effects := [0]},
    {name := "wrong orientation", orient := .ok false, work, expected := .ok empty, effects := [0]},
    {name := "pending cwd", cwd := .error "pending metadata", work,
      expected := .error "pending metadata", effects := [0, 2]},
    {name := "invalid cwd", cwd := .ok none, work, expected := .ok empty, effects := [0, 2]},
    {name := "directory mode", certificate := false, work, expected := .ok directory, effects := [0, 2]},
    {name := "absent certificate", metadata := some ⟨0, 1, some 2, none⟩,
      work, expected := .ok directory, effects := [0, 2]},
    {name := "unsupported dependency", work := "free text", expected := .ok directory, effects := [0, 2]},
    {name := "pending certificate", encoded := .error "pending certificate", work,
      expected := .error "pending certificate", effects := [0, 2, 3]},
    {name := "invalid certificate", work, expected := .ok directory, effects := [0, 2, 3]},
    {name := "verified certificate", encoded := .ok (some (toJson certificate).compress), work,
      expected := .ok ⟨some "/old", some certificate⟩, effects := [0, 2, 3]},
    {name := "unscoped legacy", metadata := some ⟨0, 1, none, none⟩,
      work, expected := .ok ⟨some "", none⟩, effects := [0]}]
  for entry in cases do
    let effects ← IO.mkRef ([] : List Nat)
    let actual ← readEvidenceM entry.metadata entry.work
      (fun _ => do effects.modify (· ++ [0]); pure entry.orient)
      (fun ref => do
        effects.modify (· ++ [ref])
        match ref with
        | 2 => pure entry.cwd
        | 3 => pure entry.encoded
        | _ => throw (IO.userError "decision opened a Work/Outcome or unrelated metadata field"))
      entry.certificate
    let agrees := match actual, entry.expected with
      | .ok actual, .ok expected => actual == expected
      | .error actual, .error expected => actual == expected
      | _, _ => false
    check agrees s!"decision result: {entry.name}"
    check ((← effects.get) == entry.effects) s!"decision dependency order: {entry.name}"
  IO.println "PASS metadata decision effects: 12 error/pending/absent/orientation/certificate cases; no unrequested reads"

def descendants (store : ObjectStore) (root : ObjectRef) : IO (List ObjectRef) := do
  let mut todo := [root]
  let mut seen := []
  while !todo.isEmpty do
    let head :: rest := todo | break
    todo := rest
    seen := head :: seen
    if let .branch a b ← store.get head then todo := a :: b :: todo
  pure seen

def insert (db : Database) (edge : OutcomeEdge) (source : MemoryIndex.Source) :
    IO (Snapshot × ObjectRef × MemoryIndex.Document) := do
  let store := db.objects.store
  let some work := Matcher.atomText? edge.work | throw (IO.userError "fixture Work is not text")
  let some body := Matcher.atomText? edge.outcome | throw (IO.userError "fixture Outcome is not text")
  let doc : MemoryIndex.Document := {
    source, work := ← putBytes store work.toUTF8, body := ← putBytes store body.toUTF8,
    relation := ← GraphCodec.writeValue store (← IO.mkRef {}) edge.relation }
  let indexed ← TextIndex.ingest (Transaction.begin (← db.snapshot)) doc
  let saved ← indexed.commit
  let builder ← MemoryIndex.begin (Transaction.begin saved) doc
  pure (saved, builder.owner, doc)

def resolve (snapshot : Snapshot) (store : ObjectStore) (owner : Owner)
    (work cwd current : String) (checked : Option Freshness.Certificate) : IO Assessment := do
  let request : NativeSource.Request := ⟨work, cwd, current, checked⟩
  let mut cursor := owner.start request
  repeat
    let restored : NativeSource.Cursor ← IO.ofExcept (fromJson? (toJson cursor))
    match ← sourcePageWith snapshot.head store owner request 16384 1 restored with
    | .pending next => cursor := next
    | .complete result => return result
    | .blocked _ _ => throw (IO.userError "source fixture unexpectedly requires deferred metadata/equality")

def reference (cwd current : String) (checked : Option Freshness.Certificate) (edge : OutcomeEdge) : Assessment :=
  let policy := SourceBoundary.policy cwd current true checked
  ⟨policy.accepts edge, policy.certifies edge⟩

def checkedSource (cache cwd : System.FilePath) (work : String) : IO (Option Freshness.Certificate) := do
  let some checked ← SourceVerification.inspectCurrent cache cwd.toString work 10000 |
    throw (IO.userError "resumable source verification failed")
  let confirmed ← checked.recheck
  check (confirmed == checked.certificate && confirmed.isSome)
    "source changed before indexed policy evaluation"
  let reference ← SourceBoundary.inspectCurrent cwd.toString work 10000
  check (confirmed == reference) "resumable source certificate differs from full scan"
  pure confirmed

def compareDelivery (snapshot : Snapshot) (store : ObjectStore) (owner : Owner)
    (work cwd : String) (checked : Option Freshness.Certificate) (edge : OutcomeEdge) : IO Unit := do
  let source ← resolve snapshot store owner work cwd work checked
  let some candidate := Matcher.Corpus.compileCandidate LogicalText.logicalNormalizer edge |
    throw (IO.userError "source fixture has no reference candidate")
  let quotient : Eggshell.Quotient := ⟨[], {}, RepresentativeIndex.empty_sound⟩
  let corpus := Matcher.Corpus.fromCandidates [candidate] [edge.work]
  let subject := Matcher.WorkSubject.compile LogicalText.logicalNormalizer work true
  let getKey := fun key => DB.get store snapshot.head.root (bits key.toUTF8)
  let aligned ← IndexedWork.evaluateResolvedWith store getKey owner.document (fun a b => pure (quotient.toEquality.same a b)) true
    subject (.text work) work (some "LIMIT_TEN 時計 source") true false 16384
  let actual := IndexedSource.apply source aligned.hits
  let full := Matcher.matchCandidatesIn LogicalText.logicalNormalizer quotient (corpus.environment quotient)
    [candidate] (.text work) work (some "LIMIT_TEN 時計 source") {} true
  check (!full.isEmpty) "source delivery fixture has no baseline match"
  let expected := (SourceBoundary.policy cwd work true checked).apply full
  check (actual.length == expected.length) "source policy changed indexed delivery count"
  for (actual, expected) in actual.zip expected do
    check (decide (actual.aligned.work = expected.work) && actual.aligned.retrieved == expected.retrieved)
      "source policy changed Work alignment or advisory marking"
    match actual.context with
    | .overBudget => throw (IO.userError "small source delivery is unexpectedly unresolved")
    | .complete context => check (decide (context = expected.context)) "source policy changed evidence"

def sourceCases (directory : System.FilePath) : IO Unit := do
  let old := directory / "original"
  let moved := directory / "relocated"
  IO.FS.createDirAll (old / "src")
  IO.FS.createDirAll (moved / "src")
  let contents := String.ofList (List.replicate 8191 ' ') ++ "LIMIT_TEN 時計 source\n"
  IO.FS.writeFile (old / "src/clock.c") contents
  IO.FS.writeFile (moved / "src/clock.c") contents
  let tool := reader "src/clock.c" contents
  let edge ← edgeFor old.toString tool
  let work := canonicalToolWork tool
  Database.withOpen (directory / "native-source.db") fun db => do
    let (saved, document, doc) ← insert db edge ⟨"team", "source", none⟩
    let store := db.objects.store
    let forbidden := (← descendants store doc.work) ++ (← descendants store doc.body)
    let reads ← IO.mkRef 0
    let guarded : ObjectStore := {store with get := fun ref => do
      check (!forbidden.contains ref) "source policy read the Work/Outcome payload tree"
      reads.modify (· + 1)
      store.get ref }
    let getKey := fun key => DB.get guarded saved.head.root (bits key.toUTF8)
    let owner ← openOwnerWith saved.head guarded getKey document
    for cwd in [old, moved] do
      let checked ← checkedSource (directory / "source-checks") cwd work
      let actual ← resolve saved guarded owner work cwd.toString work checked
      check (actual == reference cwd.toString work checked edge && actual.accepts && actual.certifies)
        "portable current source failed exact metadata certification"
      compareDelivery saved guarded owner work cwd.toString checked edge
    IO.println "PASS native indexed owner -> metadata-only policy: original and relocated files certify without Work/Outcome reads"

    IO.FS.writeFile (moved / "src/clock.c") "LIMIT_TWENTY source\n"
    let changed ← checkedSource (directory / "source-checks") moved work
    let foreign ← resolve saved guarded owner work moved.toString work changed
    check (foreign == reference moved.toString work changed edge && !foreign.accepts && !foreign.certifies)
      "changed product source crossed the portable source boundary"
    compareDelivery saved guarded owner work moved.toString changed edge
    IO.FS.writeFile (old / "src/clock.c") "LIMIT_TWENTY source\n"
    let changed ← checkedSource (directory / "source-checks") old work
    for verification in [changed, none] do
      let actual ← resolve saved guarded owner work old.toString work verification
      check (actual == reference old.toString work verification edge && actual.accepts && !actual.certifies)
        "stale/unknown source was either erased or certified as current"
      compareDelivery saved guarded owner work old.toString verification edge
    IO.println "PASS indexed matching + freshness policy equals production: current/relocated, changed and unknown; no Work/Outcome payload reads"

    let before ← reads.get
    let request : NativeSource.Request := ⟨work, old.toString, work, none⟩
    let initial := owner.start request
    let .pending zero ← sourcePageWith saved.head guarded owner request 16384 0 initial |
      throw (IO.userError "zero steps manufactured a completed source result")
    check ((toJson zero).compress == (toJson initial).compress && (← reads.get) == before)
      "zero-step source probe performed IO or lost state"
    let .blocked blocked (.overBudget _) ←
      sourcePageWith saved.head guarded owner request 1 1 initial |
        throw (IO.userError "oversized cwd was truncated or silently accepted")
    check ((toJson blocked).compress == (toJson initial).compress)
      "blocked source observation was skipped"
    let recovered ← resolve saved guarded owner work old.toString work none
    check (recovered.accepts && !recovered.certifies) "metadata retry lost stale history"
    let .pending savedPrefix ← sourcePageWith saved.head guarded owner request 16384 1 initial |
      throw (IO.userError "source prefix unexpectedly completed in one step")
    let unrelated ← (← (Transaction.begin saved).set "source-test-unrelated" (some document)).commit
    let readmitted ← openOwner unrelated document
    let prefixReads ← reads.get
    let .complete reused ← sourcePageWith unrelated.head guarded readmitted request 16384 1 savedPrefix |
      throw (IO.userError "unrelated update discarded the source prefix")
    check (reused == recovered && (← reads.get) == prefixReads + 1)
      "unrelated update changed policy or reread an observed source"
    rejects (sourcePage unrelated owner request 16384 1 savedPrefix)
      "source cursor belongs to another snapshot"
    let foreignHead := {unrelated.head with identity := "another-database"}
    rejects (sourcePageWith foreignHead guarded {readmitted with snapshot := foreignHead}
      request 16384 1 savedPrefix) "source cursor belongs to another snapshot"
    let retracted ← (← MemoryIndex.retract (Transaction.begin unrelated) document).commit
    rejects (openOwner retracted document) "source owner is absent or retracted"
    rejects (sourcePage retracted owner request 16384 1 initial)
      "source cursor belongs to another snapshot"
    rejects (sourcePage saved owner {request with checked := changed} 16384 1 initial)
      "source cursor belongs to another snapshot, owner or request"
    rejects (sourcePage saved owner {request with cwd := moved.toString} 16384 1 initial)
      "source cursor belongs to another snapshot, owner or request"
    let original ← resolve saved guarded owner work old.toString work none
    check (original == recovered) "later retraction mutated the known snapshot"
    IO.println "PASS bounded source pages: zero IO at zero steps, blocked metadata resumes, unrelated commits retain progress with one suffix read, fresh admission/retraction/foreign-DB checks and immutable history"

def agreementCases (directory : System.FilePath) : IO Unit := do
  let cwd := "/recorded/project"
  let tool := reader "src/clock.c" "evidence"
  let a := nativeOccurrence (.text "session-a") (.text "turn") tool cwd
  let b := nativeOccurrence (.text "session-b") (.text "turn") tool "/another/project"
  let make := fun observations => do
    if nodup : observations.Nodup then
      if bound : observations.length ≤ maxOutcomeObservations then
        pure (OutcomeEdge.make (.text (canonicalToolWork tool)) (.text (canonicalJson tool.response))
          observations nodup bound)
      else throw (IO.userError "fixture too wide")
    else throw (IO.userError "fixture observations not distinct")
  Database.withOpen (directory / "multiple-source.db") fun db => do
    for observations in [[], [a], [a, b]] do
      let edge ← make observations
      let (snapshot, document, _) ← insert db edge ⟨"team", toString observations.length, none⟩
      let owner ← openOwner snapshot document
      let actual ← resolve snapshot db.objects.store owner (canonicalToolWork tool) cwd
        (canonicalToolWork tool) none
      check (actual == reference cwd (canonicalToolWork tool) none edge)
        "one matching observation outvoted conflicting or missing source evidence"
  IO.println "PASS all-observation aggregation: empty, matching and conflicting origins equal the production policy"

def directoryCases (directory : System.FilePath) : IO Unit := do
  let cwd := "/recorded/project"
  let tool := reader "src/clock.c" "directory evidence"
  let original ← edgeFor cwd tool
  let foreign ← edgeFor "/another/project" tool
  let some native := original.observations.head? | throw (IO.userError "missing native occurrence")
  let some other := foreign.observations.head? | throw (IO.userError "missing foreign occurrence")
  let parent := Value.applyList .occurrence [
    .semantic original.work, .semantic original.outcome,
    .exact (.text "session"), .exact (.text "turn"), .exact (.text cwd)]
  let unknown := Value.text "unknown source metadata"
  let variants := [[], [native], [other], [native, other], [unknown], [native, unknown],
    [other, unknown], [unknown, other], [parent]]
  Database.withOpen (directory / "directory-source.db") fun db => do
    for (observations, index) in variants.zipIdx do
      let edge ← if distinct : observations.Nodup then
          if bound : observations.length ≤ maxOutcomeObservations then
            pure (OutcomeEdge.make original.work original.outcome observations distinct bound)
          else throw (IO.userError "directory fixture too wide")
        else throw (IO.userError "directory fixture duplicated an observation")
      let (snapshot, document, doc) ← insert db edge ⟨"directory", toString index, none⟩
      let store := db.objects.store
      let forbidden ← IO.mkRef ((← descendants store doc.work) ++ (← descendants store doc.body))
      -- A free-text directory decision must not even open the certificate's
      -- Value frame; no digest is relevant to this advisory-only source policy.
      for observation in observations do
        let ref ← GraphCodec.writeValue store (← IO.mkRef {}) observation
        if let .ok (.apply .occurrence args) := GraphCodec.ValueFrame.decode (← store.get ref) then
          let projection ← NativeSource.prefixM (NativeStream.load store) NativeSource.metadataArity args
          if let some metadata := projection.items.bind NativeSource.decode then
            if let some certificate := metadata.certificate then forbidden.modify (certificate :: ·)
      let guarded := {store with get := fun ref => do
        check (!(← forbidden.get).contains ref) "directory assessment read Work/Outcome or certificate"
        store.get ref}
      let owner ← NativeSource.openOwnerWith snapshot.head guarded snapshot.get document
      for current in [cwd, "/another/project", "relative"] do
        let result ← NativeDirectory.assess snapshot.head guarded owner current 256
        let expected := (SourceBoundary.policy current "free text" false).accepts edge
        if let some actual := result then
          check (actual.accepts == expected && !actual.certifies)
            "completed directory metadata decision differs from full source policy"
        if current == cwd then
          let known := [0, 1, 2, 3, 6, 7].contains index
          check (result.isSome == known) "unknown directory evidence became a Boolean answer"
        let compare := SourceComparison.compare
          {directory := directory / "parent-comparisons", steps := 1} snapshot.head.identity guarded
        let resolved ← NativeDirectory.assess snapshot.head guarded owner current 256 (some compare)
        if let some actual := resolved then
          check (actual.accepts == expected && !actual.certifies)
            "resolved parent source differs from full source policy"
        if index == 8 then
          check resolved.isSome "parent source metadata still required full Value materialization"
          let unresolved ← NativeDirectory.assess snapshot.head guarded owner current 1 (some compare)
          if current == cwd then check unresolved.isNone "oversized parent directory was decided"
      if index == 1 then
        let unknown ← NativeDirectory.assess snapshot.head guarded owner cwd 1
        check unknown.isNone "oversized source directory became a negative or positive answer"
        rejects (NativeDirectory.assess {snapshot.head with generation := snapshot.head.generation + 1}
          guarded owner cwd 256) "directory owner belongs to another snapshot"
    -- Both orientations match when Work and Outcome are equal. The native
    -- three-field schema records an empty cwd and must outrank the parent cwd.
    let ambiguous := NativeSource.nativeOccurrence original.work original.work
      [.text "session", .text "turn", .text cwd]
    let edge := OutcomeEdge.make original.work original.work [ambiguous]
      (by simp) (by simp [maxOutcomeObservations])
    let (snapshot, document, doc) ← insert db edge ⟨"ambiguous", cwd, none⟩
    let store := db.objects.store
    let forbidden ← descendants store doc.body
    let guarded := {store with get := fun ref => do
      check (!forbidden.contains ref) "ambiguous source read the Work/Outcome payload"
      store.get ref}
    let owner ← NativeSource.openOwnerWith snapshot.head guarded snapshot.get document
    let result ← NativeDirectory.assess snapshot.head guarded owner cwd 256
    check (result == some ⟨false, false⟩ &&
      !(SourceBoundary.policy cwd "free text" false).accepts edge)
      "parent metadata bypassed native-directory precedence"
  IO.println "PASS native directory policy: empty/matching/foreign/mixed/unknown/parent origins, relative cwd, unresolved metadata and generation; no Work/Outcome/certificate reads and no completion authority"

def boundedProbe (directory : System.FilePath) : IO Unit :=
  Database.withOpen (directory / "source-probe.db") fun db => do
    let store := db.objects.store
    for width in [0, 5, 7, 8, 32] do
      let refs := List.replicate width (.exact (.text "opaque metadata: never open this body"))
      let root ← GraphCodec.writeRefs store (← IO.mkRef {}) (Refs.ofList refs)
      let reads ← IO.mkRef 0
      let guarded : ObjectStore := {store with get := fun ref => do
        reads.modify (· + 1)
        check ((← reads.get) ≤ metadataArity + 1) "source schema scanned beyond its fixed arity"
        let object ← store.get ref
        let .ok _ := GraphCodec.RefFrame.decode object |
          throw (IO.userError "metadata prefix opened a Value or payload")
        pure object }
      let actual ← prefixM (NativeStream.load guarded) metadataArity root
      check (actual.reads == (← reads.get) && actual.reads == min (width + 1) (metadataArity + 1))
        "proved reference-read count differs from executed IO"
      check (actual.items.isSome == (width ≤ metadataArity)) "schema overflow silently truncated metadata"
    IO.println "PASS bounded metadata IO: persisted 0/5/7/8/32-field lists, at most eight reference reads, no Values or payloads"

end NativeSourceTests

def main : IO UInt32 := do
  Eggshell.TestResources.requireFixture 32768 128
  NativeSourceTests.pureSchema
  NativeSourceTests.decisionEffects
  let directory ← IO.FS.realPath (← IO.FS.createTempDir)
  try
    NativeSourceTests.sourceCases directory
    NativeSourceTests.agreementCases directory
    NativeSourceTests.directoryCases directory
    NativeSourceTests.boundedProbe directory
    pure 0
  finally IO.FS.removeDirAll directory

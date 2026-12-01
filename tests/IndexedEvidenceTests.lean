module

public import Eggshell.DB.IndexedEvidence
public import Eggshell.DB.IndexProgress
public import tests.ResourceGuard
public meta import Lean

@[expose] public section
namespace IndexedEvidenceTests
open Lean Eggshell Eggshell.Storage Eggshell.LogicalText

run_meta do
  for name in #[``DB.LineIndex.scan_append, ``DB.LineIndex.step_offset,
      ``DB.LineIndex.lowerM_exact, ``DB.LineIndex.selection_rows_bound, ``DB.IndexedEvidence.context_exact,
      ``Matcher.contextAlignment_projector_exact, ``DB.IndexProgress.restore_capture] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

def check (ok : Bool) (message : String) : IO _root_.Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (message : String) : IO _root_.Unit := do
  let failed ← try let _ ← action; pure false catch _ => pure true
  check failed message

def binary : IO _root_.Unit := do
  for size in [0, 1, 2, 3, 7, 8, 31, 32, 255, 256, 2 ^ 128 + 17] do
    for cut in [0, size / 2, size] do
      let reads ← IO.mkRef 0
      let result ← DB.LineIndex.lowerM (m := IO) (fun i => do reads.modify (· + 1); pure (i < cut + 13))
        (size.log2 + 1) 13 size Nat.lt_log2_self
      check (result.position == cut + 13 && (← reads.get) == result.reads && result.reads ≤ size.log2 + 1)
        "binary search changed a cut or exceeded logarithmic read bound"
  IO.println "PASS exact logarithmic line boundaries, empty/end cuts and arbitrary-precision ranks"

def scanner : IO _root_.Unit := do
  let alphabet := ['a', '\\', 'n', '\n', '東']
  let mut words : List (List Char) := [[]]
  let mut tested := 0
  for _ in [:5] do
    for word in words do
      let text := String.ofList word
      let (state, events) := DB.LineIndex.scan {} word
      check (state.offset == text.utf8ByteSize) "line scanner lost UTF-8 byte positions"
      for escaped in [false, true] do
        let lane := if escaped then state.escaped else state.raw
        let rows := (events.filter (·.escaped == escaped)).map (·.line) ++
          [⟨lane.count, lane.start, state.offset⟩]
        let separator := if escaped then "\\n" else "\n"
        let parts := text.splitOn separator
        check (rows.length == parts.length) "line scanner count differs from native splitter"
        let mut offset := 0
        for ((part, row), ordinal) in (parts.zip rows).zipIdx do
          check (row.ordinal == ordinal && row.start == offset && row.stop == offset + part.utf8ByteSize)
            "line scanner boundary differs from native splitter"
          offset := row.stop + separator.utf8ByteSize
      tested := tested + 1
    words := words.flatMap fun word => alphabet.map (word ++ [·])
  IO.println s!"PASS {tested} scanner cases against native splitOn, both separator modes and multibyte offsets"

def prepare (db : DB.Database) (text : String) : IO (DB.Snapshot × ObjectRef × DB.MemoryIndex.Document) := do
  let store := db.objects.store
  let document : DB.MemoryIndex.Document := {
    source := ⟨"test", "source", none⟩
    work := ← DB.putBytes store "inspect source".toUTF8
    body := ← DB.putBytes store text.toUTF8
    relation := ← store.put (.record "test-relation" []) }
  let snapshot ← db.snapshot
  let start ← DB.TextIndex.start (DB.Transaction.begin snapshot) document
  let mut job := start
  -- 1-byte acquisition splits Unicode and literal backslash-n. Every page
  -- round-trips through the real durable restart record before proceeding.
  while job.stage != .ready do
    job ← job.advanceDurable 1
    let ref ← DB.IndexProgress.write job
    db.checkpoint "restart" ref
    job ← DB.IndexProgress.read db ref
  let normal ← start.run
  check ((← normal.builder.tx.savedRoot) == (← job.builder.tx.savedRoot))
    "source-page boundaries or restart changed the exact index"
  let frame ← IO.ofExcept (DB.IndexProgress.capture job)
  let unsupported ← db.objects.store.put (.record
    (toJson ("eggshell.index.progress.v1", frame)).compress frame.dependencies)
  rejects (DB.IndexProgress.read db unsupported) "old progress silently lost source-line continuation"
  check ((← db.head) == snapshot.head) "rejected progress changed published authority"
  let saved ← job.builder.tx.commit
  pure (saved, job.builder.owner, document)

def projections (directory : System.FilePath) : IO _root_.Unit := do
  let texts := ["", "\n", "A\n\nB\n", "alpha\n時計 beta\nlast",
    "alpha\\nbeta\nraw\\nlast", "\\\\n\\n時計\\n", "backslash\\", "A\\xB\\nC"]
  for (text, i) in texts.zipIdx do
    DB.Database.withOpen (directory / s!"text-{i}") fun db => do
      let (snapshot, owner, document) ← prepare db text
      let view ← DB.LineIndex.openView snapshot owner .body
      let separator := if text.contains "\\n" then "\\n" else "\n"
      let expected := text.splitOn separator
      check (view.manifest.count == expected.length && view.manifest.source == document.body)
        "line count/source differs from native splitOn"
      let mut offset := 0
      for (line, ordinal) in expected.zipIdx do
        let row ← DB.LineIndex.readLine db.objects.store view ordinal
        check (row.start == offset && row.stop == offset + line.utf8ByteSize)
          "saved source line coordinates differ from native splitter"
        offset := row.stop + separator.utf8ByteSize
      let n := text.utf8ByteSize
      let spans : List (List ByteSpan) := [[], [⟨0, n⟩], [⟨0, 0⟩], [⟨n, n⟩],
        [⟨n / 2, n⟩], [⟨n / 2, n / 2⟩], [⟨n - 1, n⟩, ⟨0, min n 2⟩],
        [⟨0, n⟩, ⟨0, n⟩], [⟨1, min n 2⟩]].filter (fun spans => spans.all (fun span => span.start ≤ span.stop))
      for spans in spans do
        let expected := "\n".intercalate (Matcher.intersectingSourceParts spans separator text)
        for budget in [0, 3, 64] do
          match ← DB.LineIndex.project db.objects.store view spans budget with
          | .overBudget => check (expected.utf8ByteSize > budget) "fitting projection was rejected"
          | .fits bytes _ => check (bytes == expected.toUTF8) "projected source differs from original Matcher"
      let removed ← (← DB.MemoryIndex.retract (DB.Transaction.begin snapshot) owner).commit
      rejects (DB.LineIndex.openView removed owner .body) "retraction left usable line index"
      let old ← DB.LineIndex.openView snapshot owner .body
      check (old.manifest.count == view.manifest.count) "retraction changed immutable old snapshot"
  IO.println "PASS native source projection: split escapes/UTF-8, mixed separators, empty lines, overlaps, byte budgets and retraction"

def sameAlignment (a b : Option Matcher.ContextAlignment) : Bool :=
  match a, b with
  | none, none => true
  | some a, some b => a.hasWeightedEvidence == b.hasWeightedEvidence &&
      a.outcomeFragment == b.outcomeFragment && a.alreadyVisible == b.alreadyVisible
  | _, _ => false

def indexedContext (directory : System.FilePath) : IO _root_.Unit :=
  DB.Database.withOpen (directory / "context") fun db => do
    let text := "unrelated prefix\nneedle 時計 answer\nother result\n"
    let (snapshot, owner, _) ← prepare db text
    for (queryText, native) in [("needle 時計", true), ("needle 時計", false), ("absent", true), ("", true)] do
      let query := Matcher.compile logicalNormalizer queryText
      let weights := (List.range query.logical.units.length).map (· + 1)
      let reference := Matcher.contextFromText logicalNormalizer query weights text native
      match ← DB.IndexedEvidence.read snapshot owner query weights native 128 with
      | .overBudget => throw (IO.userError "small context exceeded budget")
      | .complete actual => check (sameAlignment actual reference) "indexed context changed the main Matcher judgment"
      let forced ← IO.mkRef 0
      let deferred := fun _ => do
        forced.modify (· + 1)
        pure (some (Matcher.compile logicalNormalizer "needle 時計"))
      let actual ← DB.IndexedEvidence.resolveDeferredWith db.objects.store snapshot.get owner query
        weights native 128 deferred (fun _ => pure 1)
      let expected ← DB.IndexedEvidence.resolveWith db.objects.store snapshot.get owner query
        weights native 128 (some (Matcher.compile logicalNormalizer "needle 時計")) (fun _ => pure 1)
      match actual, expected with
      | .complete a, .complete b => check (sameAlignment a b) "deferred context differs from eager reference"
      | _, _ => throw (IO.userError "unexpected deferred context budget failure")
      check ((← forced.get) == if reference.isSome then 0 else 1)
        "reverse evidence was parsed without an actual demand or skipped when needed"
    let query := Matcher.compile logicalNormalizer "needle"
    match ← DB.IndexedEvidence.read snapshot owner query [1] true 2 with
    | .overBudget => pure ()
    | _ => throw (IO.userError "oversized evidence was converted to a successful partial answer")
    let view ← DB.LineIndex.openView snapshot owner .body
    let foreign ← DB.putBytes db.objects.store "a different source with enough bytes to share coordinates".toUTF8
    let wrong ← db.objects.store.put {view.manifest with source := foreign}.encode
    let corrupted ← (← (DB.Transaction.begin snapshot).set
      (DB.MemoryIndex.lineLayoutKey owner .body) (some wrong)).commit
    rejects (DB.IndexedEvidence.read corrupted owner query [1] true 128)
      "source line manifest substituted a different body's evidence"
    let missing ← (← (DB.Transaction.begin corrupted).set
      (DB.MemoryIndex.lineLayoutKey owner .body) none).commit
    rejects (DB.IndexedEvidence.read missing owner query [1] true 128)
      "incomplete published source layout was treated as an empty hit"
    match ← DB.IndexedEvidence.read snapshot owner query [1] true 128 with
    | .complete (some _) => pure ()
    | _ => throw (IO.userError "later corrupt/missing layout changed historical snapshot")
    IO.println "PASS indexed occurrence -> bounded source projection -> actual Matcher context alignment"

def sparseReads (directory : System.FilePath) : IO _root_.Unit :=
  DB.Database.withOpen (directory / "sparse") fun db => do
    let text := String.ofList (List.replicate 4095 ' ') ++ "\nneedle 時計\n" ++
      String.ofList (List.replicate 8192 ' ') ++ "\nlast\n"
    let store := db.objects.store
    let body ← DB.putBytes store text.toUTF8
    let document : DB.MemoryIndex.Document := {
      source := ⟨"test", "sparse", none⟩, work := ← DB.putBytes store "inspect source".toUTF8,
      body, relation := ← store.put (.record "sparse-relation" []) }
    let job ← (← DB.TextIndex.start (DB.Transaction.begin (← db.snapshot)) document).run
    let snapshot ← job.builder.tx.commit
    let owner := job.builder.owner
    let mut bodyRefs : List ObjectRef := []
    let mut leafRefs : List ObjectRef := []
    let mut pending := [body]
    while !pending.isEmpty do
      let ref :: rest := pending | break
      pending := rest
      bodyRefs := ref :: bodyRefs
      match ← store.get ref with
      | .branch left right => pending := left :: right :: pending
      | .data _ => leafRefs := leafRefs ++ [ref]
      | _ => throw (IO.userError "unexpected source body object")
    let some first := leafRefs[0]? | throw (IO.userError "missing first leaf")
    let some third := leafRefs[2]? | throw (IO.userError "missing third leaf")
    let dataReads ← IO.mkRef 0
    let guarded : ObjectStore := {store with get := fun ref => do
      check (ref != first && ref != third) "projection opened an unrelated source page"
      if leafRefs.contains ref then dataReads.modify (· + 1)
      store.get ref }
    let query := Matcher.compile logicalNormalizer "needle 時計"
    let weights := query.logical.units.map (fun _ => 1)
    match ← DB.IndexedEvidence.readWith guarded snapshot.get owner query weights true 128 with
    | .overBudget => throw (IO.userError "small sparse context exceeded budget")
    | .complete actual =>
      check (sameAlignment actual (Matcher.contextFromText logicalNormalizer query weights text true))
        "sparse projection differs from original source"
    check ((← dataReads.get) == 1) "projection read more than its one selected source page"
    let view ← DB.LineIndex.openView snapshot owner .body
    let noBody : ObjectStore := {store with get := fun ref => do
      check (!bodyRefs.contains ref) "oversized line was opened before length rejection"
      store.get ref }
    match ← DB.LineIndex.project noBody view [⟨5000, 5001⟩] 128 with
    | .overBudget => pure ()
    | _ => throw (IO.userError "large single line was not rejected from metadata")
    IO.println "PASS selective IO: one requested source page, zero unrelated pages; oversized line rejected before any body read"

end IndexedEvidenceTests

def main : IO UInt32 := do
  try
    Eggshell.TestResources.requireFixture 16384 256
    let directory ← IO.FS.realPath (← IO.FS.createTempDir)
    try
      IndexedEvidenceTests.binary
      IndexedEvidenceTests.scanner
      IndexedEvidenceTests.projections directory
      IndexedEvidenceTests.indexedContext directory
      IndexedEvidenceTests.sparseReads directory
      pure 0
    finally IO.FS.removeDirAll directory
  catch error => IO.eprintln s!"FAIL {error}"; pure 1

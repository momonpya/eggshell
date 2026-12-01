module

public import Eggshell.DB.NativeDisplay
public import Eggshell.DB.NativeWrite
public import Eggshell.IndexedObservation
public import Eggshell.DB.ReadView
public import Eggshell.DB.Archive
public import tests.ResourceGuard
public meta import Lean

public section
namespace NativeDisplayTests
open Lean Eggshell Eggshell.Plugin Eggshell.Storage Eggshell.DB
open NativeDisplay

run_meta do
  for name in #[``bytes_partition, ``atom_exact, ``atom_partition, ``argument_exact,
      ``arguments_exact, ``body_start, ``body_advance, ``body_finish,
      ``body_start_stored, ``body_finish_stored, ``arguments_start_stored,
      ``arguments_start, ``arguments_advance, ``arguments_finish,
      ``receipt_binding, ``job_binding, ``cell_bounded, ``Annotations.other_unchanged,
      ``Annotations.transfer_preserves, ``Annotations.transfer_copies] do
    for axiomName in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains axiomName do
        throwError "{name} depends on {axiomName}"

def check (value : Bool) (message : String) : IO Unit :=
  unless value do throw (IO.userError message)

def rejects (action : IO α) (message : String) : IO Unit := do
  let failed ← try let _ ← action; pure false catch _ => pure true
  check failed message

def specimen : Value := Id.run do
  let body := Value.text (String.ofList (List.replicate 8193 'q'))
  let mut value := Value.applyList .receipt [(.semantic, body), (.exact, body),
    (.semantic, .atom ByteArray.empty), (.exact, .atom ⟨#[0, 255, 128, 1]⟩)]
  for _ in [:14] do value := .applyList .occurrence [(.exact, value)]
  return value

def resume (directory : System.FilePath) : IO Unit := do
  let (root, payload, offset) ← Database.withOpen directory fun db => do
    let before ← db.snapshot
    let root ← GraphCodec.writeValue {db.objects.store with blockBytes := 257} (← IO.mkRef {}) specimen
    rejects (ensure (Transaction.begin before) root (fun tx => do
      let _ ← tx.commit
      throw (IO.userError "stop after first persisted page"))) "display traversal did not interrupt"
    let saved ← db.snapshot
    let job ← load (Transaction.begin saved) root
    let some cursor := job.todo | throw (IO.userError "display cursor unexpectedly finished")
    let cell ← IO.ofExcept (Cell.decode (← db.objects.store.get cursor))
    let .body _ payload offset _ := cell.task | throw (IO.userError "fixture did not checkpoint inside Atom")
    check (offset == 4096 && offset < payload.bytes) "display prefix progress was not persisted"
    check ((← lookup (Transaction.begin saved) root).isNone) "partial hash was published as complete"
    let foreign ← save (Transaction.begin saved) {job with algorithm := "other-runtime"}
    rejects (ensure foreign root) "display resumed a cursor from a different algorithm"
    pure (root, payload, offset)
  Database.withOpen directory fun db => do
    let before ← db.snapshot
    let checkpoint ← before.tableGet progress root.id
    let calls ← IO.mkRef 0
    rejects (ensure (Transaction.begin before) root (observe := fun _ => do
      calls.modify (· + 1)
      if (← calls.get) == 2 then throw (IO.userError "fault after private page edit")))
      "private display page did not roll back"
    check ((← db.head) == before.head &&
      (← (← db.snapshot).tableGet progress root.id) == checkpoint)
      "failed display page changed its durable checkpoint"
    let ranges ← IO.mkRef ([] : List (ObjectRef × Nat))
    let complete ← ensure (Transaction.begin before) root (observe := fun task => do
      if let .body _ source start _ := task then
        if source == payload then check (start ≥ offset) "resume reread an already saved byte prefix"
        let key := (source, start)
        check (!(← ranges.get).contains key) "shared DAG child was hashed repeatedly"
        ranges.modify (key :: ·))
    let hash ← requireWith before.head.identity db.session.annotation root
    check (hash == ValueHash.value specimen) "resumed native display differs from original Value hash"
    check ((← complete.tableGet progress root.id).isNone) "finished display retained its stack"
    let measured ← NativeSizeIndex.ensure complete ⟨.value, root⟩
    check ((← requireWith before.head.identity db.session.annotation root) == hash &&
      (← NativeSizeIndex.requireWith before.head.identity db.objects.store measured.get ⟨.value, root⟩) ==
        specimen.structuralSize) "size and display metadata interfered"
    let saved ← measured.commit
    let warm ← ensure (Transaction.begin saved) root
      (observe := fun _ => throw (IO.userError "warm display traversed source"))
    check ((← warm.savedRoot) == saved.head.root) "warm display changed its logical root"
    rejects (requireWith "foreign-database" db.session.annotation root)
      "display receipt accepted a foreign source identity"
    let obsolete : Receipt := ⟨saved.head.identity, root, hash, "other-runtime"⟩
    rejects (requireWith saved.head.identity (fun _ _ => pure (some (toJson obsolete).compress)) root)
      "display lookup accepted a scalar from a different algorithm"
    let parent ← NativeWrite.writeRelation db.objects.store .all [(.exact, root), (.semantic, root)]
    let next ← ensure warm parent (observe := fun task => do
      match task with
      | .value source => check (source != root) "incremental parent revisited a cached child"
      | .body .. => throw (IO.userError "incremental parent reread Atom bytes")
      | _ => pure ())
    check ((← requireWith saved.head.identity db.session.annotation parent) ==
      ValueHash.value (.applyList .all [(.exact, specimen), (.semantic, specimen)]))
      "incremental parent changed reference multiplicity or authority"
    let _ ← next.commit
  IO.println "PASS native display: byte-prefix checkpoint, failed-page rollback, exact resumed hash, DAG reuse, source binding, independent size metadata and incremental parent with no body reads"

def layouts (directory : System.FilePath) : IO Unit := do
  let body : Value := .text (String.ofList (List.replicate 513 'あ'))
  for block in [257, 4096] do
    Database.withOpen (directory / toString block) fun db => do
      let mut tx := Transaction.begin (← db.snapshot)
      for operator in [Operator.all, .outcome, .occurrence, .inquiry, .receipt] do
        for arguments in [[], [(.semantic, body), (.exact, body), (.exact, .text "different")]] do
          let value := Value.applyList operator arguments
          let root ← GraphCodec.writeValue {db.objects.store with blockBytes := block} (← IO.mkRef {}) value
          tx ← ensure tx root
          check ((← requireWith tx.base.head.identity db.session.annotation root) == ValueHash.value value)
            "layout/operator/authority changed native display identity"
      let _ ← tx.commit
  IO.println "PASS native display layouts: all operators, empty/nonempty references, Unicode and shared children preserve original display keys across 257/4096-byte storage layouts"

def lifetime (directory : System.FilePath) : IO Unit := do
  let value := Value.applyList .receipt [(.exact, .text "retired display source")]
  let root ← Database.withOpen directory fun db => do
    let root ← GraphCodec.writeValue db.objects.store (← IO.mkRef {}) value
    let tx ← ensure (Transaction.begin (← db.snapshot)) root
    let _ ← tx.commit
    pure root
  ReadView.withOpen directory fun old => do
    Database.withOpen directory fun db => do
      for _ in [:64] do
        if (← db.session.writer.collectBatch 16).count == 0 then break
      check ((← db.session.writer.info? root).isNone) "display metadata pinned its retired source"
      check ((← requireWith old.head.identity old.annotation root) == ValueHash.value value)
        "source retirement changed a live old reader's display metadata"
  IO.println "PASS native display lifetime: no independent memo roots, metadata collected with source and old read view preserved"

def publication (directory : System.FilePath) : IO Unit := do
  let binding := "native-display-publication"
  let (relation, expected) ← Database.withOpen directory fun db => do
    let store := db.objects.store
    let edge := OutcomeEdge.make (.text "inspect recorded source") (.text "observed result")
      [specimen] (by simp) (by simp [maxOutcomeObservations])
    let relation ← GraphCodec.writeValue store (← IO.mkRef {}) edge.relation
    let some frame ← NativeFrame.load store relation | throw (IO.userError "missing test Outcome")
    let some work ← NativeFrame.loadAtom store frame.work | throw (IO.userError "missing test Work")
    let some body ← NativeFrame.loadAtom store frame.outcome | throw (IO.userError "missing test body")
    let document : MemoryIndex.Document := {
      source := ⟨"display-test", directory.toString, none⟩, work, body, relation }
    let stopped ← IO.mkRef false
    rejects (IndexedObservation.saveDocument db binding (fun _ => pure document) (fun job => do
      if job.stage == .ready && (← job.builder.tx.tableGet progress relation.id).isSome then
        check ((← lookup job.builder.tx relation).isNone) "interrupted display was already complete"
        stopped.set true
        throw (IO.userError "interrupt save-time display"))) "save display did not interrupt"
    let snapshot ← db.snapshot
    check ((← stopped.get) && (← IndexedObservation.committedReceipt snapshot binding).isNone &&
      (← snapshot.count MemoryIndex.populationKey) == 0)
      "incomplete display published a searchable observation"
    pure (relation, ValueHash.value edge.relation)
  Database.withOpen directory fun db => do
    let saved ← IndexedObservation.saveDocument db binding
      (fun _ => throw (IO.userError "display resume reread original capture"))
    let snapshot ← db.snapshot
    check (saved == relation &&
      (← IndexedObservation.committedReceipt snapshot binding) == some relation &&
      (← requireWith snapshot.head.identity db.session.annotation relation) == expected)
      "production save did not publish an exact display receipt"
    let replay ← IndexedObservation.saveDocument db binding
      (fun _ => throw (IO.userError "display replay reread original capture"))
    check (replay == saved && (← db.head) == snapshot.head) "completed display replay rewrote its source"
    ReadView.withOpen directory fun view => do
      check ((← requireWith view.head.identity view.annotation relation) == expected)
        "read-only display lookup failed under a held writer"
    Archive.backup snapshot (directory / "backup")
    check ((← db.head) == snapshot.head) "backup changed its source generation"
  ReadView.withOpen (directory / "backup") fun view => do
    check ((← IndexedObservation.committedReceiptWith view.head.identity view.store view.get
      view.annotation binding) == some relation &&
      (← requireWith view.head.identity view.annotation relation) == expected)
      "backup restored graph bytes but lost search-ready publication metadata"
    let some frame ← NativeFrame.load view.store relation | throw (IO.userError "backup lost Outcome")
    check ((← requireWith view.head.identity view.annotation frame.outcome) ==
      ValueHash.value (.text "observed result") &&
      (← NativeSizeIndex.requireCachedWith view.head.identity view.annotation ⟨.value, frame.outcome⟩) ==
        (Value.text "observed result").structuralSize)
      "backup lost derived metadata of an intermediate child"
    let failed := directory / "failed-backup"
    rejects (Archive.publishCopy view.store
      (fun _ => throw (IO.userError "metadata read fault")) view.head failed)
      "backup ignored a metadata transfer failure"
    check (!(← failed.pathExists)) "failed metadata copy exposed a restored database"
  IO.println "PASS production display publication: interrupted hashing remains unsearchable, resumes without original capture, atomically publishes exact display/text/size and replay/reader use cached metadata"
  IO.println "PASS native backup: complete and child display/size metadata survives restoration without reindexing; metadata-copy failure leaves destination unpublished"

end NativeDisplayTests

def main : IO UInt32 := do
  Eggshell.TestResources.requireFixture 65536 128
  let directory ← IO.FS.realPath (← IO.FS.createTempDir)
  try
    NativeDisplayTests.resume (directory / "resume")
    IO.FS.removeDirAll (directory / "resume")
    NativeDisplayTests.layouts (directory / "layouts")
    IO.FS.removeDirAll (directory / "layouts")
    NativeDisplayTests.lifetime (directory / "lifetime")
    IO.FS.removeDirAll (directory / "lifetime")
    NativeDisplayTests.publication (directory / "publication")
    pure 0
  finally IO.FS.removeDirAll directory

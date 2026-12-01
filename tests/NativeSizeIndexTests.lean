module

public import Eggshell.IndexedObservation
public import Eggshell.Storage.GraphCodec
public import Eggshell.DB.ReadView
public import tests.ResourceGuard

public section
namespace NativeSizeIndexTests
open Lean Eggshell Eggshell.Plugin Eggshell.Storage Eggshell.DB
open NativeSizeIndex

def check (accepted : Bool) (message : String) : IO Unit :=
  unless accepted do throw (IO.userError message)

def rejects (action : IO α) (reason : String) : IO Unit := do
  let error ← try let _ ← action; pure none catch error => pure (some error.toString)
  check (error.any (·.contains reason)) s!"expected {reason}, got {error}"

/-- Exact and Semantic references both contribute; duplicated DAG children
must be counted at each occurrence, although their frames are measured once. -/
def specimen : Value := Id.run do
  let mut value := Value.text (String.ofList (List.replicate 128 'x'))
  for _ in [:5] do
    value := .applyList .outcome [(.semantic, value), (.exact, value)]
  for _ in [:24] do
    value := .applyList .receipt [(.exact, value)]
  return value

def resumable (directory : System.FilePath) : IO Unit := do
  let reads ← IO.mkRef ([] : List UnionFind.Node)
  let pages ← IO.mkRef 0
  let forbidden ← IO.mkRef ([] : List ObjectRef)
  let (root, original) ← Database.withOpen directory fun db => do
    let before ← db.snapshot
    let root ← GraphCodec.writeValue {db.objects.store with blockBytes := 32} (← IO.mkRef {}) specimen
    rejects (NativeSizeIndex.ensure (Transaction.begin before) ⟨.value, root⟩
      (fun tx => do
        pages.modify (· + 1)
        if (← pages.get) < 3 then return
        check ((← lookup tx ⟨.value, root⟩).isNone) "fixture completed before interruption"
        let _ ← tx.commit
        throw (IO.userError "measurement interrupted"))
      (fun node => reads.modify (node :: ·))) "measurement interrupted"
    let saved ← db.snapshot
    check (saved.head.generation == before.head.generation + 1 &&
      (← saved.tableGet progress (NativeSize.key ⟨.value, root⟩)).isSome)
      "interrupted cursor was not persisted"
    pure (root, saved.head.identity)
  let partialReads ← reads.get
  check (!partialReads.isEmpty) "fixture did not execute metadata traversal"
  Database.withOpen directory fun db => do
    let before ← db.snapshot
    let continuation ← before.tableGet progress (NativeSize.key ⟨.value, root⟩)
    let visits ← IO.mkRef 0
    rejects (NativeSizeIndex.ensure (Transaction.begin before) ⟨.value, root⟩
      (observe := fun _ => do
        visits.modify (· + 1)
        if (← visits.get) == 3 then throw (IO.userError "measurement page fault")))
      "measurement page fault"
    let recovered ← db.snapshot
    check (recovered.head == before.head &&
      (← recovered.tableGet progress (NativeSize.key ⟨.value, root⟩)) == continuation)
      "a failed private page changed the last durable measurement checkpoint"
    let mut finished : List UnionFind.Node := []
    for node in partialReads.eraseDups do
      if (← cached (Transaction.begin before) node).isSome then finished := node :: finished
    check (!finished.isEmpty) "interruption fixture had no completed subtree to reuse"
    let measured ← NativeSizeIndex.ensure (Transaction.begin before) ⟨.value, root⟩
      (observe := fun node => do
        check (!finished.contains node) "resume reread a completed subtree"
        reads.modify (node :: ·))
    let size ← requireWith before.head.identity db.objects.store measured.get ⟨.value, root⟩
    check (size == specimen.structuralSize) "DAG sharing or Exact provenance changed structural cost"
    rejects (cached measured ⟨.refs, root⟩) "annotation binding changed"
    rejects (cached {measured with base := {measured.base with
      head := {measured.base.head with identity := "foreign-source"}}} ⟨.value, root⟩)
      "annotation binding changed"
    check ((← lookup (Transaction.begin before) ⟨.value, root⟩).isNone)
      "private measurement became visible before publication"
    let complete ← measured.commit
    let mut listed := Cursor.begin (← complete.tableRoot measurements)
    let mut receipts := 0
    while !listed.todo.isEmpty do
      let page ← rows db.objects.store listed
      receipts := receipts + page.values.size
      listed := page.next
    check (receipts == 1) "intermediate size memo leaked into the globally rooted receipt table"
    check ((← complete.tableGet progress (NativeSize.key ⟨.value, root⟩)).isNone)
      "completed measurement retained an unfinished job"
    let warm ← NativeSizeIndex.ensure (Transaction.begin complete) ⟨.value, root⟩
      (observe := fun _ => throw (IO.userError "warm measurement opened a native frame"))
    check ((← warm.savedRoot) == complete.head.root) "warm measurement rewrote its index"
    -- Refs.nil really has cost zero; absence must still be distinguishable.
    let nilRef ← db.objects.store.put GraphCodec.RefFrame.nil.encode
    let zero ← NativeSizeIndex.ensure warm ⟨.refs, nilRef⟩
    check ((← lookup zero ⟨.refs, nilRef⟩) == some 0) "real zero was treated as pending"
    let saved ← zero.commit
    rejects (requireWith "another-database" db.objects.store saved.get ⟨.value, root⟩)
      "receipt binding changed"
    rejects (requireWith original db.objects.store saved.get
      ⟨.value, {root with height := root.height + 1}⟩) "receipt binding changed"
    let nextValue := Value.applyList .occurrence [(.exact, specimen)]
    let nextRoot ← NativeWrite.writeRelation db.objects.store .occurrence [(.exact, root)]
    let already ← IO.mkRef ([] : List UnionFind.Node)
    let extended ← NativeSizeIndex.ensure (Transaction.begin saved) ⟨.value, nextRoot⟩
      (observe := fun node => do
        check (node.reference != root) "adding a parent reread its measured child"
        already.modify (node :: ·))
    check ((← requireWith original db.objects.store extended.get ⟨.value, nextRoot⟩) ==
      nextValue.structuralSize) "incremental parent cost differs"
    check ((← already.get).length ≤ 6) "a new parent recomputed the prior graph"
    let _ ← extended.commit
    let mut blocked := []
    for node in (← reads.get).eraseDups do
      blocked := node.reference :: blocked
      if node.kind == .value then
        if let .ok (.atom payload) := GraphCodec.ValueFrame.decode (← db.objects.store.get node.reference) then
          blocked := payload :: blocked
    forbidden.set blocked
    pure ()
  ReadView.withOpen directory fun view => do
    let blocked ← forbidden.get
    let guarded := {view.store with get := fun ref => do
      check (!blocked.contains ref) "read-only cost lookup reopened native source or payload"
      view.store.get ref}
    let size ← requireWith view.head.identity guarded
      (fun key => DB.get guarded view.head.root (bits key.toUTF8)) ⟨.value, root⟩
    check (size == specimen.structuralSize) "read-only measurement differs"
  IO.println "PASS native size index: on-disk resume, exact DAG/Exact costs, atomic visibility, read-only lookup, warm/incremental reuse, zero/unknown distinction and source binding"

def publication (directory : System.FilePath) : IO Unit := do
  let binding := "native-size-publication"
  let (relation, expected) ← Database.withOpen directory fun db => do
    let store := db.objects.store
    let edge := OutcomeEdge.make (.text "inspect the recorded source") (.text "observed result")
      [specimen] (by simp) (by simp [maxOutcomeObservations])
    let relation ← GraphCodec.writeValue store (← IO.mkRef {}) edge.relation
    let some frame ← NativeFrame.load store relation | throw (IO.userError "missing test Outcome")
    let some work ← NativeFrame.loadAtom store frame.work | throw (IO.userError "missing test Work")
    let some body ← NativeFrame.loadAtom store frame.outcome | throw (IO.userError "missing test body")
    let document : MemoryIndex.Document := {
      source := ⟨"size-test", directory.toString, none⟩, work, body, relation }
    let stopped ← IO.mkRef false
    rejects (IndexedObservation.saveDocument db binding (fun _ => pure document) (fun job => do
      if job.stage == .ready &&
          (← job.builder.tx.tableGet progress (NativeSize.key ⟨.value, relation⟩)).isSome then
        check ((← lookup job.builder.tx ⟨.value, relation⟩).isNone)
          "interruption did not catch an incomplete measurement"
        stopped.set true
        throw (IO.userError "save-time size interrupted"))) "save-time size interrupted"
    let head ← db.snapshot
    check ((← stopped.get) && (← IndexedObservation.committedReceipt head binding).isNone &&
      (← head.count MemoryIndex.populationKey) == 0)
      "interrupted size published an owner without complete indexes"
    pure (relation, edge.relation.structuralSize)
  Database.withOpen directory fun db => do
    let saved ← IndexedObservation.saveDocument db binding
      (fun _ => throw (IO.userError "resume reread its original capture"))
    check (saved == relation) "resumption changed the native owner"
    let snapshot ← db.snapshot
    check ((← IndexedObservation.committedReceipt snapshot binding) == some relation &&
      (← requireWith snapshot.head.identity db.objects.store snapshot.get ⟨.value, relation⟩) == expected &&
      (← snapshot.count MemoryIndex.populationKey) == 1)
      "production save did not publish source/text/size together"
    let replay ← IndexedObservation.saveDocument db binding
      (fun _ => throw (IO.userError "replay reread its capture"))
    check (replay == saved && (← db.snapshot).head == snapshot.head)
      "replay rewrote a completed publication"
    let damaged ← (Transaction.begin snapshot).tableSet measurements
      (NativeSize.key ⟨.value, relation⟩) none
    let _ ← damaged.commit
    rejects (IndexedObservation.saveDocument db binding
      (fun _ => throw (IO.userError "incomplete publication reopened capture")))
      "structural measurement is not published"
  IO.println "PASS production saveDocument: interrupted size checkpoint, reopening without capture, atomic text/size/root publication and unchanged replay"

def collectedSource (directory : System.FilePath) : IO Unit := do
  let escaped ← IO.mkRef (none : Option (ObjectRef → String → IO (Option String)))
  let root ← Database.withOpen directory fun db => do
    let root ← GraphCodec.writeValue db.objects.store (← IO.mkRef {})
      (.applyList .receipt [(.exact, .text "memo source may retire")])
    let tx ← NativeSizeIndex.ensure (Transaction.begin (← db.snapshot)) ⟨.value, root⟩
    let _ ← tx.commit
    pure root
  ReadView.withOpen directory fun old => do
    escaped.set (some old.annotation)
    Database.withOpen directory fun db => do
      for _ in [:64] do
        let result ← db.session.writer.collectBatch 16
        if result.count == 0 then break
      check ((← db.session.writer.info? root).isNone)
        "published size receipt pinned its retired source graph"
      let _ ← old.store.get root
      let scalar ← requireCachedWith old.head.identity old.annotation ⟨.value, root⟩
      let receipt ← requireWith old.head.identity old.store old.get ⟨.value, root⟩
      check (scalar == receipt &&
        receipt == (Value.applyList .receipt [(.exact, .text "memo source may retire")]).structuralSize)
        "collection changed historical size receipt"
  let some annotation ← escaped.get | throw (IO.userError "test did not retain annotation reader")
  rejects (annotation root "native-size.v2") "indexed read view is closed"
  IO.println "PASS native measurement lifetime: requested scalar receipt cannot pin source, intermediate metadata collected with source, old read view remains exact"

end NativeSizeIndexTests

def main : IO UInt32 := do
  Eggshell.TestResources.requireFixture 32768 128
  let directory ← IO.FS.realPath (← IO.FS.createTempDir)
  try
    let started ← IO.monoMsNow
    NativeSizeIndexTests.resumable (directory / "resume")
    let resumed ← IO.monoMsNow
    IO.println s!"TIME resumable measurement: {resumed - started} ms"
    NativeSizeIndexTests.publication (directory / "publication")
    let published ← IO.monoMsNow
    IO.println s!"TIME production saveDocument lifecycle: {published - resumed} ms"
    NativeSizeIndexTests.collectedSource (directory / "collected")
    let collected ← IO.monoMsNow
    IO.println s!"TIME collection lifetime: {collected - published} ms"
    pure 0
  finally IO.FS.removeDirAll directory

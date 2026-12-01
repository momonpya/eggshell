module

public import tests.PackedOracle
public import Eggshell.DB.MemoryIndex
public import Eggshell.DB.Saturation
public meta import Lean

@[expose] public section
namespace ReclamationTests
open Lean Eggshell Eggshell.Storage
open PackedOracle

run_meta do
  for name in #[``DB.ObjectRun.increment_exact, ``DB.ObjectRun.decrement_exact,
      ``DB.ObjectRun.collectible_has_no_incoming,
      ``DB.Packed.candidate_batch_bounded,
      ``DB.Retention.remember_bounded, ``DB.Retention.remember_protected,
      ``DB.Retention.sweep_preserves_reachable] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

def drain (db : DB.Database) : IO Nat := do
  let mut removed := 0
  for _ in [:256] do
    db.session.userTouched.set false
    let result ← db.session.collectCandidate 128
    check (result.examined ≤ 128 && result.collected ≤ result.examined)
      "candidate collector exceeded its proved slice"
    exactCounts db
    removed := removed + result.collected
    unless result.deferred do return removed
  throw (IO.userError "small object-run candidate fixture did not converge")

def count (db : DB.Database) (ref : ObjectRef) : IO Nat := do
  let some incoming ← db.session.findCount? ref |
    throw (IO.userError s!"missing count for {ref.id}")
  pure incoming

/-- Repeated edges, durable roots and cascaded zero-count candidates use the
same immutable-run path as production saves. -/
def cascade (path : System.FilePath) : IO Unit := do
  let leaf := Object.data "shared leaf".toUTF8
  let parent := Object.record "repeated edges" [leaf.reference, leaf.reference]
  DB.Database.withOpen path fun db => do
    let leafRef ← db.objects.store.put leaf
    let parentRef ← db.objects.store.put parent
    let tx ← (DB.Transaction.begin (← db.snapshot)).set "document" (some parentRef)
    let _ ← tx.commit
    exactCounts db
    check ((← count db leafRef) == 2 && (← count db parentRef) == 1)
      "published repeated-edge graph has incorrect counts"
    let _ ← (← (DB.Transaction.begin (← db.snapshot)).set "document" none).commit
    exactCounts db
    check ((← count db leafRef) == 2 && (← count db parentRef) == 1)
      "root removal bypassed the immutable index page before its collection"
  DB.Database.withOpen path fun db => do
    let removed ← drain db
    check (2 ≤ removed && !(← db.session.contains parent.reference) &&
      !(← db.session.contains leaf.reference))
      "cascaded candidate collection leaked or over-collected the graph"
  IO.println "PASS object-run cascade: roots, repeated edges, exact counts and bounded descendant collection"

/-- A read protects its operation without becoming a permanent root. An old
snapshot remains readable after the current catalog publishes tombstones. -/
def retention (path : System.FilePath) : IO Unit := do
  let leaf := Object.data "old leaf".toUTF8
  let oldParent := Object.record "old parent" [leaf.reference]
  let current := Object.data "current root".toUTF8
  DB.Database.withOpen path fun db => do
    let _ ← db.objects.store.put leaf
    let old ← db.objects.store.put oldParent
    let _ ← (← (DB.Transaction.begin (← db.snapshot)).set "document" (some old)).commit
    exactCounts db
  DB.ReadView.withOpen path fun historical => do
    DB.Database.withOpen path fun db => do
      let next ← db.objects.store.put current
      let _ ← (← (DB.Transaction.begin (← db.snapshot)).set "document" (some next)).commit
      let _ ← drain db
      check (!(← db.session.contains oldParent.reference) &&
        !(← db.session.contains leaf.reference))
        "obsolete current-catalog graph remained logically live"
      exactCounts db
    check ((← historical.get "document") == some oldParent.reference &&
      (← historical.store.get leaf.reference) == leaf)
      "logical collection damaged a held immutable reader"
  let scratch := Object.data "operation-local scratch".toUTF8
  DB.Database.withOpen path fun db => do
    let ref ← db.objects.store.put scratch
    let _ ← db.objects.store.get ref
    let result ← db.session.collectCandidate 8
    check (result.deferred && (← db.session.contains ref))
      "a user-touched operation allowed maintenance to reclaim its object"
  DB.Database.withOpen path fun db => do
    let _ ← drain db
    check (!(← db.session.contains scratch.reference))
      "operation-local retention became a permanent root"
  IO.println "PASS object-run retention: active operation protection, later collection and historical-reader safety"

def rollbackHints (path : System.FilePath) : IO Unit := do
  let leaf := Object.data "rollback leaf".toUTF8
  let parent := Object.record "rollback parent" [leaf.reference]
  DB.Database.withOpen path fun db => do
    let _ ← db.objects.store.put leaf
    let _ ← db.objects.store.put parent
    pure ()
  DB.Database.withOpen path fun db => do
    rejects (db.session.stage fun staged => do
      let _ ← staged.store.get parent.reference
      throw (IO.userError "rollback") : IO Unit) "rollback fixture succeeded"
    check ((← db.session.retainedCache.get).isEmpty)
      "rolled-back staging retained private traversal hints"
  DB.Database.withOpen path fun db => do
    let _ ← drain db
    check (!(← db.session.contains parent.reference) &&
      !(← db.session.contains leaf.reference))
      "rolled-back read hints pinned an orphan graph"
  IO.println "PASS object-run rollback: private read hints are cleared and do not pin orphan graphs"

def checkpoint (path : System.FilePath) : IO Unit := do
  let leaf := Object.data "restart bytes".toUTF8
  let parent := Object.record "restart cursor" [leaf.reference]
  DB.Database.withOpen path fun db => do
    let _ ← db.objects.store.put leaf
    db.checkpoint "resume" (← db.objects.store.put parent)
  DB.Database.withOpen path fun db => do
    let _ ← drain db
    check ((← db.progress "resume") == some parent.reference)
      "durable checkpoint was collected"
    exactCounts db
    db.retireProgress "resume"
  DB.Database.withOpen path fun db => do
    let _ ← drain db
    check (!(← db.session.contains parent.reference) &&
      !(← db.session.contains leaf.reference))
      "retired checkpoint graph remained indexed"
  IO.println "PASS object-run checkpoint: durable retention and explicit retirement"

def annotations (path : System.FilePath) : IO Unit := do
  let source := Object.data "annotated source".toUTF8
  DB.Database.withOpen path fun db => do
    let ref ← db.objects.store.put source
    db.session.annotate ref "fixture" "derived"
    check ((← db.session.annotation ref "fixture") == some "derived" &&
      (← count db ref) == 0)
      "annotation changed object ownership"
    db.session.annotate ref "fixture" "derived"
    rejects (db.session.annotate ref "fixture" "different")
      "immutable annotation accepted a conflicting value"
    exactCounts db
  DB.Database.withOpen path fun db => do
    let _ ← drain db
    check (!(← db.session.contains source.reference) &&
      (← db.session.writer.externalAnnotations source.reference).isEmpty)
      "source-owned annotation outlived its object"
  IO.println "PASS object-run annotations: immutable metadata, no ownership edge and coupled collection"

def revocations (path : System.FilePath) : IO Unit := do
  let (owner, body, rule, conclusion) ← DB.Database.withOpen path fun db => do
    let store := db.objects.store
    let work ← DB.putBytes store "old work".toUTF8
    let body ← DB.putBytes store "retired observation payload".toUTF8
    let relation ← store.put (.record "retired relation" [work, body])
    let document : DB.MemoryIndex.Document := {
      source := ⟨"retirement", "source.c", some "1"⟩, work, body, relation }
    let builder ← DB.MemoryIndex.begin (DB.Transaction.begin (← db.snapshot)) document
    let tx ← builder.finish
    let conclusion ← DB.putBytes store "retired inference".toUTF8
    let ruleData : DB.Delta.Rule ObjectRef := ⟨[], conclusion⟩
    let rule ← DB.Saturation.writeRule store ruleData
    let tx ← DB.Saturation.insertRule tx "rules" ruleData
    let _ ← tx.commit
    pure (builder.owner, body, rule, conclusion)
  DB.ReadView.withOpen path fun historical => do
    DB.Database.withOpen path fun db => do
      let tx ← DB.MemoryIndex.retract (DB.Transaction.begin (← db.snapshot)) owner
      let tx ← DB.Saturation.retractRule tx "rules" rule
      let saved ← tx.commit
      let again ← DB.MemoryIndex.retract (DB.Transaction.begin saved) owner
      let again ← DB.Saturation.retractRule again "rules" rule
      check ((← again.commit).head == saved.head)
        "repeated revocation changed published state"
    DB.Database.withOpen path fun db => do
      let _ ← drain db
      for ref in [owner, body, rule, conclusion] do
        check (!(← db.session.contains ref)) "revocation retained retired graph bytes"
      let tx := DB.Transaction.begin (← db.snapshot)
      check ((← DB.Revocation.contains tx "revoked-owners" owner) &&
        (← DB.Revocation.contains tx (DB.Saturation.revokedTable "rules") rule))
        "collection lost the permanent replay rejection"
      check ((← historical.store.get body).reference == body &&
        (← historical.store.get conclusion).reference == conclusion)
        "revocation damaged a historical snapshot"
      exactCounts db
  IO.println "PASS object-run revocation: bytes reclaimed, replay tickets retained and historical snapshot preserved"

def child (path marker : System.FilePath) (boundary : DB.Packed.CandidateBoundary) : IO Unit :=
  DB.Database.withOpen path fun db => do
    db.session.userTouched.set false
    let _ ← db.session.collectCandidate 128 fun reached => do
      if reached == boundary then
        FileSystem.atomicBytes marker "ready".toUTF8
        repeat IO.sleep 100
    throw (IO.userError "candidate child did not reach the requested boundary")

def interrupted (path : System.FilePath) (label : String) : IO Unit := do
  DB.Database.withOpen path fun db => do
    db.session.stage fun staged => do
      for n in [:64] do
        let _ ← staged.store.put (.data s!"interrupted candidate {n}".toUTF8)
        pure ()
  let marker := path / "candidate-boundary"
  let worker ← IO.Process.spawn {
    cmd := (← IO.appPath).toString
    args := #["child", path.toString, marker.toString, label] }
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:1000] do
      if ← marker.pathExists then ready := true; break
      if (← worker.tryWait).isSome then reaped.set true; break
      IO.sleep 10
    check ready "candidate worker did not reach its durable boundary"
    let killed ← IO.Process.output {
      cmd := "/bin/kill", args := #["-KILL", toString worker.pid] }
    check (killed.exitCode == 0) "failed to kill candidate worker"
    let _ ← worker.wait
    reaped.set true
    DB.Database.withOpen path fun db => do
      let _ ← drain db
      let (objects, counts) ← objectRows db
      check (objects.isEmpty && counts.isEmpty)
        "candidate restart retained a collected body or count"
      exactCounts db
    IO.println s!"PASS candidate SIGKILL after {label}: exact replay, no loss and no duplicate publication requirement"
  finally
    unless ← reaped.get do
      if (← worker.tryWait).isNone then worker.kill
      let _ ← worker.wait
      pure ()

end ReclamationTests

def main (args : List String) : IO UInt32 := do
  Eggshell.TestResources.requireFixture 8192 128
  match args with
  | ["child", path, marker, "objects"] =>
      ReclamationTests.child (.mk path) (.mk marker) .objectsPublished
      pure 0
  | ["child", path, marker, "cursor"] =>
      ReclamationTests.child (.mk path) (.mk marker) .cursorPublished
      pure 0
  | [] =>
      IO.FS.withTempDir fun root => do
        let root ← IO.FS.realPath root
        ReclamationTests.cascade (root / "cascade")
        ReclamationTests.retention (root / "retention")
        ReclamationTests.rollbackHints (root / "rollback")
        ReclamationTests.checkpoint (root / "checkpoint")
        ReclamationTests.annotations (root / "annotations")
        ReclamationTests.revocations (root / "revocations")
        ReclamationTests.interrupted (root / "objects") "objects"
        ReclamationTests.interrupted (root / "cursor") "cursor"
      pure 0
  | _ => throw (IO.userError "invalid object-run reclamation fixture arguments")

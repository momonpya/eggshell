module

public import Eggshell.DB.Archive
public import Eggshell.DB.ReadView
public import tests.ResourceGuard
public meta import Lean

@[expose] public section
open Lean Eggshell Eggshell.Storage

run_meta do
  for name in #[``DB.Retention.sweep_preserves_reachable,
      ``DB.Retention.allocation_advances, ``DB.Retention.active_owner_not_reaped,
      ``DB.Retention.reap_has_evidence,
      ``DB.Retention.erase_preserves_live_object, ``DB.Archive.bytes_preserved,
      ``DB.Archive.value_preserved, ``DB.Segment.header_edit_exact,
      ``DB.Segment.stale_header_rejected, ``DB.Segment.apply_header_preserves_root,
      ``DB.Segment.apply_header_exact, ``DB.Segment.unchanged_root_count] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

namespace DBLifecycleTests

def check (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

def rejects (action : IO α) (message : String) : IO Unit := do
  let failed ← try let _ ← action; pure false catch _ => pure true
  check failed message

def metrics (db : DB.Database) : IO (Nat × Nat) := do
  let manifest ← db.session.writer.manifest.get
  let mut audit := DB.Segment.Audit.start manifest
  while !audit.todo.isEmpty do audit ← db.session.writer.reader.audit manifest audit 64
  check (audit.roots == manifest.roots) "physical root count differs"
  let mut bytes := 0
  for shard in ← (db.directory / "segments").readDir do
    for file in ← shard.path.readDir do
      bytes := bytes + (← file.path.metadata).byteSize.toNat
  pure (audit.objects, bytes)

def drain (db : DB.Database) : IO Unit := do
  for _ in [:2048] do
    let report ← db.maintain 8 128
    if report.examined == 0 && !(← db.session.maintenanceDue) then return
  throw (IO.userError "bounded reclamation did not converge")

def payload (revision : Nat) : ByteArray :=
  ByteArray.mk (Array.range 2048 |>.map fun n => ((n * 17 + revision) % 256).toUInt8)

/-- Fixed encodings detect accidental format/hash changes across toolchain
upgrades. These constants must change only with an explicit format migration. -/
def goldenFormat : IO Unit := do
  let body := Object.data "stable bytes: 時計\n".toUTF8
  let bits := DB.bits "source/key".toUTF8
  let stem := Object.data (DB.stemBytes bits)
  let page : DB.Page := {
    stem := DB.Stem.embedded bits
    value := some body.reference, zero := none, one := none }
  let head : DB.Head := {
    identity := "format-fixture", generation := 42, root := some page.encode.reference }
  check (body.reference.id == "dd12af53f1e21ab2d385f6b8de4a1daf147230dd724dc57b15b9b091db56660d" &&
    stem.reference.id == "cc138f0f3f0041b1e45551fe6106f36343802838749727cbf07d07fdca8dbb96" &&
    page.encode.reference.id == "7582cdee42e85ad0bf9ad7c476344cb639327aa0624642a78ec3633b8b8a7278" &&
    DB.Segment.digest head.encode.toUTF8 == "6650bef9693ba58ae76ddec5c0671c254fd7dd74051f253244bbdae7c76f5a2d")
    "persisted encoding changed without a format migration"
  IO.println "PASS stable-format golden identities: bytes, external key stem, packed radix page and inline v6 head"

def inlineHead (directory : System.FilePath) : IO Unit := do
  let location := directory / "inline-head"
  DB.Database.withOpen location fun db => do
    let initial ← db.snapshot
    let manifest ← db.session.writer.manifest.get
    check (manifest.root.isNone && manifest.roots == 0 &&
      manifest.application == some initial.head.encode)
      "empty database allocated a content object or physical index for its application head"
    for format in ["eggshell.db.v4", "eggshell.db.v5"] do
      check (!(DB.Head.decode {initial.head with format}.encode).isOk)
        "older managed-object head schema was silently adopted"
    let value ← db.objects.store.put (.data "inline-head-value".toUTF8)
    let saved ← (← (DB.Transaction.begin initial).set "value" (some value)).commit
    let before ← db.session.writer.manifest.get
    check ((← db.session.writer.root DB.applicationRoot) == saved.head.root &&
      (← db.session.writer.root "indexed-head").isNone)
      "application head still used a managed header object"
    -- Root address stays identical: only the header generation changes. A
    -- root-only CAS would admit an old publisher here and lose the update.
    let next := {saved.head with generation := saved.head.generation + 1}
    db.session.commitRoot DB.applicationRoot saved.head.root saved.head.root
      (some ⟨some saved.head.encode, next.encode⟩)
    let after ← db.session.writer.manifest.get
    check ((← db.head) == next && after.root == before.root && after.roots == before.roots)
      "header-only publication changed the retained root or failed to publish its generation"
    let written ← db.session.writer.written.get
    rejects (db.session.writer.commitRoot DB.applicationRoot saved.head.root saved.head.root
      (some ⟨some saved.head.encode, saved.head.encode⟩))
      "same-root stale header overwrote a newer generation"
    check ((← db.session.writer.manifest.get) == after &&
      (← db.session.writer.written.get) == written)
      "rejected header mutated the manifest or appended reference-index data"
    let escaped := String.ofList (List.replicate 1024 '\n')
    rejects (db.session.writer.commitRoot DB.applicationRoot saved.head.root saved.head.root
      (some ⟨some next.encode, escaped⟩))
      "header budget ignored JSON expansion"
    check ((← db.session.writer.manifest.get) == after)
      "oversized header modified the catalog"
    check ((← saved.get "value") == some value && (← initial.get "value").isNone)
      "inline publication changed an older snapshot"
    let empty ← (← (DB.Transaction.begin (← db.snapshot)).set "value" none).commit
    check (empty.head.root.isNone && (← db.session.writer.manifest.get).roots == 0)
      "removing the final application key retained a header object root"
  let before ← DB.Segment.readManifest location
  let head ← IO.ofExcept (DB.Head.fromManifest before)
  let wrong := {head with root := some (Object.data "absent root".toUTF8).reference}
  FileSystem.atomicBytes (DB.Segment.manifestPath location) {before with application := some wrong.encode}.encode
  try
    rejects (DB.ReadView.withOpen location fun _ => pure ())
      "read view accepted a header that differs from its retained root"
    rejects (DB.Database.withOpen location fun _ => pure ())
      "writer accepted a header that differs from its retained root"
  finally FileSystem.atomicBytes (DB.Segment.manifestPath location) before.encode
  DB.ReadView.withOpen location fun view =>
    check (view.head == head) "restored atomic catalog changed its application generation"
  IO.println "PASS inline catalog: empty DB has no indexed head object, root/header atomicity, same-root stale rejection, old snapshots, final-root deletion and mismatch rejection"

def publish (directory : System.FilePath) (revision : Nat) : IO ObjectRef :=
  DB.Database.withOpen directory fun db => do
    let snapshot ← db.snapshot
    let ref ← DB.putBytes db.objects.store (payload revision)
    let tx ← (DB.Transaction.begin snapshot).set "source" (some ref)
    let _ ← tx.commit
    pure ref

def lifecycle (directory : System.FilePath) : IO Unit := do
  let location := directory / "lifecycle"
  let original ← publish location 1
  DB.ReadView.withOpen location fun old => do
    let replacement ← publish location 2
    DB.Database.withOpen location fun writer => do
      let _ ← writer.maintain 64 256
      pure ()
    check ((← old.get "source") == some original) "collector changed a live snapshot"
    let _ ← old.store.get original
    DB.ReadView.withOpen location fun fresh => do
      check ((← fresh.get "source") == some replacement) "new reader did not observe the new generation"
    DB.Archive.publishCopy old.store old.annotations old.head (directory / "backup")
  DB.Database.withOpen location fun db => do
    drain db
    rejects (db.objects.store.get original) "released old version was retained forever"
  let escaped ← DB.Database.withOpen location fun db => pure db.objects.store
  rejects (escaped.get original) "closed operation retained a usable database handle"
  DB.Database.withOpen (directory / "backup") fun db => do
    check ((← (← db.snapshot).get "source") == some original) "backup did not preserve the captured generation"
    let object ← db.objects.store.get original
    check (object.reference == original) "backup changed immutable identity"
    rejects (DB.Archive.backup (← db.snapshot) (directory / "backup")) "backup overwrote an existing destination"
  -- Fixed live data, repeated replacement and maintenance: historical pages
  -- must disappear, and physical compaction must bound obsolete segment bytes.
  for revision in [3:19] do
    let _ ← publish location revision
    DB.Database.withOpen location drain
  let (warmCount, warmBytes) ← DB.Database.withOpen location metrics
  for revision in [19:35] do
    let _ ← publish location revision
    DB.Database.withOpen location drain
  DB.Database.withOpen location fun db => do
    let (count, bytes) ← metrics db
    check (count == warmCount) "replacement history accumulated unreachable objects"
    check (bytes ≤ warmBytes + 32768)
      s!"fixed-live-data churn accumulated obsolete segment bytes: {warmBytes}->{bytes}"
    IO.println s!"PASS packed lifecycle: live reader, closed handle, snapshot backup, 34 revisions; live_objects={count} bytes={warmBytes}->{bytes}"
  check (!(← (location / "pages" / "objects").pathExists)) "packed DB still creates one file per object"

def pooledSnapshot (directory : System.FilePath) : IO Unit := do
  let location := directory / "pooled-snapshot"
  let original ← publish location 1
  let pool ← DB.ReadView.Pool.create
  let view ← pool.view location
  try
    let replacement ← publish location 2
    DB.Database.withOpen location fun db => do
      let _ ← db.maintain 64 256
      pure ()
    check ((← view.get "source") == some original)
      "request pool mixed a replacement into its captured snapshot"
    let object ← view.store.get original
    check (object.reference == original) "request pool lost a live historical object"
    DB.ReadView.withOpen location fun current => do
      check ((← current.get "source") == some replacement)
        "new reader failed to observe the replacement"
  finally pool.close
  rejects (view.store.get original) "closed request pool retained a usable source handle"
  DB.Database.withOpen location drain
  rejects (DB.ReadView.withOpen location fun current => current.store.get original)
    "closed request pool pinned historical data forever"
  IO.println "PASS pooled snapshot: concurrent publication stays invisible, old objects remain readable until close, then reclaim"

/-- Real publication IO failure; actual ENOSPC requires an isolated volume. -/
def publicationFailure (directory : System.FilePath) : IO Unit := do
  let location := directory / "publication-failure"
  let original ← publish location 1
  DB.Database.withOpen location fun db => do
    let replacement ← db.objects.store.put (.data "unacknowledged replacement".toUTF8)
    let tx ← (DB.Transaction.begin (← db.snapshot)).set "source" (some replacement)
    let manifest := DB.Segment.manifestPath location
    let retained := location / "retained-manifest"
    IO.FS.rename manifest retained
    IO.FS.createDir manifest
    try
      rejects tx.commit "application root/header publication IO failure was acknowledged"
      rejects db.head "failed publication retained a writable session"
    finally
      IO.FS.removeDir manifest
      IO.FS.rename retained manifest
      FileSystem.syncPath location.toString true
  DB.Database.withOpen location fun db => do
    check ((← (← db.snapshot).get "source") == some original) "publication failure lost the old root"
    let _ ← db.objects.store.put (.data "reopened writer".toUTF8)
    pure ()
  IO.println "PASS publication IO failure: old root retained and writer recovered after reopen"

def corruptionAndConcurrency (directory : System.FilePath) : IO Unit := do
  let location := directory / "corruption"
  let ref ← publish location 1
  DB.Database.withOpen location fun db => do
    let before ← db.head
    let catalog ← db.session.catalog.get
    let some run := catalog.runs.find? (·.mayContain ref) |
      throw (IO.userError "missing corruption fixture run")
    let address := run.input.root.address
    let path := DB.RunFile.path (DB.Packed.objectRunDirectory location) address.run
    let original ← FileSystem.boundedBytes path run.input.extent.bytes
    IO.FS.writeBinFile path (original.set! address.offset 255)
    try
      rejects (DB.Archive.backup (← db.snapshot) (directory / "corrupt-backup"))
        "backup silently accepted a corrupt source object"
      check (!(← (directory / "corrupt-backup").pathExists)) "failed backup exposed a destination"
      check ((← db.head) == before) "backup failure changed the source generation"
    finally IO.FS.writeBinFile path original
    rejects (DB.Database.withOpen location (fun _ => pure ())) "competing writer was not rejected"
    -- A busy database must not hold a common execution gate for other chats.
    let _ ← publish (directory / "independent") 3
    let a ← db.snapshot
    let replacement ← DB.putBytes db.objects.store "replacement".toUTF8
    let b ← (← (DB.Transaction.begin a).set "source" (some replacement)).commit
    let again ← (← (DB.Transaction.begin b).set "source" (some ref)).commit
    check (again.head.root == a.head.root && again.head.generation > a.head.generation)
      "ABA fixture did not return to the same index root"
    rejects ((← (DB.Transaction.begin a).set "stale" (some ref)).commit)
      "same-content ABA allowed a stale writer to commit"
  IO.println "PASS corruption rejection, unpublished failed backup, zero lock wait, independent chat and ABA rejection"

/-- A maintenance slice consumes one bounded candidate prefix in one database
publication.  Candidate count must not turn into one catalog publication per
object. -/
def candidateBatch (directory : System.FilePath) : IO Unit := do
  let location := directory / "candidate-batch"
  DB.Database.withOpen location fun db => do
    let refs ← db.session.stage fun staged => do
      let mut refs := []
      for n in [:64] do
        refs := (← staged.store.put (.data s!"unrooted-candidate-{n}".toUTF8)) :: refs
      pure refs
    let before ← db.session.writer.manifest.get
    db.session.userTouched.set false
    let result ← db.session.collectCandidate 128
    let after ← db.session.writer.manifest.get
    check (result.examined == 64 && result.collected == 64 && !result.deferred)
      s!"bounded candidate batch was incomplete: examined={result.examined} collected={result.collected} deferred={result.deferred}"
    check (after.generation == before.generation + 1)
      s!"one candidate prefix produced multiple durable publications: {before.generation}->{after.generation}"
    for ref in refs do
      check (!( ← db.session.contains ref)) "collected batch retained an unrooted object"
    let catalog ← db.session.catalog.get
    let queueEmpty ← catalog.queue.mapM fun cursor =>
      DB.CandidateLog.emptyAt (DB.Packed.objectRunDirectory location) cursor
    check (queueEmpty == some true) "candidate cursor did not acknowledge the collected prefix"
  IO.println "PASS candidate batch: 64 objects collected by one bounded durable publication"

def killedChild (location marker : System.FilePath) : IO Unit :=
  DB.Database.withOpen location fun db => do
    let checkpoint ← DB.putBytes db.objects.store "durable partial progress".toUTF8
    db.checkpoint "recover" checkpoint
    let _ ← DB.putBytes db.objects.store "abandoned uncheckpointed scratch".toUTF8
    FileSystem.atomicBytes marker "ready".toUTF8
    repeat IO.sleep 100

def killedRecovery (directory : System.FilePath) : IO Unit := do
  let location := directory / "killed"
  let marker := directory / "killed-ready"
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString,
    args := #["child", location.toString, marker.toString]}
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:1000] do
      if ← marker.pathExists then ready := true; break
      if (← child.tryWait).isSome then reaped.set true; break
      IO.sleep 10
    check ready "child did not save its checkpoint"
    let result ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (result.exitCode == 0) "could not kill the owned test child"
    let _ ← child.wait
    reaped.set true
    DB.Database.withOpen location fun db => do
      drain db
      let some checkpoint ← db.progress "recover" | throw (IO.userError "killed writer lost durable progress")
      let object ← db.objects.store.get checkpoint
      check (object.reference == (Object.data "durable partial progress".toUTF8).reference)
        "recovery changed checkpoint bytes"
      let scratch := (Object.data "abandoned uncheckpointed scratch".toUTF8).reference
      rejects (db.objects.store.get scratch) "dead writer's scratch pins could not be reclaimed"
      db.retireProgress "recover"
    DB.Database.withOpen location fun db => do
      drain db
      check ((← db.progress "recover").isNone) "retired checkpoint remained published"
      rejects (db.objects.store.get (Object.data "durable partial progress".toUTF8).reference)
        "retired checkpoint never became reclaimable"
    IO.println "PASS SIGKILL recovery: OS lease release, scratch reclamation, checkpoint retention and retirement"
  finally
    unless ← reaped.get do
      if (← child.tryWait).isNone then child.kill; let _ ← child.wait; pure ()

end DBLifecycleTests

def main (args : List String) : IO UInt32 := do
  try
    TestResources.requireFixture 49152 128
    if let ["child", location, marker] := args then
      DBLifecycleTests.killedChild (.mk location) (.mk marker)
      return 0
    unless args.isEmpty do throw (IO.userError "unexpected lifecycle test arguments")
    let directory ← IO.FS.realPath (← IO.FS.createTempDir)
    try
      DBLifecycleTests.goldenFormat
      DBLifecycleTests.inlineHead directory
      DBLifecycleTests.lifecycle directory
      DBLifecycleTests.pooledSnapshot directory
      DBLifecycleTests.publicationFailure directory
      DBLifecycleTests.corruptionAndConcurrency directory
      DBLifecycleTests.candidateBatch directory
      DBLifecycleTests.killedRecovery directory
      pure 0
    finally IO.FS.removeDirAll directory
  catch error => IO.eprintln s!"FAIL {error}"; pure 1

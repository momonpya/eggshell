module
public import tests.PackedOracle
@[expose] public section
namespace CompactionTests
open Lean Eggshell Eggshell.Storage
open PackedOracle

def verifyFrontier (db : DB.Database) : IO Unit := do
  let manifest ← db.session.writer.manifest.get
  let mut pending := manifest.root.toList
  let mut count := 0
  while !pending.isEmpty do
    let address :: rest := pending | break
    count := count + 1
    check (count ≤ 4096) "small compaction oracle exceeded its node guard"
    let node ← db.session.writer.reader.node address
    pending := node.zero.toList ++ node.one.toList ++ rest
    let pointers := address :: (match node.value with
      | some (.object info) => [info.address] | _ => [])
    for pointer in pointers do
      check (manifest.reclaimed ≤ pointer.serial) "current index references a deleted segment"
      if let some vacuum := manifest.vacuum then
        if pointer.serial == vacuum.serial then
          check (!vacuum.retiring && (vacuum.next == 0 || vacuum.next ≤ pointer.offset - DB.Segment.frameBytes))
            "actual disk index still references the processed scan prefix"
  exactCounts db

def drain (db : DB.Database) : IO Unit := do
  for _ in [:4096] do
    let result ← db.maintain 32 128
    if result.examined == 0 && !(← db.session.maintenanceDue) then return
  let catalog ← db.session.catalog.get
  let manifest ← db.session.writer.manifest.get
  let candidateDue ← catalog.queue.mapM fun cursor =>
    DB.CandidateLog.emptyAt (DB.Packed.objectRunDirectory db.directory) cursor
  let retirementDue ← catalog.retirementQueue.mapM fun cursor =>
    DB.CandidateLog.emptyAt (DB.Packed.objectRunDirectory db.directory) cursor
  throw (IO.userError s!"small compaction fixture did not converge: runs={catalog.runs.length} retired={catalog.retired.length} merging={catalog.merging.isSome} candidateEmpty={candidateDue} retirementEmpty={retirementDue} mergeCandidate={(DB.ObjectRun.mergeCandidate catalog.runs).isSome} automatic={← db.session.writer.automaticDue} stages={← (DB.Packed.objectStageDirectory db.directory).pathExists} epoch={manifest.epoch} external={manifest.externalRetirement} vacuum={manifest.vacuum.map fun v => (v.serial, v.next, v.limit, v.retiring)}")

def clearExternalRetirement (db : DB.Database) : IO Unit := do
  for _ in [:4096] do
    unless (← db.session.writer.manifest.get).externalRetirement do return
    let _ ← db.maintain 32 128
    pure ()
  throw (IO.userError "external run retirement did not converge")

def drainAutomatic (db : DB.Database) : IO Unit := do
  clearExternalRetirement db
  for _ in [:4096] do
    let logical ← db.session.writer.collectBatch 16
    let physical ← db.session.writer.compact 128 (checkpointEveryFrame := false) (automatic := true)
    if logical.count == 0 && physical.steps == 0 && !physical.deferred then return
  throw (IO.userError "small paced fixture did not converge")

/-- An independent small disk-size oracle. No production path enumerates the
directory or sums all segments to decide whether collection is due. -/
def packBytes (path : System.FilePath) : IO Nat := do
  let mut bytes := 0
  for shard in ← (path / "segments").readDir do
    for file in ← shard.path.readDir do
      if file.fileName.endsWith ".pack" then bytes := bytes + (← file.path.metadata).byteSize.toNat
  pure bytes

def exactMeter (db : DB.Database) : IO Unit := do
  let manifest ← db.session.writer.manifest.get
  check (!manifest.repair && manifest.vacuum.isNone) "meter oracle requires a completed recovery cycle"
  check ((← packBytes db.directory) == manifest.retainedBytes + (manifest.written - manifest.baseline))
    "physical bytes differ from retained-plus-appended accounting"

def value (label : String) : Object := .data label.toUTF8

def publish (path : System.FilePath) (label : String) : IO Unit :=
  DB.Database.withOpen path fun db => do
    let snapshot ← db.snapshot
    let ref ← db.objects.store.put (value label)
    db.session.annotate ref "fixture" ("computed:" ++ label)
    let _ ← (← (DB.Transaction.begin snapshot).set "source" (some ref)).commit
    pure ()

def cohorts (path : System.FilePath) : IO Unit := do
  publish path "original"
  let retired ← IO.mkRef (none : Option Nat)
  DB.ReadView.withOpen path fun old => do
    publish path "current"
    DB.Database.withOpen path fun db => do
      let _ ← db.session.writer.collect 128
      let mut deferred := false
      for _ in [:4096] do
        let result ← db.session.writer.compact 1
        check (result.steps ≤ 1) "compaction exceeded its one-step budget"
        verifyFrontier db
        if result.deferred then deferred := true; break
        if result.steps == 0 then break
      check deferred "old reader did not defer physical deletion"
      let manifest ← db.session.writer.manifest.get
      let some vacuum := manifest.vacuum | throw (IO.userError "missing deferred retirement")
      check (vacuum.retiring || manifest.externalRetirement)
        "deferred reader was not protected by a physical or external retirement barrier"
      retired.set (some vacuum.serial)
      check (← (DB.Segment.segmentPath path (DB.Segment.segmentId vacuum.serial)).pathExists)
        "old reader's file was deleted"
      check ((← old.get "source") == some (value "original").reference) "old snapshot changed"
      check ((← old.store.get (value "original").reference).encode == (value "original").encode)
        "old reader lost its bytes"
      DB.ReadView.withOpen path fun fresh => do
        check ((← fresh.get "source") == some (value "current").reference) "new cohort has stale data"
      let ref ← db.objects.store.put (value "writes continue while deletion is deferred")
      db.checkpoint "during-retirement" ref
  DB.Database.withOpen path fun db => do
    drain db
    let some serial ← retired.get | throw (IO.userError "missing retired ordinal")
    check (!(← (DB.Segment.segmentPath path (DB.Segment.segmentId serial)).pathExists))
      "retired file remains allocated"
    verifyFrontier db
    check ((← (← db.snapshot).get "source") == some (value "current").reference)
      "collection changed current data"
    check ((← db.session.annotation (value "current").reference "fixture") == some "computed:current")
      "physical compaction dropped source-owned metadata"
    check ((← db.progress "during-retirement").isSome) "concurrent durable write was lost"
  IO.println "PASS each-frame disk oracle, old/new reader cohorts, non-waiting deferred deletion, continued writes and released space"

def recoveryChild (path marker : System.FilePath) (label : String) : IO Unit := do
  if label == "reader" then
    return ← DB.ReadView.withOpen path fun view => do
      let _ ← view.get "source"
      FileSystem.atomicBytes marker "ready".toUTF8
      repeat IO.sleep 100
  DB.Database.withOpen path fun db => do
    clearExternalRetirement db
    let _ ← db.session.writer.collect 128
    let visited ← IO.mkRef (0 : Nat)
    for _ in [:4096] do
      let _ ← db.session.writer.compact (if label == "batched" then 16 else 1) (fun boundary => do
        if boundary == .relocated then visited.modify (· + 1)
        let count ← visited.get
        let selected := match boundary with
          | .relocated => label == "relocated" || (label == "batched" && count == 3)
          | .retired => label == "retired"
          | .deleted => label == "deleted"
        if selected then
          FileSystem.atomicBytes marker "ready".toUTF8
          repeat IO.sleep 100)
        (checkpointEveryFrame := label != "batched")
      pure ()
    throw (IO.userError "compactor did not reach its interruption boundary")

def interruption (path : System.FilePath) (label : String) : IO Unit := do
  publish path "preserved"
  DB.Database.withOpen path fun db => do
    let _ ← db.objects.store.put (value "garbage")
    pure ()
  let marker := path / "ready"
  let worker ← IO.Process.spawn {
    cmd := (← IO.appPath).toString
    args := #["child", path.toString, marker.toString, label]}
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:1000] do
      if ← marker.pathExists then ready := true; break
      if (← worker.tryWait).isSome then reaped.set true; break
      IO.sleep 10
    check ready "compaction child failed before the boundary"
    -- The collector remains paused here. Readers must enter even after the
    -- new epoch is visible or unlink has happened but its cursor is unpublished.
    DB.ReadView.withOpen path fun view => do
      check ((← view.get "source") == some (value "preserved").reference)
        "paused collector blocked a reader or exposed missing data"
    if label == "reader" then
      DB.Database.withOpen path fun db => do
        let _ ← db.session.writer.collect 128
        let mut deferred := false
        for _ in [:4096] do
          let result ← db.session.writer.compact 1
          if result.deferred then deferred := true; break
          if result.steps == 0 then break
        check deferred "live reader process did not protect its cohort"
    let killed ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString worker.pid]}
    check (killed.exitCode == 0) "failed to SIGKILL owned compactor"
    let _ ← worker.wait
    reaped.set true
    DB.Database.withOpen path fun db => do
      check ((← (← db.snapshot).get "source") == some (value "preserved").reference)
        "interrupted compaction lost published data"
      verifyFrontier db
      if label == "batched" then drainAutomatic db else drain db
      verifyFrontier db
      exactMeter db
    DB.ReadView.withOpen path fun view => do
      check ((← view.store.get (value "preserved").reference).encode == (value "preserved").encode)
        "resumed compaction changed immutable bytes"
  finally
    unless ← reaped.get do
      if (← worker.tryWait).isNone then worker.kill; let _ ← worker.wait; pure ()
  IO.println s!"PASS real SIGKILL after {label}: cursor recovery, reader guard release, idempotent deletion and unchanged bytes"

def orphan (path : System.FilePath) : IO Unit := do
  publish path "durable"
  let ordinal ← DB.Database.withOpen path fun db => do
    let before ← db.session.writer.manifest.get
    rejects (db.session.stage fun staged => do
      -- Simulate rollover with a small fixture. No 64-MiB allocation is needed.
      staged.writer.seal
      let _ ← staged.writer.append (value "unpublished rollover").encode
      let some sink ← staged.writer.sink.get | throw (IO.userError "rollover has no sink")
      FileSystem.appendAt sink.handle sink.bytes.toUInt64 "EG".toUTF8
      FileSystem.syncAppend sink.handle
      throw (IO.userError "interrupted partial frame") : IO Unit) "rollover injection did not fail"
    pure before.allocated
  DB.Database.withOpen path fun db => do
    drain db
    verifyFrontier db
    check ((← (← db.snapshot).get "source") == some (value "durable").reference)
      "orphan cleanup changed committed data"
    check (!(← (DB.Segment.segmentPath path (DB.Segment.segmentId ordinal)).pathExists))
      "unpublished partial rollover segment was not reclaimed"
  IO.println "PASS uncommitted rollover with partial frame: sealed extent bounds, no orphan import, eventual removal"

def unlinkBoundary (path : System.FilePath) : IO Unit := do
  FileSystem.durableDirectory path
  let outside := path / "retained"
  FileSystem.durableDirectory outside
  IO.FS.writeFile (outside / "value") "preserve"
  for (target, link) in [(outside, path / "parent-link"), (outside / "value", path / "leaf-link")] do
    let linked ← IO.Process.output {cmd := "/bin/ln", args := #["-s", target.toString, link.toString]}
    check (linked.exitCode == 0) "could not create owned unlink fixture"
  rejects (FileSystem.removeRegular (path / "parent-link" / "value").toString)
    "unlink followed a directory symlink"
  rejects (FileSystem.removeRegular (path / "leaf-link").toString) "unlink accepted a leaf symlink"
  check ((← IO.FS.readFile (outside / "value")) == "preserve") "unlink damaged a symlink target"
  let own := path / "owned"
  IO.FS.writeFile own "remove"
  check (← FileSystem.removeRegular own.toString) "regular file was not unlinked"
  check (!(← FileSystem.removeRegular own.toString)) "absent unlink was not idempotent"
  IO.println "PASS secure unlink boundary: no parent/leaf symlink traversal, exact regular removal and absent-file retry"

def coldBody (n : Nat) : Object := .data <|
  ByteArray.mk ((Array.range 3072).map fun offset => ((offset + 13 * n) % 256).toUInt8)

def seedCold (path : System.FilePath) : IO Unit := do
  DB.Database.withOpen path fun db => do
    for n in [:64] do db.checkpoint s!"cold-{n}" (← db.objects.store.put (coldBody n))
  DB.Database.withOpen path fun db => do
    drain db
    exactCounts db
    exactMeter db

def pacing (path : System.FilePath) : IO Unit := do
  seedCold path
  let before ← DB.Segment.readManifest path
  let cold ← DB.Database.withOpen path fun db => do
    db.session.writer.reader.location (← db.session.writer.manifest.get).root (coldBody 0).reference
  DB.Database.withOpen path fun db => do
    db.session.stage fun session => do
      let _ ← session.store.put (value "tiny unrelated update")
      pure ()
    let manifest ← db.session.writer.manifest.get
    let credit := manifest.written - manifest.baseline
    check (credit > 0 && 4 * credit < manifest.retainedBytes)
      s!"small-write fixture does not exercise pacing: {credit}/{manifest.retainedBytes}"
    check (!(← db.session.writer.automaticDue)) "small update scheduled a whole cold-range evacuation"
    let result ← db.session.writer.compact 128 (automatic := true)
    check (result.steps == 0 && (← db.session.writer.manifest.get).reclaimed == before.reclaimed)
      "sub-threshold update scanned the old range"
    check ((← db.session.writer.reader.location (← db.session.writer.manifest.get).root (coldBody 0).reference) == cold)
      "small unrelated update relocated cold data"
    exactMeter db
  DB.Database.withOpen path fun db => do
    check (!(← db.session.writer.automaticDue)) "reopen forgot the append credit gate"
    for n in [:64] do
      if ← db.session.writer.automaticDue then break
      let _ ← db.objects.store.put (value s!"new work {n}")
      pure ()
    check (← db.session.writer.automaticDue) "growing write debt never scheduled collection"
    let charged ← db.session.writer.manifest.get
    let startCredit := charged.written - charged.baseline
    let captured ← packBytes path
    check (DB.CompactionBudget.due charged.retainedBytes startCredit &&
      captured ≤ charged.retainedBytes + startCredit && captured ≤ 5 * startCredit)
      "actual captured physical range exceeds its proved charge"
    let _ ← db.session.writer.compact 1 (automatic := true)
    check ((← db.session.writer.manifest.get).vacuum.isSome) "admitted scan did not start"
  -- An active sweep continues even though its captured input is no longer a
  -- fresh request. Losing the writer cannot reset its accounting or cursor.
  DB.Database.withOpen path fun db => do
    check (← db.session.writer.automaticDue) "active sweep stopped after reopening"
    drainAutomatic db
    exactCounts db
    exactMeter db
    for n in [:16] do
      check ((← db.objects.store.get (coldBody n).reference).encode == (coldBody n).encode)
        "paced evacuation changed unrelated cold bytes"
  IO.println "PASS allocation-paced evacuation: unchanged cold addresses, persisted credit, charged captured bytes, resumed sweep and exact disk accounting"

def pacingRecovery (path : System.FilePath) : IO Unit := do
  seedCold path
  DB.Database.withOpen path fun db => do
    rejects (db.session.stage fun stage => do
      stage.writer.seal
      let _ ← stage.writer.append (value "unpublished allocation").encode
      let some sink ← stage.writer.sink.get | throw (IO.userError "orphan has no sink")
      FileSystem.appendAt sink.handle sink.bytes.toUInt64 "EG".toUTF8
      FileSystem.syncAppend sink.handle
      throw (IO.userError "lost writer") : IO Unit) "orphan injection did not fail"
  DB.Database.withOpen path fun db => do
    let manifest ← db.session.writer.manifest.get
    check (manifest.repair && !DB.CompactionBudget.due manifest.retainedBytes (manifest.written - manifest.baseline))
      "orphan fixture did not bypass an otherwise closed pacing gate"
    check (← db.session.writer.automaticDue) "write pacing hid an orphan allocation"
    drainAutomatic db
    exactCounts db
    exactMeter db
  let manifest ← DB.Segment.readManifest path
  for invalid in [{manifest with baseline := manifest.written + 1},
      {manifest with retainedBytes := manifest.baseline + 1},
      {manifest with format := "unknown"}] do
    check (!(DB.Segment.Manifest.decode invalid.encode).isOk) "invalid pacing metadata was accepted"
  IO.println "PASS zero-credit orphan recovery, incomplete frame cleanup, exact recovered accounting and malformed-budget rejection"

end CompactionTests

def main (args : List String) : IO UInt32 := do
  Eggshell.TestResources.requireFixture 65536 128
  match args with
  | ["child", path, marker, label] => CompactionTests.recoveryChild (.mk path) (.mk marker) label; pure 0
  | [] =>
    IO.FS.withTempDir fun root => do
      let root ← IO.FS.realPath root
      CompactionTests.cohorts (root / "cohorts")
      for label in ["relocated", "batched", "retired", "deleted", "reader"] do
        CompactionTests.interruption (root / label) label
      CompactionTests.orphan (root / "orphan")
      CompactionTests.unlinkBoundary (root / "unlink")
      CompactionTests.pacing (root / "pacing")
      CompactionTests.pacingRecovery (root / "pacing-recovery")
    pure 0
  | _ => throw (IO.userError "invalid compaction test arguments")

module
public import tests.PackedOracle
public import Eggshell.Maintenance
@[expose] public section

namespace MaintenanceTests
open Lean Eggshell Eggshell.Plugin PackedOracle

def seed (authority : System.FilePath) (session text : String) : IO (String × System.FilePath) := do
  let identity := (← IndexedAuthority.create authority).identity
  IndexedAuthority.withChat authority session fun db => do
    let snapshot ← db.snapshot
    let ref ← db.objects.store.put (.data text.toUTF8)
    let _ ← (← (DB.Transaction.begin snapshot).set "source" (some ref)).commit
    pure ()
  Maintenance.register (← sessionFiles session) authority session
  pure (identity, ← IO.ofExcept (IndexedAuthority.chatPath authority session))

def drain (session : String) (cursor : Maintenance.Cursor) : IO Nat := do
  for step in [:2048] do
    if (← Maintenance.tick session cursor) == .idle then return step
  throw (IO.userError "small automatic maintenance fixture did not converge")

def recovery (root : System.FilePath) : IO Unit := do
  let session := "recovery"
  let authority := root / "authority"
  let (identity, chat) ← seed authority session "old"
  let before ← FileSystem.boundedBytes (DB.Segment.manifestPath chat) 4096
  for _ in [:4] do IndexedAuthority.withExistingChat authority session identity fun _ => pure ()
  check ((← FileSystem.boundedBytes (DB.Segment.manifestPath chat) 4096) == before)
    "maintenance validation itself rewrote the physical manifest"
  let cursor ← Maintenance.Cursor.create
  try
    DB.ReadView.withOpen chat fun old => do
      let _ ← seed authority session "current"
      let mut deferred := false
      for _ in [:2048] do
        if (← Maintenance.tick session cursor) == .deferred then deferred := true; break
      check deferred "held reader did not defer scheduled deletion"
      let files ← sessionFiles session
      check (!(← (Maintenance.directory files).readDir).isEmpty) "deferred job was forgotten"
      check ((← old.get "source") == some (Storage.Object.data "old".toUTF8).reference)
        "scheduled collection changed a live reader"
    -- Losing the entire traversal cursor is a worker restart. The durable job
    -- and physical manifest suffice; no user action or next save is needed.
    Maintenance.close cursor
    let steps ← drain session cursor
    check ((← DB.Segment.readManifest chat).reclaimed > 0) "scheduled collection did not delete a segment"
    DB.ReadView.withOpen chat fun view => do
      check ((← view.get "source") == some (Storage.Object.data "current".toUTF8).reference)
        "resumed scheduler lost current work"
    let after ← FileSystem.boundedBytes (DB.Segment.manifestPath chat) 4096
    for _ in [:4] do check ((← Maintenance.tick session cursor) == .idle) "idle collector did not stop"
    check ((← FileSystem.boundedBytes (DB.Segment.manifestPath chat) 4096) == after)
      "idle scheduler created perpetual compaction work"
    IO.println s!"PASS durable registration, reader deferral, cursor restart, physical deletion and idle no-write ({steps} resumed slices)"
  finally Maintenance.close cursor

def multiple (root : System.FilePath) : IO Unit := do
  let cursor ← Maintenance.Cursor.create
  let (_, first) ← seed (root / "one") "multiple" "one"
  let (_, second) ← seed (root / "two") "multiple" "two"
  let (_, third) ← seed (root / "three") "other" "three"
  let temporary := Maintenance.directory (← sessionFiles "multiple") / ".egg-object-123-456"
  IO.FS.writeFile temporary "incomplete registration"
  try
    let _ ← Maintenance.tick "multiple" cursor
    let _ ← Maintenance.tick "other" cursor
    let _ ← drain "multiple" cursor
    let _ ← drain "other" cursor
    for path in [first, second, third] do
      check ((← DB.Segment.readManifest path).reclaimed > 0) "registry lost a target during cursor switching"
    check (!(← temporary.pathExists)) "interrupted registration kept the scheduler alive forever"
    IO.println "PASS multiple authorities, session-bound streaming traversal, bounded slices and interrupted-registration cleanup"
  finally Maintenance.close cursor

def unadmitted (root : System.FilePath) : IO Unit := do
  let session := "unadmitted"
  let authority := root / "unadmitted-authority"
  let (_, chat) ← seed authority session "retained"
  let registry := Maintenance.directory (← sessionFiles session)
  let before ← FileSystem.boundedBytes (DB.Segment.manifestPath chat) 4096
  let cursor ← Maintenance.Cursor.create
  let attempted ← IO.mkRef 0
  try
    let files ← sessionFiles session
    let temporary := registry / ".egg-object-live-registration"
    let held ← WorkAdmission.withGuard (Maintenance.registryGuard files) do
      IO.FS.writeFile temporary "not yet published"
      let began ← IO.monoMsNow
      let pulse ← Maintenance.tickWith session cursor fun _ => do
        throw (IO.userError "collector ran over a live registrar")
      check (pulse == .deferred && (← IO.monoMsNow) - began < 1000)
        "live registration did not defer collection immediately"
      check (← temporary.pathExists) "collector deleted a live registrar's temporary file"
      rejects (Maintenance.register files authority session) "registration bypassed its ownership guard"
    check held.isSome "could not own isolated maintenance registry"
    for _ in [:4] do
      if ← temporary.pathExists then
        let _ ← Maintenance.tickWith session cursor (fun _ => pure none)
        pure ()
    check (!(← temporary.pathExists))
      "abandoned registration was not cleaned after its owner released the guard"
    for _ in [:8] do
      let pulse ← Maintenance.tickWith session cursor fun _ => do
        attempted.modify (· + 1)
        pure none
      check (pulse == .deferred) "unadmitted maintenance became completed or idle"
      check (!(← registry.readDir).isEmpty) "unadmitted maintenance registration disappeared"
    check ((← attempted.get) == 8) "persistent scheduling cursor lost the denied target"
    check ((← FileSystem.boundedBytes (DB.Segment.manifestPath chat) 4096) == before)
      "denied maintenance changed the database"
    let _ ← drain session cursor
    check ((← registry.readDir).isEmpty && (← DB.Segment.readManifest chat).reclaimed > 0)
      "restored execution capacity did not finish the retained maintenance job"
    check ((Maintenance.SliceReply.checked ⟨257, false, false⟩).toOption.isNone)
      "worker reply bypassed the maintenance slice bound"
    IO.println "PASS denied maintenance retains registration and data, preserves scheduling progress, resumes collection and rejects oversized worker replies"
  finally Maintenance.close cursor

def permit (root : System.FilePath) : IO Unit := do
  let resources ← Maintenance.resourceRoot
  let nested ← Maintenance.withPermit resources do
    Maintenance.withPermit resources (pure true)
  check (nested == some none) "resource admission waited or admitted a second collector"
  let marker := root / "permit-ready"
  let child ← IO.Process.spawn {cmd := (← IO.appPath).toString, args := #["hold", marker.toString]}
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:400] do
      if ← marker.pathExists then ready := true; break
      IO.sleep 10
    check ready "permit child did not start"
    let began ← IO.monoMsNow
    check ((← Maintenance.withPermit resources (pure true)).isNone) "cross-process permit admitted twice"
    check ((← IO.monoMsNow) - began < 1000) "resource admission waited for another process"
    let killed ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (killed.exitCode == 0) "could not kill owned permit holder"
    let _ ← child.wait
    reaped.set true
    check ((← Maintenance.withPermit resources (pure true)) == some true)
      "killed permit holder left a stale lease"
    IO.println "PASS same-process and cross-process non-waiting admission, actual SIGKILL and automatic permit release"
  finally
    unless ← reaped.get do
      if (← child.tryWait).isNone then child.kill
      let _ ← child.wait
      pure ()

def corrupt (root : System.FilePath) : IO Unit := do
  let (identity, chat) ← seed (root / "corrupt-authority") "corrupt" "safe"
  let files ← sessionFiles "corrupt"
  let job : Maintenance.Job := {authority := (root / "corrupt-authority").toString, session := "corrupt", identity}
  let path := Maintenance.directory files / job.name
  let original ← IO.FS.readFile path
  IO.FS.writeFile path "malformed"
  let cursor ← Maintenance.Cursor.create
  try
    rejects (Maintenance.tick "corrupt" cursor) "malformed maintenance job became absent"
    check (← path.pathExists) "corrupt maintenance work was discarded"
    IO.FS.writeFile path original
    let _ ← drain "corrupt" cursor
    DB.ReadView.withOpen chat fun view => do
      check ((← view.get "source") == some (Storage.Object.data "safe".toUTF8).reference)
        "retry after corrupt registry changed source data"
    IO.println "PASS malformed registry fails closed, retains work, resumes after repair"
  finally Maintenance.close cursor

def directories (root : System.FilePath) : IO Unit := do
  let path := root / "directory"
  FileSystem.durableDirectory path
  for n in [:64] do IO.FS.writeFile (path / toString n) ""
  let handle ← FileSystem.openDirectory path.toString
  try
    let mut names := []
    for _ in [:65] do
      match ← FileSystem.nextDirectory handle with
      | none => break
      | some name => names := name :: names
    check (names.length == 64 && names.eraseDups.length == 64) "streaming directory lost or duplicated names"
  finally FileSystem.closeDirectory handle
  rejects (FileSystem.nextDirectory handle) "closed directory handle remained usable"
  let linked ← IO.Process.output {cmd := "/bin/ln", args := #["-s", path.toString, (root / "symlink").toString]}
  check (linked.exitCode == 0) "could not create owned directory symlink"
  rejects (FileSystem.openDirectory (root / "symlink").toString) "directory traversal followed symlink"
  IO.println "PASS streaming directory: exact small inventory, explicit close and symlink rejection"

def pacedJobs (root : System.FilePath) : IO Unit := do
  let authority := root / "paced-jobs"
  let session := "paced"
  let (identity, chat) ← seed authority session "saved work"
  let files ← sessionFiles session
  IndexedAuthority.withExistingChat authority session identity fun db => do
    for n in [:16] do
      let ref ← db.objects.store.put (.data (ByteArray.mk (Array.replicate 3072 n.toUInt8)))
      db.checkpoint s!"cold-{n}" ref
  let cursor ← Maintenance.Cursor.create
  try
    let _ ← drain session cursor
    let warm ← DB.Segment.readManifest chat
    IndexedAuthority.withExistingChat authority session identity fun db => do
      db.session.stage fun stage => do
        let _ ← stage.store.put (.data "small change".toUTF8)
        pure ()
      check (!(← db.session.writer.automaticDue)) "paced scheduler fixture lacks spare append credit"
    Maintenance.register files authority session
    let _ ← drain session cursor
    let small ← DB.Segment.readManifest chat
    check (small.reclaimed ≤ warm.reclaimed + 1 && small.vacuum.isNone &&
        small.written ≤ warm.written + 65536)
      s!"scheduler amplified a below-budget change: reclaimed={warm.reclaimed}->{small.reclaimed} written={warm.written}->{small.written} needsVacuum={small.needsVacuum} vacuum={small.vacuum.isSome}"
    IndexedAuthority.withExistingChat authority session identity fun db => do
      for n in [:16] do
        check ((← db.progress s!"cold-{n}").isSome)
          "below-budget maintenance lost a cold checkpoint"
    check ((← (Maintenance.directory files).readDir).isEmpty)
      "below-budget dirty range kept waking the collector"
    IndexedAuthority.withExistingChat authority session identity fun db => do
      for n in [:64] do
        if ← db.session.writer.automaticDue then break
        let _ ← db.objects.store.put (.data s!"subsequent work {n}".toUTF8)
        pure ()
      check (← db.session.writer.automaticDue) "later work did not reopen the collection gate"
    Maintenance.register files authority session
    let _ ← drain session cursor
    check ((← DB.Segment.readManifest chat).reclaimed > small.reclaimed)
      "later registration forgot the deferred physical debt"
    IO.println "PASS actual scheduler: below-budget debt remains durable without wakeups; later registration resumes reclamation"
  finally Maintenance.close cursor

def sourceCache (root : System.FilePath) : IO Unit := do
  let session := "source-cache"
  let files ← sessionFiles session
  let cache := SourceVerification.directory files
  let source := root / "source.c"
  let work := "read_file\n{\"path\":\"source.c\"}"
  let mut contents := ByteArray.empty
  for n in [:3] do
    contents := ByteArray.mk (Array.replicate (256 + n) (65 + n).toUInt8)
    IO.FS.writeBinFile source contents
    let result ← SourceVerification.inspectCurrent cache root.toString work 10000
    check ((result.bind (·.certificate)).map (·.content) == some (Freshness.fingerprint contents))
      "source cache did not certify the current file"
  check (← Maintenance.hasTargets files) "source cache alone did not schedule maintenance"
  check (!(← (Maintenance.directory files).pathExists)) "source verification created a registry marker"
  let cursor ← Maintenance.Cursor.create
  try
    DB.Database.withOpen cache fun _ => do
      let started ← IO.monoMsNow
      check ((← Maintenance.tick session cursor) == .deferred) "busy source writer did not defer"
      check ((← IO.monoMsNow) - started < 1000) "source collection waited for the search writer"
      let cached ← SourceVerification.inspectCurrent cache root.toString work
      check ((cached.bind (·.certificate)).map (·.content) == some (Freshness.fingerprint contents))
        "held source writer hid a completed current fingerprint"
      IO.FS.writeFile (root / "uncached.c") "uncached"
      check ((← SourceVerification.inspectCurrent cache root.toString
        "read_file\n{\"path\":\"uncached.c\"}").isNone)
        "held source writer certified a previously unchecked file"
      let (_, chat) ← seed (root / "source-authority") session "durable graph"
      for _ in [:256] do
        let _ ← Maintenance.tick session cursor
        if (← DB.Segment.readManifest chat).reclaimed > 0 then break
      check ((← DB.Segment.readManifest chat).reclaimed > 0)
        "busy source writer starved authority maintenance"
    -- The source DB is authoritative: no registration/re-registration is needed.
    Maintenance.close cursor
    let _ ← drain session cursor
    check ((← DB.Segment.readManifest cache).reclaimed > 0) "source-cache segments were never deleted"
    let result ← SourceVerification.inspectCurrent cache root.toString work 10000
    check ((result.bind (·.certificate)).map (·.content) == some (Freshness.fingerprint contents))
      "collection changed the current source certificate"
    let _ ← drain session cursor
    let before ← FileSystem.boundedBytes (DB.Segment.manifestPath cache) 4096
    for _ in [:4] do check ((← Maintenance.tick session cursor) == .idle) "idle source cache kept waking maintenance"
    check ((← FileSystem.boundedBytes (DB.Segment.manifestPath cache) 4096) == before)
      "opening an idle source cache generated more writes"
    IO.FS.writeFile (DB.Segment.manifestPath cache) "damaged"
    rejects (Maintenance.tick session cursor) "damaged source cache became idle/absent"
    check ((← IO.FS.readFile (DB.Segment.manifestPath cache)) == "damaged")
      "maintenance silently reinitialized a damaged source cache"
    IO.FS.writeBinFile (DB.Segment.manifestPath cache) before
    let _ ← drain session cursor
    IO.println "PASS source-cache maintenance: no registry marker, non-waiting contention, graph progress, physical deletion, unchanged certificate, idle no-write and corruption rejection"
  finally Maintenance.close cursor

def holdSource (source cache marker : System.FilePath) : IO Unit :=
  DB.Database.withOpen cache fun db => do
    let _ ← SourceVerification.inspectFile db source "read_file" "source.c"
      ((← IO.monoMsNow) + 10000) 1 fun job => do
        if job.state.pages == 2 then
          FileSystem.immutableBytes marker (toJson job).compress.toUTF8
          repeat IO.sleep 100
    throw (IO.userError "source child missed the interruption boundary")

def killedSource (root : System.FilePath) : IO Unit := do
  let session := "killed-source"
  let files ← sessionFiles session
  let cache := SourceVerification.directory files
  let source := root / "killed-source.c"
  let marker := root / "source-ready"
  let contents := ByteArray.mk (Array.replicate 12289 42)
  IO.FS.writeBinFile source contents
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString,
    args := #["hold-source", source.toString, cache.toString, marker.toString]}
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:500] do
      if ← marker.pathExists then ready := true; break
      IO.sleep 10
    check ready "source child did not publish a partial checkpoint"
    let killed ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (killed.exitCode == 0) "could not kill owned source child"
    let _ ← child.wait
    reaped.set true
    check (!(← (Maintenance.directory files).pathExists)) "source recovery depends on a registry marker"
    let cursor ← Maintenance.Cursor.create
    try
      let _ ← drain session cursor
      check ((← DB.Segment.readManifest cache).reclaimed > 0)
        "interrupted source work did not receive automatic collection"
      DB.Database.withOpen cache fun db => do
        let some ref ← (← db.snapshot).tableGet SourceVerification.progressTable source.toString |
          throw (IO.userError "source maintenance lost the partial checkpoint")
        let unfinished ← SourceVerification.load db.objects.store ref
        check ((toJson unfinished).compress.toUTF8 == (← FileSystem.boundedBytes marker 16384) &&
          unfinished.result.isNone) "source maintenance changed or certified an unfinished prefix"
        let pages ← IO.mkRef ([] : List Nat)
        let result ← SourceVerification.inspectFile db source "read_file" "source.c"
          ((← IO.monoMsNow) + 10000) 1 (fun job => pages.modify (job.state.pages :: ·))
        check ((← pages.get).reverse == [3, 4]) "collection caused hashing to restart at byte zero"
        check (result.certificate.map (·.content) == some (Freshness.fingerprint contents))
          "resumed source certificate differs from the full hash"
      let _ ← drain session cursor
      IO.println "PASS SIGKILL source worker: automatic collection without registration preserves the exact partial checkpoint, resume offset and full-reference hash"
    finally Maintenance.close cursor
  finally
    unless ← reaped.get do
      if (← child.tryWait).isNone then child.kill
      let _ ← child.wait
      pure ()

end MaintenanceTests

def main (args : List String) : IO UInt32 := do
  Eggshell.TestResources.requireFixture 65536 128
  match args with
  | ["hold", marker] =>
    let _ ← Eggshell.Plugin.Maintenance.withPermit (← Eggshell.Plugin.Maintenance.resourceRoot) do
      IO.FS.writeFile (.mk marker) "ready"
      repeat IO.sleep 100
    pure 0
  | ["hold-source", source, cache, marker] =>
    MaintenanceTests.holdSource source cache marker
    pure 0
  | ["cases", path] =>
    let root := System.FilePath.mk path
    MaintenanceTests.recovery root
    MaintenanceTests.multiple root
    MaintenanceTests.unadmitted root
    MaintenanceTests.permit root
    MaintenanceTests.corrupt root
    MaintenanceTests.directories root
    MaintenanceTests.pacedJobs root
    MaintenanceTests.sourceCache root
    MaintenanceTests.killedSource root
    pure 0
  | [] => IO.FS.withTempDir fun path => do
    let root ← IO.FS.realPath path
    let child ← IO.Process.spawn {
      cmd := (← IO.appPath).toString, args := #["cases", root.toString],
      env := #[("EGGSHELL_DATA_ROOT", some (root / "data").toString),
        ("EGGSHELL_RESOURCE_ROOT", some (root / "resources").toString)]}
    child.wait
  | _ => throw (IO.userError "invalid maintenance fixture")

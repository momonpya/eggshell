module

public import tests.ResourceGuard

public import Eggshell.Daemon

@[expose] public section

open Lean Eggshell Eggshell.Plugin

def require (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

structure StorageWriteProfile where
  catalogCopies : Nat
  catalogBytes : Nat
  runBytes : Nat

/-- Attribute the writes of the actual hook fixture without loading the
stored graph. This is diagnostic output for the vertical replacement gate. -/
def storageWriteProfile (directory : System.FilePath) : IO StorageWriteProfile :=
  DB.Database.withOpen directory fun db => do
    let writer := db.session.writer
    let manifest ← writer.manifest.get
    let some tail := manifest.tail | throw (IO.userError "vertical profile has no committed tail")
    let mut buckets : Std.HashMap String (Nat × Nat) := {}
    let mut catalogPayloads : List String := []
    for serial in [manifest.reclaimed:tail.serial + 1] do
      let limit ← if serial == tail.serial then pure tail.bytes
        else DB.Segment.readExtent directory serial
      let handle ← writer.reader.handle (DB.Segment.segmentId serial) serial
      let mut offset := DB.Segment.magic.size
      while offset < limit do
        let header ← FileSystem.readPage handle offset.toUInt64 DB.Segment.frameBytes.toUSize
        let frame ← IO.ofExcept (DB.Segment.Frame.decode header)
        require (DB.Segment.frameFits offset frame.size limit)
          "vertical profile frame exceeds committed extent"
        let payload ← writer.reader.read
          ⟨offset + DB.Segment.frameBytes, frame.size, frame.digest, serial⟩
        let label ← if payload[0]! ≤ 2 then do
          match ← IO.ofExcept (Storage.Object.decode payload) with
          | .data _ => pure "object.data"
          | .branch _ _ => pure "object.branch"
          | .record metadata _ =>
              pure (if metadata.startsWith "eggshell.radix.page.v2:" then "object.radix"
                else if metadata.startsWith "[\"eggshell.logical.unit.v1\"" then "object.unit"
                else if metadata.startsWith "eggshell.anchor." then "object.anchor"
                else if metadata.startsWith "[\"eggshell.position.v1\"" then "object.position"
                else "object.other")
        else do
          let node ← IO.ofExcept (DB.Segment.Node.decode payload)
          match node.value with
            | none => pure "index.routing"
            | some (.object _) => pure "index.object"
            | some (.root _ _) => pure "index.root"
            | some (.externalRoot _ _) => pure "index.external-root"
            | some (.garbage _ _) => pure "index.garbage"
            | some (.annotation _ _) => pure "index.annotation"
            | some (.catalog _ payload) =>
                catalogPayloads := payload :: catalogPayloads
                pure "index.catalog"
        let (count, bytes) := buckets.getD label (0, 0)
        buckets := buckets.insert label (count + 1, bytes + DB.Segment.frameBytes + frame.size)
        offset := DB.Segment.frameEnd offset frame.size
    for (label, count, bytes) in buckets.toArray.mergeSort (fun a b => a.1 ≤ b.1) do
      IO.println s!"VERTICAL PROFILE {label}: {count} frames, {bytes} bytes"
    let uniqueCatalogs := catalogPayloads.eraseDups
    IO.println s!"VERTICAL PROFILE catalog states: {catalogPayloads.length} copies, {uniqueCatalogs.length} distinct, {uniqueCatalogs.foldl (fun total payload => total + payload.utf8ByteSize) 0} distinct payload bytes"
    let mut prior : Option DB.ObjectRun.StoredCatalog := none
    let mut runChanges := 0
    let mut retiredChanges := 0
    let mut mergeChanges := 0
    let mut queueChanges := 0
    let mut minRuns := 1000000
    let mut maxRuns := 0
    for payload in catalogPayloads.reverse do
      let catalog ← IO.ofExcept (DB.ObjectRun.StoredCatalog.decode payload)
      minRuns := min minRuns catalog.runs.length
      maxRuns := max maxRuns catalog.runs.length
      for before in prior do
        if before.runs != catalog.runs then runChanges := runChanges + 1
        if before.retired != catalog.retired then retiredChanges := retiredChanges + 1
        if before.merging != catalog.merging then mergeChanges := mergeChanges + 1
        if before.queue != catalog.queue || before.retirementQueue != catalog.retirementQueue then
          queueChanges := queueChanges + 1
      prior := some catalog
    IO.println s!"VERTICAL PROFILE catalog transitions: runs={runChanges} retired={retiredChanges} merge={mergeChanges} queues={queueChanges} active-range={minRuns}-{maxRuns}"
    let catalog ← db.session.catalog.get
    let runBytes := catalog.runs.foldl (fun total run => total + run.input.extent.bytes) 0
    let mut physicalRunBytes := 0
    let mut physicalRunFiles := 0
    let mut canonicalRunFiles := 0
    let mut pinnedRunFiles := 0
    for path in ← (DB.Packed.objectRunDirectory directory).walkDir do
      let metadata ← path.symlinkMetadata
      if metadata.type == .file then
        physicalRunBytes := physicalRunBytes + metadata.byteSize.toNat
        physicalRunFiles := physicalRunFiles + 1
        if path.parent == some (DB.Packed.objectRunDirectory directory) then
          canonicalRunFiles := canonicalRunFiles + 1
        else pinnedRunFiles := pinnedRunFiles + 1
    IO.println s!"VERTICAL PROFILE object-runs: {catalog.runs.length} active, {catalog.retired.length} retired, {runBytes} acknowledged bytes; {canonicalRunFiles} canonical + {pinnedRunFiles} pinned files, {physicalRunFiles} retained files, {physicalRunBytes} physical bytes"
    let catalogPhysical := buckets.getD "index.catalog" (0, 0)
    pure ⟨catalogPhysical.1, catalogPhysical.2, physicalRunBytes⟩

def searchReplyTests : IO Unit := do
  let empty ← IO.ofExcept (Worker.decodeSearchReply .null)
  require empty.isNone "completed empty search did not decode as no matches"
  for message in ["source generation changed", "source comparison checkpoint busy",
      "indexed search unresolved: request deadline"] do
    match Worker.decodeSearchReply (Json.mkObj [("error", .str message)]) with
    | .error actual => require (actual == message) "search failure lost its cause"
    | .ok _ => throw (IO.userError "failed search became a successful response")
  for malformed in [.bool false, Json.mkObj [], Json.mkObj [("error", toJson (1 : Nat))]] do
    match Worker.decodeSearchReply malformed with
    | .error _ => pure ()
    | .ok _ => throw (IO.userError "malformed search reply became a successful response")
  IO.println "PASS search reply protocol: completed empty search, failure causes and malformed responses remain distinct"

def awaitCondition (condition : IO Bool) (label : String) (attempts : Nat := 400) : IO Unit := do
  for _ in [0:attempts] do
    if ← condition then return
    IO.sleep 25
  throw (IO.userError ("condition did not complete: " ++ label))

def readObject (path : System.FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile path))

structure Fixture where
  root : System.FilePath
  binary : System.FilePath
  helper : System.FilePath

def Fixture.files (f : Fixture) (session := "chat") := f.root / "data" / "sessions" / session
def Fixture.config (f : Fixture) := f.root / "global.toml"
def Fixture.env (f : Fixture) : Array (String × Option String) := #[
  ("EGGSHELL_DATA_ROOT", some (f.root / "data").toString),
  ("EGGSHELL_RESOURCE_ROOT", some (f.root / "resources").toString),
  ("EGGSHELL_CONFIG", some f.config.toString),
  ("EGGSHELL_PREFIX", some (f.root / "runtime").toString), ("PLUGIN_ROOT", none), ("CODEX_THREAD_ID", none)]

def Fixture.input (f : Fixture) (event : String) (session := "chat") (extra : List (String × Json) := []) :=
  Json.mkObj ([("hook_event_name", .str event), ("session_id", .str session),
    ("turn_id", .str "turn"), ("cwd", .str f.root.toString)] ++ extra)

def Fixture.hook (f : Fixture) (event : String) (session := "chat") (extra : List (String × Json) := [])
    (cwd : Option String := none) : IO Json := do
  let started ← IO.monoMsNow
  let result ← IO.Process.output {
    cmd := f.binary.toString
    args := #["codex-hook"]
    cwd := some f.root
    env := f.env } (some ((f.input event session extra).setObjVal! "cwd" (.str (cwd.getD f.root.toString))).compress)
  let elapsed := (← IO.monoMsNow) - started
  -- Measure the complete client process, including stdin, durable capture,
  -- daemon startup, search, stdout and acknowledgement. Fast notification
  -- hooks have a different host limit; success is not just exit code zero.
  let limit := if ["Stop", "Interrupt", "PostCompact", "SessionEnd"].contains event
    then 3000 else 30000
  require (elapsed < limit) s!"{event} exceeded its configured host deadline: {elapsed}/{limit}ms"
  require (result.exitCode == 0) result.stderr
  if !result.stderr.isEmpty then IO.eprintln s!"{event}/{session}: {result.stderr}"
  IO.ofExcept (Json.parse result.stdout)

def Fixture.start (f : Fixture) (session := "chat") : IO Unit := do
  let _ ← f.hook "SessionStart" session
  let _ ← f.hook "UserPromptSubmit" session [("prompt", .str "Inspect the clock implementation")]

def Fixture.post (f : Fixture) (marker : String) (session := "chat") (id := "probe") : IO Unit := do
  IO.FS.writeFile (f.root / "clock.c") marker
  let _ ← f.hook "PostToolUse" session [("tool_name", .str "read_file"), ("tool_use_id", .str id),
    ("tool_input", Json.mkObj [("path", .str "clock.c")]),
    ("tool_response", .str marker)]

/-- Stable logical snapshot for test assertions.  Native authorities are
directories of independent chat databases, so inspect their published owner
index instead of reopening the removed whole-graph file representation. -/
def Fixture.egg (f : Fixture) : IO String := do
  let authority := f.root / "work.egg"
  if !(← authority.pathExists) then return ""
  unless ← authority.isDir do
    throw (IO.userError "fixture authority is not the native indexed database")
  let heads := IndexedAuthority.headDirectory authority
  if !(← heads.isDir) then return (toJson ([] : List String)).compress
  let mut documents : List String := []
  for entry in ← heads.readDir do
    if !entry.fileName.endsWith ".json" then continue
    let notice ← IndexedAuthority.readHeadPath entry.path
    let current ← DB.ReadView.withOpen (authority / "chats" / notice.chat) fun view => do
      let mut cursor := DB.Cursor.begin (← view.tableRoot "owners")
      let mut rows : List String := []
      while !cursor.todo.isEmpty do
        let page ← DB.rows view.store cursor 64
        for owner in page.values do
          let frame ← DB.MemoryIndex.readDocumentFrame view.store owner
          let source ← DB.MemoryIndex.readSource view.store frame.source
          let work ← DB.MemoryIndex.readSourceString view.store frame.work
          let body ← DB.MemoryIndex.readSourceString view.store frame.body
          rows := (toJson (source, work, body, frame.relation)).compress :: rows
        cursor := page.next
      pure rows
    documents := current ++ documents
  pure (toJson (documents.mergeSort fun left right => left ≤ right)).compress

def Fixture.contains (f : Fixture) (marker : String) : IO Bool := do
  pure (((← f.egg).splitOn marker).length > 1)

def Fixture.saved (f : Fixture) (marker : String) : IO Unit := awaitCondition (f.contains marker) marker

def Fixture.queue (f : Fixture) (session := "chat") : IO (Array System.FilePath) := do
  let root := f.files session / "checkpoints"
  if !(← root.isDir) then return #[]
  return (← root.readDir).filterMap fun entry => if entry.fileName.endsWith ".json" then some entry.path else none

def Fixture.endpoint (f : Fixture) (session := "chat") : IO Daemon.Endpoint := do
  IO.ofExcept (fromJson? (← readObject (f.files session / "daemon.json")))

def Fixture.control (f : Fixture) (command : String) : IO UInt32 := do
  let result ← IO.Process.output {
    cmd := f.binary.toString
    args := #["egg", command]
    cwd := some f.root
    env := f.env.push ("CODEX_THREAD_ID", some "chat") }
  pure result.exitCode

def locked (path : System.FilePath) (action : IO α) : IO α := do
  let lock ← IO.FS.Handle.mk path .append
  lock.lock
  try action finally lock.unlock

def Fixture.chatDirectory (f : Fixture) (session := "chat") : IO System.FilePath := do
  IO.ofExcept (IndexedAuthority.chatPath (f.root / "work.egg") session)

/-- Hold the actual native per-chat writer. Fault injection must contend with
the storage engine used by hooks, never a retired `.egg.guard` filename. -/
def Fixture.withWriterHeld (f : Fixture) (action : IO α) (session := "chat") : IO α := do
  IndexedAuthority.withChat (f.root / "work.egg") session fun _ => action

/-- Administrative fixture edits are not hook writes. They never queue behind
a live collector in production code; this helper only waits for the current
bounded maintenance slice to release the chat writer before injecting a test
race or retraction. -/
partial def withChatAvailable (authority : System.FilePath) (session : String)
    (action : DB.Database → IO α) (attempts : Nat := 2000) : IO α := do
  try IndexedAuthority.withChat authority session action
  catch error =>
    if attempts == 0 ||
        !error.toString.contains "this chat already has a writer; durable work remains queued" then
      throw error
    IO.sleep 5
    withChatAvailable authority session action (attempts - 1)

def killPid (pid : Nat) : IO Unit := do
  let _ ← IO.Process.output { cmd := "/bin/kill", args := #["-KILL", toString pid] }

def firstTests (f : Fixture) : IO Unit := do
  f.start
  f.post "EARLY_RESULT"
  f.saved "EARLY_RESULT"
  let pending ← readObject (f.files / "pending.json")
  require (pending.getObjValD "finalMessage" == .null) "partial work became a final answer"
  f.start "reader"
  let reply ← f.hook "PreToolUse" "reader" [("tool_name", .str "read_file"), ("tool_use_id", .str "reuse"),
    ("tool_input", Json.mkObj [("path", .str "clock.c")])]
  require ((reply.compress.splitOn "permissionDecision").length > 1) "partial work not reusable"
  let before ← f.egg
  f.post "EARLY_RESULT"
  awaitCondition ((·.isEmpty) <$> f.queue) "duplicate queue drain"
  require ((← f.egg) == before) "replay changed saved graph"
  for name in ["work.egg.tmp", "work.egg.tmp-999999-0"] do IO.FS.writeFile (f.root / name) "{incomplete"
  f.post "AFTER_ABANDONED_TEMP" "chat" "after-temp"
  f.saved "AFTER_ABANDONED_TEMP"
  require (← f.contains "EARLY_RESULT") "earlier outcome disappeared"
  let _ ← IO.ofExcept (Json.parse (← f.egg))
  for name in ["work.egg.tmp", "work.egg.tmp-999999-0"] do
    require ((← IO.FS.readFile (f.root / name)) == "{incomplete") "abandoned evidence overwritten"
  IO.println "Core lifecycle: partial save, cross-chat reuse, replay and abandoned writes passed"

def contentionTests (f : Fixture) : IO Unit := do
  f.start
  f.withWriterHeld do
    f.post "AFTER_AUTHORITY_LOCK"
    awaitCondition ((!·.isEmpty) <$> f.queue) "checkpoint while authority locked"
    let start ← IO.monoMsNow
    let _ ← f.hook "Stop"
    require ((← IO.monoMsNow) - start < 2500) "Stop waited for the authority lock"
    IO.sleep 1300
    require (!(← f.queue).isEmpty && !(← f.contains "AFTER_AUTHORITY_LOCK")) "busy-authority receipt lost"
  f.saved "AFTER_AUTHORITY_LOCK"
  awaitCondition ((·.isEmpty) <$> f.queue) "authority queue drain"
  f.start "journal"
  f.withWriterHeld (session := "journal") do
    f.post "RECOVERED_JOURNAL" "journal"
    for path in ← f.queue "journal" do IO.FS.removeFile path
    require (!(← f.contains "RECOVERED_JOURNAL")) "save fixture failed to stop consumer"
  f.saved "RECOVERED_JOURNAL"
  IO.println "Core lifecycle: authority contention and journal recovery passed"

def crashTests (f : Fixture) : IO Unit := do
  f.start
  f.withWriterHeld (pure ())
  let writerLock := (← f.chatDirectory) / "writer.lock"
  let marker := f.root / "lock-held"
  let owner ← IO.Process.spawn {
    cmd := f.helper.toString
    args := #["hold-lock", writerLock.toString, marker.toString]
    setsid := true }
  try
    awaitCondition marker.pathExists "lock-owner startup"
    f.post "AFTER_LOCK_OWNER_CRASH"
    killPid owner.pid.toNat
    f.saved "AFTER_LOCK_OWNER_CRASH"
  finally
    try owner.kill catch _ => pure ()
    let _ ← owner.wait
    pure ()
  f.start "restart"
  f.withWriterHeld (session := "restart") do
    f.post "AFTER_MANAGER_CRASH" "restart"
    let before ← f.endpoint "restart"
    killPid before.pid
    let _ ← f.hook "SessionStart" "restart"
    require ((← f.endpoint "restart").secret != before.secret) "manager was not replaced"
  f.saved "AFTER_MANAGER_CRASH"
  f.start "writer"
  f.withWriterHeld (session := "writer") do
    f.post "AFTER_WRITER_CRASH" "writer"
    let manager := (← f.endpoint "writer").pid
    let writer ← IO.mkRef (none : Option Nat)
    awaitCondition (do
      let listing ← IO.Process.run { cmd := "ps", args := #["-axo", "pid,ppid,args"] }
      for line in listing.splitOn "\n" do
        let parts := line.splitOn " " |>.filter (!·.isEmpty)
        if parts[1]? == some (toString manager) && (line.splitOn "codex-worker save").length > 1 then
          writer.set (parts.head?.bind String.toNat?)
      return (← writer.get).isSome) "save worker startup"
    killPid (← writer.get).get!
    require (!(← f.queue "writer").isEmpty) "writer crash lost checkpoint"
  f.saved "AFTER_WRITER_CRASH"
  IO.println "Core lifecycle: killed lock owner, manager and save worker recovered"

def isolationTests (f : Fixture) : IO Unit := do
  let tasks ← (List.range 4).mapM fun _ => IO.asTask (f.hook "SessionStart") .dedicated
  for task in tasks do let _ ← IO.ofExcept (← IO.wait task); pure ()
  f.start "second"
  let first ← f.endpoint
  let second ← f.endpoint "second"
  require (first.port != second.port && first.secret != second.secret) "chats share manager identity"
  let rejected ← try
      let _ ← Daemon.exchange first "hook" (f.input "PostCompact" "second")
      pure false
    catch _ => pure true
  require rejected "manager accepted another chat's event"
  let duplicate ← IO.Process.output { cmd := f.binary.toString, args := #["codex-daemon", "chat"], env := f.env }
  require (duplicate.exitCode != 0) "duplicate manager acquired the lease"
  IO.FS.writeFile (f.files / "state.json") "tr"
  IO.FS.writeFile (f.files / "pending.json") "tr"
  let old ← IO.FS.readFile f.config
  IO.FS.writeFile f.config "invalid"
  require ((← f.control "off") == 0) "off could not recover broken state"
  require ((← readObject (f.files / "state.json")).getObjValD "enabled" == .bool false) "off did not disable"
  let reply ← f.hook "PostCompact"
  require (reply == Json.mkObj []) "disabled compaction emitted instructions"
  IO.FS.writeFile f.config (old.replace "work\"" "research\"" |>.replace "profiles.work" "profiles.research")
  require ((← f.control "on") == 0) "on did not resolve repaired configuration"
  IO.println "Core lifecycle: manager isolation, duplicate lease and corrupt-state control passed"

def deliveryTests (f : Fixture) : IO Unit := do
  f.start "seed"
  f.post "FIRST_CLOCK_OBSERVATION" "seed"
  f.saved "FIRST_CLOCK_OBSERVATION"
  f.start "reader"
  let fields := [("tool_name", .str "read_file"), ("tool_use_id", .str "first"),
    ("tool_input", Json.mkObj [("path", .str "clock.c")])]
  let first ← f.hook "PreToolUse" "reader" fields
  require ((first.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" == .str "deny") "first outcome not reused"
  f.start "second-seed"
  f.post "SECOND_CLOCK_OBSERVATION" "second-seed"
  f.saved "SECOND_CLOCK_OBSERVATION"
  let fields := fields.map fun (k,v) => (k, if k == "tool_use_id" then .str "second" else v)
  let second ← f.hook "PreToolUse" "reader" fields
  require ((second.compress.splitOn "SECOND_CLOCK_OBSERVATION").length > 1) "new evidence ignored after prior denial"
  let again ← f.hook "PreToolUse" "reader" (fields.map fun (k,v) => (k, if k == "tool_use_id" then .str "third" else v))
  require (!((again.getObjValD "hookSpecificOutput").getObjVal? "permissionDecision").isOk)
    "unchanged evidence caused repeated denial"
  f.start "lost-receipt"
  let _ ← f.hook "PostCompact" "lost-receipt"
  let endpoint ← f.endpoint "lost-receipt"
  let _ ← Daemon.exchange endpoint "hook" (f.input "PreToolUse" "lost-receipt" (fields ++ [("_eggshell_receipt", .str "lost")]))
  let delivered := do
    let state ← readObject (f.files "lost-receipt" / "state.json")
    let graphs ← IO.ofExcept (state.getObjValAs? (List String) "deliveredGraphs")
    pure (graphs.any (·.startsWith "g:"))
  require (!(← delivered)) "lost receipt marked graph delivered"
  let _ ← f.hook "PostCompact" "lost-receipt"
  let _ ← Daemon.exchange endpoint "ack" (Json.mkObj [("receipt", .str "lost")])
  require (!(← delivered)) "old-context receipt was accepted"
  IO.println "Core lifecycle: changed evidence, unchanged denial suppression and lost/stale receipts passed"

def deadlineTest (f : Fixture) : IO Unit := do
  f.start "seed"
  f.post "DEADLINE_SEED" "seed"
  let _ ← f.hook "Stop" "seed" [("last_assistant_message", .str "Clock result for retrieval")]
  f.saved "Clock result for retrieval"
  let _ ← f.hook "SessionStart" "deadline"
  let endpoint ← f.endpoint "deadline"
  let clock ← Daemon.exchange endpoint "ping" .null
  let some peer := clock.toNat? | throw (IO.userError "invalid peer monotonic clock")
  let start ← IO.monoMsNow
  let output ← Daemon.exchange endpoint "hook" (f.input "UserPromptSubmit" "deadline" [
    ("prompt", .str "Recall the clock result"),
    ("_eggshell_deadline", toJson peer), ("_eggshell_receipt", .str "expired")])
  require ((← IO.monoMsNow) - start < 2000) "expired search exceeded its transport deadline"
  require ((← IO.ofExcept (Json.parse output)) == Json.mkObj []) "expired search published context"
  f.post "SAVED_AFTER_DEADLINE" "deadline"
  f.saved "SAVED_AFTER_DEADLINE"
  IO.println "Core lifecycle: expired native search published nothing and subsequent work saved"

abbrev HeldWorker := IO.Process.Child {stdin := .piped, stdout := .piped, stderr := .inherit}

/-- The test controller keeps the input pipe open after killing this launcher.
The real worker inherits the pipe and keeps its active guard while awaiting a
request, independently of the launcher's reservation and lifetime. -/
def holdWorkerLaunch (root binary marker : System.FilePath) : IO Unit := do
  let admitted ← WorkAdmission.withLaunch root .search fun ticket => do
    let child ← IO.Process.spawn {
      cmd := binary.toString, args := #["codex-worker", "search", toString ticket.slot.val],
      stdin := .inherit, stdout := .null, stderr := .inherit, setsid := true }
    try
      FileSystem.immutableBytes marker (toJson (child.pid.toNat, ticket.slot.val)).compress.toUTF8
      repeat IO.sleep 100
    finally
      if (← child.tryWait).isNone then
        child.kill
        let _ ← child.wait
        pure ()
  require admitted.isSome "isolated launcher could not reserve an execution lane"

def supervisorDeathTest (f : Fixture) : IO Unit := do
  let resources := f.root / "resources"
  let marker := f.root / "launch-holder.json"
  let launcher ← IO.Process.spawn {
    cmd := f.helper.toString,
    args := #["hold-worker-launch", resources.toString, f.binary.toString, marker.toString],
    env := f.env, stdin := .piped, stdout := .null, stderr := .inherit }
  let orphan ← IO.mkRef (none : Option Nat)
  let reaped ← IO.mkRef false
  try
    awaitCondition marker.pathExists "worker launch reservation"
    let (pid, slot) : Nat × Nat ← IO.ofExcept (fromJson? (← readObject marker))
    orphan.set (some pid)
    let ticket : WorkAdmission.Ticket ← if valid : slot < 2 then pure ⟨.search, slot, valid⟩
      else throw (IO.userError "invalid execution slot from test launcher")
    awaitCondition (do pure (← WorkAdmission.withActive resources ticket (pure ())).isNone)
      "child execution guard before supervisor death"
    require ((← WorkAdmission.withGuard (WorkAdmission.path resources ticket true) (pure ())).isNone)
      "launcher did not own its reservation"
    killPid launcher.pid.toNat
    let _ ← launcher.wait
    reaped.set true
    require ((← WorkAdmission.withGuard (WorkAdmission.path resources ticket true) (pure ())).isSome)
      "killed launcher left a stale reservation"
    require ((← WorkAdmission.withActive resources ticket (pure ())).isNone)
      "supervisor death released a still-running child's execution guard"
    let other : WorkAdmission.Ticket := ⟨.search, if slot == 0 then 1 else 0⟩
    let checked ← WorkAdmission.withActive resources other do
      let entered ← WorkAdmission.withLaunch resources .search (fun _ => pure ())
      require entered.isNone "launcher death admitted extra work over a live child"
    require checked.isSome "isolated second execution lane was busy"
    killPid pid
    orphan.set none
    awaitCondition (do pure (← WorkAdmission.withActive resources ticket (pure ())).isSome)
      "orphan worker exit releases execution guard"
    IO.println "PASS SIGKILL supervisor: launch reservation releases, real child remains guarded, no extra admission, child death releases capacity"
  finally
    unless ← reaped.get do
      if (← launcher.tryWait).isNone then
        launcher.kill
        let _ ← launcher.wait
        pure ()
    if let some pid ← orphan.get then killPid pid

def registryCheckpointHookTest (f : Fixture) : IO Unit := do
  TestResources.requireFixture 4096 32
  let authority := f.root / "work.egg"
  let _ ← IndexedAuthority.create authority
  f.start "seed"
  let chat ← IO.ofExcept (IndexedAuthority.chatPath authority "seed")
  let published := do
    if !(← (DB.Segment.manifestPath chat).pathExists) then return false
    try DB.ReadView.withOpen chat fun view => do
      pure ((← DB.counter view.store (← view.get DB.MemoryIndex.populationKey)) == 1)
    catch _ => pure false
  let held ← WorkAdmission.withGuard (f.files "seed" / "maintenance.guard") do
    f.post "RETAINED_AFTER_INDEX_COMMIT" "seed"
    awaitCondition published "indexed commit while maintenance registration is busy"
    require (!(← f.queue "seed").isEmpty) "busy registration discarded the committed save request"
    require (!(← (f.files "seed" / "maintenance").pathExists))
      "live registrar ownership was bypassed"
    let _ ← f.hook "PostCompact" "seed"
    require (!(← f.queue "seed").isEmpty) "compaction discarded a save awaiting registration"
  require held.isSome "could not reserve isolated registry ownership"
  awaitCondition ((·.isEmpty) <$> f.queue "seed") "registration and save acknowledgement after release"
  require (← published) "registration retry duplicated or lost the indexed observation"
  f.start "reader"
  let reused ← f.hook "PreToolUse" "reader" [("tool_name", .str "read_file"),
    ("tool_use_id", .str "registered-reuse"),
    ("tool_input", Json.mkObj [("path", .str "clock.c")])]
  require (reused.compress.contains "RETAINED_AFTER_INDEX_COMMIT")
    "replayed indexed save was not reusable after registry contention"
  IO.println "PASS actual indexed save: commit before busy registration retains its durable request across compaction; release resumes without duplicate observations and restores cross-chat reuse"

/-- Real workers hold their execution guard before waiting on stdin. Four
simultaneous workers exhaust work lanes without limiting chat identities or
discarding the hook's durable capture. No large data fixture is needed. -/
def resourceAdmissionTests (f : Fixture) : IO Unit := do
  TestResources.requireFixture 16384 64
  f.start
  let resources := f.root / "resources"
  let held ← IO.mkRef ([] : List HeldWorker)
  let take := fun (role : WorkAdmission.Role) => do
    for _ in [:400] do
      let child ← WorkAdmission.withLaunch resources role fun ticket => do
        let name := if role == .search then "search" else "save"
        let child ← IO.Process.spawn {
          cmd := f.binary.toString, args := #["codex-worker", name, toString ticket.slot.val]
          env := f.env, stdin := .piped, stdout := .piped, stderr := .inherit }
        held.modify (child :: ·)
        awaitCondition (do
          require (← child.tryWait).isNone "resource holder exited before admission"
          pure (← WorkAdmission.withActive resources ticket (pure ())).isNone)
          "real worker execution admission"
        pure child
      if let some child := child then return child
      IO.sleep 25
    throw (IO.userError "could not reserve an isolated worker lane")
  let stop := fun (child : HeldWorker) => do
    if (← child.tryWait).isNone then
      child.kill
      let _ ← child.wait
      pure ()
    held.modify (·.filter (fun other => other.pid != child.pid))
  try
    let firstSearch ← take .search
    let _ ← take .search
    let searchStart ← IO.monoMsNow
    let busy ← f.hook "PreToolUse" "chat" [("tool_name", .str "read_file"),
      ("tool_use_id", .str "busy-search"),
      ("tool_input", Json.mkObj [("path", .str "clock.c")])]
    require ((← IO.monoMsNow) - searchStart < 2000 &&
      (busy.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" != .str "deny")
      "machine search contention waited or invented completed work"
    f.post "SAVED_WITH_SEARCH_LANES_FULL" "chat" "independent-save"
    f.saved "SAVED_WITH_SEARCH_LANES_FULL"
    let firstSave ← take .save
    let _ ← take .save
    require ((← held.get).length == 4) "four-client execution fixture did not start"
    let entered ← IO.mkRef false
    for role in [WorkAdmission.Role.search, .save] do
      let start ← IO.monoMsNow
      let extra ← WorkAdmission.withLaunch resources role (fun _ => entered.set true)
      require (extra.isNone && (← IO.monoMsNow) - start < 1000)
        "full machine pool launched more work or waited on another chat"
    require (!(← entered.get)) "a fifth launch entered the protected action"
    -- Keep the first dependency current: this test is about independent
    -- execution lanes, not admitting an outcome after its source changed.
    IO.FS.writeFile (f.root / "later.c") "PRESERVED_WITH_ALL_LANES_FULL"
    let _ ← f.hook "PostToolUse" "chat" [("tool_name", .str "read_file"),
      ("tool_use_id", .str "queued-save"),
      ("tool_input", Json.mkObj [("path", .str "later.c")]),
      ("tool_response", .str "PRESERVED_WITH_ALL_LANES_FULL")]
    awaitCondition ((!·.isEmpty) <$> f.queue) "durable work under machine contention"
    let _ ← f.hook "Stop"
    require (!(← f.queue).isEmpty && !(← f.contains "PRESERVED_WITH_ALL_LANES_FULL"))
      "unadmitted save was removed or reported as committed"
    -- SIGKILL releases the child's OS guard without lease-file deletion.
    stop firstSearch
    f.start "resource-reader"
    let readable ← f.hook "PreToolUse" "resource-reader" [("tool_name", .str "read_file"),
      ("tool_use_id", .str "while-save-full"),
      ("tool_input", Json.mkObj [("path", .str "clock.c")])]
    require (readable.compress.contains "SAVED_WITH_SEARCH_LANES_FULL")
      "full save lanes blocked independent historical search"
    -- A successful worker exits after its one reply even with stdin still
    -- open. No idle cached worker can monopolize a machine execution lane.
    firstSave.stdin.putStr ((Json.mkObj [("kind", .str "maintenance-slice"),
      ("target", toJson (Maintenance.Target.source "unused-resource-source"))]).compress ++ "\n")
    firstSave.stdin.flush
    let reply ← IO.ofExcept (Json.parse (← firstSave.stdout.getLine))
    let reply : Maintenance.SliceReply ← IO.ofExcept (fromJson? reply)
    require (← IO.ofExcept reply.checked).finished "empty maintenance target did not finish"
    awaitCondition ((·.isSome) <$> firstSave.tryWait) "one-request worker exit with stdin open"
    held.modify (·.filter (fun other => other.pid != firstSave.pid))
    f.saved "PRESERVED_WITH_ALL_LANES_FULL"
    let _ ← f.hook "PostCompact" "resource-reader"
    let resumed ← f.hook "PreToolUse" "resource-reader" [("tool_name", .str "read_file"),
      ("tool_use_id", .str "after-capacity-recovery"),
      ("tool_input", Json.mkObj [("path", .str "later.c")])]
    require (resumed.compress.contains "PRESERVED_WITH_ALL_LANES_FULL")
      "recovered machine capacity did not restore cross-chat reuse"
    IO.println "PASS machine worker admission: four real holders, no fifth launch/wait, independent search/save lanes, durable denied saves, SIGKILL release, one-request exit and resumed actual cross-chat reuse"
  finally
    for child in ← held.get do stop child

def withFixture (test : Fixture → IO Unit) : IO Unit := do
  let root ← IO.FS.createTempDir
  let root ← IO.FS.realPath root
  let f : Fixture := ⟨root, ← IO.FS.realPath ".lake/build/bin/eggshell", ← IO.appPath⟩
  let config := "semantic_matcher = false\ndefault = \"work\"\n[eggs]\nproject = \"work.egg\"\n[profiles.work]\nread = [\"project\"]\nwrite = \"project\"\n"
  IO.FS.writeFile f.config config
  IO.FS.writeFile (root / ".eggshell.toml") (config.replace "semantic_matcher = false\n" "")
  let failed ← IO.mkRef false
  try
    let result ← try
      test f
      pure (Except.ok ())
      catch error => pure (Except.error error)
    match result with
    | .ok () => pure ()
    | .error error =>
      failed.set true
      throw error
  finally
    let sessions := root / "data" / "sessions"
    let mut managers : List Nat := []
    if ← sessions.isDir then
      for entry in ← sessions.readDir do
        try
          let endpoint ← IO.ofExcept (fromJson? (← readObject (entry.path / "daemon.json")) : Except String Daemon.Endpoint)
          managers := endpoint.pid :: managers
          let _ ← Daemon.exchange endpoint "shutdown" .null
        catch _ => pure ()
    -- A shutdown reply acknowledges the request before the manager has removed
    -- its endpoint and stopped writing. Wait for process exit before traversing
    -- the fixture tree; otherwise removeDirAll can race daemon.json removal.
    for pid in managers do
      awaitCondition (do
        let result ← IO.Process.output { cmd := "ps", args := #["-o", "stat=", "-p", toString pid] }
        let status := result.stdout.trimAscii.toString
        return status.isEmpty || status.startsWith "Z") "fixture manager shutdown"
    if ← failed.get then IO.eprintln s!"Failed fixture retained after owned daemons stopped: {root}"
    else IO.FS.removeDirAll root

/-- Measure real capture/control while saving is blocked. Config.resolve also
includes the writable egg in reads, so this includes the normal search path. -/
def largeCaptureTest (size : Nat) (f : Fixture) : IO Unit := do
  let config := (← IO.FS.readFile f.config).replace "read = [\"project\"]" "read = []"
  IO.FS.writeFile f.config config
  IO.FS.writeFile (f.root / ".eggshell.toml") (config.replace "semantic_matcher = false\n" "")
  f.start
  f.withWriterHeld do
    let body := String.fromUTF8! (ByteArray.mk (Array.replicate size 120)) ++ "END_OF_LARGE_RECEIPT"
    let started ← IO.monoMsNow
    f.post body
    let elapsed := (← IO.monoMsNow) - started
    let journal := f.files / "tools"
    let turns ← journal.readDir
    require (turns.size == 1) "large receipt has no journal"
    let some turn := turns[0]? | throw (IO.userError "missing journal turn")
    let pointers ← turn.path.readDir
    require (pointers.size == 1) "large receipt journal was duplicated"
    let some entry := pointers[0]? | throw (IO.userError "missing journal pointer")
    let pointer ← readObject entry.path
    let receipt ← IO.ofExcept (fromJson? pointer : Except String ToolReceipt)
    require ((← entry.path.metadata).byteSize < 512) "journal copied the dump"
    let queue ← f.queue
    require (queue.size == 1) "large result did not leave a durable checkpoint"
    require ((← queue[0]!.metadata).byteSize < 2048) "checkpoint copied the dump"
    let stored := f.files / "observed" / (receipt.id ++ ".json")
    let files : SessionFiles := {
      directory := f.files, state := f.files / "state.json",
      pending := f.files / "pending.json", lock := f.files / "state" }
    let tool ← loadToolReceipt files receipt
    if size ≥ 4096 then
      require ((← stored.metadata).byteSize < 1024 &&
        (← readObject stored).getObjValD "format" == .str "eggshell.hook-receipt.v1")
        "large hook did not publish a small chunk-backed receipt"
    require (tool.response.contains "END_OF_LARGE_RECEIPT" && tool.response.contains body)
      "large receipt body was truncated"
    let state ← IO.ofExcept (fromJson? (← readObject (f.files / "state.json")) : Except String ThreadState)
    require (!state.deliveredGraphs.isEmpty) "manager did not finish the large PostToolUse hook"
    require (elapsed < 26000) s!"capture exceeded client work budget: {elapsed}ms"
    let stopStarted ← IO.monoMsNow
    let _ ← f.hook "PostCompact"
    let compactMs := (← IO.monoMsNow) - stopStarted
    require (compactMs < 2000) "compaction waited for a large blocked save"
    IO.println s!"Large native capture: body={size} bytes, hook={elapsed}ms, compaction={compactMs}ms; writable egg remains in the search scope"

/-- Force an old captured result to finish after compaction. Repeated real
PostCompact hooks must continue updating state while its large key is built. -/
def captureCompactionTest (size : Nat) (f : Fixture) : IO Unit := do
  let config := (← IO.FS.readFile f.config).replace "read = [\"project\"]" "read = []"
  IO.FS.writeFile f.config config
  IO.FS.writeFile (f.root / ".eggshell.toml") (config.replace "semantic_matcher = false\n" "")
  f.start
  f.withWriterHeld do
    let files : SessionFiles := {
      directory := f.files
      state := f.files / "state.json"
      pending := f.files / "pending.json"
      lock := f.files / "state"
    }
    let original ← IO.ofExcept (fromJson? (← readObject files.state) : Except String ThreadState)
    let tool : ToolEvent := {
      name := "shell", useId := "late-large", input := "{\"command\":\"cat clock.c\"}"
      response := String.fromUTF8! (ByteArray.mk (Array.replicate size 120)) }
    let receipt ← storeToolReceipt files tool
    registerToolReceipt files "turn" receipt
    let _ ← f.hook "PostCompact"
    let input := f.input "PostToolUse" "chat" [
      ("tool_name", .str tool.name), ("tool_use_id", .str tool.useId),
      ("_eggshell_tool_receipt", toJson receipt),
      ("_eggshell_capture_epoch", toJson (some original.epoch))]
    let endpoint ← f.endpoint
    let task ← IO.asTask (Daemon.exchange endpoint "hook" input) .dedicated
    let mut checks := 0
    let mut slowest := 0
    try
      while !(← IO.hasFinished task) do
        let before ← IO.ofExcept (fromJson? (← readObject files.state) : Except String ThreadState)
        let started ← IO.monoMsNow
        let _ ← f.hook "PostCompact"
        let elapsed := (← IO.monoMsNow) - started
        slowest := max slowest elapsed
        let after ← IO.ofExcept (fromJson? (← readObject files.state) : Except String ThreadState)
        require (after.epoch == before.epoch + 1) "compaction failed open behind result processing"
        require (elapsed < 2500) "large result held the compaction state lock"
        checks := checks + 1
        IO.sleep 10
      let _ ← IO.ofExcept (← IO.wait task)
      let final ← IO.ofExcept (fromJson? (← readObject files.state) : Except String ThreadState)
      require (final.deliveredGraphs.isEmpty) "stale result was marked visible in a compacted context"
      require (!(← f.queue).isEmpty) "stale result lost its durable checkpoint"
      require (checks > 0) "compaction contention fixture did not overlap processing"
      IO.println s!"Capture/compaction race: body={size}, {checks} concurrent compactions, max={slowest}ms; old result retained and not falsely marked visible"
    finally
      let _ ← IO.wait task
      pure ()

/-- Exercise the new ingress representation through the actual save worker,
then require useful evidence in a different chat and again after compaction. -/
def ingressReuseTest (f : Fixture) : IO Unit := do
  TestResources.requireFixture 16384 128
  f.start
  let filler := "unrelated diagnostic filler without requested symbols.\n"
  let body := String.join (List.replicate 96 filler) ++ "clock.c contains INGRESS_RECEIPT_REUSED\n"
  require (body.utf8ByteSize > 4096) "ingress reuse fixture did not exceed the client buffer"
  f.post body
  f.saved "INGRESS_RECEIPT_REUSED"
  let observed ← (f.files / "observed").readDir
  let mut chunked := false
  for entry in observed do
    if entry.fileName.endsWith ".json" then
      if (← readObject entry.path).getObjValD "format" == .str "eggshell.hook-receipt.v1" then
        chunked := true
  require chunked "real hook bypassed the chunk-backed receipt"
  f.start "reader"
  let request := [("tool_name", .str "read_file"), ("tool_use_id", .str "read-receipt"),
    ("tool_input", Json.mkObj [("path", .str "clock.c")])]
  let reply ← f.hook "PreToolUse" "reader" request
  require ((reply.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" == .str "deny")
    "saved chunk-backed result did not cover the repeated Work"
  let reader ← IO.ofExcept (fromJson? (← readObject (f.files "reader" / "state.json")) : Except String ThreadState)
  require (reader.lastHandoff.contains "INGRESS_RECEIPT_REUSED")
    "cross-chat reuse did not deliver the original chunk-backed Outcome"
  let _ ← f.hook "PostCompact" "reader"
  let restored ← f.hook "PreToolUse" "reader" request
  require (restored.compress.contains "INGRESS_RECEIPT_REUSED")
    "compaction did not restore usable chunk-backed memory"
  IO.println "Core lifecycle: chunked stdin -> receipt -> save worker -> cross-chat reuse -> compaction passed"

/-- Real hook/daemon/save/search round trips. A warm historical graph must
never suppress a read after the source changes or disappears. -/
def freshnessHookTest (f : Fixture) : IO Unit := do
  f.start "seed"
  f.post "FRESHNESS_CAPTURED_LIMIT_10" "seed"
  f.saved "FRESHNESS_CAPTURED_LIMIT_10"
  for (session, contents, shouldBlock) in [
      ("fresh-same", some "FRESHNESS_CAPTURED_LIMIT_10", true),
      ("fresh-changed", some "FRESHNESS_CAPTURED_LIMIT_20", false),
      ("fresh-missing", none, false),
      ("fresh-restored", some "FRESHNESS_CAPTURED_LIMIT_10", true)] do
    match contents with
    | some text => IO.FS.writeFile (f.root / "clock.c") text
    | none => IO.FS.removeFile (f.root / "clock.c")
    f.start session
    let reply ← f.hook "PreToolUse" session [
      ("tool_name", .str "read_file"), ("tool_use_id", .str "check"),
      ("tool_input", Json.mkObj [("path", .str "clock.c")])]
    let denied := (reply.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" == .str "deny"
    unless denied == shouldBlock do
      let work := canonicalToolWork {
        name := "read_file", useId := "diagnostic",
        input := "{\"path\":\"clock.c\"}", response := "" }
      let started ← IO.monoMsNow
      let checked ← SourceVerification.inspectCurrent
        (SourceVerification.directory (← sessionFiles session)) f.root.toString work 10000
      let elapsed := (← IO.monoMsNow) - started
      let certificate := checked.bind fun verification => verification.certificate
      let rechecked ← checked.bindM fun verification => verification.recheck
      throw <| IO.userError (s!"actual hook freshness mismatch: {session}; " ++
        s!"cache_ms={elapsed} certificate={(toJson certificate).compress} " ++
        s!"recheck={(toJson rechecked).compress}")
  f.start "opaque-seed"
  let _ ← f.hook "PostToolUse" "opaque-seed" [
    ("tool_name", .str "shell"), ("tool_use_id", .str "opaque"),
    ("tool_input", Json.mkObj [("command", .str "cat clock.c")]),
    ("tool_response", Json.mkObj [("output", .str "OPAQUE_HISTORICAL_RESULT")])]
  f.saved "OPAQUE_HISTORICAL_RESULT"
  f.start "opaque-reader"
  let reply ← f.hook "PreToolUse" "opaque-reader" [
    ("tool_name", .str "shell"), ("tool_use_id", .str "opaque-read"),
    ("tool_input", Json.mkObj [("command", .str "cat clock.c")])]
  require ((reply.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" != .str "deny")
    "opaque dependency scope suppressed an actual hook"
  require ((← f.egg).contains "OPAQUE_HISTORICAL_RESULT") "unverified work was erased instead of retained"
  IO.println "Core lifecycle: source recheck, mutation, deletion, restoration and opaque historical evidence passed"

/-- The per-chat manager and save slot are the serialization boundary.  A
leftover `save.guard` file lock from an older runtime must not delay durable
queue consumption or cross-chat reuse. -/
def lockFreeSaveTest (f : Fixture) : IO Unit := do
  TestResources.requireFixture 8192 32
  let authority := f.root / "work.egg"
  let _ ← IndexedAuthority.create authority
  let session := "lock-free-save"
  let marker := "LOCK_FREE_NATIVE_SAVE"
  f.start session
  let chat ← IO.ofExcept (IndexedAuthority.chatPath authority session)
  locked (f.files session / "save.guard") do
    f.post marker session
    awaitCondition (do
      if !(← (DB.Segment.manifestPath chat).pathExists) then return false
      try DB.ReadView.withOpen chat fun view => do
        pure ((← DB.counter view.store (← view.get DB.MemoryIndex.populationKey)) == 1 &&
          (← f.queue session).isEmpty)
      catch _ => pure false) "save without the obsolete outer guard"
  let reader := "lock-free-reader"
  f.start reader
  let reply ← f.hook "PreToolUse" reader [
    ("tool_name", .str "read_file"), ("tool_use_id", .str "reuse"),
    ("tool_input", Json.mkObj [("path", .str "clock.c")])]
  require (reply.compress.contains marker &&
    (reply.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" == .str "deny")
    "lock-free native save was not reusable through the actual hook"
  IO.println "PASS lock-free save: obsolete save.guard cannot delay indexed publication or checked cross-chat reuse"

def inventoryTest (f : Fixture) : IO Unit := do
  TestResources.requireFixture 8192 32
  let authority := f.root / "inventory"
  let _ ← IndexedAuthority.create authority
  let capture := fun _ : Unit => do
    IndexedHandoff.captureInventory [authority] (← IO.mkRef {})
  let check := fun captured => do
    IndexedHandoff.validateSources captured (← IO.mkRef {})
  let changed := fun captured => do
    let rejected ← try check captured; pure false
      catch error => pure (error.toString.contains "source inventory changed")
    require rejected "changed source inventory was accepted"
  let empty ← capture ()
  require (empty.sources.isEmpty && empty.authorities.length == 1)
    "empty authority was omitted from search dependencies"
  check empty
  -- An authority replacement matters even before it has a chat to bind.
  let manifestPath := IndexedAuthority.manifestPath authority
  let original ← IO.FS.readBinFile manifestPath
  let replacement : IndexedAuthority.Manifest := {identity := String.ofList (List.replicate 64 'a')}
  try
    FileSystem.atomicBytes manifestPath (toJson replacement).compress.toUTF8
    changed empty
  finally FileSystem.atomicBytes manifestPath original
  let pending ← IO.ofExcept (IndexedAuthority.chatPath authority "pending")
  FileSystem.durableDirectory pending
  check empty
  IndexedAuthority.withChat authority "first" (fun _ => pure ())
  changed empty
  let first ← capture ()
  require (first.sources.length == 1) "published first chat missing"
  check first
  -- Publishing a second chat adds actual Work nominations and frequency
  -- cells, not merely an empty directory in the filesystem.
  let term := "catalogaddition"
  let (owner, body) ← IndexedAuthority.withChat authority "second" fun db => do
    let store := db.objects.store
    let work := Value.text term
    let outcome := Value.text "inventory evidence"
    let edge := OutcomeEdge.make work outcome [.text "inventory source"] (by simp)
      (by simp [maxOutcomeObservations])
    let relation ← Storage.GraphCodec.writeValue store (← IO.mkRef {}) edge.relation
    let work ← DB.putBytes store term.toUTF8
    let body ← DB.putBytes store "inventory evidence".toUTF8
    let job ← (← DB.TextIndex.start (DB.Transaction.begin (← db.snapshot)) {
      source := ⟨"inventory", "sample", none⟩, work, body, relation }).run
    let measured ← DB.NativeSizeIndex.ensure job.builder.tx ⟨.value, relation⟩
    let _ ← measured.commit
    pure (job.builder.owner, body)
  changed first
  let complete ← capture ()
  require (complete.sources.length == 2 && (complete.sources.map (·.population)).sum == 1)
    "new chat population was not captured"
  let some second := complete.sources.find? (·.session == "second") |
    throw (IO.userError "new source missing")
  let budget ← IO.mkRef ({
    observe := fun ref => require (ref != body)
      "inventory/statistic lookup read an Outcome body"
  } : IndexedHandoff.Budget)
  let owners ← IndexedHandoff.nominatedOwners second
    (Matcher.compile LogicalText.logicalNormalizer term) budget
  require (owners == [owner]) "new matching owner absent after inventory refresh"
  let frequencies ← IndexedHandoff.frequencies [term] budget
    (← IndexedHandoff.FrequencyCache.create complete.sources)
  require (frequencies[term]? == some 1) "new source frequency was omitted"
  IndexedHandoff.validateSources complete budget
  -- Removal and replacement at the same route must invalidate prior answers.
  let secondPath ← IO.ofExcept (IndexedAuthority.chatPath authority "second")
  let moved := f.root / "detached-chat"
  IO.FS.rename secondPath moved
  try
    changed complete
    IndexedAuthority.withChat authority "second" (fun _ => pure ())
    changed complete
    IO.FS.removeDirAll secondPath
  finally IO.FS.rename moved secondPath
  check complete
  IndexedAuthority.withChat authority "second" fun db => do
    let tx ← (DB.Transaction.begin (← db.snapshot)).setCount "inventory-generation" 1
    let _ ← tx.commit
    pure ()
  changed complete
  let current ← capture ()
  -- A budget exhausted during enumeration cannot authorize a partial source
  -- list; the directory handle is closed even on that error.
  let exhausted ← try
    let _ ← IndexedHandoff.captureInventory [authority] (← IO.mkRef {reads := 2})
    pure false
    catch error => pure (error.toString.contains "request page budget exhausted")
  require exhausted "partly enumerated source inventory was accepted"
  check current
  IO.println "PASS source inventory: empty authority replacement, first/additional publication, fresh nominations/statistics, deletion, same-route replacement, generation, unchanged snapshot and interrupted enumeration"

/-- The real executable must complete capture -> per-chat indexed save ->
search worker -> hook response -> acknowledgement -> compaction redelivery.
Full decoding exists only in this tiny reference oracle, never nomination. -/
def indexedHookTestCore (f : Fixture) : IO Unit := do
  TestResources.requireFixture 16384 64
  let authority := f.root / "work.egg"
  let _ ← IndexedAuthority.create authority
  f.start "seed"
  f.post "INDEXED_CLOCK_LIMIT_10" "seed"
  let referenceState ← IO.ofExcept (fromJson? (← readObject (f.files "seed" / "state.json")) :
    Except String ThreadState)
  require (referenceState.deliveredGraphs.any (·.startsWith "r:") &&
    !referenceState.deliveredGraphs.any (·.startsWith "h:"))
    "indexed terminal hook reconstructed a body history hash or omitted its receipt history"
  let chat ← IO.ofExcept (IndexedAuthority.chatPath authority "seed")
  awaitCondition (do
    if !(← (DB.Segment.manifestPath chat).pathExists) then return false
    try
      DB.ReadView.withOpen chat fun view => do
        pure ((← DB.counter view.store (← view.get DB.MemoryIndex.populationKey)) == 1 &&
          (← f.queue "seed").isEmpty)
    catch _ => pure false) "indexed observation and parent publication"
  let maintenanceStart ← DB.Segment.readManifest chat
  awaitCondition (do
    let manifest ← DB.Segment.readManifest chat
    pure (manifest.generation > maintenanceStart.generation || manifest.reclaimed > 0 ||
      manifest.vacuum.any (·.next > DB.Segment.magic.size)))
    "automatic durable physical-maintenance progress after hook save"
  -- Outcome-only overlap affects population/frequencies, never Work
  -- nomination. Its native owner must not be decoded by indexed search.
  let _ ← f.hook "PostToolUse" "seed" [
    ("tool_name", .str "unrelated_probe"), ("tool_use_id", .str "unrelated"),
    ("tool_input", Json.mkObj [("symbol", .str "unrelated")]),
    ("tool_response", .str "read_file clock.c clock.c unrelated result")]
  awaitCondition (do
    try DB.ReadView.withOpen chat fun view => do
      pure ((← DB.counter view.store (← view.get DB.MemoryIndex.populationKey)) == 2 &&
        (← f.queue "seed").isEmpty)
    catch _ => pure false) "second independent indexed observation"
  let forbidden ← DB.ReadView.withOpen chat fun view => do
    let mut cursor := DB.Cursor.begin (← view.tableRoot "owners")
    let mut forbidden := []
    while !cursor.todo.isEmpty do
      let page ← DB.rows view.store cursor 8
      for owner in page.values do
        let document ← DB.MemoryIndex.readDocumentFrame view.store owner
        let work ← DB.MemoryIndex.readSourceString view.store document.work
        if work.startsWith "unrelated_probe" then
          forbidden := document.relation :: document.body :: forbidden
      cursor := page.next
    pure forbidden
  require (!forbidden.isEmpty) "missing unrelated owner read guard"
  let work := canonicalToolWork {name := "read_file", useId := "read", input := "{\"path\":\"clock.c\"}", response := ""}
  let values ← DB.ReadView.withOpen chat fun view => do
    let mut cursor := DB.Cursor.begin (← view.tableRoot DB.RootCatalog.ordered)
    let memo ← IO.mkRef ({} : Std.HashMap String Value)
    let mut values := []
    while !cursor.todo.isEmpty do
      let page ← DB.rows view.store cursor 8
      for ref in page.values do
        values := values ++ [← Storage.GraphCodec.readValue view.store memo (ref.height + 1) ref]
      cursor := page.next
    pure values
  let graph := WorkGraph.fromValues values
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer graph
  let certificate ← SourceVerification.inspectCurrent (f.root / "oracle-source") f.root.toString work
  let policy := SourceBoundary.policy f.root.toString work true (certificate.bind (·.certificate))
  let config ← Config.parseFile f.config
  let selection ← IO.ofExcept (Config.resolve config "work")
  let some discovery := Matcher.discoverIn? LogicalText.logicalNormalizer (.text work)
      values [] graph corpus work none {} true true policy |
    throw (IO.userError "reference discovery failed")
  let expected := renderAutomatic [] selection.handoffChars work [] true true discovery
  let guardRead := fun ref => require (!forbidden.contains ref) "indexed search opened an unnominated owner/body"
  let actual ← IndexedHandoff.automatic (comparisons := {directory := f.root / "comparisons"}) selection f.root.toString work [] true none true [] none [] true guardRead
    (verification := certificate.bind (·.certificate))
  require (toJson actual == toJson expected && actual.any (·.blocksCurrent))
    "indexed handoff differs from full-corpus matching/template/control"
  let some observed := graph.outcomes.find? (fun edge => edge.work == .text work) |
    throw (IO.userError "receipt history fixture has no observed owner")
  let receiptKeys := referenceState.deliveredGraphs.filter (·.startsWith "r:")
  let expectedHistory := [nativeHistoryKey observed.relation]
  let receiptVisible ← IndexedHandoff.automatic (comparisons := {directory := f.root / "comparisons"})
    selection f.root.toString work receiptKeys true none true []
    (verification := certificate.bind (·.certificate))
  require (toJson receiptVisible == toJson
    (renderAutomatic [] selection.handoffChars work expectedHistory true true discovery))
    "receipt-bound native history changed full handoff text/control"
  require (!(compactState referenceState).deliveredGraphs.any (·.startsWith "r:"))
    "compaction retained receipt visibility from the old native context"
  let files : SessionFiles := {
    directory := f.files "seed"
    state := f.files "seed" / "state.json"
    pending := f.files "seed" / "pending.json"
    lock := f.files "seed" / "state"}
  let sources ← ObservationJournal.read files "turn"
  let some (.stored receipt) := sources.find? (fun source => source.useId == "probe") |
    throw (IO.userError "receipt request fixture lost its immutable native receipt")
  let some pending ← (readJson? (f.files "seed" / "pending.json") pendingJsonDefaults : IO (Option PendingTurn)) |
    throw (IO.userError "receipt request fixture has no pending turn")
  let baseRequest : Worker.Search := {
    pending
    state := {referenceState with deliveredGraphs := expectedHistory}
    work
    enforce := false
    evidence := some (Json.str "INDEXED_CLOCK_LIMIT_10").compress}
  let runRequest := fun (request : Worker.Search) => do
    let result ← IO.Process.output {
      cmd := f.binary.toString
      args := #["codex-worker", "search"]
      cwd := some f.root
      env := f.env} (some ((toJson request).compress ++ "\n"))
    require (result.exitCode == 0) result.stderr
    let json ← IO.ofExcept (Json.parse result.stdout)
    let _ ← IO.ofExcept (Worker.decodeSearchReply json)
    pure json
  let directEvidence ← runRequest baseRequest
  let deferredEvidence ← runRequest {baseRequest with
    work := ""
    evidence := none
    observation := some receipt
    state := {referenceState with deliveredGraphs := receiptKeys}}
  require (directEvidence == deferredEvidence) "actual reference-only search RPC changed full handoff output"
  IO.println "PASS receipt-native terminal/search: no body history hash, exact old history visibility, compaction forgets receipt visibility and deferred versus eager actual-worker handoff equality"
  -- The new body interpreter must preserve whole-slice fitting at every
  -- tested allowance, not just the normal full handoff. Zero allowance must
  -- not open any source body, and a rendering-time commit invalidates delivery.
  let transportBudget ← IO.mkRef ({} : IndexedHandoff.Budget)
  let transportSources ← IndexedHandoff.readers [authority] transportBudget
  let queryPattern := Matcher.compile LogicalText.logicalNormalizer work
  let mut transportCandidates := []
  for source in transportSources do
    for owner in ← IndexedHandoff.nominatedOwners source queryPattern transportBudget do
      if let some item ← IndexedHandoff.loadCandidate source owner
          ⟨f.root.toString, work, true, certificate.bind (·.certificate)⟩ transportBudget then
        transportCandidates := transportCandidates ++ [item.candidate]
  let some plan := prepareAutomatic [] selection.handoffChars work [] true true discovery |
    throw (IO.userError "transport reference plan absent")
  for allowance in [0, 300, 1200, 4000, selection.handoffChars] do
    let guard ← IO.mkRef ({
      observe := fun _ => require (allowance > 0) "zero transport allowance opened the source"
    } : IndexedHandoff.Budget)
    let fitted ← IndexedHandoff.fitTransport guard transportCandidates allowance plan.groups
    let reference := referenceSlices [] allowance plan.groups
    require (fitted.map (·.text) == reference.map (·.text) &&
      fitted.flatMap (·.keys) == reference.flatMap (·.keys))
      "native transport changed owner order, whole-body fitting or rendered bytes"
    require ((fitted.map (·.text.length)).sum ≤ allowance) "native transport exceeded retained output budget"
  let some transported := transportCandidates.find? (fun item => plan.groups.any fun group =>
      group.2.any (fun selected => selected.matched.edge.relation == item.edge.relation)) |
    throw (IO.userError "no admitted transport candidate")
  let observed ← IO.mkRef 0
  let countBody := fun ref => if ref == transported.outcome then observed.modify (· + 1) else pure ()
  let baselineTransport ← IndexedHandoff.automatic (comparisons := {directory := f.root / "comparisons"}) selection f.root.toString work [] true none true []
    (observe := countBody) (verification := certificate.bind (·.certificate))
    (reuseMemo := false)
  let bodyReads ← observed.get
  require (bodyReads ≥ 2) "automatic transport never used the stored Outcome renderer"
  -- A new chat belongs to the next request. The running request keeps its
  -- captured route snapshot and must return the same positive handoff.
  observed.set 0
  let added ← IO.mkRef false
  let addedPath ← IO.ofExcept (IndexedAuthority.chatPath authority "inventory-race-positive")
  try
    let addSource := fun ref => do
      if ref == transported.outcome then
        observed.modify (· + 1)
        if (← observed.get) == bodyReads then
          added.set true
          IndexedAuthority.withChat authority "inventory-race-positive" fun db => do
            let _ ← AuthorityRoute.publish authority "inventory-race-positive" db []
            pure ()
    let stable ← IndexedHandoff.automatic (comparisons := {directory := f.root / "comparisons"}) selection f.root.toString work [] true none true []
      (observe := addSource) (verification := certificate.bind (·.certificate))
      (reuseMemo := false)
    require ((← added.get) && toJson stable == toJson baselineTransport)
      "a newly published source changed the running request's fixed snapshot"
  finally
    if ← addedPath.pathExists then IO.FS.removeDirAll addedPath
  observed.set 0
  let racedTransport ← IO.mkRef false
  let raceObserver := fun ref => do
    if ref == transported.outcome then
      observed.modify (· + 1)
      if (← observed.get) == bodyReads then
        racedTransport.set true
        withChatAvailable authority transported.reader.session fun db => do
          let marker ← db.objects.store.put (.data "changed during native automatic rendering".toUTF8)
          let tx ← (DB.Transaction.begin (← db.snapshot)).set "native-transport-race" (some marker)
          let _ ← tx.commit
          pure ()
  let stableTransport ← IndexedHandoff.automatic (comparisons := {directory := f.root / "comparisons"}) selection f.root.toString work [] true none true []
    (observe := raceObserver) (verification := certificate.bind (·.certificate))
    (reuseMemo := false)
  require ((← racedTransport.get) && toJson stableTransport == toJson baselineTransport)
    "an unrelated source commit changed automatic rendering's fixed snapshot"
  IO.println "PASS native automatic transport: exact eager/streamed slices across budgets, zero-budget no reads, stored Outcome rendering and fixed-snapshot commits"
  for query in [work ++ " ", "read_file\n{\"path\":\"clock.c\",\"note\":\"bounded\"}"] do
    let queryPolicy := SourceBoundary.policy f.root.toString query true (certificate.bind (·.certificate))
    let some expectedDiscovery := Matcher.discoverIn? LogicalText.logicalNormalizer (.text query)
        values [] graph corpus query none {} true true queryPolicy |
      throw (IO.userError "non-identical reference discovery failed")
    let expected := renderAutomatic [] selection.handoffChars query [] true true expectedDiscovery
    let actual ← IndexedHandoff.automatic (comparisons := {directory := f.root / "comparisons"}) selection f.root.toString query [] true none true [] none [] true guardRead
      (verification := certificate.bind (·.certificate))
    require (toJson actual == toJson expected && actual.isSome)
      "non-identical indexed Work matching differs from the complete matcher"
  f.start "reader"
  let read := [("tool_name", Json.str "read_file"), ("tool_use_id", .str "reuse"),
    ("tool_input", Json.mkObj [("path", .str "clock.c")])]
  let started ← IO.monoMsNow
  let first ← f.hook "PreToolUse" "reader" read
  let elapsed := (← IO.monoMsNow) - started
  require (first.compress.contains "INDEXED_CLOCK_LIMIT_10" &&
    (first.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" == .str "deny")
    ("real indexed hook did not deliver and cover saved Work: " ++ first.compress)
  let state ← IO.ofExcept (fromJson? (← readObject (f.files "reader" / "state.json")) : Except String ThreadState)
  require (state.deliveredGraphs.any (·.startsWith "g:") && state.deliveredGraphs.any (·.startsWith "d:"))
    "indexed hook response was not acknowledged"
  let repeated ← f.hook "PreToolUse" "reader" read
  require ((repeated.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" != .str "deny")
    "indexed hook repeated the same controlling checkpoint"
  let _ ← f.hook "PostCompact" "reader"
  let cache := f.files "reader" / "source-checks"
  let restored ← DB.Database.withOpen cache fun _ => do
    let before ← IO.FS.readBinFile (DB.Segment.manifestPath cache)
    let reply ← f.hook "PreToolUse" "reader" read
    let state ← IO.ofExcept (fromJson? (← readObject (f.files "reader" / "state.json")) :
      Except String ThreadState)
    require (state.validity.any (·.current))
      "actual hook lost current source certification while its scratch writer was held"
    require ((← IO.FS.readBinFile (DB.Segment.manifestPath cache)) == before)
      "actual warm search rewrote the held source-check cache"
    pure reply
  require (restored.compress.contains "INDEXED_CLOCK_LIMIT_10")
    "indexed compaction did not restore the saved Outcome"
  IO.FS.writeFile (f.root / "clock.c") "INDEXED_CLOCK_LIMIT_20"
  f.start "changed"
  let stale ← f.hook "PreToolUse" "changed" read
  require (stale.compress.contains "INDEXED_CLOCK_LIMIT_10" &&
    (stale.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" != .str "deny")
    "changed source was discarded or certified by the indexed hook"
  f.post "INDEXED_CLOCK_LIMIT_20" "seed" "updated"
  awaitCondition (do
    try DB.ReadView.withOpen chat fun view => do
      pure ((← DB.counter view.store (← view.get DB.MemoryIndex.populationKey)) == 3 &&
        (← f.queue "seed").isEmpty)
    catch _ => pure false) "new matching observation publication"
  f.start "updated"
  let updated ← f.hook "PreToolUse" "updated" read
  require (updated.compress.contains "INDEXED_CLOCK_LIMIT_20" &&
    (updated.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" == .str "deny")
    "new matching information was missed or used the old statistics"
  withChatAvailable authority "seed" fun db => do
    let snapshot ← db.snapshot
    let mut cursor ← snapshot.tableCursor "owners"
    let mut removed : Option Storage.ObjectRef := none
    while !cursor.todo.isEmpty do
      let page ← DB.rows db.objects.store cursor 8
      for owner in page.values do
        let document ← DB.MemoryIndex.readDocumentFrame db.objects.store owner
        let body ← DB.MemoryIndex.readSourceString db.objects.store document.body
        if body.contains "INDEXED_CLOCK_LIMIT_20" then
          let tx ← DB.MemoryIndex.retract (DB.Transaction.begin (← db.snapshot)) owner
          let _ ← tx.commit
          removed := some owner
      cursor := page.next
    let some removedOwner := removed |
      throw (IO.userError "retraction fixture did not remove the latest document")
    let _ ← AuthorityRoute.publish authority "seed" db [] [] [removedOwner]
    let snapshot ← db.snapshot
    require ((← snapshot.count DB.MemoryIndex.populationKey) == 2 &&
      (← snapshot.count DB.MemoryIndex.workSurfacePopulation) == 2)
      "retraction did not publish nomination membership and statistics together"
  f.start "retracted"
  let retracted ← f.hook "PreToolUse" "retracted" read
  require (!retracted.compress.contains "INDEXED_CLOCK_LIMIT_20" &&
    (retracted.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" != .str "deny")
    "retracted information survived in the actual search hook"
  -- Identical relative names in another checkout still nominate the same
  -- Work. Reject its source metadata before any larger Outcome payload read.
  let other := f.root / "other-version"
  IO.FS.createDirAll other
  let foreignBody := "WRONG_SOURCE_PAYLOAD_" ++ String.ofList (List.replicate 4096 'z')
  IO.FS.writeFile (other / "clock.c") foreignBody
  let _ ← f.hook "SessionStart" "foreign" (cwd := some other.toString)
  let _ ← f.hook "UserPromptSubmit" "foreign" [("prompt", .str "Inspect clock.c")]
    (cwd := some other.toString)
  let _ ← f.hook "PostToolUse" "foreign" [
    ("tool_name", .str "read_file"), ("tool_use_id", .str "foreign"),
    ("tool_input", Json.mkObj [("path", .str "clock.c")]), ("tool_response", .str foreignBody)]
    (cwd := some other.toString)
  let foreignChat ← IO.ofExcept (IndexedAuthority.chatPath authority "foreign")
  awaitCondition (do
    if !(← (DB.Segment.manifestPath foreignChat).pathExists) then return false
    try DB.ReadView.withOpen foreignChat fun view => do
      pure ((← DB.counter view.store (← view.get DB.MemoryIndex.populationKey)) == 1 &&
        (← f.queue "foreign").isEmpty)
    catch _ => pure false) "foreign-source indexed capture"
  let _ ← Daemon.exchange (← f.endpoint "foreign") "shutdown" .null
  let (foreignOwner, foreignPayload) ← DB.ReadView.withOpen foreignChat fun view => do
    let page ← DB.rows view.store (DB.Cursor.begin (← view.tableRoot "owners")) 2
    let [owner] := page.values.toList | throw (IO.userError "unexpected foreign-source owner count")
    let document ← DB.MemoryIndex.readDocumentFrame view.store owner
    pure (owner, document.body)
  let readerBudget ← IO.mkRef ({} : IndexedHandoff.Budget)
  let sources ← IndexedHandoff.readers [authority] readerBudget
  let some foreignReader := sources.find? (·.session == "foreign") |
    throw (IO.userError "foreign-source reader missing")
  let deniedBody := fun ref => require (ref != foreignPayload)
    "source rejection opened the unrelated Outcome payload"
  let tinyBudget ← IO.mkRef ({bytes := 2048, observe := deniedBody} : IndexedHandoff.Budget)
  let discarded ← IndexedHandoff.loadCandidate foreignReader foreignOwner
    ⟨f.root.toString, work, true, none⟩ tinyBudget
  require discarded.isNone "different checkout was not rejected from source metadata"
  -- Location alone is not a rejection reason when the related file's freshly
  -- checked portable identity/content agrees. No foreign body is needed to
  -- establish that metadata decision either.
  IO.FS.writeFile (f.root / "clock.c") foreignBody
  let relocated ← SourceVerification.inspectCurrent (f.root / "relocated-source") f.root.toString work 10000
  let some relocatedCertificate := relocated.bind (·.certificate) |
    throw (IO.userError "relocated source fixture was not verified")
  let portableBudget ← IO.mkRef ({bytes := 2048, observe := deniedBody} : IndexedHandoff.Budget)
  let portable ← foreignReader.read portableBudget (fun view => do
    let owner ← DB.NativeSource.openOwnerWith view.head view.store view.get foreignOwner
    IndexedHandoff.assessSource view owner
      ⟨f.root.toString, work, true, some relocatedCertificate⟩ portableBudget) .metadata
  require (portable.any (fun result => result.accepts && result.certifies))
    "equal related-file contents at another location lost source admission"
  let portableReference ← IndexedHandoff.loadReferenceCandidate foreignReader foreignOwner
    ⟨f.root.toString, work, true, some relocatedCertificate⟩
    (← IO.mkRef ({observe := deniedBody} : IndexedHandoff.Budget))
  require (portableReference.any fun admitted =>
    admitted.assessment.certifies && admitted.candidate.subject.native &&
      (admitted.policy admitted.boundary).certifies admitted.candidate.edge)
    "portable freshness was lost at the production reference-candidate boundary"
  if let some admitted := portableReference then
    require (!(admitted.policy {admitted.boundary with verification := none}).accepts admitted.candidate.edge)
      "a freshness-bound reference admission survived removal of its certificate"
  IO.FS.writeFile (f.root / "clock.c") "INDEXED_CLOCK_LIMIT_20"
  let changed ← SourceVerification.inspectCurrent (f.root / "relocated-source") f.root.toString work 10000
  let staleReference ← IndexedHandoff.loadReferenceCandidate foreignReader foreignOwner
    ⟨f.root.toString, work, true, changed.bind (·.certificate)⟩
    (← IO.mkRef ({observe := deniedBody} : IndexedHandoff.Budget))
  require staleReference.isNone "changed related-file contents admitted a foreign owner by reference"
  -- A same-source owner may not be silently discarded to satisfy the budget.
  let admittedBudget ← IO.mkRef ({bytes := 2048, observe := deniedBody} : IndexedHandoff.Budget)
  let oversizedFailure ← try
    let _ ← IndexedHandoff.loadCandidate foreignReader foreignOwner
      ⟨other.toString, work, true, none⟩ admittedBudget
    pure none
    catch error => pure (some error.toString)
  -- Structural admission now precedes materialization. Its metadata can use
  -- the remaining allowance first; neither budget failure may open the body
  -- or silently return an absent owner. The original allowance is unchanged.
  require (oversizedFailure.any fun failure =>
    failure.contains "selected Atom exceeds rendering budget" ||
    failure.contains "request byte budget exhausted")
    s!"oversized admitted owner did not report a budget failure: {oversizedFailure}"
  let filtered ← IndexedHandoff.automatic (comparisons := {directory := f.root / "comparisons"}) selection f.root.toString work [] true none true []
    (observe := deniedBody)
  require (filtered.any (fun handoff => handoff.text.contains "INDEXED_CLOCK_LIMIT_10") &&
    !filtered.any (fun handoff => handoff.text.contains "WRONG_SOURCE_PAYLOAD"))
    "source-first filtering removed useful history or delivered foreign bytes"
  let foreignValues ← DB.ReadView.withOpen foreignChat fun view => do
    let page ← DB.rows view.store (DB.Cursor.begin (← view.tableRoot DB.RootCatalog.ordered)) 8
    require page.next.todo.isEmpty "small foreign reference fixture needs another page"
    let memo ← IO.mkRef ({} : Std.HashMap String Value)
    page.values.toList.mapM fun ref => Storage.GraphCodec.readValue view.store memo (ref.height + 1) ref
  let activeValues := values ++ foreignValues
  let activeGraph := WorkGraph.fromValues activeValues
  let activeCorpus := Matcher.Corpus.build LogicalText.logicalNormalizer activeGraph
  let some completeReference := Matcher.discoverIn? LogicalText.logicalNormalizer (.text work)
      activeValues [] activeGraph activeCorpus work none {} true true
      (SourceBoundary.policy f.root.toString work true none) |
    throw (IO.userError "complete source-filtering reference failed")
  require (toJson filtered == toJson (renderAutomatic [] selection.handoffChars work [] true true completeReference))
    "metadata filtering or body-free Work statistics differ from the full active corpus"
  -- UserPromptSubmit uses the free-text directory policy, not native file
  -- certification. A foreign candidate must be filtered before body loading
  -- there too, while the exact full Matcher/template result remains unchanged.
  let directoryBudget ← IO.mkRef ({bytes := 2048, observe := deniedBody} : IndexedHandoff.Budget)
  let directoryDiscarded ← IndexedHandoff.loadCandidate foreignReader foreignOwner
    ⟨f.root.toString, work, false, none⟩ directoryBudget
  require directoryDiscarded.isNone "free-text source rejection materialized a foreign Outcome"
  let directoryPolicy := SourceBoundary.policy f.root.toString work false
  let some directoryReference := Matcher.discoverIn? LogicalText.logicalNormalizer (.text work)
      activeValues [] activeGraph activeCorpus work none {} false true directoryPolicy |
    throw (IO.userError "free-text directory reference failed")
  let directoryHandoff ← IndexedHandoff.automatic (comparisons := {directory := f.root / "comparisons"}) selection f.root.toString work [] false none true []
    (observe := deniedBody)
  require (toJson directoryHandoff == toJson
      (renderAutomatic [] selection.handoffChars work [] false true directoryReference))
    "metadata-only free-text admission differs from full Matcher"
  -- A second UserPromptSubmit with the same turn ID is correctly ignored by
  -- the hook. Start a fresh chat to exercise an actual free-text search.
  let _ ← f.hook "SessionStart" "directory-reader"
  let directoryPrompt ← f.hook "UserPromptSubmit" "directory-reader" [("prompt", .str work)]
  require (directoryPrompt.compress.contains "INDEXED_CLOCK_LIMIT_10" &&
    !directoryPrompt.compress.contains "WRONG_SOURCE_PAYLOAD")
    ("real prompt hook lost local advice or delivered another directory's evidence: " ++ directoryPrompt.compress)
  IO.println "PASS free-text source admission: foreign Outcome unopened, full-Matcher equality and actual UserPromptSubmit delivery"
  let frequencyCache ← IndexedHandoff.FrequencyCache.create sources
  let frequencyBudget ← IO.mkRef ({} : IndexedHandoff.Budget)
  let some positive := (Matcher.compile LogicalText.logicalNormalizer work).logical.units.find?
      (fun unit => Matcher.Corpus.identifyingUnit unit.text && activeCorpus.frequencies.getD unit.text 0 > 0) |
    throw (IO.userError "complete reference has no identifying positive frequency")
  let terms := [positive.text, "unseenfrequencyz"]
  let counts ← IndexedHandoff.frequencies terms frequencyBudget frequencyCache
  require (counts[positive.text]? == some (activeCorpus.frequencies.getD positive.text 0) &&
    counts["unseenfrequencyz"]? == some 0)
    "demanded statistic fixture did not preserve positive and absent cells"
  let reads := (← frequencyBudget.get).reads
  let repeated ← IndexedHandoff.frequencies terms frequencyBudget frequencyCache
  require ((← frequencyBudget.get).reads == reads && terms.all (fun term => repeated[term]? == counts[term]?))
    "same-generation positive/negative statistic reuse performed more source IO"
  let changedSources := sources.map (fun source =>
    {source with head := {source.head with generation := source.head.generation + 1}})
  let changedCache ← IndexedHandoff.FrequencyCache.create changedSources
  let staleCacheRejected ← try
    let _ ← IndexedHandoff.frequencies terms frequencyBudget changedCache
    pure false
    catch error => pure (error.toString.contains "source snapshot advanced")
  require (staleCacheRejected && (← changedCache.counts.get).isEmpty)
    "a mismatched source head supplied frequencies or leaked a partial cache"
  -- Mutate the final nominated source while its metadata-only reader is
  -- open. Every source will be rejected by directory, so this specifically
  -- checks that the empty-answer path still validates its captured heads.
  let some lastSource := sources.reverse.head? | throw (IO.userError "empty source race fixture")
  let racePayload ← DB.ReadView.withOpen lastSource.directory fun view => do
    let page ← DB.rows view.store (DB.Cursor.begin (← view.tableRoot "owners")) 8
    let mut found := none
    for owner in page.values do
      let frame ← DB.MemoryIndex.readDocumentFrame view.store owner
      if (← IndexedHandoff.text view.store frame.work) == work then found := some frame.work
    let some payload := found | throw (IO.userError "race source has no matching Work")
    pure payload
  let raced ← IO.mkRef false
  let newNegativeSource ← IO.mkRef false
  let negativeAddedPath ← IO.ofExcept (IndexedAuthority.chatPath authority "inventory-race-negative")
  try
    let addSource := fun ref => do
      if ref == racePayload && !(← newNegativeSource.get) then
        newNegativeSource.set true
        IndexedAuthority.withChat authority "inventory-race-negative" fun db => do
          let _ ← AuthorityRoute.publish authority "inventory-race-negative" db []
          pure ()
    let stable ← IndexedHandoff.automatic (comparisons := {directory := f.root / "comparisons"}) selection (f.root / "unbound-source").toString work
      [] true none true [] (observe := addSource) (reuseMemo := false)
    require ((← newNegativeSource.get) && stable.isNone)
      "a newly published source changed the running negative request"
  finally
    if ← negativeAddedPath.pathExists then IO.FS.removeDirAll negativeAddedPath
  let raceObserver := fun path => do
    if path == lastSource.directory && !(← raced.get) then
      raced.set true
      withChatAvailable authority lastSource.session fun db => do
        let item ← db.objects.store.put (.data "generation changed during metadata check".toUTF8)
        let tx ← (DB.Transaction.begin (← db.snapshot)).set "source-race" (some item)
        let _ ← tx.commit
        pure ()
  let racePool ← DB.ReadView.Pool.create
  let stableRace ← try
    IndexedHandoff.automaticAttempt (comparisons := {directory := f.root / "comparisons"})
      (pool := racePool) selection (f.root / "unbound-source").toString work
      [] true none true [] (observeSource := raceObserver) (reuseMemo := false)
    finally racePool.close
  require ((← raced.get) && stableRace.isNone)
    "final validation reopened the current head instead of finishing the pinned negative snapshot"
  let _ ← f.hook "PostCompact" "reader"
  let afterForeign ← f.hook "PreToolUse" "reader" read
  require (afterForeign.compress.contains "INDEXED_CLOCK_LIMIT_10" &&
    !afterForeign.compress.contains "WRONG_SOURCE_PAYLOAD" &&
    (afterForeign.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" != .str "deny")
    "actual hook failed source-first filtering after compaction"
  -- Distinct storage layouts must use literal Value equality, not physical
  -- reference inequality or a whole-owner decoder. These source variants are
  -- published through the same native document index used by ordinary saves.
  let variants ← withChatAvailable authority "seed" fun db => do
      let mut variants := []
      for equal in [true, false] do
        let store := db.objects.store
        let workRef ← Storage.GraphCodec.writeValue store (← IO.mkRef {}) (.text work)
        let result := if equal then "NATIVE_EQUAL_LAYOUT_RESULT" else
          "INVALID_ORIENTATION_PAYLOAD_" ++ String.ofList (List.replicate 1024 'z')
        let outcome ← Storage.GraphCodec.writeValue store (← IO.mkRef {}) (.text result)
        let observed ← Storage.GraphCodec.writeValue {store with blockBytes := 5} (← IO.mkRef {})
          (.text (if equal then result else "different"))
        require (outcome != observed) "comparison fixture retained identical physical refs"
        let metadata ← ["comparison-source", "comparison-turn", "comparison-tool", f.root.toString].mapM
          (fun text => do Storage.GraphCodec.writeValue store (← IO.mkRef {}) (.text text))
        let occurrence ← DB.NativeWrite.writeRelation store .occurrence
          ([(.semantic, observed), (.semantic, workRef)] ++ metadata.map (.exact, ·))
        let relation ← DB.NativeWrite.writeRelation store .outcome
          [(.semantic, workRef), (.semantic, outcome), (.exact, occurrence)]
        let some workPayload ← DB.NativeFrame.loadAtom store workRef |
          throw (IO.userError "comparison Work missing")
        let some body ← DB.NativeFrame.loadAtom store outcome |
          throw (IO.userError "comparison body missing")
        let document : DB.MemoryIndex.Document := {
          source := ⟨"comparison-source", f.root.toString, some (toString equal)⟩
          work := workPayload, body, relation }
        let job ← (← DB.TextIndex.start (DB.Transaction.begin (← db.snapshot)) document).run
        let measured ← DB.NativeSizeIndex.ensure job.builder.tx ⟨.value, relation⟩
        let measured ← DB.NativeDisplay.ensure measured relation
        let tx ← DB.RootCatalog.insert measured relation
        let saved ← tx.commit
        let _ ← AuthorityRoute.publish authority "seed" db [job.builder.owner] [relation]
        variants := (equal, saved.head.identity, outcome, observed, job.builder.owner, body) :: variants
      pure variants
  let comparisonReaders ← IndexedHandoff.readers [authority] (← IO.mkRef {})
  let some comparisonReader := comparisonReaders.find? (·.session == "seed") |
    throw (IO.userError "comparison source reader missing")
  for (equal, _, _, _, owner, body) in variants do
    if !equal then
      let guarded ← IO.mkRef ({
        bytes := 2048
        observe := fun ref => require (ref != body) "rejected native orientation opened its Outcome body"
      } : IndexedHandoff.Budget)
      let rejected ← IndexedHandoff.loadCandidate comparisonReader owner
        ⟨f.root.toString, work, true, none⟩ guarded
        (some {directory := f.root / "direct-comparison-cache", steps := 1})
      require rejected.isNone "different observed Value was admitted as a native Outcome"
  let _ ← f.hook "PostCompact" "reader"
  let comparedHook ← f.hook "PreToolUse" "reader" read
  require (comparedHook.compress.contains "NATIVE_EQUAL_LAYOUT_RESULT" &&
    !comparedHook.compress.contains "INVALID_ORIENTATION_PAYLOAD")
    "actual hook failed stored-reference source equality"
  -- This inspects committed comparison receipts while the real maintenance
  -- worker may run. Reading a receipt does not require the writer capability.
  DB.ReadView.withOpen (f.files "reader" / "source-checks") fun view => do
    for (equal, identity, outcome, observed, _, _) in variants do
      let saved ← SourceComparison.readWith view.store view.get ⟨identity, .value outcome observed⟩
      require (saved.bind SourceComparison.Saved.answer == some equal)
        "actual search worker did not persist the source comparison result"
  IO.println "PASS automatic native source comparisons: equal layouts admitted, different Values rejected before body reads, real worker uses per-chat durable comparison results"
  -- An incomplete derived index must not masquerade as no matches.
  withChatAvailable authority "seed" fun db => do
    let tx ← (DB.Transaction.begin (← db.snapshot)).setCount DB.MemoryIndex.workSurfacePopulation 0
    let _ ← tx.commit
    pure ()
  let incompleteRejected ← try
    let _ ← IndexedHandoff.automatic (comparisons := {directory := f.root / "comparisons"}) selection f.root.toString work [] true none true []
      (verification := certificate.bind (·.certificate))
    pure false
    catch error => pure (error.toString.contains "incomplete Work surface index")
  require incompleteRejected "incomplete Work index returned an empty semantic answer"
  -- The same failure must survive the real worker/manager/client boundary.
  -- Host execution remains available, but a failed search is not reported as
  -- a completed empty answer or acknowledged as delivered memory.
  let stateBeforeFailure ← readObject (f.files "reader" / "state.json")
  let failedHook ← IO.Process.output {
    cmd := f.binary.toString, args := #["codex-hook"], cwd := some f.root, env := f.env }
    (some (f.input "PreToolUse" "reader" read).compress)
  require (failedHook.exitCode == 0 && failedHook.stderr.contains "incomplete Work surface index" &&
    (← IO.ofExcept (Json.parse failedHook.stdout)) == Json.mkObj [])
    ("failed search lost its diagnostic at the actual hook boundary: " ++ failedHook.stderr)
  let stateAfterFailure ← readObject (f.files "reader" / "state.json")
  require (stateAfterFailure.getObjValD "deliveredGraphs" == stateBeforeFailure.getObjValD "deliveredGraphs" &&
    stateAfterFailure.getObjValD "offers" == stateBeforeFailure.getObjValD "offers")
    "failed search was acknowledged or offered as delivered memory"
  -- Manual projection has no derived-index dependency and no Value decoder.
  -- Publish two catalog roots without building an Outcome search index for
  -- them; oversized roots must not prevent a later whole root from delivery.
  let (smallKey, largeKey, largePayload, smallRoot, smallEncoding) ←
    withChatAvailable authority "seed" fun db => do
        let store := db.objects.store
        let memo ← IO.mkRef {}
        let small := Value.applyList .receipt [.exact (.text "MANUAL_NATIVE_REFERENCE")]
        let smallRoot ← Storage.GraphCodec.writeValue store memo small
        let largeRoot ← Storage.GraphCodec.writeValue store memo
          (.atom (ByteArray.mk (Array.replicate 4096 97)))
        let some payload ← DB.NativeFrame.loadAtom store largeRoot |
          throw (IO.userError "missing large manual fixture payload")
        let tx ← DB.RootCatalog.insert (DB.Transaction.begin (← db.snapshot)) smallRoot
        let tx ← DB.RootCatalog.insert tx largeRoot
        let saved ← tx.commit
        let _ ← AuthorityRoute.publish authority "seed" db [] [smallRoot, largeRoot]
        let key := fun root : Storage.ObjectRef => "n:" ++ saved.head.identity ++ ":" ++ root.id
        pure (key smallRoot, key largeRoot, payload, smallRoot, ValueJson.encode small)
  let manualSelection := {selection with handoffChars := 4096}
  let manualGuard := fun ref => require (ref != largePayload) "manual handoff read oversized body"
  let some manual ← IndexedHandoff.manual manualSelection "inspect the selected graph"
      [largeKey, smallKey] (observe := manualGuard) |
    throw (IO.userError "native manual handoff missing")
  require (manual.text.contains smallEncoding && manual.advisory == 1 && manual.completed == 0 &&
    !manual.blocksCurrent && manual.deliveredGraphs == ["g:" ++ smallKey] &&
    manual.text.length ≤ 4096 && !manual.text.contains largeKey)
    "manual handoff lost exact bytes, delivered a partial root or certified prior data"
  let unknownRejected ← try
    let _ ← IndexedHandoff.manual manualSelection "selected" ["n:unknown:" ++ smallRoot.id]
    pure false
    catch error => pure (error.toString.contains "unknown or ambiguous indexed root source")
  require unknownRejected "native root id authorized another database"
  let _ ← f.hook "SessionStart" "manual"
  let control ← IO.Process.output {
    cmd := f.binary.toString, args := #["egg", "next", "graph", smallKey],
    cwd := some f.root, env := f.env.push ("CODEX_THREAD_ID", some "manual") }
  require (control.exitCode == 0) ("manual projection control failed: " ++ control.stderr)
  let manualHook ← f.hook "UserPromptSubmit" "manual" [("prompt", .str "inspect the selected graph")]
  let manualText := (manualHook.getObjValD "hookSpecificOutput").getObjValD "additionalContext"
  require ((manualText.getStr?.toOption.getD "").contains smallEncoding)
    "actual manual hook failed to deliver the reference-native root"
  let raceFired ← IO.mkRef false
  let raceRead := fun ref => do
    if ref == smallRoot && !(← raceFired.get) then
      raceFired.set true
      withChatAvailable authority "seed" fun db => do
        let tx ← (DB.Transaction.begin (← db.snapshot)).setCount "manual-render-race" 1
        let _ ← tx.commit
        pure ()
  let baselineManual ← IndexedHandoff.manual manualSelection "selected" [smallKey]
  let stableManual ← IndexedHandoff.manual manualSelection "selected" [smallKey] (observe := raceRead)
  require ((← raceFired.get) && toJson stableManual == toJson baselineManual)
    "an unrelated source commit changed manual rendering's fixed snapshot"
  let manualAddition ← IO.mkRef false
  let manualAddedPath ← IO.ofExcept (IndexedAuthority.chatPath authority "inventory-race")
  try
    let addSource := fun ref => do
      if ref == smallRoot && !(← manualAddition.get) then
        manualAddition.set true
        IndexedAuthority.withChat authority "inventory-race" fun db => do
          let _ ← AuthorityRoute.publish authority "inventory-race" db []
          pure ()
    let stable ← IndexedHandoff.manual manualSelection "selected" [smallKey] (observe := addSource)
    require ((← manualAddition.get) && toJson stable == toJson baselineManual)
      "a newly published source changed the running manual snapshot"
  finally
    if ← manualAddedPath.pathExists then IO.FS.removeDirAll manualAddedPath
  IO.println "PASS real handoff source-inventory races: automatic positive, automatic negative and manual rendering remain on their captured snapshots"
  IO.println "PASS native manual handoff: real CLI/hook delivery, exact whole-root JSON, oversized body unopened, later root retained, incomplete search index independent, source isolation and fixed concurrent snapshots"
  -- Deletion is asynchronous. Foreground hooks continue while its cursor
  -- advances; their existing host limits and save waits are unchanged.
  awaitCondition (do pure ((← DB.Segment.readManifest chat).reclaimed > 0))
    "automatic deletion while actual hooks continue" 2400
  -- Search creates this cache without graph saves or maintenance registration
  -- in the reader chat. Its existing daemon must still reclaim it.
  let sourceCache := f.files "reader" / "source-checks"
  awaitCondition (do pure ((← DB.Segment.readManifest sourceCache).reclaimed > 0))
    "automatic source-cache deletion after actual search hooks" 2400
  require (!(← (f.files "reader" / "maintenance").pathExists))
    "source-cache collection unexpectedly depended on a graph-save registration"
  IO.println s!"PASS indexed actual hooks: partial save, full-Matcher identical literal/nonliteral handoff, no unrelated body reads, cross-chat delivery ({elapsed}ms), acknowledgement, retry, compaction, stale-source advisory, new match, retraction, source-first rejection without payload reads, incomplete-index rejection and automatic source-cache deletion"

def dynamicReferencePassTest : IO Unit := do
  let root := Value.text "root request"
  let currentFragment := Value.text "current fragment"
  let pastFragment := Value.text "past fragment"
  let completeCoverage : Matcher.Coverage :=
    ⟨[0], 1, 1, 1, 1, [⟨0, 1⟩], [⟨0, 1⟩]⟩
  let first : Matcher.Match Nat := {
    demand := root
    edge := 0
    work := {
      priorInDemand := completeCoverage
      demandInPrior := completeCoverage
      subwork := true
      pastWholeWork := true
      wholeWorkIdentity := false
      fragmentIdentity := false
      currentFragment
      pastFragment
      currentSpan := ⟨0, 1⟩
      pastSpan := ⟨0, 1⟩ }}
  let firstAfterUnion := {first with
    work := {first.work with fragmentIdentity := true}}
  let second : Matcher.Match Nat := {
    demand := root
    edge := 1
    work := {
      priorInDemand := completeCoverage
      demandInPrior := completeCoverage
      subwork := true
      pastWholeWork := true
      wholeWorkIdentity := true
      fragmentIdentity := true
      currentFragment := root
      pastFragment := root
      currentSpan := ⟨0, 1⟩
      pastSpan := ⟨0, 1⟩ }}
  let ownerWork := fun owner : Nat => if owner == 0 then pastFragment else root
  let sameOutcome := fun (_ : Nat) (_ : Value) => pure false
  let gate : Matcher.SourcePolicy Nat := {}
  -- A total hash collision must still preserve the old newest-first upsert
  -- result, while repeated replacements retain only the two live identities.
  let replacements := [first, second] ++ (List.range 1000).map fun ordinal =>
    if ordinal % 2 == 0 then firstAfterUnion else first
  let indexed ← replacements.foldlM (fun state hit =>
    state.mergeCheckedM (fun _ => pure 0)
      (fun left right : Nat => pure (left == right)) (gate.check [hit]))
    ({} : Matcher.ReferenceDiscovery.RecentMatches.State Nat gate)
  let reference ← Matcher.addMatchesWithM
    (fun left right : Nat => pure (left == right)) [] replacements
  let signature := fun hits : List (Matcher.Match Nat) =>
    hits.map fun hit => (hit.edge, hit.work.fragmentIdentity, hit.retrieved)
  require (signature indexed.hits == signature reference)
    "indexed Match replacement changed newest-first reference semantics under total hash collision"
  require (indexed.ordered.size == 2 && indexed.buckets.size == 1)
    "indexed Match replacement retained overwritten discoveries"
  IO.println "PASS indexed Match retention: total hash collision preserves reference order and 1000 replacements retain two live entries"
  let queries ← IO.mkRef ([] : List (List Value))
  let returned ← IO.mkRef ([] : List (List Nat))
  let answer ← Matcher.ReferenceDiscovery.runM
    (fun left right : Nat => pure (left == right)) sameOutcome ownerWork
    (fun _ => pure 1) (fun _ => pure 1) [] gate "root request" true
    (Matcher.projectedPlansWithM ownerWork sameOutcome)
    (fun view tasks => do
      queries.modify (· ++ [tasks])
      let hits := tasks.flatMap fun task =>
        if task != root then [] else if view.localUnions.isEmpty then [first]
        else [firstAfterUnion, second]
      returned.modify (· ++ [hits.map (·.edge)])
      pure hits)
    (fun _ _ _ passes checked => pure (passes, checked.hits))
    (fun _ => pure 32)
  let some (passes, hits) := answer |
    throw (IO.userError "dynamic reference discovery did not converge")
  let requested := ← queries.get
  let owners := ← returned.get
  let late := (owners.drop 1).any (·.contains 1)
  let complete := passes > 0 && requested.head? == some [root] &&
    owners.head? == some [0] && late &&
    hits.any (·.edge == 0) && hits.any (·.edge == 1)
  require complete s!"later saturation pass was constrained to the initial owner universe: passes={passes}, queries={requested.map (fun tasks => tasks.map valueKey)}, returned={owners}, edges={hits.map (·.edge)}"
  IO.println "PASS dynamic reference pass: Union resaturation discovers an owner absent from the initial result set"

def referenceFirstTest (f : Fixture) : IO Unit := do
  dynamicReferencePassTest
  TestResources.requireFixture 49152 64
  let authority := f.root / "work.egg"
  let _ ← IndexedAuthority.create authority
  let tool : ToolEvent := {
    name := "Bash", useId := "reference-first",
    input := (Json.mkObj [("command", .str "cat alpha.c")]).compress,
    response := String.join (List.replicate 8 "unrelated evidence\n") }
  let current := canonicalToolWork {tool with
    input := (Json.mkObj [("command", .str "cat beta.c")]).compress}
  let (edge, owner, body, workPayload) ← IndexedAuthority.withChat authority "source" fun db => do
    let some edge := OutcomeEdge.fromValue?
        (compileOperationOutcomes (.text "source") (.text "turn") tool f.root.toString).2 |
      throw (IO.userError "invalid reference-first owner")
    let store := db.objects.store
    let relation ← Storage.GraphCodec.writeValue store (← IO.mkRef {}) edge.relation
    let some frame ← DB.NativeFrame.load store relation | throw (IO.userError "missing reference-first frame")
    let some work ← DB.NativeFrame.loadAtom store frame.work | throw (IO.userError "missing reference-first Work")
    let some body ← DB.NativeFrame.loadAtom store frame.outcome | throw (IO.userError "missing reference-first body")
    let document : DB.MemoryIndex.Document := {
      source := ⟨"source", f.root.toString, none⟩, work, body, relation }
    let job ← (← DB.TextIndex.start (DB.Transaction.begin (← db.snapshot)) document).run
    let measured ← DB.NativeSizeIndex.ensure job.builder.tx ⟨.value, relation⟩
    let measured ← DB.NativeDisplay.ensure measured relation
    let tx ← DB.RootCatalog.insert measured relation
    let _ ← tx.commit
    let _ ← AuthorityRoute.publish authority "source" db [job.builder.owner]
    let _ ← IndexedAuthority.recordHead authority "source" (← db.head)
    pure (edge, job.builder.owner, body, work)
  let config ← Config.parseFile f.config
  let selection ← IO.ofExcept (Config.resolve config "work")
  let comparison : SourceComparison.Config := ⟨f.root / "reference-first-comparisons", 3⟩
  let noBody := fun ref => require (ref != body) "reference-first opened Outcome payload"
  let sources ← IndexedHandoff.readers [authority] (← IO.mkRef {})
  let some reader := sources.head? | throw (IO.userError "missing reference-first reader")
  let boundary : IndexedHandoff.Boundary := ⟨f.root.toString, current, false, none⟩
  let observedBudget ← IO.mkRef ({observe := noBody} : IndexedHandoff.Budget)
  let nominated ← IndexedHandoff.nominatedOwners reader
    (Matcher.compile LogicalText.logicalNormalizer current) observedBudget
  require (nominated == [owner]) "negative fixture bypassed nomination instead of matching"
  let some admission ← IndexedHandoff.loadReferenceCandidate reader owner boundary observedBudget (some comparison) |
    throw (IO.userError "negative fixture bypassed source admission")
  let retained := admission.retain
  require (retained.candidate.owner == admission.candidate.owner &&
    retained.candidate.relation == admission.candidate.relation &&
    retained.candidate.outcome == admission.candidate.outcome &&
    retained.candidate.edge == admission.candidate.edge &&
    retained.candidate.work == admission.candidate.subject.value &&
    retained.candidate.native == admission.candidate.subject.native &&
    retained.boundary == admission.boundary &&
    retained.assessment == admission.assessment)
    "retaining an admitted match changed its immutable source or matching scalars"
  let referenceVector := #[admission] |>.toVector
  let scalarBudget ← IO.mkRef ({bytes := 0, observe := noBody} : IndexedHandoff.Budget)
  let exactFuel ← IndexedHandoff.remainingFuelM referenceVector current comparison scalarBudget
  require (exactFuel == Matcher.discoveryRemainingFuel [edge.relation] 1 current &&
    (← scalarBudget.get).bytes == 0) "native continuation fuel restored or rehashed the saved Outcome"
  let unavailable ← try
    let _ ← IndexedHandoff.remainingFuelM referenceVector current comparison (← IO.mkRef {reads := 0})
    pure false
  catch error => pure (error.toString.contains "request page budget exhausted")
  require unavailable "unavailable fuel metadata was replaced by a resident count or empty result"
  IO.println "PASS native fuel through admitted source: exact old count with zero resident allowance and Outcome payload guard; unavailable metadata remains unresolved"
  let first ← IndexedHandoff.matchPass sources observedBudget (← IndexedHandoff.FrequencyCache.create sources)
    Quotient.literal [admission.candidate] current none false (Matcher.initialTasks current)
  require (!first.isEmpty && ((admission.policy boundary).checkPass true first).hits.isEmpty)
    "negative fixture did not exercise nonempty raw matches rejected by the shared gate"
  let eagerRejected ← try
    let _ ← IndexedHandoff.restoreCandidate admission boundary observedBudget
    pure false
    catch error => pure (error.toString.contains "reference-first opened Outcome payload")
  require eagerRejected "body guard would not detect the previous eager restoration"
  let wrongRequest ← try
    let _ ← IndexedHandoff.restoreCandidate admission {boundary with current := "changed request"}
      (← IO.mkRef {observe := fun _ => throw (IO.userError "changed request touched source")})
    pure false
    catch error => pure (error.toString.contains "belongs to another request")
  require wrongRequest "restoration reused admission for a different request"
  let values := [edge.relation]
  let graph : WorkGraph := {outcomes := [edge]}
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer graph
  for ((query, localUnion), index) in [(current, true), (current, false), (canonicalToolWork tool, true)].zipIdx do
    let policy := SourceBoundary.policy f.root.toString query false
    let some discovery := Matcher.discoverIn? LogicalText.logicalNormalizer (.text query)
        values [] graph corpus query none {} localUnion false policy |
      throw (IO.userError "reference-first full-Matcher oracle failed")
    let expected := renderAutomatic [] selection.handoffChars query [] false true discovery
    let actual ← IndexedHandoff.automatic (comparisons := comparison) selection f.root.toString
      query [] false none localUnion []
      (observe := if query == current then noBody else fun _ => pure ())
    IO.FS.writeFile (f.root / s!"reference-first-{index}-expected.json") (toJson expected).pretty
    IO.FS.writeFile (f.root / s!"reference-first-{index}-actual.json") (toJson actual).pretty
    require (toJson actual == toJson expected)
      "reference-first path changed full-Matcher handoff, order or retrieval-only behavior"
    require (actual.isNone == (query == current))
      "reference-first fixture lost its negative or positive branches"
  let chat ← IO.ofExcept (IndexedAuthority.chatPath authority "source")
  require ((← DB.ReadView.withOpen chat (fun view => pure view.head)) == reader.head)
    "reference-first search wrote to its source"
  let _ ← f.hook "SessionStart" "reference-first-reader"
  let response ← f.hook "UserPromptSubmit" "reference-first-reader" [("prompt", .str current)]
  require (!(response.compress.contains "EGGSHELL PRIOR WORK"))
    "actual prompt hook emitted evidence for an empty checked match set"
  let raced ← IO.mkRef false
  let duringMatch := fun ref => do
    noBody ref
    if ref == workPayload && !(← raced.get) then
      raced.set true
      IndexedAuthority.withChat authority "added-during-reference-match" fun db => do
        let _ ← AuthorityRoute.publish authority "added-during-reference-match" db []
        let _ ← IndexedAuthority.recordHead authority "added-during-reference-match" (← db.head)
        pure ()
  let stable ← IndexedHandoff.automatic (comparisons := comparison) selection f.root.toString
    current [] false none true [] (observe := duringMatch)
  require ((← raced.get) && stable.isNone)
    "a source published during reference matching changed the captured negative snapshot"
  let addedPath ← IO.ofExcept (IndexedAuthority.chatPath authority "added-during-reference-match")
  let some addedChat := addedPath.fileName | throw (IO.userError "added chat has no route key")
  let nextInventory ← AuthorityRoute.capture [authority]
  let some addedRoute := nextInventory.readers.find? (·.shard == AuthorityRoute.shardForChat addedChat) |
    throw (IO.userError "next request did not capture the newly published route shard")
  require ((← addedRoute.chatHead addedChat).isSome)
    "next request did not observe the chat published during the previous request"
  IO.println "PASS reference-first production search: nominated/admitted weak matches without Outcome payload, previous eager path rejected by guard, full-Matcher identical negative/positive/retrieval-only output, changed-request rejection, source immutability, real prompt hook and fixed-snapshot empty-result race"

  -- A positive answer must not restore every nominated owner. The older
  -- alpha owner still passes nomination/source admission, and its payload
  -- guard above has already rejected the old eager production operation.
  let positive := {tool with useId := "reference-positive", input :=
    (Json.mkObj [("command", .str "cat beta.c")]).compress, response := "BETA_SOURCE_RESULT"}
  let positiveEdge ← IndexedAuthority.withChat authority "positive" fun db => do
    let some saved := OutcomeEdge.fromValue?
        (compileOperationOutcomes (.text "positive") (.text "turn") positive f.root.toString).2 |
      throw (IO.userError "invalid positive reference owner")
    let store := db.objects.store
    let relation ← Storage.GraphCodec.writeValue store (← IO.mkRef {}) saved.relation
    let some frame ← DB.NativeFrame.load store relation | throw (IO.userError "missing positive frame")
    let some work ← DB.NativeFrame.loadAtom store frame.work | throw (IO.userError "missing positive Work")
    let some payload ← DB.NativeFrame.loadAtom store frame.outcome | throw (IO.userError "missing positive body")
    let document : DB.MemoryIndex.Document := {
      source := ⟨"positive", f.root.toString, none⟩, work, body := payload, relation }
    let job ← (← DB.TextIndex.start (DB.Transaction.begin (← db.snapshot)) document).run
    let measured ← DB.NativeSizeIndex.ensure job.builder.tx ⟨.value, relation⟩
    let displayed ← DB.NativeDisplay.ensure measured relation
    let tx ← DB.RootCatalog.insert displayed relation
    let _ ← tx.commit
    let _ ← AuthorityRoute.publish authority "positive" db [job.builder.owner]
    let _ ← IndexedAuthority.recordHead authority "positive" (← db.head)
    pure saved
  let graph : WorkGraph := {outcomes := [edge, positiveEdge]}
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer graph
  for localUnion in [true, false] do
    let policy := SourceBoundary.policy f.root.toString current false
    let some discovery := Matcher.discoverIn? LogicalText.logicalNormalizer (.text current)
        [edge.relation, positiveEdge.relation] [] graph corpus current none {} localUnion false policy |
      throw (IO.userError "mixed reference fixture oracle failed")
    let expected := renderAutomatic [] selection.handoffChars current [] false true discovery
    let actual ← IndexedHandoff.automatic (comparisons := comparison) selection f.root.toString
      current [] false none localUnion [] (observe := noBody)
    IO.FS.writeFile (f.root / s!"reference-positive-{localUnion}-expected.json") (toJson expected).pretty
    IO.FS.writeFile (f.root / s!"reference-positive-{localUnion}-actual.json") (toJson actual).pretty
    require (actual.isSome && toJson actual == toJson expected)
      "positive reference discovery read an unselected body or changed full-Matcher output"
  let response ← f.hook "UserPromptSubmit" "reference-positive-reader" [("prompt", .str current)]
  require (response.compress.contains "BETA_SOURCE_RESULT")
    "actual prompt hook failed to render the reference-selected owner"
  IO.println "PASS positive reference discovery: admitted but unselected Outcome payload forbidden, full-Matcher-identical Union/retrieval-only handoffs and actual prompt hook"

  -- The selected body itself may exceed the output allowance. Its stored
  -- length must rule it out before any payload page is opened.
  let presentationAuthority := f.root / "presentation.egg"
  let _ ← IndexedAuthority.create presentationAuthority
  let large := {positive with
    useId := "reference-oversized", input := (Json.mkObj [("command", .str "cat gamma.c")]).compress,
    -- This probes rendering size, independently of positional-index density.
    -- Repeated-word ingestion needs a separate resource-controlled regression.
    response := String.ofList (List.replicate 21504 ' ') ++ "OVERSIZED_BODY"}
  let largeWork := canonicalToolWork large
  let (largeEdge, largePayload, largeOwner) ← IndexedAuthority.withChat presentationAuthority "oversized" fun db => do
    let some saved := OutcomeEdge.fromValue?
        (compileOperationOutcomes (.text "oversized") (.text "turn") large f.root.toString).2 |
      throw (IO.userError "invalid oversized reference owner")
    let store := db.objects.store
    let relation ← Storage.GraphCodec.writeValue store (← IO.mkRef {}) saved.relation
    let some frame ← DB.NativeFrame.load store relation | throw (IO.userError "missing oversized frame")
    let some work ← DB.NativeFrame.loadAtom store frame.work | throw (IO.userError "missing oversized Work")
    let some payload ← DB.NativeFrame.loadAtom store frame.outcome | throw (IO.userError "missing oversized body")
    let document : DB.MemoryIndex.Document := {
      source := ⟨"oversized", f.root.toString, none⟩, work, body := payload, relation }
    let job ← (← DB.TextIndex.start (DB.Transaction.begin (← db.snapshot)) document).run
    let measured ← DB.NativeSizeIndex.ensure job.builder.tx ⟨.value, relation⟩
    let displayed ← DB.NativeDisplay.ensure measured relation
    let tx ← DB.RootCatalog.insert displayed relation
    let _ ← tx.commit
    let _ ← AuthorityRoute.publish presentationAuthority "oversized" db [job.builder.owner]
    let _ ← IndexedAuthority.recordHead presentationAuthority "oversized" (← db.head)
    pure (saved, payload, job.builder.owner)
  let sources ← IndexedHandoff.readers [presentationAuthority] (← IO.mkRef {})
  let some largeReader := sources.find? (·.session == "oversized") |
    throw (IO.userError "missing oversized source")
  let blockedReads ← IO.mkRef 0
  let denyLarge := fun ref => do
    noBody ref
    if ref == largePayload then
      blockedReads.modify (· + 1)
      throw (IO.userError "selected oversized Outcome payload opened")
  let bound : IndexedHandoff.Boundary := ⟨f.root.toString, largeWork, false, none⟩
  let some largeAdmission ← IndexedHandoff.loadReferenceCandidate largeReader largeOwner bound
      (← IO.mkRef {observe := denyLarge}) (some comparison) |
    throw (IO.userError "oversized owner was not admitted")
  let eagerFailed ← try
    let _ ← IndexedHandoff.restoreCandidate largeAdmission bound (← IO.mkRef {observe := denyLarge})
    pure false
    catch error => pure (error.toString.contains "selected oversized Outcome payload opened")
  require (eagerFailed && (← blockedReads.get) == 1)
    "oversized payload guard did not detect selected-owner reconstruction"
  let metadataBudget ← IO.mkRef ({bytes := 8192, observe := denyLarge} : IndexedHandoff.Budget)
  let (sourceText, traceText) ← largeAdmission.candidate.presentation comparison metadataBudget
  require (sourceText == SourceBoundary.render largeEdge &&
      traceText == "\n  TRACE\n" ++ "\n".intercalate (largeEdge.observations.map renderObservation))
    "presentation metadata depended on the larger selected-body allowance or changed source/trace text"
  let ordered := [largeEdge]
  let graph : WorkGraph := {outcomes := ordered}
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer graph
  let policy := SourceBoundary.policy f.root.toString largeWork false
  let some discovery := Matcher.discoverIn? LogicalText.logicalNormalizer (.text largeWork)
      (ordered.map (·.relation)) [] graph corpus largeWork none {} true false policy |
    throw (IO.userError "oversized full-Matcher oracle failed")
  let chosen := selectedMatches discovery (Matcher.extraction discovery)
  require (chosen.any (·.matched.edge.relation == largeEdge.relation))
    "oversized fixture did not reach final semantic selection"
  for limit in [2400, 4000] do
    let expected := renderAutomatic [] limit largeWork [] false true discovery
    let actual ← try
      IndexedHandoff.automatic (comparisons := comparison)
        {selection with read := [⟨"presentation", presentationAuthority⟩], handoffChars := limit}
        f.root.toString largeWork [] false none true []
        (observe := denyLarge)
      catch error => throw (IO.userError s!"oversized automatic at {limit}: {error}")
    require (toJson actual == toJson expected && actual.isNone)
      "oversized selected body changed resident output or became truncated evidence"
  require ((← blockedReads.get) == 1) "final presentation attempted to read the oversized body"
  let sources ← IndexedHandoff.readers [authority] (← IO.mkRef {})
  let some smallReader := sources.find? (·.session == "positive") |
    throw (IO.userError "missing small presentation source")
  let smallOwners ← IndexedHandoff.nominatedOwners smallReader
    (Matcher.compile LogicalText.logicalNormalizer current) (← IO.mkRef {})
  let some smallOwner := smallOwners.head? | throw (IO.userError "missing small presentation owner")
  let some smallAdmission ← IndexedHandoff.loadReferenceCandidate smallReader smallOwner
      ⟨f.root.toString, current, false, none⟩ (← IO.mkRef {}) (some comparison) |
    throw (IO.userError "small presentation owner was not admitted")
  let references := #[largeAdmission, smallAdmission] |>.toVector
  let some largeSelected := chosen.find? (·.matched.edge.relation == largeEdge.relation) |
    throw (IO.userError "missing selected oversized evidence")
  let smallGraph : WorkGraph := {outcomes := [positiveEdge]}
  let smallCorpus := Matcher.Corpus.build LogicalText.logicalNormalizer smallGraph
  let some smallDiscovery := Matcher.discoverIn? LogicalText.logicalNormalizer (.text current)
      [positiveEdge.relation] [] smallGraph smallCorpus current none {} true false
      (SourceBoundary.policy f.root.toString current false) |
    throw (IO.userError "small presentation oracle failed")
  let some smallSelected := (selectedMatches smallDiscovery (Matcher.extraction smallDiscovery)).head? |
    throw (IO.userError "small presentation evidence not selected")
  let toFacts := fun (source : Fin references.size) (item : Selected) =>
    ({
      chosen := ⟨item.applicability, item.matched.mapOwner (fun _ => source)⟩,
      slot := source.val, projection := .original source,
      ownerDisplay := item.ownerDisplay.get.val, outcomeDisplay := item.outcomeDisplay.get.val} :
      ReferencePresentation.Facts (Fin references.size))
  let big := toFacts ⟨0, by simp [references]⟩ largeSelected
  let small := toFacts ⟨1, by simp [references]⟩ smallSelected
  let budget ← IO.mkRef ({observe := denyLarge} : IndexedHandoff.Budget)
  let fitted ← IndexedHandoff.fitReferenceTransport references comparison budget
    (fun index => references[index].candidate.outcomeDisplayHash budget) 4000
    [(big.ownerDisplay, [big]), (small.ownerDisplay, [small])]
  let expected := referenceSlices [] 4000
    [(largeSelected.ownerDisplay.get.val, [largeSelected]), (smallSelected.ownerDisplay.get.val, [smallSelected])]
  require (fitted.map (fun item => (item.text, item.keys)) ==
      expected.map (fun item => (item.text, item.keys)) && fitted.length == 1 &&
      fitted.any (·.text.contains "BETA_SOURCE_RESULT") && (← blockedReads.get) == 1)
    "oversized-first transport prevented later small evidence or changed exact text/receipts"
  IO.println "PASS native final presentation: selected oversized body is never opened, resident-identical no-truncation decisions at two budgets, later small evidence survives an oversized first group"

def indexedMergeTest (f : Fixture) : IO Unit := do
  TestResources.requireFixture 16384 64
  let authority := f.root / "work.egg"
  let _ ← IndexedAuthority.create authority
  let tool : ToolEvent := {
    name := "Bash", useId := "merge-probe",
    input := (Json.mkObj [("command", .str "printf PAIR_MEMORY")]).compress,
    response := "PAIR_MEMORY_A " ++ String.ofList (List.replicate 257 'q') }
  let work := canonicalToolWork tool
  for (session, block, response) in [("copy-a", 64, tool.response), ("copy-b", 96, tool.response),
      ("different", 96, tool.response ++ " changed")] do
    IndexedAuthority.withChat authority session fun db => do
      let event := {tool with response}
      let some edge := OutcomeEdge.fromValue?
        (compileOperationOutcomes (.text "shared-origin") (.text "shared-turn") event f.root.toString).2 |
          throw (IO.userError "invalid paired native owner")
      let store := {db.objects.store with blockBytes := block}
      let relation ← Storage.GraphCodec.writeValue store (← IO.mkRef {}) edge.relation
      let some frame ← DB.NativeFrame.load store relation | throw (IO.userError "no pair frame")
      let some workRef ← DB.NativeFrame.loadAtom store frame.work | throw (IO.userError "no pair Work")
      let some body ← DB.NativeFrame.loadAtom store frame.outcome | throw (IO.userError "no pair Outcome")
      let document : DB.MemoryIndex.Document := {
        source := ⟨"shared-origin", f.root.toString, none⟩, work := workRef, body, relation }
      let job ← (← DB.TextIndex.start (DB.Transaction.begin (← db.snapshot)) document).run
      let measured ← DB.NativeSizeIndex.ensure job.builder.tx ⟨.value, relation⟩
      let measured ← DB.NativeDisplay.ensure measured relation
      let tx ← DB.RootCatalog.insert measured relation
      let _ ← tx.commit
      pure ()
  let readers ← IndexedHandoff.readers [authority] (← IO.mkRef {})
  let comparison : SourceComparison.Config := ⟨f.root / "paired-merge", 3⟩
  let mut candidates := []
  for reader in readers do
    for owner in ← IndexedHandoff.nominatedOwners reader
        (Matcher.compile LogicalText.logicalNormalizer work) (← IO.mkRef {}) do
      let some candidate ← IndexedHandoff.loadCandidate reader owner ⟨f.root.toString, work, true, none⟩
        (← IO.mkRef {}) (some comparison) | throw (IO.userError "pair candidate was not admitted")
      candidates := candidates ++ [candidate.candidate]
  require (candidates.length == 3) "paired fixture lost a published owner"
  let some a := candidates.find? (·.reader.session == "copy-a") | throw (IO.userError "copy a absent")
  let some b := candidates.find? (·.reader.session == "copy-b") | throw (IO.userError "copy b absent")
  let some other := candidates.find? (·.reader.session == "different") | throw (IO.userError "different owner absent")
  require (a.edge.relation == b.edge.relation && a.relation != b.relation &&
    a.reader.head.identity != b.reader.head.identity) "paired fixture did not separate meanings from representations"
  let values := candidates.map (·.edge.relation)
  let admissions ← candidates.mapM fun candidate => do
    let some admitted ← IndexedHandoff.loadReferenceCandidate candidate.reader candidate.owner
      ⟨f.root.toString, work, true, none⟩ (← IO.mkRef {}) (some comparison) |
      throw (IO.userError "fuel source was not admitted")
    pure admitted
  let exactFuel ← IndexedHandoff.remainingFuelM admissions.toArray.toVector work comparison (← IO.mkRef {bytes := 0})
  require (exactFuel == Matcher.discoveryRemainingFuel values candidates.length work)
    "native fuel treated equal cross-store Values as different physical references"
  let graph := WorkGraph.fromValues values
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer graph
  let policy := SourceBoundary.policy f.root.toString work true
  let some discovery := Matcher.discoverIn? LogicalText.logicalNormalizer (.text work)
      values [] graph corpus work none {} true true policy |
    throw (IO.userError "paired full-Matcher oracle did not converge")
  let config ← Config.parseFile f.config
  let selection ← IO.ofExcept (Config.resolve config "work")
  let actual ← IndexedHandoff.automatic (comparisons := comparison) selection f.root.toString work [] true none true []
  let expected := renderAutomatic [] selection.handoffChars work [] true true discovery
  require (actual.isSome && toJson actual == toJson expected)
    "paired production accumulation changed full-Matcher handoff/order/control"
  DB.ReadView.withOpen comparison.directory fun view => do
    require ((← view.get (DB.tableKey SourceComparison.pairedTable)).isSome)
      "production discovery did not execute persisted paired comparisons"
  let some prototype := discovery.hits.head? | throw (IO.userError "paired discovery has no match")
  let items := #[a, b, other]
  let interpret := fun index : Fin items.size => items[index].edge
  let toHit := fun (index : Fin items.size) => prototype.mapOwner (fun _ => index)
  let i0 : Fin items.size := ⟨0, by simp [items]⟩
  let i1 : Fin items.size := ⟨1, by simp [items]⟩
  let i2 : Fin items.size := ⟨2, by simp [items]⟩
  let complete : Matcher.Coverage := ⟨[0], 1, 1, 1, 1, [⟨0, 1⟩], [⟨0, 1⟩]⟩
  let projectionProbe := {toHit i0 with
    work := {prototype.work with
      priorInDemand := complete, demandInPrior := complete,
      subwork := true, pastWholeWork := false, wholeWorkIdentity := false,
      fragmentIdentity := true, currentFragment := a.edge.work},
    context := some ⟨true, some a.edge.outcome, false⟩, retrieved := false}
  require (projectionProbe.automatic && decide (projectionProbe.outcomeProjection = .fragment a.edge.outcome))
    "native projection fixture did not require source equality"
  let projectionCalls ← IO.mkRef 0
  let denyProjectionReads ← IO.mkRef false
  let projectionBudget ← IO.mkRef ({bytes := 0, observe := fun _ => do
    if ← denyProjectionReads.get then throw (IO.userError "warm projection read source")}
    : IndexedHandoff.Budget)
  let project ← Matcher.ProjectionMemo.create interpret (fun index => items[index].subject.value)
    (fun index value => do
      projectionCalls.modify (· + 1)
      items[index].sameOutcomeValue value projectionBudget)
  let cold ← project [projectionProbe, projectionProbe]
  require (cold.length == 2 && (← projectionCalls.get) == 1 &&
    cold.all (·.edge.relation == a.edge.relation))
    "native projection memo changed duplicate ordering or compared a body twice"
  denyProjectionReads.set true
  let warm ← project [{projectionProbe with retrieved := true}, projectionProbe]
  require (warm.map (·.judgment.delivery) == [.advisory, .completed] &&
    (← projectionCalls.get) == 1 && warm.all (·.edge.relation == a.edge.relation))
    "warm native projection reread a payload or reused a stale completion judgment"
  denyProjectionReads.set false
  let changedProjection := {projectionProbe with context := some ⟨true, some (.text "changed fragment"), false⟩}
  let changedRows ← project [changedProjection, {projectionProbe with edge := i2}]
  let expectedRows := Matcher.projectedMatches
    ([changedProjection, {projectionProbe with edge := i2}].map (Matcher.Match.mapOwner interpret))
  require ((← projectionCalls.get) == 3 &&
    changedRows.map (·.edge.relation) == expectedRows.map (·.edge.relation) &&
    (← projectionBudget.get).bytes == 0)
    "native projection memo missed a changed source/fragment or restored resident body bytes"
  IO.println "PASS native projection memo: real immutable body comparison once, warm source reads forbidden, fresh judgments and changed source/fragment invalidation"
  let beforeHits := [toHit i0, {toHit i2 with retrieved := true}, toHit i0]
  let afterHits := [{toHit i1 with context := some ⟨true, some (.text "new grounded fragment"), false⟩},
    {toHit i2 with retrieved := true}, {toHit i0 with demand := .text "different demand"}]
  let advisory : Matcher.SourcePolicy := {certifies := fun _ => false}
  let before := (advisory.pullback interpret).check beforeHits
  let after := (advisory.pullback interpret).check afterHits
  let calls ← IO.mkRef 0
  let compare := fun (left right : Fin items.size) => do
    calls.modify (· + 1)
    items[left].sameRelation items[right] comparison (← IO.mkRef {bytes := 0})
  let merged ← before.mergeWithM compare after
  let expectedHits := Matcher.addMatches (advisory.apply (beforeHits.map (Matcher.Match.mapOwner interpret)))
    (advisory.apply (afterHits.map (Matcher.Match.mapOwner interpret)))
  let resident := merged.hits.map (Matcher.Match.mapOwner interpret)
  require (resident.length == expectedHits.length && (← calls.get) > 0)
    "native merge skipped comparison or changed multiplicity"
  for (found, wanted) in resident.zip expectedHits do
    require (found.demand == wanted.demand && found.edge.relation == wanted.edge.relation &&
      decide (found.work = wanted.work) && decide (found.context = wanted.context) &&
      found.retrieved == wanted.retrieved && found.retrieved)
      "native merge changed stable replacement/order/context or upgraded advisory evidence"
  let noCompare := fun (_ _ : Fin items.size) => throw (IO.userError "unrelated key read owner")
  require (!(← Matcher.sameMatchWithM noCompare (toHit i0) {toHit i1 with demand := .text "another demand"}))
    "different demand compared equal"
  let stopped ← IO.mkRef ({reads := 0} : IndexedHandoff.Budget)
  let failed ← try
    let _ ← before.mergeWithM (fun left right => items[left].sameRelation items[right] comparison stopped) after
    pure false
    catch error => pure (error.toString.contains "request page budget exhausted")
  require failed "interrupted native merge was interpreted as an unequal or completed result"
  let resumeConfig : SourceComparison.Config := ⟨f.root / "paired-resume", 1⟩
  let partialBudget ← IO.mkRef ({} : IndexedHandoff.Budget)
  let first ← a.reader.read partialBudget (fun lv => b.reader.read partialBudget (fun rv =>
    SourceComparison.compareBetween resumeConfig lv.head.identity rv.head.identity lv.store rv.store
      a.relation b.relation) .streaming) .streaming
  require first.isNone "paired integration fixture failed to suspend"
  let streaming ← IO.mkRef ({bytes := 0} : IndexedHandoff.Budget)
  require (← a.sameRelation b resumeConfig streaming) "candidate comparison could not resume saved pages"
  require ((← streaming.get).bytes == 0) "paged candidate equality consumed resident body allowance"
  let noSourceReads ← IO.mkRef ({observe := fun _ => throw (IO.userError "warm pair read source payload")}
    : IndexedHandoff.Budget)
  require (← a.sameRelation b resumeConfig noSourceReads) "warm candidate comparison lost its result"
  f.start "merge-reader"
  let reply ← f.hook "PreToolUse" "merge-reader" [("tool_name", .str tool.name),
    ("tool_use_id", .str "reuse"), ("tool_input", ← IO.ofExcept (Json.parse tool.input))]
  require (reply.compress.contains "PAIR_MEMORY_A") "actual hook did not deliver paired source evidence"
  IndexedAuthority.withChat authority "copy-b" fun db => do
    let tx ← (DB.Transaction.begin (← db.snapshot)).setCount "changed-generation" 1
    let _ ← tx.commit
    pure ()
  let changed ← try
    let _ ← a.sameRelation b resumeConfig (← IO.mkRef {})
    pure false
    catch error => pure (error.toString.contains "source snapshot advanced")
  require changed "warm paired cache bypassed current source generation validation"
  IO.println "PASS paired production merge: three independent stores, equal/different owners and layouts, full-Matcher identical handoff, stable replacement/order, advisory preservation, interruption/resume, warm no-payload comparison, generation validation and actual hook delivery"

def indexedHookTest (f : Fixture) : IO Unit := do
  -- Retain the real manager's diagnostics when this integration gate fails.
  let manager ← IO.Process.spawn {
    cmd := f.binary.toString, args := #["codex-daemon", "seed"],
    cwd := some f.root, env := f.env, stdin := .null, stdout := .null, stderr := .inherit }
  try
    awaitCondition (f.files "seed" / "daemon.json").pathExists "owned indexed manager startup"
    indexedHookTestCore f
  finally
    try let _ ← Daemon.exchange (← f.endpoint "seed") "shutdown" .null; pure ()
    catch _ => try manager.kill catch _ => pure ()
    let _ ← manager.wait
    pure ()

def finalPublicationTest (captured : Bool) (f : Fixture) : IO Unit := do
  TestResources.requireFixture 16384 64
  let authority := f.root / "work.egg"
  let _ ← IndexedAuthority.create authority
  let session := "final-publication"
  f.start session
  let files : SessionFiles := ⟨f.files session, f.files session / "state.json",
    f.files session / "pending.json", f.files session / "state"⟩
  let before ← IO.ofExcept (fromJson? (← readObject files.pending) : Except String PendingTurn)
  let body := "DURABLE_FINAL_CLOCK_EVIDENCE" ++
    (if captured then String.ofList (List.replicate 4100 'x') else "")
  let input := f.input "Stop" session [("last_assistant_message", .str body)]
  locked (FileSystem.lockPath files.lock) do
    let child ← do
      let (stdin, child) ← (← IO.Process.spawn {
        cmd := f.binary.toString, args := #["codex-hook"], cwd := some f.root, env := f.env,
        stdin := .piped, stdout := .null, stderr := .null, setsid := true }).takeStdin
      try
        stdin.putStr input.compress
        stdin.flush
        pure child
      catch error =>
        let _ ← IO.Process.output {
          cmd := "/bin/kill", args := #["-KILL", "--", "-" ++ toString child.pid] }
        let _ ← child.wait
        throw error
    let reaped ← IO.mkRef false
    try
      let witness := finalWitnessPath files before.turnId
      awaitCondition witness.pathExists "pre-RPC durable completion witness" 100
      -- The retired session lock aborted normal contention after 100 ms. Keep
      -- the lock beyond that boundary: the hook must remain supervised and
      -- its durable witness must stay recoverable instead of timing out.
      IO.sleep 300
      require ((← child.tryWait).isNone) "hook exited before crash injection"
      let killer ← IO.Process.output {
        cmd := "/bin/kill", args := #["-KILL", "--", "-" ++ toString child.pid] }
      require (killer.exitCode == 0) "failed to SIGKILL owned hook group"
      let _ ← child.wait
      reaped.set true
      let raw ← readObject files.pending
      require (raw.getObjValD "finalMessage" == .null && raw.getObjValD "finalCapture" == .null &&
        raw.getObjValD "closed" == .bool false) "fixture did not retain the stale open metadata"
      let some recovered ← readPendingBase? files | throw (IO.userError "completion lost its pending turn")
      require (recovered.closed && recovered.hasFinal && recovered.inFlight.isEmpty)
        "held state lock hid the published final answer"
      let hydrated ← hydrateFinal files recovered
      require (hydrated.finalMessage == some body) "completion witness changed the final text"
      require (!(← f.queue session).isEmpty) "killed hook lost its durably queued final"
    finally
      unless ← reaped.get do
        let _ ← IO.Process.output {
          cmd := "/bin/kill", args := #["-KILL", "--", "-" ++ toString child.pid] }
        let _ ← child.wait
        pure ()
  awaitCondition ((·.isEmpty) <$> f.queue session) "saved final after held lock and lost RPC" 1200
  -- Reintroduce an immutable open checkpoint captured before Stop, then
  -- advance the real prompt. Both consumers must observe durable completion.
  writeJson (files.directory / "deferred" / "old-open.json") before
  let _ ← f.hook "UserPromptSubmit" session
    [("turn_id", .str "next-turn"), ("prompt", .str "A separate next task")]
  let endpoint ← f.endpoint session
  let delayed := (f.input "Stop" session).setObjVal! "turn_id" .null
    |>.setObjVal! "_eggshell_stop_turn" (.str before.turnId)
  let _ ← Daemon.exchange endpoint "hook" delayed
  awaitCondition (do
    if !(← f.queue session).isEmpty then return false
    let directory := files.directory / "deferred"
    pure (!(← directory.pathExists) || (← directory.readDir).all (! ·.fileName.endsWith ".json")))
    "stale completion queues drain" 1200
  let active ← readObject files.pending
  require (active.getObjValD "turnId" == .str "next-turn" && active.getObjValD "closed" == .bool false &&
    active.getObjValD "finalMessage" == .null && active.getObjValD "finalCapture" == .null)
    "old completion or delayed Stop sealed the next turn"
  let chat ← IO.ofExcept (IndexedAuthority.chatPath authority session)
  let values ← DB.ReadView.withOpen chat fun view => do
    let page ← DB.rows view.store (DB.Cursor.begin (← view.tableRoot DB.RootCatalog.ordered)) 16
    require page.next.todo.isEmpty "completion fixture has too many roots"
    let memo ← IO.mkRef ({} : Std.HashMap String Value)
    page.values.toList.mapM fun ref => Storage.GraphCodec.readValue view.store memo (ref.height + 1) ref
  let expected ← IO.ofExcept (compileRoots {before with finalMessage := some body} authority.toString)
  require (values == expected.1) "stale metadata added an interrupted receipt or changed the final graph"
  IO.println s!"PASS actual {if captured then "captured" else "buffered"} Stop: SIGKILL with state lock held, durable completion, stale-queue replay, exact graph and delayed-RPC turn isolation"

def parentDirectoryHookTest (f : Fixture) : IO Unit := do
  TestResources.requireFixture 16384 64
  let authority := f.root / "work.egg"
  let _ ← IndexedAuthority.create authority
  f.start "local-parent-reader"
  f.post "LOCAL_PARENT_FILTER_EVIDENCE" "local-parent-reader"
  let localChat ← IO.ofExcept (IndexedAuthority.chatPath authority "local-parent-reader")
  let populationOne := fun path => do
    if !(← (DB.Segment.manifestPath path).pathExists) then return false
    try DB.ReadView.withOpen path fun view => do
      pure ((← DB.counter view.store (← view.get DB.MemoryIndex.populationKey)) == 1)
    catch _ => pure false
  awaitCondition (populationOne localChat) "local indexed observation"
  let work := canonicalToolWork {
    name := "read_file", useId := "local", input := "{\"path\":\"clock.c\"}", response := "" }
  let other := f.root / "another-product"
  IO.FS.createDirAll other
  let foreignBody := "FOREIGN_PARENT_RESULT_" ++ String.ofList (List.replicate 4096 'x')
  let _ ← f.hook "SessionStart" "parent-source" (cwd := some other.toString)
  let _ ← f.hook "UserPromptSubmit" "parent-source" [("prompt", .str work)]
    (cwd := some other.toString)
  let _ ← f.hook "Stop" "parent-source" [("last_assistant_message", .str foreignBody)]
    (cwd := some other.toString)
  let foreign ← IO.ofExcept (IndexedAuthority.chatPath authority "parent-source")
  awaitCondition (populationOne foreign) "parent-only indexed final response"
  let parentTask := "explain calibration drift"
  let parentBody := "LOCAL_PARENT_CALIBRATION_EVIDENCE: calibration changed after the clock update."
  let _ ← f.hook "SessionStart" "local-parent"
  let _ ← f.hook "UserPromptSubmit" "local-parent" [("prompt", .str parentTask)]
  let _ ← f.hook "Stop" "local-parent" [("last_assistant_message", .str parentBody)]
  let acceptedChat ← IO.ofExcept (IndexedAuthority.chatPath authority "local-parent")
  awaitCondition (populationOne acceptedChat) "local parent-only indexed final response"
  -- Freeze the oracle's sources after their complete saves. Independent
  -- maintenance can legitimately publish a new head after population is set;
  -- the production inventory validator must continue rejecting that race.
  for session in ["local-parent-reader", "parent-source", "local-parent"] do
    awaitCondition (do
      if !(← f.queue session).isEmpty then return false
      let deferred := f.files session / "deferred"
      if !(← deferred.pathExists) then return true
      pure ((← deferred.readDir).all (fun entry => !entry.fileName.endsWith ".json")))
      "parent fixture save acknowledgment"
    let endpoint ← f.endpoint session
    let _ ← Daemon.exchange endpoint "shutdown" .null
    awaitCondition (do
      let status ← IO.Process.output {cmd := "ps", args := #["-o", "stat=", "-p", toString endpoint.pid]}
      pure (status.stdout.trimAscii.isEmpty || status.stdout.trimAscii.toString.startsWith "Z"))
      "parent fixture source manager shutdown"
  let (owner, body) ← DB.ReadView.withOpen foreign fun view => do
    let page ← DB.rows view.store (DB.Cursor.begin (← view.tableRoot "owners")) 2
    let [owner] := page.values.toList | throw (IO.userError "parent fixture owner count changed")
    let doc ← DB.MemoryIndex.readDocumentFrame view.store owner
    pure (owner, doc.body)
  let forbidden := fun ref => require (ref != body) "parent source check opened the foreign Outcome payload"
  let readers ← IndexedHandoff.readers [authority] (← IO.mkRef {})
  let some source := readers.find? (·.session == "parent-source") |
    throw (IO.userError "parent source inventory absent")
  let config : SourceComparison.Config := {directory := f.root / "parent-comparison", steps := 1}
  let budget ← IO.mkRef ({bytes := 2048, observe := forbidden} : IndexedHandoff.Budget)
  let rejected ← IndexedHandoff.loadCandidate source owner ⟨f.root.toString, work, false, none⟩
    budget (some config)
  require rejected.isNone "foreign parent-only source required full materialization"
  let mut values := []
  for path in [localChat, foreign, acceptedChat] do
    values := values ++ (← DB.ReadView.withOpen path fun view => do
      let page ← DB.rows view.store (DB.Cursor.begin (← view.tableRoot DB.RootCatalog.ordered)) 16
      require page.next.todo.isEmpty "small parent oracle exceeds fixture page"
      let memo ← IO.mkRef ({} : Std.HashMap String Value)
      page.values.toList.mapM fun ref => Storage.GraphCodec.readValue view.store memo (ref.height + 1) ref)
  let graph := WorkGraph.fromValues values
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer graph
  let some discovery := Matcher.discoverIn? LogicalText.logicalNormalizer (.text work)
      values [] graph corpus work none {} true false (SourceBoundary.policy f.root.toString work false) |
    throw (IO.userError "parent directory reference did not converge")
  let configFile ← Config.parseFile f.config
  let selection ← IO.ofExcept (Config.resolve configFile "work")
  let actual ← IndexedHandoff.automatic (comparisons := config) selection f.root.toString work [] false none true []
    (observe := forbidden)
  require (toJson actual == toJson (renderAutomatic [] selection.handoffChars work [] false true discovery) &&
    actual.any (·.text.contains "LOCAL_PARENT_FILTER_EVIDENCE"))
    "parent source filtering changed full-Matcher handoff"
  let _ ← f.hook "SessionStart" "parent-prompt"
  let result ← f.hook "UserPromptSubmit" "parent-prompt" [("prompt", .str work)]
  require (result.compress.contains "LOCAL_PARENT_FILTER_EVIDENCE" &&
    !result.compress.contains "FOREIGN_PARENT_RESULT") "actual prompt hook lost local evidence or used a foreign parent"
  let some parentDiscovery := Matcher.discoverIn? LogicalText.logicalNormalizer (.text parentTask)
      values [] graph corpus parentTask none {} true false
      (SourceBoundary.policy f.root.toString parentTask false) |
    throw (IO.userError "parent-only reference did not converge")
  let parentActual ← IndexedHandoff.automatic (comparisons := config) selection f.root.toString parentTask [] false none true []
    (observe := forbidden)
  require (toJson parentActual == toJson
    (renderAutomatic [] selection.handoffChars parentTask [] false true parentDiscovery) &&
    parentActual.any (·.text.contains "LOCAL_PARENT_CALIBRATION_EVIDENCE"))
    "negative subwork changed the full-Matcher parent-only handoff"
  let _ ← f.hook "SessionStart" "local-parent-prompt"
  let localResult ← f.hook "UserPromptSubmit" "local-parent-prompt" [("prompt", .str parentTask)]
  require (localResult.compress.contains "LOCAL_PARENT_CALIBRATION_EVIDENCE")
    "actual prompt hook failed to reuse a parent-only result"
  IO.println "PASS parent source actual hooks: Stop saves parent-only evidence, foreign body stays unopened, positive/negative subwork matches full Matcher and actual UserPromptSubmit reuses local parent-only advice"

def workerFixture (role slot : String) : IO UInt32 := do
  let parsed ← IO.ofExcept (WorkAdmission.Role.parse role)
  let some index := slot.toNat? | throw (IO.userError "invalid fixture worker slot")
  let ticket ← if bound : index < 2 then pure (⟨index, bound⟩ : Fin 2)
    else throw (IO.userError "invalid fixture worker slot")
  let code ← WorkAdmission.withWorker parsed (some ticket) do
    let input ← IO.ofExcept (Json.parse (← (← IO.getStdin).getLine))
    if input.getObjValD "kind" == .str "maintenance-slice" then
      let target : Maintenance.Target ← IO.ofExcept (fromJson? (input.getObjValD "target"))
      let result ← Maintenance.execute target
      IO.println (toJson result.reply).compress
      (← IO.getStdout).flush
      return 0
    let marker ← IO.ofExcept (requiredString input "marker")
    IO.FS.writeFile (.mk marker) (toString (← IO.Process.getPID))
    match optionalString input "action" with
    | some "hold-source" =>
      let source ← IO.ofExcept (requiredString input "source")
      let cache ← IO.ofExcept (requiredString input "cache")
      let checkpoint ← IO.ofExcept (requiredString input "checkpoint")
      DB.Database.withOpen (.mk cache) fun db => do
        let _ ← Maintenance.runSlice db
        let some ref ← (← db.snapshot).tableGet SourceVerification.progressTable source |
          throw (IO.userError "source priority fixture lost the pending fingerprint")
        let job ← SourceVerification.load db.objects.store ref
        FileSystem.immutableBytes (.mk checkpoint) (toJson job).compress.toUTF8
        repeat IO.sleep 100
        pure 0
    | some "reply" =>
      IO.println (Json.mkObj [("saved", .bool true)]).compress
      (← IO.getStdout).flush
      pure 0
    | some "eof" => pure 37
    | _ => IO.sleep 60000 *> pure 0
  let some code := code | throw (IO.userError "fixture worker admission failed")
  pure code

def controlledJob (slot : Worker.Slot) (role : WorkAdmission.Role) (payload : Json)
    (deadline : Nat) (spawn : IO Worker.Child) : IO (WorkerControl.Result Json) :=
  slot.gate.atomically do
    let some epoch ← Worker.captureLaunch slot | return .interrupted .shutdown
    Worker.exchangeChild slot epoch role payload deadline spawn

/-- Exercise the production scheduling wrappers with actual OS children and
the actual scratch DB. The paused collector owns the writer after a durable
page, so a cache-only or signal-without-reaping implementation cannot pass. -/
def sourcePriorityCase (root : System.FilePath) : IO Unit := do
  TestResources.requireFixture 24576 64
  let session := "source-priority"
  let some slot ← Worker.slotFor session "search" | throw (IO.userError "priority slot unavailable")
  let saving ← Worker.Slot.create
  let source := root / "priority-source.c"
  let cache := SourceVerification.directory (← sessionFiles session)
  let marker := root / "priority-collector"
  let checkpoint := root / "priority-checkpoint"
  let contents := ByteArray.mk (Array.replicate 8193 42)
  IO.FS.writeBinFile source contents
  let expectedPending ← DB.Database.withOpen cache fun db => do
    let interrupted ← try
      let _ ← SourceVerification.inspectFile db source "read_file" "source.c"
        ((← IO.monoMsNow) + 10000) 1
        (fun _ => throw (IO.userError "priority fixture checkpoint"))
      pure false
      catch error => pure (error.toString.contains "priority fixture checkpoint")
    require interrupted "priority fixture failed to publish its initial partial fingerprint"
    let some ref ← (← db.snapshot).tableGet SourceVerification.progressTable source.toString |
      throw (IO.userError "initial priority checkpoint missing")
    pure (toJson (← SourceVerification.load db.objects.store ref))
  let spawn := fun index => do IO.Process.spawn {
    cmd := (← IO.appPath).toString, args := #["codex-worker", "save", index]
    stdin := .piped, stdout := .piped, stderr := .null, setsid := true }
  let payload := Json.mkObj [("action", .str "hold-source"), ("marker", .str marker.toString),
    ("source", .str source.toString), ("cache", .str cache.toString),
    ("checkpoint", .str checkpoint.toString)]
  let comparisonSource := root / "priority-comparison-source"
  let (left, right) ← DB.Database.withOpen comparisonSource fun db => do
    let value := Value.text (String.ofList (List.replicate 257 'q') ++ "時計")
    let left ← Storage.GraphCodec.writeValue {db.objects.store with blockBytes := 64} (← IO.mkRef {}) value
    let right ← Storage.GraphCodec.writeValue {db.objects.store with blockBytes := 96} (← IO.mkRef {}) value
    let tx ← (DB.Transaction.begin (← db.snapshot)).set "left" (some left)
    let _ ← (← tx.set "right" (some right)).commit
    pure (left, right)
  let background ← IO.asTask (Worker.withSourceMaintenance slot do
    let some epoch ← Worker.captureLaunch slot | throw (IO.userError "collector launch was not admitted")
    Worker.exchangeChild slot epoch .save payload ((← IO.monoMsNow) + 60000) (spawn "0")) .dedicated
  let saveMarker := root / "priority-independent-save"
  let save ← IO.asTask (controlledJob saving .save
    (Json.mkObj [("action", .str "wait"), ("marker", .str saveMarker.toString)])
    ((← IO.monoMsNow) + 60000) (spawn "1")) .dedicated
  try
    awaitCondition checkpoint.pathExists "collector durable checkpoint with held writer"
    awaitCondition saveMarker.pathExists "independent graph save"
    let original ← readObject checkpoint
    require (original == expectedPending) "background maintenance changed the exact partial checkpoint"
    let some pid := (← IO.FS.readFile marker).toNat? | throw (IO.userError "collector PID missing")
    let started ← IO.monoMsNow
    let foreground ← Worker.withForeground slot (started + 10000) fun _ => do
      let process ← IO.Process.output {cmd := "ps", args := #["-o", "stat=", "-p", toString pid]}
      require (process.exitCode == 1 && process.stdout.trimAscii.isEmpty)
        "foreground started before the preempted collector was reaped"
      require ((← Worker.withSourceMaintenance slot
        (throw (IO.userError "collector entered during foreground") : IO Unit)).isNone)
        "waiting foreground did not exclude maintenance"
      let maintenance ← Worker.exchange session "save"
        (Json.mkObj [("kind", .str "maintain"), ("session", .str session)])
        ((← IO.monoMsNow) + 10000)
      require (maintenance == some (toJson Maintenance.Pulse.deferred))
        "production maintenance dispatch bypassed the foreground source owner"
      DB.Database.withOpen cache fun db => do
        let some ref ← (← db.snapshot).tableGet SourceVerification.progressTable source.toString |
          throw (IO.userError "preemption lost the saved source checkpoint")
        let previous ← SourceVerification.load db.objects.store ref
        require (toJson previous == original && previous.result.isNone)
          "preemption changed or certified an incomplete source checkpoint"
        let pages ← IO.mkRef ([] : List Nat)
        let verified ← SourceVerification.inspectFile db source "read_file" "source.c"
          ((← IO.monoMsNow) + 10000) 1 (fun job => pages.modify (job.state.pages :: ·))
        require ((← pages.get).reverse == [2, 3]) "foreground repeated the already saved hash prefix"
        require (verified.certificate.map (·.content) == some (Freshness.fingerprint contents))
          "foreground certificate differs from the full-file reference"
      DB.ReadView.withOpen comparisonSource fun view => do
        let config : SourceComparison.Config := ⟨cache, 1⟩
        require (← SourceComparison.cachedAnswer cache ⟨view.head.identity, .value left right⟩).isNone
          "priority fixture accidentally warmed the comparison cache"
        let mut answer := none
        for _ in [:128] do
          answer ← SourceComparison.compare config view.head.identity view.store left right
          if answer.isSome then break
        require (answer == some true) "cold comparison could not complete after maintenance preemption"
        require ((← SourceComparison.cachedAnswer cache ⟨view.head.identity, .value left right⟩) == some true)
          "preempted scratch owner prevented durable comparison publication"
      pure ()
    require foreground.isSome "foreground was lost behind source maintenance"
    let elapsed := (← IO.monoMsNow) - started
    let stopped ← IO.ofExcept (← IO.wait background)
    require (stopped == some (.interrupted .superseded)) "preempted collector was acknowledged or misclassified"
    let independent ← saving.control.atomically get
    let some active := independent.active | throw (IO.userError "foreground cancelled the independent save")
    require (← active.process.tryWait).isNone "foreground killed the independent graph-save process"
    let cleaned ← slot.control.atomically get
    require (cleaned.foreground == 0 && !cleaned.maintenance && cleaned.active.isNone)
      "foreground/collector ownership leaked after preemption"
    require ((← Worker.withSourceMaintenance slot (pure true)) == some true)
      "preemption permanently disabled source maintenance"
    IO.println s!"PASS source priority: actual held-writer child preempted/reaped, exact partial checkpoint resumed without repeated prefix, full-reference hash, cold structural comparison completed/persisted, independent save untouched and maintenance readmitted ({elapsed} ms)"
    let secondCheckpoint := root / "priority-second-checkpoint"
    let secondPayload := payload.setObjVal! "marker" (.str (root / "priority-second-collector").toString)
      |>.setObjVal! "checkpoint" (.str secondCheckpoint.toString)
    let second ← IO.asTask (Worker.withSourceMaintenance slot do
      let some epoch ← Worker.captureLaunch slot | throw (IO.userError "second collector launch refused")
      Worker.exchangeChild slot epoch .save secondPayload ((← IO.monoMsNow) + 60000) (spawn "0")) .dedicated
    try
      awaitCondition secondCheckpoint.pathExists "collector before actual foreground dispatch"
      let response ← Worker.exchange session "search"
        (Json.mkObj [("action", .str "reply"), ("marker", .str (root / "priority-actual-foreground").toString)])
        ((← IO.monoMsNow) + 10000)
      require (response.any (fun reply => reply.getObjValD "saved" == .bool true))
        "production foreground dispatch did not preempt source maintenance"
      require ((← IO.ofExcept (← IO.wait second)) == some (.interrupted .superseded))
        "actual foreground dispatch acknowledged the interrupted collector"
      IO.println "PASS source priority dispatch: actual Worker.exchange routes source maintenance through search ownership and foreground requests preempt it"
    finally
      Worker.cancelSlot slot
      let _ ← IO.wait second
      pure ()
  finally
    Worker.cancelSlot slot
    Worker.cancelSlot saving
    let _ ← IO.wait background
    let _ ← IO.wait save
    Worker.closeSlot slot
    Worker.closeSlot saving
  -- A collector paused before captureLaunch must not adopt the foreground's
  -- new epoch. A second foreground request must not queue behind this one.
  let delayed ← Worker.Slot.create
  let entered ← IO.mkRef false
  let release ← IO.mkRef false
  let maintenance ← IO.asTask (Worker.withSourceMaintenance delayed do
    entered.set true
    awaitCondition release.get "release collector before launch capture"
    require (← Worker.captureLaunch delayed).isNone "collector captured an epoch after foreground intent"
    pure ()) .dedicated
  let demand ← IO.mkRef (none : Option (Task (Except IO.Error (Option Bool))))
  try
    awaitCondition entered.get "collector before launch capture"
    let task ← IO.asTask (Worker.withForeground delayed ((← IO.monoMsNow) + 10000)
      (fun _ => pure true)) .dedicated
    demand.set (some task)
    awaitCondition (do pure ((← delayed.control.atomically get).foreground == 1)) "foreground intent"
    let epoch := (← delayed.control.atomically get).epoch
    let next ← Worker.requestForeground delayed
    require (next.isNone && (← delayed.control.atomically get).epoch == epoch)
      "second foreground queued or invalidated the admitted request"
    release.set true
    require (← IO.ofExcept (← IO.wait maintenance)).isSome "collector scope disappeared"
    require ((← IO.ofExcept (← IO.wait task)) == some true) "foreground did not follow rejected collector launch"
    IO.println "PASS source priority: foreground intent excludes delayed collector launch; later foreground requests neither queue nor supersede it"
  finally
    release.set true
    Worker.cancelSlot delayed
    let _ ← IO.wait maintenance
    for task in ← demand.get do let _ ← IO.wait task; pure ()
    Worker.closeSlot delayed
  -- Cancellation while waiting for cleanup keeps the original epoch; a
  -- queued request must not restart after compaction/cancellation/shutdown.
  let waiting ← Worker.Slot.create
  let gateEntered ← IO.mkRef false
  let gateRelease ← IO.mkRef false
  let held ← IO.asTask (waiting.gate.atomically do
    gateEntered.set true
    awaitCondition gateRelease.get "release priority cleanup gate") .dedicated
  let queued ← IO.mkRef (none : Option (Task (Except IO.Error (Option Unit))))
  try
    awaitCondition gateEntered.get "owned cleanup gate"
    let task ← IO.asTask (Worker.withForeground waiting ((← IO.monoMsNow) + 10000)
      (fun _ => throw (IO.userError "cancelled waiting request ran"))) .dedicated
    queued.set (some task)
    awaitCondition (do pure ((← waiting.control.atomically get).foreground == 1)) "queued foreground intent"
    Worker.cancelSlot waiting
    require (← IO.ofExcept (← IO.wait task)).isNone "cancelled queued request recaptured a new epoch"
    gateRelease.set true
    let _ ← IO.ofExcept (← IO.wait held)
    let failed ← try
      let _ ← Worker.withForeground waiting ((← IO.monoMsNow) + 10000)
        (fun _ => throw (IO.userError "foreground failure") : Nat → IO Unit)
      pure false
      catch error => pure (error.toString.contains "foreground failure")
    require (failed && (← waiting.control.atomically get).foreground == 0)
      "foreground exception leaked maintenance exclusion"
    IO.println "PASS source priority: queued cancellation cannot resurrect a request; exception cleanup releases foreground intent"
  finally
    gateRelease.set true
    Worker.cancelSlot waiting
    let _ ← IO.wait held
    for task in ← queued.get do let _ ← IO.wait task; pure ()
    Worker.closeSlot waiting

def workerControlCase (root : System.FilePath) : IO Unit := do
  let slot ← Worker.Slot.create
  let spawn : IO Worker.Child := do
    IO.Process.spawn {
      cmd := (← IO.appPath).toString, args := #["codex-worker", "save", "0"]
      stdin := .piped, stdout := .piped, stderr := .null, setsid := true }
  let payload := fun action name => Json.mkObj [
    ("action", Json.str action), ("marker", Json.str (root / name).toString)]
  let successful ← controlledJob slot .save (payload "reply" "successful")
    ((← IO.monoMsNow) + 5000) spawn
  require (successful.value?.any (fun value => value.getObjValD "saved" == .bool true))
    "normal worker reply was lost"
  let failed ← controlledJob slot .save (payload "eof" "unexpected-eof")
    ((← IO.monoMsNow) + 5000) spawn
  require (match failed with | .failed message => message.contains "reply stream ended" | _ => false)
    "unrequested EOF was classified as an intentional stop or successful reply"
  let task ← IO.asTask (controlledJob slot .save (payload "wait" "cancel-started")
    ((← IO.monoMsNow) + 60000) spawn) .dedicated
  let cancelled ← try
    awaitCondition (root / "cancel-started").pathExists "cancellable child startup"
    Worker.cancelSlot slot
    IO.ofExcept (← IO.wait task)
    finally
      Worker.cancelSlot slot
      let _ ← IO.wait task
      pure ()
  require (cancelled == .interrupted .superseded) "cancelled worker lost its explicit stop reason"
  let resumed ← controlledJob slot .save (payload "reply" "after-cancel")
    ((← IO.monoMsNow) + 5000) spawn
  require resumed.value?.isSome "cancellation permanently closed the reusable worker slot"
  let expired ← controlledJob slot .search (payload "wait" "deadline-started")
    ((← IO.monoMsNow) + 1000) spawn
  require (expired == .interrupted .deadline && (← (root / "deadline-started").pathExists))
    "running worker deadline became success or unclassified EOF"
  Worker.closeSlot slot
  -- Hold a real child between OS spawn and publication. Cancellation/closing
  -- must reject this older launch before sending any request bytes to it.
  for closing in [false, true] do
    let delayed ← Worker.Slot.create
    let spawned ← IO.mkRef false
    let release ← IO.mkRef false
    let pid ← IO.mkRef (none : Option Nat)
    let marker := "unpublished-" ++ toString closing
    let heldSpawn : IO Worker.Child := do
      let child ← spawn
      pid.set (some child.pid.toNat)
      spawned.set true
      try awaitCondition release.get "release controlled child publication"
      catch error =>
        Worker.killGroup child
        let _ ← child.wait
        throw error
      pure child
    let exchange ← IO.asTask (controlledJob delayed .save (payload "reply" marker)
      ((← IO.monoMsNow) + 60000) heldSpawn) .dedicated
    try
      awaitCondition spawned.get "child paused before publication"
      if closing then Worker.beginClose delayed else Worker.cancelSlot delayed
      release.set true
      let result ← IO.ofExcept (← IO.wait exchange)
      let expected := if closing then WorkerControl.Stop.shutdown else .superseded
      require (result == .interrupted expected && !(← (root / marker).pathExists))
        "invalidated launch sent work to an unpublished child"
      let some childPid ← pid.get | throw (IO.userError "controlled child pid missing")
      let status ← IO.Process.output {cmd := "ps", args := #["-o", "stat=", "-p", toString childPid]}
      require (status.exitCode == 1 && status.stdout.trimAscii.isEmpty)
        "rejected child was not reaped"
    finally
      release.set true
      Worker.closeSlot delayed
      let _ ← IO.wait exchange
      pure ()
    let tried ← IO.mkRef false
    let after ← controlledJob delayed .save (payload "reply" "after-close")
      ((← IO.monoMsNow) + 5000) (tried.set true *> spawn)
    require (after == .interrupted .shutdown && !(← tried.get))
      "closed slot tried to create another OS process"
  -- The production reporter must still expose an unrequested crash.
  let unexpected ← Worker.exchange "unexpected-eof" "save" (payload "eof" "reported-eof")
    ((← IO.monoMsNow) + 5000)
  require unexpected.isNone "unexpected EOF was acknowledged"
  IO.println "PASS worker control: replies, unrequested EOF, cancellation, deadline, resumed slot, delayed-spawn cancellation/closure, rejected-child reaping and closed admission"

def workerShutdownCase (root : System.FilePath) : IO Unit := do
  let marker := root / "shutdown-worker-started"
  let task ← IO.asTask (Worker.exchange "shutdown-case" "save"
    (Json.mkObj [("action", .str "wait"), ("marker", .str marker.toString)])
    ((← IO.monoMsNow) + 60000)) .dedicated
  awaitCondition marker.pathExists "controlled save worker launch"
  IO.eprintln "TEST: requesting manager shutdown while save worker awaits its reply"
  Worker.shutdown
  let result ← IO.ofExcept (← IO.wait task)
  require result.isNone "shutdown published an incomplete worker reply"
  IO.eprintln "TEST: shutdown and original exchange have returned"
  let late := root / "shutdown-late-worker"
  let resumed ← Worker.exchange "shutdown-case" "save"
    (Json.mkObj [("action", .str "reply"), ("marker", .str late.toString)])
    ((← IO.monoMsNow) + 5000)
  require (resumed.isNone && !(← late.pathExists)) "manager shutdown admitted a new worker"
  IO.println "PASS worker shutdown rejects later launches and keeps interrupted work unresolved"

def workerShutdownTest (f : Fixture) : IO Unit := do
  TestResources.requireFixture 4096 16
  let result ← IO.Process.output {
    cmd := f.helper.toString, args := #["worker-shutdown-case", f.root.toString], env := f.env }
  require (result.exitCode == 0) (result.stdout ++ result.stderr)
  require ((result.stderr.splitOn "worker failed unexpectedly").length == 2 &&
    result.stderr.contains "reply stream ended before a JSON response" &&
    !result.stderr.contains "unexpected end of input")
    ("unexpected failure was hidden or intentional shutdown was reported as a crash: " ++ result.stderr)
  IO.print result.stdout

def indexedShutdownRecovery (f : Fixture) : IO Unit := do
  TestResources.requireFixture 8192 32
  let authority := f.root / "work.egg"
  let _ ← IndexedAuthority.create authority
  f.start "closing"
  f.withWriterHeld (session := "closing") do
    f.post "INDEXED_SHUTDOWN_RECOVERY" "closing"
    require (!(← f.queue "closing").isEmpty) "partial save was not durably queued"
    let endpoint ← f.endpoint "closing"
    let _ ← Daemon.exchange endpoint "shutdown" .null
    awaitCondition (do
      let status ← IO.Process.output {cmd := "ps", args := #["-o", "stat=", "-p", toString endpoint.pid]}
      pure (status.stdout.trimAscii.isEmpty || status.stdout.trimAscii.toString.startsWith "Z"))
      "indexed manager shutdown"
    require (!(← f.queue "closing").isEmpty) "manager shutdown acknowledged unsaved work"
  let _ ← f.hook "SessionStart" "closing"
  let chat ← IO.ofExcept (IndexedAuthority.chatPath authority "closing")
  awaitCondition (do
    if !(← (DB.Segment.manifestPath chat).pathExists) then return false
    try DB.ReadView.withOpen chat fun view => do
      pure ((← DB.counter view.store (← view.get DB.MemoryIndex.populationKey)) == 1 &&
        (← f.queue "closing").isEmpty)
    catch _ => pure false) "indexed save replay after manager shutdown"
  f.start "recovery-reader"
  let handoff ← f.hook "PreToolUse" "recovery-reader" [
    ("tool_name", .str "read_file"), ("tool_use_id", .str "read-recovered"),
    ("tool_input", Json.mkObj [("path", .str "clock.c")])]
  require (handoff.compress.contains "INDEXED_SHUTDOWN_RECOVERY" &&
    (handoff.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" == .str "deny")
    "restarted indexed manager failed to save/reuse the durable partial result"
  IO.println "PASS indexed shutdown recovery: durable partial save survives, a new manager publishes it and another chat reuses it with checked freshness"

/-- One storage replacement gate, through the shipped hook/worker entry
points. Keep this small enough to run after every change to the database
boundary. Component tests alone cannot satisfy this gate. -/
def storageVerticalTest (f : Fixture) : IO Unit := do
  TestResources.requireFixture 8192 32
  let authority := f.root / "work.egg"
  let _ ← IndexedAuthority.create authority
  let marker := "VERTICAL_CLOCK_LIMIT_10"
  f.start "seed"
  -- Stop after durable capture but before database publication. The new
  -- manager must use the captured receipt; the tool is never executed again.
  f.withWriterHeld (session := "seed") do
    f.post marker "seed"
    require (!(← f.queue "seed").isEmpty) "vertical capture was not durably queued"
    let endpoint ← f.endpoint "seed"
    let _ ← Daemon.exchange endpoint "shutdown" .null
    awaitCondition (do
      let status ← IO.Process.output {cmd := "ps", args := #["-o", "stat=", "-p", toString endpoint.pid]}
      pure (status.stdout.trimAscii.isEmpty || status.stdout.trimAscii.toString.startsWith "Z"))
      "vertical manager shutdown"
    require (!(← f.queue "seed").isEmpty) "vertical shutdown lost pending work"
  let _ ← f.hook "SessionStart" "seed"
  let chat ← IO.ofExcept (IndexedAuthority.chatPath authority "seed")
  let openFailure ← IO.mkRef (none : Option String)
  try
    awaitCondition (do
      if !(← (DB.Segment.manifestPath chat).pathExists) then return false
      try DB.ReadView.withOpen chat fun view => do
        pure ((← DB.counter view.store (← view.get DB.MemoryIndex.populationKey)) == 1 &&
          (← f.queue "seed").isEmpty)
      catch error =>
        openFailure.set (some error.toString)
        pure false) "vertical resumed publication"
  catch error =>
    if let some failure ← openFailure.get then
      IO.eprintln s!"vertical database reopen failed: {failure}"
    throw error
  -- The full matcher is an oracle for this tiny fixture only. Production
  -- retrieval still reads its persistent index and selected evidence.
  let values ← DB.ReadView.withOpen chat fun view => do
    let mut cursor := DB.Cursor.begin (← view.tableRoot DB.RootCatalog.ordered)
    let memo ← IO.mkRef ({} : Std.HashMap String Value)
    let mut values := []
    while !cursor.todo.isEmpty do
      let page ← DB.rows view.store cursor 8
      for ref in page.values do
        values := values ++ [← Storage.GraphCodec.readValue view.store memo (ref.height + 1) ref]
      cursor := page.next
    pure values
  let work := canonicalToolWork {
    name := "read_file", useId := "reuse", input := "{\"path\":\"clock.c\"}", response := ""}
  let graph := WorkGraph.fromValues values
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer graph
  let checked ← SourceVerification.inspectCurrent (f.root / "oracle-source") f.root.toString work
  let verification := checked.bind (·.certificate)
  let policy := SourceBoundary.policy f.root.toString work true verification
  let selection ← IO.ofExcept (Config.resolve (← Config.parseFile f.config) "work")
  let some discovery := Matcher.discoverIn? LogicalText.logicalNormalizer (.text work)
      values [] graph corpus work none {} true true policy |
    throw (IO.userError "vertical full matcher found no saved Work")
  let expected := renderAutomatic [] selection.handoffChars work [] true true discovery
  let actual ← IndexedHandoff.automatic (comparisons := {directory := f.root / "comparisons"})
    selection f.root.toString work [] true none true [] (verification := verification)
  require (actual.isSome && toJson actual == toJson expected)
    "vertical storage changed the complete handoff compared with the full matcher"
  f.start "reader"
  let request := [("tool_name", Json.str "read_file"), ("tool_use_id", .str "reuse"),
    ("tool_input", Json.mkObj [("path", .str "clock.c")])]
  let began ← IO.monoMsNow
  let handoff ← f.hook "PreToolUse" "reader" request
  let elapsed := (← IO.monoMsNow) - began
  require (handoff.compress.contains marker &&
    (handoff.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" == .str "deny")
    "vertical actual hook did not deliver the verified saved result"
  let state ← IO.ofExcept (fromJson? (← readObject (f.files "reader" / "state.json")) :
    Except String ThreadState)
  require (state.lastHandoff.contains marker && state.deliveredGraphs.any (·.startsWith "g:"))
    "vertical delivery was not acknowledged"
  let _ ← f.hook "PostCompact" "reader"
  let restored ← f.hook "PreToolUse" "reader" request
  require (restored.compress.contains marker) "vertical compaction lost the saved result"
  IO.FS.writeFile (f.root / "clock.c") "VERTICAL_CLOCK_LIMIT_20"
  f.start "changed"
  let stale ← f.hook "PreToolUse" "changed" request
  require (stale.compress.contains marker &&
    (stale.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" != .str "deny")
    "vertical source change either lost history or reused it as current evidence"
  let entered ← IO.mkRef false
  let release ← IO.mkRef false
  let heldReader ← IO.asTask (DB.ReadView.withOpen chat fun view => do
    let _ ← DB.counter view.store (← view.get DB.MemoryIndex.populationKey)
    entered.set true
    awaitCondition release.get "held vertical read view release")
  awaitCondition entered.get "held vertical read view acquisition"
  -- The hook manager releases the single-chat writer after its request, but
  -- may still be finishing bounded maintenance when the hook reply arrives.
  -- Contention is a scheduling outcome, so acquire this inspection writer by
  -- retrying the non-waiting API rather than turning that valid overlap into a
  -- test failure.
  let blocked ← IO.mkRef false
  awaitCondition (DB.Database.withOpenOr chat (pure false) fun db => do
    for _ in [:256] do
      let result ← db.maintain 128 16
      if result.deferred && (← db.session.writer.manifest.get).externalRetirement then
        blocked.set true
        break
    pure true) "vertical maintenance writer acquisition"
  require (← blocked.get)
    "run retirement deleted files protected by a held historical read view"
  release.set true
  let _ ← IO.wait heldReader
  awaitCondition (do
    try
      DB.Database.withOpenOr chat (pure false) fun db => do
        let _ ← db.maintain 128 16
        let catalog ← db.session.catalog.get
        pure (catalog.retired.isEmpty && !(← db.session.writer.manifest.get).externalRetirement)
    catch _ => pure false) "vertical retired run reclamation"
  DB.ReadView.withOpen chat fun view => do
    require ((← DB.counter view.store (← view.get DB.MemoryIndex.populationKey)) == 1)
      "run reclamation changed the published logical database"
  require (!(← (DB.Packed.objectStageDirectory chat).pathExists))
    "successful vertical publications retained object-stage recovery markers"
  let manifest ← DB.Segment.readManifest chat
  let profile ← storageWriteProfile chat
  require (profile.catalogCopies ≤ 64 && profile.catalogBytes ≤ 224 * 1024)
    "vertical object catalog regressed to per-retirement or full-descriptor rewrites"
  require (manifest.written ≤ 384 * 1024 && profile.runBytes ≤ 512 * 1024)
    "vertical storage exceeded its segment or immutable-run write budget"
  IO.println s!"PASS storage vertical: real capture -> stopped manager -> resumed indexed publication -> full-Matcher identical handoff -> cross-chat hook -> acknowledgement -> compaction -> changed-source advisory; {elapsed} ms reuse, {manifest.written} segment bytes (metadata excluded), format={manifest.format}"

def authorityRouteTest (f : Fixture) : IO Unit := do
  let authority := f.root / "route-authority"
  let session := "route-test-session"
  let manifest ← IndexedAuthority.create authority
  let owner ← IndexedAuthority.withChat authority session fun db => do
    let store := db.objects.store
    let work ← DB.putBytes store "alpha beta".toUTF8
    let body ← DB.putBytes store "indexed route result".toUTF8
    let relation ← store.put (.record "authority-route-test-relation" [])
    let document : DB.MemoryIndex.Document := {
      source := ⟨session, f.root.toString, none⟩, work, body, relation }
    let job ← DB.TextIndex.start (DB.Transaction.begin (← db.snapshot)) document
    let owner := job.builder.owner
    let ready ← job.run
    let _ ← ready.builder.tx.commit
    let first ← AuthorityRoute.publish authority session db [owner]
    let replay ← AuthorityRoute.publish authority session db [owner]
    require (first == replay) "route replay changed the published chat generation"
    pure owner
  let chatPath ← IO.ofExcept (IndexedAuthority.chatPath authority session)
  let some chat := chatPath.fileName | throw (IO.userError "missing route test chat key")
  let shard := AuthorityRoute.shardForChat chat
  require (shard < AuthorityRoute.shardCount) "route shard escaped the fixed layout"
  require ((← AuthorityRoute.activeShards authority) == [shard])
    "active route catalog omitted or invented a shard"
  let captureSteps ← IO.mkRef 0
  let captured ← AuthorityRoute.capture [authority] (captureSteps.modify (· + 1))
  require ((← captureSteps.get) == 2 && captured.readers.length == 1)
    "route capture probed fixed inactive partitions instead of the active catalog"
  let routePath := AuthorityRoute.shardDirectory authority shard
  DB.ReadView.withOpen routePath fun view => do
    let some bindingRef ← view.get AuthorityRoute.bindingKey |
      throw (IO.userError "route shard binding was not published")
    let binding ← IO.ofExcept (AuthorityRoute.Binding.decode (← view.store.get bindingRef))
    require (binding.authority == manifest.identity && binding.shard == shard)
      "route shard binding changed authority or partition"
    require ((← DB.counter view.store (← view.get AuthorityRoute.populationKey)) == 1)
      "route replay duplicated population"
    let term ← IO.ofExcept (Storage.bytesReference view.store.blockBytes "alpha".toUTF8)
    require ((← DB.counter view.store (← view.get (DB.MemoryIndex.frequencyKey term))) == 1)
      "route replay duplicated a term frequency"
    let scope := DB.MemoryIndex.workSurfaceTable term
    let root : DB.ShardedOrdered.Root :=
      ⟨← view.tableRoot (DB.ShardedOrdered.shard scope), scope⟩
    let page ← DB.ShardedChatOrder.readPage view.store
      (DB.ShardedChatOrder.Stream.begin (← root.resolve view.store)) 8 64
    let [posting] := page.entries.toList |
      throw (IO.userError "route surface did not nominate exactly one owner")
    require (posting.chat == chat) "route surface changed its exact chat key"
    let route := posting.owner
    let entry ← IO.ofExcept (AuthorityRoute.Owner.decode (← view.store.get route))
    require (entry.chat == chat && entry.owner == owner)
      "route surface nominated another chat or owner"
    let some headRef ← view.get (DB.tableKey AuthorityRoute.chatHeadsTable) >>= fun root =>
        DB.TableRoot.get view.store (DB.TableRoot.fromIndex root) (DB.bits chat.toUTF8) |
      throw (IO.userError "route chat head was not published")
    let head ← IO.ofExcept (AuthorityRoute.ChatHead.decode (← view.store.get headRef))
    require (head.authority == manifest.identity && head.chat == chat)
      "route chat head changed authority or chat"
  let entered ← IO.mkRef false
  let release ← IO.mkRef false
  let held ← IO.asTask (AuthorityRoute.withShard authority manifest.identity shard fun _ => do
    entered.set true
    awaitCondition release.get "authority route writer release")
  awaitCondition entered.get "authority route writer acquisition"
  let began ← IO.monoMsNow
  let busy ← IndexedAuthority.withChat authority session fun db => do
    try
      let _ ← AuthorityRoute.publish authority session db [owner]
      pure false
    catch _ => pure true
  let elapsed := (← IO.monoMsNow) - began
  release.set true
  let _ ← IO.wait held
  require (busy && elapsed < 1000)
    "route shard contention waited in the hook path instead of deferring immediately"
  IO.println s!"PASS authority route: active-only capture, atomic owner/statistics/head publication, idempotent replay, exact Work nomination and non-waiting contention in {elapsed} ms"

def main (args : List String) : IO UInt32 := do
  match args with
  | ["source-priority"] =>
      withFixture fun f => do
        let result ← IO.Process.output {
          cmd := f.helper.toString, args := #["source-priority-case", f.root.toString], env := f.env }
        require (result.exitCode == 0) (result.stdout ++ result.stderr)
        IO.print result.stdout
      pure 0
  | ["source-priority-case", root] =>
      sourcePriorityCase (.mk root)
      pure 0
  | ["search-replies"] =>
      searchReplyTests
      pure 0
  | ["hold-lock", path, marker] =>
      locked (.mk path) do
        IO.FS.writeFile (.mk marker) "ready"
        IO.sleep 60000
      pure 0
  | ["sleep"] => IO.sleep 60000 *> pure 0
  | ["large-capture", bytes] =>
      let some bytes := bytes.toNat? | throw (IO.userError "invalid capture size")
      TestResources.requireFixture bytes
      withFixture (largeCaptureTest bytes)
      pure 0
  | ["capture-compaction", bytes] =>
      let some bytes := bytes.toNat? | throw (IO.userError "invalid capture size")
      TestResources.requireFixture bytes
      withFixture (captureCompactionTest bytes)
      pure 0
  | ["ingress-reuse"] =>
      withFixture ingressReuseTest
      pure 0
  | ["freshness"] =>
      withFixture freshnessHookTest
      pure 0
  | ["lock-free-save"] =>
      withFixture lockFreeSaveTest
      pure 0
  | ["indexed"] =>
      withFixture indexedHookTest
      pure 0
  | ["storage-vertical"] =>
      withFixture storageVerticalTest
      pure 0
  | ["authority-route"] =>
      withFixture authorityRouteTest
      pure 0
  | ["indexed-merge"] =>
      withFixture indexedMergeTest
      pure 0
  | ["reference-first"] =>
      withFixture referenceFirstTest
      pure 0
  | ["inventory"] =>
      withFixture inventoryTest
      pure 0
  | ["worker-shutdown"] =>
      withFixture workerShutdownTest
      withFixture indexedShutdownRecovery
      pure 0
  | ["parent-source"] =>
      withFixture parentDirectoryHookTest
      pure 0
  | ["final-publication"] =>
      withFixture (finalPublicationTest false)
      withFixture (finalPublicationTest true)
      pure 0
  | ["worker-shutdown-case", root] =>
      workerControlCase (.mk root)
      workerShutdownCase (.mk root)
      pure 0
  | ["codex-worker", role, slot] => workerFixture role slot
  | ["admission"] =>
      withFixture supervisorDeathTest
      withFixture registryCheckpointHookTest
      withFixture resourceAdmissionTests
      pure 0
  | ["hold-worker-launch", root, binary, marker] =>
      holdWorkerLaunch (.mk root) (.mk binary) (.mk marker)
      pure 0
  | [] =>
      for test in [firstTests, contentionTests, crashTests, isolationTests, deliveryTests,
        deadlineTest, ingressReuseTest, freshnessHookTest] do withFixture test
      pure 0
  | _ => throw (IO.userError "invalid lifecycle fixture command")

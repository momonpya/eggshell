module
public import Eggshell.Worker
public import Eggshell.PluginHooks
public import Eggshell.DB.Archive
public import Eggshell.DB.IndexedEvidence
public import Eggshell.DB.IndexedWork
public import Eggshell.DB.NativeOrientation
public import Eggshell.DB.IndexedSource
public import Eggshell.DB.NativeSubwork
public import tests.ResourceGuard
import Eggshell.ContractAudit
@[expose] public section
namespace IndexedTurnTests
open Lean Eggshell Eggshell.Plugin Eggshell.Storage

def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def fails (action : IO α) : IO Bool := do
  try let _ ← action; pure false catch _ => pure true

/-- This fixture obtains native orientation from the saved metadata, not
the full reference compiler. Unknown structural equality fails this fixture
explicitly; it is never converted into a false production judgment. -/
def savedNative (store : ObjectStore) (owner : ObjectRef) : IO Bool := do
  let some envelope ← DB.NativeFrame.load store owner | throw (IO.userError "missing saved Outcome")
  let metadataOnly : ObjectStore := {store with get := fun ref => do
    check (ref != envelope.work && ref != envelope.outcome) "orientation opened saved meanings"
    let object ← store.get ref
    match object with
    | .record .. => pure object
    | _ => throw (IO.userError "orientation opened saved payload bytes") }
  (DB.NativeStream.source metadataOnly envelope.observations).fold false fun _ (authority, observation) => do
    check (authority == .exact) "saved Outcome has a non-Exact observation"
    let mut progress ← DB.NativeOrientation.start metadataOnly observation
    repeat
      match progress with
      | .pending cursor => progress := (← DB.NativeOrientation.advance metadataOnly cursor 2).next
      | .complete pair =>
        match DB.NativeOrientation.classify envelope.outcome envelope.work pair with
        | .known true => return .done true
        | .known false => return .yield false
        | .needsEquality .. => throw (IO.userError "fixture requires unresolved reference equality")

def tools : List ToolEvent := (List.range 4).map fun n => {
  name := "read_file", useId := s!"tool-{n}",
  input := (Json.mkObj [("path", .str s!"src/file-{n % 3}.lean")]).compress,
  response := (Json.str s!"Result {n}: 時計\nsource evidence.").compress }

def pending (files : SessionFiles) (target : System.FilePath) : PendingTurn := {
  sessionId := files.directory.fileName.getD "", turnId := "turn", cwd := files.directory.toString,
  prompt := "Compare the recorded source definitions", profile := "work", semanticMatcher := none,
  read := [target.toString], write := some target.toString, handoffChars := 12000,
  projection := .automatic, finalMessage := some "The definitions were compared using the recorded evidence." }

def capture (files : SessionFiles) (tool : ToolEvent) (n : Nat) : IO ToolReceipt := do
  let number := toString n
  let job := String.ofList (List.replicate (32 - number.length) '0') ++ number
  let objects := { (← files.ingressObjects) with directory := (← files.ingressObjects).directory / job }
  let raw := Json.mkObj [
    ("hook_event_name", .str "PostToolUse"), ("session_id", .str (files.directory.fileName.getD "")),
    ("turn_id", .str "turn"), ("tool_name", .str tool.name), ("tool_use_id", .str tool.useId),
    ("tool_input", ← IO.ofExcept (Json.parse tool.input)),
    ("tool_response", ← IO.ofExcept (Json.parse tool.response))]
  let ref ← DB.putBytes objects.store raw.compress.toUTF8
  let index ← JsonFields.scan objects.store ref hookFieldKeys
  storeHookReceipt files tool.useId ⟨ref, job⟩ (some index)

def fixture (name : String) : IO (SessionFiles × PendingTurn) := do
  let files ← sessionFiles name
  let target := files.directory / "memory.db"
  let receipts ← tools.zipIdx |>.mapM fun (tool, n) => capture files tool n
  pure (files, {pending files target with toolReceipts := receipts})

def catalog (db : DB.Database) : IO (List ObjectRef) := do
  let snapshot ← db.snapshot
  let mut cursor ← snapshot.tableCursor DB.RootCatalog.ordered
  let mut found := []
  while !cursor.todo.isEmpty do
    let page ← DB.rows db.objects.store cursor 8
    found := found ++ page.values.toList
    cursor := page.next
  pure found

def expectedRefs (db : DB.Database) (base : PendingTurn) (native : List ToolEvent) : IO (List ObjectRef) := do
  let (values, _) ← IO.ofExcept (compileRoots {base with tools := native, toolReceipts := []}
    base.write.get!)
  let memo ← IO.mkRef ({} : Std.HashMap Value ObjectRef)
  values.mapM (GraphCodec.writeValue db.objects.store memo)

def exactAndReplay : IO Unit := do
  let (files, base) ← fixture "indexed-turn-complete"
  DB.Database.withOpen (.mk base.write.get!) fun db => do
    let result ← IndexedTurn.save db files base base.write.get! .completed
    check ((← catalog db) == (← expectedRefs db base tools))
      "reference turn changed native roots, order, duplicate Work, source or Exact metadata"
    check (result.observations.length == 4 && result.outcome.isSome && result.receipt.isSome)
      "complete turn lost native roots"
    check ((← (← db.snapshot).count DB.MemoryIndex.populationKey) == 5)
      "parent result was not indexed exactly once"
    let head ← db.head
    let original := (← files.ingressObjects).directory
    let unavailable := original.withFileName "capture-unavailable"
    IO.FS.rename original unavailable
    try
      let replay ← IndexedTurn.save db files base base.write.get! .completed
      check (replay.observations == result.observations && (← db.head) == head)
        "replay opened original bodies, changed the head or allocated duplicate ranks"
      -- Model an older native DB: roots/documents exist, this derived index
      -- does not. Replay must repair it without captures or duplicate facts.
      let some parent := result.parent | throw (IO.userError "missing saved parent")
      let header ← DB.NativeChildren.loadHeader db.objects.store parent
      let children ← (DB.NativeStream.source db.objects.store header.children).fold []
        (fun found entry => pure (.yield (entry.2 :: found)))
      let snapshot ← db.snapshot
      let mut old ← (DB.Transaction.begin snapshot).set (DB.NativeChildren.readyKey parent) none
      old ← old.set (DB.NativeAll.resultKey parent) none
      for child in children do
        old ← old.tableSet (DB.NativeChildren.posting child) parent.id none
      let older ← old.commit
      check (← fails (IndexedTurn.save db files base base.write.get! .completed
        (fun _ => pure ()) (fun boundary => do
          if boundary == .ready then throw (IO.userError "derived publication interrupted"))))
        "derived index publication fault was not injected"
      check ((← db.head) == older.head) "failed derived-index repair changed existing roots"
      let repaired ← IndexedTurn.save db files base base.write.get! .completed
      let after ← db.snapshot
      check (repaired.parent == result.parent && repaired.observations == result.observations &&
        (← after.count DB.MemoryIndex.populationKey) == 5 &&
        (← after.get (DB.NativeChildren.readyKey parent)).isSome &&
        (← DB.NativeAll.assessWith db.objects.store after.get after.head.identity parent).accepted == some true)
        "derived-index repair changed saved observations or failed to publish"
    finally IO.FS.rename unavailable original
  IO.println "PASS indexed turn: exact closure/order, replay and interrupted derived-index repair without captures or duplicate facts"

def capturedFinal : IO Unit := do
  let files ← sessionFiles "indexed-turn-captured-final"
  let target := files.directory / "memory.db"
  let base := {pending files target with finalMessage := none}
  writeJson files.pending base
  let message := "FINAL_CAPTURE_時計😀\n" ++ String.ofList (List.replicate 4200 'x')
  let raw := Json.mkObj [
    ("hook_event_name", .str "Stop"), ("session_id", .str base.sessionId),
    ("turn_id", .str base.turnId), ("last_assistant_message", .str message)]
  let job := String.ofList (List.replicate 32 'f')
  let ingress ← files.ingressObjects
  let objects := {ingress with directory := ingress.directory / job}
  let ref ← DB.putBytes objects.store raw.compress.toUTF8
  let (input, index) ← decodeHookInput ingress (.stored ⟨ref, job, objects.directory / "unused"⟩)
  check (!(input.getObjVal? "last_assistant_message").isOk && input.compress.utf8ByteSize < 1024)
    "stored Stop decoder materialized the final answer"
  let (control, retained) ← captureTerminalOwned input (some ⟨ref, job⟩) index
  let some sealed ← readPendingBase? files | throw (IO.userError "captured Stop lost pending metadata")
  check (retained && sealed.closed && sealed.finalMessage.isNone && sealed.finalCapture.isSome &&
    control.compress.utf8ByteSize < 2048 && (toJson sealed).compress.utf8ByteSize < 4096)
    "pre-RPC Stop did not durably seal a body-free final reference"
  let hydrated ← hydrateFinal files sealed
  check (hydrated.finalMessage == some message && hydrated.finalCapture.isNone)
    "legacy final hydration changed decoded text"
  let some captured := sealed.finalCapture | throw (IO.userError "missing final capture")
  check (!(base.sealCaptured {captured with turn := "another-turn"}).isOk)
    "final capture sealed the wrong turn"
  check (← fails (({captured with session := "another-session"} : CapturedFinal).open files base.turnId))
    "final capture opened the wrong session"
  IO.println "captured Stop: input captured and ownership checked"
  (← IO.getStdout).flush
  DB.Database.withOpen target fun db => do
    let started ← IO.monoMsNow
    let result ← IndexedTurn.save db files sealed target.toString .completed
    IO.println s!"captured Stop: native save completed in {(← IO.monoMsNow) - started}ms"
    (← IO.getStdout).flush
    let expected ← expectedRefs db hydrated []
    IO.println "captured Stop: full reference closure compiled"
    (← IO.getStdout).flush
    check (result.outcome.isSome && result.receipt.isSome &&
      (← catalog db) == expected)
      "captured tool-free final changed native closure or root order"
    check ((← (← db.snapshot).count DB.MemoryIndex.populationKey) == 1)
      "captured final was not indexed exactly once"
    let head ← db.head
    let unavailable := objects.directory.withFileName "completed-final-unavailable"
    IO.FS.rename objects.directory unavailable
    try
      let replay ← IndexedTurn.save db files sealed target.toString .completed
      check (replay.outcome == result.outcome && replay.receipt == result.receipt && (← db.head) == head)
        "captured final replay needed source bytes, changed the head or duplicated an outcome"
      let stale ← IndexedTurn.save db files base target.toString .completed
      check (stale.outcome == result.outcome && stale.receipt == result.receipt && (← db.head) == head)
        "an old open turn downgraded a published final to an interruption"
    finally IO.FS.rename unavailable objects.directory
  let witnessPath := finalWitnessPath files base.turnId
  let witnessBytes ← IO.FS.readFile witnessPath
  let pendingBytes ← IO.FS.readFile files.pending
  IO.FS.writeFile witnessPath "{broken"
  check (← fails (readPendingBase? files)) "corrupt completion witness became an open turn"
  check ((← IO.FS.readFile files.pending) == pendingBytes)
    "a corrupt witness quarantined valid pending metadata"
  IO.FS.writeFile witnessPath witnessBytes
  let newer := {base with finalMessage := some "A separately queued newer final answer."}
  recordFinalWitness files newer
  let preserved ← reconcileFinal files newer
  check (preserved.finalMessage == newer.finalMessage && preserved.finalCapture.isNone && preserved.closed)
    "an older completion witness replaced an already present answer"
  check ((← IO.FS.readFile witnessPath) == witnessBytes) "later final mutated the first completion witness"
  IO.println "PASS captured Stop: pre-RPC durable body-free metadata, session/turn ownership, exact native/legacy closure and replay without input"

def checkpointAndInterrupt : IO Unit := do
  let (files, base) ← fixture "indexed-turn-open"
  let frozen := {base with finalMessage := none, toolReceipts := base.toolReceipts.take 2}
  let some later := tools[2]? | throw (IO.userError "missing fixture tool")
  recordTool files base.turnId later
  DB.Database.withOpen (.mk base.write.get!) fun db => do
    let saved ← IndexedTurn.save db files frozen base.write.get! .checkpoint
    check (saved.observations.length == 2 && saved.outcome.isNone && saved.receipt.isNone)
      "checkpoint used a later journal or invented a final result"
    let values ← IO.ofExcept (stagedGraphValues {frozen with tools := tools.take 2, toolReceipts := []})
    let memo ← IO.mkRef ({} : Std.HashMap Value ObjectRef)
    let expected ← values.mapM (GraphCodec.writeValue db.objects.store memo)
    check ((← catalog db) == expected) "checkpoint native graph differs"
    let finalTurn := {frozen with toolReceipts := base.toolReceipts}
    let _ ← IndexedTurn.save db files finalTurn base.write.get! .completed
    let plan := ObservationJournal.plan finalTurn (← ObservationJournal.read files base.turnId true)
    let native ← plan.sources.mapM (·.load files)
    check ((← catalog db) == (expected ++ (← expectedRefs db finalTurn native)).eraseDups)
      "interrupted promotion lost observed roots or changed journal overlay ordering"
  let emptyFiles ← sessionFiles "indexed-turn-empty"
  let empty := {pending emptyFiles (emptyFiles.directory / "empty.db") with finalMessage := none}
  DB.Database.withOpen (.mk empty.write.get!) fun db => do
    let before ← db.head
    let saved ← IndexedTurn.save db emptyFiles empty empty.write.get! .completed
    check (saved.observations.isEmpty && saved.receipt.isNone && (← db.head) == before)
      "empty interruption published invented work"
    let finalOnly := {empty with finalMessage := some "No tools were needed."}
    let _ ← IndexedTurn.save db emptyFiles finalOnly empty.write.get! .completed
    check ((← catalog db) == (← expectedRefs db finalOnly [])) "tool-free completion changed meaning"
  IO.println "PASS indexed turn: frozen checkpoint, journal overlay, interrupted and tool-free closure"

def publicationFaults : IO Unit := do
  let (files, base) ← fixture "indexed-turn-fault"
  DB.Database.withOpen (.mk base.write.get!) fun db => do
    check (← fails (IndexedTurn.save db files base base.write.get! .completed
      (fun _ => pure ()) (fun boundary => do if boundary == .ready then throw (IO.userError "before publish"))))
      "publication fault was not injected"
    check ((← catalog db).length == 4) "failed parent publication exposed partial closure"
    check (← fails (IndexedTurn.save db files base base.write.get! .completed
      (fun _ => pure ()) (fun boundary => do if boundary == .published then throw (IO.userError "after publish"))))
      "post-publication fault was not injected"
    check ((← catalog db).length == 6) "committed parent was lost after publication fault"
    let _ ← IndexedTurn.save db files base base.write.get! .completed
    check ((← catalog db) == (← expectedRefs db base tools)) "recovery duplicated or lost closure roots"
    check ((← (← db.snapshot).count DB.MemoryIndex.populationKey) == 5)
      "fault recovery double-counted indexed terms/population"
  IO.println "PASS indexed turn: faults before/after parent publication, exact recovery and no double counting"

def revokedBeforeClose : IO Unit := do
  let (files, base) ← fixture "indexed-turn-revocation"
  DB.Database.withOpen (.mk base.write.get!) fun db => do
    let source : DB.MemoryIndex.Source := ⟨base.sessionId, base.cwd, none⟩
    let some first := base.toolReceipts[0]? | throw (IO.userError "missing fixture receipt")
    let binding := IndexedObservation.receiptBinding first
      base.sessionId base.turnId base.cwd source
    let revoked ← IO.mkRef false
    check (← fails (IndexedTurn.save db files base base.write.get! .completed fun boundary => do
      if boundary == .parent && !(← revoked.get) then
        let snapshot ← db.snapshot
        let some ref ← snapshot.tableGet "native-receipts" binding | throw (IO.userError "missing receipt")
        let .record _ [document, _] ← db.objects.store.get ref | throw (IO.userError "bad receipt")
        let tx ← DB.MemoryIndex.retract (DB.Transaction.begin snapshot) document
        let _ ← tx.commit
        revoked.set true)) "revocation during closure was ignored"
    check (← revoked.get) "revocation boundary was not reached"
    check ((← catalog db).length == 6) "revocation published a final receipt"
    check (← fails (IndexedTurn.save db files base base.write.get! .completed))
      "replay resurrected a retracted observation"
  IO.println "PASS indexed turn: concurrent retraction rejects closure and replay cannot resurrect facts"

def workerSave (files : SessionFiles) (base : PendingTurn) : IO Json := do
  let queue := files.directory / "deferred" / "turn.json"
  writeJson queue base
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString,
    args := #["codex-worker", "save"], stdin := .piped, stdout := .piped, stderr := .inherit }
  try
    child.stdin.putStr ((Json.mkObj [("session", .str base.sessionId), ("path", .str queue.toString)]).compress ++ "\n")
    child.stdin.flush
    let line ← child.stdout.getLine
    IO.ofExcept (Json.parse line)
  finally
    try child.kill catch _ => pure ()
    let _ ← child.wait
    pure ()

/-- The production save worker must publish one small, monotone routing marker
after the chat-local database commit. Replays do not manufacture a new state,
older delivery cannot roll the marker back, and an equal-generation fork is
rejected rather than selected by arrival order. -/
def headNotice : IO Unit := do
  let files ← sessionFiles "indexed-head-notice"
  let authority := files.directory / "memory.eggdb"
  let manifest ← IndexedAuthority.create authority
  let first := {pending files authority with
    turnId := "head-turn-1"
    finalMessage := some "The first native result is durable."}
  let response ← workerSave files first
  check (!(response.getObjVal? "error").isOk) "save worker did not publish the first native head"
  let chatPath ← IO.ofExcept (IndexedAuthority.chatPath authority first.sessionId)
  let some chat := chatPath.fileName | throw (IO.userError "chat path has no key")
  let some notice ← IndexedAuthority.readHead? authority chat |
    throw (IO.userError "save worker did not publish a chat head notice")
  let firstHead ← IndexedAuthority.withChat authority first.sessionId (·.head)
  check (notice.authority == manifest.identity && notice.chat == chat &&
    notice.database == firstHead.identity && notice.generation == firstHead.generation &&
    notice.root == firstHead.root)
    "published head notice differs from the committed chat database"
  let replay ← IndexedAuthority.recordHead authority first.sessionId firstHead
  check (replay == notice && (← IndexedAuthority.readHead? authority chat) == some notice)
    "unchanged head replay changed its routing marker"
  let replica := files.directory / "imported-chat.db"
  DB.ReadView.withOpen chatPath fun source => DB.Archive.publishView source replica
  DB.ReadView.withOpen replica fun imported =>
    check (imported.head == firstHead) "initial native archive changed the database head"
  check (notice.generation > 0) "first saved result did not advance the database generation"
  let older := {notice with generation := notice.generation - 1}
  check (match notice.select older with
    | .ok selected => selected == notice
    | .error _ => false) "late older notice rolled the chat back"
  let fork := {notice with root := none}
  check (fork != notice && match notice.select fork with
    | .ok _ => false
    | .error _ => true)
    "equal-generation fork was silently selected"
  let second := {first with
    turnId := "head-turn-2"
    finalMessage := some "The second native result advances the same chat."}
  let response ← workerSave files second
  check (!(response.getObjVal? "error").isOk) "save worker did not publish the second native head"
  let some advanced ← IndexedAuthority.readHead? authority chat |
    throw (IO.userError "advanced chat head notice disappeared")
  let secondHead ← IndexedAuthority.withChat authority second.sessionId (·.head)
  check (advanced.generation > notice.generation && advanced.generation == secondHead.generation &&
    advanced.root == secondHead.root && advanced.database == notice.database)
    "later native save did not advance the same database marker"
  DB.ReadView.withOpen chatPath fun source =>
    DB.Database.withOpen replica fun imported => do
      let copied ← DB.Archive.advanceCopy source imported
      check (copied == source.head) "incremental native archive did not publish the source head"
      let late ← DB.Archive.advanceCopy {source with head := firstHead} imported
      check (late == copied) "late native archive delivery rolled the replica back"
  DB.ReadView.withOpen chatPath fun source =>
    DB.ReadView.withOpen replica fun imported => do
      check (imported.head == source.head) "imported native database head differs after reopen"
      for ref in source.head.root do
        check ((← imported.store.get ref) == (← source.store.get ref))
          "imported native Merkle root changed immutable content"
  IO.println "PASS authority head: native save publication, idempotent replay, rollback rejection and fork rejection"

def workerFinalRecovery : IO Unit := do
  let files ← sessionFiles "indexed-final-worker-recovery"
  let authority := files.directory / "memory.eggdb"
  let _ ← IndexedAuthority.create authority
  let before := {pending files authority with finalMessage := none}
  writeJson files.pending before
  let finished := {before with finalMessage := some "A durable final survived the client publication gap."}
  check (!(← (finalWitnessPath files before.turnId).pathExists)) "recovery fixture already has a witness"
  -- workerSave writes only the immutable queued payload before launching the
  -- real save process: the durable state of a crash before witness publication.
  let response ← workerSave files finished
  check (!(response.getObjVal? "error").isOk) "save worker did not recover the queued final"
  let some recovered ← readPendingBase? files | throw (IO.userError "recovered pending turn disappeared")
  check (recovered.closed && recovered.finalMessage == finished.finalMessage)
    "save worker did not reconstruct the missing completion witness"
  let previous ← IndexedAuthority.withChat authority before.sessionId fun db => do
    check ((← catalog db) == (← expectedRefs db finished [])) "recovered worker final changed its graph"
    db.head
  let stale ← workerSave files before
  check (!(stale.getObjVal? "error").isOk) "stale queued turn could not observe recovered completion"
  IndexedAuthority.withChat authority before.sessionId fun db => do
    check ((← db.head) == previous && (← (← db.snapshot).count DB.MemoryIndex.populationKey) == 1)
      "stale queue after client-publication recovery created an interrupted or duplicate result"
  IO.println "PASS final publication recovery: real save worker rebuilds a missing witness from its durable queue and rejects stale-state downgrade"

def killedTurn : IO Unit := do
  let (files, base) ← fixture "indexed-turn-killed"
  writeJson files.pending base
  let marker := files.directory / "ready"
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString, args := #["kill-child", base.sessionId, marker.toString],
    stdin := .null, stdout := .null, stderr := .inherit }
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:3000] do
      if ← marker.pathExists then ready := true; break
      if (← child.tryWait).isSome then reaped.set true; break
      IO.sleep 10
    check ready "save child did not publish its partial turn"
    let killed ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (killed.exitCode == 0) "could not kill owned save child"
    let _ ← child.wait
    reaped.set true
  finally
    unless ← reaped.get do
      try child.kill catch _ => pure ()
      let _ ← child.wait
      pure ()
  DB.Database.withOpen (.mk base.write.get!) fun db => do
    check ((← catalog db).length == 2) "killed save lost completed observations or closed early"
    for n in [0, 1] do
      let job := String.ofList (List.replicate 31 '0') ++ toString n
      IO.FS.removeDirAll ((← files.ingressObjects).directory / job)
    let _ ← IndexedTurn.save db files base base.write.get! .completed
    check ((← catalog db) == (← expectedRefs db base tools))
      "restart needed saved capture bytes or changed native root order"
  IO.println "PASS indexed turn: actual SIGKILL, partial roots durable, restart without saved capture bodies"

def searchWorker (request : Worker.Search) : IO (Option Handoff) := do
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString, args := #["codex-worker", "search"],
    stdin := .piped, stdout := .piped, stderr := .inherit }
  try
    child.stdin.putStr ((toJson request).compress ++ "\n")
    child.stdin.flush
    let json ← IO.ofExcept (Json.parse (← child.stdout.getLine))
    if let .ok message := json.getObjValAs? String "error" then throw (IO.userError message)
    IO.ofExcept (fromJson? json)
  finally
    try child.kill catch _ => pure ()
    let _ ← child.wait
    pure ()

def isolatedWorkers (root : System.FilePath) : IO Unit := do
  let authority := root / "team.eggdb"
  let original ← IndexedAuthority.create authority
  check ((← IndexedAuthority.create authority).identity == original.identity)
    "authority initialization changed identity"
  let first ← sessionFiles "indexed-worker-0"
  IndexedAuthority.withChat authority "indexed-worker-0" fun busy => do
    -- Hold one chat's actual physical writer guard while three other chats save.
    busy.session.check
    try
      for n in [1, 2, 3] do
        let files ← sessionFiles s!"indexed-worker-{n}"
        let base := {pending files authority with tools := tools.take 1}
        let response ← workerSave files base
        let keys ← IO.ofExcept (fromJson? response : Except String (List String))
        check (keys.length == 2 && keys.all (·.startsWith "n:"))
          "real save worker did not select the indexed reference route"
        check (!(← (files.directory / "deferred/turn.json").pathExists))
          "successful DB save did not acknowledge its queue entry"
        IndexedAuthority.withChat authority base.sessionId fun db => do
          check ((← catalog db) == (← expectedRefs db base (tools.take 1)))
            "another chat's writer changed this chat's graph"
          let snapshot ← db.snapshot
          let page ← DB.rows db.objects.store (← snapshot.tableCursor "owners") 8
          let query := Matcher.compile LogicalText.logicalNormalizer "時計 evidence"
          let weights := query.logical.units.map (fun _ => 1)
          let (values, _) ← IO.ofExcept (compileRoots base base.write.get!)
          let graph := WorkGraph.fromValues values
          let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer graph
          let quotient : Eggshell.Quotient := ⟨[], {}, RepresentativeIndex.empty_sound⟩
          let mut checked := false
          for owner in page.values do
            let frame ← DB.MemoryIndex.readDocumentFrame db.objects.store owner
            let some firstRoot := (← catalog db).head? | throw (IO.userError "missing native root")
            if frame.relation != firstRoot then continue
            let actual ← DB.IndexedEvidence.read snapshot owner query weights true 256
            let some tool := tools.head? | throw (IO.userError "missing reference tool")
            let expected := Matcher.contextFromText LogicalText.logicalNormalizer query weights tool.response true
            match actual, expected with
            | .complete (some actual), some expected =>
              check (actual.hasWeightedEvidence == expected.hasWeightedEvidence &&
                actual.outcomeFragment == expected.outcomeFragment &&
                actual.alreadyVisible == expected.alreadyVisible)
                "real save worker's indexed evidence differs from full-source Matcher"
              checked := true
            | _, _ => throw (IO.userError "real save worker did not produce indexed evidence")
            let currentText := canonicalToolWork tool
            let current := Value.text currentText
            let some candidate := corpus.candidates.find? (fun item => item.edge.work == current) |
              throw (IO.userError "missing saved candidate in the production reference")
            let native ← savedNative db.objects.store frame.relation
            check (native && native == candidate.native) "saved native orientation differs from the reference"
            let some storedText := String.fromUTF8? (← DB.readRange db.objects.store frame.work 0 frame.work.bytes) |
              throw (IO.userError "invalid saved Work text")
            let subject := Matcher.WorkSubject.compile LogicalText.logicalNormalizer storedText native
            let sourceStore : ObjectStore := {db.objects.store with get := fun ref => do
              check (ref != frame.work && ref != frame.body) "native source policy opened the saved Work/Outcome"
              db.objects.store.get ref }
            let getSourceKey := fun key => DB.get sourceStore snapshot.head.root (DB.bits key.toUTF8)
            let sourceOwner ← DB.NativeSource.openOwnerWith snapshot.head sourceStore getSourceKey owner
            let request : DB.NativeSource.Request := ⟨storedText, base.cwd, currentText, none⟩
            let mut sourceCursor := sourceOwner.start request
            let mut source : Option DB.NativeSource.Assessment := none
            while source.isNone do
              match ← DB.NativeSource.sourcePageWith snapshot.head sourceStore sourceOwner request 4096 1 sourceCursor with
              | .pending next => sourceCursor := next
              | .complete assessment => source := some assessment
              | .blocked .. => throw (IO.userError "small saved source assessment is unresolved")
            let some assessed := source | throw (IO.userError "missing saved source policy")
            let policy := SourceBoundary.policy base.cwd currentText true none
            check (assessed.accepts == policy.accepts candidate.edge &&
              assessed.certifies == policy.certifies candidate.edge)
              "saved native metadata differs from the production source policy"
            let environment := corpus.environment quotient
            -- This fixture has native, non-aliased Work and accepted parent
            -- Alls. Obtain its positive child witness from the saved DB, not
            -- from corpus.environment. Absence would be unresolved here, not
            -- a general negative judgment about all possible Union aliases.
            let some nativeFrame ← DB.NativeFrame.load sourceStore frame.relation |
              throw (IO.userError "missing native Work reference")
            let mut childLookup ← DB.NativeSubwork.startWith snapshot.head getSourceKey nativeFrame.work
            let mut indexedSubwork := false
            while !childLookup.lookup.cursor.todo.isEmpty && !indexedSubwork do
              let page ← DB.NativeSubwork.pageWith snapshot.head sourceStore getSourceKey childLookup 2
              check (!page.unresolved) "saved parent has no established All validity"
              childLookup := page.next
              indexedSubwork := !page.supports.isEmpty
            check (indexedSubwork && indexedSubwork == environment.isSubwork candidate.edge.work)
              "saved child witness differs from full-graph subwork membership"
            let resolved ← DB.IndexedWork.evaluateResolved snapshot owner (fun a b => pure (quotient.toEquality.same a b))
              indexedSubwork subject current currentText
              (some "時計 evidence") true false 256
            let reference := Matcher.matchCandidatesIn LogicalText.logicalNormalizer quotient environment
              [candidate] current currentText (some "時計 evidence") {} true
            let resolved := {resolved with hits := DB.IndexedSource.apply assessed resolved.hits}
            let reference := policy.apply reference
            check (!resolved.hits.isEmpty && resolved.hits.length == reference.length)
              "real save worker's complete indexed matching lost Work"
            for (actual, expected) in resolved.hits.zip reference do
              check (decide (actual.aligned.work = expected.work) && actual.aligned.retrieved == expected.retrieved)
                "real save worker's indexed matching changed Work alignment"
              match actual.context with
              | .overBudget => throw (IO.userError "reverse matching required a whole source projection")
              | .complete context =>
                check (decide (context = expected.context) &&
                  context.any (fun alignment => alignment.alreadyVisible && alignment.hasWeightedEvidence))
                  "real save worker's reverse fallback differs from the full-source Matcher"
          check checked "real save worker had no queryable tool observation"
    finally busy.session.check
  let firstBase := {pending first authority with tools := tools.take 1}
  let response ← workerSave first firstBase
  check ((fromJson? response : Except String (List String)).isOk) "first chat could not save after contention"
  let _ ← sessionFiles "indexed-search-reader"
  let some queryTool := tools.head? | throw (IO.userError "missing query tool")
  let query := canonicalToolWork queryTool
  let request : Worker.Search := {
    pending := {firstBase with
      sessionId := "indexed-search-reader"
      tools := []
      toolReceipts := []
      finalMessage := none}
    state := {profile := "work"}
    work := query
    enforce := true }
  let mut allValues := []
  for n in [0, 1, 2, 3] do
    let files ← sessionFiles s!"indexed-worker-{n}"
    let base := {pending files authority with tools := tools.take 1}
    let (values, _) ← IO.ofExcept (compileRoots base authority.toString)
    allValues := allValues ++ values
  let graph := WorkGraph.fromValues allValues
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer graph
  let policy := SourceBoundary.policy firstBase.cwd query true none
  let some discovery := Matcher.discoverIn? LogicalText.logicalNormalizer (.text query)
      allValues [] graph corpus query none {} true true policy |
    throw (IO.userError "four-chat reference discovery failed")
  let expected := renderAutomatic [] request.pending.handoffChars query [] true true discovery
  let actual ← searchWorker request
  check (toJson actual == toJson expected && actual.any (·.advisory > 0))
    "real indexed search worker changed four-chat corpus statistics, source admission or handoff"
  check (!(← (authority / "pages.db").pathExists)) "shared authority created a cross-chat writer database"
  check ((← IO.ofExcept (IndexedAuthority.chatPath authority "Case")) !=
    (← IO.ofExcept (IndexedAuthority.chatPath authority "case")))
    "case-insensitive filesystem aliases chat identities"
  let foreign := root / "foreign.eggdb"
  let _ ← IndexedAuthority.create foreign
  let source ← IO.ofExcept (IndexedAuthority.chatPath authority firstBase.sessionId)
  let destination ← IO.ofExcept (IndexedAuthority.chatPath foreign firstBase.sessionId)
  DB.Database.withOpen source fun db => do DB.Archive.backup (← db.snapshot) destination
  check (← fails (IndexedAuthority.withChat foreign firstBase.sessionId (fun _ => pure ())))
    "a foreign authority adopted the copied chat database"
  let occupied := root / "unrelated-directory"
  FileSystem.durableDirectory occupied
  IO.FS.writeFile (occupied / "user-file") "keep"
  check (← fails (IndexedAuthority.create occupied)) "authority creation adopted unrelated files"
  check ((← IO.FS.readFile (occupied / "user-file")) == "keep") "initialization changed an unrelated file"
  let bad := root / "invalid.eggdb"
  FileSystem.durableDirectory bad
  IO.FS.writeFile (IndexedAuthority.manifestPath bad) "{}"
  let invalid := {firstBase with write := some bad.toString}
  let response ← workerSave first invalid
  check ((response.getObjVal? "error").isOk && (← (first.directory / "deferred/turn.json").pathExists))
    "invalid DB authority was adopted or its pending work was discarded"
  IO.println "PASS indexed turn: real save worker, four independent chat DBs, held-writer isolation and queue retention"

end IndexedTurnTests

def main (args : List String) : IO UInt32 := do
  if let ["codex-worker", role] := args then return ← Eggshell.Plugin.Worker.run role
  if let ["codex-worker", role, slot] := args then
    let some slot := slot.toNat? | throw (IO.userError "invalid worker slot")
    return ← Eggshell.Plugin.Worker.run role (some slot)
  Eggshell.TestResources.requireFixture 32768 256
  if let ["kill-child", session, marker] := args then
    let files ← Eggshell.Plugin.sessionFiles session
    let some base ← (Eggshell.Plugin.readJson? files.pending Eggshell.Plugin.pendingJsonDefaults :
        IO (Option Eggshell.Plugin.PendingTurn)) | throw (IO.userError "missing child pending turn")
    let count ← IO.mkRef 0
    Eggshell.DB.Database.withOpen (.mk base.write.get!) fun db => do
      let _ ← Eggshell.Plugin.IndexedTurn.save db files base base.write.get! .completed fun event => do
        if event == .observation then
          count.modify (· + 1)
          if (← count.get) == 2 then
            Eggshell.FileSystem.atomicBytes (.mk marker) "published".toUTF8
            repeat IO.sleep 100
      pure ()
    return 0
  let some raw ← IO.getEnv "EGGSHELL_DATA_ROOT" | throw (IO.userError "isolated data root required")
  let root := System.FilePath.mk raw
  unless root.isAbsolute && raw.contains "indexed-turn-test" do throw (IO.userError "indexed-turn-test root required")
  let cases ← match args with
    | ["head-notice"] => pure [IndexedTurnTests.headNotice]
    | ["captured-final"] => pure [IndexedTurnTests.capturedFinal, IndexedTurnTests.workerFinalRecovery]
    | [] => pure [IndexedTurnTests.exactAndReplay, IndexedTurnTests.capturedFinal, IndexedTurnTests.workerFinalRecovery,
        IndexedTurnTests.checkpointAndInterrupt, IndexedTurnTests.publicationFaults,
        IndexedTurnTests.revokedBeforeClose, IndexedTurnTests.killedTurn,
        IndexedTurnTests.isolatedWorkers root]
    | _ => throw (IO.userError "unknown indexed-turn test mode")
  -- Cases own disjoint fixtures. Release each successful case before starting
  -- the next, so physical storage does not accumulate across the suite.
  -- A failed case remains available for diagnosis.
  for test in cases do
    Eggshell.FileSystem.durableDirectory root
    test
    (← IO.getStdout).flush
    IO.FS.removeDirAll root
  pure 0

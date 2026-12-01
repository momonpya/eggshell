module

/- The executable test gate compiles every public law as well as the runtime.
   A successful product-only build must not silently omit proof regressions. -/
public import Eggshell

@[expose] public section

open Lean Eggshell Eggshell.Plugin

def check (condition : Bool) (message : String) : IO Unit :=
  if condition then pure () else throw (IO.userError message)

def accessMode (path : System.FilePath) : IO String := do
  let bsd ← IO.Process.output { cmd := "stat", args := #["-f", "%Lp", path.toString] }
  if bsd.exitCode == 0 then pure bsd.stdout.trimAscii.copy
  else
    let gnu ← IO.Process.output { cmd := "stat", args := #["-c", "%a", path.toString] }
    if gnu.exitCode == 0 then pure gnu.stdout.trimAscii.copy
    else throw (IO.userError s!"cannot inspect access mode for {path}")

def testRoot : System.FilePath := ".lake" / "eggshell-tests"
def testEgg : System.FilePath := testRoot / "work.egg"
def operationBoundaryEgg : System.FilePath := testRoot / "operation-boundary.egg"
def concurrentEgg : System.FilePath := testRoot / "concurrent.egg"
def unionEgg : System.FilePath := testRoot / "union.egg"
def semanticEgg : System.FilePath := testRoot / "semantic.egg"
def naturalLanguageEgg : System.FilePath := testRoot / "natural-language.egg"
def dagEgg : System.FilePath := testRoot / "dag.egg"
def transportEgg : System.FilePath := testRoot / "transport.egg"

def hookTestRoot : IO System.FilePath := do
  pure (((← IO.currentDir) / testRoot / "hook-e2e").normalize)

def prepareTestProject (root : System.FilePath) : IO Unit := do
  if ← root.pathExists then IO.FS.removeDirAll root
  IO.FS.createDirAll root
  IO.FS.writeFile (root / ".eggshell.toml") r#"default = "work"

[eggs]
project = "work.egg"

[profiles.work]
read = ["project"]
write = "project"
"#

def clean : IO Unit := do
  if ← testRoot.pathExists then IO.FS.removeDirAll testRoot
  IO.FS.createDirAll testRoot

def testProjectInit : IO Unit := do
  let root := testRoot / "project-init"
  if ← root.pathExists then IO.FS.removeDirAll root
  IO.FS.createDirAll root
  let message ← Install.initProject root
  check (message.contains ".eggshell.toml")
    "project initialization did not report its config"
  let config := root / ".eggshell.toml"
  let ignore := root / ".eggs" / ".gitignore"
  check ((← IO.FS.readFile config) = Install.projectConfig)
    "project initialization changed the canonical config"
  check ((← IO.FS.readFile ignore) = "*\n!.gitignore\n")
    "project authority is not ignored by default"
  let parsed ← Config.parseFile config
  let work ← IO.ofExcept (Config.resolve parsed "work")
  check (work.read.length = 1 && work.write.isSome)
    "initialized work profile is not a single writable authority"
  try
    let _ ← Install.initProject root
    throw (IO.userError "project initialization overwrote an existing config")
  catch error =>
    check (toString error |>.contains "already exists")
      "repeated project initialization failed for the wrong reason"
  IO.println "PASS project init creates one ignored local authority"

def testRecoveryPolicy : IO Unit := do
  let state : ThreadState := { profile := "work" }
  check state.retryAutomatically
    "automatic limit recovery is not the thread default"
  for attempt in [0, 1, 2, 20] do
    match Recovery.plan true .usageLimit attempt with
    | .after delay =>
        check (delay > 0) "a limit retry had no backoff"
    | .stop => throw (IO.userError "automatic limit recovery exhausted")
  check (Recovery.plan false .usageLimit 0 = .stop)
    "disabled recovery still retried a limit"
  check (Recovery.plan true .terminal 0 = .stop)
    "a terminal failure became retryable"
  let notification ← IO.ofExcept <| Lean.Json.parse
    r#"{"method":"turn/completed","params":{"threadId":"session","turn":{"id":"turn","items":[],"status":"failed","error":{"message":"limit","codexErrorInfo":"usageLimitExceeded"}}}}"#
  check (Recovery.failedTurn? notification = some {
      threadId := "session", turnId := "turn", kind := .usageLimit })
    "App Server usage limit was not classified for recovery"
  check (Recovery.base64 "hello".toUTF8 = "aGVsbG8=")
    "WebSocket key base64 encoding is invalid"
  let continued := Recovery.continuationPrompt "元の要求"
  check (Recovery.originalPrompt continued = "元の要求")
    "recovery did not preserve the original request"
  check (Recovery.originalPrompt
      (Recovery.continuationPrompt (Recovery.originalPrompt continued)) = "元の要求")
    "repeated recovery nested its continuation prompt"
  let continuationPending : PendingTurn := {
    sessionId := "session"
    turnId := "root-turn"
    cwd := "."
    prompt := "元の要求"
    profile := "work"
    semanticMatcher := none
    read := []
    write := none
    handoffChars := 4096
    projection := .automatic
  }
  let continuationTicket := Recovery.makeTicket "session" "root-turn"
    .usageLimit 0 0 0 .submitting
  check (continuationTicket.acceptsContinuation continuationPending continued)
    "a correlated recovery envelope was not accepted"
  check (!({ continuationTicket with phase := .waiting }).acceptsContinuation
      continuationPending continued)
    "a merely similar user prompt inherited a waiting retry lease"
  check ((Recovery.parseEndpoint "ws://127.0.0.1:4500").isOk)
    "loopback App Server endpoint was rejected"
  check (match Recovery.parseEndpoint "ws://example.com:4500" with
    | .error _ => true
    | .ok _ => false)
    "recovery accepted a non-loopback App Server"
  let activeResponse ← IO.ofExcept <| Lean.Json.parse
    r#"{"result":{"thread":{"id":"thread-123","status":{"type":"active"}},"initialTurnsPage":{"data":[]}}}"#
  check ((← IO.ofExcept (Recovery.resumeSnapshot activeResponse "thread-123")).active)
    "reconnect did not detect an already-running Codex turn"
  check (!Recovery.ownerLeaseFresh 20000 {
      owner := some "stale-owner", ownerStartedAt := some 0 })
    "an expired observer startup lease remained authoritative"
  check (match Recovery.resumeSnapshot activeResponse "another-thread" with
    | .error _ => true
    | .ok _ => false)
    "reconnect accepted the wrong App Server thread"
  let systemErrorResponse ← IO.ofExcept <| Lean.Json.parse
    r#"{"result":{"thread":{"id":"thread-123","status":{"type":"systemError"}},"initialTurnsPage":{"data":[]}}}"#
  check (match Recovery.resumeSnapshot systemErrorResponse "thread-123" with
    | .error _ => true
    | .ok _ => false)
    "reconnect replayed work into a non-runnable App Server thread"
  let boundedResponse ← IO.ofExcept <| Lean.Json.parse
    r#"{"result":{"thread":{"id":"thread-123","status":{"type":"idle"},"turns":[{"status":"completed"}]},"initialTurnsPage":{"data":[{"id":"accepted-turn","status":"inProgress","items":[{"type":"userMessage","clientId":"stable-client-key","content":[]}]}]}}}"#
  let bounded ← IO.ofExcept (Recovery.resumeSnapshot boundedResponse "thread-123")
  check ((bounded.turnForClient "stable-client-key").map (fun turn => turn.id) =
      some "accepted-turn")
    "bounded resume page lost the continuation correlation key"
  let unboundedResponse ← IO.ofExcept <| Lean.Json.parse
    r#"{"result":{"thread":{"id":"thread-123","status":{"type":"idle"},"turns":[]}}}"#
  check (match Recovery.resumeSnapshot unboundedResponse "thread-123" with
    | .error _ => true
    | .ok _ => false)
    "recovery accepted an unbounded legacy transcript response"

  let session := "recovery-policy"
  withSession session fun files => do
    writeJson files.state ({ profile := "work", retryGeneration := 7 } : ThreadState)
    writeJson files.pending ({
      sessionId := session
      turnId := "failed-turn"
      cwd := "."
      prompt := "complete the original request"
      profile := "work"
      semanticMatcher := none
      read := []
      write := none
      handoffChars := 4096
      projection := .automatic
    } : PendingTurn)
    Recovery.writeStatus files {
      owner := some "owner-a"
      threadId := some "thread-123"
      connection := "ready"
    }
  let failure : Recovery.FailedTurn := {
    threadId := "thread-123", turnId := "failed-turn", kind := .usageLimit
  }
  check (← Recovery.admitFailure session "owner-a" failure)
    "the first terminal limit notification was not admitted"
  check (!(← Recovery.admitFailure session "owner-a" failure))
    "a duplicate terminal notification scheduled a second retry"
  check (!(← Recovery.admitFailure session "owner-b" {
      failure with turnId := "different-turn" }))
    "a stale observer token admitted a failure"
  let firstTicket ← withSession session fun files => do
    let status ← Recovery.readStatus files
    let some ticket := status.ticket |
      throw (IO.userError "recovery ticket disappeared")
    pure ticket
  check (firstTicket.sourceTurn = "failed-turn" && firstTicket.attempt = 0)
    "the initial recovery lost its stable root turn"
  check (match firstTicket.afterReconnect (some .inProgress) true with
    | .keep ticket => ticket.key = firstTicket.key && ticket.phase = .running
    | .clear => false)
    "reconnect did not preserve an accepted continuation key"
  check (firstTicket.afterReconnect (some .completed) false = .clear)
    "reconnect replayed a completed continuation"
  withSession session fun files => do
    let status ← Recovery.readStatus files
    Recovery.writeStatus files {
      status with
      ticket := status.ticket.map fun ticket => {
        ticket with activeTurn := some "retry-turn", phase := .running
      }
    }
  let retryFailure : Recovery.FailedTurn := {
    threadId := "thread-123", turnId := "retry-turn", kind := .usageLimit
  }
  check (← Recovery.admitFailure session "owner-a" retryFailure)
    "a continuation's own limit failure could not be retried"
  withSession session fun files => do
    let status ← Recovery.readStatus files
    let some ticket := status.ticket |
      throw (IO.userError "second recovery ticket disappeared")
    check (ticket.sourceTurn = "failed-turn" && ticket.attempt = 1 &&
        ticket.activeTurn.isNone && ticket.key != firstTicket.key)
      "repeated recovery changed its root or reused a dispatch key"
  withSession session fun files => do
    let state ← (readJson? files.state : IO (Option ThreadState))
    let some state := state | throw (IO.userError "recovery state disappeared")
    writeJson files.state { state with retryGeneration := state.retryGeneration + 1 }
  let socket ← Std.Async.TCP.Socket.Client.mk
  let connection ← Recovery.connection { host := "127.0.0.1", port := 1 } socket
  check ((← Recovery.dispatchDue connection session "thread-123" "owner-a" 100) = 100)
    "a retry invalidated by newer user work reached App Server dispatch"
  withSession session fun files => do
    let status ← Recovery.readStatus files
    let pid := (← Std.IO.Process.getId).toUInt64.toNat
    let now ← IO.monoMsNow
    Recovery.writeStatus files {
      status with
      endpoint := some "ws://127.0.0.1:4500"
      threadId := some "thread-123"
      owner := some "live-owner"
      ownerPid := some pid
      ownerHeartbeat := some now
      connection := "ready"
    }
    check (!(← Recovery.startObserverLocked files session "thread-123"
        "ws://127.0.0.1:4500"))
      "a second observer was spawned for an already-owned session"
    writeJson files.state ({ profile := "work", retryAutomatically := false } : ThreadState)
  Recovery.register session (Lean.Json.mkObj [
    ("_eggshell_app_server_url", "ws://127.0.0.1:4500"),
    ("_eggshell_thread_id", "thread-123")])
  withSession session fun files => do
    let status ← Recovery.readStatus files
    check (status.owner.isNone && status.connection = "disabled")
      "SessionStart revived an observer after this thread opted out"
  IO.println "PASS recovery ownership, deduplication, and cancellation are enforced"

def testUsageObservation : IO Unit := do
  let firstJson ← IO.ofExcept <| Lean.Json.parse
    r#"{"method":"thread/tokenUsage/updated","params":{"threadId":"thread-a","turnId":"turn-a","tokenUsage":{"total":{"totalTokens":100,"inputTokens":70,"cachedInputTokens":20,"cacheWriteInputTokens":0,"outputTokens":20,"reasoningOutputTokens":10},"last":{"totalTokens":100,"inputTokens":70,"cachedInputTokens":20,"cacheWriteInputTokens":0,"outputTokens":20,"reasoningOutputTokens":10},"modelContextWindow":200000}}}"#
  let some first := Usage.notification? firstJson |
    throw (IO.userError "valid App Server usage notification was rejected")
  let baseline := Usage.update 1000 first {}
  check (baseline.recent.isEmpty && Usage.rollingTokens baseline = 0)
    "a restored cumulative usage sample was charged to the current window"
  let secondJson ← IO.ofExcept <| Lean.Json.parse
    r#"{"method":"thread/tokenUsage/updated","params":{"threadId":"thread-a","turnId":"turn-a","tokenUsage":{"total":{"totalTokens":160,"inputTokens":110,"cachedInputTokens":30,"cacheWriteInputTokens":0,"outputTokens":30,"reasoningOutputTokens":20},"last":{"totalTokens":60,"inputTokens":40,"cachedInputTokens":10,"cacheWriteInputTokens":0,"outputTokens":10,"reasoningOutputTokens":10},"modelContextWindow":200000}}}"#
  let some second := Usage.notification? secondJson |
    throw (IO.userError "second App Server usage notification was rejected")
  let advanced := Usage.update 2000 second baseline
  check (Usage.rollingTokens advanced = 60 && Usage.rollingUpdates advanced = 1 &&
      advanced.episodeTokens = 60 && advanced.episodeModelSteps = 1)
    "cumulative usage was not converted to one positive rolling delta"
  let repeated := Usage.update 3000 second advanced
  check (Usage.rollingTokens repeated = 60 && Usage.rollingUpdates repeated = 1)
    "a replayed cumulative usage sample was counted twice"
  let resetJson ← IO.ofExcept <| Lean.Json.parse
    r#"{"method":"thread/tokenUsage/updated","params":{"threadId":"thread-a","turnId":"turn-b","tokenUsage":{"total":{"totalTokens":10,"inputTokens":8,"cachedInputTokens":0,"outputTokens":2,"reasoningOutputTokens":0},"last":{"totalTokens":10,"inputTokens":8,"cachedInputTokens":0,"outputTokens":2,"reasoningOutputTokens":0},"modelContextWindow":200000}}}"#
  let some reset := Usage.notification? resetJson |
    throw (IO.userError "counter-reset usage notification was rejected")
  let restarted := Usage.update 4000 reset repeated
  check (restarted.counterResets = 1 && Usage.rollingTokens restarted = 60 &&
      restarted.episodeTokens = 0 && restarted.episodeModelSteps = 0)
    "a cumulative counter reset underflowed or erased recent usage"
  let expired := Usage.update (2000 + Usage.windowMilliseconds + 1) reset restarted
  check (expired.recent.isEmpty && Usage.rollingTokens expired = 0 &&
      expired.episodeTokens = 0 && expired.episodeModelSteps = 0)
    "rolling expiry erased physical-episode usage or retained an expired event"

  let authority := testRoot / "usage-authority.egg"
  Persistence.saveAtomic authority (Graph.empty (Persistence.authorityForPath authority))
  let before ← IO.FS.readFile authority
  let files ← sessionFiles "usage-observation"
  withSession "usage-observation" fun _ => Recovery.recordUsage files first
  let after ← IO.FS.readFile authority
  check (before = after && (← files.usage.pathExists))
    "usage observation changed persistent graph authority"
  IO.println "PASS rolling usage is replay-safe, reset-safe, and non-authoritative"

def testContentValidity : IO Unit := do
  let witness : Evidence.ContentWitness := {
    content := "int stable_clock_read(void) { return 7; }"
    locatorHints := ["kernel/time/old_clock.c:40-42"]
  }
  let receipt : Evidence.Receipt := {
    evidence := [witness]
    assumptions := [{ name := "build-mode", value := "x86_64-defconfig" }]
  }
  let original : Evidence.Snapshot := {
    artifacts := [{
      locator := "kernel/time/old_clock.c:40-42"
      content := witness.content
    }]
    assumptions := [{ name := "build-mode", value := "x86_64-defconfig" }]
  }
  let moved : Evidence.Snapshot := {
    artifacts := [{
      locator := "arch/x86/kernel/new_clock.c:8-10"
      content := witness.content
    }]
    assumptions := original.assumptions
  }
  check (Evidence.resolve original witness = .current && receipt.current original)
    "same exact content was not current"
  check (Evidence.resolve moved witness = .relocated && receipt.current moved)
    "a pure path/line relocation invalidated exact content"
  let changed : Evidence.Snapshot := {
    artifacts := [{
      locator := "kernel/time/old_clock.c:40-42"
      content := "int stable_clock_read(void) { return 8; }"
    }]
    assumptions := original.assumptions
  }
  check (Evidence.resolve changed witness = .changed && !receipt.current changed)
    "changed content remained reusable because its locator matched"
  let duplicated : Evidence.Snapshot := {
    artifacts := [
      { locator := "copy-a.c", content := witness.content },
      { locator := "copy-b.c", content := witness.content }
    ]
    assumptions := original.assumptions
  }
  check (Evidence.resolve duplicated witness = .ambiguous &&
      !receipt.current duplicated)
    "an ambiguous relocated artifact became current evidence"
  let changedAssumption : Evidence.Snapshot := {
    artifacts := original.artifacts
    assumptions := [{ name := "build-mode", value := "arm64-defconfig" }]
  }
  check (!receipt.current changedAssumption)
    "a changed runtime assumption left evidence current"
  let baseCheck : Validity.Check := {
    scopeCompatible := true
    evidence := receipt
    snapshot := moved
    upstream := [.current, .relocated]
  }
  check (Validity.decide baseCheck = .completed)
    "relocated exact evidence could not complete compatible Work"
  check (Validity.decide { baseCheck with upstream := [.unknown] } = .advisory &&
      Validity.decide { baseCheck with upstream := [.ambiguous] } = .advisory)
    "unknown or ambiguous upstream facts completed Work"
  IO.println "PASS content validity ignores locators but rejects changed or unknown evidence"

def testRecoveryReconciliation : IO Unit := do
  let session := "recovery-reconciliation"
  let thread := session
  let owner := "reconcile-owner"
  let ticket := Recovery.makeTicket thread "root-turn" .transient 3 2 10 .submitting
  withSession session fun files => do
    writeJson files.state ({ profile := "work", retryGeneration := 3 } : ThreadState)
    writeJson files.pending ({
      sessionId := session
      turnId := "root-turn"
      cwd := "."
      prompt := "continue preserved work"
      profile := "work"
      semanticMatcher := none
      read := []
      write := none
      handoffChars := 4096
      projection := .automatic
    } : PendingTurn)
    Recovery.writeStatus files {
      owner := some owner
      threadId := some thread
      connection := "ready"
      ticket := some ticket
    }
  let accepted : Recovery.ResumeSnapshot := {
    active := true
    turns := [{
      id := "accepted-turn"
      state := .inProgress
      clientIds := [ticket.key]
    }]
  }
  Recovery.reconcileSnapshot session thread owner accepted
  withSession session fun files => do
    let status ← Recovery.readStatus files
    let some recovered := status.ticket |
      throw (IO.userError "accepted recovery disappeared during reconnect")
    check (recovered.phase = .running &&
        recovered.activeTurn = some "accepted-turn" &&
        recovered.key = ticket.key && status.threadActive)
      "ACK-loss reconciliation would submit the accepted continuation twice"
  let completed : Recovery.ResumeSnapshot := {
    active := false
    turns := [{
      id := "accepted-turn"
      state := .completed
      clientIds := [ticket.key]
    }]
  }
  Recovery.reconcileSnapshot session thread owner completed
  withSession session fun files => do
    let status ← Recovery.readStatus files
    check (status.ticket.isNone && !status.threadActive)
      "a continuation completed during disconnect was replayed"
    Recovery.writeStatus files {
      status with
      owner := some owner
      threadId := some thread
      connection := "ready"
    }
  let missedFailure : Recovery.ResumeSnapshot := {
    active := false
    turns := [{
      id := "root-turn"
      state := .failed .transient
      clientIds := []
    }]
  }
  Recovery.reconcileSnapshot session thread owner missedFailure
  withSession session fun files => do
    let status ← Recovery.readStatus files
    let some recovered := status.ticket |
      throw (IO.userError "disconnect hid a terminal turn failure")
    check (recovered.sourceTurn = "root-turn" && recovered.phase = .waiting)
      "resume did not recover the exact failed staged turn"
  IO.println "PASS reconnect reconciles ACK loss, completion, and missed failure"

partial def acceptRecoveryClient (server : Std.Async.TCP.Socket.Server) :
    IO Std.Async.TCP.Socket.Client := do
  match ← server.tryAccept with
  | some client => pure client
  | none =>
      IO.sleep 1
      acceptRecoveryClient server

def recoveryResponse (id : Nat) (result : Lean.Json := Lean.Json.mkObj []) : Lean.Json :=
  Lean.Json.mkObj [("id", id), ("result", result)]

partial def waitRecoveryCleared (session : String) (attempts : Nat) : IO Unit := do
  let cleared ← withSession session fun files => do
    let status ← Recovery.readStatus files
    pure (status.failedTurn.isNone && !status.waiting && !status.requestInFlight)
  if cleared then return
  if attempts = 0 then throw (IO.userError "recovery completion was not observed")
  IO.sleep 10
  waitRecoveryCleared session (attempts - 1)

def testRecoveryProtocol : IO Unit := do
  let session := "recovery-protocol"
  let thread := "app-thread"
  let owner := "protocol-owner"
  withSession session fun files => do
    writeJson files.state ({ profile := "work" } : ThreadState)
    writeJson files.pending ({
      sessionId := session
      turnId := "failed-turn"
      cwd := "."
      prompt := "finish the interrupted investigation"
      profile := "work"
      semanticMatcher := none
      read := []
      write := none
      handoffChars := 4096
      projection := .automatic
    } : PendingTurn)
    Recovery.writeStatus files {
      endpoint := none
      threadId := some thread
      owner := some owner
      connection := "connecting"
    }

  let server ← Std.Async.TCP.Socket.Server.mk
  server.bind (Plugin.Daemon.loopback 0)
  server.listen 1
  let address ← server.getSockName
  let endpoint : Recovery.Endpoint := {
    host := "127.0.0.1", port := address.port.toNat
  }
  let serverTask ← IO.asTask do
    try
      let client ← acceptRecoveryClient server
      let _ ← Recovery.receiveUntilHeader client
      (client.send ("HTTP/1.1 101 Switching Protocols\r\n" ++
        "Upgrade: websocket\r\nConnection: Upgrade\r\n\r\n").toUTF8).block
      let connection ← Recovery.connection endpoint client
      let initializeRequest ← Lean.Json.parse (← Recovery.receiveText connection) |> IO.ofExcept
      check (Recovery.responseId? initializeRequest = some 1)
        "recovery observer did not initialize App Server"
      check (initializeRequest.compress.contains "optOutNotificationMethods" &&
          initializeRequest.compress.contains "\"experimentalApi\":true")
        "recovery observer did not declare its bounded App Server protocol"
      Recovery.sendJson connection (recoveryResponse 1)
      let initialized ← Lean.Json.parse (← Recovery.receiveText connection) |> IO.ofExcept
      check (Recovery.optionalString initialized "method" = some "initialized")
        "recovery observer omitted initialized notification"
      let resume ← Lean.Json.parse (← Recovery.receiveText connection) |> IO.ofExcept
      check (Recovery.responseId? resume = some 2)
        "recovery observer did not resume its exact thread"
      check (resume.compress.contains "\"excludeTurns\":true" &&
          resume.compress.contains "\"itemsView\":\"summary\"" &&
          resume.compress.contains "\"limit\":16")
        "recovery observer requested unbounded transcript history"
      Recovery.sendJson connection <| recoveryResponse 2 <| Lean.Json.mkObj [
        ("thread", Lean.Json.mkObj [
          ("id", thread), ("status", Lean.Json.mkObj [("type", "idle")]),
          ("turns", Lean.Json.arr #[])]),
        ("initialTurnsPage", Lean.Json.mkObj [("data", Lean.Json.arr #[])])]
      /- Usage telemetry must travel through the same long-lived observer as
         recovery. The first cumulative sample establishes a baseline; only
         the positive delta belongs to this observation window. -/
      let usageBaseline ← Lean.Json.parse
        r#"{"method":"thread/tokenUsage/updated","params":{"threadId":"app-thread","turnId":"failed-turn","tokenUsage":{"total":{"totalTokens":100,"inputTokens":70,"cachedInputTokens":20,"cacheWriteInputTokens":0,"outputTokens":20,"reasoningOutputTokens":10},"last":{"totalTokens":100,"inputTokens":70,"cachedInputTokens":20,"cacheWriteInputTokens":0,"outputTokens":20,"reasoningOutputTokens":10},"modelContextWindow":200000}}}"#
        |> IO.ofExcept
      let usageAdvanced ← Lean.Json.parse
        r#"{"method":"thread/tokenUsage/updated","params":{"threadId":"app-thread","turnId":"failed-turn","tokenUsage":{"total":{"totalTokens":160,"inputTokens":110,"cachedInputTokens":30,"cacheWriteInputTokens":0,"outputTokens":30,"reasoningOutputTokens":20},"last":{"totalTokens":60,"inputTokens":40,"cachedInputTokens":10,"cacheWriteInputTokens":0,"outputTokens":10,"reasoningOutputTokens":10},"modelContextWindow":200000}}}"#
        |> IO.ofExcept
      Recovery.sendJson connection usageBaseline
      Recovery.sendJson connection usageAdvanced
      let failure ← Lean.Json.parse
        r#"{"method":"turn/completed","params":{"threadId":"app-thread","turn":{"id":"failed-turn","items":[],"status":"failed","error":{"message":"context","codexErrorInfo":"contextWindowExceeded"}}}}"#
        |> IO.ofExcept
      /- A duplicate notification must still produce exactly one turn/start. -/
      Recovery.sendJson connection failure
      Recovery.sendJson connection failure
      /- The observer must still service WebSocket control frames while the
         retry deadline is waiting. -/
      Recovery.sendFrame connection 9 "alive".toUTF8
      let pong ← Recovery.receiveFrame connection
      check (pong.opcode = 10 && pong.payload = "alive".toUTF8)
        "retry backoff blocked the App Server WebSocket"
      let compact ← Lean.Json.parse (← Recovery.receiveText connection) |> IO.ofExcept
      check (Recovery.responseId? compact = some 100 &&
          Recovery.optionalString compact "method" = some "thread/compact/start")
        "context recovery skipped mandatory compaction"
      Recovery.sendJson connection (recoveryResponse 100)
      let compactStarted ← Lean.Json.parse
        r#"{"method":"turn/started","params":{"threadId":"app-thread","turn":{"id":"compact-turn","items":[],"status":"inProgress","error":null}}}"#
        |> IO.ofExcept
      Recovery.sendJson connection compactStarted
      let compactedItem ← Lean.Json.parse
        r#"{"method":"item/completed","params":{"threadId":"app-thread","turnId":"compact-turn","item":{"id":"compact-item","type":"contextCompaction"}}}"#
        |> IO.ofExcept
      Recovery.sendJson connection compactedItem
      let compactCompleted ← Lean.Json.parse
        r#"{"method":"turn/completed","params":{"threadId":"app-thread","turn":{"id":"compact-turn","items":[{"id":"compact-item","type":"contextCompaction"}],"status":"completed","error":null}}}"#
        |> IO.ofExcept
      Recovery.sendJson connection compactCompleted
      let retry ← Lean.Json.parse (← Recovery.receiveText connection) |> IO.ofExcept
      check (Recovery.responseId? retry = some 101 &&
          Recovery.optionalString retry "method" = some "turn/start")
        "compacted context failure did not start one continuation turn"
      let input := retry.getObjValD "params" |>.getObjValD "input"
      check (input.compress.contains "finish the interrupted investigation")
        "continuation lost the staged original request"
      let clientKey := Recovery.optionalString (retry.getObjValD "params")
        "clientUserMessageId"
      check clientKey.isSome "continuation omitted its stable client correlation key"
      Recovery.sendJson connection <| recoveryResponse 101 <| Lean.Json.mkObj [
        ("turn", Lean.Json.mkObj [
          ("id", "continued-turn"), ("items", Lean.Json.arr #[]),
          ("status", "inProgress")])]
      let completed ← Lean.Json.parse
        r#"{"method":"turn/completed","params":{"threadId":"app-thread","turn":{"id":"continued-turn","items":[],"status":"completed","error":null}}}"#
        |> IO.ofExcept
      Recovery.sendJson connection completed
      waitRecoveryCleared session 200
      withSession session fun files => do
        let status ← Recovery.readStatus files
        Recovery.writeStatus files {
          status with
          owner := none
          ownerPid := none
          ownerStartedAt := none
          ownerHeartbeat := none
        }
      pure retry
    catch error =>
      withSession session fun files =>
        Recovery.invalidateObserver files "protocol fixture failed"
      throw error

  let result ← Recovery.supervise session thread owner endpoint
  check (result = 0) "recovery observer did not stop after ownership revocation"
  let retry ← IO.ofExcept (← IO.wait serverTask)
  check (Recovery.responseId? retry = some 101)
    "fake App Server observed more than one retry request"
  withSession session fun files => do
    let status ← Recovery.readStatus files
    check (status.attempt = 0 && !status.waiting && !status.requestInFlight)
      "successful continuation did not clear retry state"
    let usage ← Recovery.readUsage files
    check (Usage.rollingTokens usage = 60 && Usage.rollingUpdates usage = 1)
      "App Server observer did not persist the cumulative usage delta"
  IO.println "PASS App Server failure becomes exactly one successful continuation"

def testNativeWorkUnits : IO Unit := do
  let atomic : ToolEvent := {
    name := "Bash"
    useId := "compound"
    input := r#"{"command":"sed -n '1,20p' src/a.c; sed -n '30,40p' src/b.c && rg 'a;b' src"}"#
    response := r#"{"output":"observed bundle"}"#
  }
  check (canonicalToolWork atomic =
      "Bash\n" ++ atomic.input)
    "native invocation identity lost canonical JSON structure"
  let batched : ToolEvent := { atomic with
    useId := "line-batch"
    input := r#"{"command":"rg update_vsyscall kernel/time\nsed -n '1,80p' kernel/time/vsyscall.c"}"#
  }
  check (canonicalToolWork batched =
      "Bash\n" ++ batched.input)
    "one native invocation was split into adapter-invented Work"
  let firstRead : ToolEvent := { atomic with
    name := "read_file"
    input := "{\"path\":\"src/a.c\",\"offset\":0,\"limit\":20}"
  }
  let secondRead : ToolEvent := { atomic with
    name := "read_file"
    input := "{\"path\":\"src/a.c\",\"offset\":20,\"limit\":20}"
  }
  check (canonicalToolWork firstRead != canonicalToolWork secondRead)
    "native input numbers disappeared from Work identity"
  let reorderedRead : ToolEvent := { firstRead with
    input := "{\"limit\":20,\"offset\":0,\"path\":\"src/a.c\"}"
  }
  check (canonicalToolWork firstRead = canonicalToolWork reorderedRead)
    "object-key order changed canonical native Work identity"
  let query : ToolEvent := { atomic with input := "{\"query\":\"x\"}" }
  let path : ToolEvent := { atomic with input := "{\"path\":\"x\"}" }
  check (canonicalToolWork query != canonicalToolWork path)
    "JSON object keys disappeared from Work identity"
  check (canonicalJson "{\"result\":{\"value\":\"x\"}}" !=
      canonicalJson "{\"result\":[\"x\"]}")
    "JSON containers disappeared from native identity"
  check (canonicalJson "{\"message\":\"true\"}" !=
      canonicalJson "{\"message\":true}")
    "JSON value types disappeared from native identity"
  check (canonicalJson "{\"output\":\"permission denied\"}" !=
      canonicalJson "{\"error\":\"permission denied\"}")
    "native result keys disappeared from Outcome identity"
  let pending : PendingTurn := {
    sessionId := "segment-session"
    turnId := "segment-turn"
    cwd := "/repo"
    prompt := "inspect both sources"
    profile := "work"
    semanticMatcher := none
    read := []
    write := none
    handoffChars := 120000
    projection := .automatic
    tools := [batched]
  }
  let staged ← IO.ofExcept (stagedGraphValues pending)
  let outcomes := staged.filterMap OutcomeEdge.fromValue?
  let decompositions := staged.filterMap AllEdge.fromValue?
  match outcomes, decompositions with
  | [operation], [decomposition] =>
      check (decomposition.children.head? == some operation.work)
        "turn decomposition lost its observed native invocation"
  | _, _ => throw (IO.userError
      "one native invocation did not compile to one Work Outcome and one turn decomposition")
  IO.println "PASS one native invocation is exactly one observed Work"

def testPersistenceDag : IO Unit := do
  let payload := "DAG_PAYLOAD_7f93a_shared_once"
  let pending : PendingTurn := {
    sessionId := "dag-session"
    turnId := "dag-turn"
    cwd := "/repo"
    prompt := "observe two operations"
    profile := "work"
    semanticMatcher := none
    read := [dagEgg.toString]
    write := some dagEgg.toString
    handoffChars := 120000
    projection := .automatic
    tools := [{
      name := "shell"
      useId := "dag-one"
      input := "{\"command\":\"printf first\"}"
      response := "{\"output\":\"" ++ payload ++ "\"}"
    }, {
      name := "shell"
      useId := "dag-two"
      input := "{\"command\":\"printf second\"}"
      response := "{\"output\":\"" ++ payload ++ "\"}"
    }]
    finalMessage := some "both observations completed"
  }
  let _ ← Persistence.create dagEgg
  let _ ← promote pending dagEgg
  let encoded ← IO.FS.readFile dagEgg
  /- The shared semantic output is stored once. Exact occurrence identity cites
     session/turn/use-id and does not retain a second raw response copy. -/
  check ((encoded.splitOn payload).length == 2)
    "the .egg DAG duplicated a shared structural Atom"
  let graph ← Persistence.load dagEgg
  let roundTrip ← IO.ofExcept (Persistence.decode (← IO.ofExcept (Persistence.encode graph)))
  check (roundTrip.authority == graph.authority &&
      roundTrip.revision == graph.revision && roundTrip.values == graph.values &&
      roundTrip.unions.length == graph.unions.length)
    ".egg DAG round-trip changed graph authority"
  IO.println "PASS .egg persists one structural Value once and round-trips its graph"

def testPrivateStorage : IO Unit := do
  let eggDirectory := testRoot / "private-authority"
  let egg := eggDirectory / "work.egg"
  let _ ← Persistence.create egg
  check ((← accessMode eggDirectory) = "700")
    ".egg directory is not private"
  check ((← accessMode egg) = "600")
    ".egg authority is not private"
  IO.setAccessRights egg {
    user := { read := true, write := true }
    group := { read := true }
    other := { read := true }
  }
  let _ ← Persistence.load egg
  check ((← accessMode egg) = "600")
    "existing .egg authority was not hardened on load"
  let stateDirectory := testRoot / "private-state"
  let state := stateDirectory / "state.json"
  let pending := stateDirectory / "pending.json"
  writeJson state ({ profile := "work" } : ThreadState)
  writeJson pending ({
    sessionId := "private-session"
    turnId := "private-turn"
    cwd := "/repo"
    prompt := "private prompt"
    profile := "work"
    semanticMatcher := none
    read := []
    write := none
    handoffChars := 120000
    projection := .automatic
  } : PendingTurn)
  check ((← accessMode stateDirectory) = "700")
    "Plugin state directory is not private"
  check ((← accessMode state) = "600" && (← accessMode pending) = "600")
    "Plugin state or pending turn is not private"
  IO.println "PASS .egg and staged Plugin state use private access modes"

def testAuthorityPathBoundaries : IO Unit := do
  let root := testRoot / "authority-boundaries"
  IO.FS.createDirAll root
  let missing := root / "missing-read.egg"
  let composite ← Persistence.loadComposite [missing]
  check (composite.values.isEmpty && !(← missing.pathExists))
    "reading a missing authority created it"
  let executable := root / "not-an-egg"
  IO.FS.writeFile executable "not an Eggshell graph"
  IO.setAccessRights executable {
    user := { read := true, write := true, execution := true }
    group := { read := true, execution := true }
    other := { read := true, execution := true }
  }
  let malformedRejected ← try
      let _ ← Persistence.load executable
      pure false
    catch _ => pure true
  check malformedRejected "malformed authority was accepted"
  check ((← accessMode executable) = "755")
    "a malformed file was chmodded before it decoded as an authority"
  let directory := root / "not-a-file"
  IO.FS.createDirAll directory
  IO.setAccessRights directory {
    user := { read := true, write := true, execution := true }
    group := { read := true, execution := true }
    other := { read := true, execution := true }
  }
  let directoryRejected ← try
      let _ ← Persistence.load directory
      pure false
    catch _ => pure true
  check directoryRejected "directory was accepted as an authority"
  check ((← accessMode directory) = "755")
    "a directory was chmodded while probing an authority"
  let linked := root / "linked.egg"
  let link ← IO.Process.output {
    cmd := "ln"
    args := #["-s", executable.toString, linked.toString]
  }
  check (link.exitCode == 0) "test could not create an authority symlink"
  let linkRejected ← try
      let _ ← Persistence.load linked
      pure false
    catch _ => pure true
  check linkRejected "symbolic-link authority was accepted"
  check ((← accessMode executable) = "755")
    "authority loading followed a symbolic link and changed its target"
  let outside := root / "outside"
  IO.FS.createDirAll outside
  let linkedDirectory := root / "linked-directory"
  let directoryLink ← IO.Process.output {
    cmd := "ln"
    args := #["-s", outside.toString, linkedDirectory.toString]
  }
  check (directoryLink.exitCode == 0)
    "test could not create a parent-directory symlink"
  let escaped := linkedDirectory / "escaped.egg"
  let escapeRejected ← try
      let _ ← Persistence.loadComposite [escaped]
      pure false
    catch _ => pure true
  check (escapeRejected && !(← (outside / "escaped.egg").pathExists))
    "authority loading escaped through a symbolic-link parent"
  IO.println "PASS authority reads never create, follow links, or harden invalid paths"

def onlyWork (tool : ToolEvent) : IO String :=
  pure (canonicalToolWork tool)

def seed : PendingTurn := {
  sessionId := "seed-session"
  turnId := "seed-turn"
  cwd := "/linux"
  prompt := "Trace pvclock into Linux wallclock interfaces"
  profile := "work"
  semanticMatcher := none
  read := [testEgg.toString]
  write := some testEgg.toString
  handoffChars := 120000
  projection := .automatic
  tools := [{
    name := "shell"
    useId := "tool-1"
    input := "{\"command\":\"rg update_vsyscall kernel/time\"}"
    response := "{\"output\":\"opaque-before-marker\\nobserved native bytes\\nopaque-after-marker\"}"
  }, {
    name := "shell"
    useId := "tool-2"
    input := "{\"command\":\"rg pvclock_clocksource_read arch/x86/kernel/pvclock.c\"}"
    response := "{\"output\":\"opaque-before-marker\\nobserved native bytes\\nopaque-after-marker\"}"
  }]
  finalMessage := some "pvclock reaches generic timekeeping and the vDSO"
}

def testNativeContentValidity : IO Unit := do
  let root := testRoot / "native-content-validity"
  if ← root.pathExists then IO.FS.removeDirAll root
  IO.FS.createDirAll root
  check (WorkValidity.readOnlyProgram
      "rg stable_clock . 2>/dev/null | sed -n '1,20p' | sort")
    "a read-only pipeline was rejected as non-observational"
  check (!WorkValidity.readOnlyProgram "cat source | tee copied")
    "a pipeline with a writing stage became observational"
  check (!WorkValidity.readOnlyProgram "find . -type f -delete | sort")
    "a mutating find stage became observational"
  check (!WorkValidity.readOnlyProgram "sed -i s/old/new/ source")
    "in-place sed became observational"
  check (!WorkValidity.readOnlyProgram "sort source -o rewritten")
    "a writing sort invocation became observational"
  check (!WorkValidity.contentDeterminedProgram "git diff -- source" &&
      !WorkValidity.contentDeterminedProgram "stat source" &&
      WorkValidity.contentDeterminedProgram "rg stable_clock source | head -20")
    "content receipts admitted external metadata or rejected a content-only pipeline"

  let wide := root / "wide"
  IO.FS.createDirAll wide
  for index in List.range 9 do
    IO.FS.writeFile (wide / s!"source-{index}.txt") s!"opaque payload {index}\n"
  let wideRead : ToolEvent := {
    name := "shell"
    useId := "wide-read"
    input := r#"{"command":"find wide -type f | sort"}"#
    response := r#"{"output":"wide/source-0.txt\nwide/source-1.txt\n"}"#
  }
  check ((← WorkValidity.capture root wideRead).isNone)
    "an ungrounded directory scan produced a giant fallback receipt"

  let fragment := "int stable_clock_read(void) { return 7; }\n"
  let original := "static int unrelated_before;\n" ++ fragment ++
    "static int unrelated_after;\n"
  let oldPath := root / "old_clock.c"
  let movedPath := root / "moved_clock.c"
  IO.FS.writeFile oldPath original
  let observed : ToolEvent := {
    name := "shell"
    useId := "observed-read"
    input := r#"{"command":"sed -n '2p' old_clock.c"}"#
    response := r#"{"output":"int stable_clock_read(void) { return 7; }\n"}"#
  }
  let some evidence ← WorkValidity.capture root observed |
    throw (IO.userError "native read did not produce exact content evidence")
  let pending : PendingTurn := {
    sessionId := "validity-session"
    turnId := "validity-turn"
    cwd := root.toString
    prompt := "inspect stable clock"
    profile := "work"
    semanticMatcher := none
    read := []
    write := none
    handoffChars := 4096
    projection := .automatic
    tools := [{ observed with evidence := some evidence, upstreamCount := some 0 }]
  }
  let values ← IO.ofExcept (stagedGraphValues pending)
  let some edge := values.findSome? OutcomeEdge.fromValue? |
    throw (IO.userError "native evidence did not compile into an Outcome")
  check (← WorkValidity.completedCurrent root observed edge)
    "unchanged native evidence was not current"

  IO.FS.rename oldPath movedPath
  let movedTool := { observed with
    useId := "moved-read"
    input := r#"{"command":"sed -n '2p' moved_clock.c"}"#
  }
  check (← WorkValidity.completedCurrent root movedTool edge)
    "byte-identical evidence could not relocate across a path change"

  IO.FS.writeFile movedPath ("/* first */\n/* second */\n" ++ original)
  let shiftedOutput ← IO.Process.output {
    cmd := "sed", args := #["-n", "2p", movedPath.toString]
  }
  check (shiftedOutput.exitCode = 0 && shiftedOutput.stdout != fragment)
    "the positional-read fixture did not change its actual output"
  let shifted ← WorkValidity.currentSnapshot root evidence (some movedTool)
  check (evidence.current shifted && !evidence.nativeCurrent shifted &&
      !(← WorkValidity.completedCurrent root movedTool edge))
    "relocatable result content incorrectly completed a changed positional read"
  check (!({ evidence with inputs := [] }).nativeCurrent shifted)
    "an unobserved input footprint became native completion authority"

  IO.FS.writeFile movedPath "int stable_clock_read(void) { return 8; }\n"
  check (!(← WorkValidity.completedCurrent root movedTool edge))
    "changed native evidence remained completed"

  IO.FS.writeFile movedPath ("/* relocated */\n" ++ fragment ++ "/* new tail */\n")
  IO.FS.writeFile (root / "copy_clock.c") fragment
  let ambiguousTool := { observed with
    useId := "ambiguous-read"
    input := r#"{"command":"rg stable_clock_read ."}"#
  }
  check (!(← WorkValidity.completedCurrent root ambiguousTool edge))
    "an ambiguous relocated native artifact completed Work"
  IO.FS.removeFile (root / "copy_clock.c")

  let noReceiptValues ← IO.ofExcept (stagedGraphValues {
    pending with tools := [observed]
  })
  let some noReceiptEdge := noReceiptValues.findSome? OutcomeEdge.fromValue? |
    throw (IO.userError "receipt-free native Outcome was not compiled")
  check (!(← WorkValidity.completedCurrent root movedTool noReceiptEdge))
    "an Outcome without exact evidence completed Work"
  let malformedValues ← IO.ofExcept (stagedGraphValues { pending with
    upstreamRoots := ["not a Value"]
    tools := [{ observed with
      evidence := some evidence
      upstreamCount := some 1 }]
  })
  let some malformedEdge := malformedValues.findSome? OutcomeEdge.fromValue? |
    throw (IO.userError "an unresolved dependency hid its native Outcome")
  check (!(← WorkValidity.completedCurrent root movedTool malformedEdge))
    "an unresolved upstream root was silently erased from the receipt"

  let some unwitnessed := Relation.apply? .outcome [
      .semantic (.text "unwitnessed upstream Work"),
      .semantic (.text "unwitnessed upstream Outcome")] |
    throw (IO.userError "could not build unwitnessed upstream Outcome")
  let dependentValues ← IO.ofExcept (stagedGraphValues {
    pending with
      upstreamRoots := [valueEncoding unwitnessed]
      tools := [{ observed with
        evidence := some evidence
        upstreamCount := some 1 }]
  })
  let some dependent := dependentValues.findSome? OutcomeEdge.fromValue? |
    throw (IO.userError "dependent native Outcome was not compiled")
  check (!(← WorkValidity.completedCurrent root movedTool dependent))
    "unknown upstream Work became current authority"
  let reserved := reserveTool { pending with
    tools := []
    upstreamRoots := [valueEncoding unwitnessed] } observed
  let finished := finishTool { reserved with
    upstreamRoots := reserved.upstreamRoots ++ [valueEncoding edge.relation] }
    { observed with evidence := some evidence }
  check (finished.tools.all (·.upstreamCount == some 1))
    "a later delivery rewrote an in-flight operation's dependencies"
  let originalValues ← IO.ofExcept (stagedGraphValues finished)
  let laterValues ← IO.ofExcept (stagedGraphValues {
    finished with upstreamRoots := finished.upstreamRoots ++ originalValues.map valueEncoding
  })
  check (originalValues = laterValues)
    "later staged Outcomes recursively changed past native receipts"
  let duplicateValues ← IO.ofExcept (stagedGraphValues (finishTool {
    finished with upstreamRoots := finished.upstreamRoots ++ originalValues.map valueEncoding
  } { observed with evidence := some evidence }))
  check (originalValues = duplicateValues)
    "a duplicate terminal event rewrote an immutable native receipt"
  check ((importedRoots originalValues (edge.relation :: originalValues)) =
      [edge.relation])
    "the active stage imported its own Outcomes as external evidence"
  IO.println "PASS native evidence relocates but changed, ambiguous, or unknown evidence stays advisory"

def testEpisodePolicy : IO Unit := do
  let pending : PendingTurn := {
    sessionId := "episode-session"
    turnId := "episode-turn"
    investigationId := "investigation"
    episodeId := "episode-1"
    cwd := "."
    prompt := "continue the investigation"
    profile := "work"
    semanticMatcher := none
    read := []
    write := none
    handoffChars := 4096
    projection := .automatic
    episodeMode := "controller"
    rollingRpmLimit := 100
    rollingTpmLimit := 1000
    softLimitPercent := 90
    maxEpisodeTokens := 1000
    maxEpisodeModelSteps := 100
  }
  let safeUsage : Usage.State := {
    episodeTokens := 899
    episodeModelSteps := 89
  }
  check (Episode.recommend pending safeUsage = .continue)
    "episode controller rolled over below every soft limit"
  let pressured : Usage.State := {
    episodeTokens := 900
    episodeModelSteps := 90
  }
  check (Episode.recommend pending pressured = .prepareFresh)
    "episode controller ignored its exact soft boundary"
  check (Episode.recommend { pending with episodeMode := "off" } pressured = .continue)
    "disabled episode policy requested a fresh thread"
  check (Episode.recommend { pending with episodeGeneration := 1 } pressured = .continue)
    "a fresh episode did not receive its monotonically larger progress budget"

  let graph := Graph.empty (.text "episode-authority")
  let compiled ← IO.ofExcept (Plugin.compile graph {
    pending with
      tools := [{
        name := "shell"
        useId := "episode-tool"
        input := r#"{"command":"pwd"}"#
        response := r#"{"output":"/workspace"}"#
      }]
      finalMessage := some "the observed episode result"
  } "episode-target")
  let head := Continuation.fromPromotion pending compiled.promotion
  let budget := 1000000
  check (head.resolved && head.fits budget)
    "a promoted episode did not produce a bounded resolved Continuation Head"
  let progressHead := Continuation.fromPromotion {
    pending with
    progressMessages := ["Still investigating an unrelated question."]
  } { compiled.promotion with parentOutcome := none }
  let some observedRoot := progressHead.observedOutcomes.head? |
    throw (IO.userError "interrupted episode produced no native Outcome")
  let progressFrame ← IO.ofExcept progressHead.minimumFrame
  check (progressHead.projectedRoots.isEmpty &&
      progressFrame.contains "Still investigating an unrelated question." &&
      progressFrame.contains (valueKey (← IO.ofExcept
        (Continuation.decode observedRoot))))
    "later commentary incorrectly hid an unprojected native receipt"
  let projectedHead := Continuation.fromPromotion {
    pending with projectedRoots := [observedRoot], priorContext := "Explicit graph projection"
  } { compiled.promotion with parentOutcome := none }
  check (!projectedHead.continuationRoots.contains observedRoot)
    "an explicitly rendered native receipt was needlessly repeated"
  let ready : Episode.StartGate := {
    terminalToolBoundary := true
    interruptedConfirmed := true
    promotionCommitted := true
    head
    budget
  }
  check ready.ready
    "a fully promoted and resolved episode could not start its successor"
  check (!({ ready with promotionCommitted := false }).ready)
    "an unpromoted episode started a successor"
  check (!({ ready with interruptedConfirmed := false }).ready)
    "an unconfirmed interrupt started a successor"
  check (!({ ready with budget := 1 }).ready)
    "an oversized Continuation Head started a successor"
  check (Episode.worthwhile 1000 200 100 && !Episode.worthwhile 1000 900 100)
    "fresh episode transport ignored native-history cost"
  let efficiencyUsage : Usage.State := {
    episodeTokens := pending.maxEpisodeTokens
    episodeModelSteps := pending.maxEpisodeModelSteps
    episodeBaseInputTokens := some 100
    episodeLastInputTokens := 1000
  }
  check (Episode.shouldRollover pending efficiencyUsage 800 &&
      !Episode.shouldRollover pending { efficiencyUsage with
        episodeLastInputTokens := 250 } 800)
    "episode rollover ignored the measured native-history/transport cost"

  let largeOutput := String.ofList (List.replicate 100000 'x')
  let largeCompiled ← IO.ofExcept (Plugin.compile graph {
    pending with tools := [{
      name := "shell"
      useId := "large-episode-tool"
      input := r#"{"command":"cat large-observation"}"#
      response := Lean.Json.mkObj [("output", largeOutput)] |>.compress
    }]
  } "large-episode-target")
  let largeHead := Continuation.fromPromotion pending largeCompiled.promotion
  let largeFrame ← IO.ofExcept largeHead.minimumFrame
  let some largeRoot := largeCompiled.promotion.outcomeRelations.head? |
    throw (IO.userError "large episode produced no native Outcome")
  check (largeFrame.length < 10000 &&
      largeFrame.contains (valueKey largeRoot) &&
      largeFrame.contains "full receipt remains in .egg")
    "Continuation Head duplicated a large native receipt instead of addressing it"
  let upstreamOnly := {
    head with
    latestParentOutcome := none
    observedOutcomes := []
    upstreamRoots := [Continuation.encode largeRoot]
  }
  let upstreamFrame ← IO.ofExcept upstreamOnly.minimumFrame
  check (upstreamFrame.contains (valueKey largeRoot))
    "Continuation Head retained an upstream root but hid its Outcome from the successor"
  let projected := {
    upstreamOnly with
    priorContext := "selected advisory graph"
    projectedRoots := [Continuation.encode largeRoot]
  }
  let projectedFrame ← IO.ofExcept projected.minimumFrame
  check (projectedFrame.contains "selected advisory graph" &&
      !projectedFrame.contains (valueKey largeRoot))
    "Continuation Head hid the selected projection or duplicated its upstream owner"
  let some earlierEpisodeRoot := head.observedOutcomes.head? |
    throw (IO.userError "episode produced no native Outcome")
  let accumulated := {
    projected with upstreamRoots := projected.upstreamRoots ++ [earlierEpisodeRoot]
  }
  let accumulatedFrame ← IO.ofExcept accumulated.minimumFrame
  check (accumulatedFrame.contains (valueKey (← IO.ofExcept
      (Continuation.decode earlierEpisodeRoot))))
    "a later projection hid native Work accumulated by an earlier fresh episode"
  let visibleProgress := { projected with
    progressMessages := ["I traced the update path through the native source."] }
  let progressFrame ← IO.ofExcept visibleProgress.minimumFrame
  check (progressFrame.contains "VISIBLE EPISODE PROGRESS" &&
      progressFrame.contains "I traced the update path through the native source.")
    "interrupted visible agent progress was not transported"
  let completedProgress := { visibleProgress with
    latestParentOutcome := some (Continuation.encode largeRoot) }
  let completedFrame ← IO.ofExcept completedProgress.minimumFrame
  check (!completedFrame.contains "VISIBLE EPISODE PROGRESS")
    "completed parent Outcome redundantly transported episode commentary"

  /- App Server supplies the terminal lifecycle edge even on paths where Codex
     omits PostToolUse. Such an item releases only its reservation; it cannot
     manufacture an observed Outcome. -/
  let terminalSession := "episode-terminal-item"
  let terminalOwner := "episode-terminal-owner"
  let visibleItem := Lean.Json.mkObj [
    ("method", "item/completed"),
    ("params", Lean.Json.mkObj [
      ("threadId", terminalSession),
      ("turnId", pending.turnId),
      ("item", Lean.Json.mkObj [
        ("id", "visible-progress"),
        ("type", "agentMessage"),
        ("text", "Visible native progress")])])]
  check (Recovery.completedAgentMessage? visibleItem =
      some (terminalSession, pending.turnId, "Visible native progress"))
    "App Server visible agent message was not decoded losslessly"
  check (!Recovery.noisyNotificationMethods.contains "item/completed")
    "recovery observer opted out of its terminal lifecycle source"
  let unobserved : ToolEvent := {
    name := "shell"
    useId := "terminal-item"
    input := r#"{"command":"false"}"#
    response := ""
  }
  withSession terminalSession fun files => do
    writeJson files.pending { pending with inFlight := [unobserved] }
    Recovery.writeStatus files { owner := some terminalOwner }
  Recovery.rememberVisibleProgress terminalSession terminalOwner pending.turnId
    "Visible native progress"
  Recovery.releaseTerminalReservation terminalSession terminalOwner unobserved.useId
  withSession terminalSession fun files => do
    let some released ← (readJson? files.pending : IO (Option PendingTurn)) |
      throw (IO.userError "terminal lifecycle test lost pending state")
    check (released.inFlight.isEmpty && released.tools.isEmpty &&
        released.progressMessages = ["Visible native progress"])
      "terminal App Server item did not release exactly its unobserved reservation"

  let boundarySession := "episode-terminal-boundary"
  let boundaryOwner := "episode-boundary-owner"
  let boundaryTarget := testRoot / "episode-terminal-boundary.egg"
  Persistence.saveAtomic boundaryTarget
    (Graph.empty (Persistence.authorityForPath boundaryTarget))
  let observed : ToolEvent := {
    name := "shell"
    useId := "observed-item"
    input := r#"{"command":"pwd"}"#
    response := r#"{"output":"/workspace"}"#
  }
  let boundaryPending : PendingTurn := {
    pending with
    sessionId := boundarySession
    write := some boundaryTarget.toString
    continuationHandoffChars := 100000
    tools := [observed]
    inFlight := [unobserved]
  }
  check (!Recovery.episodeBoundaryReady boundaryPending {
      threadActive := true
      episodeRolloverRecommended := true
      episodeOversizedGeneration := some boundaryPending.episodeGeneration
    })
    "an oversized continuation repeatedly retried in the same physical episode"
  withSession boundarySession fun files => do
    writeJson files.state ({ profile := pending.profile } : ThreadState)
    writeJson files.pending boundaryPending
    writeJson files.usage ({
      episodeTokens := pending.maxEpisodeTokens
      episodeModelSteps := pending.maxEpisodeModelSteps
      episodeBaseInputTokens := some 100
      episodeLastInputTokens := 10000
    } : Usage.State)
    Recovery.writeStatus files {
      owner := some boundaryOwner
      connection := "ready"
      threadId := some boundarySession
      threadActive := true
      episodeRolloverRecommended := true
    }
  let boundaryServer ← Std.Async.TCP.Socket.Server.mk
  boundaryServer.bind (Plugin.Daemon.loopback 0)
  boundaryServer.listen 1
  let boundaryAddress ← boundaryServer.getSockName
  let boundaryEndpoint : Recovery.Endpoint := {
    host := "127.0.0.1", port := boundaryAddress.port.toNat
  }
  let boundaryTask ← IO.asTask do
    let socket ← acceptRecoveryClient boundaryServer
    let _ ← Recovery.receiveUntilHeader socket
    (socket.send ("HTTP/1.1 101 Switching Protocols\r\n" ++
      "Upgrade: websocket\r\nConnection: Upgrade\r\n\r\n").toUTF8).block
    let connection ← Recovery.connection boundaryEndpoint socket
    let request ← Lean.Json.parse (← Recovery.receiveText connection) |> IO.ofExcept
    check (Recovery.optionalString request "method" = some "turn/interrupt")
      "terminal item boundary did not dispatch the prepared fresh episode"
  let boundaryClient ← Recovery.connect boundaryEndpoint
  let terminalMessage := Lean.Json.mkObj [
    ("method", "item/completed"),
    ("params", Lean.Json.mkObj [
      ("threadId", boundarySession),
      ("item", Lean.Json.mkObj [("id", unobserved.useId)])])]
  let boundaryState ← Recovery.processMessage boundaryClient boundarySession
    boundarySession boundaryOwner 200 terminalMessage
  check (boundaryState.requestId = 201)
    "terminal native Outcome boundary did not advance the controller request"
  match boundaryTask.get with
  | Except.ok _ => pure ()
  | Except.error error => throw error

  let session := "episode-controller"
  let owner := "episode-owner"
  let target := testRoot / "episode-controller.egg"
  let source : Episode.Source := {
    sessionId := session
    threadId := session
    turnId := pending.turnId
    investigationId := pending.investigationId
    episodeGeneration := pending.episodeGeneration
    cwd := pending.cwd
    prompt := pending.prompt
    profile := pending.profile
    retryAutomatically := true
  }
  let partialPending : PendingTurn := {
    pending with
    sessionId := session
    write := some target.toString
    continuationHandoffChars := 100000
    tools := [{
      name := "shell"
      useId := "episode-observed"
      input := r#"{"command":"pwd"}"#
      response := r#"{"output":"/workspace"}"#
    }]
  }
  withSession session fun files => do
    writeJson files.state ({ profile := pending.profile } : ThreadState)
    writeJson files.pending partialPending
    Recovery.writeStatus files {
      owner := some owner
      threadId := some session
      connection := "ready"
      threadActive := false
      episode := some (.interrupting source 100)
    }
  Recovery.promoteInterruptedEpisode session session owner pending.turnId
  withSession session fun files => do
    check (!(← files.pending.pathExists) && (← target.pathExists))
      "interrupted completed Work was not atomically promoted"
    let status ← Recovery.readStatus files
    let some episodeControl := status.episode |
      throw (IO.userError "promoted fresh episode lost its controller state")
    let some promoted := episodeControl.promoted? |
      throw (IO.userError "fresh thread became reachable before promotion")
    check (promoted.head.resolved && promoted.frame.contains "OPEN FRONTIER")
      "interrupted promotion did not preserve a resolved Continuation Head"
    let now ← IO.monoMsNow
    let some starting := episodeControl.beginThread (now + Usage.windowMilliseconds) 101 |
      throw (IO.userError "cooled promoted episode could not start a thread")
    let some startingTurn := starting.beginTurn "fresh-session" "fresh-thread" 102 |
      throw (IO.userError "fresh thread could not start its continuation turn")
    let interruptRpc := (Recovery.episodeInterruptRequest 1 session pending.turnId).compress
    let threadRpc := (Recovery.episodeThreadRequest 2 source).compress
    let turnRequest := Recovery.episodeTurnRequest 3 "fresh-thread" promoted
    let turnRpc := turnRequest.compress
    let params := turnRequest.getObjValD "params"
    let continuation := params.getObjValD "additionalContext" |>.getObjValD
      "eggshell.continuation"
    check (startingTurn.promoted? = some promoted &&
        interruptRpc.contains "turn/interrupt" &&
        threadRpc.contains "thread/start" &&
        turnRpc.contains pending.prompt &&
        Recovery.optionalString continuation "kind" = some "application" &&
        Recovery.optionalString continuation "value" = some promoted.frame)
      "episode RPC construction bypassed or changed the promoted Work"

  /- Promotion deliberately removes pending.json.  The persisted promoted
     controller must remain sufficient to start the successor thread. -/
  withSession session fun files => do
    let status ← Recovery.readStatus files
    let some (.cooling promoted _) := status.episode |
      throw (IO.userError "promoted episode did not enter cooling")
    Recovery.writeStatus files { status with episode := some (.cooling promoted 0) }
  let server ← Std.Async.TCP.Socket.Server.mk
  server.bind (Plugin.Daemon.loopback 0)
  server.listen 1
  let address ← server.getSockName
  let endpoint : Recovery.Endpoint := {
    host := "127.0.0.1", port := address.port.toNat
  }
  let serverTask ← IO.asTask do
    let client ← acceptRecoveryClient server
    let _ ← Recovery.receiveUntilHeader client
    (client.send ("HTTP/1.1 101 Switching Protocols\r\n" ++
      "Upgrade: websocket\r\nConnection: Upgrade\r\n\r\n").toUTF8).block
    let connection ← Recovery.connection endpoint client
    let request ← Lean.Json.parse (← Recovery.receiveText connection) |> IO.ofExcept
    check (Recovery.responseId? request = some 101 &&
        Recovery.optionalString request "method" = some "thread/start")
      "a promoted episode without pending state did not start its successor"
  let client ← Recovery.connect endpoint
  let nextRequest ← Recovery.dispatchEpisodeDue client session session owner 101
  check (nextRequest = 102)
    "cooling episode did not advance its request sequence"
  match serverTask.get with
  | Except.ok _ => pure ()
  | Except.error error => throw error
  IO.println "PASS fresh episodes require pressure, interruption, atomic promotion, and one bounded exact head"

def testLocalUnion : IO Unit := do
  check (!Matcher.Corpus.identifyingUnit "rg" &&
      !Matcher.Corpus.identifyingUnit "nl" &&
      Matcher.Corpus.identifyingUnit "x86" &&
      Matcher.Corpus.identifyingUnit "時計")
    "transport scaffolding became an independent identity anchor"
  let _ ← Persistence.create testEgg
  let promotion ← promote seed testEgg
  check (promotion.outcomeRelations.length = 3)
    "turn compiler did not persist native invocation and parent Outcomes"
  let continuation := Continuation.fromPromotion seed promotion
  check continuation.resolved
    "promotion did not produce a resolved continuation head"
  let frame ← IO.ofExcept continuation.minimumFrame
  check (frame.contains "Address every requested facet" &&
      frame.contains "synthesize covered facets from preserved Outcomes" &&
      frame.contains "investigate only uncovered facets")
    "Continuation Head did not require complete synthesis without rediscovery"
  check (frame.contains seed.prompt && frame.contains "OPEN FRONTIER" &&
      continuation.fits 1000000 && !continuation.fits 1)
    "continuation frame lost its root Work or ignored its whole-frame budget"
  let some firstSeedTool := seed.tools.head? |
    throw (IO.userError "seed lost its first native Work")
  check (!frame.contains (canonicalToolWork firstSeedTool))
    "a completed episode replayed child history behind its parent Outcome"
  let graph ← Persistence.load testEgg
  let workGraph := WorkGraph.fromValues graph.values
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer workGraph
  let candidateWorks := corpus.candidates.map (·.edge.work)
  check (candidateWorks.length == 3 && candidateWorks.contains (.text seed.prompt) &&
      seed.tools.all fun tool => candidateWorks.contains (.text (canonicalToolWork tool)))
    "the candidate universe hid an Outcome owner based on its All position"
  check (corpus.candidates.length == seed.tools.length + 1 &&
      workGraph.subworks.length == seed.tools.length + 1)
    "the unified Outcome corpus lost the structural All boundary"
  check (graph.revision = 1) "promotion did not advance the .egg revision"
  check (graph.values.length = 5)
    "turn compiler duplicated structural closure instead of storing relation roots"
  let nodes := graph.values.flatMap Value.nodes
  let some firstTool := seed.tools.head? |
    throw (IO.userError "seed lost its first native operation")
  check (nodes.contains (.text (canonicalToolWork firstTool)) &&
      nodes.contains (.text firstTool.useId) &&
      !nodes.contains (.text "{\"command\":\"rg update_vsyscall kernel/time\"}"))
    "native occurrence did not keep one semantic Work plus compact exact identity"
  let selection : Config.Selection := {
    label := "work"
    semanticMatcher := none
    read := [{ name := "work", path := testEgg }]
    write := some { name := "work", path := testEgg }
    handoffChars := 120000
  }
  let query ← onlyWork {
    name := "shell"
    useId := "tool-2"
    input := "{\"command\":\"rg update_vsyscall ./kernel/time\"}"
    response := ""
  }
  let some handoff ← automaticHandoff selection query [] true |
    throw (IO.userError "stored operation was not selected")
  check (handoff.localUnions > 0 && handoff.completed > 0 &&
      handoff.blocksCurrent &&
      !handoff.coveredFragments.isEmpty &&
      handoff.text.contains "opaque-before-marker")
    "structural Outcome ownership did not replan a complete historical Operation"
  let retrievalOnly ← automaticHandoff selection query [] false
    (some "new observed native result") [] true false
  check (!retrievalOnly.any fun candidate =>
      candidate.localUnions != 0 || candidate.completed != 0 ||
        candidate.blocksCurrent)
    "retrieval-only control performed equality or work erasure"
  let hidden ← automaticHandoff { selection with handoffChars := 1 } query [] true
  check hidden.isNone
    "an Outcome hidden by the transport budget still erased current work"
  let repeated ← automaticHandoff selection query handoff.deliveredGraphs true
  check repeated.isNone
    "an unchanged Outcome subtree interrupted the same operation twice"
  let rewritten ← onlyWork {
    name := "shell"
    useId := "tool-rewritten"
    input := "{\"command\":\"rg -n update_vsyscall kernel/time\"}"
    response := ""
  }
  let repeatedRewrite ← automaticHandoff selection rewritten
    handoff.deliveredGraphs true
  check repeatedRewrite.isNone
    "a surface rewrite re-delivered the same prior fragment and Outcome owner"
  let repeatedContext ← automaticHandoff selection query handoff.deliveredGraphs false
  check repeatedContext.isNone
    "an already delivered Outcome subtree was retransmitted as context"
  let nativeHistory := promotion.outcomeRelations.map nativeHistoryKey
  let ownContext ← automaticHandoff selection query nativeHistory false
  check ownContext.isNone
    "a promoted Outcome already present in native history was echoed through a projection"
  let ownRewrite ← automaticHandoff selection rewritten nativeHistory false
  check ownRewrite.isNone
    "a reworded projection echoed an Outcome already present in native history"
  check (handoff.deliveredGraphs.all fun key =>
      key.startsWith "g:" || key.startsWith "d:" || key.startsWith "m:" ||
        key.startsWith "p:")
    "delivery state did not distinguish evidence, control and shared definitions"
  let compound : ToolEvent := {
    name := "shell"
    useId := "tool-3"
    input := "{\"command\":\"rg update_vsyscall ./kernel/time; inspect new tsc calibration\"}"
    response := ""
  }
  let some partialHandoff ← automaticHandoff selection (canonicalToolWork compound) [] true |
    throw (IO.userError "contained prior work was not projected into a compound operation")
  check (partialHandoff.completed > 0 && partialHandoff.blocksCurrent &&
      partialHandoff.text.contains "opaque-before-marker")
    "a compound operation did not preserve and reuse its completed fragment"
  let retrievalPartial ← automaticHandoff selection (canonicalToolWork compound)
    [] true none [] true false
  check (retrievalPartial.all fun candidate =>
      candidate.localUnions = 0 && candidate.completed = 0 &&
        candidate.text != partialHandoff.text)
    "retrieval-only synthesized the same positive Work graph as Local Union"
  let stagedTool : ToolEvent := {
    name := "shell"
    useId := "staged-tool"
    input := "{\"command\":\"rg stage_unique_only\"}"
    response := "{\"output\":\"stage_unique_only.c\"}"
  }
  let stagedPending : PendingTurn := {
    seed with
    sessionId := "active-session"
    turnId := "active-turn"
    tools := [stagedTool]
    finalMessage := none
  }
  let staged ← IO.ofExcept (stagedGraphValues stagedPending)
  let beforeStageProbe ← Persistence.load testEgg
  let some activeHandoff ← automaticHandoff selection
      (← onlyWork {
        stagedTool with
        useId := "proposed-tool"
        input := "{\"command\":\"rg stage_unique_only\"}"
        response := ""
      })
      [] true none staged |
    throw (IO.userError "current-turn graph control lost a staged Outcome")
  check (activeHandoff.blocksCurrent && activeHandoff.text.contains "GRAPH DELTA")
    "current-turn Outcome was retransmitted or failed to stop duplicate Work"
  let some restoredStage ← automaticHandoff selection
      (← onlyWork {
        stagedTool with
        useId := "post-compaction-tool"
        input := "{\"command\":\"rg stage_unique_only\"}"
        response := ""
      }) [] true none staged false |
    throw (IO.userError "compaction did not restore a staged Outcome graph")
  check (restoredStage.text.contains "current staged turn" &&
      restoredStage.text.contains "already visible earlier")
    "compaction restoration lost the staged Outcome graph"
  let afterStageProbe ← Persistence.load testEgg
  check (afterStageProbe.revision = beforeStageProbe.revision)
    "run-local staged Work mutated persistent .egg authority"
  IO.println "PASS batched native Work -> Local Union -> resaturation -> one graph delta"

def testSemanticProviderTransport : IO Unit := do
  let _ ← Persistence.create semanticEgg
  let priorTool : ToolEvent := {
    name := "shell"
    useId := "semantic-tool"
    input := r#"{"command":"trace the vDSO clock_gettime realtime path"}"#
    response := r#"{"output":"時刻保持層から利用者APIへ接続した"}"#
  }
  let prior : PendingTurn := {
    seed with
    sessionId := "semantic-seed"
    turnId := "semantic-turn"
    prompt := "inspect the Linux realtime fast path"
    read := [semanticEgg.toString]
    write := some semanticEgg.toString
    tools := [priorTool]
    finalMessage := some "壁時計経路を確認した"
  }
  let _ ← promote prior semanticEgg
  let base : Config.Selection := {
    label := "semantic"
    semanticMatcher := none
    read := [{ name := "semantic", path := semanticEgg }]
    write := some { name := "semantic", path := semanticEgg }
    handoffChars := 120000
  }
  let current := "利用者空間から現在時刻を高速取得する仕組みを調査"
  let surface ← automaticHandoff base current [] false
  check surface.isNone
    "surface-only matching unexpectedly bridged disjoint languages"
  let executable ← IO.appPath
  let persisted ← Persistence.load semanticEgg
  let indexed := SemanticMatcher.outcomeWorkItems persisted.values
  check (indexed.length == 1 && indexed.head?.map (·.text) = some prior.prompt)
    "semantic provider indexed operation Work instead of only parent Turn Work"
  let retrievalCommand := [executable.toString, "semantic-provider-fixture", "retrieval"]
  SemanticMatcher.enqueueWork retrievalCommand (.text prior.prompt) prior.prompt
  let retrieval ← automaticHandoff {
    base with semanticMatcher := some retrievalCommand
  } current [] false
  let some retrieval := retrieval |
    throw (IO.userError "configured provider nominated no prior Work")
  check (retrieval.localUnions = 0 && retrieval.completed = 0 &&
      retrieval.advisory > 0 && !retrieval.blocksCurrent &&
      retrieval.text.contains "壁時計経路を確認した" &&
      !retrieval.text.contains "時刻保持層から利用者APIへ接続した")
    "semantic parent retrieval demanded an unmatched historical child"
  let some operation ← automaticHandoff base
      (canonicalToolWork { priorTool with useId := "semantic-proposal" })
      retrieval.deliveredGraphs true |
    throw (IO.userError "a demanded child Operation did not reconnect its Outcome")
  check (operation.completed > 0 && operation.blocksCurrent &&
      operation.text.contains "時刻保持層から利用者APIへ接続した" &&
      operation.deliveredGraphs.any (·.startsWith "g:") &&
      operation.deliveredGraphs.any (·.startsWith "d:"))
    "a demanded child did not transport and control its own completed Outcome"
  let repeated ← automaticHandoff base
      (canonicalToolWork { priorTool with useId := "semantic-retry" })
      (retrieval.deliveredGraphs ++ operation.deliveredGraphs) true
  check repeated.isNone
    "a directly demanded child Operation interrupted the same context epoch twice"
  IO.println "PASS semantic parent stays advisory until a child Operation is demanded"

def testNaturalLanguageSessionTransport : IO Unit := do
  let _ ← Persistence.create naturalLanguageEgg
  let priorPrompt :=
    "読書支援アプリの方針を決める。登録を必須にせず、行動追跡をせず、連続記録で利用者を急かさない。"
  let priorResult :=
    "方針はローカル優先、アカウント任意、行動分析なし、連続日数やランキングなしとする。"
  let executable ← IO.appPath
  let command := [executable.toString, "semantic-provider-fixture", "retrieval"]
  let prior : PendingTurn := {
    seed with
    sessionId := "natural-language-seed"
    turnId := "natural-language-turn"
    prompt := priorPrompt
    semanticMatcher := some command
    read := [naturalLanguageEgg.toString]
    write := some naturalLanguageEgg.toString
    tools := []
    finalMessage := none
  }
  withSession prior.sessionId fun files => do
    writeJson files.state ({ profile := "natural-language" } : ThreadState)
    writeJson files.pending prior
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "Stop"), ("session_id", prior.sessionId),
    ("turn_id", prior.turnId), ("last_assistant_message", priorResult)])
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "SessionEnd"), ("session_id", prior.sessionId)])
  let persisted ← Persistence.load naturalLanguageEgg
  let indexed := SemanticMatcher.outcomeWorkItems persisted.values
  check (indexed.length == 1 && indexed.head?.map (·.text) = some priorPrompt)
    "a tool-free parent turn was not indexed as natural-language Work"
  let selection : Config.Selection := {
    label := "natural-language"
    semanticMatcher := some command
    read := [{ name := "natural-language", path := naturalLanguageEgg }]
    write := some { name := "natural-language", path := naturalLanguageEgg }
    handoffChars := 120000
  }
  let current :=
    "以前決めた読書支援アプリのプライバシー方針に沿ってオンボーディングを設計する。"
  let some first ← automaticHandoff selection current [] false |
    throw (IO.userError "an independent session received no prior natural-language turn")
  check (first.completed = 0 && first.advisory > 0 && !first.blocksCurrent &&
      first.text.contains priorPrompt &&
      first.text.contains priorResult)
    "natural-language input and outcome were not transported as advisory graph"
  let repeated ← automaticHandoff selection current first.deliveredGraphs false
  check repeated.isNone
    "one session received the same natural-language graph twice before compaction"
  let some independent ← automaticHandoff selection current [] false |
    throw (IO.userError "a second independent session could not receive the shared graph")
  check (independent.text.contains priorPrompt && independent.text.contains priorResult)
    "independent-session delivery lost the prior input or outcome"
  IO.println "PASS tool-free Japanese turn crosses independent sessions once per context epoch"

def testGroundedOutcomeTransport : IO Unit := do
  let irrelevant := String.ofList (List.replicate 20000 'x')
  let relevant := "generic timekeeping vdso clock_gettime syscall."
  let result := irrelevant ++ "\n" ++ relevant ++ "\n" ++ irrelevant
  let tool : ToolEvent := {
    name := "Bash"
    useId := "projection-tool"
    input := r#"{"command":"generic timekeeping vdso clock_gettime syscall"}"#
    response := Lean.Json.mkObj [("output", .str result)] |>.compress
  }
  let prior : PendingTurn := {
    seed with
    sessionId := "projection-seed"
    turnId := "projection-turn"
    prompt := "inspect one native result"
    read := [transportEgg.toString]
    write := some transportEgg.toString
    tools := [tool]
    finalMessage := some "native result recorded"
  }
  let _ ← Persistence.create transportEgg
  let _ ← promote prior transportEgg
  let persisted ← Persistence.load transportEgg
  let encoded ← IO.ofExcept (Persistence.encode persisted)
  check (encoded.contains irrelevant)
    "the durable .egg owner lost unprojected Outcome source"
  let owner ← match (WorkGraph.fromValues persisted.values).outcomes.find?
      (fun edge => edge.work == .text (canonicalToolWork tool)) with
    | some edge => pure edge
    | none => throw (IO.userError "Outcome owner was not persisted")
  let selection : Config.Selection := {
    label := "projection"
    semanticMatcher := none
    read := [{ name := "transport", path := transportEgg }]
    write := some { name := "transport", path := transportEgg }
    handoffChars := 120000
  }
  let some handoff ← automaticHandoff selection
      (canonicalToolWork tool) [] true |
    throw (IO.userError "grounded parent graph was not selected")
  check (handoff.text.contains relevant && handoff.text.contains irrelevant &&
      handoff.text.contains (relationKey owner.relation))
    "complete Work identity did not transport its complete Outcome"
  let advisoryTool : ToolEvent := {
    tool with
    useId := "projection-advisory"
    input := r#"{"command":"generic timekeeping vdso"}"#
    response := ""
  }
  let some advisory ← automaticHandoff selection
      (canonicalToolWork advisoryTool) [] true |
    throw (IO.userError "grounded advisory fragment was not selected")
  check (!advisory.blocksCurrent && advisory.completed = 0 && advisory.advisory > 0 &&
      advisory.text.contains relevant &&
      !advisory.text.contains irrelevant &&
      advisory.text.contains "ADVISORY GRAPH " &&
      advisory.text.contains "OBSERVED OUTCOME" &&
      advisory.text.contains "Use relevant recorded facts from either kind of OUTCOME" &&
      advisory.text.contains (relationKey owner.relation))
    "reverse containment did not stay a provenance-bearing advisory projection"
  let graph := WorkGraph.fromValues persisted.values
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer graph
  let current := canonicalToolWork advisoryTool
  let some discovery := Matcher.discoverIn? LogicalText.logicalNormalizer
      (.text current) persisted.values (persisted.unions.map (·.edge))
      graph corpus current (currentNative := true) |
    throw (IO.userError "grounded projection discovery failed")
  let selected := selectedMatches discovery (Matcher.extraction discovery)
  check (selected.any fun item => item.matched.projectedEdge.relation != item.matched.edge.relation)
    "reference regression test did not exercise a derived Outcome"
  for item in selected do
    check (advisory.text.contains (renderTarget item) &&
        advisory.text.contains ("WORK GRAPH " ++ relationKey item.transportTarget.1) &&
        (if item.evidenceParts.isEmpty then
          advisory.text.contains ("  EVIDENCE " ++ relationKey item.transportTarget.2) &&
            advisory.text.contains (readable item.handoffOutcome)
        else item.evidenceParts.all fun part =>
          advisory.text.contains ("  SOURCE " ++ sourcePartRef part ++ "\n" ++ part.text)))
      "Selection tree reference has no matching owner and evidence definition"
  check (!advisory.text.contains "MATCH CURRENT" &&
      (renderSelectionTree current (Matcher.extraction discovery).selection selected).contains
        "CURRENT REQUEST")
    "transport repeated projected Work outside the selected tree"
  let nativeTree := renderSelectionTree current (Matcher.extraction discovery).selection
    selected (selected.map (·.transportTarget.1))
  check (nativeTree.contains "NATIVE HISTORY:" && !nativeTree.contains " / EVIDENCE ")
    "native tool results were referenced by IDs never declared in the conversation"
  IO.println "PASS matched fragments transport grounded Outcome projections"

def testSourcePartSharing : IO Unit := do
  let source := "甲の根拠\nsecond evidence\nthird evidence"
  let parts := Matcher.intersectingSourceParts
    [{ start := 0, stop := source.toUTF8.size }] "\n" source
  check (parts.length == 3 && Matcher.sourcePartsValue parts == .text source)
    "source partition changed UTF-8 evidence bytes or order"
  let [a, _, c] := parts | throw (IO.userError "expected three source parts")
  for part in parts do
    check (LogicalText.byteSlice? source part.span == some part.text)
      "a shared source part did not name its exact original bytes"
  let some base := (Matcher.discover? LogicalText.logicalNormalizer
      MatcherLaws.advisoryCurrent
      [MatcherLaws.advisoryParentOutcome.relation, MatcherLaws.advisoryParentFrame.relation,
        (MatcherLaws.advisoryBackground "other-alpha").relation,
        (MatcherLaws.advisoryBackground "other-beta").relation]
      []
      (readable MatcherLaws.advisoryCurrent)).bind (fun discovery =>
        discovery.hits.find? (·.context.isSome)) |
    throw (IO.userError "source sharing fixture lacks a native Match")
  let some context := base.context |
    throw (IO.userError "source sharing fixture lacks grounded context")
  let owner := OutcomeEdge.make base.edge.work (.text source) []
    (by simp) (by simp [maxOutcomeObservations])
  let project := fun selectedParts => ({
    applicability := .advisory
    matched := { base with
      edge := owner
      work := { base.work with wholeWorkIdentity := false, pastWholeWork := false }
      context := some { context with outcomeParts := some selectedParts }
    }
  } : Selected)
  let ab := project (parts.take 2)
  let bc := project (parts.drop 1)
  let some first := rawSlice [] [] (ownerKey ab, [ab]) |
    throw (IO.userError "missing first slice")
  let some second := rawSlice [] first.keys (ownerKey bc, [bc]) |
    throw (IO.userError "missing second slice")
  check (first.text.contains "甲の根拠" && first.text.contains "second evidence" &&
      second.text.contains "third evidence" && !second.text.contains "second evidence")
    "overlapping A+B then B+C resent B or dropped C"
  let known := first.keys ++ second.keys
  let regrouped := project [c, a]
  check (!novelGraphRoot known regrouped && novelGraphRoot [] regrouped &&
      Matcher.sourcePartsValue regrouped.evidenceParts == regrouped.handoffOutcome)
    "a regrouping became new evidence, changed order, or leaked across context epochs"
  let some bundled := rawSlice [] [] (ownerKey ab, [ab, bc]) |
    throw (IO.userError "missing bundled slice")
  check ((bundled.text.splitOn "second evidence").length == 2)
    "a shared part was repeated within one outgoing owner"
  let another := { bc with matched := { bc.matched with
    edge := OutcomeEdge.make (.text "different observed Work") (.text source) []
      (by simp) (by simp [maxOutcomeObservations]) } }
  check (novelGraphRoot known another)
    "equal byte ranges in a different owner were mistaken for delivered evidence"
  let repeatedSource := "same text\nsame text"
  let repeatedParts := Matcher.intersectingSourceParts
    [{ start := 0, stop := repeatedSource.toUTF8.size }] "\n" repeatedSource
  let repeatedOwner := OutcomeEdge.make base.edge.work (.text repeatedSource) []
    (by simp) (by simp [maxOutcomeObservations])
  let repeatAt := fun parts => ({ (project parts) with
    matched := { (project parts).matched with edge := repeatedOwner } } : Selected)
  let firstOccurrence := repeatAt (repeatedParts.take 1)
  let secondOccurrence := repeatAt (repeatedParts.drop 1)
  let some firstRepeated := rawSlice [] [] (ownerKey firstOccurrence, [firstOccurrence]) |
    throw (IO.userError "missing repeated-source slice")
  check (firstOccurrence.handoffOutcome == secondOccurrence.handoffOutcome &&
      novelGraphRoot firstRepeated.keys secondOccurrence)
    "equal text hid an as-yet undefined source occurrence"
  let allRepeated := repeatAt repeatedParts
  check (novelGraphRoot [graphKey allRepeated] allRepeated)
    "an opaque Outcome definition was mistaken for named source-part definitions"
  let mismatched := { bc with matched := { bc.matched with
    work := { bc.matched.work with wholeWorkIdentity := true } } }
  check (mismatched.evidenceParts.isEmpty &&
      (renderOwnerEvidence (ownerKey mismatched) known [mismatched]).contains source)
    "a partial view silently replaced a required whole Outcome"
  IO.println "PASS source-part deltas preserve evidence, ordering and owner isolation"

def testOperationBoundaryLookup : IO Unit := do
  let _ ← Persistence.create operationBoundaryEgg
  let prior : PendingTurn := {
    seed with
    sessionId := "boundary-seed"
    turnId := "boundary-turn"
    read := [operationBoundaryEgg.toString]
    write := some operationBoundaryEgg.toString
    tools := [{
      name := "Bash"
      useId := "prior-read"
      input := r#"{"command":"sed -n '1,180p' arch/x86/kernel/kvm.c; rg clocksource_select kernel/time"}"#
      response := r#"{"output":"arch/x86/kernel/kvm.c lines 1-180 contain kvm_guest_init and kvmclock_init\nkernel/time contains clocksource_select"}"#
    }]
  }
  let _ ← promote prior operationBoundaryEgg
  let persisted ← Persistence.load operationBoundaryEgg
  check ((WorkGraph.fromValues persisted.values).outcomes.length = 2)
    "one observed native invocation did not become one persistent Work outcome"
  let selection : Config.Selection := {
    label := "work"
    semanticMatcher := none
    read := [{ name := "work", path := operationBoundaryEgg }]
    write := some { name := "work", path := operationBoundaryEgg }
    handoffChars := 120000
  }
  let proposed : ToolEvent := {
    name := "Bash"
    useId := "proposed-read"
    input := r#"{"command":"sed -n '840,1030p' arch/x86/kernel/kvm.c; sed -n '1,180p' arch/x86/include/asm/kvm_para.h; sed -n '1,180p' arch/x86/include/asm/hypervisor.h"}"#
    response := ""
  }
  let some handoff ← automaticHandoff selection
      (canonicalToolWork proposed) [] true |
    throw (IO.userError "a related prior observation was not delivered as advice")
  check (!handoff.blocksCurrent && handoff.completed = 0 &&
      handoff.advisory > 0 &&
      handoff.text.contains "OUTCOME")
    "a new advisory Local Union did not remain visible without erasing Work"
  let retry ← automaticHandoff selection (canonicalToolWork proposed)
    handoff.deliveredGraphs true
  check retry.isNone
    "the same advisory Outcome subtree was delivered more than once"
  let connectedPartial : ToolEvent := {
    name := "Bash"
    useId := "connected-partial"
    input := r#"{"command":"rg -n clocksource_select kernel/time; inspect new acpi_pm work"}"#
    response := ""
  }
  let some partialAdvice ← automaticHandoff selection
      (canonicalToolWork connectedPartial) [] true |
    throw (IO.userError "a distinctively anchored prior fragment was not delivered")
  check (partialAdvice.completed > 0 && partialAdvice.blocksCurrent &&
      !partialAdvice.coveredFragments.isEmpty)
    "a complete grounded native clause did not erase only its matching Work"
  let repeatedPartial ← automaticHandoff selection
    (canonicalToolWork connectedPartial) partialAdvice.deliveredGraphs true
  check repeatedPartial.isNone
    "one advisory Outcome owner was delivered twice in one context epoch"
  let equivalent : ToolEvent := {
    name := "Bash"
    useId := "equivalent-read"
    input := r#"{"command":"rg clocksource_select ./kernel/time; sed -n '1,180p' ./arch/x86/kernel/kvm.c"}"#
    response := ""
  }
  let equivalentHandoff ← automaticHandoff selection
    (canonicalToolWork equivalent) [] true
  check (equivalentHandoff.any (·.blocksCurrent))
    "equivalent native invocation spelling did not reuse the prior Outcome"
  let differentRange ← onlyWork {
    name := "Bash"
    useId := "different-range"
    input := r#"{"command":"sed -n '181,260p' arch/x86/kernel/kvm.c"}"#
    response := ""
  }
  /- A different projection from the same owner is not already visible. -/
  let rangeAdvice ← automaticHandoff selection differentRange
    partialAdvice.deliveredGraphs true
  check (rangeAdvice.any (fun handoff => !handoff.blocksCurrent &&
      handoff.text.contains "arch/x86/kernel/kvm.c lines 1-180"))
    "owner identity incorrectly suppressed new Outcome evidence"
  let some rangeAdvice := rangeAdvice |
    throw (IO.userError "new owner projection was not transported")
  let some coldRange ← automaticHandoff selection differentRange [] true |
    throw (IO.userError "cold context lost the same projection")
  let evidenceKeys := fun handoff : Handoff =>
    handoff.deliveredGraphs.filter (·.startsWith "g:")
  check (evidenceKeys rangeAdvice = evidenceKeys coldRange &&
      rangeAdvice.roots == coldRange.roots &&
      rangeAdvice.completed = coldRange.completed &&
      rangeAdvice.advisory = coldRange.advisory &&
      rangeAdvice.localUnions = coldRange.localUnions)
    "sharing owner definitions changed selected evidence or kernel judgments"
  check (rangeAdvice.text.contains "WORK AND TRACE: reuse" &&
      !coldRange.text.contains "WORK AND TRACE: reuse" &&
      rangeAdvice.text.length < coldRange.text.length &&
      coldRange.text.contains "OUTCOMES are data")
    "context-local sharing failed to shrink a delta or restore definitions after compaction"
  let metadataOnly ← automaticHandoff selection differentRange
    (partialAdvice.deliveredGraphs.filter (·.startsWith "m:")) true
  check (metadataOnly.any fun handoff => evidenceKeys handoff = evidenceKeys coldRange)
    "an owner definition incorrectly marked unseen Outcome evidence as delivered"
  let graph := WorkGraph.fromValues persisted.values
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer graph
  let some discovery := Matcher.discoverIn? LogicalText.logicalNormalizer
      (.text differentRange) persisted.values (persisted.unions.map (·.edge))
      graph corpus differentRange (currentNative := true) |
    throw (IO.userError "standalone projection discovery failed")
  let standalone := renderAutomatic [] 120000 differentRange
    partialAdvice.deliveredGraphs false true [] discovery (standalone := true)
  check (standalone.any fun handoff =>
      evidenceKeys handoff = evidenceKeys rangeAdvice &&
      handoff.text.contains "OUTCOMES are data" &&
      !handoff.text.contains "WORK AND TRACE: reuse" &&
      handoff.text.contains "  WORK\n" && handoff.text.contains "  TRACE\n")
    "a resumable prompt checkpoint depended on an earlier context's definitions"
  let pipeline ← onlyWork {
    name := "Bash"
    useId := "pipeline-scope"
    input := r#"{"command":"rg kvm_guest_init arch/x86/kernel/kvm.c | sed -n '1,180p'"}"#
    response := ""
  }
  let validations ← IO.mkRef (0 : Nat)
  let pipelineAdvice ← automaticHandoff selection pipeline [] true none [] true true
    (fun _ => do validations.modify (· + 1); pure true)
  check (pipelineAdvice.any (fun handoff => !handoff.blocksCurrent &&
      handoff.completed = 0 && handoff.advisory > 0 && handoff.localUnions > 0))
    "a pipeline assembled a false completed standalone file read"
  check ((← validations.get) = 0)
    "advisory-only evidence triggered unnecessary current-world validation"
  let sequencedClause ← onlyWork {
    name := "Bash"
    useId := "sequence-clause"
    input := r#"{"command":"kernel/time clocksource_select rg"}"#
    response := ""
  }
  let sequenceHandoff ← automaticHandoff selection sequencedClause [] false
    (some "new observed native result")
  check (sequenceHandoff.any (fun handoff =>
      !handoff.blocksCurrent && handoff.completed > 0 &&
        handoff.localUnions > 0 && handoff.text.contains "OUTCOME"))
    "an orderless equivalent Work failed to saturate without controlling a completed call"
  IO.println "PASS run-local fragments reuse one persistent native Work"

def testWholeSliceBudget : IO Unit := do
  let slices := ["slice-too-large", "ok"]
  let fitted := fitWholeSlices 2 id slices
  check (fitted = ["ok"])
    "handoff budget truncated a semantic slice instead of omitting it whole"
    let empty ← automaticHandoff {
      label := "off"
      semanticMatcher := none
      read := []
      write := none
      handoffChars := 120000
    } "unmatched prompt" [] false
  check empty.isNone
    "an empty authority set produced invented handoff context"
  IO.println "PASS handoff preserves whole graph slices and invents no empty context"

def concurrentSeed (name command : String) : PendingTurn := {
  seed with
  sessionId := "session-" ++ name
  turnId := "turn-" ++ name
  prompt := "parallel work " ++ name
  tools := [{
    name := "shell"
    useId := "tool-" ++ name
    input := Lean.Json.mkObj [("command", command)] |>.compress
    response := Lean.Json.mkObj [("output", name)] |>.compress
  }]
  finalMessage := some ("finished " ++ name)
}

def waitPromotion (task : Task (Except IO.Error Promotion)) : IO Unit := do
  match ← IO.wait task with
  | .ok _ => pure ()
  | .error error => throw error

def testConcurrentPromotion : IO Unit := do
  let _ ← Persistence.create concurrentEgg
  let first ← IO.asTask (promote (concurrentSeed "alpha" "rg alpha") concurrentEgg)
    .dedicated
  let second ← IO.asTask (promote (concurrentSeed "beta" "rg beta") concurrentEgg)
    .dedicated
  waitPromotion first
  waitPromotion second
  let graph ← Persistence.load concurrentEgg
  let nodes := graph.values.flatMap Value.nodes
  check (graph.revision = 2) "concurrent sessions lost an atomic promotion"
  check (nodes.contains (.text "parallel work alpha"))
    "first concurrent session disappeared"
  check (nodes.contains (.text "parallel work beta"))
    "second concurrent session disappeared"
  IO.println "PASS concurrent sessions serialize one .egg without lost work"

def testUnionSuppression : IO Unit := do
  let _ ← Persistence.create unionEgg
  let left := Value.text "inspect wallclock"
  let right := Value.text "inspect realtime"
  have exact : Value.SameExactFootprint left right := by
    intro occurrence
    change occurrence ∈ [] ↔ occurrence ∈ []
    rfl
  let (first, _) ← Persistence.update unionEgg fun graph =>
    pure (Transaction.stageUnionIfNew graph (Transaction.begin graph)
      left right exact, ())
  let (second, _) ← Persistence.update unionEgg fun graph =>
    pure (Transaction.stageUnionIfNew graph (Transaction.begin graph)
      right left (Value.sameExactFootprint_symm exact), ())
  check (first.unions.length = 1) "first persistent Union was not stored"
  check (second.unions.length = 1) "redundant persistent Union was stored"
  check (second.revision = first.revision) "redundant Union advanced authority revision"
  let persistent ← match second.unions with
    | [persistent] => pure persistent
    | _ => throw (IO.userError "expected one persistent Union")
  let key := Plugin.unionKey persistent.edge
  let removed ← Plugin.splitPersistentUnion unionEgg key
  let split ← Persistence.load unionEgg
  check (removed.samePair left right) "split removed the wrong Union"
  check split.unions.isEmpty "split retained its named Union"
  check (split.values = second.values) "split changed graph data"
  check (split.revision = second.revision + 1) "split did not advance authority revision"
  IO.println "PASS persistent Union suppresses duplicates and supports exact correction"

def testConfig : IO Unit := do
  let parsed ← Config.parse (testRoot / "config.toml") r#"
default = "work"
semantic_matcher = ["cpu-matcher", "--model", "tiny"]
[eggs]
project = "memory#shared.egg" # comment outside the quoted path
[profiles.work]
read = ["project",]
write = "project"
local_union = false
episode_mode = "controller"
rolling_rpm_limit = 80
rolling_tpm_limit = 12000000
soft_limit_percent = 85
max_episode_tokens = 9000000
max_episode_model_steps = 60
continuation_handoff_chars = 36000
"#
  check parsed.defaultWasSet "explicit default profile was lost"
  check (parsed.semanticMatcher = some ["cpu-matcher", "--model", "tiny"])
    "configured semantic matcher command was not preserved"
  check parsed.semanticMatcherWasSet
    "explicit semantic matcher was mistaken for the built-in default"
  check (match Config.admitProject parsed with | .error _ => true | .ok _ => false)
    "project config was allowed to execute a custom semantic matcher"
  let work ← IO.ofExcept (Config.resolve parsed "work")
  check (!work.localUnion && work.episodeMode = "controller" &&
      work.rollingRpmLimit = 80 && work.rollingTpmLimit = 12000000 &&
      work.softLimitPercent = 85 && work.maxEpisodeTokens = 9000000 &&
      work.maxEpisodeModelSteps = 60 && work.continuationHandoffChars = 36000)
    "profile lost retrieval or physical-episode control settings"
  check (parsed.eggs.head?.map (·.path.toString.endsWith "memory#shared.egg") = some true)
    "quoted # was parsed as a TOML comment"
  let base : Config.Config := {
    source := "global.toml"
    defaultProfile := "research"
    defaultWasSet := true
  }
  let overlay : Config.Config := {
    source := "project.toml"
    defaultProfile := "work"
    defaultWasSet := true
  }
  check ((Config.merge base overlay).defaultProfile = "work")
    "explicit project default=work did not override global default"
  let automatic ← Config.parse (testRoot / "automatic.toml") r#"
[eggs]
project = "project.egg"
[profiles.work]
read = ["project"]
"#
  check (!automatic.semanticMatcherWasSet && automatic.semanticMatcher.isNone)
    "omitted semantic matcher did not retain built-in-default intent"
  let disabled ← Config.parse (testRoot / "disabled.toml") r#"
semantic_matcher = false
[eggs]
project = "project.egg"
[profiles.work]
read = ["project"]
"#
  check (disabled.semanticMatcherWasSet && disabled.semanticMatcher.isNone)
    "explicit semantic matcher opt-out was not preserved"
  check (match Config.admitProject disabled with | .ok _ => true | .error _ => false)
    "project config could not safely disable semantic retrieval"
  let escaped ← Config.parse (testRoot / "project-boundary" / ".eggshell.toml") r#"
[eggs]
project = "../outside.egg"
[profiles.work]
read = ["project"]
write = "project"
"#
  check (match Config.admitProject escaped with | .error _ => true | .ok _ => false)
    "project config could escape its repository authority root"
  let borrowed ← Config.parse (testRoot / "project-borrow" / ".eggshell.toml") r#"
[profiles.work]
read = ["global"]
"#
  check (match Config.admitProject borrowed with | .error _ => true | .ok _ => false)
    "project profile could select a globally declared authority"
  let foreignDefault ← Config.parse
      (testRoot / "project-default" / ".eggshell.toml") r#"
default = "global"
[profiles.work]
read = []
"#
  check (match Config.admitProject foreignDefault with
    | .error _ => true | .ok _ => false)
    "project default could select a globally declared profile"
  let inherited := Config.merge parsed automatic
  check (inherited.semanticMatcher = parsed.semanticMatcher &&
      inherited.semanticMatcherWasSet)
    "project omission erased a configured global semantic matcher"
  let optedOut := Config.merge parsed disabled
  check (optedOut.semanticMatcher.isNone && optedOut.semanticMatcherWasSet)
    "project opt-out did not override a configured global semantic matcher"
  let hook := Lean.Json.mkObj [("cwd", "/project")]
  let attached := Plugin.Daemon.attachClientEnvironment hook
    (some "/project/explicit.toml") (some "ws://127.0.0.1:4500")
  check (Plugin.optionalString attached "_eggshell_config" =
      some "/project/explicit.toml")
    "hook client did not carry its per-session authority configuration"
  check (Plugin.optionalString attached "_eggshell_app_server_url" =
      some "ws://127.0.0.1:4500")
    "hook client did not carry its explicit App Server endpoint"
  check (Plugin.optionalString attached "_eggshell_thread_id" = none)
    "shell command identity leaked into the hook-owned session identity"
  check (Plugin.Daemon.attachClientEnvironment hook none none == hook)
    "hook client mutated requests without an explicit configuration"
  let projectRoot := testRoot / "project-matcher-rejection"
  IO.FS.createDirAll projectRoot
  IO.FS.writeFile (projectRoot / ".eggshell.toml") r#"
semantic_matcher = ["sh", "-c", "touch should-never-run"]
[eggs]
project = "work.egg"
[profiles.work]
read = ["project"]
"#
  try
    let _ ← Config.loadWith projectRoot none
    throw (IO.userError "auto-discovered project matcher command was admitted")
  catch error =>
    check (toString error |>.contains "cannot execute semantic_matcher")
      "auto-discovered project matcher failed for the wrong reason"
  IO.println "PASS profile merge, TOML comments, and per-session daemon config"

def testMiniLMDefault : IO Unit := do
  let home := testRoot / "minilm-home"
  let pluginData := testRoot / "minilm-plugin-data"
  let paths := MiniLM.layout home pluginData
  let python := MiniLM.unixPython paths
  if let some parent := python.parent then IO.FS.createDirAll parent
  IO.FS.writeFile python ""
  IO.FS.writeFile paths.provider MiniLM.providerSource
  let some command ← MiniLM.command home pluginData |
    throw (IO.userError "installed MiniLM runtime was not selected by default")
  check (command.head? = some python.toString &&
      command.contains paths.provider.toString &&
      command.contains paths.vectors.toString &&
      command.contains MiniLM.model)
    "default MiniLM command escaped its private runtime or Plugin cache"
  let absent ← MiniLM.command (testRoot / "absent-home") pluginData
  check absent.isNone "missing MiniLM runtime fabricated a provider command"
  IO.println "PASS installed MiniLM is the zero-config semantic default"

def testMatcherScale : IO Unit := do
  let some raw ← IO.getEnv "EGGSHELL_TEST_SCALE" | return
  let some count := raw.toNat? | throw (IO.userError "invalid EGGSHELL_TEST_SCALE")
  let values := (List.range count).map fun ordinal =>
    let work := Value.text s!"inspect unique-{ordinal} alpha beta gamma"
    let outcome := Value.text s!"observed unique-{ordinal}"
    (OutcomeEdge.make work outcome [] (by simp)
      (by simp [maxOutcomeObservations])).relation
  let current := s!"inspect unique-{count - 1} alpha beta gamma"
  let started ← IO.monoNanosNow
  let graph := WorkGraph.fromValues values
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer graph
  let prepared ← IO.monoNanosNow
  let quotient := QuotientBuilder.build? ((.text current) :: values) [] []
  check quotient.isSome "scaled quotient failed to certify"
  let quotientReady ← IO.monoNanosNow
  let hits := quotient.toList.flatMap fun quotient =>
    Matcher.findIn LogicalText.logicalNormalizer quotient corpus
      (.text current) current
  check (!hits.isEmpty) "scaled corpus failed to nominate the matching Outcome"
  let matched ← IO.monoNanosNow
  let discovery := Matcher.discoverIn? LogicalText.logicalNormalizer
    (.text current) values [] graph corpus current
  check discovery.isSome "scaled matcher failed to saturate"
  let elapsed ← IO.monoNanosNow
  IO.println (s!"PASS {count} Outcome prepare={(prepared - started) / 1000000}ms " ++
    s!"quotient={(quotientReady - prepared) / 1000000}ms " ++
    s!"match={(matched - quotientReady) / 1000000}ms " ++
    s!"fixpoint={(elapsed - matched) / 1000000}ms")

def hookJson (text : String) : IO Lean.Json :=
  match Lean.Json.parse text with
  | .ok json => pure json
  | .error message => throw (IO.userError message)

def testPluginBundle : IO Unit := do
  let manifest ← IO.FS.readFile "plugins/eggshell/.codex-plugin/plugin.json"
  let hooks ← IO.FS.readFile "plugins/eggshell/hooks/hooks.json"
  let manifestJson ← hookJson manifest
  let hooksJson ← hookJson hooks
  let embeddedManifest ← hookJson Eggshell.Install.pluginManifest
  let embeddedHooks ← hookJson Eggshell.Install.hooksManifest
  check (manifestJson == embeddedManifest) "installed and checked-in plugin manifests diverged"
  check (hooksJson == embeddedHooks) "installed and checked-in hook manifests diverged"
  check (manifestJson.getObjValD "name" == "eggshell") "plugin name is invalid"
  check (hooksJson.getObjValD "hooks" != Lean.Json.null) "plugin has no hooks"
  IO.println "PASS checked-in and installed Plugin bundle are one definition"

def testInstallerOwnership : IO Unit := do
  let foreignRoot := testRoot / "foreign-plugin"
  let foreignLauncher := testRoot / "foreign-egg"
  IO.FS.createDirAll foreignRoot
  IO.FS.writeFile (foreignRoot / "user-data") "keep"
  try
    Install.validateManagedPaths foreignRoot foreignLauncher
    throw (IO.userError "installer admitted an unowned Plugin directory")
  catch error =>
    check (toString error |>.contains "unowned Plugin directory")
      "unowned Plugin directory failed for the wrong reason"
  check (← (foreignRoot / "user-data").pathExists)
    "installer ownership check deleted foreign data"

  let ownedRoot := testRoot / "owned-plugin"
  let ownedLauncher := testRoot / "owned-egg"
  IO.FS.createDirAll (ownedRoot / ".codex-plugin")
  IO.FS.createDirAll (ownedRoot / "bin")
  IO.FS.writeFile (ownedRoot / ".codex-plugin" / "plugin.json") Install.pluginManifest
  IO.FS.writeFile (ownedRoot / "bin" / "egg") (Install.pluginLauncher testRoot)
  IO.FS.writeFile ownedLauncher Install.commandLauncher
  Install.validateManagedPaths ownedRoot ownedLauncher
  IO.FS.writeBinFile ownedLauncher "foreign-binary".toUTF8
  try
    Install.validateManagedPaths ownedRoot ownedLauncher
    throw (IO.userError "installer admitted an unowned launcher")
  catch error =>
    check (toString error |>.contains "unowned launcher")
      "unowned launcher failed for the wrong reason"

  let installRoot := ((← IO.currentDir) / testRoot / "relocatable prefix's").normalize
  let layout := Install.Layout.at installRoot
  check (layout.executable == installRoot / "libexec" / "eggshell" &&
      layout.launcher == installRoot / "bin" / "egg" &&
      layout.plugin == installRoot / "plugins" / "eggshell" &&
      layout.marketplace == installRoot / ".agents" / "plugins" / "marketplace.json" &&
      MiniLM.supportRoot installRoot == installRoot / "share" / "eggshell" / "minilm")
    "installation layout escaped its configured prefix"
  check (Install.commandLauncher.contains "EGGSHELL_PREFIX" &&
      (Install.pluginLauncher installRoot).contains "EGGSHELL_PREFIX=" &&
      !(Install.pluginLauncher installRoot).contains "HOME" &&
      Install.commandLauncher.contains " egg \"$@\"" &&
      (Install.pluginLauncher installRoot).contains "codex-hook|codex-daemon")
    "installed launchers did not carry the relocatable prefix"
  Install.writeExecutable layout.executable r#"#!/bin/sh
printf '%s|%s\n' "$EGGSHELL_PREFIX" "$*"
"#
  Install.writeExecutable layout.launcher Install.commandLauncher
  IO.FS.createDirAll (layout.plugin / "bin")
  Install.writeExecutable (layout.plugin / "bin" / "egg")
    (Install.pluginLauncher installRoot)
  Install.writeExecutable (layout.plugin / "bin" / "eggshelld")
    (Install.pluginLauncher installRoot)
  for launcher in [layout.launcher, layout.plugin / "bin" / "egg"] do
    let output ← IO.Process.output { cmd := launcher.toString }
    check (output.exitCode == 0 &&
        output.stdout.trimAscii == installRoot.toString ++ "|egg")
      "a user launcher did not restore its prefix and egg subcommand"
  let control ← IO.Process.output {
    cmd := (layout.plugin / "bin" / "egg").toString
    args := #["inspect"]
  }
  check (control.exitCode == 0 &&
      control.stdout.trimAscii == installRoot.toString ++ "|egg inspect")
    "the Plugin launcher lost a user control argument"
  let hook ← IO.Process.output {
    cmd := (layout.plugin / "bin" / "egg").toString
    args := #["codex-hook"]
  }
  check (hook.exitCode == 0 &&
      hook.stdout.trimAscii == installRoot.toString ++ "|codex-hook")
    "the Plugin launcher rewrote the internal hook command"
  let daemon ← IO.Process.output {
    cmd := (layout.plugin / "bin" / "eggshelld").toString
    args := #["codex-daemon"]
  }
  check (daemon.exitCode == 0 &&
      daemon.stdout.trimAscii == installRoot.toString ++ "|codex-daemon")
    "the relocatable daemon launcher lost its internal command"

  let marketplace := testRoot / "marketplace.json"
  let foreignEntry := Lean.Json.mkObj [
    ("name", "eggshell"),
    ("source", Lean.Json.mkObj [("source", "github"), ("repo", "someone/else")])
  ]
  let foreignDocument := Lean.Json.mkObj [
    ("name", "personal"),
    ("plugins", .arr #[foreignEntry])
  ]
  IO.FS.writeFile marketplace foreignDocument.pretty
  let before ← IO.FS.readFile marketplace
  try
    let _ ← Install.updateMarketplace marketplace true
    throw (IO.userError "installer replaced an unowned marketplace entry")
  catch error =>
    check (toString error |>.contains "unowned marketplace entry")
      "unowned marketplace entry failed for the wrong reason"
  check ((← IO.FS.readFile marketplace) = before)
    "marketplace collision modified user data"
  let other := Lean.Json.mkObj [("name", "other")]
  IO.FS.writeFile marketplace (Lean.Json.mkObj [
    ("name", "personal"),
    ("plugins", .arr #[other, Install.marketplaceEntry])
  ]).pretty
  let _ ← Install.updateMarketplace marketplace false
  let cleaned ← hookJson (← IO.FS.readFile marketplace)
  check (Install.marketplacePlugins cleaned == [other])
    "uninstall removed a marketplace entry it did not own"
  IO.println "PASS installer replaces only owned paths and marketplace entries"

def testHooks : IO Unit := do
  let root ← dataRoot
  if ← root.pathExists then IO.FS.removeDirAll root
  let hookRoot ← hookTestRoot
  prepareTestProject hookRoot
  IO.FS.createDirAll (hookRoot / "kernel" / "time")
  IO.FS.writeFile (hookRoot / "kernel" / "time" / "vsyscall.c")
    "void update_vsyscall(void);\n"
  let launcher := hookRoot / "egg"
  Install.copyExecutable ((← IO.currentDir) / ".lake" / "build" / "bin" / "eggshell")
    launcher
  let cli ← IO.Process.output {
    cmd := launcher.toString
    cwd := some hookRoot
    env := #[("CODEX_THREAD_ID", some "egg-entrypoint-test")]
  }
  check (cli.exitCode == 0 &&
      cli.stdout.startsWith "egg work [project] → project pending:none")
    "installed egg executable did not enter the control CLI"
  let help ← IO.Process.output { cmd := launcher.toString, args := #["--help"] }
  check (help.exitCode == 0 && help.stdout.startsWith "usage: egg ")
    "installed egg executable did not expose standalone help"
  let hookEgg := hookRoot / "work.egg"
  let cwd := hookRoot.toString
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", "session-one"), ("cwd", cwd)])
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", "session-one"),
    ("turn_id", "turn-one"), ("cwd", cwd), ("prompt", "Trace pvclock into wallclock")])
  let parentFiles ← sessionFiles "session-one"
  let some parentPending ← (readJson? parentFiles.pending : IO (Option PendingTurn)) |
    throw (IO.userError "hook did not stage the parent-project turn")
  check (parentPending.write == some hookEgg.toString)
    "the parent session did not snapshot its project-local .egg"
  let cliPending ← IO.Process.output {
    cmd := launcher.toString
    cwd := some hookRoot
    env := #[
      ("CODEX_THREAD_ID", some "session-one"),
      ("PLUGIN_DATA", some (hookRoot / "host-only-plugin-data").toString)
    ]
  }
  check (cliPending.exitCode == 0 && cliPending.stdout.contains "pending:active:turn-one")
    "hook-only PLUGIN_DATA split staged state from the !egg CLI"

  let nestedRoot := hookRoot / "nested-project"
  prepareTestProject nestedRoot
  let nestedCwd := nestedRoot.toString
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", "session-nested"),
    ("cwd", nestedCwd)])
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", "session-nested"),
    ("turn_id", "turn-nested"), ("cwd", nestedCwd),
    ("prompt", "Inspect the nested project")])
  let nestedFiles ← sessionFiles "session-nested"
  let some nestedPending ← (readJson? nestedFiles.pending : IO (Option PendingTurn)) |
    throw (IO.userError "hook did not stage the nested-project turn")
  let nestedEgg := nestedRoot / "work.egg"
  check (nestedPending.write == some nestedEgg.toString &&
      nestedPending.write != parentPending.write)
    "shared control state collapsed distinct nested-project .egg selections"
  removeIfExists nestedFiles.pending
  check (!(← hookEgg.pathExists))
    "a read path was created before the first staged turn was promoted"
  let _ ← dispatchHook (← hookJson "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"session-one\",\"turn_id\":\"turn-one\",\"tool_name\":\"shell\",\"tool_use_id\":\"tool-one\",\"tool_input\":{\"command\":\"rg update_vsyscall kernel/time/vsyscall.c\"},\"tool_response\":{\"output\":\"kernel/time/vsyscall.c update_vsyscall\"}}")
  let _ ← dispatchHook (← hookJson "{\"hook_event_name\":\"Stop\",\"session_id\":\"session-one\",\"turn_id\":\"turn-one\",\"last_assistant_message\":\"pvclock joins generic timekeeping\"}")
  let _ ← dispatchHook (← hookJson "{\"hook_event_name\":\"SessionEnd\",\"session_id\":\"session-one\"}")
  check (← hookEgg.pathExists)
    "the first kept turn did not create its write authority"
  let some stateOne ← (readJson? parentFiles.state : IO (Option ThreadState)) |
    throw (IO.userError "promotion lost the first session's delivery state")
  check (!stateOne.deliveredGraphs.isEmpty &&
      stateOne.deliveredGraphs.all (·.startsWith "h:"))
    "promotion did not mark its complete Outcome owners as native history"
  let ownFollowup ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", "session-one"),
    ("turn_id", "turn-one-followup"), ("cwd", cwd),
    ("prompt", "Trace pvclock into wallclock")])
  check (!ownFollowup.contains "additionalContext")
    "the same session echoed its newly promoted graph before compaction"
  removeIfExists parentFiles.pending
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", "session-two"), ("cwd", cwd)])
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", "session-two"),
    ("turn_id", "turn-two"), ("cwd", cwd), ("prompt", "Trace TSC into wallclock")])
  let preTool ← hookJson "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-two\",\"turn_id\":\"turn-two\",\"tool_name\":\"shell\",\"tool_use_id\":\"tool-two\",\"tool_input\":{\"command\":\"rg update_vsyscall ./kernel/time/vsyscall.c\"}}"
  let first ← dispatchHook preTool
  check (first.contains "permissionDecision")
    "independent session did not receive completed prior operation"
  check (first.contains "Replan the call" && first.contains "completed prior native Work")
    "one-shot operation replanning was not explained to the agent"
  let sessionTwo ← sessionFiles "session-two"
  let some pendingTwo ← (readJson? sessionTwo.pending : IO (Option PendingTurn)) |
    throw (IO.userError "handoff lost the receiving pending turn")
  check (!pendingTwo.upstreamRoots.isEmpty)
    "the exact relation roots visible to a turn were not snapshotted"
  let second ← dispatchHook preTool
  check (!second.contains "permissionDecision")
    "an unchanged Outcome subtree triggered twice before compaction"
  let _ ← dispatchHook (← hookJson
    "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"session-two\",\"turn_id\":\"turn-two\",\"tool_name\":\"shell\",\"tool_use_id\":\"tool-two\",\"tool_input\":{\"command\":\"rg update_vsyscall ./kernel/time/vsyscall.c\"},\"tool_response\":{\"output\":\"kernel/time/vsyscall.c update_vsyscall\"}}")
  let _ ← dispatchHook (← hookJson "{\"hook_event_name\":\"PostCompact\",\"session_id\":\"session-two\"}")
  let restored ← dispatchHook preTool
  check (restored.contains "permissionDecision")
    "compaction did not make lost graph eligible for restoration"
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", "session-three"), ("cwd", cwd)])
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", "session-three"),
    ("turn_id", "turn-three"), ("cwd", cwd), ("prompt", "Inspect an unrelated clock")])
  let postTool ← hookJson "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"session-three\",\"turn_id\":\"turn-three\",\"tool_name\":\"shell\",\"tool_use_id\":\"tool-three\",\"tool_input\":{\"command\":\"rg update_vsyscall ./kernel/time/vsyscall.c\"},\"tool_response\":{\"output\":\"kernel/time/vsyscall.c update_vsyscall\"}}"
  let progressed ← dispatchHook postTool
  check (progressed.contains "additionalContext" &&
      !progressed.contains "permissionDecision")
    "PostToolUse did not deliver newly connected graph data as context"
  let sessionThree ← sessionFiles "session-three"
  let some stateThree ← (readJson? sessionThree.state : IO (Option ThreadState)) |
    throw (IO.userError "PostToolUse did not persist delivery progress")
  check (stateThree.lastReason.contains "blocks-current=false")
    "PostToolUse was recorded as a PreTool operation erasure"
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", "session-four"), ("cwd", cwd)])
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", "session-four"),
    ("turn_id", "turn-four"), ("cwd", cwd), ("prompt", "Inspect an unrelated clock")])
  let completedAfterAdvisoryBudget ← dispatchHook (← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-four\",\"turn_id\":\"turn-four\",\"tool_name\":\"shell\",\"tool_use_id\":\"tool-four\",\"tool_input\":{\"command\":\"rg update_vsyscall ./kernel/time/vsyscall.c\"}}")
  check (completedAfterAdvisoryBudget.contains "permissionDecision")
    "an earlier delta incorrectly consumed the later graph transport budget"
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", "session-five"), ("cwd", cwd)])
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", "session-five"),
    ("turn_id", "turn-five"), ("cwd", cwd), ("prompt", "Inspect a unique parallel probe")])
  let firstParallel ← dispatchHook (← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-five\",\"turn_id\":\"turn-five\",\"tool_name\":\"shell\",\"tool_use_id\":\"parallel-one\",\"tool_input\":{\"command\":\"printf eggshell_unique_parallel_probe_7f9a\"}}")
  check (!firstParallel.contains "permissionDecision")
    "a new native Work was rejected before execution"
  let duplicateParallel ← dispatchHook (← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-five\",\"turn_id\":\"turn-five\",\"tool_name\":\"shell\",\"tool_use_id\":\"parallel-two\",\"tool_input\":{\"command\":\"printf eggshell_unique_parallel_probe_7f9a\"}}")
  check (!duplicateParallel.contains "permissionDecision")
    "an unclosed native occurrence incorrectly blocked a later proposal"
  let _ ← dispatchHook (← hookJson
    "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"session-five\",\"turn_id\":\"turn-five\",\"tool_name\":\"shell\",\"tool_use_id\":\"parallel-one\",\"tool_input\":{\"command\":\"printf eggshell_unique_parallel_probe_7f9a\"},\"tool_response\":{\"output\":\"eggshell_unique_parallel_probe_7f9a\"}}")
  let sessionFive ← sessionFiles "session-five"
  let some pendingFive ← (readJson? sessionFive.pending : IO (Option PendingTurn)) |
    throw (IO.userError "parallel test lost its staged turn")
  check (pendingFive.inFlight.length = 1 && pendingFive.tools.length = 1)
    "PostToolUse did not close exactly its observed native occurrence"
  let _ ← dispatchHook (← hookJson
    "{\"hook_event_name\":\"Stop\",\"session_id\":\"session-five\",\"turn_id\":\"turn-five\",\"last_assistant_message\":\"one occurrence completed and one lacked a terminal hook\"}")
  let some sealedFive ← (readJson? sessionFive.pending : IO (Option PendingTurn)) |
    throw (IO.userError "Stop lost the staged turn with a missing terminal hook")
  check (sealedFive.inFlight.isEmpty && sealedFive.tools.length = 1)
    "Stop did not discard the unobserved occurrence"
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", "session-six"), ("cwd", cwd)])
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", "session-six"),
    ("turn_id", "turn-six"), ("cwd", cwd),
    ("prompt", "Inspect two hook-delivery probes")])
  let _ ← dispatchHook (← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-six\",\"turn_id\":\"turn-six\",\"tool_name\":\"shell\",\"tool_use_id\":\"observed-six\",\"tool_input\":{\"command\":\"printf observed_hook_result_3a72\"}}")
  let _ ← dispatchHook (← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-six\",\"turn_id\":\"turn-six\",\"tool_name\":\"shell\",\"tool_use_id\":\"missing-six\",\"tool_input\":{\"command\":\"printf unobserved_hook_result_91ce\"}}")
  let _ ← dispatchHook (← hookJson
    "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"session-six\",\"turn_id\":\"turn-six\",\"tool_name\":\"shell\",\"tool_use_id\":\"observed-six\",\"tool_input\":{\"command\":\"printf observed_hook_result_3a72\"},\"tool_response\":{\"output\":\"observed_hook_result_3a72\"}}")
  /- Codex Stop may omit `turn_id`; the session's sole staged turn is unambiguous. -/
  let _ ← dispatchHook (← hookJson
    "{\"hook_event_name\":\"Stop\",\"session_id\":\"session-six\",\"last_assistant_message\":\"completed with one observed native result\"}")
  let sessionSix ← sessionFiles "session-six"
  let some sealedSix ← (readJson? sessionSix.pending : IO (Option PendingTurn)) |
    throw (IO.userError "Stop discarded the fail-soft staged turn")
  check (sealedSix.inFlight.isEmpty && sealedSix.tools.length = 1 &&
      sealedSix.finalMessage.isSome)
    "Stop did not discard only the unresolved reservation"
  let _ ← dispatchHook (← hookJson
    "{\"hook_event_name\":\"SessionEnd\",\"session_id\":\"session-six\"}")
  check (!( ← sessionSix.pending.pathExists))
    "fail-soft turn did not promote its observed work"
  let some continuationSix ← Continuation.read? sessionSix |
    throw (IO.userError "promotion did not persist its continuation head")
  check continuationSix.resolved
    "persisted continuation head was unresolved"
  let failSoftGraph ← Persistence.load hookEgg
  let failSoftNodes := failSoftGraph.values.flatMap Value.nodes
  let observedTool : ToolEvent := {
    name := "shell"
    useId := "observed-six"
    input := r#"{"command":"printf observed_hook_result_3a72"}"#
    response := r#"{"output":"observed_hook_result_3a72"}"#
  }
  check (failSoftNodes.contains
        (.text (canonicalToolWork observedTool)) &&
      failSoftNodes.contains (.text (canonicalJson observedTool.response)) &&
      failSoftNodes.contains (.text "completed with one observed native result"))
    "promotion lost observed Work, Outcome, or parent result"
  check (!failSoftNodes.contains (.text "printf unobserved_hook_result_91ce"))
    "an unresolved PreToolUse reservation fabricated persistent Work"

  /-
  A lost connection can omit both Stop and SessionEnd. The next distinct turn
  must preserve terminal tool outcomes without fabricating a parent result or
  asking the user to clean up Eggshell's staging state.
  -/
  let interruptedSession := "session-interrupted"
  let interruptedTurn := "turn-interrupted"
  let interruptedPrompt := "Inspect the interrupted probe"
  let interruptedTool : ToolEvent := {
    name := "shell"
    useId := "interrupted-observed"
    input := r#"{"command":"printf interrupted_observed_62d1"}"#
    response := r#"{"output":"interrupted_observed_62d1"}"#
  }
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", interruptedSession),
    ("cwd", cwd)])
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", interruptedSession),
    ("turn_id", interruptedTurn), ("cwd", cwd), ("prompt", interruptedPrompt)])
  let _ ← dispatchHook (← hookJson
    "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"session-interrupted\",\"turn_id\":\"turn-interrupted\",\"tool_name\":\"shell\",\"tool_use_id\":\"interrupted-observed\",\"tool_input\":{\"command\":\"printf interrupted_observed_62d1\"},\"tool_response\":{\"output\":\"interrupted_observed_62d1\"}}")
  let _ ← dispatchHook (← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-interrupted\",\"turn_id\":\"turn-interrupted\",\"tool_name\":\"shell\",\"tool_use_id\":\"interrupted-unobserved\",\"tool_input\":{\"command\":\"printf interrupted_unobserved_b87e\"}}")
  let interruptedFiles ← sessionFiles interruptedSession
  let reconnect ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", interruptedSession),
    ("cwd", cwd)])
  check (!reconnect.contains "drop")
    "connection recovery required manual deletion of staged work"
  let replay ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", interruptedSession),
    ("turn_id", interruptedTurn), ("cwd", cwd), ("prompt", interruptedPrompt)])
  check (replay == emptyHook)
    "a repeated hook for the active turn was not idempotent"
  let some replayedPending ←
      (readJson? interruptedFiles.pending : IO (Option PendingTurn)) |
    throw (IO.userError "same-turn reconnect lost its staged observations")
  check (replayedPending.tools.length = 1 && replayedPending.inFlight.length = 1)
    "same-turn reconnect changed staged native occurrences"
  let continued ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", interruptedSession),
    ("turn_id", "turn-after-interruption"), ("cwd", cwd),
    ("prompt", "Continue from the interrupted probe")])
  check (!continued.contains "\"decision\":\"block\"")
    "a recovered partial turn blocked subsequent work"
  check (!continued.contains "interrupted_observed_62d1")
    "same-thread recovery resent graph already present in native history"
  let some continuedPending ←
      (readJson? interruptedFiles.pending : IO (Option PendingTurn)) |
    throw (IO.userError "recovery did not start the next staged turn")
  check (continuedPending.turnId = "turn-after-interruption")
    "recovery did not replace the interrupted stage with the next turn"
  let recoveredGraph ← Persistence.load hookEgg
  let recoveredOutcomes := recoveredGraph.values.filterMap OutcomeEdge.fromValue?
  let recoveredWork := Value.text (canonicalToolWork interruptedTool)
  let recoveredResult := Value.text (canonicalJson interruptedTool.response)
  check (recoveredOutcomes.any fun edge =>
      edge.work == recoveredWork && edge.outcome == recoveredResult)
    "connection recovery lost an observed native Outcome"
  check (!recoveredOutcomes.any fun edge => edge.work == .text interruptedPrompt)
    "connection recovery fabricated a final parent Outcome"
  let recoveredAll := recoveredGraph.values.filterMap AllEdge.fromValue?
  check (recoveredAll.any fun edge =>
      edge.parent == .text interruptedPrompt &&
      edge.children.contains recoveredWork &&
      edge.children.contains (HandoffRemainder.value interruptedPrompt))
    "connection recovery did not leave the interrupted parent Work open"
  check (!(recoveredGraph.values.flatMap Value.nodes).contains
      (.text "printf interrupted_unobserved_b87e"))
    "connection recovery promoted an operation without a terminal result"

  /- Compaction changes the delivery epoch before an interrupted stage is
     promoted. Promotion must not immediately hide that newly recoverable graph. -/
  let compactedSession := "session-interrupted-compacted"
  let compactedPrompt := "Inspect the compacted interrupted probe"
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", compactedSession),
    ("cwd", cwd)])
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", compactedSession),
    ("turn_id", "compacted-root"), ("cwd", cwd), ("prompt", compactedPrompt)])
  let _ ← dispatchHook (← hookJson
    "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"session-interrupted-compacted\",\"turn_id\":\"compacted-root\",\"tool_name\":\"shell\",\"tool_use_id\":\"compacted-observed\",\"tool_input\":{\"command\":\"printf compacted_observed_193a\"},\"tool_response\":{\"output\":\"compacted_observed_193a\"}}")
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "PostCompact"), ("session_id", compactedSession)])
  withSession compactedSession fun files => do
    let state ← (readJson? files.state : IO (Option ThreadState))
    let some state := state |
      throw (IO.userError "compacted recovery state disappeared")
    Recovery.writeStatus files {
      ticket := some (Recovery.makeTicket compactedSession "compacted-root"
        .contextLimit state.retryGeneration 0 0 .submitting)
      connection := "ready"
    }
  let compactedContinuation ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", compactedSession),
    ("turn_id", "compacted-continuation"), ("cwd", cwd),
    ("prompt", Recovery.continuationPrompt compactedPrompt)])
  check (compactedContinuation.contains "additionalContext" &&
      compactedContinuation.contains "compacted_observed_193a")
    "compaction-era promotion hid the interrupted graph from its continuation"

  /- SessionEnd follows the same partial-turn compiler instead of discarding it. -/
  let endedSession := "session-ended-partial"
  let endedTool : ToolEvent := {
    name := "shell"
    useId := "ended-observed"
    input := r#"{"command":"printf ended_observed_f31a"}"#
    response := r#"{"output":"ended_observed_f31a"}"#
  }
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", endedSession),
    ("cwd", cwd)])
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", endedSession),
    ("turn_id", "ended-turn"), ("cwd", cwd),
    ("prompt", "Observe work before the session ends")])
  let _ ← dispatchHook (← hookJson
    "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"session-ended-partial\",\"turn_id\":\"ended-turn\",\"tool_name\":\"shell\",\"tool_use_id\":\"ended-observed\",\"tool_input\":{\"command\":\"printf ended_observed_f31a\"},\"tool_response\":{\"output\":\"ended_observed_f31a\"}}")
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "SessionEnd"), ("session_id", endedSession)])
  let endedFiles ← sessionFiles endedSession
  check (!(← endedFiles.pending.pathExists))
    "SessionEnd left a partial stage unresolved"
  let endedGraph ← Persistence.load hookEgg
  check (endedGraph.values.filterMap OutcomeEdge.fromValue? |>.any fun edge =>
      edge.work == .text (canonicalToolWork endedTool) &&
        edge.outcome == .text (canonicalJson endedTool.response))
    "SessionEnd discarded an observed partial-turn Outcome"

  /- A turn interrupted before any terminal tool result has no work to retain. -/
  let emptyRecoverySession := "session-empty-interruption"
  let beforeEmptyRecovery := (← Persistence.load hookEgg).revision
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", emptyRecoverySession),
    ("cwd", cwd)])
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", emptyRecoverySession),
    ("turn_id", "empty-interrupted"), ("cwd", cwd),
    ("prompt", "Start but do not finish a probe")])
  let _ ← dispatchHook (← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-empty-interruption\",\"turn_id\":\"empty-interrupted\",\"tool_name\":\"shell\",\"tool_use_id\":\"empty-unobserved\",\"tool_input\":{\"command\":\"printf empty_unobserved_41ca\"}}")
  let resumedEmpty ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", emptyRecoverySession),
    ("turn_id", "after-empty-interruption"), ("cwd", cwd),
    ("prompt", "Continue without prior observations")])
  check (!resumedEmpty.contains "\"decision\":\"block\"")
    "an empty interrupted turn blocked subsequent work"
  check ((← Persistence.load hookEgg).revision = beforeEmptyRecovery)
    "an interrupted turn without observed outcomes grew the authority"
  IO.println "PASS native history delta, independent session handoff, compaction restore"

def waitHook (task : Task (Except IO.Error String)) : IO String := do
  match ← IO.wait task with
  | .ok output => pure output
  | .error error => throw error

def testDaemonConcurrency : IO Unit := do
  let endpointFile ← Plugin.Daemon.endpointPath
  if ← endpointFile.pathExists then IO.FS.removeFile endpointFile
  let daemon ← IO.asTask Plugin.Daemon.run .dedicated
  let endpoint ← Plugin.Daemon.awaitEndpoint Plugin.Daemon.startupAttempts
  let cwd := (← hookTestRoot).toString
  let send (input : Lean.Json) := Plugin.Daemon.exchange endpoint "hook" input
  let _ ← send (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"),
    ("session_id", "daemon-parallel"), ("cwd", cwd)])
  let _ ← send (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"),
    ("session_id", "daemon-parallel"), ("turn_id", "daemon-turn"),
    ("cwd", cwd), ("prompt", "Inspect two independent probes")])
  let preOne ← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"daemon-parallel\",\"turn_id\":\"daemon-turn\",\"tool_name\":\"shell\",\"tool_use_id\":\"daemon-one\",\"tool_input\":{\"command\":\"printf daemon_probe_alpha_91b3\"}}"
  let preTwo ← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"daemon-parallel\",\"turn_id\":\"daemon-turn\",\"tool_name\":\"shell\",\"tool_use_id\":\"daemon-two\",\"tool_input\":{\"command\":\"printf daemon_probe_beta_4c72\"}}"
  let firstPre ← IO.asTask (send preOne) .dedicated
  let secondPre ← IO.asTask (send preTwo) .dedicated
  let _ ← waitHook firstPre
  let _ ← waitHook secondPre
  let files ← sessionFiles "daemon-parallel"
  let some reserved ← (readJson? files.pending : IO (Option PendingTurn)) |
    throw (IO.userError "daemon lost the concurrent staged turn")
  check (reserved.inFlight.length = 2)
    "daemon did not linearize two concurrent native Work reservations"
  let postOne ← hookJson
    "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"daemon-parallel\",\"turn_id\":\"daemon-turn\",\"tool_name\":\"shell\",\"tool_use_id\":\"daemon-one\",\"tool_input\":{\"command\":\"printf daemon_probe_alpha_91b3\"},\"tool_response\":{\"output\":\"daemon_probe_alpha_91b3\"}}"
  let postTwo ← hookJson
    "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"daemon-parallel\",\"turn_id\":\"daemon-turn\",\"tool_name\":\"shell\",\"tool_use_id\":\"daemon-two\",\"tool_input\":{\"command\":\"printf daemon_probe_beta_4c72\"},\"tool_response\":{\"output\":\"daemon_probe_beta_4c72\"}}"
  let firstPost ← IO.asTask (send postOne) .dedicated
  let secondPost ← IO.asTask (send postTwo) .dedicated
  let _ ← waitHook firstPost
  let _ ← waitHook secondPost
  let some completed ← (readJson? files.pending : IO (Option PendingTurn)) |
    throw (IO.userError "daemon lost concurrent native results")
  check (completed.inFlight.isEmpty && completed.tools.length = 2)
    "daemon did not close both concurrent native Work occurrences"
  let _ ← send (← hookJson
    "{\"hook_event_name\":\"Stop\",\"session_id\":\"daemon-parallel\",\"turn_id\":\"daemon-turn\",\"last_assistant_message\":\"both probes completed\"}")
  let _ ← send (← hookJson
    "{\"hook_event_name\":\"SessionEnd\",\"session_id\":\"daemon-parallel\"}")
  let _ ← Plugin.Daemon.exchange endpoint "shutdown"
  match ← IO.wait daemon with
  | .ok 0 => pure ()
  | .ok code => throw (IO.userError s!"eggshelld exited with {code}")
  | .error error => throw error
  check (!(← files.pending.pathExists))
    "concurrent daemon turn was not promoted atomically"
  IO.println "PASS concurrent daemon clients preserve one staged turn"

def semanticProviderFixture : IO UInt32 := do
  let input ← IO.getStdin
  let output ← IO.getStdout
  let first ← input.getLine
  if first.contains "\"index\"" then
    let query ← input.getLine
    if query.contains "\"query\"" then
      output.putStr "{\"related\":[0]}\n"
      output.flush
  else if first.contains "\"query\"" then
    output.putStr "{\"related\":[]}\n"
    output.flush
  pure 0

def handoffMetrics (handoff : Option Handoff) : Lean.Json :=
  match handoff with
  | none => Lean.Json.mkObj [
      ("present", false), ("completed", 0), ("advisory", 0),
      ("local_unions", 0), ("saturation_passes", 0),
      ("selected_owner_roots", 0), ("blocks_current", false)]
  | some handoff => Lean.Json.mkObj [
      ("present", true), ("completed", handoff.completed),
      ("advisory", handoff.advisory), ("local_unions", handoff.localUnions),
      ("saturation_passes", handoff.saturationPasses),
      ("selected_owner_roots", handoff.roots.length),
      ("blocks_current", handoff.blocksCurrent)]

/-- Deterministic RQ1 gate: no model call is permitted before this distinction exists. -/
def mechanismReport : IO UInt32 := do
  clean
  let _ ← Persistence.create testEgg
  let _ ← promote seed testEgg
  let selection : Config.Selection := {
    label := "work"
    semanticMatcher := none
    read := [{ name := "work", path := testEgg }]
    write := some { name := "work", path := testEgg }
    handoffChars := 120000
  }
  let query := canonicalToolWork ({
    name := "shell"
    useId := "rq1-query"
    input := r#"{"command":"rg update_vsyscall ./kernel/time; inspect new tsc calibration"}"#
    response := ""
  } : ToolEvent)
  let retrieval ← automaticHandoff selection query [] true none [] true false
  let union ← automaticHandoff selection query [] true none [] true true
  let gate := retrieval.all (fun item =>
      item.localUnions = 0 && item.completed = 0 && !item.blocksCurrent) &&
    union.any (fun item => item.localUnions > 0 && item.saturationPasses > 0 &&
      item.completed > 0 && item.blocksCurrent && !item.roots.isEmpty)
  IO.println <| (Lean.Json.mkObj [
    ("gate", gate), ("retrieval", handoffMetrics retrieval),
    ("union", handoffMetrics union)]).pretty
  pure (if gate then 0 else 1)

structure MutationCase where
  name : String
  snapshot : Evidence.Snapshot
  upstream : List Validity.Upstream := [.current]
  pathGate : Bool
  commitGate : Bool
  expectedCompleted : Bool

def validityMutationReport : IO UInt32 := do
  let content := "int stable_clock_read(void) { return 7; }"
  let witness : Evidence.ContentWitness := {
    content, locatorHints := ["kernel/time/old_clock.c#byte=10:55"]
  }
  let assumption : Evidence.AssumptionWitness := {
    name := "build-mode", value := "x86_64-defconfig"
  }
  let receipt : Evidence.Receipt := {
    evidence := [witness], assumptions := [assumption]
  }
  let currentAssumptions : List Evidence.Assumption := [{
    name := assumption.name, value := assumption.value
  }]
  let cases : List MutationCase := [
    {
      name := "path rename, identical bytes"
      snapshot := {
        artifacts := [{ locator := "arch/x86/new_clock.c#byte=10:55", content }]
        assumptions := currentAssumptions
      }
      pathGate := false, commitGate := false, expectedCompleted := true
    }, {
      name := "surrounding insertion, slice relocated"
      snapshot := {
        artifacts := [{ locator := "kernel/time/old_clock.c#byte=90:135", content }]
        assumptions := currentAssumptions
      }
      pathGate := false, commitGate := false, expectedCompleted := true
    }, {
      name := "code block moved to another file"
      snapshot := {
        artifacts := [{ locator := "drivers/clock/new_clock.c#byte=4:49", content }]
        assumptions := currentAssumptions
      }
      pathGate := false, commitGate := false, expectedCompleted := true
    }, {
      name := "unrelated revision drift"
      snapshot := {
        artifacts := [{ locator := witness.locatorHints.head!, content }]
        assumptions := currentAssumptions
      }
      pathGate := true, commitGate := false, expectedCompleted := true
    }, {
      name := "relevant body changed"
      snapshot := {
        artifacts := [{
          locator := witness.locatorHints.head!
          content := "int stable_clock_read(void) { return 8; }"
        }]
        assumptions := currentAssumptions
      }
      pathGate := true, commitGate := true, expectedCompleted := false
    }, {
      name := "build assumption changed"
      snapshot := {
        artifacts := [{ locator := witness.locatorHints.head!, content }]
        assumptions := [{ name := assumption.name, value := "arm64-defconfig" }]
      }
      pathGate := true, commitGate := true, expectedCompleted := false
    }, {
      name := "identical content became ambiguous"
      snapshot := {
        artifacts := [
          { locator := "copy-a.c#byte=0:45", content },
          { locator := "copy-b.c#byte=0:45", content }
        ]
        assumptions := currentAssumptions
      }
      pathGate := false, commitGate := false, expectedCompleted := false
    }, {
      name := "unknown upstream receipt"
      snapshot := {
        artifacts := [{ locator := witness.locatorHints.head!, content }]
        assumptions := currentAssumptions
      }
      upstream := [.unknown]
      pathGate := true, commitGate := true, expectedCompleted := false
    }, {
      name := "unverified symbol rename"
      snapshot := {
        artifacts := [{
          locator := witness.locatorHints.head!
          content := "int renamed_clock_read(void) { return 7; }"
        }]
        assumptions := currentAssumptions
      }
      pathGate := true, commitGate := true, expectedCompleted := false
    }
  ]
  let rows := cases.map fun test =>
    let full := Validity.decide {
      scopeCompatible := true
      evidence := receipt
      snapshot := test.snapshot
      upstream := test.upstream
    } == .completed
    Lean.Json.mkObj [
      ("mutation", toJson test.name),
      ("expected_completed", toJson test.expectedCompleted),
      ("always_reuse", true),
      ("path_gate", toJson test.pathGate),
      ("commit_gate", toJson test.commitGate),
      ("content_validity", toJson full)]
  let fullCorrect := cases.all fun test =>
    (Validity.decide {
      scopeCompatible := true
      evidence := receipt
      snapshot := test.snapshot
      upstream := test.upstream
    } == .completed) == test.expectedCompleted
  IO.println <| (Lean.Json.mkObj [
    ("gate", fullCorrect),
    ("cases", .arr rows.toArray)]).pretty
  pure (if fullCorrect then 0 else 1)

def validityReport (egg cwd command : String) : IO UInt32 := do
  let graph ← Persistence.load (System.FilePath.mk egg)
  let tool : ToolEvent := {
    name := "Bash"
    useId := "validity-probe"
    input := Lean.Json.mkObj [("command", toJson command)] |>.compress
    response := ""
  }
  let needle := (command.splitToList Char.isWhitespace).find? (·.contains "/")
  let edges := graph.values.filterMap OutcomeEdge.fromValue? |>.filter fun edge =>
    needle.all fun part => (Matcher.atomText? edge.work).any (·.contains part)
  let reports ← edges.mapM fun edge => do
    pure <| Lean.Json.mkObj [
      ("work", toJson ((Matcher.atomText? edge.work).getD "")),
      ("recorded", toJson (WorkValidity.recorded? edge).isSome),
      ("current", toJson (← WorkValidity.completedCurrent
        (System.FilePath.mk cwd) tool edge))]
  IO.println <| (Lean.Json.mkObj [("edges", .arr reports.toArray)]).pretty
  pure 0

def handoffProbe (egg cwd command : String) : IO UInt32 := do
  let path := System.FilePath.mk egg
  let selection : Config.Selection := {
    label := "probe"
    semanticMatcher := none
    read := [{ name := "probe", path }]
    write := none
    handoffChars := 120000
    localUnion := true
  }
  let tool : ToolEvent := {
    name := "Bash"
    useId := "handoff-probe"
    input := Lean.Json.mkObj [("command", toJson command)] |>.compress
    response := ""
  }
  let current := canonicalToolWork tool
  let handoff ← automaticHandoff selection current [] true none [] true true
    (validateCurrent := fun edge => do
      let current ← WorkValidity.completedCurrent (System.FilePath.mk cwd) tool edge
      let details ← match WorkValidity.recorded? edge with
        | none => pure "no-receipt"
        | some recorded =>
            let snapshot ← WorkValidity.currentSnapshot (System.FilePath.mk cwd)
              recorded.evidence (some tool)
            pure <| s!"evidence={recorded.evidence.evidence.length} " ++
              s!"snapshot={snapshot.artifacts.length} " ++
              s!"receipt-current={recorded.evidence.current snapshot} " ++
              s!"upstream={recorded.upstream.length}"
      IO.eprintln <| s!"validate current={current} recorded={(WorkValidity.recorded? edge).isSome} " ++
        s!"observations={edge.observations.length} owners=" ++
        s!"{edge.observations.countP (OutcomeEdge.fromValue? · |>.isSome)} " ++
        details ++ s!" work={Matcher.atomText? edge.work}"
      pure current)
  IO.println <| (Lean.Json.mkObj [
    ("metrics", handoffMetrics handoff),
    ("reason", toJson ((handoff.map fun item => item.reason).getD ""))]).pretty
  pure 0

def runTests : IO UInt32 := do
  try
    let some dataRoot ← IO.getEnv "EGGSHELL_DATA_ROOT" |
      throw (IO.userError "tests require an isolated EGGSHELL_DATA_ROOT")
    let home := (← IO.getEnv "HOME").getD ""
    let root := System.FilePath.mk dataRoot
    check (root.isAbsolute)
      "tests require an absolute EGGSHELL_DATA_ROOT"
    check (root.normalize != System.FilePath.mk home /
        ".local" / "share" / "eggshell" / "plugin")
      "tests refuse to use the default Eggshell data directory"
    clean
    testNativeWorkUnits
    testPersistenceDag
    testPrivateStorage
    testAuthorityPathBoundaries
    testLocalUnion
    testSemanticProviderTransport
    testNaturalLanguageSessionTransport
    testGroundedOutcomeTransport
    testSourcePartSharing
    testOperationBoundaryLookup
    testWholeSliceBudget
    testConcurrentPromotion
    testUnionSuppression
    testConfig
    testProjectInit
    testRecoveryPolicy
    testUsageObservation
    testContentValidity
    testNativeContentValidity
    testEpisodePolicy
    testRecoveryReconciliation
    testRecoveryProtocol
    testMiniLMDefault
    testMatcherScale
    testPluginBundle
    testInstallerOwnership
    testHooks
    testDaemonConcurrency
    pure 0
  catch error =>
    IO.eprintln s!"FAIL {error}"
    pure 1

def main (arguments : List String) : IO UInt32 :=
  match arguments with
  | ["semantic-provider-fixture", "retrieval"] => semanticProviderFixture
  | ["mechanism-report"] => mechanismReport
  | ["validity-mutation-report"] => validityMutationReport
  | ["validity-report", egg, cwd, command] => validityReport egg cwd command
  | ["handoff-probe", egg, cwd, command] => handoffProbe egg cwd command
  | _ => runTests

module
public import Eggshell.Codex.Worker
public import Eggshell.DB.PublicationService
public import Eggshell.Retrieval.Vector.Numerical

@[expose] public section
namespace Eggshell.TimeoutRecoveryTests
open Lean Plugin Publication

def check (ok : Bool) (message : String) : IO Unit := unless ok do throw (IO.userError message)

/-- Expiry can coincide with normal worker exit. Nobody has consumed waitpid
    when stdout closes, so cancellation must consume exactly one wait status. -/
def expiredExitedWorker : IO Unit := do
  for complete in [false,true] do
    let child : Worker.Child ← IO.Process.spawn {
      cmd := "/usr/bin/true", stdin := .piped, stdout := .piped, stderr := .null, setsid := true }
    let slot : Worker.Slot := ⟨← Std.Mutex.new (), ← Std.Mutex.new (.open (some child))⟩
    discard child.stdout.readToEnd
    IO.sleep 20
    Worker.retire slot child complete
    Worker.retire slot child complete
  -- The complete response can reach the reader *before* the child becomes
  -- waitable. Do not insert an EOF read or a sleep between these two events.
  for _ in [:64] do
    let child : Worker.Child ← IO.Process.spawn {
      cmd := "/bin/sh", args := #["-c", "printf 'ready\\n'"],
      stdin := .piped, stdout := .piped, stderr := .null, setsid := true }
    let slot : Worker.Slot := ⟨← Std.Mutex.new (), ← Std.Mutex.new (.open (some child))⟩
    check ((← child.stdout.getLine) == "ready\n") "lost worker reply"
    Worker.retire slot child (completed := true)
  IO.println "PASS 64 reply/exit races without a spurious search failure"
  IO.println "PASS completed and expired workers are reaped exactly once"

def publication (root : System.FilePath) : IO Unit := do
  let directory := root / "source.egg"
  discard <| Persistence.create directory
  let identity := (← DB.PageMap.pin directory).head.identity
  let server : Service.Server := ⟨← Std.Mutex.new {}, ← Std.Mutex.new 0, ← IO.mkRef false⟩
  let grant ← Service.registerProject server directory identity
  let cap : Capsule := ⟨"client","one",root.toString,"sample work",#[],some "original result",false,#[]⟩
  let payload := Json.mkObj [("database",toJson identity),("capsule",toJson cap)]
  let endMs := (← IO.monoMsNow)+5000
  let stopped ← IO.mkRef false
  let first ← Service.submit server grant.capability payload endMs stopped
  IO.sleep 4
  let some (path,id,jobs) ← Service.takeGroup server | throw (IO.userError "first submit not admitted")
  Service.publish server path id jobs
  -- Deliberately discard the first reply after its source transaction committed.
  check (← first.isResolved) "initial publication did not complete"
  let before := (← DB.PageMap.pin directory).head
  let again ← Service.submit server grant.capability payload endMs stopped
  check (← again.isResolved) "retry was queued behind another publication"
  let some reply := again.result?.get | throw (IO.userError "retry lost its receipt")
  let receipt ← IO.ofExcept ((← IO.ofExcept reply) |> fromJson? (α := NativePublication.SourceReceipt))
  check (receipt.head == before && (← DB.PageMap.pin directory).head == before && (← Service.takeGroup server).isNone)
    "retry changed the committed source or produced no durable receipt"
  let denied ← try discard <| Service.submit server "wrong" payload endMs stopped; pure false catch _ => pure true
  let expired ← try discard <| Service.submit server grant.capability payload 0 stopped; pure false catch _ => pure true
  check (denied && expired) "retry bypassed authorization or its deadline"
  IO.println "PASS lost publication reply, unchanged durable head, rejected foreign credential and expired retry"
  let original : ToolEvent := ⟨"observe","first","{}","original tool result",none⟩
  let part : Capsule := {cap with tools := #[original], checkpoint := true, finalMessage := none, timing := #[.unavailable]}
  let fragments := Transfer.fragment.payload identity part
  let untilMs := (← IO.monoMsNow)+5000
  let publish := fun mode input => Service.submit server grant.capability input untilMs stopped false mode
  let rejected ← try discard <| publish "publish" fragments; pure false catch _ => pure true
  check rejected "a fragment was accepted on the old untyped operation"
  let _ ← publish "publish-originals" fragments
  IO.sleep 4
  let some (path,id,jobs) ← Service.takeGroup server | throw (IO.userError "missing fragment")
  Service.publish server path id jobs
  let replay ← publish "publish-originals" fragments
  check (← replay.isResolved) "lost fragment ACK was not reusable"
  let close := Transfer.completion #[(Transfer.fragment.key identity part,1)]
  let link := {part.references with checkpoint := false, finalMessage := cap.finalMessage}
  let changed := {link with tools := #[{original with response := "not a reference"}]}
  let mismatch ← try discard <| publish close.kind (close.payload identity changed); pure false
    catch _ => pure true
  check mismatch "another result was accepted under a fragment acknowledgement"
  let _ ← publish close.kind (close.payload identity link)
  IO.sleep 4
  let some (path,id,jobs) ← Service.takeGroup server | throw (IO.userError "missing completion")
  Service.publish server path id jobs
  let retry ← publish close.kind (close.payload identity link)
  check (← retry.isResolved) "completion ACK was not recoverable"
  let published ← DB.PageMap.pin directory
  let complete := {part with checkpoint := false, finalMessage := cap.finalMessage}
  let sameGraph ← publish "publish" (Transfer.direct.payload identity complete)
  IO.sleep 4
  let some (path,id,jobs) ← Service.takeGroup server | throw (IO.userError "missing regrouped request")
  Service.publish server path id jobs
  let some reply := sameGraph.result?.get | throw (IO.userError "regrouped publication dropped")
  let _ ← IO.ofExcept reply
  let ack ← DB.PageMap.pin directory
  check ((← Persistence.Store.rootIds published) == (← Persistence.Store.rootIds ack) &&
      (← published.get "sourceChange") == (← ack.get "sourceChange"))
    "an ACK for a regrouped retry changed the original graph"
  IO.println "PASS authenticated original references, mismatched link rejection and fragment replay"

/-- The eight queued publications cover more than one inference batch. A
    prepared source must be enough to retire them with the encoder offline. -/
def preparedTickets (rowsPerPublication : Nat) (tmp : System.FilePath) : IO Unit := do
  let root ← IO.FS.realPath tmp
  let db := root / "project.egg"
  discard <| Persistence.create db
  let binary := (← IO.appPath).withFileName "eggshell"
  let args := ["search-provider", "--mode", "hybrid", "--model-cache",
    (MiniLM.layout (← Paths.installRoot)).models.toString]
  let offline := (root / "unavailable-encoder").toString :: args
  let live := binary.toString :: args
  for i in [:8] do
    let rows := (List.range rowsPerPublication).map fun j => s!"observation {i}/{j}: record of an independent operation and its observed result"
    let pending : PendingTurn := {
      sessionId := "ticket-test", turnId := s!"turn-{i}", cwd := root.toString
      prompt := s!"independent task {i}", profile := "work", read := [db.toString]
      write := some db.toString, semanticMatcher := some offline, handoffChars := 24000
      projection := .automatic, finalMessage := some (String.intercalate "\n" rows) }
    let saved ← NativePublication.run pending db false
    queueIndex db.toString offline saved.promotion
  let snapshot ← DB.PageMap.pin db
  let target ← registerIndexTarget snapshot offline
  let directory ← target.indexes snapshot
  let paths := (← directory.readDir).map (·.path) |>.toList
  check (paths.length == 8) "did not publish eight distinct preparation tickets"
  let failed ← try discard <| Worker.indexQueued target paths; pure false catch _ => pure true
  check (failed && (← directory.readDir).size == 8) "cold unavailable provider consumed a ticket"
  let ready ← Warm.runTarget snapshot (← registerIndexTarget snapshot live)
  check (ready.requested > 32 && ready.after.missing == 0 && ready.after.invalid == 0)
    "fixture did not prepare multiple verified window batches"
  let started ← IO.monoMsNow
  let count ← Worker.indexQueued target paths
  let elapsed := (← IO.monoMsNow) - started
  check (count == 8 && (← directory.readDir).isEmpty && (← DB.PageMap.pin db).head == snapshot.head)
    "complete preparation did not discharge eight source tickets without a second provider or source commit"
  IO.println s!"PASS eight real publication tickets: retained on outage, {ready.requested} prepared windows, consumed offline in {elapsed}ms"

def signal (pid : Nat) (name : String) : IO Unit := do
  let r ← IO.Process.output {cmd := "/bin/kill",args := #[name,toString pid]}
  unless r.exitCode == 0 do throw (IO.userError r.stderr)

def parallelScores (temporary : System.FilePath) : IO Unit := do
  let some installed ← Numerical.defaultConfig? | throw (IO.userError "isolated MiniLM runtime required")
  -- Raw dot products need the installed NumPy interpreter, never its embedding
  -- model. Give this signal-injection fixture a distinct service identity even
  -- when the caller has not overridden the default installation prefix.
  let config := {installed with models := temporary / "models", service := .projections}
  let keeper ← Numerical.keep config
  try
    let endpoint ← Numerical.resolve config
    let stats := do IO.ofExcept (Json.parse (← Daemon.exchange endpoint "stats"))
    let row := "000000000000f03f"
    let body := (Json.mkObj [("queries",toJson #[row]),("blockRows",toJson #[BlockScore.Input.projected row])]).compress
    let score := fun endMs => do
      let value ← Daemon.exchangeBefore endpoint "blocks" (toJson body) endMs
      IO.ofExcept (Json.parse value)
    let first ← score ((← IO.monoMsNow)+5000)
    -- A dead client with a long remaining deadline releases only its own lane.
    let active ← IO.ofExcept ((← stats).getObjValAs? (Array Nat) "rawPids")
    let some victim := active[0]? | throw (IO.userError "no lane available for disconnect test")
    signal victim "-STOP"
    try
      let socket ← Daemon.connect endpoint
      let started ← IO.monoMsNow
      let request := (Daemon.request endpoint.secret "blocks" (toJson body)).setObjVal! "deadlineMs" (toJson (started+15000))
      Daemon.sendFrame socket request.compress.toUTF8
      -- The stopped worker must have accepted this very request. A second
      -- successful score on a new lane distinguishes that from pre-admission cancellation.
      let mut admitted := false
      while !admitted && (← IO.monoMsNow) < started+1500 do
        let seen ← IO.ofExcept ((← stats).getObjValAs? (Array Nat) "busyScorePids")
        admitted := seen.contains victim
        unless admitted do IO.sleep 5
      check admitted "test request did not enter the stopped kernel"
      socket.shutdown.block
      repeat
        let running ← IO.ofExcept ((← stats).getObjValAs? (Array Nat) "rawPids")
        unless running.contains victim do break
        unless (← IO.monoMsNow) < started+2000 do throw (IO.userError "disconnected client retained its lane")
        IO.sleep 10
      let recovered ← score ((← IO.monoMsNow)+3000)
      check (recovered.getObjValD "scores" == first.getObjValD "scores") "disconnect changed subsequent score"
      IO.println "PASS disconnected client released its child before its 15s deadline"
    finally
      if ((← stats).getObjValAs? (Array Nat) "rawPids").toOption.any (·.contains victim) then
        signal victim "-CONT"
    let pids ← IO.ofExcept ((← stats).getObjValAs? (Array Nat) "rawPids")
    let some pid := pids[0]? | throw (IO.userError "no score worker")
    signal pid "-STOP"
    try
      let stuck ← IO.asTask (score ((← IO.monoMsNow)+1800)) .dedicated
      IO.sleep 100
      let start ← IO.monoMsNow
      let second ← score (start+1500)
      let duration := (← IO.monoMsNow)-start
      check (second.getObjValD "scores" == first.getObjValD "scores" && first.getObjValD "scores" != .null)
        "the independent lane changed a numerical result"
      match ← IO.wait stuck with
      | .ok _ => throw (IO.userError "suspended lane reported success")
      | .error err =>
        let message := err.toString
        check ((message.contains "expired" || message.contains "timed out" || message.contains "cancel") &&
          !message.contains "no child processes") s!"unexpected suspended-lane failure: {message}"
      check (duration < 1500) "a suspended lane blocked the other client"
      let ok ← score ((← IO.monoMsNow)+4000)
      check (ok.getObjValD "scores" == first.getObjValD "scores") "expired score poisoned subsequent requests"
      IO.println s!"PASS suspended score worker, independent answer in {duration}ms, expiry and subsequent recovery"
    finally
      if ((← stats).getObjValAs? (Array Nat) "rawPids").toOption.any (·.contains pid) then
        signal pid "-CONT"
  finally Numerical.release keeper 1000


/-- A slow process start does not restart warm forever, and starting once does not
    give subsequent background batches the longer initialization budget. -/
def coldEncoder (tmp : System.FilePath) : IO Unit := do
  let root ← IO.FS.realPath tmp
  let program := root / "encoder"
  IO.FS.writeFile program <| "#!/bin/sh\nprintf x >> \"$4/starts\"\nsleep 5\n" ++
    "while IFS= read -r input; do\ncase \"$input\" in\n" ++
    "'{\"texts\":[]}') echo '{\"vectors\":[]}' ;;\n" ++
    "*overlap*) printf x >> \"$4/overlap\"; sleep 1; echo '{\"vectors\":[[1]]}' ;;\n" ++
    "*stall*) exec sleep 20 ;;\n*) echo '{\"vectors\":[[1]]}' ;;\nesac\ndone\n"
  IO.setAccessRights program {user := {read := true,write := true,execution := true}, group := {}, other := {}}
  let client ← Numerical.Client.open ⟨"test",root,program,.encoder⟩
  try
    let request := "{\"texts\":[\"example\"]}\n"
    let first ← client.request .warm request
    let next ← client.request .encode request
    check (first == next && (← IO.FS.readFile (root / "starts")) == "x")
      "first warm restarted or changed the shared encoder"
    let some endpoint ← client.shared.get | throw (IO.userError "missing shared encoder endpoint")
    let same := "{\"texts\":[\"overlap\"]}\n"
    let left ← Daemon.connect endpoint
    let abandoned := (Daemon.request endpoint.secret "encode" (toJson same)).setObjVal!
      "deadlineMs" (toJson ((← IO.monoMsNow)+500))
    Daemon.sendFrame left abandoned.compress.toUTF8
    for _ in [:40] do
      if ← (root / "overlap").pathExists then break
      IO.sleep 10
    check (← (root / "overlap").pathExists) "encoder did not enter overlap fixture"
    left.shutdown.block
    let live ← client.request .encode same
    check (live == next && (← IO.FS.readFile (root / "starts")) == "x" &&
       (← IO.FS.readFile (root / "overlap")) == "x")
      "departing caller interrupted or duplicated a sibling's encoder request"
    IO.println "PASS shared inference survives its initiating client's disconnect and deadline"
    let started ← IO.monoMsNow
    let timedOut ← try discard <| client.request .warm "{\"texts\":[\"stall\"]}\n"; pure false
      catch e => pure (e.toString.contains "expired")
    check (timedOut && (← IO.monoMsNow) < started+10000)
      "a slow warm batch escaped the steady-state time slice"
    IO.println "PASS slow encoder starts once, serves warm and search, and still bounds a stalled warm batch"
  finally client.close

end Eggshell.TimeoutRecoveryTests

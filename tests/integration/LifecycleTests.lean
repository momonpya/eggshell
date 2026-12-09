module

public import Eggshell.Codex.Daemon

@[expose] public section

open Lean Eggshell Eggshell.Plugin

def require (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

def awaitCondition (condition : IO Bool) (label : String) : IO Unit := do
  for _ in [0:400] do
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
  ("EGGSHELL_CONFIG", some f.config.toString),
  ("EGGSHELL_PREFIX", some (f.root / "runtime").toString), ("PLUGIN_ROOT", none), ("CODEX_THREAD_ID", none)]

def Fixture.input (f : Fixture) (event : String) (session := "chat") (extra : List (String × Json) := []) :=
  Json.mkObj ([("hook_event_name", .str event), ("session_id", .str session),
    ("cwd", .str f.root.toString)] ++ (if event == "SessionStart" then [] else [("turn_id", .str "turn")]) ++ extra)

def Fixture.runHook (f : Fixture) (input : Json) (fast := false)
    (config : Option System.FilePath := none) : IO IO.Process.Output := do
  let request := f.root / ("hook-" ++ Blake3.hex (← IO.getRandomBytes 16))
  IO.FS.createDir request
  let stdin := request / "input.json"
  let stdout := request / "output.json"
  let stderr := request / "error.txt"
  IO.FS.writeFile stdin input.compress
  let env := config.map (fun path => f.env.push ("EGGSHELL_CONFIG", some path.toString)) |>.getD f.env
  -- Open the descriptors in this child. Overlapping test calls must not
  -- inherit each other's pipe ends while the intentionally slow hook runs.
  let child ← IO.Process.spawn {
    cmd := "/bin/sh"
    args := #["-c",
      "exec < \"$2\" > \"$3\" 2> \"$4\"; if [ -n \"$5\" ]; then exec \"$1\" codex-hook fast; fi; exec \"$1\" codex-hook",
      "fixture-hook", f.binary.toString, stdin.toString, stdout.toString, stderr.toString, if fast then "fast" else ""]
    cwd := some f.root
    env, stdin := .null, stdout := .null, stderr := .null }
  return ⟨← child.wait, ← IO.FS.readFile stdout, ← IO.FS.readFile stderr⟩

def Fixture.hook (f : Fixture) (event : String) (session := "chat") (extra : List (String × Json) := []) : IO Json := do
  let fast := ["Stop", "Interrupt", "PostCompact", "SessionEnd"].contains event
  let result ← f.runHook (f.input event session extra) fast
  require (result.exitCode == 0) result.stderr
  IO.ofExcept (Json.parse result.stdout)

def Fixture.start (f : Fixture) (session := "chat") : IO Json := do
  let _ ← f.hook "SessionStart" session
  f.hook "UserPromptSubmit" session [("prompt", .str "Inspect the clock implementation")]

def Fixture.post (f : Fixture) (marker : String) (session := "chat") (id := "probe") : IO Unit := do
  let _ ← f.hook "PostToolUse" session [("tool_name", .str "shell"), ("tool_use_id", .str id),
    ("tool_input", Json.mkObj [("command", .str "cat clock.c")]),
    ("tool_response", Json.mkObj [("output", .str marker)])]

def Fixture.egg (f : Fixture) : IO String := do
  -- Inspect the committed DB through the same decoder as the engine. Raw page
  -- bytes also contain abandoned/unpublished data and cannot prove a saved result.
  match ← Persistence.loadExisting? (f.root / "work.egg") with
  | none => pure ""
  | some graph => IO.ofExcept (Persistence.encode graph)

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

def lexicalPublicationScope (f : Fixture) : IO Unit := do
  let database := f.root / "work.egg"
  let source ← DB.PageMap.create database "shared-lexical-fixture"
  let _ ← DB.PageMap.withWriter source fun writer => do
    let intern : Persistence.Store.Intern := ⟨writer, ← IO.mkRef {}⟩
    let edge := OutcomeEdge.make (.text "read kernel dispatch") (.text "dispatcher selects the original handler")
      [] (by simp) (by simp)
    let owner ← intern.root edge.relation
    Persistence.Store.writeChange writer {added := [owner], removed := [], unionsChanged := false}
  let command := [f.binary.toString, "search-provider", "--mode", "lexical"]
  let config := "semantic_matcher = " ++ (toJson command).compress ++
    "\ndefault = \"work\"\n[eggs]\nproject = \"work.egg\"\n[profiles.work]\nread = [\"project\"]\n"
  let warm := fun (access : String) (data : System.FilePath) => do
    IO.FS.writeFile f.config (config ++ access)
    let result ← IO.Process.output {
      cmd := f.binary.toString, args := #["egg","warm","project"], cwd := some f.root,
      env := f.env.filter (·.1 != "EGGSHELL_DATA_ROOT") |>.push ("EGGSHELL_DATA_ROOT", some data.toString) }
    require (result.exitCode == 0) result.stderr
    let json ← IO.ofExcept (Json.parse result.stdout)
    let #[entry] ← IO.ofExcept (json.getObjValAs? (Array Json) "databases") |
      throw (IO.userError "expected one lexical preparation response")
    return entry.getObjValD "lexical"
  let writerData := f.root / "data"
  let privateWarm ← warm "" writerData
  require (privateWarm.getObjValD "added" == toJson (1 : Nat) && !(← (database / "derived").pathExists))
    "read-only warm did not keep its lexical index private"
  let projectWarm ← warm "write = \"project\"\n" writerData
  let current ← DB.PageMap.pin database
  let some shared ← RetrievalResearch.Index.openAt? current .database |
    throw (IO.userError "writer warm reused a private index without publishing the project view")
  let unit := (RetrievalResearch.tokens "dispatcher").head!
  let (items,count) ← shared.posting unit
  require (projectWarm.getObjValD "added" == toJson (1 : Nat) && count == 1 && items.length == 1)
    "project warm did not publish the confirmed original posting"
  let readerData := f.root / "new-reader"
  let borrowed ← warm "" readerData
  require (borrowed.getObjValD "added" == toJson (0 : Nat) &&
      !(← (readerData / "read-cache" / current.head.identity / "lexical").pathExists))
    "an independent reader rebuilt an available project lexical index"
  IO.println "Core lifecycle: private lexical readiness cannot complete project warm, fresh reader borrows the published index"

def locked (path : System.FilePath) (action : IO α) : IO α := do
  let lock ← IO.FS.Handle.mk path .append
  lock.lock
  try action finally lock.unlock

def publisherPreparesAfterWriterExit (f : Fixture) : IO Unit := do
  let database := f.root / "work.egg"
  let _ ← Persistence.create database
  let source ← DB.PageMap.pin database
  let data := f.root / "data"
  FileSystem.privateDirectory data
  -- The hook children use f.env. Hold each claim beside its actual index,
  -- including the private cache under the fixture data root.
  let cache ← DB.Sidecar.childDirectory data "read-cache"
  let privateIndex ← DB.Sidecar.childDirectory cache source.head.identity
  let sharedIndex ← DB.Sidecar.prepare (.ofSnapshot source) .database
  let checked ← withIndexDrainClaim (privateIndex / indexDrainName source.head.identity .user) do
    let saved ← withIndexDrainClaim (sharedIndex.directory / indexDrainName source.head.identity .database) do
      discard <| f.start "last-writer"
      discard <| f.hook "PreToolUse" "last-writer" [
        ("tool_name", .str "shell"), ("tool_use_id", .str "probe"),
        ("tool_input", Json.mkObj [("command", .str "cat clock.c")])]
      f.post "PUBLISHER_RECOVERY_ORIGINAL" "last-writer"
      f.saved "PUBLISHER_RECOVERY_ORIGINAL"
      discard <| f.hook "SessionEnd" "last-writer"
      let writer ← f.endpoint "last-writer"
      discard <| Daemon.exchange writer "shutdown"
      Daemon.awaitStopped writer
      let current ← DB.PageMap.pin database
      require ((← WindowOwners.open? current .database).isNone)
        "the original was prepared before the writer exited"
      let publisher ← IO.ofExcept (fromJson? (← readObject (data / "publisher" / "endpoint.json")) :
        Except String Daemon.Endpoint)
      discard <| Daemon.exchange publisher "ping"
      pure current.head
    let some saved := saved | throw (IO.userError "could not hold shared preparation for the fixture")
    awaitCondition (do
      let current ← DB.PageMap.pin database
      let some _ ← WindowOwners.open? current .database | return false
      let some lexical ← RetrievalResearch.Index.openAt? current .database | return false
      let some _ ← Synapses.Index.open? current .database .shared | return false
      let token := (RetrievalResearch.tokens "PUBLISHER_RECOVERY_ORIGINAL").head!
      let (_,count) ← lexical.posting token
      return current.head.identity == saved.identity && current.head.revision ≥ saved.revision && count > 0)
      "publisher preparation while private preparation is held and all writers exited"
  require checked.isSome "could not hold private preparation for the fixture"
  IO.println "Core lifecycle: shared preparation progressed after the final writer exited with private preparation held"

def killPid (pid : Nat) : IO Unit := do
  let _ ← IO.Process.output { cmd := "/bin/kill", args := #["-KILL", toString pid] }

def firstTests (f : Fixture) : IO Unit := do
  let _ ← f.start
  f.post "EARLY_RESULT"
  f.saved "EARLY_RESULT"
  let pending ← readObject (f.files / "pending.json")
  require (pending.getObjValD "finalMessage" == .null) "partial work became a final answer"
  let initial ← f.start "reader"
  let reply ← f.hook "PreToolUse" "reader" [("tool_name", .str "shell"), ("tool_use_id", .str "reuse"),
    ("tool_input", Json.mkObj [("command", .str "cat clock.c")])]
  require ((initial.compress ++ reply.compress).contains "EARLY_RESULT") "partial work not reusable"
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

def outputExtentTest (truncated : Bool) (f : Fixture) : IO Unit := do
  let firstLine := "int captured_prefix = 11;"
  let middle := "int requested_condition = 21;"
  let lastLine := "int captured_suffix = 31;"
  let full := "\n".intercalate [firstLine, middle, lastLine]
  let excerpt := "\n".intercalate [
    "Warning: truncated output (original token count: 26)", "Total output lines: 3", "",
    firstLine, "…8 tokens truncated…", lastLine]
  let output := if truncated then excerpt else full
  IO.FS.writeFile (f.root / "clock.c") (full ++ "\n")
  let tool := fun id => [("tool_name", Json.str "functions.exec_command"), ("tool_use_id", Json.str id),
    ("tool_input", Json.mkObj [("cmd", .str "cat clock.c")])]
  let _ ← f.start "seed"
  let _ ← f.hook "PreToolUse" "seed" (tool "captured")
  let _ ← f.hook "PostToolUse" "seed" (tool "captured" ++
    [("tool_response", Json.mkObj [("output", .str output), ("exit_code", toJson (0 : Nat))])])
  f.saved firstLine
  let initial ← f.start "reader"
  let reply ← f.hook "PreToolUse" "reader" (tool "repeated")
  let context := initial.compress ++ reply.compress
  let denied := (reply.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" == .str "deny"
  require (context.contains firstLine && context.contains lastLine) "saved result excerpt was lost"
  require (context.contains middle == !truncated) "replay altered which original bytes were received"
  if truncated then
    require (context.contains "Warning: truncated output") "capture lost its explicit truncation notice"
    require (!denied) "an incomplete previous capture suppressed a complete later read"
  else
    require denied "a complete previous capture did not reuse the same unchanged Work"
  IO.println s!"Core lifecycle: truncated={truncated} retained observed bytes, denied={denied}"

def observedLinePublication (f : Fixture) : IO Unit := do
  let _ ← f.start "writer"
  let record := fun (path option : String) (value : Nat) => do
    let line := s!"    return {value};"
    let source := "int evaluate(void) {\n  if (OPT_" ++ option ++
      ") {\n" ++ line ++ "\n  }\n  return 0;\n}\n"
    IO.FS.writeFile (f.root / path) source
    let fields := [("tool_name", Json.str "functions.exec_command"), ("tool_use_id", Json.str path),
      ("tool_input", Json.mkObj [("cmd", .str ("cat " ++ path))])]
    let _ ← f.hook "PreToolUse" "writer" fields
    let output ← IO.Process.output {cmd := "/bin/cat", args := #[path], cwd := some f.root}
    require (output.exitCode == 0 && output.stdout == source) "unexpected native output"
    let _ ← f.hook "PostToolUse" "writer" (fields ++ [("tool_response", Json.mkObj [
      ("output", .str output.stdout), ("exit_code", toJson output.exitCode.toNat)])])
    f.saved line
    let some (fingerprint,_) ← SourceEvidence.fingerprint (f.root / path) ((← IO.monoMsNow)+2000) |
      throw (IO.userError "reference file fingerprint was not captured")
    pure (⟨path,fingerprint.root,fingerprint.bytes⟩ : Synapses.File)
  let db := f.root / "work.egg"
  let prepared := fun file parts => do
    let result ← IO.mkRef none
    awaitCondition (do
      let pinned ← DB.PageMap.pin db
      let some current ← Synapses.ObservedOperationCache.openAt? pinned .database | return false
      let hits ← Synapses.ObservedOperationCache.optionBlocks current.index file parts 64
        ((← IO.monoMsNow)+1000)
      let #[hit] := hits | return false
      result.set (some (current,hit))
      return true) "background original line publication"
    let some hit ← result.get | throw (IO.userError "indexed witness was lost")
    return hit
  let first ← record "early.c" "original_switch" 731
  let (prior,old) ← prepared first ["original","switch"]
  require (old.first == 2 && old.last == 4)
    s!"option witness did not preserve the whole branch and its closing line: {old.first}–{old.last}"
  IO.FS.writeFile (f.root / "early.c") "int another_version(void);\n"
  let next ← record "later.c" "later_switch" 947
  let (current,new) ← prepared next ["later","switch"]
  require (current.manifest.source.revision > prior.manifest.source.revision)
    "index did not advance with source publication"
  let retained ← Synapses.ObservedLineIndex.readOwner current.index current.manifest.source.identity old.owner
  let rows ← Synapses.ObservedLineIndex.readOwner current.index current.manifest.source.identity new.owner
  require (retained.any (fun row => row.key.file == first && row.key.line == 3 &&
      row.code == "    return 731;") && retained.any (fun row => row.key.file == first &&
      row.key.line == 4 && row.code == "  }") && rows.any (fun row => row.key.file == next &&
      row.key.line == 3 && row.code == "    return 947;")) "source update lost an original witness"
  let absent ← Synapses.ObservedOperationCache.optionBlocks prior.index next ["later","switch"] 64
    ((← IO.monoMsNow)+1000)
  require absent.isEmpty "an older reader saw a future option"
  IO.println s!"Core lifecycle: SAVE advanced original option publication from {prior.manifest.source.revision} to {current.manifest.source.revision}"

def contentionTests (f : Fixture) : IO Unit := do
  let _ ← f.start
  locked (f.root / "work.egg.guard") do
    f.post "AFTER_AUTHORITY_LOCK"
    awaitCondition ((!·.isEmpty) <$> f.queue) "checkpoint while authority locked"
    let start ← IO.monoMsNow
    let _ ← f.hook "Stop"
    require ((← IO.monoMsNow) - start < 2500) "Stop waited for the authority lock"
    IO.sleep 1300
    require (!(← f.queue).isEmpty && !(← f.contains "AFTER_AUTHORITY_LOCK")) "busy-authority receipt lost"
  f.saved "AFTER_AUTHORITY_LOCK"
  awaitCondition ((·.isEmpty) <$> f.queue) "authority queue drain"
  let _ ← f.start "journal"
  locked (f.files "journal" / "save.guard") do
    f.post "RECOVERED_JOURNAL" "journal"
    for path in ← f.queue "journal" do IO.FS.removeFile path
    require (!(← f.contains "RECOVERED_JOURNAL")) "save fixture failed to stop consumer"
  f.saved "RECOVERED_JOURNAL"
  IO.println "Core lifecycle: authority contention and journal recovery passed"

def crashTests (f : Fixture) : IO Unit := do
  let _ ← f.start
  let marker := f.root / "lock-held"
  let owner ← IO.Process.spawn {
    cmd := f.helper.toString
    args := #["hold-lock", (f.root / "work.egg.guard").toString, marker.toString]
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
  let _ ← f.start "restart"
  locked (f.root / "work.egg.guard") do
    f.post "AFTER_MANAGER_CRASH" "restart"
    let before ← f.endpoint "restart"
    killPid before.pid
    -- SessionStart registers inline. An ordinary prompt must reopen the
    -- manager even when its turn is already staged.
    let _ ← f.hook "UserPromptSubmit" "restart" [("prompt", .str "Inspect the clock implementation")]
    awaitCondition (do return (← f.endpoint "restart").secret != before.secret)
      "manager replacement after restart"
  f.saved "AFTER_MANAGER_CRASH"
  let _ ← f.start "writer"
  locked (f.root / "work.egg.guard") do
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
  let _ ← f.hook "UserPromptSubmit" "chat" [("prompt", .str "Inspect the clock implementation")]
  let _ ← f.start "second"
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
  let _ ← f.start "seed"
  f.post "FIRST_CLOCK_OBSERVATION" "seed"
  f.saved "FIRST_CLOCK_OBSERVATION"
  let initial ← f.start "reader"
  let fields := [("tool_name", .str "shell"), ("tool_use_id", .str "first"),
    ("tool_input", Json.mkObj [("command", .str "cat clock.c")])]
  let first ← f.hook "PreToolUse" "reader" fields
  require ((initial.compress ++ first.compress).contains "FIRST_CLOCK_OBSERVATION") "first outcome not reused"
  let manager := (← f.endpoint "reader").pid
  let listing ← IO.Process.run {cmd := "ps", args := #["-axo","ppid=,args="]}
  require (!(listing.splitOn "\n").any fun line =>
    (line.splitOn " " |>.filter (!·.isEmpty)).head? == some (toString manager) &&
      (line.splitOn "codex-worker search").length > 1)
    "completed search retained its process"
  let _ ← f.start "second-seed"
  f.post "SECOND_CLOCK_OBSERVATION" "second-seed"
  f.saved "SECOND_CLOCK_OBSERVATION"
  let fields := fields.map fun (k,v) => (k, if k == "tool_use_id" then .str "second" else v)
  let second ← f.hook "PreToolUse" "reader" fields
  require ((second.compress.splitOn "SECOND_CLOCK_OBSERVATION").length > 1) "new evidence ignored after prior denial"
  let again ← f.hook "PreToolUse" "reader" (fields.map fun (k,v) => (k, if k == "tool_use_id" then .str "third" else v))
  require (!((again.getObjValD "hookSpecificOutput").getObjVal? "permissionDecision").isOk)
    "unchanged evidence caused repeated denial"
  let _ ← f.start "lost-receipt"
  let _ ← f.hook "PostCompact" "lost-receipt"
  let endpoint ← f.endpoint "lost-receipt"
  let lost := String.ofList (List.replicate 64 'b')
  let _ ← Daemon.exchange endpoint "hook" (f.input "PreToolUse" "lost-receipt" (fields ++ [("_eggshell_receipt", .str lost)]))
  let delivered := do
    let state ← readObject (f.files "lost-receipt" / "state.json")
    let graphs ← IO.ofExcept (state.getObjValAs? (List String) "deliveredGraphs")
    pure (graphs.any (·.startsWith "g:"))
  require (!(← delivered)) "lost receipt marked graph delivered"
  let _ ← f.hook "PostCompact" "lost-receipt"
  let _ ← Daemon.exchange endpoint "ack" (Json.mkObj [("receipt", .str lost)])
  require (!(← delivered)) "old-context receipt was accepted"
  IO.println "Core lifecycle: changed evidence, unchanged denial suppression and lost/stale receipts passed"

def contextResetTest (f : Fixture) : IO Unit := do
  let marker := "ORIGINAL_CONTEXT_AFTER_COMPACTION_82915"
  let _ ← f.start "context-seed"
  f.post marker "context-seed"
  f.saved marker
  let reader := "context-reader"
  let native : ToolEvent := {
    name := "shell", useId := "read"
    input := (Json.mkObj [("command", .str "cat clock.c")]).compress, response := ""}
  let prompt := [("prompt", .str (canonicalToolWork native))]
  let start := fun source => f.hook "SessionStart" reader [("source", .str source)]
  let compact := fun trigger => f.hook "PostCompact" reader [("trigger", .str trigger)]
  let stateFile := f.files reader / "state.json"
  let context := fun (reply : Json) => ((reply.getObjValD "hookSpecificOutput").getObjValAs? String
    "additionalContext").toOption.getD ""
  let _ ← start "startup"
  let first ← f.hook "UserPromptSubmit" reader prompt
  require ((context first).contains marker) "first prompt omitted the stored fixture"
  let before ← readObject stateFile
  let _ ← start "resume"
  let resumed ← readObject stateFile
  require (before.getObjValD "deliveredGraphs" != .arr #[] &&
    before.getObjValD "deliveredGraphs" == resumed.getObjValD "deliveredGraphs")
    "ordinary resume discarded the delivered originals"
  let _ ← compact "auto"
  let restored ← start "compact"
  require (((restored.getObjValD "hookSpecificOutput").getObjValD "hookEventName") == .str "SessionStart" &&
    (context restored).contains marker) "automatic compaction did not restore the original in the active turn"
  let _ ← compact "auto"
  let _ ← f.hook "Interrupt" reader
  let obsolete ← start "compact"
  require ((context obsolete).isEmpty) "an interrupted turn replayed an obsolete compaction"
  let _ ← compact "manual"
  let manual ← start "compact"
  require ((context manual).isEmpty) "manual compaction replayed an old request"
  let active ← f.hook "UserPromptSubmit" reader (prompt ++ [("turn_id", .str "before-clear")])
  let beforeClear ← readObject stateFile
  require ((context active).contains marker && beforeClear.getObjValD "deliveredGraphs" != .arr #[])
    "clear fixture did not establish a delivered original"
  let _ ← start "clear"
  let cleared ← readObject stateFile
  require (cleared.getObjValD "deliveredGraphs" == .arr #[] &&
    cleared.getObjValD "compactionContinuation" == .null &&
    !(← (f.files reader / "pending.json").pathExists))
    "clear retained previous delivery claims or an active turn"
  let fresh ← f.hook "UserPromptSubmit" reader (prompt ++ [("turn_id", .str "after-clear")])
  require ((context fresh).contains marker) "clearing the context suppressed the stored original"
  IO.println "Core lifecycle: active compaction restores native source evidence, interruption invalidates replay, and clear starts a fresh context"

def deadlineTest (f : Fixture) : IO Unit := do
  let _ ← f.start "seed"
  f.post "DEADLINE_SEED" "seed"
  let _ ← f.hook "Stop" "seed" [("last_assistant_message", .str "Clock result for retrieval")]
  f.saved "Clock result for retrieval"
  let _ ← f.hook "SessionStart" "deadline"
  let _ ← f.hook "PostCompact" "deadline"
  let marker := f.root / "expired-provider-pids"
  let config := f.root / "expired.toml"
  let command := toJson [f.helper.toString, "keyed-search-provider", marker.toString]
  IO.FS.writeFile config ((← IO.FS.readFile f.config).replace "semantic_matcher = false" ("semantic_matcher = " ++ command.compress))
  let endpoint ← f.endpoint "deadline"
  let clock ← Daemon.exchange endpoint "ping" .null
  let some peer := clock.toNat? | throw (IO.userError "invalid peer monotonic clock")
  -- Include process startup on a loaded runner. The fixture provider still
  -- blocks for 60 seconds, so a return near this deadline requires cancellation.
  let budget := 3000
  let start ← IO.monoMsNow
  let output ← Daemon.exchange endpoint "hook" (f.input "UserPromptSubmit" "deadline" [
    ("prompt", .str "Recall the clock result"), ("_eggshell_config", .str config.toString),
    ("_eggshell_deadline", toJson (peer + budget)),
    ("_eggshell_receipt", .str (String.ofList (List.replicate 64 'a')))])
  require ((← IO.monoMsNow) - start < budget + 1200) "expired search exceeded its transport deadline"
  let parsed ← IO.ofExcept (Json.parse output)
  require (← marker.pathExists)
    s!"deadline fixture never started: {parsed.getObjValD "systemMessage"}"
  let context := parsed.getObjValD "hookSpecificOutput" |>.getObjValD "additionalContext"
  require (context.compress.contains "Clock result for retrieval" &&
      (parsed.getObjValD "systemMessage").compress.contains "timed out" &&
      !((parsed.getObjValD "hookSpecificOutput").getObjVal? "permissionDecision").isOk)
    "semantic expiry failed to deliver the original DB body and unfinished status as advisory context"
  let pids ← IO.ofExcept (fromJson? (← readObject marker) : Except String (List Nat))
  for pid in pids do
    let status ← IO.Process.output { cmd := "ps", args := #["-o", "stat=", "-p", toString pid] }
    require (status.stdout.trimAscii.isEmpty || status.stdout.trimAscii.toString.startsWith "Z") "expired provider survived"
  IO.FS.removeFile marker
  let probe ← f.hook "PreToolUse" "deadline" [
    ("tool_name", .str "shell"), ("tool_use_id", .str "new-probe"),
    ("tool_input", Json.mkObj [("command", .str "cat never-before-read.h")])]
  require (probe == Json.mkObj [] && !(← marker.pathExists))
    "work certification entered the prompt's recommendation provider"
  f.post "SAVED_AFTER_DEADLINE" "deadline"
  f.saved "SAVED_AFTER_DEADLINE"
  IO.println "Core lifecycle: expired search was reaped and subsequent work saved"

def hungSearchTest (f : Fixture) : IO Unit := do
  let _ ← f.start "seed"
  f.post "SEARCH_SEED" "seed"
  let _ ← f.hook "Stop" "seed" [("last_assistant_message", .str "Clock investigation completed")]
  f.saved "Clock investigation completed"
  let marker := f.root / "provider-pids"
  let config := f.root / "slow.toml"
  let command := toJson [f.helper.toString, "keyed-search-provider", marker.toString]
  IO.FS.writeFile config ((← IO.FS.readFile f.config).replace "semantic_matcher = false" ("semantic_matcher = " ++ command.compress))
  let input := f.input "UserPromptSubmit" "slow" [("prompt", .str "What did we find about the clock?")]
  let task ← IO.asTask (f.runHook input (config := some config)) .dedicated
  awaitCondition marker.pathExists "hung provider startup"
  let pids ← IO.ofExcept (fromJson? (← readObject marker) : Except String (List Nat))
  try
    f.post "SAVED_DURING_HUNG_SEARCH" "slow"
    f.saved "SAVED_DURING_HUNG_SEARCH"
    let start ← IO.monoMsNow
    let _ ← f.start "independent"
    require ((← IO.monoMsNow) - start < 3000) "search blocked another chat"
    let start ← IO.monoMsNow
    let _ ← f.hook "Stop" "slow"
    require ((← IO.monoMsNow) - start < 2500) "search blocked Stop"
    let some output ← Worker.awaitUntil task ((← IO.monoMsNow) + 4000) |
      throw (IO.userError "search owner failed to stop")
    require (output.exitCode == 0) s!"cancelled search client failed: {output.stderr}"
    let reply ← IO.ofExcept (Json.parse output.stdout)
    let incomplete ← IO.ofExcept (Json.parse (Daemon.incompleteHook "UserPromptSubmit"))
    require (reply == Json.mkObj [] || reply == incomplete)
      s!"cancelled search returned evidence or authority: {reply.compress}"
    for pid in pids do
      awaitCondition (do
        let result ← IO.Process.output { cmd := "ps", args := #["-o", "stat=", "-p", toString pid] }
        let status := result.stdout.trimAscii.toString
        return status.isEmpty || status.startsWith "Z") "provider process-group cleanup"
  finally for pid in pids do killPid pid
  IO.println "Core lifecycle: hung search preserves saves, independent chats, Stop and process cleanup"

def withFixture (test : Fixture → IO Unit) : IO Unit := do
  let root ← IO.FS.createTempDir
  let root ← IO.FS.realPath root
  let f : Fixture := ⟨root, ← IO.FS.realPath ".lake/build/bin/eggshell", ← IO.appPath⟩
  let config := "semantic_matcher = false\ndefault = \"work\"\n[eggs]\nproject = \"work.egg\"\n[profiles.work]\nread = [\"project\"]\nwrite = \"project\"\n"
  IO.FS.writeFile f.config config
  IO.FS.writeFile (root / ".eggshell.toml") (config.replace "semantic_matcher = false\n" "")
  let runTest : IO Unit := do
    try test f
    catch error =>
      IO.eprintln s!"Lifecycle fixture failed before cleanup: {error}"
      throw error
  try runTest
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
      awaitCondition (not <$> Numerical.alive pid) "fixture manager shutdown"
    let publisher := root / "data" / "publisher" / "endpoint.json"
    if ← publisher.pathExists then
      let endpoint ← IO.ofExcept (fromJson? (← readObject publisher) : Except String Daemon.Endpoint)
      let _ ← Daemon.exchange endpoint "shutdown" .null (budget := 5000)
      awaitCondition (not <$> Numerical.alive endpoint.pid) "fixture publisher shutdown"
    IO.FS.removeDirAll root

def main (args : List String) : IO UInt32 := do
  match args with
  | ["shared-lexical"] => withFixture lexicalPublicationScope *> pure 0
  | ["publisher-preparation"] => withFixture publisherPreparesAfterWriterExit *> pure 0
  | ["observed-lines"] => withFixture observedLinePublication *> pure 0
  | ["deadline"] => withFixture deadlineTest *> pure 0
  | ["hung-search"] => withFixture hungSearchTest *> pure 0
  | ["delivery"] => withFixture deliveryTests *> pure 0
  | ["context-reset"] => withFixture contextResetTest *> pure 0
  | ["output-extent"] =>
      withFixture (outputExtentTest false)
      withFixture (outputExtentTest true)
      pure 0
  | ["hold-lock", path, marker] =>
      locked (.mk path) do
        IO.FS.writeFile (.mk marker) "ready"
        IO.sleep 60000
      pure 0
  | ["sleep"] => IO.sleep 60000 *> pure 0
  | ["keyed-search-provider", marker] =>
      let _ ← (← IO.getStdin).getLine
      let child ← IO.Process.spawn { cmd := (← IO.appPath).toString, args := #["sleep"] }
      IO.FS.writeFile (.mk marker) (toJson [(← IO.Process.getPID).toNat, child.pid.toNat]).compress
      IO.sleep 60000
      pure 0
  | [] =>
      for test in [firstTests, outputExtentTest false, outputExtentTest true, contentionTests,
          crashTests, isolationTests, deliveryTests, contextResetTest, deadlineTest, hungSearchTest, observedLinePublication,
          lexicalPublicationScope, publisherPreparesAfterWriterExit] do withFixture test
      pure 0
  | _ => throw (IO.userError "invalid lifecycle fixture command")

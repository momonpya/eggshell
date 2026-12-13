module
public import tests.integration.HookFixture

@[expose] public section
open Lean Eggshell Eggshell.Plugin

def Fixture.command (f : Fixture) (args : Array String) : IO IO.Process.Output :=
  IO.Process.output {
    cmd := f.binary.toString
    args := #["egg"] ++ args
    cwd := some f.root
    env := f.env.push ("CODEX_THREAD_ID", some "chat") }

def Fixture.records (f : Fixture) (name := "chat") : SessionFiles :=
  let dir := f.files name
  ⟨dir,dir / "state.json",dir / "pending.json",dir / "state"⟩

def disabledTurn (f : Fixture) : IO Unit := do
  let _ ← f.hook "SessionStart"
  IO.FS.withFile f.config .append fun file => file.putStr "\n[profiles.off]\nread = []\n"
  require ((← f.command #["next","off"]).exitCode == 0) "could not select opt-out"
  for _ in [:2] do
    let _ ← f.hook "UserPromptSubmit" "chat" [("prompt", .str "IGNORED_QUESTION")]
  f.post "IGNORED_OUTPUT"
  let _ ← f.hook "Stop" "chat" [("last_assistant_message",.str "IGNORED_FINAL")]
  require (!(← f.records.pending.pathExists) && !(← (toolDirectory f.records "turn").pathExists)
    && !(← (closedTurnPath f.records "turn").pathExists) && (← f.queue).isEmpty)
    "an opted-out prompt or result was journaled"
  let _ ← f.runHook ((f.input "UserPromptSubmit" "chat" [("prompt",.str "allowed")]).setObjVal! "turn_id" "next")
  require (← f.records.pending.pathExists) "the opt-out leaked into the next turn"
  IO.println "PASS one-turn opt-out, repeated prompt and resumption"

def journalKeep (f : Fixture) : IO Unit := do
  IO.FS.withFile f.config .append fun file => file.putStr "\n[profiles.private]\nread = [\"project\"]\n"
  let _ ← f.hook "SessionStart"
  require ((← f.command #["use","private"]).exitCode == 0) "private selection failed"
  let _ ← f.start
  let padding := String.ofList (List.replicate 960000 'x')
  for i in [:9] do f.post s!"report {i} {padding} end {i}" "chat" s!"tool-{i}"
  let _ ← f.hook "Stop" "chat" [("last_assistant_message", .str "joint conclusion")]
  let path := toolReceiptPath f.records "turn" "tool-2"
  let body ← IO.FS.readBinFile path
  IO.FS.writeFile path "{"
  let failed ← f.command #["keep","project"]
  require (failed.exitCode != 0 && (← f.records.pending.pathExists) &&
    !(← (f.root / "work.egg" / "head").pathExists)) "a damaged receipt was silently discarded"
  IO.FS.writeBinFile path body
  let some pending ← readPending? f.records | throw (IO.userError "missing recoverable turn")
  require (pending.tools.length == 9 && (toJson pending).compress.utf8ByteSize > Daemon.maxFrameBytes)
    "fixture did not cross the transport boundary"
  let success ← f.command #["keep","project"]
  require (success.exitCode == 0 && !(← f.records.pending.pathExists)) success.stderr
  let snapshot ← DB.PageMap.pin (f.root / "work.egg")
  let compiled ← IO.ofExcept (compile (← Persistence.Store.header snapshot) pending snapshot.directory.toString)
  for original in compiled.transaction.stagedValues do
    require ((← Persistence.Store.liveRoot? snapshot original).isSome) "a complete original root was lost"
  IO.println "PASS corrupt receipt retained and repaired, all roots of oversized turn present"

def abandonedTurns (f : Fixture) : IO Unit := do
  let records := f.records "away"
  let target := (f.root / "work.egg").toString
  let turn : PendingTurn := {
    sessionId := "away", turnId := "abandoned", cwd := f.root.toString
    prompt := "find original", profile := "work", semanticMatcher := none
    read := [target], write := some target, handoffChars := 24000, projection := .automatic
    finalMessage := some "LATE_ARCHIVED_RESULT", closed := true }
  let lane := records.directory / "checkpoints"
  FileSystem.privateDirectory lane
  for i in [:8] do IO.FS.writeFile (lane / s!"!{i}.json") "{"
  queueCheckpoint records turn
  let late := f.records "closed"
  let archived := {turn with sessionId := "closed", turnId := "previous"}
  writeJson (closedTurnPath late archived.turnId) archived
  let tool : ToolEvent := ⟨"read","late","{}","ORIGINAL_AFTER_MANAGER_EXIT",none⟩
  writeJson (capturePath late archived.turnId tool.useId) (archived.turnId,tool.useId)
  recordTool late archived.turnId tool
  let _ ← f.start "active"
  f.saved "LATE_ARCHIVED_RESULT"
  f.saved "ORIGINAL_AFTER_MANAGER_EXIT"
  require ((← f.queue "away").size ≥ 8) "undecodable items were deleted"
  IO.println "PASS recovery reaches a later turn past eight unreadable entries"

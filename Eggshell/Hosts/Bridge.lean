module

public import Eggshell.Codex.Daemon
public import Eggshell.Hosts.Contracts

@[expose] public section

open Lean Eggshell Eggshell.Plugin Eggshell.Hosts

namespace Eggshell.Hosts.Bridge

def draftPath (files : SessionFiles) (turn : String) : System.FilePath :=
  files.directory / "adapter-drafts" /
    (Blake3.hex (Blake3.digest "eggshell.turn".toUTF8 [turn.toUTF8]) ++ ".json")

def turnPath (files : SessionFiles) (turn : String) : System.FilePath :=
  files.directory / "adapter-turns" /
    (Blake3.hex (Blake3.digest "eggshell.turn".toUTF8 [turn.toUTF8]) ++ ".json")

/-- Retain the engine's original write authorization for late terminal hooks.
    This is an immutable engine value, not a second graph or search policy. -/
def rememberTurn (input : Json) : IO Unit := do
  if optionalString input "hook_event_name" != some "UserPromptSubmit" then return
  let session ← IO.ofExcept (requiredString input "session_id")
  let turn ← IO.ofExcept (requiredString input "turn_id")
  withSession session fun files => do
    let some state ← readState? files | return
    let some pending ← readPendingBase? files | return
    if !state.enabled || pending.turnId != turn || pending.write.isNone then return
    writeJson (turnPath files turn) { pending with tools := [], inFlight := [] }

/-- A tool started under an earlier turn keeps that turn's write target even
    when its terminal hook arrives after the engine has sealed/deferred it. -/
def captureLateResult (input : Json) : IO Unit := do
  if optionalString input "hook_event_name" != some "PostToolUse" then return
  let session ← IO.ofExcept (requiredString input "session_id")
  let turn ← IO.ofExcept (requiredString input "turn_id")
  withSession session fun files => do
    let some state ← readState? files | return
    if !state.enabled then return
    let current ← readPendingBase? files
    if current.any (fun pending => pending.turnId == turn && !pending.closed && pending.finalMessage.isNone) then return
    let some original ← (readJson? (turnPath files turn) : IO (Option PendingTurn)) | return
    let tool ← IO.ofExcept (toolFromHook input true)
    queueCheckpoint files {
      original with tools := [tool], inFlight := [], finalMessage := none, closed := false }

/-- Some hosts report answer text before loop completion. A candidate is local
    host state, never a final engine outcome. Respect the selected turn's
    write profile, including a one-turn read-only override. -/
def draftAnswer (input : Json) : IO Unit := do
  let session ← IO.ofExcept (requiredString input "session_id")
  let turn ← IO.ofExcept (requiredString input "turn_id")
  withSession session fun files => do
    let some state ← readState? files | return
    let some pending ← readPendingBase? files | return
    if !maySaveAnswer state.enabled pending.write.isSome
        (pending.turnId == turn && !pending.closed) true then return
    let text ← IO.ofExcept (requiredString input "text")
    writeJson (draftPath files turn) text

def attachDraft (input : Json) : IO Json := do
  if optionalString input "hook_event_name" != some "Stop" then return input
  let session ← IO.ofExcept (requiredString input "session_id")
  let some turn := optionalString input "turn_id" | return input
  withSession session fun files => do
    let path := draftPath files turn
    let state ← readState? files
    let pending ← readPendingBase? files
    let permitted := maySaveAnswer (state.any (·.enabled))
      (pending.any (·.write.isSome))
      (pending.any fun p => p.turnId == turn && !p.closed)
      (input.getObjValD "_adapter_use_draft" == true)
    let text : Option String ← if permitted then
        readJson? path
      else pure none
    removeIfExists path
    pure (text.map (fun text => input.setObjVal! "last_assistant_message" (toJson text)) |>.getD input)

/-- Deliver a normalized host event to the resident memory engine.
    When `alreadyCaptured` is true, the caller already journaled the terminal
    payload under its own transaction, avoiding duplicate writes. -/
def deliver (raw : Json) (alreadyCaptured : Bool := false)
    (budgetOverrideMs : Option Nat := none) : IO Json := do
  let input ← attachDraft (Daemon.attachClientConfig raw (← IO.getEnv "EGGSHELL_CONFIG"))
  unless alreadyCaptured do
    captureTerminal input
    captureLateResult input
  let event := (optionalString input "hook_event_name").getD ""
  let fast := ["Stop", "Interrupt", "PostCompact", "SessionEnd"].contains event ||
    (event == "SessionStart" && optionalString input "source" == some "compact")
  let budget := budgetOverrideMs.getD (if fast then 2000 else 26000)
  let deadline := (← IO.monoMsNow) + budget
  let receipt := Blake3.hex (← IO.getRandomBytes 16)
  let rpcDeadline := if budget > 250 then deadline - 250 else deadline
  let clientDeadline := if budget > 150 then deadline - 150 else deadline
  let input := input.setObjVal! "_eggshell_deadline" (toJson rpcDeadline)
    |>.setObjVal! "_eggshell_receipt" (toJson receipt)
  let result ← Daemon.boundedRpc "hook" input clientDeadline
  rememberTurn input
  let some result := result |
    throw (IO.userError "memory hook did not return before its delivery deadline; captured results remain queued")
  let reply ← IO.ofExcept (Json.parse result)
  if let some error := optionalString reply "error" then throw (IO.userError error)
  let output ← IO.ofExcept (Json.parse ((optionalString reply "output").getD "{}"))
  let session ← IO.ofExcept (requiredString input "session_id")
  let writable ← withSession session fun files => do
    let state ← readState? files
    let pending ← readPendingBase? files
    pure <| state.any (·.enabled) && pending.any fun pending =>
      optionalString input "turn_id" == some pending.turnId && pending.write.isSome
  pure (Json.mkObj [("ok", toJson true), ("output", output),
    ("writable", toJson writable),
    ("session_id", input.getObjValD "session_id"), ("receipt", toJson receipt)])

/-- The host acknowledges only after emitting a supported host response. -/
def acknowledgeDelivery (input : Json) : IO Unit := do
  let _ ← Daemon.boundedRpc "ack" input ((← IO.monoMsNow) + 2000)
  pure ()

end Eggshell.Hosts.Bridge

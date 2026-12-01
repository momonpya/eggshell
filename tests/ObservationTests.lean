module
public import Eggshell.Worker
import Eggshell.ContractAudit
@[expose] public section
open Lean Eggshell Eggshell.Plugin

def requireObservation (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def observationFailure (action : IO α) : IO Bool := do
  try let _ ← action; pure false catch _ => pure true

def main : IO UInt32 := do
  let root ← IO.FS.createTempDir
  let root ← IO.FS.realPath root
  try
    let files : SessionFiles := {
      directory := root
      state := root / "state.json"
      pending := root / "pending.json"
      lock := root / "state"
    }
    let pending : PendingTurn := {
      sessionId := "observation-test"
      turnId := "turn"
      cwd := root.toString
      prompt := "Inspect independent clock implementations"
      profile := "work"
      semanticMatcher := none
      read := [(root / "work.egg").toString]
      write := some (root / "work.egg").toString
      handoffChars := 32000
      projection := .automatic
    }
    writeJson files.pending pending
    for ordinal in [0:48] do
      let tool : ToolEvent := {
        name := "shell"
        useId := s!"operation-{ordinal}"
        input := s!"cat clock_{ordinal}.c"
        response := s!"observed clock {ordinal}; " ++ String.ofList (List.replicate 1024 'x')
      }
      recordTool files pending.turnId tool
      queueCheckpoint files { pending with tools := [tool] }
    let request : Worker.Search := {
      pending
      state := { profile := "work" }
      work := "Inspect independent clock implementations"
      enforce := false
      staged := true
    }
    let started ← IO.monoMsNow
    let plans ← Worker.stagedPlans files request
    requireObservation (plans.length == 1) "48 checkpoints recompiled the same live journal"
    let actual ← plans.flatMapM (·.compile files)
    let expected ← IO.ofExcept (stagedGraphValues (← loadToolReceipts files pending))
    requireObservation (actual == expected) "metadata staging changed Value order, bytes, or provenance"
    IO.println s!"48 queued observations plus active turn: one staged compilation, exact prior output, {(← IO.monoMsNow) - started}ms"
    let old : ToolEvent := { name := "shell", useId := "same-id", input := "cat clock.c", response := "old result" }
    let oldRef ← storeToolReceipt files old
    registerToolReceipt files pending.turnId oldRef
    let current := { old with response := "corrected result" }
    let currentRef ← storeToolReceipt files current
    registerToolReceipt files pending.turnId currentRef
    requireObservation (oldRef.id != currentRef.id && (← loadToolReceipt files oldRef) == old &&
      (← loadToolReceipt files currentRef) == current) "later observation overwrote the queued version"
    requireObservation (← observationFailure (loadToolReceipt files { oldRef with useId := "different-id" }))
      "receipt accepted another operation ID"
    requireObservation (← observationFailure (loadToolReceipt files { oldRef with id := "../pending" }))
      "receipt traversed its session storage"
    FileSystem.atomicBytes (← toolReceiptPath files currentRef) "corrupt".toUTF8
    requireObservation (← observationFailure (loadToolReceipt files currentRef)) "receipt accepted altered bytes"
    requireObservation ((← loadToolReceipt files oldRef) == old) "corruption damaged a separate observation"
    let legacy := toolDirectory files "legacy" / "legacy.json"
    writeJson legacy old
    requireObservation ((← readJournalTool? files legacy).any (· == old)) "legacy inline receipt became unreadable"
    IO.println "Immutable observation versions, body integrity, operation binding and legacy receipt migration passed"
    pure 0
  finally IO.FS.removeDirAll root

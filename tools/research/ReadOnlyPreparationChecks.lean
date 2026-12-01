import Eggshell.PluginHooks

open Lean Eggshell Eggshell.Plugin

/-- Operate only in an explicitly empty private test root. All writes are local
repair or journal events; the supplied prepared project is opened for reading. -/
def main (args : List String) : IO Unit := do
  let [db] := args | throw (IO.userError "expected a prepared project")
  let root ← Paths.dataRoot
  unless (← root.readDir).isEmpty do throw (IO.userError "test reader must be empty")
  let src ← DB.PageMap.pin (.mk db)
  let owner := DB.Sidecar.Owner.ofSnapshot src
  let target : IndexTarget := ⟨owner, ["eggshell","search-provider","--model",MiniLM.model], .user⟩
  let check := fun (target : IndexTarget) tickets expected => do
    unless (← readerPrepared src target tickets) == expected do
      throw (IO.userError s!"unexpected reader preparation for {repr target.storage}, tickets {tickets}, expected {expected}")
  check target false true
  check target true false
  check {target with storage := .database} false false
  check {target with owner := {owner with database := ""}} false false
  check {target with command := ["eggshell","search-provider","--model","unprepared-model"]} false false
  PreparationDebt.record owner MiniLM.model SearchProvider.encoderContract .unavailableInput 1
  check target false false
  let ids ← PreparationDebt.capture owner MiniLM.model SearchProvider.encoderContract
  unless ids.length == 1 do throw (IO.userError "repair event disappeared")
  PreparationDebt.acknowledge owner MiniLM.model SearchProvider.encoderContract ids
  check target false true
  discard <| Synapses.Journal.prepare src
  check target false false
  unless (← DB.PageMap.pin (.mk db)).head == src.head do throw (IO.userError "project publication changed")
  IO.println "Prepared project reused, writer/foreign/missing projection/ticket/repair/private journal retained."

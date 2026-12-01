import Eggshell.ObservedLineIndex

open Lean System Eggshell Eggshell.DB Eggshell.Synapses

def main (args : List String) : IO Unit := do
  let [database,workspace] := args | throw (IO.userError "expected DB and immutable workspace")
  let source ← PageMap.pin (.mk database)
  IO.println (← ObservedLineIndex.prepare source (.mk workspace) .database).compress

import tools.research.ObservedOptionInventory
open Lean System

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "prepare_observed_option_state STUDY-DB")
  IO.println (← PrepareObservedOptionState.prepare (.mk path)).compress

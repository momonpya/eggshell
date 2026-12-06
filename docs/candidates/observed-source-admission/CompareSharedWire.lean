module

public import Eggshell.SynapseUsage

public section

open Lean Eggshell Synapses Extraction

def coordinate (row : SharedSpelling) : String :=
  toJson (row.file,row.number,row.code) |>.compress

def bindings (rows : Array SharedSpelling) : Std.HashSet String :=
  rows.foldl (fun found row => row.origins.foldl (fun soFar read =>
    soFar.insert (toJson (row.file,row.number,row.code,read)).compress) found) {}

def covers (known other : Std.HashSet String) : Bool := other.all known.contains

def main (args : List String) : IO Unit := do
  let [parent,candidate] := args | throw (IO.userError "expected two rendered hook bodies")
  let a ← IO.FS.readFile (.mk parent)
  let b ← IO.FS.readFile (.mk candidate)
  let old := sharedSpellings a
  let next := sharedSpellings b
  let oldRows := (old.map coordinate).qsort (· < ·)
  let newRows := (next.map coordinate).qsort (· < ·)
  let oldBindings := bindings old
  let newBindings := bindings next
  IO.println (Json.mkObj [("sameCoordinateText",toJson (oldRows == newRows)),
    ("sameDisplayedReadBindings",toJson (covers oldBindings newBindings && covers newBindings oldBindings)),
    ("beforeRows",toJson oldRows.size),("afterRows",toJson newRows.size),
    ("beforeBytes",toJson a.utf8ByteSize),("afterBytes",toJson b.utf8ByteSize),
    ("beforeBindings",toJson oldBindings.size),("afterBindings",toJson newBindings.size)]).compress

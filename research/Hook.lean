module

public import Eggshell.Sha256
public import Lean.Data.Json.FromToJson
public import Lean.Data.Json.Parser

@[expose] public section

open Lean

/-- Measurement boundary only. Forward the exact native event and output;
do not rewrite the task, tool result, freshness judgment or delivery prompt. -/
def main (args : List String) : IO UInt32 := do
  let [binary, directory] := args | throw (IO.userError "expected binary and run directory")
  let stdin ← IO.getStdin
  let raw ← stdin.readToEnd
  let event ← IO.ofExcept (Json.parse raw)
  let kind := event.getObjValAs? String "hook_event_name" |>.toOption |>.getD "unknown"
  let started ← IO.monoMsNow
  let id := s!"{started}-{← IO.Process.getPID}"
  let root := System.FilePath.mk directory / "hooks" / id
  IO.FS.createDirAll root
  IO.FS.writeFile (root / "input.json") raw
  let child ← IO.Process.spawn {
    cmd := binary, args := #["codex-hook"], stdin := .piped, stdout := .piped, stderr := .piped }
  child.stdin.putStr raw
  child.stdin.flush
  let (_, child) ← child.takeStdin
  let err ← IO.asTask child.stderr.readToEnd .dedicated
  let output ← child.stdout.readToEnd
  let status ← child.wait
  let errors ← IO.ofExcept (← IO.wait err)
  let elapsed := (← IO.monoMsNow) - started
  IO.FS.writeFile (root / "output.json") output
  IO.FS.writeFile (root / "stderr.txt") errors
  IO.FS.writeFile (root / "receipt.json") (Json.mkObj [
    ("event", .str kind), ("elapsed_ms", toJson elapsed), ("exit", toJson status.toNat),
    ("input_sha256", .str (Eggshell.Sha256.hex raw.toUTF8)),
    ("output_sha256", .str (Eggshell.Sha256.hex output.toUTF8))]).pretty
  (← IO.getStdout).putStr output
  (← IO.getStdout).flush
  pure status

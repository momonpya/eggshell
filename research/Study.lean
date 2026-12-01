module

public import Eggshell.Sha256
public import Lean.Data.Json.FromToJson
public import Lean.Data.Json.Parser

@[expose] public section
open Lean

def readJSON (path : System.FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile path))

def copySnapshot (source destination : System.FilePath) : IO Unit := do
  if ← destination.pathExists then throw (IO.userError "snapshot destination exists")
  if let some parent := destination.parent then IO.FS.createDirAll parent
  let output ← IO.Process.output {cmd := "cp", args := #["-R", source.toString, destination.toString]}
  if output.exitCode != 0 then throw (IO.userError output.stderr)
  unless (← IO.FS.readFile (source / "head")) == (← IO.FS.readFile (destination / "head")) do
    throw (IO.userError "copied snapshot changed the committed head")

def trial (root source snapshot : System.FilePath) (cell arm : String) (rep topic : Nat) :
    IO (Json × System.FilePath) := do
  let run := root / "runs" / s!"{cell}-{arm}-{rep}"
  let database := root / "authorities" / s!"{cell}-{arm}-{rep}.egg"
  copySnapshot snapshot database
  let bin := root.parent.getD root / ".." / "build" / "bin"
  let bin ← IO.FS.realPath bin
  let provider := if arm == "current" then "current" else (bin / "semantic_union_provider").toString
  let arguments := #[
    "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
    (bin / "eggshell").toString, (bin / "semantic_union_hook").toString,
    source.toString, run.toString, database.toString, provider,
    (root / s!"prompt-{topic}.txt").toString, (root / "vectors").toString]
  IO.println s!"START {cell} {arm} repetition {rep}"
  (← IO.getStdout).flush
  let output ← IO.Process.output {cmd := (bin / "semantic_union_trial").toString, args := arguments}
  IO.FS.writeFile (run / "driver.txt") (output.stdout ++ output.stderr)
  let receipt ← readJSON (run / "receipt.json")
  let receipt := receipt.setObjVal! "cell" (.str cell) |>.setObjVal! "arm" (.str arm)
    |>.setObjVal! "repetition" (toJson rep)
  IO.println receipt.compress
  (← IO.getStdout).flush
  if output.exitCode != 0 || receipt.getObjValD "complete" != toJson true then
    throw (IO.userError s!"invalid trial: {run}; retained all records")
  let hooks := run / "hooks"
  for entry in ← hooks.readDir do
    let timing ← readJSON (entry.path / "receipt.json")
    let event ← IO.ofExcept (timing.getObjValAs? String "event")
    let elapsed ← IO.ofExcept (timing.getObjValAs? Nat "elapsed_ms")
    let deadline := if ["Stop", "SessionEnd"].contains event then 3000 else 30000
    if elapsed > deadline || timing.getObjValD "exit" != toJson (0 : Nat) then
      throw (IO.userError s!"hook deadline/exit gate failed: {entry.path}")
    let errors ← IO.FS.readFile (entry.path / "stderr.txt")
    if errors.contains "timed out" || errors.contains "failed open" ||
        errors.contains "matcher unavailable" then
      throw (IO.userError s!"hook completion gate failed: {entry.path}")
  pure (receipt, database)

/-- Complete balanced matrix, with the same frozen input per arm/repetition.
Canonical history comes only from current repetition 1. No candidate output
can improve its own later input or contaminate the comparison snapshot. -/
def main (args : List String) : IO UInt32 := do
  let [rootPath, sourcePath, requested] := args |
    throw (IO.userError "expected study root, source and cell")
  let root ← IO.FS.realPath (.mk rootPath)
  let source ← IO.FS.realPath (.mk sourcePath)
  let protocol ← readJSON (root / "protocol.json")
  unless protocol.getObjValD "repetitions_per_cell" == toJson (2 : Nat) do
    throw (IO.userError "prespecified repetition count differs")
  let seedReceipt ← readJSON (root / "seed-app" / "receipt.json")
  unless seedReceipt.getObjValD "complete" == toJson true do
    throw (IO.userError "seed is not committed and indexed")
  let cells := ["initial-topic1", "initial-topic2", "initial-topic3",
    "retained-topic1", "retained-topic2", "retained-topic3"]
  unless cells.contains requested do throw (IO.userError "unknown study cell")
  let index := cells.idxOf requested
  let mut canonical := root / "seed-app" / "memory.egg"
  if index > 0 then
    let previous := cells[index - 1]?.getD ""
    let review ← readJSON (root / (previous ++ "-review.json"))
    unless review.getObjValD "quality_pass" == toJson true do
      throw (IO.userError "previous cell needs quality review before continuing")
    canonical := .mk (← IO.FS.readFile (root / (previous ++ "-canonical.txt"))).trimAscii.toString
  let mut results : List Json ← if ← (root / "results.json").pathExists then
    IO.ofExcept (fromJson? (← readJSON (root / "results.json"))) else pure []
  let snapshots := root / "snapshots"
  for lap in ["initial", "retained"] do
    for topic in [1, 2, 3] do
      let cell := s!"{lap}-topic{topic}"
      if cell != requested then continue
      let snapshot := snapshots / (cell ++ ".egg")
      copySnapshot canonical snapshot
      let frozen := Eggshell.Sha256.hex (← IO.FS.readBinFile (snapshot / "head"))
      let mut nextCanonical := canonical
      for rep in [1, 2] do
        let order := if rep == 1 then ["current", "candidate"] else ["candidate", "current"]
        for arm in order do
          let (receipt, database) ← trial root source snapshot cell arm rep topic
          let before ← IO.FS.readFile (root / "runs" / s!"{cell}-{arm}-{rep}" / "head-before.json")
          unless Eggshell.Sha256.hex before.toUTF8 == frozen do
            throw (IO.userError "trial input differs from the frozen snapshot")
          results := results ++ [receipt]
          IO.FS.writeFile (root / "results.json") ((toJson results).pretty ++ "\n")
          if rep == 1 && arm == "current" then nextCanonical := database
      canonical := nextCanonical
      IO.FS.writeFile (root / (cell ++ "-canonical.txt")) (canonical.toString ++ "\n")
  IO.println s!"COMPLETED {requested}; quality review and per-cell adoption decision remain separate."
  pure 0

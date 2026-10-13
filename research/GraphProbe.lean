module

public import Eggshell.Handoff
public import Eggshell.Sha256

@[expose] public section
open Eggshell Lean

/-- Read-only vertical probe of the real indexed handoff route. No synthetic
corpus, no full graph load, no LLM call and no save-side mutation. -/
def main (args : List String) : IO UInt32 := do
  let [db, prompt, output, provider] := args |
    throw (IO.userError "expected DB, question, output directory and provider")
  let destination := System.FilePath.mk output
  if ← destination.pathExists then throw (IO.userError "probe output already exists")
  IO.FS.createDirAll destination
  let database := System.FilePath.mk db
  let before ← IO.FS.readBinFile (database / "head")
  let some snapshot ← DB.PageMap.open? database | throw (IO.userError "missing snapshot")
  let query ← IO.FS.readFile (.mk prompt)
  let executable ← IO.FS.realPath (.mk ".lake/build/bin/eggshell")
  let command := (if provider == "current" then [executable.toString, "search-provider"] else [provider]) ++
    ["--cache", "/Users/ovm/Code/eggshell/.lake/semantic-union/native/vectors",
      "--model-cache", "/Users/ovm/.local/share/eggshell/minilm/models",
      "--top-k", "8", "--threshold", "0.38", "--trace", (destination / "semantic.jsonl").toString]
  let selection : Config.Selection := {
    label := "research", read := [{name := "research", path := database}], write := none,
    semanticMatcher := some command, handoffChars := 120000 }
  let start ← IO.monoMsNow
  let result ← Plugin.indexedDiscovery selection [some snapshot] query [] false none true
  let elapsed := (← IO.monoMsNow) - start
  let text := result.join.map (·.text) |>.getD ""
  let complete := result.join.isSome && !text.isEmpty && text != Plugin.pendingSearch.text
  IO.FS.writeFile (destination / "handoff.txt") text
  unless before == (← IO.FS.readBinFile (database / "head")) do
    throw (IO.userError "read-only probe changed its snapshot")
  let receipt := Json.mkObj [
    ("elapsed_ms", toJson elapsed), ("head_sha256", toJson (Sha256.hex before)),
    ("handoff_sha256", toJson (Sha256.hex text.toUTF8)), ("handoff_bytes", toJson text.utf8ByteSize),
    ("complete", toJson complete)]
  IO.FS.writeFile (destination / "receipt.json") receipt.pretty
  IO.println receipt.compress
  pure (if complete then 0 else 1)

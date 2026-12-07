import Lean

namespace Eggshell.RepositoryCheck

def generated (file : String) : Bool :=
  let parts := file.splitOn "/"
  let workspace := [".lake", ".eggs", ".artifacts", ".codex", "dist", "__pycache__",
    "receipts", "archived_sessions"]
  let extensions := [".egg", ".sqlite", ".sqlite3", ".db", ".log", ".gguf", ".onnx", ".dump", ".dmp"]
  [ "GOAL.md", ".eggshell.toml", "Plan.md", "plan.md" ].contains file ||
    file.startsWith "docs/candidates/" || file.startsWith "tools/research/" ||
    parts.any (fun part =>
      workspace.contains part || extensions.any (fun extension => part.endsWith extension) ||
      ((part == ".env" || part.startsWith ".env.") && part != ".env.example")) ||
    (file.endsWith ".jsonl" && file != "tests/fixtures/search-golden.jsonl")

def normalizeRelative (base : List String) (target : String) : Option String := do
  let mut stack := base.reverse
  for part in target.splitOn "/" do
    if part == ".." then
      let _ :: parent := stack | none
      stack := parent
    else if part != "." && !part.isEmpty then
      stack := part :: stack
  return "/".intercalate stack.reverse

def linkPath (raw : String) : Option String := do
  let bare := (raw.splitOn "#").headD "" |>.trimAscii.toString
  let target := if bare.startsWith "<" then
      ((bare.drop 1).toString.splitOn ">").headD ""
    else (bare.splitOn " ").headD ""
  if target.isEmpty || target.startsWith "/" || (target.splitOn ":").length > 1 then
    none else some (target.replace "%20" " ")

def linkTargets (text : String) : List String :=
  let markdown := ((text.splitOn "](").drop 1).map fun part =>
    (part.splitOn ")").headD ""
  let html := ["href=\"", "src=\""].flatMap fun delimiter =>
    ((text.splitOn delimiter).drop 1).map fun part => (part.splitOn "\"").headD ""
  (markdown ++ html).filterMap linkPath

def trackedTarget (files : Std.HashSet String) (source target : String) : Bool :=
  match normalizeRelative ((source.splitOn "/").dropLast) target with
  | none => false
  | some name => name.isEmpty || files.contains name ||
      files.toList.any (·.startsWith (name ++ "/"))

#guard generated "tests/.artifacts/request.json"
#guard generated "scratch/session.egg/head"
#guard !generated "plugins/eggshell/.codex-plugin/plugin.json"
#guard !generated "tests/fixtures/search-golden.jsonl"
#guard normalizeRelative ["docs"] "../README.md" == some "README.md"
#guard (normalizeRelative [] "../README.md").isNone
#guard linkTargets "[guide](docs/try-it.md#prepare-the-sample) [remote](https://example.com)" ==
  ["docs/try-it.md"]

end Eggshell.RepositoryCheck

open Eggshell.RepositoryCheck in
def main : IO UInt32 := do
  let listed ← IO.Process.output {cmd := "git", args := #["ls-files", "-z"]}
  if listed.exitCode != 0 then throw (IO.userError listed.stderr)
  let files := (listed.stdout.splitOn (String.singleton (Char.ofNat 0))).filter (!·.isEmpty)
  let tracked := Std.HashSet.ofList files
  let mut errors := []
  for file in files do
    if generated file then
      errors := s!"generated or private path tracked: {file}" :: errors
    let path := System.FilePath.mk file
    if file.endsWith ".md" then
      for target in linkTargets (← IO.FS.readFile path) do
        unless trackedTarget tracked file target do
          errors := s!"{file}: missing tracked link target {target}" :: errors
  if !errors.isEmpty then
    for error in errors.reverse do IO.eprintln error
    return 1
  IO.println s!"Checked {files.length} tracked paths and local documentation links."
  return 0

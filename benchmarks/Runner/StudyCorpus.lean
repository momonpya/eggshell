import benchmarks.Runner.ArtifactHash
import Lean.Data.Json

namespace Eggshell.Research.StudyCorpus
open Lean System

/-- An exported, model-visible corpus of regular files. Reject links, VCS
metadata and special files instead of hashing a different tree from the one
the agent can read. Keep manifests, answers and grading keys outside it. -/
partial def files (root : FilePath) (relative := "") : IO (Array (String × String)) := do
  let mut rows := #[]
  for e in (← (root / relative).readDir).qsort (fun a b => a.fileName < b.fileName) do
    let path := if relative.isEmpty then e.fileName else relative ++ "/" ++ e.fileName
    if [".git",".hg",".svn"].contains e.fileName then throw (IO.userError "export a clean corpus without VCS metadata")
    match (← e.path.symlinkMetadata).type with
    | .dir => rows := rows ++ (← files root path)
    | .file => rows := rows.push (path, ← ArtifactHash.hex e.path)
    | _ => throw (IO.userError s!"unsupported corpus entry: {path}")
  return rows

structure Pin where
  files : Array (String × String)
  seedPromptSha256 : String
  deriving ToJson, FromJson, BEq

def freeze (source prompt dest : FilePath) : IO Unit := do
  let root ← IO.FS.realPath source
  let parent ← IO.FS.realPath (dest.parent.getD ".")
  let q ← IO.FS.realPath prompt
  if parent == root || parent.toString.startsWith (root.toString ++ "/") ||
      q.toString.startsWith (root.toString ++ "/") then
    throw (IO.userError "keep experiment material outside the model-visible source")
  let rows ← files root
  if rows.isEmpty || (← IO.FS.readFile q).trimAscii.isEmpty then throw (IO.userError "empty corpus or seed prompt")
  let pin : Pin := ⟨rows, ← ArtifactHash.hex q⟩
  let file ← IO.FS.Handle.mk dest .writeNew
  file.putStrLn (toJson pin).compress
  file.flush

def verify (source file : FilePath) : IO Pin := do
  let pin ← IO.ofExcept (Json.parse (← IO.FS.readFile file) >>= fromJson? (α := Pin))
  unless !pin.files.isEmpty && pin.seedPromptSha256.length == 64 && (← files source) == pin.files do
    throw (IO.userError "changed pinned source corpus")
  return pin

end Eggshell.Research.StudyCorpus

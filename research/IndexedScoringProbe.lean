module
public import research.ScoringHarness

@[expose] public section

open Eggshell
def main (args : List String) : IO UInt32 := do
  if let ["inspect", path] := args then
    let snapshot ← DB.PageMap.pin (.mk path)
    let docs ← Persistence.Store.searchDocuments snapshot
    IO.println s!"{docs.length} owners / {(docs.map (·.windows.length)).sum} windows"
    return 0
  let [root, controlPath, candidatePath, models, parallelism] := args |
    throw (IO.userError "expected a new directory, control binary, candidate binary, model cache and client count")
  let root := System.FilePath.mk root
  if !root.isAbsolute || (← root.pathExists) then throw (IO.userError "expected a new absolute directory")
  let some clients := parallelism.toNat? | throw (IO.userError "invalid client count")
  unless 0 < clients && clients ≤ 16 do throw (IO.userError "client count must be between 1 and 16")
  IO.FS.createDir root
  IndexedScoringProbe.run ⟨root, ← IO.FS.realPath (.mk controlPath), ← IO.FS.realPath (.mk candidatePath),
    ← Paths.installRoot, .mk models, none⟩ clients
  pure 0

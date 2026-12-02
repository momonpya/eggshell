import Eggshell.CanonicalSourceCache
import Eggshell.SynapseUsage

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.CanonicalSource

private def json (path : FilePath) := IO.FS.readFile path >>= (IO.ofExcept ∘ Json.parse)

private def packet (dir : FilePath) : IO (Json × String) := do
  let result ← json (dir / "result.json")
  let text ← IO.FS.readFile (dir / "body.txt")
  let hook ← json (dir / "UserPromptSubmit.json")
  unless result.getObjValD "bodySha256" == toJson (Sha256.hex text.toUTF8) &&
      (hook.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson text do
    throw (IO.userError "packet differs from native hook stdout")
  return (result,text)

/-- Remove only additional numbered source lines and require every other
line of the prior hook body, including its provenance headers, verbatim.
Independently verify each addition in the pinned source registry. -/
def main (args : List String) : IO Unit := do
  let [db,control,treatment] := args | throw (IO.userError "expected DB CONTROL TREATMENT")
  let snapshot ← DB.PageMap.pin (.mk db)
  let (oldResult,oldBody) ← packet (.mk control)
  let (newResult,newBody) ← packet (.mk treatment)
  unless ["sourceRoot","topic","runtimeSha256","promptSha256"].all (fun k =>
      oldResult.getObjValD k == newResult.getObjValD k) &&
      newResult.getObjValD "sourceRoot" == toJson (snapshot.head.root.map (·.checksum)) do
    throw (IO.userError "different study inputs")
  let some cache ← Cache.openShared? snapshot | throw (IO.userError "missing original source registry")
  let prior := (oldBody.splitOn "\n").toArray
  let mut next := 0
  let mut shared := false
  let mut inCode := false
  let mut source : Option File := none
  let mut origins : Array AlternativeEntries.Witness := #[]
  let mut inserted := #[]
  for line in newBody.splitOn "\n" do
    if prior[next]? == some line then
      next := next+1
    else
      let some file := source | throw (IO.userError "changed packet outside original file")
      let some (n,code) := Extraction.numbered line | throw (IO.userError "changed non-source field")
      let some row := cache.registry.atoms[Key.mk file n]? | throw (IO.userError "line missing from publication")
      unless shared && inCode && line == toString n ++ "\t" ++ code && row.code == code &&
          row.origins.toArray.any (fun o => o.binding.database == snapshot.head.identity &&
            origins.contains (AlternativeEntries.witness o)) do throw (IO.userError "source text or origin differs")
      inserted := inserted.push (file.relative,n)
    if line == "EGGSHELL SHARED SOURCE DATA" then shared := true
    if shared then
      if let some raw := line.dropPrefix? "SOURCE " then
        source := (Json.parse raw.toString >>= fromJson? (α := File)).toOption
        origins := #[]
        inCode := false
      if let some raw := line.dropPrefix? "ORIGINAL READS " then
        let entries ← IO.ofExcept (Json.parse raw.toString >>= fromJson? (α := Array String))
        origins ← entries.mapM fun entry => IO.ofExcept (Json.parse entry >>= fromJson?)
      if line == "CODE" then inCode := true
      if line == "END SOURCE" || line == "END EGGSHELL SHARED SOURCE DATA" then
        inCode := false
        source := none
        origins := #[]
      if line == "END EGGSHELL SHARED SOURCE DATA" then shared := false
  unless next == prior.size do throw (IO.userError "lost prior packet suffix")
  IO.println (Json.mkObj [("priorBody",oldResult.getObjValD "bodySha256"),
    ("body",newResult.getObjValD "bodySha256"),("insertedOriginals",toJson inserted)]).compress

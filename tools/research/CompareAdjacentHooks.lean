import Eggshell.CanonicalSourceDelivery
import Eggshell.SynapseUsage

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.CanonicalSource

private def read (p : FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile p))

private def check (b : Bool) (message : String) : IO Unit :=
  unless b do throw (IO.userError message)

private def outer (text : String) : IO (List String) := do
  let first :: frames := text.splitOn Packet.wrapper | throw (IO.userError "empty body")
  let rest ← frames.mapM fun frame => do
    let [_,ending] := frame.splitOn Packet.footer | throw (IO.userError "incomplete source frame")
    return ending
  return first :: rest

private def printed (text : String) : Std.HashMap String Nat := Id.run do
  let mut tallies := {}
  for row in Extraction.sharedSpellings text do
    let id := (toJson (row.file,row.number,row.code,row.origins)).compress
    tallies := tallies.insert id (tallies.getD id 0 + 1)
  return tallies

private def originalOutput (directory : FilePath) (root digest : String) (topic rep : Nat) : IO (String × Json) := do
  let cell := directory / digest / s!"probe-{topic}-{rep}"
  let result ← read (cell / "result.json")
  let verification ← read (directory / s!"lines-{topic}-{rep}.json")
  let body ← IO.FS.readFile (cell / "body.txt")
  let stdout ← IO.FS.readFile (cell / "UserPromptSubmit.json")
  let response ← IO.ofExcept (Json.parse stdout)
  let bodyHash := Sha256.hex body.toUTF8
  check (result.getObjValD "bodySha256" == toJson bodyHash && verification.getObjValD "bodySha256" == toJson bodyHash &&
    result.getObjValD "topic" == toJson topic && verification.getObjValD "topic" == toJson topic &&
    result.getObjValD "sourceRoot" == toJson root && verification.getObjValD "sourceRoot" == toJson root && result.getObjValD "runtimeSha256" == toJson digest &&
    result.getObjValD "semantic" == toJson "completed" && result.getObjValD "warmRequests" == toJson (0 : Nat) &&
    result.getObjValD "withinDeadline" == true && result.getObjValD "answerModelCalls" == toJson (0 : Nat) &&
    (response.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body &&
    body.length ≤ (← IO.ofExcept (result.getObjValAs? Nat "handoffChars"))) "unmatched first output"
  let mut publications := 0
  let mut additions := Json.null
  for e in ← (cell / "reader/receipts").readDir do
    let path := e.path / "published.json"
    unless ← path.pathExists do continue
    let published := (← read path).getObjValD "data"
    let output ← IO.ofExcept (published.getObjValAs? String "output")
    unless (← IO.ofExcept (Json.parse output)) == response do continue
    check (stdout == output && published.getObjValD "sha256" == toJson (Sha256.hex output.toUTF8) &&
      published.getObjValD "replyComplete" == true) "unverified publication"
    publications := publications+1
    let extra := e.path / "adjacent-fields.json"
    if ← extra.pathExists then additions := (← read extra).getObjValD "data"
  check (publications == 1) "expected one exact publication"
  return (body,Json.mkObj [("topic",toJson topic),("rep",toJson rep),("bodySha256",toJson bodyHash),
    ("question",result.getObjValD "promptSha256"),("chars",toJson body.length),("ms",result.getObjValD "elapsedMs"),
    ("coverage",verification.getObjValD "withDisplayedOriginals"),("adjacent",additions)])

def main (args : List String) : IO Unit := do
  let [dir,runtime,root] := args | throw (IO.userError "expected trial directory, runtime SHA and root")
  let mut cells := #[]
  for topic in [1,2,3] do
    let [(base,off),(candidate,on),(repeated,onReverse),(control,offReverse)] ←
        [1,2,3,4].mapM (originalOutput (.mk dir) root runtime topic)
      | throw (IO.userError "missing rep")
    check (base == control && repeated == candidate && (← outer base) == (← outer candidate) &&
      [on,onReverse,offReverse].all (fun c => c.getObjValD "question" == off.getObjValD "question"))
      "order, non-source bytes or prompt changed"
    let old := printed base
    let current := printed candidate
    check (!old.isEmpty && old.toArray.all (fun (k,v) => current.getD k 0 ≥ v)) "lost original text, provenance, or occurrence"
    let extra := current.toArray.foldl (fun total (k,v) => total+(v-old.getD k 0)) 0
    cells := cells.push (Json.mkObj [("topic",toJson topic),("addedDisplayedRows",toJson extra),
      ("measurements",toJson [off,on,onReverse,offReverse])])
  IO.println (Json.mkObj [("runtimeSha256",toJson runtime),("sourceRoot",toJson root),("cells",toJson cells)]).pretty

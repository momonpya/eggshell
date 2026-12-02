import Eggshell.Sha256
import Lean.Data.Json.FromToJson
import Lean.Data.Json.Parser

open Lean System Eggshell

private def readJson (path : FilePath) : IO Json := IO.FS.readFile path >>= fun text => IO.ofExcept (Json.parse text)
private def check (ok : Bool) (msg : String) : IO Unit := unless ok do throw (IO.userError msg)
private def num (v : Json) (key : String) : IO Nat := IO.ofExcept (v.getObjValAs? Nat key)

private def marks (receipt : FilePath) : IO (Std.HashMap String Nat) := do
  let mut result := {}
  for entry in ← receipt.readDir do
    let tag := entry.fileName.dropEnd 5 |>.toString
    let numerical := tag.startsWith "numerical-"
    let lexical := tag.startsWith "lexical-advice-"
    unless numerical || lexical || ["ingress","request","keyed-request","canonical-source-input",
        "observed-source-blocks","observed-name-links","observed-producer-use","ack"].contains tag do continue
    let event ← readJson entry.path
    check (event.getObjValD "receipt" == toJson receipt.fileName.get! &&
      event.getObjValD "stage" == toJson tag) "foreign stage"
    let name ← if numerical then do
      let data := event.getObjValD "data"
      check (data.getObjValD "status" == toJson "completed") "incomplete numerical service"
      IO.ofExcept ((data.getObjValD "corpus").getObjValAs? String "purpose")
      else pure (if lexical then "lexical-advice" else tag)
    check (!result.contains name) s!"duplicate timing marker: {name}"
    result := result.insert name (← num event "observedMs")
  return result

/-- Read native monotonic timestamps only after binding the receipt to the
actual chat stdout and an independently audited single-client packet. -/
def main (args : List String) : IO Unit := do
  let [single,wave] := args | throw (IO.userError "expected single-client trial and wave directories")
  let root : FilePath := wave
  let summary ← readJson (root / "result.json")
  let results ← IO.ofExcept (summary.getObjValAs? (Array Json) "results")
  check (results.size == (← num summary "clients")) "missing client result"
  let mut receipts : Std.HashMap String FilePath := {}
  for dir in ← (root / "reader" / "receipts").readDir do
    let request := (← readJson (dir.path / "request.json")).getObjValD "data"
    if request.getObjValD "event" == toJson "UserPromptSubmit" then
      let session ← IO.ofExcept (request.getObjValAs? String "session")
      check (!receipts.contains session) "more than one prompt receipt for a session"
      receipts := receipts.insert session dir.path
  check (receipts.size == results.size) "unexpected prompt receipt count"
  let stages := ["ingress","request","keyed-request","lexical-advice","keyed-discovery","focus",
    "canonical-source-input","observed-source-blocks","observed-name-links","observed-producer-use","ack"]
  let mut clients := #[]
  for result in results do
    let client ← num result "client"
    let topic ← num result "topic"
    let session := s!"llvm-client-{client}"
    let some receipt := receipts[session]? | throw (IO.userError "missing native receipt")
    let stdout ← readJson (root / session / "UserPromptSubmit.json")
    let body ← IO.ofExcept ((stdout.getObjValD "hookSpecificOutput").getObjValAs? String "additionalContext")
    let expected ← readJson (FilePath.mk single / s!"first-{topic}-2.json")
    let verified ← readJson (FilePath.mk single / s!"lines-{topic}-2.json")
    let published := (← readJson (receipt / "published.json")).getObjValD "data"
    let raw ← IO.ofExcept (published.getObjValAs? String "output")
    let digest := toJson (Sha256.hex body.toUTF8)
    check ((Json.parse raw).toOption == some stdout && published.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) &&
      expected.getObjValD "runtimeSha256" == summary.getObjValD "runtimeSha256" &&
      expected.getObjValD "sourceRoot" == summary.getObjValD "sourceRoot" &&
      expected.getObjValD "promptSha256" == result.getObjValD "promptSha256" &&
      verified.getObjValD "sourceRoot" == summary.getObjValD "sourceRoot" &&
      [result,expected,verified].all (fun v => v.getObjValD "bodySha256" == digest) &&
      result.getObjValD "warmRequests" == toJson (0 : Nat) && result.getObjValD "semantic" == toJson "completed")
      "wave differs from its audited single prompt or native stdout"
    let stamps ← marks receipt
    let times ← stages.mapM fun name => do
      let some t := stamps[name]? | throw (IO.userError s!"missing timing marker {name}")
      pure t
    let deltas ← (times.zip times.tail).mapM fun (a,b) => do
      check (a ≤ b) "native stage clock regressed"
      pure (b-a)
    let coverage := verified.getObjValD "withDisplayedOriginals"
    clients := clients.push (Json.mkObj [("client",toJson client),("topic",toJson topic),("bodySha256",digest),
      ("receipt",toJson receipt.fileName.get!),("elapsedMs",result.getObjValD "elapsedMs"),
      ("delivered",coverage.getObjValD "delivered"),("eligible",coverage.getObjValD "eligible"),("intervalMs",toJson deltas)])
  IO.println (Json.mkObj [("runtime",summary.getObjValD "runtimeSha256"),("root",summary.getObjValD "sourceRoot"),
    ("waveMs",summary.getObjValD "waveMs"),("stageBoundaries",toJson stages),("clients",toJson clients)]).compress

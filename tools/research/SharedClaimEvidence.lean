import Eggshell.SynapseRecommend
import tools.research.RequiredDelivery

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction Eggshell.Research

private def readJson (p : FilePath) : IO Json := do IO.ofExcept (Json.parse (← IO.FS.readFile p))

/-- A complete visible premise can nominate a different recorded premise of
the same claim. This diagnostic tests reach before introducing any fitter. -/
def main (args : List String) : IO Unit := do
  let [db,manifest,cell,output] := args | throw (IO.userError "shared_claim_evidence DB SEED-RESULT HOOK-DIRECTORY NEW-REPORT")
  unless !(← (FilePath.mk output).pathExists) do throw (IO.userError "report exists")
  let snapshot ← DB.PageMap.pin (.mk db)
  let directory := FilePath.mk cell
  let result ← readJson (directory / "result.json")
  let audit := (← readJson (.mk manifest)).getObjValD "audit"
  unless audit.getObjValD "accepted" == toJson true && audit.getObjValD "head" == toJson snapshot.head &&
      result.getObjValD "sourceRoot" == toJson (snapshot.head.root.map (·.checksum)) do throw (IO.userError "source differs")
  let hook ← readJson (directory / "UserPromptSubmit.json")
  let body ← IO.ofExcept (hook.getObjVal? "hookSpecificOutput" >>= (·.getObjValAs? String "additionalContext"))
  unless result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) && body == (← IO.FS.readFile (directory / "body.txt")) do
    throw (IO.userError "actual delivered body differs")
  let some index ← Index.openShared? snapshot | throw (IO.userError "checked shared index unavailable")
  let facts ← Index.allFacts index.index
  Index.checkFacts snapshot.head.identity .shared facts
  let supports : Array Support := facts.filterMap fun fact => match fact with | .supports s => some s | _ => none
  let reader ← Persistence.Store.NodeReader.new snapshot
  let mut docs := #[]
  let mut rows := #[]
  for entry in ← Build.entries snapshot do
    let doc ← Build.document reader entry.id
    docs := docs.push doc
    if let .ok rs := recordedRows snapshot.head.identity doc then rows := rows ++ rs
  let visible := presented body docs rows
  let shown := fun (s : Support) => covered s.source visible.ranges || visible.coversBinding s.binding
  let anchored := supports.filter shown
  let claims := anchored.foldl (fun found s => found.insert s.claim) ({} : Std.HashSet Claim)
  let others := supports.filter fun s => claims.contains s.claim && !shown s
  let destinations := (others.map (·.source)).toList.eraseDups.toArray
  -- Only now open the frozen requirements to assess the independent nominations.
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let #[topic] := topics.filter (fun topic => topic.getObjValD "topic" == result.getObjValD "topic") |
    throw (IO.userError "ambiguous frozen topic")
  let requirements ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  for binding in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
    rows := rows.push (← IO.ofExcept (binding.getObjValAs? Read "read"))
  let verified := presented body docs rows
  let actual := verified.ranges ++ (rows.filter (fun r => verified.coversBinding r.binding)).map (·.source)
  unless toJson (RequiredDelivery.assess requirements actual) == result.getObjValD "coverage" do
    throw (IO.userError "actual hook coverage does not reproduce")
  IO.FS.writeFile (.mk output) (Json.mkObj [("topic",result.getObjValD "topic"),("bodySha256",result.getObjValD "bodySha256"),
    ("supportEdges",toJson supports.size),("alreadyVisibleEdges",toJson anchored.size),("anchoredClaims",toJson claims.size),
    ("additionalDistinctRanges",toJson destinations.size),("actualDelivery",result.getObjValD "coverage"),
    ("unbudgetedCeiling",toJson (RequiredDelivery.assess requirements (actual ++ destinations)))]).compress

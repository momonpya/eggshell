import Eggshell.CanonicalSourceDelivery
import Eggshell.CanonicalSourceCache
import tools.research.RequiredDelivery

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.CanonicalSource Eggshell.Research

private def readJson (file : FilePath) : IO Json := do IO.ofExcept (Json.parse (← IO.FS.readFile file))

/-- Use the actual published stdout and the pinned original rows to distinguish
evidence in a direct support frame from evidence elsewhere in the handoff. -/
def main (args : List String) : IO Unit := do
  let db :: manifest :: cells := args | throw (IO.userError "expected project DB, manifest and hook cells")
  let snapshot ← DB.PageMap.pin db
  let some cache ← Cache.openShared? snapshot | throw (IO.userError "missing original rows")
  let audit := (← readJson (.mk manifest)).getObjValD "audit"
  unless audit.getObjValD "head" == toJson snapshot.head && audit.getObjValD "accepted" == toJson true do
    throw (IO.userError "different frozen publication")
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let mut report := #[]
  for name in cells do
    let cell := FilePath.mk name
    let result ← readJson (cell / "result.json")
    let reply ← readJson (cell / "UserPromptSubmit.json")
    let body ← IO.ofExcept ((reply.getObjValD "hookSpecificOutput").getObjValAs? String "additionalContext")
    unless body == (← IO.FS.readFile (cell/"body.txt")) && result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) &&
        result.getObjValD "sourceRoot" == toJson (snapshot.head.root.map (·.checksum)) do
      throw (IO.userError "different delivered body or source")
    let mut stages : Array Json := #[]
    for dir in ← (cell/"reader"/"receipts").readDir do
      let stage := dir.path/"direct-work-evidence.json"
      if !(← stage.pathExists) then continue
      let published := (← readJson (dir.path/"published.json")).getObjValD "data"
      let raw ← IO.ofExcept (published.getObjValAs? String "output")
      unless (Json.parse raw).toOption == some reply && published.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) do
        throw (IO.userError "source of receipt differs from actual stdout")
      stages := stages.push ((← readJson stage).getObjValD "data")
    let #[stage] := stages | throw (IO.userError "expected one direct evidence receipt")
    unless stage.getObjValD "included" == toJson true do throw (IO.userError "direct frame did not fit")
    let mut candidates := #[]
    for suffix in (body.splitOn Packet.wrapper).tail do
      let raw :: _ :: _ := suffix.splitOn Packet.footer | continue
      let frame := Packet.wrapper ++ raw ++ Packet.footer
      if toJson frame.length == stage.getObjValD "chars" then candidates := candidates.push frame
    let #[frame] := candidates | throw (IO.userError "published primary frame missing or ambiguous")
    let spellings := Extraction.sharedSpellings frame
    unless toJson spellings.size == stage.getObjValD "rows" do throw (IO.userError "frame row count differs")
    let mut rows : Std.HashSet Key := {}
    for spelling in spellings do
      let key : Key := ⟨spelling.file,spelling.number⟩
      let some original := cache.registry.atoms[key]? | throw (IO.userError "coordinate absent")
      unless !rows.contains key && original.code == spelling.code && original.origins.any (fun origin =>
        origin.binding.database == snapshot.head.identity && spelling.origins.contains (Packet.readOrigin origin)) do
        throw (IO.userError "duplicate or unverified frame row")
      rows := rows.insert key
    let #[topic] := topics.filter (fun t => t.getObjValD "topic" == result.getObjValD "topic") |
      throw (IO.userError "missing frozen topic")
    let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
    let ranges := rows.toArray.map fun row => Range.mk (.file row.file) row.line row.line
    let details := frozen.units.map fun unit => Json.mkObj [("items",toJson unit.names),
      ("alternatives",toJson (unit.alternatives.filterMap fun r => do
        let file ← r.file?
        let present := (List.range (r.last+1-r.first)).countP (fun i => rows.contains ⟨file,r.first+i⟩)
        return Json.mkObj [("lines",toJson (r.last+1-r.first)),("inFrame",toJson present)]))]
    report := report.push (Json.mkObj [("topic",result.getObjValD "topic"),("bodySha256",result.getObjValD "bodySha256"),
      ("frameSha256",toJson (Sha256.hex frame.toUTF8)),("coordinatesSha256",toJson (Index.contentKey
        ((rows.toArray.map (fun key => (toJson key).compress)).qsort (· < ·)))),
      ("verifiedRows",toJson rows.size),("direct",toJson (RequiredDelivery.assess frozen ranges)),
      ("actual",result.getObjValD "coverage"),("items",toJson details)])
  IO.println (toJson report).compress

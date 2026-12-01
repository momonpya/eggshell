import tools.research.ObservedOptionInventory
import tools.research.RequiredDelivery
import Eggshell.SynapseBuild

open Lean System Eggshell Eggshell.DB Eggshell.Synapses Eggshell.Synapses.CanonicalSource Eggshell.Research
open Eggshell.Synapses.ObservedOptionState
open Eggshell.Synapses.Extraction

private def audit (db manifest questions : FilePath) (cells : Array String) : IO Json := do
  let source ← PageMap.pin db
  let some cache ← Cache.openShared? source | throw (IO.userError "missing warmed source registry")
  let frozen ← IO.ofExcept (Json.parse (← IO.FS.readFile manifest))
  let audit := frozen.getObjValD "interruptedAudit"
  unless audit.getObjValD "head" == toJson source.head do throw (IO.userError "different publication")
  let inventory := PrepareObservedOptionState.inventory cache.registry
  let reader ← Persistence.Store.NodeReader.new source
  let docs ← (← Build.entries source).mapM fun e => Build.document reader e.id
  let baseReads := docs.flatMap fun doc => (recordedRows source.head.identity doc).toOption.getD #[]
  let mut results := #[]
  for topic in ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics") do
    let number ← IO.ofExcept (topic.getObjValAs? Nat "topic")
    let q ← IO.FS.readFile (questions / (toString number ++ ".txt"))
    let hashes ← IO.ofExcept (frozen.getObjValAs? (Array String) "followupPromptSha256")
    unless hashes[number-1]? == some (Sha256.hex q.toUTF8) do throw (IO.userError "different question")
    let direct := QueryLiterals.query q
    let implicitTerms := ((CrossCaseContrast.cues q).filterMap fun cue => do
      let [term] := (← inventory.cues[cue]?).toList | none
      return term).eraseDups
    let terms := if direct.isEmpty then implicitTerms else direct
    let required ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
    let some dir := cells[number-1]? | throw (IO.userError "missing control")
    let cell : FilePath := .mk dir
    let control ← IO.ofExcept (Json.parse (← IO.FS.readFile (cell / "result.json")))
    let body ← IO.FS.readFile (cell / "body.txt")
    unless control.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) &&
        control.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum)) &&
        control.getObjValD "promptSha256" == toJson (Sha256.hex q.toUTF8) do throw (IO.userError "control mismatch")
    let mut reads := baseReads
    for b in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
      reads := reads.push (← IO.ofExcept (b.getObjValAs? Read "read"))
    let shown := presented body docs reads
    let previous := shown.ranges ++ (reads.filter (fun r => shown.coversBinding r.binding)).map (·.source)
    unless toJson (RequiredDelivery.assess required previous) == control.getObjValD "coverage" do
      throw (IO.userError "control evidence could not be reproduced")
    let assess := fun (tags : List Spelling) => do
      let mut keys : Std.HashSet Key := {}
      for tag in tags do
        for span in inventory.hits.getD tag {} do
          for line in span.lines do keys := keys.insert ⟨span.file,line⟩
      let mut rows : Array StoredRow := #[]
      for key in keys do
        let some atom := cache.registry.atoms[key]? | throw (IO.userError "missing original row")
        let origins := atom.origins.toArray.filter (·.binding.database == source.head.identity)
        let some o := (origins.qsort fun a b => (toJson a).compress < (toJson b).compress)[0]?
          | throw (IO.userError "no original observation")
        rows := rows.push ⟨key,atom.code,#[o]⟩
      let part : Delivery.Part := {rows := ← IO.ofExcept (Delivery.merge rows)}
      let ranges := Delivery.locatorRanges part.rows
      let coverage := RequiredDelivery.assess required ranges
      let withControl := RequiredDelivery.assess required (previous ++ ranges)
      return Json.mkObj [("rows",toJson rows.size),("frameChars",toJson part.render.length),
        ("eligible",toJson coverage.eligible),("covered",toJson coverage.delivered),("missing",toJson coverage.missing),
        ("withWholeControl",toJson withControl)]
    results := results.push <| Json.mkObj [("topic",toJson number),("explicit",toJson direct),
      ("inferred",toJson implicitTerms),("activated",← assess terms),("allIndexedOptions",← assess inventory.hits.keys)]
  return Json.mkObj [("root",toJson (source.head.root.map (·.checksum))),("topics",toJson results)]

def main (args : List String) : IO Unit := do
  let [db,manifest,questions,c1,c2,c3] := args | throw (IO.userError "DB MANIFEST QUESTIONS CONTROL1 CONTROL2 CONTROL3")
  IO.println (← audit (.mk db) (.mk manifest) (.mk questions) #[c1,c2,c3]).compress

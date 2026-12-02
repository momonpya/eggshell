import Eggshell.ObservedSpellingBridge
import Eggshell.CanonicalSourceCache
import tools.research.RequiredDelivery

open Lean System Eggshell Eggshell.DB Eggshell.Synapses Eggshell.Synapses.CanonicalSource
open Eggshell.Synapses.Extraction Eggshell.Research

private def json (file : FilePath) : IO Json :=
  IO.FS.readFile file >>= fun s => IO.ofExcept (Json.parse s)

/-- Diagnose only. Extract cue symbols from all printed and byte-verified native
    fragments; evaluate the resulting set after lookup on the pinned project. -/
def main (args : List String) : IO Unit := do
  let [database, frozenFile, auditFile, cellDir] := args |
    throw (IO.userError "expected database, frozen seed audit, delivery audit and traced cell")
  let db ← PageMap.pin (.mk database)
  let frozen ← json (.mk frozenFile)
  let audit ← json (.mk auditFile)
  let cell := FilePath.mk cellDir
  let result ← json (cell / "result.json")
  let body ← IO.FS.readFile (cell / "body.txt")
  let bodyHash := toJson (Sha256.hex body.toUTF8)
  unless frozen.getObjValD "head" == toJson db.head && result.getObjValD "sourceRoot" ==
      toJson (db.head.root.map (·.checksum)) && audit.getObjValD "sourceRoot" == result.getObjValD "sourceRoot" &&
      audit.getObjValD "topic" == result.getObjValD "topic" &&
      audit.getObjValD "bodySha256" == bodyHash && result.getObjValD "bodySha256" == bodyHash do
    throw (IO.userError "foreign original, publication or audit")
  let mut paths := #[]
  for dir in ← (cell / "reader/receipts").readDir do
    if ← (dir.path / "source-selection.json").pathExists then paths := paths.push dir
  let #[dir] := paths | throw (IO.userError "expected a single source selection")
  let receipt := fun (name : String) => do
    let r ← json (dir.path / (name ++ ".json"))
    unless r.getObjValD "receipt" == toJson dir.fileName && r.getObjValD "stage" == toJson name do
      throw (IO.userError "receipt identity mismatch")
    return r.getObjValD "data"
  let pub ← receipt "published"
  let raw ← IO.ofExcept (pub.getObjValAs? String "output")
  let stdout ← IO.ofExcept (Json.parse raw)
  unless pub.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) &&
      (stdout.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body do
    throw (IO.userError "different published source")
  let selection ← receipt "source-selection"
  let support ← IO.ofExcept (selection.getObjValAs? (Array String) "support")
  let excluded ← IO.ofExcept (selection.getObjValAs? (Array String) "excluded")
  let reader ← Persistence.Store.NodeReader.new db
  let docs ← (← Build.entries db).mapM fun e => Build.document reader e.id
  let allowed := Std.HashMap.ofList (docs.toList.filterMap fun d =>
    if d.native && support.contains d.owner && !excluded.contains d.owner then some (d.owner,d.work) else none)
  let byOwner := Std.HashMap.ofList (docs.toList.map fun d => (d.owner,d))
  let shown := presented body docs #[]
  let mut symbols : Std.HashSet SpellingBridge.Symbol := {}
  for (owner,first,limit) in shown.bindings do
    if !allowed.contains owner || shown.uncertainOwners.contains owner then continue
    let some doc := byOwner[owner]? | continue
    let some raw := doc.source | continue
    let some fragment := scalarSlice raw first limit | throw (IO.userError "non-original fragment")
    for symbol in SpellingBridge.qualified fragment do symbols := symbols.insert symbol
  let some table ← SpellingBridge.at? db .database | throw (IO.userError "missing project spelling index")
  let some cache ← Cache.openShared? db | throw (IO.userError "missing source rows")
  let rows ← SpellingBridge.lookup table cache.registry db.head.identity allowed symbols.toList
  let frame : Delivery.Part := {rows}
  let topics ← IO.ofExcept (frozen.getObjValAs? (Array Json) "topics")
  let #[topic] := topics.filter (fun t => t.getObjValD "topic" == result.getObjValD "topic") |
    throw (IO.userError "ambiguous topic")
  let target ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let prior ← IO.ofExcept (audit.getObjValAs? RequiredDelivery.Result "withDisplayedOriginals")
  let found := RequiredDelivery.assess target (Delivery.locatorRanges rows)
  IO.println (Json.mkObj [("topic", topic.getObjValD "topic"),("body",bodyHash),
    ("checkedNativeSymbols", toJson symbols.size),("proposedRows",toJson rows.size),
    ("fullyFramedChars",toJson (if rows.isEmpty then 0 else frame.render.length)),
    ("additionalWholeItems",toJson (prior.missing.filter fun k => !found.missing.contains k))]).compress

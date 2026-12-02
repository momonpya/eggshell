import Eggshell.ObservedSpellingBridge
import Eggshell.CanonicalSourceCache
import Eggshell.ObservedLineIndex
import Eggshell.ObservedOperationCache
import tools.research.RequiredDelivery

open Lean System Eggshell Eggshell.DB Eggshell.Synapses Eggshell.Synapses.CanonicalSource
open Eggshell.Synapses.Extraction Eggshell.Research

private def json (file : FilePath) : IO Json :=
  IO.FS.readFile file >>= fun s => IO.ofExcept (Json.parse s)

/-- Diagnose only. Extract cue symbols from all printed and byte-verified native
    fragments; evaluate the resulting set after lookup on the pinned project. -/
def main (args : List String) : IO Unit := do
  let (alsoShared,definitionsOnly,args) := match args with
    | "--shared" :: rest => (true,false,rest)
    | "--called-definitions" :: rest => (true,true,rest)
    | rest => (false,false,rest)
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
  let nativeCount := symbols.size
  let mut visible := {}
  let mut definitionCount := 0
  if alsoShared then
    let some lines ← ObservedLineIndex.openAt? db .database | throw (IO.userError "missing original line bindings")
    let mut owners : Std.HashMap String (Std.HashMap Key StoredRow) := {}
    let mut code : Std.HashMap Key String := {}
    let mut calls : ObservedDefinitions.Calls := {}
    for printed in sharedSpellings body do
      let key := Key.mk printed.file printed.number
      for (database,owner,work,occurrence) in printed.origins do
        if database != db.head.identity || allowed[owner]? != some work then continue
        unless owners.contains owner do
          let rows ← ObservedLineIndex.readOwner lines database owner
          owners := owners.insert owner (Std.HashMap.ofList (rows.toList.map fun row => (row.key,row)))
        let bound := fun (o : Origin) => o.binding.database == database && o.binding.owner == owner &&
          o.binding.work == work && o.occurrence == occurrence
        let original := (cache.registry.atoms[key]?).any (fun a => a.code == printed.code && a.origins.toArray.any bound) ||
          ((owners.getD owner {})[key]?).any (fun row => row.code == printed.code && row.origins.any bound)
        if original then
          visible := visible.insert key
          code := code.insert key printed.code
          for name in ObservedCalls.callNames printed.code do
            let k := (key.file,name)
            calls := calls.insert k ((calls.getD k {}).insert key.line)
          break
    if definitionsOnly then
      let some ops ← ObservedOperationCache.shared? db | throw (IO.userError "missing operation index")
      let mut entries := #[]
      for file in (Std.HashSet.ofList (calls.keys.map Prod.fst)) do
        let k := Index.contentKey file
        if (← ops.index.get (Persistence.Store.key k 0)).isNone then continue
        let bytes ← Persistence.Store.readChunks ops.index ops.index.get k 0
        let ds ← ObservedOperationCache.decode (α := Array ObservedDefinitions.Definition) bytes
        unless ds.all (fun d => d.file == file && d.extent.valid && d.first > 0 && d.first ≤ d.last) do
          throw (IO.userError "foreign source definition")
        entries := entries ++ ds
      let defs := ObservedDefinitions.choose entries {} calls (Std.HashSet.ofList allowed.keys)
      for defn in defs do
        let body := (Array.range (defn.last-defn.first+1)).mapM fun i => code[Key.mk defn.file (defn.first+i)]?
        if let some lines := body then
          definitionCount := definitionCount+1
          for line in lines do
            for symbol in SpellingBridge.qualified line do symbols := symbols.insert symbol
    else
      for (_,line) in code do
        for symbol in SpellingBridge.qualified line do symbols := symbols.insert symbol
  let rows ← SpellingBridge.lookup table cache.registry db.head.identity allowed symbols.toList
  let extra := rows.filter (fun r => !(visible : Std.HashSet Key).contains r.key)
  let extraFrame : Delivery.Part := {rows := extra}
  let frame : Delivery.Part := {rows}
  let topics ← IO.ofExcept (frozen.getObjValAs? (Array Json) "topics")
  let #[topic] := topics.filter (fun t => t.getObjValD "topic" == result.getObjValD "topic") |
    throw (IO.userError "ambiguous topic")
  let target ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let prior ← IO.ofExcept (audit.getObjValAs? RequiredDelivery.Result "withDisplayedOriginals")
  let found := RequiredDelivery.assess target (Delivery.locatorRanges rows)
  IO.println (Json.mkObj [("topic", topic.getObjValD "topic"),("body",bodyHash),
    ("checkedNativeSymbols", toJson nativeCount),("checkedSymbols",toJson symbols.size),
    ("verifiedSharedRows",toJson visible.size),("fullyDisplayedCalledDefinitions",toJson definitionCount),
    ("newRows",toJson extra.size),
    ("newFramedChars",toJson (if extra.isEmpty then 0 else extraFrame.render.length)),("proposedRows",toJson rows.size),
    ("fullyFramedChars",toJson (if rows.isEmpty then 0 else frame.render.length)),
    ("additionalWholeItems",toJson (prior.missing.filter fun k => !found.missing.contains k))]).compress

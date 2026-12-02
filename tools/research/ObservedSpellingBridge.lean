import Eggshell.ObservedOperationCache
import tools.research.ObservedOptionInventory
import tools.research.RequiredDelivery

open Lean System Eggshell Eggshell.DB Eggshell.Synapses Eggshell.Synapses.CanonicalSource
open Eggshell.Synapses.Extraction Eggshell.Research
open PrepareObservedOptionState (groups)

private def readJson (p : FilePath) : IO Json := do IO.ofExcept (Json.parse (← IO.FS.readFile p))

private def qualified (s : String) : List (String × String) := Id.run do
  let parts := s.splitOn "::"
  let mut result := []
  for (left,right) in parts.zip parts.tail do
    let space := String.ofList (left.toList.reverse.takeWhile QueryLiterals.nameChar).reverse
    let leaf := String.ofList (right.toList.takeWhile QueryLiterals.nameChar)
    if !space.isEmpty && !leaf.isEmpty then result := (space,leaf) :: result
  return result.eraseDups

private def tagLt (a b : String × String) : Bool :=
  a.1 < b.1 || (a.1 == b.1 && a.2 < b.2)

private def passageRows (registry : Registry) (db : String) (admitted : Std.HashMap String String)
    (p : ObservedOptionState.Passage) : Option (Array StoredRow) := do
  p.lines.toArray.mapM fun line => do
    let key := Key.mk p.file line
    let atom ← registry.atoms[key]?
    let origins := atom.origins.toArray.filter fun o =>
      o.binding.database == db && admitted[o.binding.owner]? == some o.binding.work
    let witness ← (origins.qsort (fun a b => (toJson a).compress < (toJson b).compress))[0]?
    return ⟨key,atom.code,#[witness]⟩

private def checkTopic (head : PageMap.Head) (table : PageMap.Snapshot) (registry : Registry)
    (allGroups : Array PrepareObservedOptionState.Group) (docs : Array Document) (topic : Json) (root : FilePath) (frontend : String)
    (rep : String) : IO Json := do
  let n ← IO.ofExcept (topic.getObjValAs? Nat "topic")
  let cell := root / frontend / s!"inspect-probe-{n}-{rep}"
  let result ← readJson (cell / "result.json")
  let prior ← readJson (root / s!"lines-{n}-{rep}.json")
  let body ← IO.FS.readFile (cell / "body.txt")
  let question ← IO.FS.readFile (root / "questions" / s!"{n}.txt")
  let hash := toJson (Sha256.hex body.toUTF8)
  unless result.getObjValD "bodySha256" == hash && prior.getObjValD "bodySha256" == hash &&
      prior.getObjValD "topic" == toJson n && result.getObjValD "topic" == toJson n &&
      prior.getObjValD "sourceRoot" == toJson (head.root.map (·.checksum)) &&
      result.getObjValD "sourceRoot" == prior.getObjValD "sourceRoot" &&
      result.getObjValD "promptSha256" == toJson (Sha256.hex question.toUTF8) do
    throw (IO.userError "native packet, question or snapshot differs")
  let mut sources := #[]
  for e in ← (cell / "reader/receipts").readDir do
    if ← (e.path / "observed-definitions.json").pathExists then sources := sources.push e.path
  let #[dir] := sources | throw (IO.userError "expected one observed-definition receipt")
  let stage := fun name => do
    let j ← readJson (dir / (name ++ ".json"))
    unless j.getObjValD "receipt" == toJson dir.fileName && j.getObjValD "stage" == toJson name do
      throw (IO.userError s!"foreign {name} receipt")
    pure (j.getObjValD "data")
  let pub ← stage "published"
  let raw ← IO.ofExcept (pub.getObjValAs? String "output")
  let output ← IO.ofExcept (Json.parse raw)
  unless (output.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body &&
      pub.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) do throw (IO.userError "different published packet")
  let choices ← stage "source-selection"
  let owners ← IO.ofExcept (choices.getObjValAs? (Array String) "support")
  let excluded ← IO.ofExcept (choices.getObjValAs? (Array String) "excluded")
  let admitted := Std.HashMap.ofList (docs.toList.filterMap fun d =>
    if owners.contains d.owner && !excluded.contains d.owner && d.native then some (d.owner,d.work) else none)
  let chosen ← stage "observed-definitions"
  let names ← IO.ofExcept (chosen.getObjValAs? (Array String) "selected")
  unless chosen.getObjValD "included" == toJson true do throw (IO.userError "definition supplement omitted")
  let shown := presented body docs #[]
  let files := (docs.filter (admitted.contains ·.owner)).flatMap (·.files)
  let mut tags : Std.HashSet (String × String) := {}
  let mut resolved : Std.HashSet String := {}
  for file in files.toList.eraseDups do
    let key := Index.contentKey file
    if (← table.get (Persistence.Store.key key 0)).isNone then continue
    let chunk ← Persistence.Store.readChunks table table.get key 0
    let defs ← ObservedOperationCache.decode (α := Array ObservedDefinitions.Definition) chunk
    for d in defs do
      if d.file != file || !names.contains d.name || !admitted.contains d.owner || shown.uncertainOwners.contains d.owner then continue
      let some doc := docs.find? (·.owner == d.owner) | continue
      let some text := doc.source | continue
      unless doc.files.contains file && d.extent.subject == .original (ObservationContext.originalSubject doc.work text) &&
          shown.bindings.any (fun (o,a,b) => o == d.owner && a+1 ≤ d.extent.first && d.extent.last ≤ b) do continue
      let some segment := scalarSlice text (d.extent.first-1) d.extent.last | throw (IO.userError "definition exceeds original")
      resolved := resolved.insert d.name
      for tag in qualified segment do tags := tags.insert tag
  unless names.all resolved.contains do throw (IO.userError s!"unverified definition from {names} for topic {n}, verified {resolved.toList}")
  let mut bridges : Std.HashMap (String × String) (Std.HashSet (List String)) := {}
  let mut witnesses : Std.HashSet ObservedOptionState.Passage := {}
  for g in allGroups do
    let literals := QueryLiterals.query (String.intercalate " " g.text.toList)
    if literals.isEmpty then continue
    let ids := g.text.toList.flatMap qualified
    for tag in ids.filter tags.contains do
      let parts := IdentifierParts.parts (fun _ => false) tag.2
      for literal in literals do
        if literal.length < parts.length && QueryLiterals.suffix literal parts &&
            (passageRows registry head.identity admitted g.span).isSome then
          bridges := bridges.insert tag ((bridges.getD tag {}).insert literal)
          witnesses := witnesses.insert g.span
  let activated := bridges.toArray.filterMap fun (k,terms) => do
    let [term] := terms.toList | none
    return (k,term)
  let terms := activated.map Prod.snd
  let mut rows := #[]
  let mut hitGroups := #[]
  for g in allGroups do
    let matched := (QueryLiterals.query (String.intercalate " " g.text.toList)).filter terms.contains
    if matched.isEmpty then continue
    let some group := passageRows registry head.identity admitted g.span | continue
    rows := rows ++ group
    hitGroups := hitGroups.push (g.span,matched)
  let merged ← IO.ofExcept (Delivery.merge rows)
  let ranges := Delivery.locatorRanges merged
  let targets ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let previous ← IO.ofExcept (prior.getObjValAs? RequiredDelivery.Result "withDisplayedOriginals")
  let extra := RequiredDelivery.assess targets ranges
  let newly := previous.missing.filter fun key => !extra.missing.contains key
  let part : Delivery.Part := {rows := merged}
  return Json.mkObj [("topic",toJson n),("source",toJson head.root),("body",hash),("runtime",toJson frontend),
    ("question",result.getObjValD "promptSha256"),("definitions",toJson names),
    ("symbols",toJson (tags.toArray.qsort tagLt)),
    ("bridges",toJson (activated.qsort fun a b => tagLt a.1 b.1)),("witnessGroups",toJson witnesses.size),
    ("proposedGroups",toJson hitGroups.size),("proposedRows",toJson merged.size),("framedChars",toJson part.render.length),
    ("prior",toJson previous),("proposedAlone",toJson extra),("additionalWholeItems",toJson newly)]

def main (args : List String) : IO Unit := do
  let [root,inspect,frontend,rep] := args | throw (IO.userError "expected prepared trial directory, frozen storage inspection, binary hash, repetition")
  let root := FilePath.mk root
  let source ← PageMap.pin (root / "work.egg")
  let frozen ← readJson (.mk inspect)
  unless frozen.getObjValD "head" == toJson source.head && frozen.getObjValD "terminalOriginalsVerified" == toJson true do
    throw (IO.userError "source inspection differs")
  let some cache ← Cache.openShared? source | throw (IO.userError "missing prepared original rows")
  let some ready ← ObservedOperationCache.shared? source | throw (IO.userError "missing prepared definitions")
  let reader ← Persistence.Store.NodeReader.new source
  let docs ← (← Build.entries source).mapM fun e => Build.document reader e.id
  let mut byFile : Std.HashMap File (Array (Nat × String)) := {}
  for (k,a) in cache.registry.atoms do byFile := byFile.insert k.file ((byFile.getD k.file #[]).push (k.line,a.code))
  let gs := byFile.toArray.flatMap fun (f,rs) => groups f (rs.qsort fun a b => a.1 < b.1)
  let topics ← IO.ofExcept (frozen.getObjValAs? (Array Json) "topics")
  IO.println (toJson (← topics.mapM fun t => checkTopic source.head ready.index cache.registry gs docs t root frontend rep)).compress

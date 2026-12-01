import Eggshell.SynapseRecommend
import tools.QueryLiterals
import tools.research.RequiredDelivery

open Lean System Eggshell Eggshell.Synapses Eggshell.Research Eggshell.Synapses.CanonicalSource

private def json (path : FilePath) : IO Json := do IO.ofExcept (Json.parse (← IO.FS.readFile path))

abbrev Words := List String
abbrev Witnesses := Std.HashMap Words (Std.HashSet String)

private structure Link where
  key : Key
  words : Words
  distinctWorks : Nat
  deriving ToJson

/-- Inverse spelling relation over the whole pinned original row index. A
suffix that identifies two coordinates cannot be used as a unique link. -/
private def uniqueTargets (rows : Array StoredRow) : Std.HashMap Words (Option Key) := Id.run do
  let mut targets := {}
  for row in rows do
    for name in QueryLiterals.identifiers row.code do
      for start in [1:name.length] do
        let words := name.drop start
        match targets[words]? with
        | none => targets := targets.insert words (some row.key)
        | some (some key) => if key != row.key then targets := targets.insert words none
        | some none => pure ()
  return targets

private def observe (prior : Witnesses) (text work : String) : Witnesses := Id.run do
  let mut next := prior
  for line in text.splitOn "\n" do
    for term in QueryLiterals.query line do
      next := next.insert term ((next.getD term {}).insert work)
  return next

private def project (cache : Cache.Ready) (targets : Std.HashMap Words (Option Key))
    (witnesses : Witnesses) (allowed : Std.HashSet String) :
    IO (Array StoredRow × Array Link) := do
  let mut links := #[]
  let mut rows : Std.HashMap Key StoredRow := {}
  for (words,works) in witnesses.toArray do
    let some (some key) := targets[words]? | continue
    let some atom := cache.registry.atoms[key]? | continue
    unless atom.origins.any (fun o => allowed.contains o.binding.owner &&
      works.any (· != o.binding.work)) do continue
    links := links.push ⟨key,words,works.size⟩
    let spans ← cache.blocks.enclosing key.file key.line key.line
    let last := spans.foldl (fun n (lo,hi) => if lo == key.line then max n hi else n) key.line
    let some block := cache.registry.resolve? ⟨.file key.file,key.line,last⟩ | continue
    let bound := block.rows.map fun row => {row with origins := row.origins.filter (fun o =>
      allowed.contains o.binding.owner)}
    if bound.all (fun row => !row.origins.isEmpty) then
      for row in bound do rows := rows.insert row.key row
  return (rows.toArray.map Prod.snd,links)

def main (args : List String) : IO Unit := do
  let [db,manifest,probe,receipt] := args | throw (IO.userError "DB MANIFEST INSTRUMENTED-PROBE RECEIPT")
  let source ← DB.PageMap.pin db
  let some cache ← Cache.openShared? source | throw (IO.userError "missing canonical rows")
  let p := FilePath.mk probe
  let h := FilePath.mk receipt
  let recorded ← json (h / "source-admission.json")
  let result ← json (p / "result.json")
  let request := (← json (h / "request.json")).getObjValD "data"
  let published := (← json (h / "published.json")).getObjValD "data"
  let raw ← IO.ofExcept (published.getObjValAs? String "output")
  let body ← IO.ofExcept (Json.parse raw >>= (·.getObjVal? "hookSpecificOutput") >>= (·.getObjValAs? String "additionalContext"))
  let fixed ← json (.mk manifest)
  let audit := fixed.getObjValD "audit"
  let topic ← IO.ofExcept (result.getObjValAs? Nat "topic")
  let prompts ← IO.ofExcept (fixed.getObjValAs? (Array String) "followupPromptSha256")
  unless 0 < topic && prompts[topic-1]?.map toJson == some (result.getObjValD "promptSha256") &&
      request.getObjValD "event" == toJson "UserPromptSubmit" && recorded.getObjValD "receipt" == toJson h.fileName &&
      published.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) && body == (← IO.FS.readFile (p / "body.txt")) &&
      result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) && audit.getObjValD "accepted" == toJson true &&
      cache.metadata.source == source.head && audit.getObjValD "head" == toJson source.head &&
      result.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum)) do
    throw (IO.userError "source, receipt or frozen input differs")
  let admission := recorded.getObjValD "data"
  let roots := Std.HashSet.ofList (← IO.ofExcept (admission.getObjValAs? (List String) "entryWorks"))
  let owners := Std.HashSet.ofList (← IO.ofExcept (admission.getObjValAs? (List String) "focusOwners"))
  let reader ← Persistence.Store.NodeReader.new source
  let mut entryWords : Witnesses := {}
  let mut familyWords : Witnesses := {}
  for e in ← Build.entries source do
    let d ← Build.document reader e.id
    unless d.native && owners.contains d.owner do continue
    let some text := d.source | continue
    familyWords := observe familyWords text d.work
    if roots.contains d.work then entryWords := observe entryWords text d.work
  let targets := uniqueTargets cache.registry.store
  let mut products : Array (String × Nat × Array Link × Array StoredRow × String) := #[]
  for (label,witnesses) in [("entry",entryWords),("admitted",familyWords)] do
    let (rows,links) ← project cache targets witnesses owners
    let merged ← IO.ofExcept (Delivery.merge rows)
    let appendix := if merged.isEmpty then "" else (Delivery.Part.mk merged "").render
    products := products.push (label,witnesses.size,links,merged,appendix)
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let #[selected] := topics.filter (fun row => row.getObjValD "topic" == toJson topic) |
    throw (IO.userError "ambiguous frozen topic")
  let frozen ← IO.ofExcept (selected.getObjValAs? RequiredDelivery.Frozen "items")
  let results := products.map fun (label,signals,links,rows,appendix) =>
    let spans := rows.map fun (r : StoredRow) => Range.mk (.file r.key.file) r.key.line r.key.line
    let heads := (links.map (fun (l : Link) => l.key)).toList.eraseDups
    Json.mkObj [("input",toJson label),("spellings",toJson signals),("distinctHeads",toJson heads.length),
      ("sourceRows",toJson rows.size),("standaloneBytes",toJson appendix.utf8ByteSize),
      ("requirementsWithEntry",toJson (frozen.units.filterMap fun (u : RequiredDelivery.EvidenceUnit) =>
        if heads.any (fun k => u.alternatives.any (·.contains ⟨.file k.file,k.line,k.line⟩)) then some u.names else none)),
      ("witnessesAtRequiredEntries",toJson (links.filter fun (l : Link) =>
        frozen.units.any fun u => u.alternatives.any (·.contains ⟨.file l.key.file,l.key.line,l.key.line⟩))),
      ("sourceScopeCoverage",toJson (RequiredDelivery.assess frozen spans))]
  IO.println (Json.mkObj [("revision",toJson source.head.revision),("sourceRoot",result.getObjValD "sourceRoot"),
    ("promptSha256",result.getObjValD "promptSha256"),("parentBodySha256",result.getObjValD "bodySha256"),
    ("authorizedOwners",toJson owners.size),("results",toJson results)]).pretty

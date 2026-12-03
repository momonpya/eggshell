import Eggshell.ObservedFileRuns
import tools.research.RawPacketFit
import tools.research.ObservedControlEvidence
import Eggshell.ObservedLineIndex

namespace Eggshell.Research.ReceiverUses
open Lean System DB Synapses Synapses.CanonicalSource Synapses.Extraction

abbrev Pos := Nat × Nat
abbrev Ref := Pos × Pos

private def compilerArgs : Array String := Id.run do
  let decl := "varDecl(hasLocalStorage(),hasType(pointerType()),hasInitializer(ignoringParenImpCasts(callExpr())),isExpansionInMainFile()).bind(\"decl\")"
  let ref := "declRefExpr(to(" ++ decl ++ "),isExpansionInMainFile()).bind(\"ref\")"
  return #["-c","set bind-root false","-c","match " ++ ref,"-c","match cxxMemberCallExpr(on(" ++ ref ++
    "),isExpansionInMainFile()).bind(\"call\")","-c","match unaryOperator(hasOperatorName(\"!\")," ++
    "hasUnaryOperand(ignoringParenImpCasts(" ++ ref ++ ")),isExpansionInMainFile()).bind(\"test\")"]

private def readPosition (file line : String) : Except String (Option (String × Pos)) := do
  let [atLoc,tag] := line.splitOn ": note: \"" | return none
  let some tag := tag.dropSuffix? "\" binds here" | return none
  let some suffix := atLoc.dropPrefix? (file ++ ":") | throw "binding outside the source image"
  let [l,c] := suffix.toString.splitOn ":" | throw "invalid source location"
  let some l := l.toNat? | throw "invalid line"
  let some c := c.toNat? | throw "invalid column"
  unless l > 0 && c > 0 do throw "zero position"
  return some (tag.toString,(l,c))

private def parse (file output : String) : Except String (Array (Array Ref)) := do
  let mut phases := #[]
  let mut current := #[]
  let mut fields : Std.HashMap String Pos := {}
  let mut started := false
  for line in output.splitOn "\n" do
    let next := line.startsWith "Match #" && line.endsWith ":"
    let endCount := (line.dropSuffix? " matches." <|> line.dropSuffix? " match.").bind (·.toString.toNat?)
    if next || endCount.isSome then
      if started then
        let some d := fields["decl"]? | throw "missing declaration"
        let some r := fields["ref"]? | throw "missing reference"
        let expected := #[["decl","ref"],["decl","ref","call"],["decl","ref","test"]][phases.size]?.getD []
        unless fields.size == expected.length && expected.all fields.contains do throw "unexpected bound nodes"
        current := current.push (d,r)
      fields := {}
      started := next
      if let some count := endCount then
        unless current.size == count do throw "incomplete matcher response"
        phases := phases.push current
        current := #[]
    else if let some (tag,pos) ← readPosition file line then
      unless started && !fields.contains tag do throw "duplicate or unframed node"
      fields := fields.insert tag pos
  unless phases.size == 3 && !started do throw "incomplete matcher phases"
  return phases

private def usable (excluded : Std.HashSet Pos) (calls : Array Ref) :=
  calls.filter fun (d,r) => !excluded.contains d && d.1 < r.1

private theorem usable_decl_not_rejected (excluded : Std.HashSet Pos) (calls : Array Ref)
    (edge : Ref) (h : edge ∈ usable excluded calls) : excluded.contains edge.1 = false := by
  obtain ⟨_, ok⟩ := Array.mem_filter.mp h
  cases hbad : excluded.contains edge.1 <;> simp_all

/-- Reject the whole local if the compiler reported a reference outside the accepted forms. -/
private def select (all calls checks : Array Ref) : Except String (Array Ref) := do
  let refs := Std.HashSet.ofArray all
  let allowed := Std.HashSet.ofArray (calls ++ checks)
  unless allowed.toArray.all refs.contains do throw "unaccounted compiler reference"
  let excluded := Std.HashSet.ofArray ((all.filter (!allowed.contains ·)).map (·.1))
  return (usable excluded (Std.HashSet.ofArray calls).toArray).qsort
    (fun a b => [a.1.1,a.1.2,a.2.1,a.2.2] < [b.1.1,b.1.2,b.2.1,b.2.2])

private def compiler (exe : String) (file : FilePath) (flags : Array String) : IO (Array Ref) := do
  let out ← IO.Process.output {cmd := exe,args := compilerArgs ++ #[file.toString] ++ flags}
  unless out.exitCode == 0 && !(out.stderr.contains "error:") && !(out.stdout.contains "error:") do
    throw (IO.userError s!"compiler refused {file}: {(out.stderr.take 680).toString}")
  let #[refs,calls,checks] ← IO.ofExcept (parse file.toString out.stdout) | throw (IO.userError "invalid phase count")
  IO.ofExcept (select refs calls checks)

structure FileUses where
  file : File
  commandSha256 : String
  edges : Array Ref
  deriving ToJson, FromJson

structure Index where
  source : PageMap.Head
  compiler : String
  files : Array FileUses
  unavailable : Array (String × String)
  deriving ToJson, FromJson

private def json (f : FilePath) := IO.FS.readFile f >>= (IO.ofExcept ∘ Json.parse)

private def documents (s : PageMap.Snapshot) : IO (Array Document) := do
  let reader ← Persistence.Store.NodeReader.new s
  (← Build.entries s).mapM fun e => Build.document reader e.id

def prepare (trial workspace buildDir : FilePath) (exe : String) : IO Index := do
  let source ← PageMap.pin (trial / "work.egg")
  let rows ← IO.ofExcept ((← json (buildDir / "compile_commands.json")).getArr?)
  let mut commands : Std.HashMap String (Array Json) := {}
  for row in rows do
    let name ← IO.ofExcept (row.getObjValAs? String "file")
    commands := commands.insert name ((commands.getD name #[]).push row)
  let (runs,missing) ← ObservedFileRuns.runs source.head.identity (← documents source) none workspace
  unless missing == 0 do throw (IO.userError "source images unavailable")
  let files := ((Std.HashSet.ofArray (runs.flatten.map (·.key.file))).toArray.qsort (fun a b => a.relative < b.relative))
  let mut completed := #[]
  let mut unavailable := #[]
  for f in files do
    let path ← IO.FS.realPath (workspace / f.relative)
    let #[cmd] := commands.getD path.toString #[] | unavailable := unavailable.push (f.relative,"no unique compile command"); continue
    discard <| ObservedSourceImage.load workspace f
    try
      let edges ← compiler exe path #["-p",buildDir.toString]
      completed := completed.push ⟨f,Sha256.hex cmd.compress.toUTF8,edges⟩
    catch e => unavailable := unavailable.push (f.relative,e.toString)
    discard <| ObservedSourceImage.load workspace f
  unless (← PageMap.pin (trial / "work.egg")).head == source.head do throw (IO.userError "source changed")
  let version ← IO.Process.output {cmd := exe,args := #["--version"]}
  unless version.exitCode == 0 do throw (IO.userError "unknown compiler")
  return ⟨source.head,version.stdout.trimAscii.toString,completed,unavailable⟩

private def admittedOwners (cell : FilePath) (body : String) : IO (Std.HashSet String) := do
  let mut owners := none
  for entry in ← (cell / "reader/receipts").readDir do
    let marks := (← entry.path.readDir).filter fun f => f.fileName.startsWith "freshness-" && f.fileName.endsWith ".json"
    if marks.isEmpty then continue
    let #[mark] := marks | throw (IO.userError "ambiguous owner ledger")
    let pub := (← json (entry.path / "published.json")).getObjValD "data"
    let raw ← IO.ofExcept (pub.getObjValAs? String "output")
    let value ← IO.ofExcept (Json.parse raw)
    unless pub.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) && value == (← json (cell / "UserPromptSubmit.json")) &&
        (value.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body do
      throw (IO.userError "invalid publication")
    let uses ← IO.ofExcept (((← json mark.path).getObjValD "data").getObjValAs? (Array Json) "sourceUses")
    if owners.isSome then throw (IO.userError "ambiguous packet")
    owners := some (Std.HashSet.ofArray (← uses.mapM (fun u => IO.ofExcept (u.getObjValAs? String "owner"))))
  let some found := owners | throw (IO.userError "missing renderer")
  return found

private abbrev Witnesses := Std.HashMap Key (Array ObservedFileRuns.Row)

def publish (trial workspace indexFile : FilePath) (storage : Sidecar.Storage) : IO Json := do
  let s ← PageMap.pin (trial / "work.egg")
  let index ← IO.ofExcept (fromJson? (← json indexFile) : Except String Index)
  unless index.source == s.head do throw (IO.userError "compiler index for another source")
  let (runs,missing) ← ObservedFileRuns.runs s.head.identity (← documents s) none workspace
  unless missing == 0 do throw (IO.userError "original source unavailable")
  let mut rows : Witnesses := {}
  for row in runs.flatten do
    if row.sources.size == 1 then rows := rows.insert row.key ((rows.getD row.key #[]).push row)
  let mut groups : Std.HashMap String (Std.HashSet ReceiverPostings.Link) := {}
  for f in index.files do
    for (d,r) in f.edges do
      for a in rows.getD ⟨f.file,d.1⟩ #[] do
        let bucket := ReceiverPostings.bucket a.owner (ReceiverPostings.page (a.sources[0]!.first-1))
        for u in rows.getD ⟨f.file,r.1⟩ #[] do
          let link : ReceiverPostings.Link := ⟨a.owner,a.sources[0]!,f.file,r.1,u.owner,u.sources[0]!⟩
          groups := groups.insert bucket ((groups.getD bucket {}).insert link)
  let path ← ReceiverPostings.path s storage
  let authority := ReceiverPostings.authority s
  let table ← match ← PageMap.open? path with
    | some view => pure view
    | none => PageMap.create path authority
  unless table.head.authority == authority do throw (IO.userError "foreign index destination")
  let config := (Sha256.hex (toJson index).compress.toUTF8).toUTF8
  let _ ← PageMap.withWriter table fun w => do
    if let some old ← w.get "context" then
      unless old == config do throw (IO.userError "different compile context already published")
      return
    for (k,links) in groups do
      let links := links.toArray.qsort (fun a b => (toJson a).compress < (toJson b).compress)
      Persistence.Store.putChunks w k 0 (toJson links).compress.toUTF8
    w.put "context" (some config)
    w.put "source" (some (toJson s.head).compress.toUTF8)
  return Json.mkObj [("source",toJson s.head),("buckets",toJson groups.size),
    ("links",toJson (groups.values.map (·.size)).sum),("context",toJson (String.fromUTF8? config))]

private def proposals (index : Index) (rows : Witnesses) (permitted : Std.HashSet String) (shown : Presentation) :=
    Id.run do
  let mut keys : Std.HashSet Key := {}
  let mut bindings : Std.HashSet Key := {}
  let mut selected : Std.HashMap String (Array Range) := {}
  for f in index.files do
    for (d,r) in f.edges do
      let decl : Key := ⟨f.file,d.1⟩
      let useKey : Key := ⟨f.file,r.1⟩
      if keys.contains useKey then continue
      let visible := fun (key : Key) => (rows.getD key #[]).any fun row =>
        permitted.contains row.owner && !shown.uncertainOwners.contains row.owner && (row.sources.any fun span => shown.ranges.any (·.contains span) ||
          shown.bindings.any (fun (owner,a,b) => owner == row.owner && a ≤ span.first-1 && span.last ≤ b))
      unless visible decl && !visible useKey do continue
      let ws := (rows.getD useKey #[]).filter fun row => permitted.contains row.owner && row.sources.size == 1
      let some row := (ws.qsort (fun a b => if a.owner != b.owner then a.owner < b.owner else
        a.sources[0]!.first < b.sources[0]!.first))[0]? | continue
      keys := keys.insert useKey
      bindings := bindings.insert decl
      selected := selected.insert row.owner ((selected.getD row.owner #[]).push row.sources[0]!)
  return (bindings,keys,selected)

def replay (trial workspace indexFile : FilePath) (cells : List FilePath) : IO Json := do
  let source ← PageMap.pin (trial / "work.egg")
  let index ← IO.ofExcept (fromJson? (← json indexFile) : Except String Index)
  unless index.source == source.head do throw (IO.userError "foreign publication index")
  let docs ← documents source
  let (runs,missing) ← ObservedFileRuns.runs source.head.identity docs none workspace
  unless missing == 0 do throw (IO.userError "missing original")
  let mut rows : Witnesses := {}
  for row in runs.flatten do rows := rows.insert row.key ((rows.getD row.key #[]).push row)
  let audit := (← json (trial / "manifest.json")).getObjValD "audit"
  unless audit.getObjValD "head" == toJson source.head do throw (IO.userError "foreign assessment")
  let nativeReads := docs.map fun doc => (recordedRows source.head.identity doc).toOption.getD #[]
  let mut results := #[]
  for cell in cells do
    let result ← json (cell / "result.json")
    let body ← IO.FS.readFile (cell / "body.txt")
    unless result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) &&
        result.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum)) do throw (IO.userError "foreign body")
    let owners ← admittedOwners cell body
    let (bindings,added,selected) := proposals index rows owners (presented body docs nativeReads.flatten)
    let appendix ← IO.ofExcept (RawPacketFit.renderOriginals docs selected)
    let #[topic] := (← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")).filter
      (fun t => t.getObjValD "topic" == result.getObjValD "topic") | throw (IO.userError "unknown topic")
    let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
    let mut evaluation := nativeReads.flatten
    for b in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
      evaluation := evaluation.push (← IO.ofExcept (b.getObjValAs? Read "read"))
    let assess := fun text => Id.run do
      let got := presented text docs evaluation
      return RequiredDelivery.assess frozen (got.ranges ++ (evaluation.filter (fun r => got.coversBinding r.binding)).map (·.source))
    unless toJson (assess body) == result.getObjValD "coverage" do throw (IO.userError "baseline mismatch")
    results := results.push (Json.mkObj [("topic",result.getObjValD "topic"),("promptSha256",result.getObjValD "promptSha256"),
      ("bodySha256",result.getObjValD "bodySha256"),("base",result.getObjValD "coverage"),
      ("includingProposals",toJson (assess (body++appendix))),("appendixChars",toJson appendix.length),
      ("combinedChars",toJson (body.length+appendix.length)),("declarations",toJson bindings.size),
      ("proposedRows",toJson ((added.toArray.map fun k => (k.file.relative,k.line)).qsort (fun a b => if a.1 == b.1 then a.2 < b.2 else a.1 < b.1)))])
  return toJson results

structure ControlIndex where
  source : PageMap.Head
  compiler : String
  followsInput : Bool
  files : Array (File × Nat)
  spans : Array ControlEvidence.Span
  deriving ToJson, FromJson

def controlPrepare (trial workspace buildDir inventory : FilePath) (exe : String) (followInput := false) : IO ControlIndex := do
  let source ← PageMap.pin (trial / "work.egg")
  let input ← IO.ofExcept (fromJson? (α := Index) (← json inventory))
  let ver ← IO.Process.output {cmd := exe,args := #["--version"]}
  unless input.source == source.head && ver.exitCode == 0 && input.compiler == ver.stdout.trimAscii.toString do
    throw (IO.userError "foreign source or compiler inventory")
  let mut hashes : Std.HashMap String (List String) := {}
  for cmd in ← IO.ofExcept ((← json (buildDir / "compile_commands.json")).getArr?) do
    let key ← IO.ofExcept (cmd.getObjValAs? String "file")
    hashes := hashes.insert key (Sha256.hex cmd.compress.toUTF8 :: hashes.getD key [])
  let mut relations := #[]
  for item in input.files do
    let path ← IO.FS.realPath (workspace / item.file.relative)
    unless hashes.getD path.toString [] == [item.commandSha256] do throw (IO.userError "changed compile command")
    discard <| ObservedSourceImage.load workspace item.file
    let out ← IO.Process.output {cmd := exe,args := ObservedControlEvidence.matcherArgs followInput ++ #[path.toString,"-p",buildDir.toString]}
    unless out.exitCode == 0 && !out.stderr.contains "error:" && !out.stdout.contains "error:" do
      throw (IO.userError s!"control matcher failed for {item.file.relative}")
    let ds ← IO.ofExcept (ObservedControlEvidence.parse (readPosition path.toString) out.stdout followInput)
    discard <| ObservedSourceImage.load workspace item.file
    relations := relations.push (item.file,ds)
  let (runs,missing) ← ObservedFileRuns.runs source.head.identity (← documents source) none workspace
  unless missing == 0 && (← PageMap.pin (trial / "work.egg")).head == source.head do throw (IO.userError "changed observations")
  return ⟨source.head,input.compiler,followInput,relations.map (fun (f,ds) => (f,ds.size)),ObservedControlEvidence.materialize runs relations⟩

def controlReplay (trial indexFile cell : FilePath) (prototype : FilePath) (grouped := false) : IO Json := do
  let source ← PageMap.pin (trial / "work.egg")
  let index ← IO.ofExcept (fromJson? (α := ControlIndex) (← json indexFile))
  let result ← json (cell / "result.json")
  let body ← IO.FS.readFile (cell / "body.txt")
  let topic ← IO.ofExcept (result.getObjValAs? Nat "topic")
  let question ← IO.FS.readFile (trial / "questions" / s!"{topic}.txt")
  unless index.source == source.head && result.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum)) &&
      result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) &&
      result.getObjValD "promptSha256" == toJson (Sha256.hex question.toUTF8) do throw (IO.userError "foreign first packet")
  let owners ← admittedOwners cell body
  let previous := if grouped then ObservedControlEvidence.rewriteHeaders body ReadOrigins.compact else body
  unless !grouped || ObservedControlEvidence.rewriteHeaders previous ReadOrigins.unpack == body do
    throw (IO.userError "origin-header replay changed previous evidence")
  let docs ← documents source
  let captures := docs.flatMap (fun doc => (recordedRows source.head.identity doc).toOption.getD #[])
  let shown := presented body docs captures
  let some table ← ObservedLineIndex.openAt? source .database | throw (IO.userError "missing bound line index")
  let mut claimed := {}
  for row in sharedSpellings body do
    for o in row.origins do claimed := claimed.insert (row.file,row.number,row.code,o)
  let mut printed : Std.HashSet Key := {}
  let mut calls : ObservedDefinitions.Calls := {}
  for owner in owners do
    for row in ← ObservedLineIndex.readOwner table source.head.identity owner do
      if printed.contains row.key then continue
      if row.origins.any (fun o => shown.coversBinding o.binding ||
          (claimed : Std.HashSet _).contains (row.key.file,row.key.line,row.code,(o.binding.database,o.binding.owner,o.binding.work,o.occurrence))) then
        printed := printed.insert row.key
        for name in ObservedCalls.callNames row.code do
          let k := (row.key.file,name)
          calls := calls.insert k ((calls.getD k {}).insert row.key.line)
  let offered := ControlEvidence.propose index.spans owners printed calls question
  let cap ← IO.ofExcept (result.getObjValAs? Nat "handoffChars")
  let mut selected : Std.HashMap String (Array Range) := {}
  let mut applied : Std.HashSet (File × Nat × Nat) := {}
  let mut appended := ""
  let mut observations := #[]
  for o in offered do
    let s := o.span
    let id := (s.file,s.first,s.last)
    if applied.contains id then continue
    let add := selected.insert s.owner ((selected.getD s.owner #[]).push s.extent)
    let suffix ← IO.ofExcept (RawPacketFit.renderOriginals docs add)
    let fits := previous.length+suffix.length ≤ cap
    observations := observations.push (s.file.relative,s.first,s.last,s.owner,o.cue,o.hits,decide fits)
    if fits then
      applied := applied.insert id
      selected := add
      appended := suffix
  let out := previous ++ appended
  let parsed := presented appended docs #[]
  unless selected.toArray.all (fun (owner,rs) => (docs.find? (·.owner == owner)).any fun doc => rs.all
      (fun r => parsed.coversBinding ⟨source.head.identity,owner,doc.work,r.first-1,r.last⟩)) &&
      (← PageMap.pin (trial / "work.egg")).head == source.head do throw (IO.userError "supplement not reproduced from original")
  IO.FS.writeFile prototype out
  return Json.mkObj [("sourceRoot",result.getObjValD "sourceRoot"),("topic",toJson topic),
    ("parent",result.getObjValD "bodySha256"),("body",toJson (Sha256.hex out.toUTF8)),
    ("candidateChars",toJson out.length),("capacity",toJson cap),("addedChars",toJson appended.length),
    ("factoredChars",toJson (body.length-previous.length)),("grouped",toJson grouped),
    ("offered",toJson observations),("offeredRanges",toJson (offered.map (·.span.extent))),("selected",toJson selected.toArray)]

def controlAssess (trial cell report baseline selection prototype : FilePath) : IO Json := do
  let db ← PageMap.pin (trial / "work.egg")
  let parent ← IO.FS.readFile (cell / "body.txt")
  let candidate ← IO.FS.readFile prototype
  let first ← json (cell / "result.json")
  let old ← json baseline
  let log ← json selection
  let audit ← json report
  let audit := if (audit.getObjVal? "head").isOk then audit else audit.getObjValD "audit"
  let head := toJson (db.head.root.map (·.checksum))
  let prior := toJson (Sha256.hex parent.toUTF8)
  let oldPrefix := if log.getObjValD "grouped" == toJson true then
      ObservedControlEvidence.rewriteHeaders parent ReadOrigins.compact else parent
  unless audit.getObjValD "head" == toJson db.head && [first,old,log].all (fun r => r.getObjValD "sourceRoot" == head) &&
      first.getObjValD "bodySha256" == prior && old.getObjValD "bodySha256" == prior && log.getObjValD "parent" == prior &&
      log.getObjValD "body" == toJson (Sha256.hex candidate.toUTF8) && candidate.startsWith oldPrefix &&
      ObservedControlEvidence.rewriteHeaders oldPrefix ReadOrigins.unpack == parent &&
      old.getObjValD "topic" == first.getObjValD "topic" && first.getObjValD "topic" == log.getObjValD "topic" &&
      candidate.length ≤ (← IO.ofExcept (first.getObjValAs? Nat "handoffChars")) do throw (IO.userError "foreign or oversized comparison")
  let #[topic] := (← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")).filter (fun t => t.getObjValD "topic" == first.getObjValD "topic")
    | throw (IO.userError "ambiguous frozen topic")
  let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let docs ← documents db
  let mut reads := docs.flatMap (fun doc => (recordedRows db.head.identity doc).toOption.getD #[])
  for b in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
    reads := reads.push (← IO.ofExcept (b.getObjValAs? Read "read"))
  let displayed := fun (body : String) => Id.run do
    let p := presented body docs reads
    return p.ranges ++ (reads.filter (fun r => p.coversBinding r.binding)).map (·.source)
  let original := displayed parent
  let strict := RequiredDelivery.assess frozen original
  unless toJson strict == first.getObjValD "coverage" && toJson strict == old.getObjValD "strict" do
    throw (IO.userError "unchanged first packet failed source replay")
  let prev ← IO.ofExcept (old.getObjValAs? RequiredDelivery.Result "withDisplayedOriginals")
  let offers ← IO.ofExcept (log.getObjValAs? (Array Range) "offeredRanges")
  let joined := fun (rs : Array Range) => Id.run do
    let raw := RequiredDelivery.assess frozen rs
    let missing := prev.missing.filter raw.missing.contains
    let count := raw.eligible-missing.size
    return {raw with delivered := count,missing,targetMet := RequiredDelivery.reachesTarget raw.eligible count}
  unless (← PageMap.pin (trial / "work.egg")).head == db.head do throw (IO.userError "changed snapshot")
  return Json.mkObj [("topic",first.getObjValD "topic"),("sourceRoot",head),("parent",prior),("body",log.getObjValD "body"),
    ("previous",toJson prev),("offered",toJson (joined (original++offers))),("bounded",toJson (joined (displayed candidate))),
    ("addedChars",log.getObjValD "addedChars"),("candidateChars",log.getObjValD "candidateChars"),
    ("factoredChars",log.getObjValD "factoredChars"),
    ("offers",log.getObjValD "offered")]

def controlPublish (trial inventory : FilePath) (dest : Sidecar.Storage) : IO Json := do
  let source ← PageMap.pin (trial / "work.egg")
  let index ← IO.ofExcept (fromJson? (α := ControlIndex) (← json inventory))
  unless index.source == source.head && index.followsInput do throw (IO.userError "foreign control publication or query")
  let mut groups : Std.HashMap String (Std.HashSet ControlEvidence.Span) := {}
  for span in index.spans do groups := groups.insert span.owner ((groups.getD span.owner {}).insert span)
  let path ← ControlEvidence.path source dest
  let t ← match ← PageMap.open? path with
    | some t => pure t
    | none => PageMap.create path (ControlEvidence.authority source)
  unless t.head.authority == ControlEvidence.authority source do throw (IO.userError "foreign control index")
  let _ ← PageMap.withWriter t fun w => do
    let prior ← w.get "source"
    if prior.isSome then throw (IO.userError "already published control index")
    for (owner,spans) in groups do
      Persistence.Store.putChunks w (ControlEvidence.ownerKey owner) 0 (toJson spans.toArray).compress.toUTF8
    w.put "source" (some (toJson source.head).compress.toUTF8)
  return Json.mkObj [("source",toJson source.head),("owners",toJson groups.size),
    ("spans",toJson (groups.toArray.foldl (fun n g => n+g.2.size) 0))]

end Eggshell.Research.ReceiverUses

open Lean Eggshell.Research.ReceiverUses

def main (args : List String) : IO Unit := do
  match args with
  | ["control-prepare",trial,workspace,buildDir,inventory,exe] =>
    IO.println (toJson (← controlPrepare (.mk trial) (← IO.FS.realPath workspace) (← IO.FS.realPath buildDir) (.mk inventory) exe)).compress
  | ["control-prepare-input",trial,workspace,buildDir,inventory,exe] =>
    IO.println (toJson (← controlPrepare (.mk trial) (← IO.FS.realPath workspace) (← IO.FS.realPath buildDir) (.mk inventory) exe true)).compress
  | ["control-publish",trial,indexFile] =>
    IO.println (← controlPublish (.mk trial) (.mk indexFile) .database).compress
  | ["control-replay",trial,indexFile,cell,out] =>
    IO.println (← controlReplay (.mk trial) (.mk indexFile) (.mk cell) (.mk out)).compress
  | ["control-grouped",trial,indexFile,cell,out] =>
    IO.println (← controlReplay (.mk trial) (.mk indexFile) (.mk cell) (.mk out) true).compress
  | ["control-assess",trial,cell,report,baseline,selection,out] =>
    IO.println (← controlAssess (.mk trial) (.mk cell) (.mk report) (.mk baseline) (.mk selection) (.mk out)).compress
  | ["fixture",exe,fixture] =>
    let edges ← compiler exe (← IO.FS.realPath fixture) #["--","-std=c++17"]
    unless edges.map (fun (d,r) => (d.1,r.1)) == #[(5,7),(5,12),(9,10),(15,16),(29,32)] do
      throw (IO.userError s!"unexpected fixture edges {toJson edges}")
    IO.println (toJson edges).compress
  | ["prepare",trial,workspace,buildDir,exe] =>
    IO.println (toJson (← prepare (← IO.FS.realPath trial) (← IO.FS.realPath workspace) (← IO.FS.realPath buildDir) exe)).compress
  | ["publish",trial,workspace,indexFile,mode] =>
    let storage ← match mode with
      | "database" => pure Eggshell.DB.Sidecar.Storage.database
      | "user" => pure Eggshell.DB.Sidecar.Storage.user
      | _ => throw (IO.userError "unknown index destination")
    IO.println (← publish (← IO.FS.realPath trial) (← IO.FS.realPath workspace) (.mk indexFile) storage).compress
  | "replay" :: trial :: workspace :: indexFile :: cells =>
    IO.println (← replay (← IO.FS.realPath trial) (← IO.FS.realPath workspace) (.mk indexFile) (cells.map System.FilePath.mk)).compress
  | _ => throw (IO.userError "expected fixture, prepare or replay")

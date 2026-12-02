import Eggshell.ObservedFileRuns
import Eggshell.CanonicalSourceDelivery
import Eggshell.SynapseLive
import tools.SourceWindow
import tools.research.RequiredDelivery

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction
open Eggshell.Synapses.CanonicalSource Eggshell.Research

namespace IndependentObservedRows

private def check (ok : Bool) (msg : String) : IO Unit :=
  unless ok do throw (IO.userError msg)

private def readJson (p : FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile p))

private structure History where
  rows : Std.HashMap Key StoredRow
  outputs : Std.HashMap String Original
  documents : Array Document
  origins : Std.HashMap Key (Array Origin)
  producers : Std.HashSet Key
  witnesses : Std.HashSet Key
  cited : Std.HashSet Key
  sessions : Std.HashSet String
  edges : Nat
  mappedEdges : Nat
  skippedFiles : Nat

private def loadHistory (s : DB.PageMap.Snapshot) (workspace : FilePath) : IO History := do
  let some index ← Index.openShared? s | throw (IO.userError "missing checked graph")
  let facts ← Index.allFacts index.index
  Index.checkFacts s.head.identity .shared facts
  check (index.manifest.facts == facts.size) "incomplete graph"
  let reader ← Persistence.Store.NodeReader.new s
  let docs ← (← Build.entries s).mapM fun e => Build.document reader e.id
  let mut outgoing : Std.HashMap Occurrence (Array Consumption) := {}
  let mut citations : Std.HashMap Subject (Array Range) := {}
  for fact in facts do
    match fact with
    | .consumed edge =>
      outgoing := outgoing.insert edge.producer ((outgoing.getD edge.producer #[]).push edge)
    | .supports edge =>
      let r := edge.source
      citations := citations.insert r.subject ((citations.getD r.subject #[]).push r)
    | _ => pure ()
  let mut sessions : Std.HashSet String := {}
  let mut sourceDocs : Std.HashMap String Document := {}
  let mut witnessed : Std.HashMap String (Array (Nat × Nat)) := {}
  let mut linkedOwners : Std.HashSet String := {}
  let mut outputs : Std.HashMap String Original := {}
  let mut mapped := 0
  for doc in docs do
    unless doc.native do continue
    sourceDocs := sourceDocs.insert doc.owner doc
    for occurrence in doc.occurrences do sessions := sessions.insert occurrence.session
    let some view := ObservationContext.prepare? doc | continue
    outputs := outputs.insert doc.owner (ObservationContext.originalSubject doc.work view.raw)
    for occurrence in doc.occurrences do
      for edge in outgoing.getD occurrence #[] do
        let chars := if edge.outputFormat == .json then view.rawChars else view.viewChars
        unless Extraction.literal chars edge.outputFirst edge.outputLimit edge.term do continue
        let bounds := if edge.outputFormat == .json then some (edge.outputFirst,edge.outputLimit) else do
          return (← view.view.offsets[edge.outputFirst]?, ← view.view.offsets[edge.outputLimit]?)
        let some (a,b) := bounds | continue
        check (a < b && b ≤ view.rawChars.size) "witness escaped original output"
        linkedOwners := linkedOwners.insert doc.owner
        witnessed := witnessed.insert doc.owner ((witnessed.getD doc.owner #[]).push (a,b))
        mapped := mapped+1
  let (groups,skipped) ← ObservedFileRuns.runs docs none workspace
  let mut rows : Std.HashMap Key StoredRow := {}
  let mut origins : Std.HashMap Key (Array Origin) := {}
  let mut producers : Std.HashSet Key := {}
  let mut witnesses : Std.HashSet Key := {}
  let mut cited : Std.HashSet Key := {}
  for group in groups do
    for row in group do
      let #[raw] := row.sources | throw (IO.userError "expected a single original binding")
      let some doc := sourceDocs[row.owner]? | throw (IO.userError "unknown original owner")
      check (raw.valid && !doc.occurrences.isEmpty) "invalid observed row"
      let first := raw.first-1
      let limit := raw.last
      let range : Range := ⟨.file row.key.file,row.key.line,row.key.line⟩
      if (citations.getD range.subject #[]).any (·.contains range) ||
         (citations.getD raw.subject #[]).any (·.contains raw) then cited := cited.insert row.key
      if linkedOwners.contains row.owner then producers := producers.insert row.key
      if (witnessed.getD row.owner #[]).any (fun (a,b) => first ≤ a && b ≤ limit) then
        witnesses := witnesses.insert row.key
      let origin : Origin := ⟨doc.occurrences[0]!,⟨s.head.identity,row.owner,doc.work,first,limit⟩⟩
      check (origin.occurrence.valid && origin.binding.valid) "invalid provenance"
      let known := origins.getD row.key #[]
      unless known.contains origin do origins := origins.insert row.key (known.push origin)
      if let some old := rows[row.key]? then
        check (old.code == row.code) "inconsistent original bytes"
        let #[prior] := old.origins | throw (IO.userError "missing selected origin")
        if (toJson prior).compress ≤ (toJson origin).compress then continue
      rows := rows.insert row.key ⟨row.key,row.code,#[origin]⟩
  let edges := outgoing.toArray.foldl (fun n entry => n+entry.2.size) 0
  return ⟨rows,outputs,docs,origins,producers,witnesses,cited,sessions,edges,mapped,skipped⟩

private def run (reference target workspace audit : FilePath) : IO Json := do
  let a ← DB.PageMap.pin reference
  let b ← DB.PageMap.pin target
  check (a.head.root.isSome && b.head.root.isSome && a.head.root != b.head.root) "distinct pinned roots required"
  let old ← loadHistory a workspace
  let current ← loadHistory b workspace
  check (!old.sessions.isEmpty && !current.sessions.isEmpty &&
    old.sessions.toList.all (!current.sessions.contains ·)) "independent histories required"
  let shared := current.rows.toArray.filterMap fun (key,row) => do
    guard ((← old.rows[key]?).code == row.code)
    return row
  let select := fun (keys : Std.HashSet Key) => shared.filter (fun row => keys.contains row.key)
  let parts := #[("historicalCitations",select old.cited),("historicalWitnessRows",select old.witnesses),
    ("historicalProducers",select old.producers),("allIndependentOverlap",shared),
    ("targetOnly",current.rows.toArray.filterMap (fun (k,v) => if old.rows.contains k then none else some v)),
    ("targetNative",current.rows.toArray.map Prod.snd)]
  let labels ← readJson audit
  check (labels.getObjValD "accepted" == true && labels.getObjValD "head" == toJson b.head) "foreign or unaccepted freeze"
  let topics ← IO.ofExcept (labels.getObjValAs? (Array Json) "topics")
  let mut arms := #[]
  for (name,part) in parts do
    let frame : Delivery.Part := {rows := ← IO.ofExcept (Delivery.merge part)}
    let payload := if frame.rows.isEmpty then "" else frame.render
    let printed := (sharedSpellings payload).foldl (fun m row =>
      m.insert (Key.mk row.file row.number) row) ({} : Std.HashMap Key _)
    let mut spans : Array Range := #[]
    for row in frame.rows do
      let some visible := printed[row.key]? | throw (IO.userError "original row missing in rendered frame")
      check (visible.code == row.code) "rendered code changed"
      spans := spans.push ⟨.file row.key.file,row.key.line,row.key.line⟩
      for origin in row.origins do
        let o := origin.binding
        let some source := current.outputs[o.owner]? | throw (IO.userError "unbound output")
        check (source.work == o.work && o.limit ≤ source.chars &&
          visible.origins.contains (o.database,o.owner,o.work,origin.occurrence))
          "missing or foreign provenance in rendered frame"
        spans := spans.push ⟨.original source,o.first+1,o.limit⟩
    let represented := compactRanges spans
    let mut results := #[]
    for topic in topics do
      let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
      let res := RequiredDelivery.assess frozen represented
      results := results.push (Json.mkObj [("topic",topic.getObjValD "topic"),("coverage",toJson res)])
    arms := arms.push (Json.mkObj [("domain",toJson name),("rows",toJson part.size),
      ("uncitedRows",toJson (part.countP (fun row => !old.cited.contains row.key))),
      ("standaloneChars",toJson payload.length),("standaloneBytes",toJson payload.utf8ByteSize),
      ("standaloneSha256",toJson (Sha256.hex payload.toUTF8)),("topics",toJson results)])
  check ((← DB.PageMap.pin reference).head == a.head && (← DB.PageMap.pin target).head == b.head) "publication changed"
  return Json.mkObj [("reference",toJson a.head.root),("target",toJson b.head.root),
    ("referenceSessions",toJson old.sessions.size),("targetSessions",toJson current.sessions.size),
    ("referenceEdges",toJson old.edges),("referenceOriginalBindings",toJson old.mappedEdges),
    ("unavailableFileImages",toJson (old.skippedFiles,current.skippedFiles)),("domains",toJson arms)]

private structure FrameBlock where
  rank : Nat × Nat
  historical : Bool
  rows : Array StoredRow

private def earlier (a b : Nat × Nat) : Bool :=
  a.1 < b.1 || (a.1 == b.1 && a.2 < b.2)

private def blocks (current old : History) (slots : Array (String × Array Nat))
    (active : Std.HashSet String) : IO (Array FrameBlock) := do
  let mut lookup : Std.HashMap String (Nat × Nat × Std.HashMap Nat Nat) := {}
  let docs := Std.HashMap.ofList (current.documents.toList.map (fun d => (d.owner,d)))
  for ((owner,order),ordinal) in slots.zipIdx do
    unless active.contains owner do continue
    let some doc := docs[owner]? | throw (IO.userError "unknown focus owner")
    let lookupSlots := Std.HashMap.ofList order.toList.zipIdx
    check (lookupSlots.size == order.size && !lookup.contains owner) "duplicate focus rank"
    lookup := lookup.insert owner (ordinal,(doc.workText.getD "").length+1,lookupSlots)
  let mut grouped : Std.HashMap ((Nat × Nat) × Bool) (Array StoredRow) := {}
  for (key,row) in current.rows do
    let mut best : Option ((Nat × Nat) × Origin) := none
    for origin in current.origins.getD key #[] do
      let b := origin.binding
      let some (ownerRank,prefixSize,positions) := lookup[b.owner]? | continue
      let some id := current.outputs[b.owner]? | throw (IO.userError "focus owner has no original")
      let lo := (b.first+prefixSize-512)/384
      let hi := (b.limit+prefixSize)/384
      for i in [lo:hi+1] do
        let some slotRank := positions[i]? | continue
        let some win := SourceWindow.project id.chars prefixSize i | continue
        unless win.first < b.limit && b.first < win.last do continue
        let rank := (slotRank,ownerRank)
        if best.all (fun (prev,o) => earlier rank prev || (rank == prev && (toJson origin).compress < (toJson o).compress)) then
          best := some (rank,origin)
    let some (rank,origin) := best | continue
    let historic := old.producers.contains key && old.rows[key]?.any (·.code == row.code)
    let k := (rank,historic)
    grouped := grouped.insert k ((grouped.getD k #[]).push {row with origins := #[origin]})
  let all := grouped.toArray.map fun ((rank,historical),rs) =>
    (⟨rank,historical,orderFileRows rs⟩ : FrameBlock)
  let firstKey := fun (block : FrameBlock) => (block.rows[0]?.map (fun row => keySpelling row.key)).getD ""
  return all.qsort fun a b => earlier a.rank b.rank || (a.rank == b.rank && firstKey a < firstKey b)

private def interleave (ranked : Array FrameBlock) : Array FrameBlock := Id.run do
  let a := ranked.filter (·.historical)
  let b := ranked.filter (!·.historical)
  let mut out := #[]
  for i in [:max a.size b.size] do
    if let some item := a[i]? then out := out.push item
    if let some item := b[i]? then out := out.push item
  return out

private def fit (order : Array FrameBlock) (chars bytes : Nat) : IO (String × Nat) := do
  let render := fun (count : Nat) => Id.run do
    if count == 0 then return ""
    let rows := (order.extract 0 count).flatMap (·.rows)
    return (Delivery.Part.mk (orderFileRows rows) "").render
  let mut lo := 0
  let mut hi := order.size+1
  while lo+1 < hi do
    let mid := (lo+hi)/2
    let text := render mid
    if text.length ≤ chars && text.utf8ByteSize ≤ bytes then lo := mid else hi := mid
  let packet := render lo
  check (packet.length ≤ chars && packet.utf8ByteSize ≤ bytes) "frame above original cost"
  if lo < order.size then
    let next := render (lo+1)
    check (chars < next.length || bytes < next.utf8ByteSize) "affordable next block omitted"
  return (packet,lo)

private def measureBody (h : History) (db body : String) (topic : Json) : IO RequiredDelivery.Result := do
  let frozen ← IO.ofExcept (topic.getObjValAs? RequiredDelivery.Frozen "items")
  let mut reads := h.documents.flatMap fun doc => (recordedRows db doc).toOption.getD #[]
  for b in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
    reads := reads.push (← IO.ofExcept (b.getObjValAs? Read "read"))
  let shown := presented body h.documents reads
  let mut ranges := shown.ranges ++ (reads.filter (fun r => shown.coversBinding r.binding)).map (·.source)
  for spelling in sharedSpellings body do
    let key := Key.mk spelling.file spelling.number
    unless h.rows[key]?.any (·.code == spelling.code) do continue
    for o in h.origins.getD key #[] do
      let binding := o.binding
      if spelling.origins.contains (db,binding.owner,binding.work,o.occurrence) then
        let some id := h.outputs[binding.owner]? | throw (IO.userError "unknown printed output")
        ranges := ranges.push (Range.original id binding.first binding.limit)
  return RequiredDelivery.assess frozen (compactRanges ranges)

private def replayCell (current old : History) (s : DB.PageMap.Snapshot) (topic : Json) (cell : FilePath) : IO Json := do
  let result ← readJson (cell / "result.json")
  let body ← IO.FS.readFile (cell / "body.txt")
  check (result.getObjValD "topic" == topic.getObjValD "topic" &&
    result.getObjValD "sourceRoot" == toJson (s.head.root.map (·.checksum)) &&
    result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8)) "foreign packet or case"
  let mut windows := #[]
  for e in ← (cell / "reader/receipts").readDir do
    let p := e.path / "window-evidence.json"
    unless ← p.pathExists do continue
    let receipt ← readJson p
    let data := receipt.getObjValD "data"
    let pub := (← readJson (e.path / "published.json")).getObjValD "data"
    let stdout ← IO.ofExcept (pub.getObjValAs? String "output")
    let reply ← IO.ofExcept (Json.parse stdout)
    check (data.getObjValD "publications" == toJson #[s.head.root.map (·.checksum)] &&
      receipt.getObjValD "receipt" == toJson e.fileName && pub.getObjValD "sha256" == toJson (Sha256.hex stdout.toUTF8) &&
      (reply.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body) "foreign ranked windows"
    windows := windows.push (← IO.ofExcept (data.getObjValAs? (Array (String × Array Nat)) "numericalFocus"))
  let #[slots] := windows | throw (IO.userError "expected one published focus order")
  let before :: first :: later := body.splitOn Packet.wrapper | throw (IO.userError "missing first source frame")
  let [inside,rest] := first.splitOn Packet.footer | throw (IO.userError "unclosed source frame")
  let initial := Packet.wrapper++inside++Packet.footer
  let after := String.intercalate Packet.wrapper (rest::later)
  check (before++initial++after == body) "mismatched source frame"
  let [status,_] := before.splitOn "\nEND SOURCE CHECKS BY GRAPH\n" | throw (IO.userError "unclosed freshness section")
  let [_,checks] := status.splitOn "\nSOURCE CHECKS BY GRAPH\n"
    | throw (IO.userError "missing freshness section")
  let allowed := Std.HashSet.ofList ((checks.splitOn "\n").filterMap fun line => do
    guard (line.startsWith "  GRAPH " && line.endsWith ": unchanged")
    return ((line.drop 8).dropEnd 11).toString)
  check (!allowed.isEmpty) "no checked owners"
  let domain ← blocks current old slots allowed
  let mut arms := #[]
  let original ← measureBody current s.head.identity body topic
  let allRows := domain.flatMap (·.rows)
  check ((Std.HashSet.ofArray (allRows.map (·.key))).size == allRows.size) "duplicate window placement"
  let whole := (Delivery.Part.mk (orderFileRows allRows) "").render
  let ceiling ← measureBody current s.head.identity (before++whole++after) topic
  for (label,order) in [("vector",domain),("independentAndRemaining",interleave domain)] do
    let (frame,n) ← fit order initial.length initial.utf8ByteSize
    let candidate := before++frame++after
    check (candidate.length ≤ body.length && candidate.utf8ByteSize ≤ body.utf8ByteSize) "packet grew"
    let got ← measureBody current s.head.identity candidate topic
    arms := arms.push (Json.mkObj [("arm",toJson label),("windows",toJson n),("frameChars",toJson frame.length),
      ("bodySha256",toJson (Sha256.hex candidate.toUTF8)),("coverage",toJson got)])
  return Json.mkObj [("topic",topic.getObjValD "topic"),("sourceBodySha256",result.getObjValD "bodySha256"),
    ("question",result.getObjValD "promptSha256"),("original",toJson original),("originalFrameChars",toJson initial.length),
    ("allWindowRows",toJson allRows.size),("unbudgetedFrameChars",toJson whole.length),
    ("unbudgetedCoverage",toJson ceiling),
    ("originalFrameBytes",toJson initial.utf8ByteSize),("availableBlocks",toJson domain.size),
    ("historicalBlocks",toJson (domain.countP (·.historical))),("alternatives",toJson arms)]

private def replay (reference target workspace audit : FilePath) (cells : Array FilePath) : IO Json := do
  let r ← DB.PageMap.pin reference
  let t ← DB.PageMap.pin target
  let old ← loadHistory r workspace
  let current ← loadHistory t workspace
  let labels ← readJson audit
  check (old.sessions.toList.all (!current.sessions.contains ·) && !old.sessions.isEmpty && !current.sessions.isEmpty &&
    labels.getObjValD "accepted" == true && labels.getObjValD "head" == toJson t.head) "unmatched histories or freeze"
  let topics ← IO.ofExcept (labels.getObjValAs? (Array Json) "topics")
  check (topics.size == cells.size) "wrong number of first hooks"
  let measured ← (topics.zip cells).mapM (fun (topic,cell) => replayCell current old t topic cell)
  check ((← DB.PageMap.pin reference).head == r.head && (← DB.PageMap.pin target).head == t.head) "publication changed"
  return Json.mkObj [("reference",toJson r.head.root),("target",toJson t.head.root),("counterfactual",toJson true),("topics",toJson measured)]

end IndependentObservedRows

open IndependentObservedRows in
def main (args : List String) : IO Unit := do
  if let "replay" :: reference :: target :: workspace :: audit :: cells := args then
    IO.println (← replay (.mk reference) (.mk target) (.mk workspace) (.mk audit) (cells.toArray.map FilePath.mk)).compress
    return
  let [reference,target,workspace,audit] := args | throw (IO.userError "reference DB, target DB, workspace, frozen audit")
  IO.println (← run (.mk reference) (.mk target) (.mk workspace) (.mk audit)).compress

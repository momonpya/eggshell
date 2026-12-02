import Eggshell.ObservedFileRuns
import Eggshell.CanonicalSourceDelivery
import Eggshell.SynapseLive
import tools.SourceWindow
import tools.QueryLiterals
import tools.research.RegionSimilarity
import Eggshell.CanonicalSourceRecords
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

private def loadHistory (s : DB.PageMap.Snapshot) (workspace : FilePath) (includeGraph := true) : IO History := do
  let facts ← if includeGraph then do
    let some index ← Index.openShared? s | throw (IO.userError "missing checked graph")
    let facts ← Index.allFacts index.index
    Index.checkFacts s.head.identity .shared facts
    check (index.manifest.facts == facts.size) "incomplete graph"
    pure facts
  else pure #[]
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

/-- Pieces are kept byte-for-byte. A numbered row can be inserted immediately
before a checked SOURCE footer without changing the previous-number decoder. -/
private structure SourceSlot where
  file : Synapses.File
  allowed : Array Packet.ReadOrigin
  seen : Std.HashSet Key
  piece : Nat

private structure Layout where
  pieces : Array String
  slots : Array SourceSlot

private def splitPacket (body : String) : IO Layout := do
  let head :: frames := body.splitOn Packet.wrapper | throw (IO.userError "empty packet")
  let mut pieces := #[head]
  let mut slots := #[]
  for frame in frames do
    let [inside,rest] := frame.splitOn Packet.footer | throw (IO.userError "bad frame boundary")
    pieces := pieces.push Packet.wrapper
    let chunks := inside.splitOn "END SOURCE\n"
    check (chunks.getLast? == some "") "bad file ending"
    for chunk in chunks.dropLast do
      let rows := sharedSpellings (Packet.wrapper ++ chunk ++ "END SOURCE\n" ++ Packet.footer)
      let some first := rows[0]? | throw (IO.userError "undecodable source frame")
      check (rows.all fun r => r.file == first.file && r.origins == first.origins) "ambiguous shared origin"
      pieces := pieces.push chunk
      slots := slots.push ⟨first.file,first.origins,Std.HashSet.ofArray (rows.map (fun r => ⟨r.file,r.number⟩)),pieces.size⟩
      pieces := pieces.push "END SOURCE\n"
    pieces := pieces.push (Packet.footer ++ rest)
  check (String.join pieces.toList == body) "split changed original packet"
  return ⟨pieces,slots⟩

private structure Completion where
  tie : String
  complete : String
  visible : String
  missing : Array StoredRow
  piece : Nat

private def recordRows (h : History) : Array (Array StoredRow) := Id.run do
  let files := h.rows.toArray.foldl (fun m (k,v) =>
    m.insert k.file ((m.getD k.file #[]).push v)) ({} : Std.HashMap Synapses.File (Array StoredRow))
  let mut result := #[]
  for (_,rows) in files do
    for r in Records.prepare rows do
      result := result.push (r.indices.toArray.map (fun i => rows[i]))
  return result

private def available (h : History) (rs : Array (Array StoredRow)) (p : Layout) : Array Completion := Id.run do
  let allVisible := Std.HashSet.ofArray (p.slots.flatMap (·.seen.toArray))
  let mut out := #[]
  let mut known := ({} : Std.HashSet String)
  for rows in rs do
    let some start := rows[0]? | continue
    let observed := rows.filter (fun r => allVisible.contains r.key)
    let missing := rows.filter (fun r => !allVisible.contains r.key)
    if observed.isEmpty || missing.isEmpty then continue
    let some slot := p.slots.find? (fun s => s.file == start.key.file &&
      observed.any (fun r => s.seen.contains r.key) &&
      missing.all (fun r => (h.origins.getD r.key #[]).any fun o => s.allowed.contains (Packet.readOrigin o))) | continue
    let tie := (toJson (start.key.file, rows.map (·.key.line))).compress
    if known.contains tie then continue
    known := known.insert tie
    let text := fun (v : Array StoredRow) => "\n".intercalate (v.toList.map (·.code))
    unless (text observed).trimAscii.isEmpty || (text missing).trimAscii.isEmpty do
      out := out.push ⟨tie,text rows,text observed,missing,slot.piece⟩
  return out.qsort (fun a b => a.tie < b.tie)

private def supplement (p : Layout) (order : Array Completion) (room : Option Nat) : String × Nat × Nat := Id.run do
  let mut included := ({} : Std.HashSet Key)
  let mut insertions := ({} : Std.HashMap Nat (Array StoredRow))
  let mut chars := 0
  let mut choices := 0
  for r in order do
    let extra := r.missing.filter (fun v => !included.contains v.key)
    if extra.isEmpty then continue
    let added := (extra.map (fun v => (Packet.rowText v).length)).sum
    if room.any (chars+added > ·) then continue
    choices := choices+1
    chars := chars+added
    for row in extra do included := included.insert row.key
    insertions := insertions.insert r.piece ((insertions.getD r.piece #[]) ++ extra)
  let mut body := ""
  for (part,i) in p.pieces.zipIdx do
    if let some rows := insertions[i]? then
      for row in rows.qsort (fun a b => a.key.line < b.key.line) do body := body ++ Packet.rowText row
    body := body ++ part
  return (body,choices,included.size)

/-- After ranking, attribute each frozen missing interval to the successive
source domains. File-coordinate counts do not replace the native body verifier. -/
private def recordLoss (h : History) (rs : Array (Array StoredRow)) (body : String) (p : Layout)
    (offers : Array Completion) (topic : Json) (base : RequiredDelivery.Result) : IO Json := do
  let names := base.missing.toList.flatMap (·.toList)
  let mut shown := ({} : Std.HashSet Key)
  for r in sharedSpellings body do
    let k := Key.mk r.file r.number
    if h.rows[k]?.any (·.code == r.code) && (h.origins.getD k #[]).any (fun o => r.origins.contains (Packet.readOrigin o)) then
      shown := shown.insert k
  let every := Std.HashSet.ofArray (rs.flatMap (fun record => record.map (·.key)))
  let touched := Std.HashSet.ofArray ((rs.filter (fun g => g.any (fun r => shown.contains r.key))).flatMap (fun g => g.map (·.key)))
  let admitted := Std.HashSet.ofArray (offers.flatMap (fun o => o.missing.map (·.key)))
  let mut out := #[]
  let mut seen := ({} : Std.HashSet String)
  for b in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
    let n ← IO.ofExcept (b.getObjValAs? String "name")
    unless names.contains n do continue
    let f ← IO.ofExcept (b.getObjValAs? Synapses.File "file")
    let lo ← IO.ofExcept (b.getObjValAs? Nat "referenceFirst")
    let hi ← IO.ofExcept (b.getObjValAs? Nat "referenceLast")
    let id := (toJson (n,f,lo,hi)).compress
    if seen.contains id then continue
    seen := seen.insert id
    let keys := (Array.range (hi+1-lo)).map (fun i => Key.mk f (lo+i))
    let absent := keys.filter (fun k => !shown.contains k)
    let frameOrigin := fun (k : Key) => p.slots.any fun s => s.file == k.file &&
      (h.origins.getD k #[]).any (fun o => s.allowed.contains (Packet.readOrigin o))
    out := out.push (Json.mkObj [("item",toJson n),("file",toJson f),("range",toJson (lo,hi)),
      ("observedRows",toJson (keys.countP h.rows.contains)),("displayedSharedRows",toJson (keys.size-absent.size)),
      ("missingFromSharedFrame",toJson (absent.map (·.line))),
      ("missingRowsInsideAnyRecord",toJson ((absent.filter every.contains).map (·.line))),
      ("missingRowsInsideTouchedRecords",toJson ((absent.filter touched.contains).map (·.line))),
      ("missingRowsWithPrintedOrigin",toJson ((absent.filter frameOrigin).map (·.line))),
      ("missingRowsInsideOffers",toJson ((absent.filter admitted.contains).map (·.line)))])
  return toJson out

private def marginal (db workspace installation lease audit : FilePath) (cells : Array FilePath) : IO Json := do
  let s ← DB.PageMap.pin db
  let h ← loadHistory s workspace
  let rs := recordRows h
  let mut cases := #[]
  let mut terms := ({} : Std.HashSet String)
  let mut questions := #[]
  for cell in cells do
    let result ← readJson (cell / "result.json")
    let body ← IO.FS.readFile (cell / "body.txt")
    let query ← IO.FS.readFile ((cell.parent.get!).parent.get! / "questions" /
      (toString (← IO.ofExcept (result.getObjValAs? Nat "topic")) ++ ".txt"))
    check (result.getObjValD "sourceRoot" == toJson (s.head.root.map (·.checksum)) &&
      result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) &&
      result.getObjValD "promptSha256" == toJson (Sha256.hex query.toUTF8)) "foreign publication, query or first packet"
    let p ← splitPacket body
    let offers := available h rs p
    for o in offers do terms := (terms.insert o.complete).insert o.visible
    questions := questions.push query
    cases := cases.push (result,body,p,offers)
  let passage := fun (v : String) => (⟨0,v.length,v⟩ : RegionSimilarity.Passage)
  let scored ← RegionSimilarity.score installation lease ((terms.toArray.qsortOrd).map passage) questions
  let mut orders := #[]
  for ((_,_,_,offers),q) in cases.zip questions do
    let scores := ((scored.getObjValD "byQuery").getObjValD (Sha256.hex q.toUTF8)).getObjValD "scores"
    let val := fun v => IO.ofExcept (scores.getObjVal? (passage v).key >>= SearchProvider.number)
    let ranked ← offers.mapM fun o => do
      let full ← val o.complete
      let fragment ← val o.visible
      check (full.isFinite && fragment.isFinite) "nonfinite cosine"
      return (o,full,full-fragment)
    let sorted := fun (f : Completion × Float × Float → Float) =>
      (ranked.qsort (fun x y => if f x == f y then x.1.tie < y.1.tie else f x > f y)).map Prod.fst
    orders := orders.push (sorted (·.2.1),sorted (·.2.2))
  let labels ← readJson audit
  check (labels.getObjValD "accepted" == true && labels.getObjValD "head" == toJson s.head) "foreign freeze"
  let topics ← IO.ofExcept (labels.getObjValAs? (Array Json) "topics")
  check (topics.size == cases.size) "incomplete experiment"
  let mut outputs := #[]
  for (((result,body,p,offers),(full,gain)),topic) in (cases.zip orders).zip topics do
    check (result.getObjValD "topic" == topic.getObjValD "topic") "wrong topic order"
    let budget ← IO.ofExcept (result.getObjValAs? Nat "handoffChars")
    check (body.length ≤ budget) "invalid base budget"
    let room := budget-body.length
    let base ← measureBody h s.head.identity body topic
    let attribution ← recordLoss h rs body p offers topic base
    let mut arms := #[]
    for (name,sorted,cap) in [("all",offers,none),("full",full,some room),("gain",gain,some room)] do
      let (packet,choices,rows) := supplement p sorted cap
      check (cap.all (packet.length ≤ body.length+·)) "exceeded allowance"
      let measured ← measureBody h s.head.identity packet topic
      check (measured.missing.all base.missing.contains) "previously delivered original lost"
      arms := arms.push (Json.mkObj [("arm",toJson name),("acceptedRecords",toJson choices),("addedRows",toJson rows),
        ("addedChars",toJson (packet.length-body.length)),("packetSha256",toJson (Sha256.hex packet.toUTF8)),("coverage",toJson measured)])
    outputs := outputs.push (Json.mkObj [("topic",topic.getObjValD "topic"),("base",toJson base),
      ("baseSha256",result.getObjValD "bodySha256"),("querySha256",result.getObjValD "promptSha256"),
      ("budget",toJson budget),("room",toJson room),("offered",toJson offers.size),("attribution",attribution),("arms",toJson arms)])
  check ((← DB.PageMap.pin db).head == s.head) "publication changed"
  return Json.mkObj [("root",toJson s.head),("model",scored.getObjValD "model"),("contract",scored.getObjValD "contract"),
    ("passages",scored.getObjValD "regions"),("prepareMs",scored.getObjValD "prepareMs"),("cells",toJson outputs)]

private def packReads (body : String) : IO String := do
  let p ← splitPacket body
  let mut pieces := p.pieces
  for slot in p.slots do
    let index := slot.piece-1
    let some piece := pieces[index]? | throw (IO.userError "missing shared header")
    let first :: reads :: rest := piece.splitOn "\n" | throw (IO.userError "invalid shared header")
    if reads.startsWith ReadOrigins.groupMarker then continue
    let packed := ReadOrigins.compact reads
    check (ReadOrigins.unpack packed == reads) "provenance compression failed to round-trip"
    pieces := pieces.set! index ("\n".intercalate (first :: packed :: rest))
  return String.join pieces.toList

/-- Upper-bound diagnosis only. The selector never receives these labels. Insert
one verified alternative for each missing item into already authorized file frames. -/
private def labelledRoom (db workspace audit : FilePath) (cells : Array FilePath) : IO Json := do
  let s ← DB.PageMap.pin db
  let h ← loadHistory s workspace
  let labels ← readJson audit
  check (labels.getObjValD "accepted" == true && labels.getObjValD "head" == toJson s.head) "foreign freeze"
  let topics ← IO.ofExcept (labels.getObjValAs? (Array Json) "topics")
  check (topics.size == cells.size) "missing cell"
  let mut results := #[]
  for (topic,cell) in topics.zip cells do
    let result ← readJson (cell / "result.json")
    let body ← IO.FS.readFile (cell / "body.txt")
    check (topic.getObjValD "topic" == result.getObjValD "topic" && result.getObjValD "sourceRoot" ==
      toJson (s.head.root.map (·.checksum)) && result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8)) "unmatched packet"
    let layout ← splitPacket body
    let base ← measureBody h s.head.identity body topic
    let inputs ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings")
    let mut order := #[]
    let mut costs := #[]
    for item in base.missing do
      let mut best : Option (Nat × Array Completion) := none
      for b in inputs do
        unless item.contains (← IO.ofExcept (b.getObjValAs? String "name")) do continue
        let f ← IO.ofExcept (b.getObjValAs? Synapses.File "file")
        let lo ← IO.ofExcept (b.getObjValAs? Nat "referenceFirst")
        let hi ← IO.ofExcept (b.getObjValAs? Nat "referenceLast")
        let mut rows := #[]
        let mut valid := true
        for line in [lo:hi+1] do
          let k := Key.mk f line
          let origins := h.origins.getD k #[]
          let supports := fun (slot : SourceSlot) => slot.file == f &&
            origins.any (fun o => slot.allowed.contains (Packet.readOrigin o))
          if layout.slots.any (fun slot => slot.seen.contains k && supports slot) then continue
          let some saved := h.rows[k]? | valid := false; break
          let some dest := layout.slots.find? supports | valid := false; break
          rows := rows.push (⟨"","","",#[saved],dest.piece⟩ : Completion)
        unless valid do continue
        let (proposal,_,_) := supplement layout rows none
        let measure ← measureBody h s.head.identity proposal topic
        unless !measure.missing.contains item && measure.missing.all base.missing.contains do continue
        let n := proposal.length-body.length
        if best.all (fun prior => n < prior.1) then best := some (n,rows)
      if let some (n,rows) := best then
        order := order ++ rows
        costs := costs.push (Json.mkObj [("names",toJson item),("addedChars",toJson n)])
    let (proposal,_,added) := supplement layout order none
    let coverage ← measureBody h s.head.identity proposal topic
    let packed ← packReads proposal
    let packedCoverage ← measureBody h s.head.identity packed topic
    check (toJson packedCoverage == toJson coverage) "compact headers changed verified original coverage"
    let budget ← IO.ofExcept (result.getObjValAs? Nat "handoffChars")
    let room := budget-body.length
    results := results.push (Json.mkObj [("topic",topic.getObjValD "topic"),("bodySha256",result.getObjValD "bodySha256"),
      ("budget",toJson budget),("base",toJson base),("room",toJson room),("items",toJson costs),("addedRows",toJson added),
      ("addedChars",toJson (proposal.length-body.length)),("combinedChars",toJson proposal.length),("packedChars",toJson packed.length),("packedSha256",toJson (Sha256.hex packed.toUTF8)),
      ("fits",toJson (decide (proposal.length ≤ budget))),("result",toJson coverage),("proposalSha256",toJson (Sha256.hex proposal.toUTF8))])
  check ((← DB.PageMap.pin db).head == s.head) "publication changed"
  return Json.mkObj [("labelledDiagnostic",toJson true),("root",toJson s.head),("cells",toJson results)]

private structure CitedCompletion where
  completion : Completion
  citation : String

private def citedOffers (h : History) (records : Array (Array StoredRow)) (p : Layout)
    (edges : Array Support) : Array CitedCompletion := Id.run do
  let visible := Std.HashSet.ofArray (p.slots.flatMap (·.seen.toArray))
  let mut chosen : Std.HashMap String CitedCompletion := {}
  for rows in records do
    let some first := rows[0]? | continue
    let some last := rows.back? | continue
    let missing := rows.filter (fun r => !visible.contains r.key)
    if missing.isEmpty then continue
    let range : Range := ⟨.file first.key.file,first.key.line,last.key.line⟩
    let name := (toJson range).compress
    let text := "\n".intercalate (rows.toList.map (·.code))
    if text.trimAscii.isEmpty then continue
    for support in edges do
      unless support.source.contains range do continue
      let b := support.binding
      let origin := (b.database,b.owner,b.work,support.read.occurrence)
      let authorized := fun (row : StoredRow) =>
        (h.origins.getD row.key #[]).any (fun o => Packet.readOrigin o == origin &&
          b.first ≤ o.binding.first && o.binding.limit ≤ b.limit)
      unless missing.all authorized do continue
      let some slot := p.slots.find? (fun s => s.file == first.key.file && s.allowed.contains origin) | continue
      let citation := (toJson support.cited).compress
      let entry : CitedCompletion := ⟨⟨name,text,"",missing,slot.piece⟩,citation⟩
      if (chosen[name]?).all (fun previous => citation < previous.citation) then
        chosen := chosen.insert name entry
  return (chosen.toArray.map Prod.snd).qsort (fun a b => a.completion.tie < b.completion.tie)

private def sweepCitations (ranked : Array CitedCompletion) : Array Completion := Id.run do
  let mut queues : Std.HashMap String (Array Completion) := {}
  let mut order := #[]
  let mut rounds := 0
  for offer in ranked do
    unless queues.contains offer.citation do order := order.push offer.citation
    let queue := (queues.getD offer.citation #[]).push offer.completion
    rounds := max rounds queue.size
    queues := queues.insert offer.citation queue
  let mut result := #[]
  for round in [:rounds] do
    for citation in order do
      if let some entry := (queues.getD citation #[])[round]? then result := result.push entry
  return result

/-- Keep each sentence verbatim after trimming leading and trailing whitespace.
A dot inside a path, identifier, or version does not end a sentence. -/
private def sentences (question : String) : Array String := Id.run do
  let chars := question.toList.toArray
  let mut parts := #[]
  let mut start := 0
  for i in [:chars.size] do
    if ".!?。？！".contains chars[i]! && (chars[i+1]?).all Char.isWhitespace then
      let fragment := (String.ofList (chars.extract start (i+1)).toList).trimAscii.toString
      if !fragment.isEmpty && !parts.contains fragment then parts := parts.push fragment
      start := i+1
  let rest := (String.ofList (chars.extract start chars.size).toList).trimAscii.toString
  return if rest.isEmpty || parts.contains rest then parts else parts.push rest

private def rankedCompletions (offers : Array CitedCompletion) (scores : Json) :
    IO (Array (CitedCompletion × Float)) := do
  let values ← offers.mapM fun offer => do
    let text := offer.completion.complete
    let passage : RegionSimilarity.Passage := ⟨0,text.length,text⟩
    let v ← IO.ofExcept (scores.getObjVal? passage.key >>= SearchProvider.number)
    check v.isFinite "nonfinite cosine"
    return (offer,v)
  return values.qsort (fun (a,v) (b,w) =>
    if v == w then a.completion.tie < b.completion.tie else v > w)

private def sweepSentences (offers : Array CitedCompletion) (score : String → Json) (question : String) :
    IO (Array Completion) := do
  let lists ← (sentences question).mapM fun sentence => do
    let order ← rankedCompletions offers (score sentence)
    let distinctiveness := (order[0]?.map Prod.snd).getD 0.0 - (order[order.size/2]?.map Prod.snd).getD 0.0
    return (distinctiveness,sentence,order)
  let lists := lists.qsort (fun (a,s,_) (b,t,_) => if a == b then s < t else a > b)
  let mut out := #[]
  let mut used := ({} : Std.HashSet String)
  for i in [:offers.size] do
    for (_,_,ranked) in lists do
      let some (hit,_) := ranked[i]? | continue
      let c := hit.completion
      unless used.contains c.tie do
        used := used.insert c.tie
        out := out.push c
  return out

private def citedRerank (db workspace installation lease audit delta qs : FilePath) (cells : Array FilePath) : IO Json := do
  let s ← DB.PageMap.pin db
  let h ← loadHistory s workspace
  let edges ← IO.ofExcept ((← readJson delta).getObjValAs? (Array Support) "newSupports")
  check (!edges.isEmpty && edges.all (fun e => e.binding.database == s.head.identity && e.valid)) "foreign citation supports"
  let records := recordRows h
  let mut cases := #[]
  let mut terms := ({} : Std.HashSet String)
  let mut questions := #[]
  for cell in cells do
    let result ← readJson (cell / "result.json")
    let body ← IO.FS.readFile (cell / "body.txt")
    let number ← IO.ofExcept (result.getObjValAs? Nat "topic")
    let question ← IO.FS.readFile (qs / s!"{number}.txt")
    check (result.getObjValD "sourceRoot" == toJson (s.head.root.map (·.checksum)) &&
      result.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) &&
      result.getObjValD "promptSha256" == toJson (Sha256.hex question.toUTF8)) "unmatched input"
    let layout ← splitPacket body
    let offers := citedOffers h records layout edges
    for offer in offers do terms := terms.insert offer.completion.complete
    cases := cases.push (result,body,layout,offers)
    questions := questions.push question
  let passage := fun (v : String) => (⟨0,v.length,v⟩ : RegionSimilarity.Passage)
  let allQuestions := (questions ++ questions.flatMap sentences).toList.eraseDups.toArray
  let scored ← RegionSimilarity.score installation lease ((terms.toArray.qsortOrd).map passage) allQuestions
  let mut prepared : Array (Array CitedCompletion × Array Completion) := #[]
  for ((_,_,_,offers),q) in cases.zip questions do
    let score := fun text => ((scored.getObjValD "byQuery").getObjValD (Sha256.hex text.toUTF8)).getObjValD "scores"
    let baseline ← rankedCompletions offers (score q)
    let order ← sweepSentences offers score q
    prepared := prepared.push (baseline.map Prod.fst,order)
  let labels ← readJson audit
  check (labels.getObjValD "accepted" == true && labels.getObjValD "head" == toJson s.head) "invalid freeze"
  let topics ← IO.ofExcept (labels.getObjValAs? (Array Json) "topics")
  check (topics.size == cases.size) "incomplete comparison"
  let mut data := #[]
  for (((result,body,layout,offers),(ranked,sentenceOrder)),topic) in (cases.zip prepared).zip topics do
    check (result.getObjValD "topic" == topic.getObjValD "topic") "unexpected comparison order"
    let budget ← IO.ofExcept (result.getObjValAs? Nat "handoffChars")
    let packed ← packReads body
    let remaining := budget-packed.length
    let baseline ← measureBody h s.head.identity body topic
    let mut outcomes := #[]
    for (name,order,cap) in [("ceiling",offers.map (·.completion),none),
      ("cosine",ranked.map (·.completion),some remaining),("sentences",sentenceOrder,some remaining)] do
      let (body,records,rows) := supplement layout order cap
      let body ← packReads body
      let verified ← measureBody h s.head.identity body topic
      check (cap.all (fun _ => body.length ≤ budget) && verified.missing.all baseline.missing.contains)
        "added rows changed prior coverage or exceeded budget"
      outcomes := outcomes.push (Json.mkObj [("arm",toJson name),("records",toJson records),
        ("rows",toJson rows),("chars",toJson body.length),("coverage",toJson verified),
        ("sha256",toJson (Sha256.hex body.toUTF8))])
    data := data.push (Json.mkObj [("topic",topic.getObjValD "topic"),("before",toJson baseline),
      ("baseSha256",result.getObjValD "bodySha256"),("offers",toJson offers.size),
      ("heldRoomChars",toJson remaining),("outcomes",toJson outcomes)])
  check ((← DB.PageMap.pin db).head == s.head) "read-only comparison changed the project"
  return Json.mkObj [("localModel",scored.getObjValD "model"),("candidatePassages",scored.getObjValD "regions"),
    ("encoderPrepareMs",scored.getObjValD "prepareMs"),("sourceRoot",toJson (s.head.root.map (·.checksum))),("topics",toJson data)]

private def omittedLocations (body : String) : IO (Array Range) := do
  let panes := body.splitOn "\nEGGSHELL SOURCE LOCATIONS\n"
  if panes.length == 1 then return #[]
  let [_,pane] := panes | throw (IO.userError "ambiguous omitted source section")
  let [payload,_] := pane.splitOn "\nEND EGGSHELL SOURCE LOCATIONS\n" |
    throw (IO.userError "missing end of source locations")
  let fields := (payload.splitOn "\n").drop 1
  check (fields.length % 2 == 0) "invalid file / lines layout"
  let mut out := #[]
  for i in [:fields.length/2] do
    let header := fields[2*i]!.trimAscii.toString
    let [file,recorded] := header.splitOn " recorded-blake3=" |
      throw (IO.userError "invalid source fingerprint")
    let [hash,bytes] := recorded.splitOn " bytes=" | continue
    let some n := bytes.toNat? | throw (IO.userError "invalid source length")
    let image : Synapses.File := ⟨file,hash,n⟩
    check image.valid "invalid omitted source identity"
    let some raw := fields[2*i+1]!.trimAscii.toString.dropPrefix? "lines=" |
      throw (IO.userError "invalid source coordinates")
    for item in raw.toString.splitOn "," do
      let some (a,b) := parseBounds item | throw (IO.userError "invalid source interval")
      out := out.push ⟨.file image,a,b⟩
  return out

private def locatorOffers (h : History) (locations : Array Range) (records : Array (Array StoredRow))
    (p : Layout) : Array (Nat × Nat × Completion) := Id.run do
  let visible := Std.HashSet.ofArray (p.slots.flatMap (·.seen.toArray))
  let mut result := #[]
  let mut seen := ({} : Std.HashSet String)
  for rows in records do
    let some start := rows[0]? | continue
    let some last := rows.back? | continue
    let scope := Range.mk start.key.file start.key.line last.key.line
    let some activation := locations.findIdx? (fun location => (location.intersection? scope).isSome) | continue
    let missing := rows.filter (!visible.contains ·.key)
    if missing.isEmpty then continue
    let binds := fun origin => rows.all (fun r =>
      (h.origins.getD r.key #[]).any (fun o => Packet.readOrigin o == origin))
    let some dest := p.slots.find? (fun slot => slot.file == start.key.file && slot.allowed.any binds) | continue
    let key := (toJson scope).compress
    if seen.contains key then continue
    seen := seen.insert key
    let cost := (missing.map (fun row => (Packet.rowText row).length)).sum
    result := result.push (activation,cost,⟨key,"\n".intercalate (rows.toList.map (·.code)),"",missing,dest.piece⟩)
  return result

private def originalWords (text : String) : Std.HashSet String :=
  Std.HashSet.ofList ((text.toLower.splitToList (!Char.isAlpha ·)).filter (·.length ≥ 3))

private def locatorParagraphText (rows : Array StoredRow) : String :=
  "\n".intercalate (rows.toList.map (·.code))

/-- One-hop proposals are bound to the very same recorded occurrence as
their antecedent. The ranking does not use the frozen requirement names. -/
private def relatedParagraphs (h : History) (p : Layout) (ordered : Array Completion)
    (records : Array (Array StoredRow)) : IO (Array (Completion × Option Completion)) := do
  let visible := Std.HashSet.ofArray (p.slots.flatMap (·.seen.toArray))
  let slots := Std.HashMap.ofArray (p.slots.map (fun s => (s.piece,s)))
  let mut out := #[]
  for main in ordered do
    let options := QueryLiterals.query main.complete
    if options.isEmpty then
      out := out.push (main,none)
      continue
    let some slot := slots[main.piece]? | throw (IO.userError "unbound paragraph")
    let marks := originalWords main.complete
    let mainRange ← IO.ofExcept (Json.parse main.tie >>= fromJson? (α := Range))
    let shared := fun (origin : Packet.ReadOrigin) (row : StoredRow) =>
      (h.origins.getD row.key #[]).any (fun o => Packet.readOrigin o == origin)
    let common := slot.allowed.filter (fun origin => main.missing.all (shared origin))
    let mut closest : Option (Nat × Nat × Completion) := none
    for rows in records do
      let some first := rows[0]? | continue
      let some last := rows.back? | continue
      if first.key.file != slot.file then continue
      let scope := Range.mk first.key.file first.key.line last.key.line
      if (mainRange.intersection? scope).isSome then continue
      let body := locatorParagraphText rows
      unless (QueryLiterals.query body).any options.contains && (originalWords body).any marks.contains do continue
      unless common.any (fun origin => rows.all (shared origin)) do continue
      let missing := rows.filter (!visible.contains ·.key)
      if missing.isEmpty then continue
      let gap := if scope.first > mainRange.last then scope.first-mainRange.last else mainRange.first-scope.last
      let chars := (missing.map (fun r => (Packet.rowText r).length)).sum
      let key := (toJson scope).compress
      if closest.all (fun (d,c,old) => gap < d || (gap == d && (chars < c || (chars == c && key < old.tie)))) then
        closest := some (gap,chars,⟨key,body,"",missing,slot.piece⟩)
    out := out.push (main,closest.map (·.2.2))
  return out

private def combinedParagraphs (linked : Array (Completion × Option Completion)) : Array Completion := Id.run do
  let combined := linked.filterMap fun (primary,peer) => do
    let peer ← peer
    guard (primary.piece == peer.piece && primary.tie != peer.tie)
    let keys := Std.HashSet.ofArray (primary.missing.map (·.key))
    let missing := primary.missing ++ peer.missing.filter (!keys.contains ·.key)
    let cost := (missing.map (fun row => (Packet.rowText row).length)).sum
    return (cost,{primary with missing})
  let sorted := combined.qsort (fun (a,x) (b,y) => a < b || (a == b && x.tie < y.tie))
  return sorted.map Prod.snd ++ linked.map Prod.fst

private def locationReplay (db workspace audit : FilePath) (cells : Array FilePath) : IO Json := do
  let source ← DB.PageMap.pin db
  let history ← loadHistory source workspace false
  let records := recordRows history
  let cases ← cells.mapM fun cell => do
    let data ← readJson (cell / "result.json")
    let body ← IO.FS.readFile (cell / "body.txt")
    check (data.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum)) &&
      data.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8)) "wrong input packet"
    let layout ← splitPacket body
    let locations ← omittedLocations body
    let proposals := locatorOffers history locations records layout
    let printOrder := proposals.qsort (fun (a,c,x) (b,d,y) =>
      a < b || (a == b && (c < d || (c == d && x.tie < y.tie))))
    let shortest := proposals.qsort (fun (a,c,x) (b,d,y) =>
      c < d || (c == d && (a < b || (a == b && x.tie < y.tie))))
    let linked ← relatedParagraphs history layout (shortest.map (·.2.2)) records
    return (data,body,layout,locations,printOrder,shortest,linked)
  let frozen ← readJson audit
  check (frozen.getObjValD "accepted" == true && frozen.getObjValD "head" == toJson source.head)
    "wrong evidence freeze"
  let topics ← IO.ofExcept (frozen.getObjValAs? (Array Json) "topics")
  check (topics.size == cases.size) "missing input question"
  let observed ← (cases.zip topics).mapM fun ((data,base,layout,locations,ordered,shortest,linked),topic) => do
    check (data.getObjValD "topic" == topic.getObjValD "topic") "different question"
    let budget ← IO.ofExcept (data.getObjValAs? Nat "handoffChars")
    let ordinary ← measureBody history source.head.identity base topic
    let packed ← packReads base
    let free := budget-packed.length
    let selected := fun (xs : Array (Nat × Nat × Completion)) => xs.map (·.2.2)
    let mut outcomes := #[]
    let interleaved := linked.flatMap (fun (main,companion) => #[main] ++ companion.toArray)
    for (name,order,cap) in [("all",selected ordered,none),("printed",selected ordered,some free),
      ("shortest",selected shortest,some free),("withCompanion",interleaved,some free),
      ("wholePairs",combinedParagraphs linked,some free)] do
      let (body,records,rows) := supplement layout order cap
      let body ← packReads body
      let actual ← measureBody history source.head.identity body topic
      check (cap.all (fun _ => body.length ≤ budget) && actual.missing.all ordinary.missing.contains)
        "prior evidence changed or packet exceeded original allowance"
      outcomes := outcomes.push (Json.mkObj [("arm",toJson name),("addedRecords",toJson records),("addedRows",toJson rows),
        ("chars",toJson body.length),("sha256",toJson (Sha256.hex body.toUTF8)),("coverage",toJson actual)])
    return Json.mkObj [("topic",topic.getObjValD "topic"),("bodySha256",data.getObjValD "bodySha256"),
      ("locations",toJson locations.size),("proposals",toJson ordered.size),
      ("reversibleHeaderSavings",toJson (base.length-packed.length)),("remainingChars",toJson free),
      ("baseline",toJson ordinary),("arms",toJson outcomes)]
  check ((← DB.PageMap.pin db).head == source.head) "read-only comparison changed source"
  return Json.mkObj [("sourceRoot",toJson (source.head.root.map (·.checksum))),("topics",toJson observed)]

end IndependentObservedRows

open IndependentObservedRows in
def main (args : List String) : IO Unit := do
  if let "locations" :: db :: workspace :: audit :: cells := args then
    IO.println (← locationReplay (.mk db) (.mk workspace) (.mk audit) (cells.toArray.map FilePath.mk)).pretty
    return
  if let "cited-rerank" :: db :: workspace :: install :: lease :: audit :: delta :: qs :: cells := args then
    IO.println (← citedRerank (.mk db) (.mk workspace) (.mk install) (.mk lease) (.mk audit) (.mk delta) (.mk qs) (cells.toArray.map FilePath.mk)).pretty
    return
  if let "labelled-room" :: db :: workspace :: audit :: cells := args then
    IO.println (← labelledRoom (.mk db) (.mk workspace) (.mk audit) (cells.toArray.map FilePath.mk)).compress
    return
  if let "marginal" :: db :: workspace :: installation :: lease :: audit :: cells := args then
    IO.println (← marginal (.mk db) (.mk workspace) (.mk installation) (.mk lease) (.mk audit) (cells.toArray.map FilePath.mk)).compress
    return
  if let "replay" :: reference :: target :: workspace :: audit :: cells := args then
    IO.println (← replay (.mk reference) (.mk target) (.mk workspace) (.mk audit) (cells.toArray.map FilePath.mk)).compress
    return
  let [reference,target,workspace,audit] := args | throw (IO.userError "reference DB, target DB, workspace, frozen audit")
  IO.println (← run (.mk reference) (.mk target) (.mk workspace) (.mk audit)).compress

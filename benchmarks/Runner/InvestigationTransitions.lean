import Eggshell.Retrieval.Synapses.SynapseLive
import benchmarks.Runner.RawPacketFit
import benchmarks.Runner.RegionSimilarity
import benchmarks.Runner.RepeatedSourceRuns
import benchmarks.Runner.StudyAccounting

namespace Eggshell.Research.InvestigationTransitions
open Lean System DB Synapses Extraction

private abbrev Row := String × Nat
private abbrev Rows := Std.HashSet Row

private structure Call where
  id : String
  owner : String
  work : String
  start : Nat
  finish : Nat
  chars : Nat
  rows : Array Row
  producers : Array String
  deriving FromJson, ToJson, Inhabited

private structure Trace where
  root : String
  session : String
  inquiry : String
  journalTools : Nat
  skippedSourceOwners : Nat
  otherFinished : Array (Nat × Array Row) := #[]
  calls : Array Call
  deriving FromJson, ToJson

private def check (value : Bool) (message : String) : IO Unit :=
  unless value do throw (IO.userError message)

private def loadJson (file : FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile file))

/-- The host stream orders events even when invocations overlap. Capture no
arguments or output from a start; its identity is used only to join receipts. -/
private def times (file : FilePath) (session turn : String) :
    IO (Std.HashMap String (Nat × Nat) × Array (String × Nat)) := do
  let stream ← IO.FS.Handle.mk file .read
  let mut starts : Std.HashMap String Nat := {}
  let mut finished := {}
  let mut postHooks := #[]
  let mut seq := 0
  repeat
    let line ← stream.getLine
    if line.isEmpty then break
    seq := seq+1
    let row ← IO.ofExcept (Json.parse line)
    let msg := row.getObjValD "message"
    let p := msg.getObjValD "params"
    unless row.getObjValD "direction" == toJson "server" && p.getObjValD "threadId" == toJson session &&
        p.getObjValD "turnId" == toJson turn do continue
    let run := p.getObjValD "run"
    if msg.getObjValD "method" == toJson "hook/completed" && run.getObjValD "eventName" == toJson "postToolUse" then
      postHooks := postHooks.push (← IO.ofExcept (run.getObjValAs? String "id"),seq)
    let item := p.getObjValD "item"
    unless item.getObjValD "type" == toJson "commandExecution" do continue
    let id ← IO.ofExcept (item.getObjValAs? String "id")
    if msg.getObjValD "method" == toJson "item/started" then
      check (!starts.contains id) "duplicate command start"
      starts := starts.insert id seq
    if msg.getObjValD "method" == toJson "item/completed" then
      let some t := starts[id]? | throw (IO.userError "completion without a start")
      check (!finished.contains id && t < seq) "ambiguous command lifetime"
      finished := finished.insert id (t,seq)
  check (starts.size == finished.size && !starts.isEmpty) "incomplete terminal commands"
  return (finished,postHooks)

def exportTrace (trial workspace : FilePath) (withEdges : Bool) : IO Json := do
  let snapshot ← PageMap.pin (trial / "work.egg")
  let some root := snapshot.head.root | throw (IO.userError "empty source")
  let exchange := trial / "seed-run" / "exchange.jsonl"
  let #[(session,turn)] ← StudyAccounting.discover exchange | throw (IO.userError "ambiguous turn")
  let (order,postHooks) ← times exchange session turn
  let some journal ← Journal.open? snapshot | throw (IO.userError "missing per-publication journal")
  let events ← Journal.turnEntries journal ⟨session,turn⟩
  let mut inbound : Std.HashMap Occurrence (Std.HashSet String) := {}
  if withEdges then
    let replay ← Journal.replay snapshot events ((← IO.monoMsNow)+120000)
    check (replay.pending == 0) "pending historical observation"
    for fact in replay.consumed do
      let .consumed e := fact | throw (IO.userError "unexpected replayed relation")
      discard <| IO.ofExcept e.checked
      if e.producer.session == session && e.producer.turn == turn then
        inbound := inbound.insert e.consumer ((inbound.getD e.consumer {}).insert e.producer.useId)
  let records ← Provenance.records snapshot
  let reader ← Persistence.Store.NodeReader.new snapshot
  let mut calls := #[]
  let mut docs := #[]
  let mut journalTools := 0
  let mut other := #[]
  let inquiry ← IO.FS.readFile (trial / "questions" / "0.txt")
  let mut checkedStarts : Std.HashSet String := {}
  for event in events do
    if let .start occ _ query _ := event.payload then
      check (!checkedStarts.contains occ.useId && query == Sha256.hex inquiry.toUTF8) "foreign inquiry or repeated start"
      checkedStarts := checkedStarts.insert occ.useId
    let .finish occ name input output _ := event.payload | continue
    journalTools := journalTools+1
    let #[record] := records.filter (·.origin.occurrence == occ) | throw (IO.userError "missing original record")
    let doc ← Provenance.checkedDocument reader record.origin
    let work := name ++ "\n" ++ input
    check (doc.native && doc.workText == some work && doc.source == some output) "Work or raw response differs"
    docs := docs.push doc
    let some (a,b) := order[occ.useId]? | do
      let #[( _,seq)] := postHooks.filter (fun h => h.1.endsWith (":" ++ occ.useId))
        | throw (IO.userError "unmatched auxiliary tool response")
      other := other.push (seq,doc.owner)
      continue
    let producers := inbound.getD occ {}
    let identity := ObservationContext.originalSubject doc.work output
    let spans := if output.isEmpty then #[] else #[Range.original identity 0 output.length]
    let body ← IO.ofExcept (RawPacketFit.renderOriginals #[doc] {(doc.owner,spans)})
    unless output.isEmpty do
      check ((presented body #[doc] #[]).coversBinding ⟨"",doc.owner,doc.work,0,output.length⟩) "incomplete original frame"
    calls := calls.push (⟨occ.useId,doc.owner,work,a,b,body.length,#[],producers.toArray.qsort (· < ·)⟩ : Call)
  check (calls.size == order.size && checkedStarts.size == journalTools) "host and journal cases differ"
  let (runs,skipped) ← RepeatedSourceRuns.runs snapshot.head.identity docs none workspace
  let mut rows : Std.HashMap String Rows := {}
  let mut files : Std.HashMap File String := {}
  for run in runs do
    for r in run do
      let file := r.key.file
      let key := match files[file]? with
        | some value => value
        | none => Sha256.hex (toJson file).compress.toUTF8
      files := files.insert file key
      rows := rows.insert r.owner ((rows.getD r.owner {}).insert (key,r.key.line))
  let ordered := fun (a b : Row) => if a.1 == b.1 then decide (a.2 < b.2) else decide (a.1 < b.1)
  calls := calls.map fun c => {c with rows := (rows.getD c.owner {}).toArray.qsort ordered}
  check ((← PageMap.pin (trial / "work.egg")).head == snapshot.head) "publication changed during export"
  let aux := other.map fun (t,o) => (t,(rows.getD o {}).toArray.qsort ordered)
  return toJson (⟨root.checksum,session,inquiry,journalTools,skipped,aux,calls.qsort (fun a b => a.start < b.start)⟩ : Trace)

/-- Only completed earlier invocations can shape the question at a cut. -/
private def previous (calls : Array Call) (cut : Nat) := calls.filter (fun call => call.finish < cut)

private def prefixQuestion (inquiry : String) (past : Array Call) : String :=
  match (past.qsort (fun a b => a.finish > b.finish))[0]? with
  | none => inquiry
  | some last => inquiry ++ "\n\n" ++ last.work

private theorem future_invisible (history : Array Call) (future : Call) (cut : Nat)
    (afterCut : cut ≤ future.finish) (inquiry : String) :
    prefixQuestion inquiry (previous (history.push future) cut) = prefixQuestion inquiry (previous history cut) := by
  simp [previous,Nat.not_lt.mpr afterCut]

private def prompts (trace : Trace) : Array String :=
  trace.calls.map fun c => prefixQuestion trace.inquiry (previous trace.calls c.start)

private def sourcePassages (trace : Trace) : Array RegionSimilarity.Passage :=
  trace.calls.map fun call => ⟨call.start,call.finish,call.work⟩

private def loadTrace (path : FilePath) : IO Trace := do IO.ofExcept (fromJson? (← loadJson path))

def score (installation lease reference : FilePath) (target : Option FilePath) (qs : Array FilePath) : IO Json := do
  let ref ← loadTrace reference
  let mut queries := #[]
  if let some file := target then
    let held ← loadTrace file
    check (ref.root != held.root && ref.session != held.session && ref.inquiry == held.inquiry) "invalid holdout"
    queries := prompts held
  for q in qs do queries := queries.push (← IO.FS.readFile q)
  let scores ← RegionSimilarity.score installation lease (sourcePassages ref) queries
  return scores.setObjVal! "sourceRoot" (toJson ref.root)

private def orders (reference : Trace) (scores : Json) (query : String) : IO (Array (String × Array Call)) := do
  check (scores.getObjValD "sourceRoot" == toJson reference.root &&
    scores.getObjValD "contract" == toJson SearchProvider.encoderContract) "foreign ranking"
  let values := ((scores.getObjValD "byQuery").getObjValD (Sha256.hex query.toUTF8)).getObjValD "scores"
  let rated ← (reference.calls.zip (sourcePassages reference)).mapM fun (c,r) => do
    let v ← IO.ofExcept (values.getObjVal? r.key >>= SearchProvider.number)
    check v.isFinite "invalid score"
    return (c,v)
  let direct := (rated.qsort (fun a b => if a.2 == b.2 then a.1.start < b.1.start else a.2 > b.2)).map (·.1)
  let successors := fun (consume : Bool) => direct.filterMap fun c =>
    reference.calls.find? (fun next => c.finish < next.start && (!consume || next.producers.contains c.id))
  return #[("direct",direct),("next",successors false ++ direct),("consumed",successors true ++ direct)]

private def pack (ordered : Array Call) : Array Call := Id.run do
  let mut seen : Std.HashSet String := {}
  let mut spent := 0
  let mut selected := #[]
  for c in ordered do
    if seen.contains c.owner then continue
    seen := seen.insert c.owner
    if spent+c.chars ≤ 120000 then
      selected := selected.push c
      spent := spent+c.chars
  return selected

private def linesOf (calls : Array Call) : Rows :=
  calls.foldl (fun set c => c.rows.foldl (fun s key => s.insert key) set) {}

def replay (reference target scoreFile : FilePath) : IO Json := do
  let ref ← loadTrace reference
  let held ← loadTrace target
  check (ref.session != held.session && ref.root != held.root && ref.inquiry == held.inquiry) "invalid test split"
  let scores ← loadJson scoreFile
  let available := linesOf ref.calls
  let mut cases := #[]
  for next in held.calls do
    let past := previous held.calls next.start
    let q := prefixQuestion held.inquiry past
    let arms ← orders ref scores q
    -- The question and rankings are fixed before opening the future read.
    let seen := held.otherFinished.foldl (fun seen (t,rs) => if t < next.start then rs.foldl (fun s r => s.insert r) seen
      else seen) (linesOf past)
    let novel := next.rows.filter (!seen.contains ·)
    let eligible := novel.filter available.contains
    let mut results := Json.mkObj []
    for (name,order) in arms do
      let chosen := pack order
      let rows := linesOf chosen
      results := results.setObjVal! name (Json.mkObj [("delivered",toJson (eligible.countP rows.contains)),
        ("owners",toJson (chosen.map (·.owner))),("chars",toJson (chosen.map (·.chars)).sum)])
    cases := cases.push (Json.mkObj [("start",toJson next.start),("id",toJson next.id),
      ("prior",toJson past.size),("questionSha256",toJson (Sha256.hex q.toUTF8)),("rows",toJson next.rows.size),
      ("novel",toJson novel.size),("eligible",toJson eligible.size),("arms",results)])
  return Json.mkObj [("reference",toJson ref.root),("target",toJson held.root),
    ("referenceCommands",toJson ref.calls.size),("journalTools",toJson held.journalTools),
    ("unlocatedSourceOwners",toJson held.skippedSourceOwners),("cases",toJson cases)]

def initial (trace scores : FilePath) (root : String) (q : String) (docs : Array Document)
    (reads : Array Read) (frozen : RequiredDelivery.Frozen) : IO Json := do
  let history ← loadTrace trace
  check (history.root == root) "foreign original source"
  let arms ← orders history (← loadJson scores) q
  let mut report := Json.mkObj []
  for (arm,order) in arms do
    let chosen := pack order
    let mut ranges := {}
    for c in chosen do
      let some doc := docs.find? (·.owner == c.owner) | throw (IO.userError "absent owner")
      let some raw := doc.source | throw (IO.userError "missing original")
      let id := ObservationContext.originalSubject doc.work raw
      ranges := ranges.insert c.owner (if raw.isEmpty then #[] else #[Range.original id 0 raw.length])
    let body ← IO.ofExcept (RawPacketFit.renderOriginals docs ranges)
    check (body.length == (chosen.map (·.chars)).sum && body.length ≤ 120000) "packet cost mismatch"
    let shown := presented body docs reads
    let delivered := shown.ranges ++ (reads.filter (fun r => shown.coversBinding r.binding)).map (·.source)
    report := report.setObjVal! arm (Json.mkObj [("chars",toJson body.length),("sha256",toJson (Sha256.hex body.toUTF8)),
      ("owners",toJson (chosen.map (·.owner))),("coverage",toJson (RequiredDelivery.assess frozen delivered))])
  return report

end Eggshell.Research.InvestigationTransitions

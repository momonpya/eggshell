import Eggshell.Retrieval.Handoff
import benchmarks.Runner.RequiredDelivery

namespace Eggshell.Research.ConsumerResultPassages
open Lean DB Synapses Extraction

abbrev Words := Std.HashSet (WitnessKind × String)

private instance : Inhabited TextLine := ⟨⟨"",0,0⟩⟩

private structure Packet where
  owner : String
  spans : Array Range
  text : String
  facts : Nat

private def passages (words : Words) (text : String) (offsets : Array Nat) (original : Original) :
    Array Range := Id.run do
  let lines := textLines text
  let mut i := 0
  let mut selected := #[]
  while i < lines.size do
    let start := i
    while i < lines.size && !lines[i]!.text.trimAscii.isEmpty && !outputElision lines[i]!.text do
      i := i+1
    if start == i then
      i := i+1
      continue
    let lo := lines[start]!.first
    let hi := lines[i-1]!.limit
    for n in [start:i] do
      let row := lines[n]!
      for term in termOccurrences row.text do
        unless words.contains (term.kind,term.text) do continue
        let (a,b) := if hi-lo ≤ 2048 then (lo,hi) else if row.limit-row.first ≤ 2048 then
          (row.first,row.limit) else (row.first+term.first,row.first+term.limit)
        if let some f := offsets[a]? then
          if let some l := offsets[b]? then
            if f < l && l ≤ original.chars then selected := selected.push (Range.original original f l)
        if row.limit-row.first ≤ 2048 then break
  return selected

private def packet? (reader : Index.Reader) (doc : Document) : IO (Option Packet) := do
  if !doc.native || doc.occurrences.isEmpty then return none
  let some prepared := ObservationContext.prepare? doc | return none
  let mut terms : Words := {}
  let mut facts := 0
  for occurrence in doc.occurrences do
    let found ← reader.lookup (.consumer occurrence) 65536 ((← IO.monoMsNow)+30000)
    unless found.complete do throw (IO.userError "incomplete publication lookup")
    for checked in found.checked do
      let .consumed edge := checked.fact | throw (IO.userError "unexpected inbound relation")
      unless edge.consumer == occurrence do throw (IO.userError "edge belongs to another occurrence")
      terms := terms.insert (edge.kind,edge.term)
      facts := facts+1
  if terms.isEmpty then return none
  let mut ranges := #[]
  if let some json := prepared.json then
    for leaf in json.leaves do
      let scalar := leaf.scalar
      if terms.contains (.value,scalar.literal) then
        ranges := ranges.push (Range.original prepared.identity scalar.first scalar.limit)
      if let some value := scalar.text then
        ranges := ranges ++ passages terms value scalar.offsets prepared.identity
  else
    ranges := passages terms prepared.view.text prepared.view.offsets prepared.identity
  let spans := compactRanges ranges
  if spans.isEmpty then return none
  let mut fragments : Array String := #[]
  for span in spans do
    let first := span.first-1
    let fragment : Plugin.DeliveryFragment :=
      { first, original := String.ofList (prepared.rawChars.extract first span.last).toList }
    fragments := fragments.push (fragment.render true)
  let text := "\nWORK GRAPH " ++ doc.owner ++ "\n  GROUNDED OUTCOME\n" ++
    "\n".intercalate fragments.toList ++ "\n  TRACE\n"
  return some ⟨doc.owner,spans,text,facts⟩

private def measure (packets : Array Packet) (docs : Array Document) (reads : Array Read)
    (actual : Array Range) (frozen : RequiredDelivery.Frozen) : IO Json := do
  let body := String.join (packets.map (·.text)).toList
  let shown := presented body docs reads
  let mut spanCount := 0
  for p in packets do
    for span in p.spans do
      let .original id := span.subject | throw (IO.userError "expected original")
      unless shown.coversBinding ⟨"",p.owner,id.work,span.first-1,span.last⟩ do
        throw (IO.userError "rendered fragment failed original-byte verification")
      spanCount := spanCount+1
  let ranges := shown.ranges ++ (reads.filter (fun row => shown.coversBinding row.binding)).map (·.source)
  return Json.mkObj [("owners",toJson packets.size),("spans",toJson spanCount),("bytes",toJson body.utf8ByteSize),
    ("chars",toJson body.length),("inboundFacts",toJson ((packets.map (·.facts)).sum)),
    ("sha256",toJson (Sha256.hex body.toUTF8)),("standalone",toJson (RequiredDelivery.assess frozen ranges)),
    ("includingActual",toJson (RequiredDelivery.assess frozen (actual ++ ranges)))]

def audit (db : PageMap.Snapshot) (docs : Array Document) (reads : Array Read)
    (actual : Array Range) (frozen : RequiredDelivery.Frozen) (windows : Json) : IO Json := do
  unless windows.getObjValD "publications" == toJson #[db.head.root.map (·.checksum)] do
    throw (IO.userError "foreign window receipt")
  let slots ← IO.ofExcept (windows.getObjValAs? (Array (String × Array Nat)) "renderer")
  let nominated := Std.HashSet.ofArray ((slots.filter (!·.2.isEmpty)).map (·.1))
  let some reader ← Index.openShared? db | throw (IO.userError "missing checked graph")
  let packets := (← docs.mapM (packet? reader)).filterMap id
  return Json.mkObj [("nominatedOwners",toJson nominated.size),
    ("nominated",← measure (packets.filter (fun p => nominated.contains p.owner)) docs reads actual frozen),
    ("allStored",← measure packets docs reads actual frozen)]

end Eggshell.Research.ConsumerResultPassages

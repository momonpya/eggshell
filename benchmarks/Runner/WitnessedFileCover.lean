import benchmarks.Runner.RepeatedSourceRuns
import benchmarks.Runner.RawPacketFit
import benchmarks.Runner.RegionSimilarity

namespace Eggshell.Research.WitnessedFileCover
open Lean System Synapses Extraction CanonicalSource

/-- One suffix of consecutive lines in a single observed response. -/
private structure Suffix where
  owner : String
  endLine : Nat
  raw : Range
  runId : Nat
  rowIndex : Nat

private def preferred (a b : Suffix) : Bool :=
  let left := a.raw.last-a.raw.first
  let right := b.raw.last-b.raw.first
  if a.endLine != b.endLine then a.endLine > b.endLine
  else if left != right then left < right
  else if a.owner != b.owner then a.owner < b.owner
  else a.raw.first < b.raw.first

private structure Page where
  works : Std.HashSet String := {}
  starts : Std.HashMap Nat Suffix := {}
  readers : Std.HashMap Nat (Std.HashSet String) := {}
  score : Std.HashMap Nat Nat := {}
  deriving Inhabited

private def rankedWindows (docs : Array Document) (receipt : Json) :
    IO (Std.HashMap String (Array (Nat × Nat × Nat))) := do
  let slots ← IO.ofExcept (receipt.getObjValAs? (Array (String × Array Nat)) "renderer")
  let mut result := {}
  for ((owner,indices),rank) in slots.toList.zipIdx do
    let some doc := docs.find? (fun doc => doc.owner == owner) | throw (IO.userError "window owner missing")
    let size := (doc.source.getD "").length
    let lead := (doc.workText.getD "").length+1
    let spans := indices.toList.zipIdx.filterMap fun (index,position) => do
      let fragment ← SourceWindow.project size lead index
      return (fragment.first,fragment.last,(rank+1)*(position+1))
    result := result.insert owner spans.toArray
  return result

private structure Region where
  first : Nat
  last : Nat
  readers : Std.HashSet String
  rank : Option Nat

private def regions (page : Page) : Array Region := Id.run do
  let mut result := #[]
  for (n,readers) in page.readers.toArray.qsort (fun a b => a.1 < b.1) do
    let rank := page.score[n]?
    if let some prior := result.back? then
      if prior.last+1 == n && prior.readers == readers then
        result := result.pop.push {prior with last := n, rank := match prior.rank,rank with
          | some a,some b => some (min a b)
          | a,b => a <|> b}
        continue
    result := result.push (⟨n,n,readers,rank⟩ : Region)
  return result.qsort fun a b =>
    match a.rank,b.rank with
    | some _,none => true
    | none,some _ => false
    | _,_ => if a.rank != b.rank then a.rank.getD 0 < b.rank.getD 0
      else if a.readers.size != b.readers.size then a.readers.size > b.readers.size else a.first < b.first

private def clip (region : Region) (page : Page) (runs : Array (Array RepeatedSourceRuns.Row)) :
    Except String (Std.HashMap String (Array Range)) := do
  let mut selected := {}
  let mut n := region.first
  while n ≤ region.last do
    let some hit := page.starts[n]? | throw "missing observed line"
    let last := min hit.endLine region.last
    let some row := runs[hit.runId]? >>= (·[hit.rowIndex+(last-n)]?) | throw "missing final original line"
    let #[ending] := row.sources | throw "ambiguous original line"
    unless row.key.line == last && row.owner == hit.owner && ending.subject == hit.raw.subject &&
        hit.raw.first ≤ ending.last && ending.last ≤ hit.raw.last do throw "line interval left its original"
    selected := selected.insert hit.owner ((selected.getD hit.owner #[]).push {hit.raw with last := ending.last})
    n := last+1
  return selected

private def scoredPacket (body : String) (docs : Array Document) (reads : Array Read) (expected : Array (String × Range))
    (actual : Array Range) (frozen : RequiredDelivery.Frozen) : IO Json := do
  let shown := presented body docs reads
  for (owner,r) in expected do
    let .original id := r.subject | throw (IO.userError "foreign source")
    unless shown.coversBinding ⟨"",owner,id.work,r.first-1,r.last⟩ do throw (IO.userError "original-byte replay differs")
  let spans := shown.ranges ++ (reads.filter (fun r => shown.coversBinding r.binding)).map (·.source)
  return Json.mkObj [("chars",toJson body.length),("bytes",toJson body.utf8ByteSize),
    ("bodySha256",toJson (Sha256.hex body.toUTF8)),("standalone",toJson (RequiredDelivery.assess frozen spans)),
    ("includingActual",toJson (RequiredDelivery.assess frozen (actual ++ spans)))]

private abbrev RegionPacket := String × Nat × Array (String × Range)

/-- A frozen alternative can cross several acquisition boundaries. Assemble
the complete native interval before counting it. All masks here are diagnostic. -/
private def crossBoundaryFit (packets : Array RegionPacket) (docs : Array Document) (reads : Array Read)
    (frozen : RequiredDelivery.Frozen) : IO Json := do
  let spans := packets.map fun packet => compactRanges (packet.2.2.map (·.2))
  let mut plans : Std.HashSet Nat := {0}
  for unit in frozen.units do
    let mut options : Std.HashSet Nat := {}
    for target in unit.alternatives do
      let .original _ := target.subject | continue
      let mut mask := 0
      let mut evidence := #[]
      for (rs,i) in spans.toList.zipIdx do
        let hits := rs.filter fun r => r.subject == target.subject && r.first ≤ target.last && target.first ≤ r.last
        if !hits.isEmpty then
          mask := mask ||| (1 <<< i)
          evidence := evidence ++ hits
      if covered target (compactRanges evidence) then options := options.insert mask
    if options.isEmpty then return Json.null
    let mut next := {}
    for prior in plans do
      for mask in options do next := next.insert (prior ||| mask)
    plans := next
  let chosen := fun (mask : Nat) => packets.toList.zipIdx.filterMap fun (pkt,i) =>
    if mask &&& (1 <<< i) != 0 then some pkt else none
  let mut best : Option (Nat × Nat) := none
  for mask in plans do
    let cost := ((chosen mask).map (·.2.1)).sum
    if best.all (fun (old,m) => cost < old || (cost == old && mask < m)) then best := some (cost,mask)
  let some (cost,mask) := best | return Json.null
  let pieces := (chosen mask).toArray
  let body := String.join (pieces.map (·.1)).toList
  unless body.length == cost do throw (IO.userError "region union cost mismatch")
  let checked ← scoredPacket body docs reads (pieces.flatMap (·.2.2)) #[] frozen
  unless (checked.getObjValD "standalone").getObjValD "delivered" == toJson frozen.units.size do
    throw (IO.userError "region union failed independent original-byte verification")
  return checked.setObjVal! "regionCount" (toJson pieces.size)

private structure Domain where
  file : File
  page : Page
  runs : Array (Array RepeatedSourceRuns.Row)
  files : Nat
  skipped : Nat

private def domain (database : String) (docs : Array Document) (workspace : FilePath)
    (windows : Std.HashMap String (Array (Nat × Nat × Nat))) : IO Domain := do
  let (runs,skipped) ← RepeatedSourceRuns.runs database docs none workspace
  let mut pages : Std.HashMap File Page := {}
  for (run,runId) in runs.toList.zipIdx do
    let mut next : Option (Nat × Suffix) := none
    for (row,rowIndex) in run.toList.zipIdx.reverse do
      let #[source] := row.sources | throw (IO.userError "expected one original line")
      let .original id := source.subject | throw (IO.userError "line missing native identity")
      let n := row.key.line
      let mut item : Suffix := ⟨row.owner,n,source,runId,rowIndex⟩
      if let some (m,later) := next then
        if n+1 == m && source.subject == later.raw.subject && row.owner == later.owner &&
            source.last+1 == later.raw.first then
          item := {item with endLine := later.endLine, raw := {source with last := later.raw.last}}
      next := some (n,item)
      let page := pages.getD row.key.file {}
      let starts := if (page.starts[n]?).all (preferred item) then page.starts.insert n item else page.starts
      let readers := page.readers.insert n ((page.readers.getD n {}).insert id.work)
      let mut score := page.score
      for (lo,hi,rank) in windows.getD row.owner #[] do
        if lo < source.last && source.first-1 < hi && (score[n]?).all (rank < ·) then score := score.insert n rank
      pages := pages.insert row.key.file ⟨page.works.insert id.work,starts,readers,score⟩
  let ranked := pages.toArray.qsort fun (fa,a) (fb,b) =>
    if a.works.size != b.works.size then a.works.size > b.works.size else
    if a.starts.size != b.starts.size then a.starts.size > b.starts.size else
    if fa.relative != fb.relative then fa.relative < fb.relative else
    if fa.fingerprint != fb.fingerprint then fa.fingerprint < fb.fingerprint else fa.bytes < fb.bytes
  let some (file,page) := ranked[0]? | throw (IO.userError "no observed file coverage")
  return ⟨file,page,runs,pages.size,skipped⟩

private def passages (workspace : FilePath) (file : File) (rs : Array Region) :
    IO (Array RegionSimilarity.Passage) := do
  let image ← OriginalEvidence.load workspace file
  let lines := (image.text.splitOn "\n").toArray
  rs.mapM fun r => do
    unless 0 < r.first && r.first ≤ r.last && r.last ≤ lines.size do throw (IO.userError "range outside verified image")
    return ⟨r.first,r.last,String.intercalate "\n" (lines.extract (r.first-1) r.last).toList⟩

def scoreSource (database : String) (docs : Array Document) (workspace prefixPath lease : FilePath) (qs : Array String) : IO Json := do
  let d ← domain database docs workspace {}
  let rs := (regions d.page).qsort (fun a b => a.first < b.first)
  let result ← RegionSimilarity.score prefixPath lease (← passages workspace d.file rs) qs
  return result.setObjVal! "file" (toJson d.file)

def audit (database : String) (docs : Array Document) (reads : Array Read) (actual : Array Range)
    (frozen : RequiredDelivery.Frozen) (workspace : FilePath) (receipt : Json) (ordinary : String)
    (direct : Option (Json × String) := none) : IO Json := do
  let ⟨file,page,runs,fileCount,skipped⟩ ← domain database docs workspace (← rankedWindows docs receipt)
  let mut cursor := 0
  let mut taken := 0
  let mut selected : Std.HashMap String (Array Range) := {}
  for (line,suffix) in page.starts.toArray.qsort (fun a b => a.1 < b.1) do
    if line < cursor then continue
    cursor := suffix.endLine+1
    taken := taken+cursor-line
    selected := selected.insert suffix.owner ((selected.getD suffix.owner #[]).push suffix.raw)
  unless taken == page.starts.size do throw (IO.userError "observed file coverage differs")
  let body ← IO.ofExcept (RawPacketFit.renderOriginals docs selected)
  let bindings := fun (table : Std.HashMap String (Array Range)) => table.toArray.flatMap fun (owner,rs) => rs.map (owner,·)
  let unlimited ← scoredPacket body docs reads (bindings selected) actual frozen
  let mut sorted := regions page
  if let some (stored,question) := direct then
    unless stored.getObjValD "file" == toJson file && stored.getObjValD "contract" == toJson SearchProvider.encoderContract do
      throw (IO.userError "foreign source or encoder")
    let scores := (((stored.getObjValD "byQuery").getObjValD question).getObjValD "scores")
    unless (← IO.ofExcept scores.getObj?).size == sorted.size do throw (IO.userError "unexpected source score domain")
    let texts ← passages workspace file sorted
    let ranked ← (sorted.zip texts).zipIdx.mapM fun ((region,input),i) => do
      let v ← IO.ofExcept (scores.getObjVal? input.key >>= SearchProvider.number)
      unless v.isFinite do throw (IO.userError "nonfinite source score")
      return (region,v,i)
    sorted := (ranked.qsort fun a b => if a.2.1 == b.2.1 then a.2.2 < b.2.2 else a.2.1 > b.2.1).map (·.1)
  let packets ← sorted.mapM fun region => do
    let chosen ← IO.ofExcept (clip region page runs)
    let text ← IO.ofExcept (RawPacketFit.renderOriginals docs chosen)
    return (text,text.length,bindings chosen)
  -- Conservative oracle. A unit buys a region only when that region alone
  -- contains a complete immutable-output alternative. Replay the paid bytes.
  let mut plans : Std.HashMap Nat (Nat × List Nat) := {(0,(0,[]))}
  for ((_,cost,fragments),i) in packets.toList.zipIdx do
    let raw := compactRanges (fragments.map (·.2))
    let mut mask := 0
    for (unit,j) in frozen.units.toList.zipIdx do
      if unit.alternatives.any (fun r => covered r raw) then mask := mask ||| (1 <<< j)
    unless mask == 0 do
      for (before,(spent,prior)) in plans.toArray do
        let after := before ||| mask
        if (plans[after]?).all (fun q => spent+cost < q.1) then plans := plans.insert after (spent+cost,i::prior)
  let mut oracle := Json.null
  if let some (cost,indices) := plans[(1 <<< frozen.units.size)-1]? then
    let chosen ← indices.reverse.toArray.mapM fun i => do
      let some packet := packets[i]? | throw (IO.userError "selected region missing")
      return packet
    let text := String.join (chosen.map (·.1)).toList
    unless text.length == cost do throw (IO.userError "oracle packet cost differs")
    let checked ← scoredPacket text docs reads (chosen.flatMap (·.2.2)) #[] frozen
    oracle := checked.setObjVal! "regionCount" (toJson indices.length)
  let crossing ← crossBoundaryFit packets docs reads frozen
  let mut budgets := #[]
  for budget in [60000,120000] do
    let mut remaining := budget
    let mut chunks := #[]
    let mut expected := #[]
    for (text,cost,fragments) in packets do
      if cost ≤ remaining then
        chunks := chunks.push text
        remaining := remaining-cost
        expected := expected ++ fragments
    let text := String.join chunks.toList
    unless text.length+remaining == budget do throw (IO.userError "unexpected region packet cost")
    let mut score ← scoredPacket text docs reads expected actual frozen
    if ordinary.length+text.length ≤ 120000 then
      let both ← scoredPacket (ordinary ++ text) docs reads expected #[] frozen
      score := score.setObjVal! "pairedBody" both
    budgets := budgets.push (score.setObjVal! "budget" (toJson budget) |>.setObjVal! "selectedRegions" (toJson chunks.size))
  return unlimited.setObjVal! "file" (toJson file) |>.setObjVal! "observedFiles" (toJson fileCount)
    |>.setObjVal! "distinctWorks" (toJson page.works.size) |>.setObjVal! "skippedOwners" (toJson skipped)
    |>.setObjVal! "distinctLines" (toJson taken) |>.setObjVal! "regions" (toJson sorted.size)
    |>.setObjVal! "ranked" (toJson budgets) |>.setObjVal! "wholeRegionOracle" oracle
    |>.setObjVal! "crossBoundaryFit" crossing

end Eggshell.Research.WitnessedFileCover

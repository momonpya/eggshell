import Eggshell.ConsumedWindows
import Eggshell.SearchProvider
import Eggshell.CanonicalSourceCache
import tools.SourceWindow

open Lean System Eggshell Eggshell.DB Eggshell.Synapses Eggshell.Synapses.Extraction
open Eggshell.Synapses.ConsumedWindows

private structure WorkWindows where
  doc : Document
  chars : Array Char
  prefixChars : Nat
  keys : Array String

private def originalWindows (doc : Document) : WorkWindows := Id.run do
  let source := doc.source.getD ""
  let work := doc.workText.getD ""
  let prefixChars := work.length+1
  let keys := (SearchRank.windows (work ++ "\n" ++ source)).zipIdx.map fun (window,i) =>
    Persistence.Store.windowKey ((window.drop (prefixChars-i*384)).copy)
  return ⟨doc,source.toList.toArray,prefixChars,keys.toArray⟩

private def vector (matrix : VectorMatrix.Ready) (key : String) : IO FloatArray := do
  let some (_,packed) ← VectorMatrix.read matrix key | throw (IO.userError "cold focus vector")
  let row ← IO.ofExcept (WindowCentroid.unpack packed)
  let norm := Float.sqrt (row.foldl (fun n x => n+x*x) 0)
  if !norm.isFinite || norm ≤ 0 then throw (IO.userError "invalid focus norm")
  return (row.map (· / norm)).toList.toFloatArray

private def similarity (a b : FloatArray) : Float := Id.run do
  let mut total := 0.0
  for i in [:a.size] do total := total+a[i]!*b[i]!
  return total

private structure Best where
  value : Float := 0
  index : Option Nat := none
  deriving Inhabited

private def Best.add (best : Best) (score : Float) (slot : Nat) : Best :=
  if score > best.value then ⟨score,some slot⟩
  else if score == best.value then ⟨score,none⟩ else best

/-- Only reciprocal, unique positive maxima qualify. The stored evidence
identifies the upstream window. The downstream position is advisory. -/
private def align (source target : WorkWindows)
    (anchors : Std.HashMap Nat (Std.HashSet String)) (load : String → IO FloatArray) :
    IO (Array (String × Link)) := do
  let candidates ← target.keys.mapM load
  let mut forward := #[]
  let mut backward := Array.replicate candidates.size ({} : Best)
  for (slot,ids) in anchors.toArray do
    let pivot ← load source.keys[slot]!
    let mut best : Best := {}
    for (row,j) in candidates.zipIdx do
      if (SourceWindow.project target.chars.size target.prefixChars j).isNone then continue
      unless pivot.size == row.size do throw (IO.userError "focus dimensions disagree")
      let score := similarity pivot row
      best := best.add score j
      backward := backward.modify j (·.add score slot)
    forward := forward.push (slot,ids,best.index)
  let mut links := #[]
  for (slot,ids,winner) in forward do
    let some j := winner | continue
    if backward[j]!.index == some slot then
      for id in ids.toList do links := links.push (id,⟨source.doc.owner,target.doc.owner,slot,j⟩)
  return links

private def bounds (work : WorkWindows) (edge : Consumption) (cache : CanonicalSource.Registry) :
    Array (Nat × Nat) := Id.run do
  if literal work.chars edge.outputFirst edge.outputLimit edge.term then
    return #[(edge.outputFirst,edge.outputLimit)]
  let mut ranges := #[]
  for ref in edge.rows do
    let some block := cache.resolve? ref | continue
    for row in block.rows do
      for origin in row.origins do
        if origin.occurrence == edge.producer && origin.binding.owner == work.doc.owner &&
            origin.binding.work == work.doc.work then
          ranges := ranges.push (origin.binding.first,origin.binding.limit)
  return ranges

def main (args : List String) : IO Unit := do
  let [dbPath] := args | throw (IO.userError "expected a warmed study database")
  let db ← PageMap.pin (.mk dbPath)
  let some index ← Index.openShared? db | throw (IO.userError "missing synaptic publication")
  let some cache ← CanonicalSource.Cache.openShared? db | throw (IO.userError "missing source publication")
  let root := (← Sidecar.locate db .database).directory
  let some matrix ← VectorMatrix.open? (root / "semantic") MiniLM.model SearchProvider.encoderContract |
    throw (IO.userError "missing numerical publication")
  let path ← directory db .database
  if ← path.pathExists then throw (IO.userError "destination already exists")
  let reader ← Persistence.Store.NodeReader.new db
  let mut works := #[]
  let mut owners : Std.HashMap Occurrence (Array Nat) := {}
  for entry in ← Build.entries db do
    let doc ← Build.document reader entry.id
    if doc.native && doc.source.isSome && !doc.occurrences.isEmpty then
      for o in doc.occurrences do owners := owners.insert o ((owners.getD o #[]).push works.size)
      works := works.push (originalWindows doc)
  let mut pairs : Std.HashMap (Nat × Nat) (Std.HashMap Nat (Std.HashSet String)) := {}
  let mut facts := 0
  let mut located := 0
  for (consumer,cids) in owners.toArray do
    let #[c] := cids | continue
    let result ← index.lookup (.consumer consumer) 65536 ((← IO.monoMsNow)+30000)
    unless result.complete do throw (IO.userError "incomplete consumer lookup")
    for checked in result.checked do
      let .consumed edge := checked.fact | continue
      facts := facts+1
      let #[p] := owners.getD edge.producer #[] | continue
      if p == c then continue
      let some work := works[p]? | throw (IO.userError "missing producer Work")
      let spans := bounds work edge cache.registry
      let mut anchors := pairs.getD (p,c) {}
      let mut found := false
      for (first,last) in spans do
        if first ≥ last || last > work.chars.size then continue
        let lo := work.prefixChars+first
        let hi := work.prefixChars+last
        for i in [(lo+1-512+383)/384:min work.keys.size ((hi+383)/384)] do
          anchors := anchors.insert i ((anchors.getD i {}).insert checked.identity)
          found := true
      if found then
        located := located+1
        pairs := pairs.insert (p,c) anchors
  let vectors ← IO.mkRef ({} : Std.HashMap String FloatArray)
  let load := fun key => do
    if let some cached := (← vectors.get)[key]? then return cached
    let row ← vector matrix key
    if (← vectors.get).size ≥ 4096 then vectors.set {}
    vectors.modify (·.insert key row)
    return row
  let mut postings : Std.HashMap String (Array Link) := {}
  let mut links := 0
  for ((p,c),anchors) in pairs.toArray do
    let some producer := works[p]? | throw (IO.userError "missing producer Work")
    let some consumer := works[c]? | throw (IO.userError "missing consumer Work")
    for (id,link) in ← align producer consumer anchors load do
      postings := postings.insert id ((postings.getD id #[]).push link)
      links := links+1
  unless (← PageMap.pin (.mk dbPath)).head == db.head do throw (IO.userError "publication moved")
  let table ← PageMap.create path (authority db)
  let _ ← PageMap.withWriter table fun writer => do
    writer.put "source" (some (toJson db.head).compress.toUTF8)
    for (id,rows) in postings.toArray do
      writer.put id (some (toJson rows).compress.toUTF8)
  IO.println (Json.mkObj [("sourceRoot",toJson (db.head.root.map (·.checksum))),
    ("nativeOwners",toJson works.size),("checkedFacts",toJson facts),("locatedFacts",toJson located),
    ("workPairs",toJson pairs.size),("linkedFacts",toJson postings.size),("links",toJson links)]).compress

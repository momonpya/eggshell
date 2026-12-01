import Eggshell.SynapseBuild

open Lean System Eggshell

private def json (path : FilePath) : IO Json := do IO.ofExcept <| Json.parse (← IO.FS.readFile path)

private def require (b : Bool) (message : String) : IO Unit := unless b do throw (IO.userError message)

private abbrev Neighbors := Std.HashMap Nat (Array Nat)

/-- Handoff can traverse an All in either direction and either end of a stored
Union. Use original Work IDs so this offline walk never hydrates source bodies. -/
private def neighborhood (source : DB.PageMap.Snapshot) : IO Neighbors := do
  let children ← Synapses.Build.topology source
  let parents := Synapses.Build.reverse children
  let mut adjacent := children.fold (fun m work ws => m.insert work (m[work]?.getD #[] ++ ws)) parents
  for (a,b) in ← Persistence.Store.unionPairs source do
    adjacent := adjacent.insert a ((adjacent[a]?.getD #[]).push b)
    adjacent := adjacent.insert b ((adjacent[b]?.getD #[]).push a)
  return adjacent

private def distances (adjacent : Neighbors) (root : Nat) : Std.HashMap Nat Nat := Id.run do
  let mut queue := #[root]
  let mut distance := ({} : Std.HashMap Nat Nat).insert root 0
  let mut i := 0
  while i < queue.size do
    let node := queue[i]!
    for other in adjacent[node]?.getD #[] do
      unless distance.contains other do
        distance := distance.insert other (distance[node]! + 1)
        queue := queue.push other
    i := i+1
  return distance

private def nominations (trace : Json) : Except String (Array Nat) := do
  let ids ← trace.getObjValAs? (Array Nat) "candidate_ids"
  (← trace.getObjValAs? (Array Nat) "selected").mapM fun p => do
    let some id := ids[p]? | throw "nomination outside provider candidates"
    return id

/-- Provider ranks contain array positions. Join through the request's actual
candidate IDs before comparing them to original Outcome owners in PageMap. -/
private def positions (trace : Json) (owner : Nat) : Except String Json := do
  let ids ← trace.getObjValAs? (Array Nat) "candidate_ids"
  unless ids.size == (← trace.getObjValAs? Nat "candidate_count") &&
      ids.toList.eraseDups.length == ids.size do throw "ambiguous candidate IDs"
  let pos := ids.findIdx? (· == owner)
  let mut ranks := Json.mkObj [("candidateIndex",toJson pos),("candidates",toJson ids.size)]
  for field in ["selected","semantic_rank","hybrid_rank","lexical_rank","anchor_rank"] do
    let order ← trace.getObjValAs? (Array Nat) field
    unless order.all (· < ids.size) do throw "rank outside the recorded candidate array"
    ranks := ranks.setObjVal! field (toJson (pos.bind fun p => (order.findIdx? (· == p)).map (·+1)))
  return ranks

def main (args : List String) : IO Unit := do
  let [db,manifest,probe,out] := args | throw (IO.userError "LLVMRankAttribution DB MANIFEST PROBE NEW-REPORT")
  let base := FilePath.mk probe
  require (!(← (FilePath.mk out).pathExists)) "existing rank report"
  let source ← DB.PageMap.pin (.mk db)
  let frozen ← json (.mk manifest)
  let audit := frozen.getObjValD "audit"
  let probe ← json (base / "result.json")
  let n ← IO.ofExcept (probe.getObjValAs? Nat "topic")
  let prompts ← IO.ofExcept (frozen.getObjValAs? (Array String) "followupPromptSha256")
  let body ← IO.FS.readFile (base / "body.txt")
  let stdout ← json (base / "UserPromptSubmit.json")
  require (audit.getObjValD "accepted" == toJson true && audit.getObjValD "head" == toJson source.head &&
    probe.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum)) &&
    0 < n && prompts[n-1]? == (probe.getObjValAs? String "promptSha256").toOption &&
    probe.getObjValD "bodySha256" == toJson (Sha256.hex body.toUTF8) &&
    (stdout.getObjValD "hookSpecificOutput").getObjValD "additionalContext" == toJson body) "different source, question or body"
  let topics ← IO.ofExcept (audit.getObjValAs? (Array Json) "topics")
  let #[topic] := topics.filter (fun t => t.getObjValD "topic" == toJson n) | throw (IO.userError "ambiguous topic")
  let mut traces := #[]
  for line in (← IO.FS.readFile (base / "reader/semantic/matcher-trace.jsonl")).splitOn "\n" do
    if line.isEmpty then continue
    let record ← IO.ofExcept (Json.parse line)
    if record.getObjValD "mode" == toJson "hybrid" then traces := traces.push record
  require (!traces.isEmpty) "missing hybrid provider trace"
  let originalWorks := Std.HashMap.ofList ((← Synapses.Build.entries source).toList.map fun e => (e.id,e.work))
  let adjacent ← neighborhood source
  let nominations ← IO.ofExcept (traces.mapM nominations)
  let reader ← Persistence.Store.NodeReader.new source
  let mut rows := #[]
  let mut seen : Std.HashSet (String × String) := {}
  for binding in ← IO.ofExcept (topic.getObjValAs? (Array Json) "bindings") do
    let name ← IO.ofExcept (binding.getObjValAs? String "name")
    let recorded ← IO.ofExcept (binding.getObjValAs? Synapses.Read "read")
    let owner := recorded.binding.owner
    if seen.contains (name,owner) then continue
    seen := seen.insert (name,owner)
    let some digits := owner.dropPrefix? "v" | throw (IO.userError "invalid original owner")
    let some digest := digits.toString.toNat? | throw (IO.userError "invalid original owner digest")
    let ids ← Persistence.Store.getIds source.get ("owner:" ++ toString digest)
    let [id] ← ids.filterM (fun id => return (← source.get (Persistence.Store.key "member" id)).isSome)
      | throw (IO.userError "missing or ambiguous original owner")
    let doc ← Synapses.Build.document reader id
    require (recorded.binding.database == source.head.identity && owner == doc.owner && recorded.binding.work == doc.work)
      "original Work binding did not resolve"
    let ranks ← traces.mapM fun trace => IO.ofExcept (positions trace id)
    let some work := originalWorks[id]? | throw (IO.userError "original Work missing from candidate headers")
    let distance := distances adjacent work
    let roots ← nominations.mapM fun ids => ids.mapM fun nominee => do
      let some fromWork := originalWorks[nominee]? | throw (IO.userError "nominated owner has no original Work")
      return Json.mkObj [("owner",toJson nominee),("work",toJson fromWork),
        ("hops",toJson distance[fromWork]?)]
    rows := rows.push (Json.mkObj [("name",toJson name),("owner",toJson owner),("id",toJson id),
      ("work",toJson work),("nominationDistances",toJson roots),
      ("renderedWorkGraph",toJson ((body.splitOn "\n").contains ("WORK GRAPH " ++ owner))),("ranks",toJson ranks)])
  require ((← DB.PageMap.pin (.mk db)).head == source.head) "source changed during audit"
  IO.FS.writeFile (.mk out) (Json.mkObj [("revision",toJson source.head.revision),("topic",toJson n),
    ("bodySha256",probe.getObjValD "bodySha256"),("rows",toJson rows)]).compress

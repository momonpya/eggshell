import Eggshell.SynapseIndex

open Lean Eggshell Eggshell.Synapses

namespace Eggshell.Research.EvidenceCorridor

/-- A directed link labels the portion of the producer output observed in
the consumer input. Unlocated spelling coincidences do not enter this view. -/
structure Transfer where
  observed : Consumption
  checked : observed.valid = true
  located : observed.rows.isEmpty = false

structure Prepared where
  forward : Std.HashMap Occurrence (Array Transfer) := {}
  reverse : Std.HashMap Occurrence (Array Transfer) := {}
  originals : Std.HashMap Occurrence (Array Read) := {}

def Prepared.add (prepared : Prepared) (fact : Fact) : Prepared :=
  match fact with
  | .read original =>
    if original.valid then
      let key := original.occurrence
      let originals := (prepared.originals[key]?.getD #[]).push original
      { prepared with originals := prepared.originals.insert key originals }
    else prepared
  | .consumed observed =>
    if checked : observed.valid = true then
      if located : observed.rows.isEmpty = false then
        let transfer : Transfer := ⟨observed, checked, located⟩
        let producer := observed.producer
        let consumer := observed.consumer
        let downstream := (prepared.forward[producer]?.getD #[]).push transfer
        let upstream := (prepared.reverse[consumer]?.getD #[]).push transfer
        { prepared with
          forward := prepared.forward.insert producer downstream
          reverse := prepared.reverse.insert consumer upstream }
      else prepared
    else prepared
  | _ => prepared

inductive Direction where
  | forward
  | reverse

def Direction.start (d : Direction) (e : Transfer) : Occurrence :=
  match d with
  | .forward => e.observed.producer
  | .reverse => e.observed.consumer

def Direction.stop (d : Direction) (e : Transfer) : Occurrence :=
  match d with
  | .forward => e.observed.consumer
  | .reverse => e.observed.producer

/-- The proof is erased. Traversal shares one visited entry per occurrence
regardless of the number of witnesses leading to it. -/
inductive Reached (direction : Direction) (anchors : List Occurrence) : Occurrence → Prop
  | anchor : ∀ {key}, key ∈ anchors → Reached direction anchors key
  | via : ∀ {e}, Reached direction anchors (direction.start e) → Reached direction anchors (direction.stop e)

abbrev Point (direction : Direction) (anchors : List Occurrence) :=
  {key : Occurrence // Reached direction anchors key}

structure Visit (direction : Direction) (anchors : List Occurrence) where
  reached : Std.HashMap Occurrence (Point direction anchors) := {}
  edges : Nat := 0

/-- Run over one authorized index. An incomplete walk fails explicitly, so
its discovered links cannot masquerade as a complete corridor. -/
def visit (prepared : Prepared) (direction : Direction) (anchors : List Occurrence)
    (limit : Nat) (admit : Occurrence → Bool := fun _ => true) : Except String (Visit direction anchors) := do
  let postings := match direction with
    | .forward => prepared.forward
    | .reverse => prepared.reverse
  let mut queue : Array (Point direction anchors) := #[]
  let mut reached : Std.HashMap Occurrence (Point direction anchors) := {}
  for h : key in anchors do
    unless admit key && !reached.contains key do continue
    let point : Point direction anchors := ⟨key, .anchor h⟩
    reached := reached.insert key point
    queue := queue.push point
  let mut cursor := 0
  let mut edges := 0
  while cursor < queue.size do
    let some point := queue[cursor]? | throw "missing queued occurrence"
    cursor := cursor + 1
    let next := postings[point.val]?.getD #[]
    if limit < edges + next.size then throw "provenance walk exceeds the edge bound"
    edges := edges + next.size
    for edge in next do
      if same : direction.start edge = point.val then
        let key := direction.stop edge
        unless admit key && !reached.contains key do continue
        let basis : Reached direction anchors (direction.start edge) := same ▸ point.property
        let endpoint : Point direction anchors := ⟨key, .via basis⟩
        reached := reached.insert key endpoint
        queue := queue.push endpoint
      else throw "adjacency index contains a foreign edge"
  return ⟨reached, edges⟩

/-- An admitted range connects a condition anchor to a result anchor through
directed, located transfers. This is advisory provenance, with no completion
authority and no claim that the original conclusion was correct. -/
structure Member (conditions results : List Occurrence) where
  edge : Transfer
  condition : Reached .forward conditions edge.observed.producer
  result : Reached .reverse results edge.observed.consumer

theorem Member.located (member : Member conditions results) :
    member.edge.observed.valid = true ∧ member.edge.observed.rows.isEmpty = false :=
  ⟨member.edge.checked, member.edge.located⟩

theorem reverse_prefix (edge : Transfer) (suffix : Reached .reverse results edge.observed.consumer) :
    Reached .reverse results edge.observed.producer :=
  .via (e := edge) suffix

inductive Path : Occurrence → Occurrence → Prop
  | done (key) : Path key key
  | prepend (edge : Transfer) : Path edge.observed.consumer endKey → Path edge.observed.producer endKey

theorem Path.append (prefixPath : Path start middle) (suffix : Path middle stop) : Path start stop := by
  induction prefixPath with
  | done _ => exact suffix
  | prepend edge _ joinTail => exact .prepend edge (joinTail suffix)

private theorem from_condition (reach : Reached .forward anchors key) :
    ∃ anchor ∈ anchors, Path anchor key := by
  induction reach with
  | anchor inAnchors => exact ⟨_, inAnchors, .done _⟩
  | @via edge _ ih =>
    obtain ⟨start, present, path⟩ := ih
    exact ⟨start, present, path.append (.prepend edge (.done _))⟩

private theorem to_result (reach : Reached .reverse anchors key) :
    ∃ anchor ∈ anchors, Path key anchor := by
  induction reach with
  | anchor inAnchors => exact ⟨_, inAnchors, .done _⟩
  | @via edge _ ih =>
    obtain ⟨stop, present, path⟩ := ih
    exact ⟨stop, present, .prepend edge path⟩

theorem Member.on_directed_path (member : Member conditions results) :
    ∃ start ∈ conditions, ∃ stop ∈ results,
      Path start member.edge.observed.producer ∧ Path member.edge.observed.consumer stop := by
  obtain ⟨start, beginAt, prefixPath⟩ := from_condition member.condition
  obtain ⟨stop, endAt, suffix⟩ := to_result member.result
  exact ⟨start, beginAt, stop, endAt, prefixPath, suffix⟩

def join (prepared : Prepared) (conditions results : List Occurrence)
    (limit : Nat) : Except String (Array (Member conditions results)) := do
  let incoming ← visit prepared .reverse results limit
  let outgoing ← visit prepared .forward conditions (limit - incoming.edges) incoming.reached.contains
  let mut members := #[]
  for (_, start) in outgoing.reached.toArray do
    for edge in prepared.forward[start.val]?.getD #[] do
      if same : edge.observed.producer = start.val then
        if let some stop := incoming.reached[edge.observed.consumer]? then
          if found : stop.val = edge.observed.consumer then
            members := members.push ⟨edge, same ▸ start.property, found ▸ stop.property⟩
          else throw "reverse traversal returned a foreign occurrence"
      else throw "forward adjacency returned a foreign edge"
  return members

/-- Bind an original read at an interior step. It must have arrived at the
step from a condition and left it toward a result under this same query.
The caller's checked project view still controls access to the original. -/
structure SupportingRead (database : String) (conditions results : List Occurrence) where
  original : Read
  checked : original.valid = true
  inProject : original.binding.database = database
  arrival : Member conditions results
  departure : Member conditions results
  atArrival : arrival.edge.observed.consumer = original.occurrence
  atDeparture : departure.edge.observed.producer = original.occurrence

theorem SupportingRead.connects (read : SupportingRead database conditions results) :
    ∃ condition ∈ conditions, ∃ result ∈ results,
      Path condition read.original.occurrence ∧ Path read.original.occurrence result := by
  obtain ⟨condition, beginAt, _, _, prefixPath, _⟩ := read.arrival.on_directed_path
  obtain ⟨_, _, result, endAt, _, suffix⟩ := read.departure.on_directed_path
  exact ⟨condition, beginAt, result, endAt,
    read.atArrival ▸ prefixPath.append (.prepend read.arrival.edge (.done _)),
    read.atDeparture ▸ .prepend read.departure.edge suffix⟩

def reads (prepared : Prepared) (database : String) (conditions results : List Occurrence)
    (limit : Nat) : Except String (Array (SupportingRead database conditions results)) := do
  let members ← join prepared conditions results limit
  let arrived := members.foldl (fun all member => all.insert member.edge.observed.consumer member)
    ({} : Std.HashMap Occurrence (Member conditions results))
  let departed := members.foldl (fun all member => all.insert member.edge.observed.producer member)
    ({} : Std.HashMap Occurrence (Member conditions results))
  let mut found := #[]
  for (key, arrival) in arrived.toArray do
    let some departure := departed[key]? | continue
    for original in prepared.originals[key]?.getD #[] do
      if checked : original.valid = true then
        if scope : original.binding.database = database then
          if enters : arrival.edge.observed.consumer = original.occurrence then
            if exits : departure.edge.observed.producer = original.occurrence then
              found := found.push ⟨original, checked, scope, arrival, departure, enters, exits⟩
  return found

private def check (ok : Bool) (reason : String) : IO Unit :=
  unless ok do throw (IO.userError reason)

private def occurrence (name : String) : Occurrence := ⟨"case", "turn", name⟩

private def transfer (producer consumer : Occurrence) (subject : Subject) (row : Nat) : Fact :=
  .consumed {
    producer, consumer, producerFinish := 1, consumerStart := 2, kind := .value, term := "observed value"
    inputFirst := 1, inputLimit := 2, outputFirst := 1, outputLimit := 2
    rows := #[⟨subject, row, row⟩] }

private def fixture : IO Unit := do
  let file : File := ⟨"record", String.ofList (List.replicate 64 'a'), 128⟩
  let output : Original := ⟨"log", String.ofList (List.replicate 64 'b'), 128⟩
  let condition := occurrence "condition"
  let other := occurrence "other condition"
  let rejected := occurrence "reject branch"
  let accepted := occurrence "accept branch"
  let result := occurrence "result"
  let unrelated := occurrence "unrelated"
  let sourceRead (database : String) (key : Occurrence) (span : Range) : Fact :=
    .read ⟨key, span, ⟨database, "owner", "log", 0, 1⟩, #[]⟩
  let facts := #[transfer condition accepted (.file file) 7, transfer accepted result (.original output) 12,
    transfer other rejected (.file file) 31, transfer rejected result (.original output) 42,
    transfer condition unrelated (.file file) 80, transfer unrelated (occurrence "discarded") (.file file) 81,
    sourceRead "project" accepted ⟨.file file, 5, 8⟩, sourceRead "project" rejected ⟨.file file, 30, 36⟩,
    sourceRead "another" accepted ⟨.file file, 105, 107⟩, sourceRead "project" result ⟨.file file, 108, 109⟩]
  let prepared := facts.foldl Prepared.add {}
  let paths (input : Occurrence) := join prepared [input] [result] 64
  let numbers {conditions results : List Occurrence} (members : Array (Member conditions results)) :=
    (members.flatMap (·.edge.observed.rows) |>.map (·.first)).qsort (· < ·)
  let first ← IO.ofExcept (paths condition)
  let second ← IO.ofExcept (paths other)
  check (numbers first == #[7, 12] && numbers second == #[31, 42])
    "different conditions with the same result terminal selected the wrong source"
  let both ← IO.ofExcept (join prepared [condition, other] [result] 64)
  check (numbers both == #[7, 12, 31, 42]) "a witnessed alternative was lost"
  let noPath ← IO.ofExcept (join prepared [result] [condition] 64)
  check noPath.isEmpty "a consumption was reversed"
  let disconnected ← IO.ofExcept (join prepared [condition] [occurrence "not in this graph"] 64)
  check disconnected.isEmpty "an unrelated terminal had a witness"
  check ((join prepared [condition] [result] 1).isOk == false) "an incomplete walk was admitted"
  let firstRead ← IO.ofExcept (reads prepared "project" [condition] [result] 64)
  let secondRead ← IO.ofExcept (reads prepared "project" [other] [result] 64)
  let firstStarts := firstRead.map (·.original.source.first)
  let secondStarts := secondRead.map (·.original.source.first)
  check (firstStarts == #[5] && secondStarts == #[30]) "path supplied an unrelated original read"
  IO.println (Json.mkObj [("first", toJson (numbers first)), ("second", toJson (numbers second)),
    ("both", toJson (numbers both)), ("reverse", toJson noPath.size),
    ("disconnected", toJson disconnected.size), ("overLimitRejected", toJson true),
    ("firstRead", toJson firstStarts), ("secondRead", toJson secondStarts)]).compress

private def field [FromJson α] (doc : Json) (key : String) : IO α :=
  IO.ofExcept (doc.getObjValAs? α key)

/-- A ceiling before retrieval or selection. The union of every recorded
transfer range is a superset of every corridor's output. Only after forming
that union do we read the frozen grading coordinates. -/
private def measure (database manifest : System.FilePath) (probes : Option System.FilePath) : IO Unit := do
  let source ← DB.PageMap.pin database
  let some shared ← Index.openShared? source | throw (IO.userError "prepared shared index is unavailable")
  let facts ← Index.allFacts shared.index
  let prepared := facts.foldl Prepared.add {}
  let transfers := prepared.forward.toArray.flatMap Prod.snd
  let ranges := (transfers.flatMap (·.observed.rows)).toList.eraseDups.toArray
  let interiorRanges := prepared.originals.toArray.flatMap fun (key, originals) =>
    if prepared.forward.contains key && prepared.reverse.contains key then
      (originals.filter fun original => original.binding.database == source.head.identity).map (·.source)
    else #[]
  let spec ← IO.ofExcept (Json.parse (← IO.FS.readFile manifest))
  let frozen : Json ← field spec "storedOriginals"
  check (frozen.getObjValD "head" == toJson source.head) "frozen grading source differs from the live snapshot"
  let topics : Array Json ← field frozen "topics"
  let mut rows := #[]
  for topic in topics do
    let bindings : Array Json ← field topic "bindings"
    let matched ← bindings.mapM fun row => do
      let read : Read ← field row "read"
      let file : File ← field row "file"
      let first : Nat ← field row "referenceFirst"
      let last : Nat ← field row "referenceLast"
      let fileRange : Range := ⟨.file file, first, last⟩
      check (read.valid && read.binding.database == source.head.identity && fileRange.valid)
        "invalid frozen observation binding"
      let name : String ← field row "name"
      return (name, read.occurrence)
    let items : Json ← field topic "items"
    let units : Array Json ← field items "units"
    let coverage ← units.mapM fun unit => do
      let names : List String ← field unit "names"
      let alternatives : Array Range ← field unit "alternatives"
      check (!alternatives.isEmpty && alternatives.all Range.valid) "invalid frozen alternatives"
      let refs := matched.filterMap fun (name, occurrence) =>
        if names.contains name then some occurrence else none
      check (!refs.isEmpty) "unbound unit in the frozen grading manifest"
      let whole := alternatives.any (fun target => covered target ranges)
      let overlap := alternatives.any (fun target => ranges.any (fun r => (target.intersection? r).isSome))
      let producer := refs.any prepared.forward.contains
      let intermediate := refs.any (fun occurrence =>
        prepared.forward.contains occurrence && prepared.reverse.contains occurrence)
      let wholeInterior := alternatives.any (fun target => covered target interiorRanges)
      return Json.mkObj [("names", toJson names), ("whole", toJson whole), ("partial", toJson overlap),
        ("readEmittedATransfer", toJson producer), ("readBetweenTransfers", toJson intermediate),
        ("wholeInteriorRead", toJson wholeInterior)]
    rows := rows.push (Json.mkObj [("topic", topic.getObjValD "topic"), ("units", toJson coverage)])
  let reports ← match probes with
    | none => pure #[]
    | some path => do
      let probes : Array Json ← IO.ofExcept (Json.parse (← IO.FS.readFile path) >>= fromJson?)
      probes.mapM fun probe => do
        let result : Json ← field probe "result"
        check (result.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum)))
          "offer receipt belongs to another source head"
        let focused : List String ← field probe "focusedOwners"
        let nominated : List String ← field probe "nominatedOwners"
        let conditions := (facts.toList.filterMap fun fact => match fact with
          | .read original => if focused.contains original.binding.owner then some original.occurrence else none
          | _ => none).eraseDups
        let results := (facts.toList.filterMap fun fact => match fact with
          | .supports support => if nominated.contains support.claim.answer then some support.read.occurrence else none
          | _ => none).eraseDups
        let selected ← IO.ofExcept (reads prepared source.head.identity conditions results (transfers.size * 2))
        let originals := (selected.map (·.original.source)).toList.eraseDups.toArray
        let #[topic] := topics.filter (fun topic => topic.getObjValD "topic" == result.getObjValD "topic") |
          throw (IO.userError "unrecognized probe topic")
        let items : Json ← field topic "items"
        let units : Array Json ← field items "units"
        let actual : Json ← field result "coverage"
        let missing : List (List String) ← field actual "missing"
        let matched ← units.mapM fun unit => do
          let names : List String ← field unit "names"
          let alternatives : Array Range ← field unit "alternatives"
          return (names, alternatives.any (fun target => covered target originals))
        return Json.mkObj [("topic", topic.getObjValD "topic"), ("promptSha256", result.getObjValD "promptSha256"),
          ("conditions", toJson conditions.length), ("results", toJson results.length),
          ("readRanges", toJson originals.size), ("units", toJson (matched.filter (·.2) |>.map (·.1))),
          ("missingInBodyReachable", toJson (missing.filter (fun name => matched.contains (name,true))))]
  check ((← DB.PageMap.pin database).head == source.head) "source moved during the audit"
  IO.println (Json.mkObj [("source", toJson source.head), ("index", toJson shared.index.head),
    ("facts", toJson facts.size), ("locatedTransfers", toJson transfers.size),
    ("distinctRanges", toJson ranges.size), ("interiorReadRanges", toJson interiorRanges.size),
    ("topics", toJson rows), ("probes", toJson reports)]).compress

end Eggshell.Research.EvidenceCorridor

open Eggshell.Research.EvidenceCorridor in
def main (args : List String) : IO Unit :=
  match args with
  | [] => fixture
  | [database, manifest] => measure (.mk database) (.mk manifest) none
  | [database, manifest, probes] => measure (.mk database) (.mk manifest) (some (.mk probes))
  | _ => throw (IO.userError "usage: EvidenceCorridor [DB FROZEN-MANIFEST [PROBE-OFFERS]]")

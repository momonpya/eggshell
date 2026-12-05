import Eggshell.SynapseBuild
import Eggshell.SearchRank
import Eggshell.SynapseUsage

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

private def joinWith (prepared : Prepared) (conditions results : List Occurrence)
    (incoming : Visit .reverse results) (limit : Nat) : Except String (Array (Member conditions results)) := do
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

def join (prepared : Prepared) (conditions results : List Occurrence)
    (limit : Nat) : Except String (Array (Member conditions results)) := do
  joinWith prepared conditions results (← visit prepared .reverse results limit) limit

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

private def projectReads (prepared : Prepared) (database : String)
    (members : Array (Member conditions results)) : Array (SupportingRead database conditions results) := Id.run do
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

def reads (prepared : Prepared) (database : String) (conditions results : List Occurrence)
    (limit : Nat) : Except String (Array (SupportingRead database conditions results)) := do
  return projectReads prepared database (← join prepared conditions results limit)

/-- Segment generic identifiers in both the original output and the query.
Preserve the ordinary spelling too, since an upper-case token can be a name
in its own right. No command, language or project has a dedicated rule. -/
private def words (text : String) : List String := Id.run do
  let ordinary := SearchRank.terms text
  let mut chars := []
  let mut previous := ' '
  for c in text.toList do
    if previous.isLower && c.isUpper then chars := ' ' :: chars
    chars := (if c == '_' then ' ' else c) :: chars
    previous := c
  return (ordinary ++ SearchRank.terms (String.ofList chars.reverse)).eraseDups

def novel (input output : List String) : List String :=
  output.filter (!input.contains ·)

theorem novel_not_echoed (input output : List String) (term : String)
    (accepted : term ∈ novel input output) : term ∈ output ∧ term ∉ input := by
  simpa [novel] using accepted

private structure ObservationTerms where
  occurrence : Occurrence
  input : Std.HashSet String
  result : Std.HashSet String
  outcome : String := ""

private def observationTerms (source : DB.PageMap.Snapshot) : IO (Array ObservationTerms) := do
  let reader ← Persistence.Store.NodeReader.new source
  let mut observations := #[]
  for entry in ← Build.entries source do
    let doc ← Build.document reader entry.id
    unless doc.native && !doc.occurrences.isEmpty do continue
    let some request := doc.workText | continue
    let some raw := doc.source | continue
    let .ok decoded := Extraction.layout raw | continue
    let input := words request
    let actual := words decoded.text
    let effect := Std.HashSet.ofList (novel input actual)
    let condition := Std.HashSet.ofList input
    let outcome := Index.contentKey (ObservationContext.originalSubject doc.work raw)
    for occurrence in doc.occurrences do
      observations := observations.push ⟨occurrence, condition, effect, outcome⟩
  return observations

/-- Keep every maximal set of witnessed question cues. Two disjoint
interpretations cannot delete each other by accumulating different scores.
Rows without a directed posting in the requested role cannot be anchors. -/
private def anchors (query : List String) (observed : Array ObservationTerms)
    (terms : ObservationTerms → Std.HashSet String) (eligible : Occurrence → Bool) : List Occurrence := Id.run do
  let mut byCues : Std.HashMap (List String) (List Occurrence) := {}
  for observation in observed do
    unless eligible observation.occurrence do continue
    let cues := query.filter (terms observation |>.contains)
    unless cues.isEmpty do
      byCues := byCues.insert cues (observation.occurrence :: byCues[cues]?.getD [])
  let groups := byCues.toArray
  return (groups.toList.flatMap fun (cues, occurrences) =>
    if groups.any (fun (s, _) => cues.length < s.length && cues.all s.contains) then []
    else occurrences).eraseDups

/-- Compare condition cues within each result's past. A stronger cue match
in a disconnected investigation cannot suppress a valid condition here.
Every projected read still carries both directed path proofs. -/
private def scopedReadsTo (prepared : Prepared) (database : String) (query : List String)
    (observed : Array ObservationTerms) (terminal : Occurrence) (limit : Nat) : Except String (Array Read) := do
  let incoming ← visit prepared .reverse [terminal] limit
  let conditions := anchors query observed (·.input) (fun key =>
    prepared.forward.contains key && incoming.reached.contains key)
  let connected ← joinWith prepared conditions [terminal] incoming limit
  return (projectReads prepared database connected).map (·.original)

private def resultScopedReads (prepared : Prepared) (database : String) (query : List String)
    (observed : Array ObservationTerms) (results : List Occurrence) (limit : Nat) : Except String (Array Read) := do
  let mut originals : Std.HashSet Read := {}
  for terminal in results do
    for read in ← scopedReadsTo prepared database query observed terminal limit do
      originals := originals.insert read
  return originals.toArray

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
  check ((words "driver selects ToolChain").contains "Ptool" &&
    (words "ToolChain output_only").contains "Ponly") "identifier cues differ across representations"
  let observed : Array ObservationTerms := #[
    ⟨result, {}, Std.HashSet.ofList (novel (words "echo frontend") (words "frontend JobCreated")), "result"⟩,
    ⟨unrelated, {}, Std.HashSet.ofList (novel (words "echo job created") (words "job created")), "echo"⟩,
    ⟨accepted, {}, Std.HashSet.ofList (words "job"), "partial"⟩]
  check (anchors (words "job created") observed (·.result) (fun _ => true) == [result])
    "echoed terms or strictly dominated interpretations became result anchors"
  let query := words "renew stale session"
  let conditionsFixture : Array ObservationTerms := #[
    ⟨condition, Std.HashSet.ofList (words "renew"), {}, "condition"⟩,
    ⟨unrelated, Std.HashSet.ofList query, {}, "unrelated"⟩]
  let globallyRanked := anchors query conditionsFixture (·.input) prepared.forward.contains
  let global ← IO.ofExcept (reads prepared "project" globallyRanked [result] 64)
  let connectedReads ← IO.ofExcept (resultScopedReads prepared "project" query conditionsFixture [result] 64)
  check (global.isEmpty && connectedReads.map (·.source.first) == #[5])
    "a condition in an unrelated graph suppressed the connected original"
  IO.println (Json.mkObj [("first", toJson (numbers first)), ("second", toJson (numbers second)),
    ("both", toJson (numbers both)), ("reverse", toJson noPath.size),
    ("disconnected", toJson disconnected.size), ("overLimitRejected", toJson true),
    ("firstRead", toJson firstStarts), ("secondRead", toJson secondStarts),
    ("resultEchoRejected", toJson true), ("unrelatedConditionCannotSuppress", toJson true)]).compress

private def field [FromJson α] (doc : Json) (key : String) : IO α :=
  IO.ofExcept (doc.getObjValAs? α key)

private def frozenQuestions (source : DB.PageMap.Snapshot) (questions wording : System.FilePath) :
    IO (Array (Nat × String × String)) := do
  let plan ← IO.ofExcept (Json.parse (← IO.FS.readFile wording))
  check (plan.getObjValD "sourceRoot" == toJson (source.head.root.map (·.checksum)))
    "wording plan differs from the graph source"
  let prompts : Array Json ← field plan "prompts"
  check (prompts.size == 3) "expected three fixed prompts"
  let mut cases := #[]
  for i in [:prompts.size] do
    let original ← IO.FS.readFile (questions / s!"{i+1}.txt")
    let row := prompts[i]!
    check (row.getObjValD "baseSha256" == toJson (Sha256.hex original.toUTF8)) "different original prompt"
    let variant : String ← field row "prompt"
    check (!variant.trimAscii.isEmpty && variant != original) "missing different wording"
    cases := cases.push (i+1, "original", original) |>.push (i+1, "paraphrase", variant)
  return cases

/-- Export only advisory original-scope membership for a matched hook trial.
This entry point never opens the scoring manifest or an earlier answer body. -/
private def exportScoped (database questions wording output : System.FilePath) : IO Unit := do
  let source ← DB.PageMap.pin database
  let some shared ← Index.openShared? source | throw (IO.userError "prepared shared index is unavailable")
  let facts ← Index.allFacts shared.index
  let prepared := facts.foldl Prepared.add {}
  let transfers := prepared.forward.toArray.foldl (fun count (_, links) => count + links.size) 0
  let observed ← observationTerms source
  let prompts ← frozenQuestions source questions wording
  IO.FS.createDir output
  let results ← prompts.mapM fun (topic, label, prompt) => do
    let query := words prompt
    let results := anchors query observed (·.result) prepared.reverse.contains
    let reads ← IO.ofExcept (resultScopedReads prepared source.head.identity query observed results (2*transfers))
    let footprint := Synapses.Extraction.compactRanges (reads.map (·.source))
    let digest := Sha256.hex prompt.toUTF8
    IO.FS.writeFile (output / (digest ++ ".json")) (Json.mkObj [
      ("source", toJson source.head), ("promptSha256", toJson digest), ("ranges", toJson footprint)]).compress
    return Json.mkObj [("topic", toJson topic), ("wording", toJson label), ("promptSha256", toJson digest),
      ("resultAnchors", toJson results.length), ("reads", toJson reads.size), ("compactRanges", toJson footprint.size)]
  check ((← DB.PageMap.pin database).head == source.head) "source moved while exporting the footprint"
  IO.println (toJson results).compress

private abbrev ResultWitnesses := Std.HashMap Range (Std.HashSet String)

private def addOutcome (witnesses : ResultWitnesses) (range : Range) (outcome : String) : ResultWitnesses :=
  witnesses.insert range ((witnesses[range]?.getD {}).insert outcome)

private theorem addOutcome_is_idempotent (witnesses : ResultWitnesses) (range : Range) (outcome : String) :
    ((addOutcome (addOutcome witnesses range outcome) range outcome)[range]?.getD {}).size =
      ((addOutcome witnesses range outcome)[range]?.getD {}).size := by
  simp [addOutcome, Std.HashSet.size_insert]

/-- A scope common to more distinct results has lower specificity when its
support for the query stays the same. Multiplication compares the ratios
exactly, independent of the platform's floating-point operations. -/
theorem additional_outcome_lowers_specificity (support outcomes : Nat) (positive : 0 < support) :
    support * outcomes < support * (outcomes + 1) := by
  rw [Nat.mul_succ]
  omega

private structure SpecificRange where
  source : Range
  matching : Nat
  possible : Nat

private def witnessesFor (prepared : Prepared) (database : String) (observed : Array ObservationTerms)
    (limit : Nat) : Except String ResultWitnesses := do
  let mut result : ResultWitnesses := {}
  for observation in observed do
    unless prepared.reverse.contains observation.occurrence do continue
    let prior ← visit prepared .reverse [observation.occurrence] limit
    for (key, _) in prior.reached.toArray do
      for read in prepared.originals[key]?.getD #[] do
        if read.binding.database == database then
          result := addOutcome result read.source observation.outcome
  return result

private def querySpecificity (prepared : Prepared) (database : String) (observed : Array ObservationTerms)
    (available : ResultWitnesses) (query : List String) (limit : Nat) : Except String (Array SpecificRange) := do
  let accepted := Std.HashSet.ofList (anchors query observed (·.result) prepared.reverse.contains)
  let mut matching : ResultWitnesses := {}
  for observation in observed do
    unless accepted.contains observation.occurrence do continue
    for read in ← scopedReadsTo prepared database query observed observation.occurrence limit do
      matching := addOutcome matching read.source observation.outcome
  matching.toArray.mapM fun (source, outcomes) => do
    let some available := available[source]? | throw "query range has no witnessed result"
    unless outcomes.toArray.all available.contains do throw "query result differs from the captured result domain"
    return ⟨source, outcomes.size, available.size⟩

private def supportAt (before after : SpecificRange) : Ordering := compare before.matching after.matching

private def specificityAt (before after : SpecificRange) : Ordering :=
  compare (before.matching * after.possible) (after.matching * before.possible)

private def dependencyOrder (prepared : Prepared) : Except String (Array Occurrence) := do
  let mut counts : Std.HashMap Occurrence Nat := prepared.reverse.map (fun _ links => links.size)
  for (key, _) in prepared.forward.toArray do
    unless counts.contains key do counts := counts.insert key 0
  let mut ready := counts.toArray.filterMap (fun (key, count) => if count == 0 then some key else none)
  let mut cursor := 0
  while cursor < ready.size do
    let some key := ready[cursor]? | throw "invalid topological cursor"
    cursor := cursor + 1
    for edge in prepared.forward[key]?.getD #[] do
      let next := edge.observed.consumer
      let some (count + 1) := counts[next]? | throw "unexpected dependency endpoint"
      counts := counts.insert next count
      if count == 0 then ready := ready.push next
  unless ready.size == counts.size do throw "cyclic provenance in the frozen graph"
  return ready

/-- A predecessor contributes only if a qualifying condition can reach it.
The common prerequisites at a join are the intersection of those alternatives.
The implicit entry to any condition makes all earlier visits optional there. -/
private def allPathOccurrences (prepared : Prepared) (order : Array Occurrence)
    (conditions : List Occurrence) (terminal : Occurrence) (relevant : Occurrence → Bool) :
    Std.HashSet Occurrence := Id.run do
  let roots := Std.HashSet.ofList conditions
  let mut common : Std.HashMap Occurrence (Std.HashSet Occurrence) := {}
  for key in order do
    unless relevant key do continue
    if roots.contains key then
      common := common.insert key (Std.HashSet.ofList [key])
    else
      let preceding := (prepared.reverse[key]?.getD #[]).filterMap
        (fun link => common[link.observed.producer]?)
      if let some first := preceding[0]? then
        let necessary := (preceding.extract 1 preceding.size).foldl
          (fun shared parent => shared.filter parent.contains) first
        common := common.insert key (necessary.insert key)
  return (common[terminal]?.getD {}).erase terminal

private def prerequisiteRanges (prepared : Prepared) (order : Array Occurrence) (database : String)
    (observed : Array ObservationTerms) (query : List String) (limit : Nat) : Except String (Array Range) := do
  let results := anchors query observed (·.result) prepared.reverse.contains
  let mut ranges : Std.HashSet Range := {}
  for terminal in results do
    let incoming ← visit prepared .reverse [terminal] limit
    let conditions := anchors query observed (·.input) (fun key =>
      prepared.forward.contains key && incoming.reached.contains key)
    let required := allPathOccurrences prepared order conditions terminal incoming.reached.contains
    for key in required.toArray do
      let whenRemoved ← visit prepared .reverse [terminal] limit (· != key)
      unless !conditions.any whenRemoved.reached.contains do
        throw "reported prerequisite has an independent alternate route"
      for read in prepared.originals[key]?.getD #[] do
        if read.binding.database == database then ranges := ranges.insert read.source
  return ranges.toArray

/-- The first whole tie group whose union covers any original alternative.
The ordering is frozen before the grading coordinates are applied. -/
private def firstComplete (ranges : Array SpecificRange) (order : SpecificRange → SpecificRange → Ordering)
    (alternatives : Array Range) : Option Nat := Id.run do
  let fits := fun count => alternatives.any fun source =>
    covered source ((ranges.extract 0 count).map (·.source))
  unless fits ranges.size do return none
  let mut left := 1
  let mut right := ranges.size
  while left < right do
    let middle := (left + right) / 2
    if fits middle then right := middle else left := middle + 1
  let some last := ranges[left-1]? | return none
  while left < ranges.size && (ranges[left]?.any (fun range => order last range == .eq)) do
    left := left + 1
  return some left

private def specificityFixture : IO Unit := do
  let file : File := ⟨"observed", String.ofList (List.replicate 64 'a'), 1024⟩
  let root := occurrence "input"
  let first := occurrence "first alternative"
  let second := occurrence "second alternative"
  let converge := occurrence "common observation"
  let terminal := occurrence "result"
  let facts := #[transfer root first (.file file) 1, transfer root second (.file file) 2,
    transfer first converge (.file file) 3, transfer second converge (.file file) 4,
    transfer converge terminal (.file file) 5]
  let prepared := facts.foldl Prepared.add {}
  let order ← IO.ofExcept (dependencyOrder prepared)
  let expected := Std.HashSet.ofList [root, converge]
  let found := allPathOccurrences prepared order [root] terminal (fun _ => true)
  check (found.size == expected.size && found.toArray.all expected.contains)
    "alternative paths did not share the same prerequisites"
  for key in order do
    unless key == terminal do
      let ignored ← IO.ofExcept (visit prepared .reverse [terminal] 64 (· != key))
      check (found.contains key == !ignored.reached.contains root) "prerequisites diverged from deleting a vertex"
  let cyclic := prepared.add (transfer converge root (.file file) 6)
  check (!(dependencyOrder cyclic).isOk) "cyclic input supplied a topological order"
  let lineRange := fun n => (⟨.file file, n, n⟩ : Range)
  let ranks : Array SpecificRange := #[⟨lineRange 1, 1, 2⟩, ⟨lineRange 2, 2, 4⟩, ⟨lineRange 3, 1, 4⟩]
  check (firstComplete ranks specificityAt #[lineRange 1] == some 2 &&
    firstComplete ranks specificityAt #[lineRange 3] == some 3 &&
    firstComplete ranks specificityAt #[lineRange 4] == none)
    "changing arbitrary order inside one tie changed its first complete tier"
  IO.println (Json.mkObj [("diamondMatchesVertexDeletion", toJson true),
    ("cycleRejected", toJson true), ("rationalsKeepWholeTies", toJson true)]).compress

private def reportSpecificity (database questions wording manifest historical : System.FilePath) : IO Unit := do
  let source ← DB.PageMap.pin database
  let some shared ← Index.openShared? source | throw (IO.userError "prepared shared index is unavailable")
  let facts ← Index.allFacts shared.index
  let prepared := facts.foldl Prepared.add {}
  let edgeCount := prepared.forward.toArray.foldl (fun count (_, links) => count + links.size) 0
  let observed ← observationTerms source
  let available ← IO.ofExcept (witnessesFor prepared source.head.identity observed edgeCount)
  let order ← IO.ofExcept (dependencyOrder prepared)
  let questions ← frozenQuestions source questions wording
  let ranked ← questions.mapM fun (topic, label, prompt) => do
    let found ← IO.ofExcept (querySpecificity prepared source.head.identity observed available (words prompt) (2 * edgeCount))
    let bySupport := found.qsort (fun a b => supportAt a b == .gt)
    let bySpecificity := found.qsort (fun a b => specificityAt a b == .gt)
    let prerequisites ← IO.ofExcept (prerequisiteRanges prepared order source.head.identity observed (words prompt) edgeCount)
    return (topic, label, Sha256.hex prompt.toUTF8, bySupport, bySpecificity, prerequisites)
  -- Only the auditor reads the delivery labels.
  let frozen ← IO.ofExcept (Json.parse (← IO.FS.readFile manifest))
  let stored : Json ← field frozen "storedOriginals"
  check (stored.getObjValD "head" == toJson source.head) "original labels do not match the publication"
  let topics : Array Json ← field stored "topics"
  let previous ← IO.ofExcept (Json.parse (← IO.FS.readFile historical))
  let baseline : Array Json ← field previous "probes"
  let manifestSha ← Sha256.hex <$> IO.FS.readBinFile manifest
  check (previous.getObjValD "frozenManifestSha256" == toJson manifestSha) "previous run used different labels"
  let rows ← ranked.mapM fun (topic, label, prompt, bySupport, bySpecificity, prerequisites) => do
    let #[prior] := baseline.filter (fun row => row.getObjValD "promptSha256" == toJson prompt &&
        row.getObjValD "topic" == toJson topic) | throw (IO.userError "missing paired hook")
    let #[frozenTopic] := topics.filter (fun row => row.getObjValD "topic" == toJson topic) |
      throw (IO.userError "missing frozen topic")
    let coverage : Json ← field prior "coverage"
    let missing : Array (List String) ← field coverage "missing"
    let items : Json ← field frozenTopic "items"
    let units : Array Json ← field items "units"
    let results ← units.mapM fun unit => do
      let names : List String ← field unit "names"
      let alternatives : Array Range ← field unit "alternatives"
      check (!alternatives.isEmpty && alternatives.all Range.valid) "invalid frozen alternatives"
      let support := firstComplete bySupport supportAt alternatives
      let specificity := firstComplete bySpecificity specificityAt alternatives
      check (support.isSome == specificity.isSome) "rank ordering changed the evidence domain"
      return Json.mkObj [("names", toJson names), ("missingFromHook", toJson (missing.contains names)),
        ("supportPrefix", toJson support), ("specificityPrefix", toJson specificity),
        ("onAllPaths", toJson (alternatives.any fun range => covered range prerequisites))]
    return Json.mkObj [("topic", toJson topic), ("wording", toJson label), ("promptSha256", toJson prompt),
      ("ranges", toJson bySupport.size), ("prerequisiteRanges", toJson prerequisites.size), ("units", toJson results)]
  check ((← DB.PageMap.pin database).head == source.head) "source changed during specificity audit"
  IO.println (Json.mkObj [("source", toJson source.head), ("index", toJson shared.index.head),
    ("sourceRangesWithResults", toJson available.size), ("facts", toJson facts.size), ("pairs", toJson rows)]).compress

private def rangesAt (prepared : Prepared) (database : String) (occurrences : Array Occurrence) : Array Range :=
  (occurrences.flatMap fun key => (prepared.originals[key]?.getD #[]).filterMap fun read =>
    if read.binding.database == database then some read.source else none).toList.eraseDups.toArray

private structure AnchorTrial where
  topic : Nat
  wording : String
  prompt : String
  conditions : Nat
  results : Nat
  interior : Array Range
  conditionReach : Array Range
  resultReach : Array Range
  terminals : Array Range
  resultScoped : Array Range

/-- Run the paired anchor trial on one prepared snapshot. Original questions
and their fixed wording variants both use the same graph and query rule. -/
private def measureResultAnchors (database questions wording manifest historical : System.FilePath) : IO Unit := do
  let source ← DB.PageMap.pin database
  let some shared ← Index.openShared? source | throw (IO.userError "prepared shared index is unavailable")
  let facts ← Index.allFacts shared.index
  let prepared := facts.foldl Prepared.add {}
  let transfers := prepared.forward.toArray.foldl (fun count (_, links) => count + links.size) 0
  let terms ← observationTerms source
  let keyedRoot := toJson (source.head.root.map (·.checksum))
  let prompts ← frozenQuestions source questions wording
  let mut cases : Array AnchorTrial := #[]
  for (topic, label, prompt) in prompts do
    let input := words prompt
    let conditions := anchors input terms (·.input) prepared.forward.contains
    let results := anchors input terms (·.result) prepared.reverse.contains
    let found ← IO.ofExcept (reads prepared source.head.identity conditions results (2*transfers))
    let members ← IO.ofExcept (join prepared conditions results (2*transfers))
    let forward ← IO.ofExcept (visit prepared .forward conditions transfers)
    let backward ← IO.ofExcept (visit prepared .reverse results transfers)
    let perResult ← IO.ofExcept (resultScopedReads prepared source.head.identity input terms results (2*transfers))
    let ranges := rangesAt prepared source.head.identity
    let terminalKeys := members.filterMap fun member =>
      let key := member.edge.observed.consumer
      if results.contains key then some key else none
    cases := cases.push {
      topic, wording := label, prompt := Sha256.hex prompt.toUTF8
      conditions := conditions.length, results := results.length
      interior := (found.map (·.original.source)).toList.eraseDups.toArray
      conditionReach := ranges (forward.reached.toArray.map Prod.fst)
      resultReach := ranges (backward.reached.toArray.map Prod.fst)
      terminals := ranges terminalKeys
      resultScoped := (perResult.map (·.source)).toList.eraseDups.toArray }
  -- Labels and the earlier hook outcome cannot affect retrieval.
  let manifestSha ← Sha256.hex <$> IO.FS.readBinFile manifest
  let spec ← IO.ofExcept (Json.parse (← IO.FS.readFile manifest))
  let frozen : Json ← field spec "storedOriginals"
  check (frozen.getObjValD "head" == toJson source.head) "grading source differs from the pinned source"
  let topics : Array Json ← field frozen "topics"
  let comparison ← IO.ofExcept (Json.parse (← IO.FS.readFile historical))
  let baseline : Array Json ← field comparison "probes"
  let priorGraph : Json ← field comparison "graph"
  let priorManifest : String ← field comparison "frozenManifestSha256"
  check (priorManifest == manifestSha &&
    priorGraph.getObjValD "root" == keyedRoot && priorGraph.getObjValD "facts" == toJson facts.size)
    "historical comparison used a different grading manifest or graph"
  let rows ← cases.mapM fun item => do
    let #[prior] := baseline.filter (fun row => row.getObjValD "promptSha256" == toJson item.prompt) |
      throw (IO.userError "prior hook does not match the frozen prompt")
    let #[spec] := topics.filter (fun row => row.getObjValD "topic" == toJson item.topic) |
      throw (IO.userError "frozen topic is missing")
    check (prior.getObjValD "topic" == toJson item.topic) "prior topic differs"
    let items : Json ← field spec "items"
    let units : Array Json ← field items "units"
    let coverage : Json ← field prior "coverage"
    let missing : Array (List String) ← field coverage "missing"
    let witnesses ← units.mapM fun unit => do
      let names : List String ← field unit "names"
      let alternatives : Array Range ← field unit "alternatives"
      check (!alternatives.isEmpty && alternatives.all Range.valid) "invalid grading alternatives"
      return (names, alternatives)
    let covers := fun ranges alternatives => alternatives.any (fun target => covered target ranges)
    let reached := fun ranges => witnesses.filterMap fun (names, alternatives) =>
      if covers ranges alternatives then some names else none
    let matched := reached item.interior
    let missed := witnesses.filterMap fun (names, alternatives) =>
      if missing.contains names then
        some <| Json.mkObj [("names", toJson names), ("conditionSide", toJson (covers item.conditionReach alternatives)),
          ("resultSide", toJson (covers item.resultReach alternatives)),
          ("interior", toJson (covers item.interior alternatives)),
          ("resultScoped", toJson (covers item.resultScoped alternatives)),
          ("withResultEndpoints", toJson (covers (item.interior ++ item.terminals) alternatives))]
      else none
    return Json.mkObj [("topic", toJson item.topic), ("wording", toJson item.wording), ("promptSha256", toJson item.prompt),
      ("conditionAnchors", toJson item.conditions), ("resultAnchors", toJson item.results),
      ("readRanges", toJson item.interior.size), ("terminalRanges", toJson item.terminals.size),
      ("resultScopedRanges", toJson item.resultScoped.size),
      ("reached", toJson matched), ("historicalBodyMisses", toJson missing),
      ("reachedHistoricalMisses", toJson (missing.filter matched.contains)),
      ("resultScopedHistoricalMisses", toJson (missing.filter (reached item.resultScoped).contains)), ("missed", toJson missed)]
  check ((← DB.PageMap.pin database).head == source.head) "source moved during result-anchor trial"
  IO.println (Json.mkObj [("source", toJson source.head), ("index", toJson shared.index.head),
    ("facts", toJson facts.size), ("observationTerms", toJson terms.size), ("pairs", toJson rows)]).compress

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
  | ["check-specificity"] => specificityFixture
  | ["prepare-graph", database] => do
    let source ← DB.PageMap.pin (.mk database)
    let result ← Build.refresh source .database
    IO.println (toJson result).compress
  | ["result-anchors", database, questions, wording, manifest, historical] =>
    measureResultAnchors (.mk database) (.mk questions) (.mk wording) (.mk manifest) (.mk historical)
  | ["export-result-scopes", database, questions, wording, output] =>
    exportScoped (.mk database) (.mk questions) (.mk wording) (.mk output)
  | ["result-specificity", database, questions, wording, manifest, historical] =>
    reportSpecificity (.mk database) (.mk questions) (.mk wording) (.mk manifest) (.mk historical)
  | [database, manifest] => measure (.mk database) (.mk manifest) none
  | [database, manifest, probes] => measure (.mk database) (.mk manifest) (some (.mk probes))
  | _ => throw (IO.userError "expected a fixture, prepare-graph DATABASE, or a frozen audit input")

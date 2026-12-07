module

public import Eggshell.Retrieval.Synapses.SynapseIndex
public import Eggshell.DB.SourceDelta

@[expose] public section

namespace Eggshell.Synapses.Build
open Lean DB Persistence.Store _root_.Eggshell.Synapses.Extraction

/-- This adapter reads a pinned native publication. No export, tool execution,
or model is involved; unsupported observations remain unlocated. -/
def identities (edge : OutcomeEdge) : Array Occurrence := Provenance.identities edge

def document (reader : NodeReader snapshot) (id : Nat) : IO Document := Provenance.document reader id

structure Entry where
  id : Nat
  work : Nat

/-- The candidate directory supplies headers only, not window lists or bodies. -/
def entries (snapshot : PageMap.Snapshot) : IO (Array Entry) := do
  let mut result := #[]
  for (ordinal, id) in ← directory snapshot "searchCandidate" do
    let located ← locateOutcome snapshot id
    unless (← getNat snapshot.get (key "member" id)) == ordinal &&
        (← getNat snapshot.get (key "candidate" id)) == 1 do
      throw (IO.userError "synaptic candidate is not a live original owner")
    result := result.push ⟨id, located.header.work⟩
  return result

def topology (snapshot : PageMap.Snapshot) : IO (Std.HashMap Nat (Array Nat)) := do
  let mut result := {}
  for header in ← allHeaders snapshot do
    result := result.insert header.2.header.parent
      (result[header.2.header.parent]?.getD #[] ++ header.2.header.children.toArray)
  return result

def closure (edges : Std.HashMap Nat (Array Nat)) (roots : Array Nat) : Std.HashSet Nat := Id.run do
  let mut seen := {}
  let mut queue := roots
  let mut position := 0
  while position < queue.size do
    let current := queue[position]!
    position := position + 1
    if seen.contains current then continue
    seen := seen.insert current
    queue := queue ++ edges[current]?.getD #[]
  return seen

def reverse (edges : Std.HashMap Nat (Array Nat)) : Std.HashMap Nat (Array Nat) :=
  edges.fold (fun result parent children => children.foldl
    (fun result child => result.insert child (result[child]?.getD #[] |>.push parent)) result) {}

structure Changes where
  owners : Std.HashSet Nat := {}
  works : Std.HashSet Nat := {}
  removed : Bool := false

/-- Follow exact parent heads, not revision counters. A non-ancestor cache
requires an explicit rebuild rather than a fabricated incremental update. -/
def changes (snapshot : PageMap.Snapshot) (saved : PageMap.Head) : IO (Option Changes) := do
  if saved.identity != snapshot.head.identity || saved.authority != snapshot.head.authority then return none
  let mut current := snapshot.head
  let mut result : Changes := {}
  while current != saved do
    if current.revision ≤ saved.revision then return none
    let publication ← readPublication snapshot current.revision
    result := {result with removed := result.removed || !publication.change.removed.isEmpty}
    for id in publication.change.added ++ publication.change.removed do
      let frame ← readFrame snapshot snapshot.get id
      if let some header := OutcomeHeader.fromFrame? frame then
        result := {result with owners := result.owners.insert id, works := result.works.insert header.work}
      if let some header := AllHeader.fromFrame? frame then
        result := {result with works := result.works.insert header.parent}
      if let .apply .receipt references := frame.frame then
        if let some fields := SourceEvidence.receiptFields? references then
          if (← readNode snapshot snapshot.get fields.marker) == .text SourceEvidence.receiptMarker &&
              (← readNode snapshot snapshot.get fields.purpose) == .text SourceEvidence.receiptPurpose then
            let some owner := OutcomeHeader.fromFrame? (← readFrame snapshot snapshot.get fields.owner) |
              throw (IO.userError "source receipt does not refer to an original Outcome frame")
            result := {result with
              owners := result.owners.insert fields.owner
              works := result.works.insert owner.work}
    current := publication.parent
  return some result

def retain (readOwners answers : Std.HashSet String) (keepConsumption : Bool) : Fact → Bool
  | .read read => !readOwners.contains read.binding.owner
  | .supports support => !readOwners.contains support.read.binding.owner && !answers.contains support.claim.answer
  | .coquoted (.answer _ answer) _ => !answers.contains answer
  | .coquoted (.claim claim) _ => !answers.contains claim.answer
  | .consumed _ => keepConsumption
  | .used _ => false

theorem retained_support_independent (reads answers : Std.HashSet String) (keep : Bool) (support : Support)
    (retained : retain reads answers keep (.supports support) = true) :
    reads.contains support.read.binding.owner = false ∧ answers.contains support.claim.answer = false := by
  simpa [retain, Bool.and_eq_true] using retained

theorem usage_never_enters_shared_rebuild (reads answers : Std.HashSet String) (keep : Bool) (usage : Usage) :
    retain reads answers keep (.used usage) = false := rfl

/-- Maintenance postings select exactly the shared facts discarded by a full
refresh at the same source publication. The read inventory is for extraction. -/
def retires (database : String) (reads answers : Std.HashSet String) (keep : Bool) :
    Index.Key → Bool
  | .owner db owner | .dependentRead db owner => db == database && reads.contains owner
  | .answerFacts db answer => db == database && answers.contains answer
  | .allConsumption => !keep
  | _ => false

theorem retirement_postings_exact (database : String) (reads answers : Std.HashSet String)
    (keep : Bool) (fact : Fact) (shared : Index.Scope.shared.accepts fact = true)
    (origin : Index.belongs database fact = true) :
    (Index.maintenanceAddresses fact).any (retires database reads answers keep) =
      !retain reads answers keep fact := by
  cases fact with
  | read read => simp_all [Index.maintenanceAddresses, Index.belongs, retires, retain]
  | supports support =>
    simp_all [Index.maintenanceAddresses, Index.belongs, retires, retain, Bool.not_and]
  | coquoted group range =>
    cases group <;> simp_all [Index.maintenanceAddresses, Index.belongs, retires, retain]
  | consumed edge => simp [Index.maintenanceAddresses, retires, retain]
  | used usage => rw [Index.shared_rejects_usage] at shared; contradiction

/-- An incremental publication sorts only facts it is going to insert.
Previously published facts need no interchange representation here. -/
def additions (graph : Graph) (previous : Std.HashSet Fact) : Array Fact :=
  (graph.facts.toArray.filter (!previous.contains ·)).mergeSort
    (fun a b => (toJson a).compress ≤ (toJson b).compress)

theorem additions_exact (graph : Graph) (previous : Std.HashSet Fact) (fact : Fact) :
    fact ∈ additions graph previous ↔ fact ∈ graph.facts ∧ previous.contains fact = false := by
  unfold additions
  rw [Array.mergeSort_perm.mem_iff, Array.mem_filter]
  simp

structure Result where
  mode : String
  source : PageMap.Head
  index : PageMap.Head
  candidates : Nat := 0
  hydrated : Nat := 0
  consumptionRebuilt : Bool := false
  provenanceOriginals : Nat := 0
  provenanceIgnored : Nat := 0
  provenanceGroupsReplayed : Nat := 0
  provenanceGroupsReused : Nat := 0
  answers : Nat := 0
  unsupported : Nat := 0
  facts : Nat := 0
  priorFactsRead : Nat := 0
  priorFactsMs : Nat := 0
  extractionMs : Nat := 0
  publicationMs : Nat := 0
  elapsedMs : Nat := 0
  deriving ToJson

structure ReplayBasis where
  count : Nat
  changed : Std.HashSet Nat

def ReplayBasis.changedOrigin (basis : ReplayBasis) (row : Provenance.Stored) : Bool :=
  row.ordinal ≥ basis.count || basis.changed.contains row.origin.owner

theorem reused_origin_is_older_and_unchanged (basis : ReplayBasis) (row : Provenance.Stored)
    (unchanged : basis.changedOrigin row = false) :
    row.ordinal < basis.count ∧ basis.changed.contains row.origin.owner = false := by
  simpa [ReplayBasis.changedOrigin, Bool.or_eq_false_iff, Nat.not_le] using unchanged

def replayBasisKey : String := "provenance-replay-source"

def replayKey (group : String) : String := "provenance-group:" ++ Index.contentKey group

structure ReplayGroup where
  group : String
  facts : Array String
  deriving ToJson, FromJson

def replayGroupBytes : Nat := 2*1024*1024

def savedReplayBasis (source index : PageMap.Snapshot)
    (records : Array Provenance.Stored) : IO (Option ReplayBasis) := do
  let some raw ← index.get replayBasisKey | return none
  let before ← Index.decode (α := PageMap.Head) raw
  let some _ ← SourceDelta.read? source before | return none
  let some history ← PageMap.HistoryReader.make? source before | return none
  let old ← Provenance.state history.snapshot
  let extension ← match records[old.count]? with
    | some next => pure (next.previous == old.digest)
    | none => do pure (old == (← Provenance.state source))
  unless extension do throw (IO.userError "original provenance no longer extends the prepared replay")
  let some delta ← changes source before | return none
  return some ⟨old.count,delta.owners⟩

def replayGroup? (index : PageMap.Snapshot) (group : String) (records : Array Provenance.Stored)
    (previous : Std.HashMap String Fact) : IO (Option (Array Fact)) := do
  let tag := replayKey group
  let some size ← index.get (key tag 0) | return none
  unless (← IO.ofExcept (payloadSize (some size))) ≤ replayGroupBytes do
    throw (IO.userError "oversized stored provenance replay")
  let raw ← readChunks index index.get tag 0
  let some text := String.fromUTF8? raw | throw (IO.userError "invalid provenance replay encoding")
  let ready : ReplayGroup ← IO.ofExcept (Json.parse text >>= fromJson?)
  unless ready.group == group do throw (IO.userError "provenance replay belongs to a different group")
  let intervals := Std.HashMap.ofList (records.toList.map fun row => (row.origin.occurrence,row.origin))
  let mut facts := #[]
  for key in ready.facts do
    -- Journal replay can replace a consumer's portable facts. Its shared
    -- result never stands in for a missing content-addressed portable fact.
    let some (.consumed edge) := previous[key]? | return none
    unless (intervals[edge.consumer]?.map (·.started)) == some edge.consumerStart &&
        (intervals[edge.producer]?.map (·.finished)) == some edge.producerFinish do
      throw (IO.userError "provenance replay disagrees with its original intervals")
    facts := facts.push (.consumed edge)
  return some facts

structure Replay where
  facts : Array Fact := #[]
  writes : Array ReplayGroup := #[]
  originals : Nat := 0
  ignored : Nat := 0
  reused : Nat := 0
  prepared : Bool := false

/-- Validate the portable metadata once, then read bodies only in groups
with appended intervals or changed owners and source receipts. A replay
never crosses its clock, session or turn boundary. -/
def replayConsumption (source : PageMap.Snapshot) (previous : Option PageMap.Snapshot)
    (facts : Std.HashMap String Fact) : IO Replay := do
  let records ← Provenance.records source
  let basis ← previous.bindM fun index => savedReplayBasis source index records
  let groups := records.foldl (fun (groups : Std.HashMap String (Array Provenance.Stored)) row =>
    let group := row.origin.group
    groups.insert group ((groups[group]?.getD #[]).push row)) {}
  let mut result : Replay := {prepared := true}
  for (group, members) in groups.toArray do
    if let some index := previous then
      if basis.any (fun before => !members.any before.changedOrigin) then
        if let some cached ← replayGroup? index group members facts then
          result := {result with facts := result.facts ++ cached,reused := result.reused+1}
          continue
    let computed ← Provenance.deriveRecords source members
    let facts := computed.graph.facts.toArray
    result := {result with
      facts := result.facts ++ facts
      writes := result.writes.push ⟨group,facts.map Index.factName⟩
      originals := result.originals+computed.originals
      ignored := result.ignored+computed.ignored}
  return result

/-- Group replay and its complete source basis commit with the shared facts.
An uncached oversized group is replayed on demand. -/
def Replay.stage (replay : Replay) (source : PageMap.Head) (writer : PageMap.Writer) : IO Unit := do
  unless replay.prepared do return
  for group in replay.writes do
    let tag := replayKey group.group
    let bytes := (toJson group).compress.toUTF8
    if bytes.size ≤ replayGroupBytes then putChunks writer tag 0 bytes
    else writer.put (key tag 0) none
  writer.put replayBasisKey (some (← Index.checkedBytes source))

structure Documents (snapshot : PageMap.Snapshot) where
  reader : NodeReader snapshot
  cache : IO.Ref (Std.HashMap Nat Document)
  catalogs : IO.Ref (Std.HashMap Nat ObservationContext.Catalog)

def Documents.get (documents : Documents snapshot) (id : Nat) : IO Document := do
  if let some doc := (← documents.cache.get)[id]? then return doc
  let doc ← document documents.reader id
  documents.cache.modify (·.insert id doc)
  return doc

def Documents.catalog (documents : Documents snapshot) (id : Nat) : IO ObservationContext.Catalog := do
  if let some catalog := (← documents.catalogs.get)[id]? then return catalog
  let doc ← documents.get id
  let catalog := (ObservationContext.recorded snapshot.head.identity doc).getD {}
  documents.catalogs.modify (·.insert id catalog)
  return catalog

def ownerId? (snapshot : PageMap.Snapshot) (owner : String) : IO (Option Nat) := do
  let some checked := Persistence.SelectionKey.check? owner |
    throw (IO.userError "noncanonical synaptic owner locator")
  let ids ← getIds snapshot.get ("owner:" ++ toString checked.digest)
  let live ← ids.filterM fun id => return (← snapshot.get (key "member" id)).isSome
  match live with
  | [] => return none
  | [id] => return some id
  | _ => throw (IO.userError "ambiguous synaptic owner locator")

/-- Scheduling probe only: bounded metadata reads and no directory creation. -/
def required (snapshot : PageMap.Snapshot) (storage : Sidecar.Storage) : IO Bool := do
  return (← Index.open? snapshot storage .shared).isNone

structure PriorFacts where
  reader : Option Index.Reader
  reads : IO.Ref Nat
  elapsedMs : IO.Ref Nat

def PriorFacts.lookup (prior : PriorFacts) (key : Index.Key) : IO (Array Fact) := do
  let some reader := prior.reader | return #[]
  let started ← IO.monoMsNow
  let facts ← reader.maintenanceFacts key
  let finished ← IO.monoMsNow
  prior.reads.modify (· + facts.size)
  prior.elapsedMs.modify (· + (finished-started))
  return facts

/-- The background extractor keeps only metadata between publications. A new
answer hydrates its cited original reads, never every unrelated source body. -/
def refresh (snapshot : PageMap.Snapshot) (storage : Sidecar.Storage) : IO Result := do
  let started ← IO.monoMsNow
  if let some ready ← Index.open? snapshot storage .shared then
    return {
      mode := "warm", source := snapshot.head, index := ready.index.head
      facts := ready.manifest.facts, elapsedMs := (← IO.monoMsNow) - started}
  let path ← Index.directory snapshot storage .shared
  let previous ← PageMap.open? path
  let metadata ← previous.bindM Index.manifest?
  let compatible := metadata.filter fun value => value.implementation == Index.implementation && value.scope == .shared
  let delta ← compatible.bindM fun value => changes snapshot value.source
  let incremental := delta.isSome
  let extractionStart ← IO.monoMsNow
  let previousReader := if incremental then
    previous.bind fun index => compatible.map fun manifest => ({index, manifest} : Index.Reader)
    else none
  let prior : PriorFacts := ⟨previousReader, ← IO.mkRef 0, ← IO.mkRef 0⟩
  let database := snapshot.head.identity
  let catalog ← entries snapshot
  let all ← topology snapshot
  let changed := delta.getD {}
  let affectedWorks := closure (reverse all) changed.works.toArray
  let documents : Documents snapshot := ⟨← NodeReader.new snapshot, ← IO.mkRef {}, ← IO.mkRef {}⟩
  let mut readOwners := #[]
  let mut answerOwners := #[]
  let mut retiredReads : Std.HashSet String := {}
  let mut retiredAnswers : Std.HashSet String := {}
  let mut unsupported := 0
  for entry in catalog do
    if !incremental || changed.owners.contains entry.id || affectedWorks.contains entry.work then
      let doc ← documents.get entry.id
      if doc.native then
        if !incremental || changed.owners.contains entry.id then readOwners := readOwners.push entry
      else
        answerOwners := answerOwners.push entry
        retiredAnswers := retiredAnswers.insert doc.owner
  -- Retired original owners are absent from the current candidate directory.
  for id in changed.owners do
    let value ← readNode snapshot snapshot.get id
    retiredReads := retiredReads.insert (Persistence.selectionKey value)
    retiredAnswers := retiredAnswers.insert (Persistence.selectionKey value)
  -- A source retraction also invalidates its former answer/coquotation groups.
  let mut retired : Std.HashSet Fact := {}
  for owner in retiredReads do
    for fact in ← prior.lookup (.owner database owner) do retired := retired.insert fact
    for fact in ← prior.lookup (.dependentRead database owner) do
      if let .supports support := fact then
        retiredAnswers := retiredAnswers.insert support.claim.answer
  for answer in retiredAnswers do
    for fact in ← prior.lookup (.answerFacts database answer) do retired := retired.insert fact
    if let some id ← ownerId? snapshot answer then
      if !answerOwners.any (·.id == id) && catalog.any (·.id == id) then
        let doc ← documents.get id
        if !doc.native then
          let entry := catalog.find? (·.id == id)
          if let some entry := entry then answerOwners := answerOwners.push entry
  let stamp := (toJson (← Provenance.stamp snapshot)).compress.toUTF8
  let previousStamp ← previous.bindM (·.get "provenance")
  -- A new answer does not change previously observed call order or row
  -- projections. Reuse those facts only if their origin stamp and source
  -- metadata are unchanged; otherwise replay from the pinned originals.
  let keepConsumption := incremental && readOwners.isEmpty && !changed.removed && previousStamp == some stamp
  let mut graph := Graph.empty
  for entry in readOwners do
    let catalog ← documents.catalog entry.id
    if catalog.located.isEmpty then unsupported := unsupported+1
    for read in catalog.reads do graph ← IO.ofExcept (graph.insert (.read read))
  let reads : Array Read ← if answerOwners.isEmpty then pure #[] else do
    let available := (← prior.lookup .allReads).filter (retain retiredReads retiredAnswers keepConsumption)
    pure ((available ++ graph.facts.toArray).filterMap fun fact =>
      match fact with | .read read => some read | _ => none)
  let byQuote := reads.foldl (fun (map : Std.HashMap String (Array Read)) read =>
    read.quotations.foldl (fun map digest =>
      map.insert digest (map[digest]?.getD #[] |>.push read)) map) {}
  let mut workIds : Std.HashMap String Nat := {}
  for entry in catalog do
    if let some doc := (← documents.cache.get)[entry.id]? then workIds := workIds.insert doc.work entry.work
  -- Resolve only recorded read owners whose metadata was reused.
  let mut readIds : Std.HashMap String Nat := {}
  for read in reads do
    if readIds.contains read.binding.owner then continue
    if let some id ← ownerId? snapshot read.binding.owner then
      let located ← locateOutcome snapshot id
      workIds := workIds.insert read.binding.work located.header.work
      readIds := readIds.insert read.binding.owner id
  for entry in answerOwners do
    let doc ← documents.get entry.id
    let route := closure all #[entry.work]
    let available := reads.filter fun read => (workIds[read.binding.work]?).any route.contains
    let files := available.foldl (fun files read =>
      (read.source.file?.map files.insert).getD files) ({} : Std.HashSet File)
    let some raw := doc.source | unsupported := unsupported + 1; continue
    let .ok decoded := layout raw | unsupported := unsupported + 1; continue
    let paragraphs := citedParagraphs decoded.text files.toArray
    let citations := paragraphs.flatMap (·.ranges)
    let needed := available.filter fun read => citations.any (fun cited =>
      (cited.intersection? read.source).isSome)
    let quoteKeys := decoded.text.splitOn "\n\n" |>.toArray.flatMap fun paragraph =>
      (Quotes.extract paragraph).map (fun quote => Quotes.digest quote.text)
    let quoted := quoteKeys.foldl (fun (set : Std.HashSet Read) digest =>
      (byQuote[digest]?.getD #[]).foldl (fun set read =>
        if (workIds[read.binding.work]?).any route.contains then set.insert read else set) set) {}
    let mut located := #[]
    let mut spellings := #[]
    let mut seen : Std.HashSet Nat := {}
    for read in needed ++ quoted.toArray do
      let some id := readIds[read.binding.owner]? | continue
      if seen.contains id then continue
      seen := seen.insert id
      let catalog ← documents.catalog id
      located := located ++ catalog.located
      -- Rehydrate and compare the exact spelling, rather than trusting a
      -- digest or persisted index text as evidence of the original quote.
      spellings := spellings ++ catalog.quotations.filter (fun item => quoted.contains item.read)
    match addCitedParagraphs snapshot.head.identity doc decoded paragraphs located graph with
    | .ok next => graph := next
    | .error _ => unsupported := unsupported + 1
    match ObservationContext.addQuotedAnswer snapshot.head.identity doc spellings graph with
    | .ok next => graph := next
    | .error _ => unsupported := unsupported + 1
  let (portable, retiring) ← if keepConsumption then pure (({} : Replay), retired) else do
    let priorConsumption ← prior.lookup .allConsumption
    let known := priorConsumption.foldl (fun (table : Std.HashMap String Fact) fact =>
      table.insert (Index.factName fact) fact) {}
    let replay ← replayConsumption snapshot (previousReader.map (·.index)) known
    pure (replay, priorConsumption.foldl Std.HashSet.insert retired)
  graph ← IO.ofExcept (portable.facts.foldlM Graph.insert graph)
  let publishStart ← IO.monoMsNow
  let (head, facts) ← if incremental then
      Index.commitDelta snapshot storage .shared (compatible.map (·.source)) {
        removed := retiring.toArray.filter (!graph.facts.contains ·)
        added := additions graph retiring } (portable.stage snapshot.head)
    else do
      let head ← Index.replace snapshot storage .shared graph.snapshot (portable.stage snapshot.head)
      pure (head, graph.evidenceCount)
  let finished ← IO.monoMsNow
  let priorFactsMs ← prior.elapsedMs.get
  return {
    mode := if incremental then "incremental" else "rebuild", source := snapshot.head, index := head
    candidates := catalog.size, hydrated := (← documents.cache.get).size, answers := answerOwners.size,
    consumptionRebuilt := !keepConsumption,provenanceOriginals := portable.originals,provenanceIgnored := portable.ignored,
    provenanceGroupsReplayed := portable.writes.size,provenanceGroupsReused := portable.reused,
    unsupported, facts, priorFactsRead := (← prior.reads.get), priorFactsMs
    extractionMs := publishStart-extractionStart-priorFactsMs, publicationMs := finished-publishStart
    elapsedMs := finished-started}

end Eggshell.Synapses.Build

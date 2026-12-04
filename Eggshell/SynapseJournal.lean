module

public import Eggshell.SynapseBuild
public import Eggshell.SynapseUsage
public import Eggshell.PluginModel

@[expose] public section

namespace Eggshell.Synapses.Journal
open Lean DB Persistence.Store _root_.Eggshell.Synapses.Extraction

structure Clock where
  domain : String
  nanos : Nat
  deriving BEq, ToJson, FromJson

structure IndexAt where
  head : PageMap.Head
  storage : Sidecar.Storage
  producer : String
  deriving BEq, ToJson, FromJson

/-- Captured before the current PreToolUse can deliver anything. Unconfirmed
offers make missing-delivery labels unknown, never positive evidence. -/
structure Knowledge where
  source : PageMap.Head
  indexed : Option IndexAt
  acknowledged : List String
  uncertain : Bool
  archive : Option String := none
  archived : Option PageMap.Head := none
  deriving BEq, FromJson

instance : ToJson Knowledge where
  toJson known := Json.mkObj ([
    ("source",toJson known.source),("indexed",toJson known.indexed),
    ("acknowledged",toJson known.acknowledged),("uncertain",toJson known.uncertain),
    ("archive",toJson known.archive)] ++
    known.archived.toList.map (fun head => ("archived",toJson head)))

inductive Payload where
  | start (occurrence : Occurrence) (work query : String) (knowledge : Knowledge)
  | finish (occurrence : Occurrence) (name input response : String) (archive : Option String)
  | answer (occurrence : Occurrence) (query text : String) (knowledge : Knowledge)
  deriving BEq, ToJson, FromJson

def Payload.occurrence : Payload → Occurrence
  | .start value .. | .finish value .. | .answer value .. => value

def Payload.kind : Payload → String
  | .start .. => "start"
  | .finish .. => "finish"
  | .answer .. => "answer"

def Payload.sameObservation (left right : Payload) : Bool :=
  match left, right with
  | .start a work query _, .start b other q _ => a == b && work == other && query == q
  | .finish a name input response archive, .finish b n i r other =>
    a == b && name == n && input == i && response == r && archive == other
  | .answer a query text _, .answer b q t _ => a == b && query == q && text == t
  | _, _ => false

def Payload.valid (database : String) (payload : Payload) : Bool :=
  payload.occurrence.valid && match payload with
  | .start _ _ query known | .answer _ query _ known =>
    digest query && known.source.identity == database
  | .finish .. => true

structure Entry where
  clock : Clock
  payload : Payload
  receivedUnixMs : Option Nat := none
  deriving BEq, FromJson

instance : ToJson Entry where
  toJson entry := Json.mkObj ([
    ("clock", toJson entry.clock), ("payload", toJson entry.payload)] ++
    entry.receivedUnixMs.toList.map (fun time => ("receivedUnixMs", toJson time)))

def Entry.name (entry : Entry) : String :=
  Index.contentKey (entry.payload.kind, entry.payload.occurrence)

structure Turn where
  session : String
  turn : String
  deriving BEq, ToJson, FromJson

def Entry.turn (entry : Entry) : Turn :=
  ⟨entry.payload.occurrence.session, entry.payload.occurrence.turn⟩

def retainFirst (previous next : Entry) : Except String Entry :=
  if previous.payload.sameObservation next.payload then .ok previous
  else .error "conflicting native synaptic event"

theorem retry_keeps_first_observation (previous next accepted : Entry)
    (result : retainFirst previous next = .ok accepted) : accepted = previous := by
  unfold retainFirst at result
  split at result <;> simp_all

theorem retry_keeps_observed_time (previous next accepted : Entry)
    (result : retainFirst previous next = .ok accepted) : accepted.clock = previous.clock := by
  rw [retry_keeps_first_observation previous next accepted result]

theorem retry_keeps_receipt_time (previous next accepted : Entry)
    (result : retainFirst previous next = .ok accepted) :
    accepted.receivedUnixMs = previous.receivedUnixMs := by
  rw [retry_keeps_first_observation previous next accepted result]

def Knowledge.canCheckUsage (known : Knowledge) : Bool :=
  !known.uncertain && (known.archive.isNone || known.archived.isSome)

def completeKnowledge (known : Knowledge) (indexed : Bool) : Bool :=
  known.canCheckUsage && indexed

theorem complete_knowledge_unchanged (known : Knowledge) (indexed : Bool) :
    completeKnowledge known indexed =
      (!known.uncertain && indexed && (known.archive.isNone || known.archived.isSome)) := by
  cases indexed <;> cases uncertain : known.uncertain <;>
    simp [completeKnowledge, Knowledge.canCheckUsage, uncertain]

theorem complete_knowledge_is_confirmed (known : Knowledge) (indexed : Bool)
    (complete : completeKnowledge known indexed = true) : known.uncertain = false ∧ indexed = true := by
  cases unknown : known.uncertain <;> cases available : indexed <;>
    simp_all [completeKnowledge, Knowledge.canCheckUsage]

def Turn.name (turn : Turn) : String := Index.contentKey turn

def implementation : String := Blake3.hex (Blake3.digest "eggshell.synaptic-journal".toUTF8 [
  Index.implementation.toUTF8, (include_str "SynapseJournal.lean").toUTF8,
  (include_str "PluginModel.lean").toUTF8, (include_str "SynapseLive.lean").toUTF8])

def directory (source : PageMap.Snapshot) : IO System.FilePath := do
  return (← Sidecar.locate source .user).directory / "synapses" / "events"

def open? (source : PageMap.Snapshot) : IO (Option PageMap.Snapshot) := do
  let some journal ← PageMap.open? (← directory source) | return none
  unless journal.head.authority == "private-synaptic-events:" ++ source.head.identity do
    throw (IO.userError "foreign synaptic event journal")
  return some journal

/-- Pin only after acquiring the journal's publication claim. Native ingress
and background checkpoints share this claim; neither can invalidate the
other's snapshot between its duplicate probe and its B-tree transaction.
The claim also serializes first creation. No source DB or index lock is held. -/
opaque withPublication (source : PageMap.Snapshot)
    (action : PageMap.Snapshot → IO α) : IO α := do
  let sidecar ← Sidecar.prepare (Sidecar.Owner.ofSnapshot source) .user
  let parent ← Sidecar.childDirectory sidecar.directory "synapses"
  let claim := parent / "events.guard"
  FileSystem.immutableExistingBytes claim ByteArray.empty
  let guard ← FileSystem.openRead claim.toString
  let deadline := (← IO.monoMsNow)+5000
  repeat
    unless (← IO.monoMsNow) < deadline do
      throw (IO.userError "synaptic event publication is busy")
    if ← FileSystem.tryReadLock guard true then break
    IO.sleep 5
  try
    let path := parent / "events"
    let journal ← match ← PageMap.open? path with
      | some journal => pure journal
      | none => PageMap.create path ("private-synaptic-events:" ++ source.head.identity)
    unless journal.head.authority == "private-synaptic-events:" ++ source.head.identity do
      throw (IO.userError "foreign synaptic event journal")
    action journal
  finally FileSystem.unlockRead guard

def prepare (source : PageMap.Snapshot) : IO PageMap.Snapshot :=
  withPublication source pure

def maxBytes : Nat := 8 * 1024 * 1024

def entry (journal : PageMap.Snapshot) (ordinal : Nat) : IO Entry := do
  let count ← getNat journal.get (key "entry" ordinal)
  unless count ≤ maxBytes do throw (IO.userError "synaptic event exceeds its byte bound")
  let bytes ← readChunks journal journal.get "entry" ordinal
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid event UTF-8")
  let result ← IO.ofExcept (Json.parse text >>= fromJson? (α := Entry))
  unless (toJson result).compress.toUTF8 == bytes && result.payload.occurrence.valid &&
      digest result.clock.domain do throw (IO.userError "invalid or noncanonical synaptic event")
  return result

/-- First observed knowledge and time are immutable on identical retries.
Only one private B-tree publication adds the event and its turn posting. -/
def append (source : PageMap.Snapshot) (value : Entry) : IO Bool := do
  unless value.payload.valid source.head.identity && digest value.clock.domain do
    throw (IO.userError "invalid synaptic event identity")
  let bytes := (toJson value).compress.toUTF8
  unless bytes.size ≤ maxBytes do throw (IO.userError "synaptic event exceeds its byte bound")
  withPublication source fun journal => do
    let name := "event:" ++ value.name
    if let some previous ← journal.get name then
      let ordinal ← IO.ofExcept (payloadSize (some previous))
      let saved ← entry journal ordinal
      unless saved.name == value.name do throw (IO.userError "ambiguous event digest")
      let _ ← IO.ofExcept (retainFirst saved value)
      return false
    let (_, _, _) ← PageMap.withWriter journal fun writer => do
      let ordinal ← getNat writer.get "count"
      putChunks writer "entry" ordinal bytes
      putNat writer name ordinal
      putNat writer "count" (ordinal+1)
      let turn := value.turn
      writer.put ("turn:" ++ turn.name) (some ((toJson turn).compress.toUTF8))
      putNat writer (key ("posting:" ++ turn.name) ordinal) ordinal
      putNat writer ("latest:" ++ turn.name) (ordinal+1)
    return true

def lookup? (journal : PageMap.Snapshot) (kind : String)
    (occurrence : Occurrence) : IO (Option Entry) := do
  let name := Index.contentKey (kind, occurrence)
  let some encoded ← journal.get ("event:" ++ name) | return none
  let ordinal ← IO.ofExcept (payloadSize (some encoded))
  unless ordinal < (← getNat journal.get "count") do
    throw (IO.userError "native event point is outside its committed journal")
  let value ← entry journal ordinal
  unless value.name == name && value.payload.kind == kind && value.payload.occurrence == occurrence do
    throw (IO.userError "native event point lookup changed its identity")
  return some value

def turnEntries (journal : PageMap.Snapshot) (turn : Turn) : IO (Array Entry) := do
  let mut values := #[]
  for (ordinal, indexed) in ← Persistence.Store.directory journal ("posting:" ++ turn.name) do
    unless ordinal == indexed do throw (IO.userError "invalid event turn posting")
    let value ← entry journal ordinal
    unless value.turn == turn do throw (IO.userError "ambiguous event turn digest")
    values := values.push value
  return values.qsort fun a b => if a.clock.domain == b.clock.domain then a.clock.nanos < b.clock.nanos
    else a.clock.domain < b.clock.domain

def knowledge (source : PageMap.Snapshot) (known : List String) (uncertain : Bool)
    (archive : Option String := none) : IO Knowledge := do
  let indexed ← if let some reader ← Index.open? source .database .shared then
      pure (some ({head := reader.index.head, storage := .database, producer := reader.manifest.implementation} : IndexAt))
    else if let some reader ← Index.open? source .user .shared then
      pure (some ({head := reader.index.head, storage := .user, producer := reader.manifest.implementation} : IndexAt))
    else pure none
  let archived ← archive.bindM fun path => do
    if (.mk path : System.FilePath).normalize == source.directory.normalize then return some source.head
    return (← PageMap.open? (.mk path)).map (·.head)
  return ⟨source.head, indexed, known, uncertain, archive, archived⟩

def originalAt? (source : PageMap.Snapshot) (head : PageMap.Head)
    (history : Option (SourceDelta.Ancestry source) := none) : IO (Option PageMap.Snapshot) := do
  let history ← match history with
    | some previous => pure previous
    | none => SourceDelta.Ancestry.new source
  if let some pinned ← history.at? head then return some pinned.snapshot
  if source.head.revision-head.revision ≤ SourceDelta.Ancestry.allowance then return none
  if (← Build.changes source head).isNone then return none
  return (← PageMap.HistoryReader.make? source head).map (·.snapshot)

def indexAt? (source : PageMap.Snapshot) (known : Knowledge)
    (history : Option (SourceDelta.Ancestry source) := none) : IO (Option Index.Reader) := do
  let some saved := known.indexed | return none
  let some current ← PageMap.open? (← Index.directory source saved.storage .shared) | return none
  unless current.head.identity == saved.head.identity && current.head.authority == saved.head.authority &&
      saved.head.bytes ≤ current.head.bytes do return none
  let index := {current with head := saved.head}
  let some manifest ← Index.manifest? index | return none
  unless manifest.implementation == saved.producer && saved.producer == Index.implementation &&
      manifest.scope == .shared && manifest.source.identity == source.head.identity do return none
  let some original ← originalAt? source known.source history | return none
  unless ← Index.sameSources original manifest.source do return none
  return some ⟨index, manifest⟩

/-- Neither locating prior reads nor rehydrating receipt output can make
uncertain or unpinned knowledge suitable for a usage event. -/
def usageIndex? (source : PageMap.Snapshot) (known : Knowledge)
    (history : Option (SourceDelta.Ancestry source) := none) : IO (Option Index.Reader) :=
  if known.canCheckUsage then indexAt? source known history else pure none

theorem usage_index_ineligible (source : PageMap.Snapshot) (known : Knowledge)
    (ineligible : known.canCheckUsage = false) :
    usageIndex? source known = pure none := by
  simp [usageIndex?, ineligible]

def ownerKeys (known : List String) : Array String :=
  (known.filterMap fun value => match value.splitOn ":" with
    | ["h", owner] | ["g", owner, _] | ["e", owner, _, _, _] => some owner
    | _ => none).eraseDups.toArray

structure OwnerAcknowledgement where
  whole : Bool
  spans : Presentation

def OwnerAcknowledgement.covers (ack : OwnerAcknowledgement) (row : Read) : Bool :=
  ack.whole || ack.spans.coversBinding row.binding

/-- The receipt has one result identity and one set of original intervals
per owner. These do not depend on the row whose coverage we are checking. -/
def OwnerAcknowledgement.prepare (keys : List String) (owner : String)
    (matchesResult : String → Bool) : OwnerAcknowledgement :=
  let whole := keys.any fun value => match value.splitOn ":" with
    | ["h", id] => id == owner
    | ["g", id, result] => id == owner && matchesResult result
    | _ => false
  let spans := keys.filterMap fun value => match value.splitOn ":" with
    | ["e", id, result, first, limit] =>
        if id == owner && matchesResult result then do
          let a ← first.toNat?
          let b ← limit.toNat?
          if a < b then some (id,a,b) else none
        else none
    | _ => none
  ⟨whole, {bindings := spans.toArray}⟩

def acknowledged (keys : List String) (doc : Document) (row : Read) : Bool :=
  (OwnerAcknowledgement.prepare keys doc.owner fun result =>
    doc.source.any (fun text => Persistence.selectionKey (.text text) == result)).covers row

theorem OwnerAcknowledgement.prepare_exact (keys : List String) (doc : Document) (row : Read) :
    let resultKey := doc.source.map fun text => Persistence.selectionKey (.text text)
    (prepare keys doc.owner (fun result => resultKey.any (· == result))).covers row =
      acknowledged keys doc row := by
  cases source : doc.source <;> simp [acknowledged, source]

def presentation (source : PageMap.Snapshot) (known : Knowledge)
    (history : Option (SourceDelta.Ancestry source) := none) : IO Presentation := do
  let owners := ownerKeys known.acknowledged
  if owners.isEmpty then return {}
  let some original ← originalAt? source known.source history | return {}
  let archive ← known.archive.bindM fun path => do
    let some head := known.archived | return none
    let some current ← PageMap.open? (.mk path) | return none
    originalAt? current head
  let sources := #[original] ++ archive.toArray
  let mut ranges := #[]
  for snapshot in sources do
    let reader ← NodeReader.new snapshot
    for owner in owners do
      let some id ← Build.ownerId? snapshot owner | continue
      let doc ← Build.document reader id
      let some catalog := ObservationContext.recorded snapshot.head.identity doc | continue
      let rows := catalog.located.flatMap (·.originalRows)
      unless rows.isEmpty do
        let resultKey := doc.source.map fun text => Persistence.selectionKey (.text text)
        let ack := OwnerAcknowledgement.prepare known.acknowledged doc.owner
          (fun result => resultKey.any (· == result))
        ranges := ranges ++ (rows.filter ack.covers |>.map (·.source))
  return {ranges := compactRanges ranges}

abbrev Starts := Std.HashMap Occurrence (String × Knowledge × String)

structure NativeFeedback where
  graph : Graph
  unknown : Nat := 0
  ambiguous : Nat := 0

abbrev WitnessAt := Occurrence × Nat × Nat × WitnessKind × String

def witnessAt (edge : Consumption) : WitnessAt :=
  (edge.consumer,edge.inputFirst,edge.inputLimit,edge.kind,edge.term)

/-- A literal may occur in several earlier outputs. Such an ambiguous match
does not identify which re-read was useful, and cannot earn a missing label. -/
def nativeCandidates (facts : Array Fact) : Array (Consumption × Range) := Id.run do
  let mut candidates := #[]
  for fact in facts do
    let .consumed edge := fact | continue
    for source in edge.rows do
      if (consumedSource? edge source).isSome then candidates := candidates.push (edge,source)
  return candidates

def nativeFeedback (source : PageMap.Snapshot) (starts : Starts) (facts : Array Fact)
    (graph : Graph) (deadline : Nat) (history : Option (SourceDelta.Ancestry source) := none) : IO NativeFeedback := do
  let candidates := nativeCandidates facts
  let mut witnesses : Std.HashMap WitnessAt (Std.HashSet (Occurrence × Option Range)) := {}
  for fact in facts do
    let .consumed edge := fact | continue
    let rows := if edge.rows.isEmpty then #[none] else edge.rows.map some
    for range in rows do
      let key := witnessAt edge
      witnesses := witnesses.insert key ((witnesses[key]?.getD {}).insert (edge.producer,range))
  let mut groups : Std.HashMap Occurrence (Array (Consumption × Range)) := {}
  let mut result : NativeFeedback := ⟨graph,0,0⟩
  for (edge,range) in candidates do
    if (witnesses[witnessAt edge]?.getD {}).size != 1 then
      result := {result with ambiguous := result.ambiguous+1}
      continue
    groups := groups.insert edge.producer (groups[edge.producer]?.getD #[] |>.push (edge,range))
  for (producer,uses) in groups do
    if (← IO.monoMsNow) ≥ deadline then throw (IO.userError "native usage deadline")
    let some (query,known,_) := starts[producer]? | result := {result with unknown := result.unknown+1}; continue
    let some indexed ← usageIndex? source known history |
      result := {result with unknown := result.unknown+1}; continue
    let subjects := uses.foldl (fun subjects (_,range) => subjects.insert range.subject) ({} : Std.HashSet Subject)
    let mut stored := #[]
    for subject in subjects do
      let found ← indexed.lookup (.subject subject) 100000 deadline
      unless found.complete do throw (IO.userError "incomplete native stored-read evidence")
      stored := stored ++ found.facts.filterMap (fun fact => match fact with
        | .read read => if read.occurrence != producer then some read.source else none
        | _ => none)
    let shown ← presentation source known history
    for (edge,requested) in uses do
      -- Without a pre-existing original there was no missed memory to label.
      unless covered requested stored do continue
      let missing := omittedRanges requested stored shown.ranges
      for range in if missing.isEmpty then #[requested] else missing do
        let some checked := consumedSource? edge range | throw (IO.userError "usage escaped its consumption witness")
        result := {result with graph := ← IO.ofExcept (recordConsumed result.graph checked query stored shown.ranges)}
  return result

structure Replay where
  consumed : Array Fact := #[]
  usage : Array Fact := #[]
  consumers : Array Occurrence := #[]
  pending : Nat := 0
  unknown : Nat := 0
  origins : Array Provenance.Origin := #[]
  ambiguousNativeUses : Nat := 0

def acceptPublishedOutput (ownerId : Option Nat) (previous observed : Trace) : Trace :=
  if ownerId.isSome then observed else previous

theorem unowned_output_keeps_public_trace (previous observed : Trace) :
    acceptPublishedOutput none previous observed = previous := rfl

abbrev OutputLocations := Std.HashMap Occurrence (Array OutputRow)

/-- Until an archived output separates the histories, the observed trace and
its rows are exactly the shared ones. The computed step can be used on both. -/
def advanceObserved {α : Type} (published : Bool) (advanced : α)
    (observed : Option α) (step : α → Except String α) : Except String (Option α) :=
  match observed with
  | none => .ok (if published then none else some advanced)
  | some previous => (step previous).map some

theorem advanceObserved_resolves {α : Type} (published : Bool) (shared advanced : α)
    (observed : Option α) (step : α → Except String α) (computed : step shared = .ok advanced) :
    (advanceObserved published advanced observed step).map
      (fun next => next.getD (if published then advanced else shared)) =
      step (observed.getD shared) := by
  cases observed with
  | none => cases published <;> simp [advanceObserved, computed, Except.map]
  | some previous => cases run : step previous <;> simp [advanceObserved, Except.map, run]

def locateObserved (shared : Trace) (observed : Option (Trace × OutputLocations)) :
    Except String Trace :=
  match observed with
  | none => .ok shared
  | some (privateTrace, privateRows) => privateTrace.locate privateRows

/-- All original body/row work happens in the background. A finish without
an exact published native owner remains pending instead of inventing evidence. -/
def replay (source : PageMap.Snapshot) (values : Array Entry) (deadline : Nat)
    (history : Option (SourceDelta.Ancestry source) := none) : IO Replay := do
  let mut result : Replay := {}
  let mut trace : Trace := {}
  let mut domain := ""
  let mut starts : Starts := {}
  let mut locations : OutputLocations := {}
  let mut observed : Option (Trace × OutputLocations) := none
  let mut usage : Graph := .empty
  for value in values do
    if (← IO.monoMsNow) ≥ deadline then throw (IO.userError "synaptic replay deadline")
    if domain != value.clock.domain then
      let projected ← IO.ofExcept (trace.locate locations)
      let privateTrace ← IO.ofExcept (locateObserved projected observed)
      let feedback ← nativeFeedback source starts privateTrace.graph.snapshot usage deadline history
      usage := feedback.graph
      result := {result with consumed := result.consumed ++ projected.graph.snapshot}
      result := {result with
        unknown := result.unknown+feedback.unknown
        ambiguousNativeUses := result.ambiguousNativeUses+feedback.ambiguous}
      trace := {}; starts := {}; locations := {}; domain := value.clock.domain
      observed := none
    if trace.lastOrdinal.any (value.clock.nanos < ·) then
      result := {result with unknown := result.unknown+1}
      continue
    match value.payload with
    | .start occurrence work query known =>
      let .ok (command,format) := invocationData work | result := {result with unknown := result.unknown+1}; continue
      if let some (_,_,original) := starts[occurrence]? then
        unless original == work do throw (IO.userError "native start changed its complete invocation")
      let advanced ← IO.ofExcept (trace.start occurrence value.clock.nanos command format)
      observed ← IO.ofExcept (advanceObserved true (advanced, locations) observed fun (prior, rows) => do
        let started ← prior.start occurrence value.clock.nanos command format
        return (started, rows))
      trace := advanced
      starts := starts.insert occurrence (query, known, work)
      result := {result with consumers := result.consumers.push occurrence}
    | .finish occurrence name input response archive =>
      if !trace.starts.contains occurrence then result := {result with unknown := result.unknown+1}; continue
      let tool : Plugin.ToolEvent := ⟨name, occurrence.useId, input, response, none⟩
      let some started := trace.starts[occurrence]? | throw (IO.userError "missing observed start")
      let work := Plugin.canonicalToolWork tool
      let some (_,_,original) := starts[occurrence]? |
        throw (IO.userError "native finish has no complete invocation")
      unless work == original do throw (IO.userError "native finish changed its complete invocation")
      let .ok (command,format) := invocationData work |
        throw (IO.userError "native finish has no structured invocation")
      unless command == started.command && format == started.format do
        throw (IO.userError "native finish changed its observed invocation")
      let expected := (Plugin.compileOperationOutcomes (.text occurrence.session) (.text occurrence.turn) tool).2
      let localId ← findNode? source expected
      let localId ← localId.filterM fun id => return (← source.get (key "member" id)).isSome
      let located ← if let some id := localId then pure (some (source, id)) else do
        let some path := archive | pure none
        let some archived ← PageMap.open? (.mk path) | pure none
        let some id ← findNode? archived expected | pure none
        if (← archived.get (key "member" id)).isSome then pure (some (archived, id)) else pure none
      let some (recorded, id) := located | do
        if archive.isSome then result := {result with pending := result.pending+1}
        else result := {result with unknown := result.unknown+1}
        continue
      let currentOriginal := localId.isSome
      if currentOriginal then
        let origin : Provenance.Origin :=
          ⟨id, occurrence, value.clock.domain, started.ordinal, value.clock.nanos, value.receivedUnixMs⟩
        result := {result with origins := result.origins.push origin}
      let originalReader ← NodeReader.new recorded
      let doc ← Build.document originalReader id
      unless doc.occurrences.contains occurrence && doc.workText == some (Plugin.canonicalToolWork tool) do
        throw (IO.userError "native synaptic observation changed its exact occurrence")
      let some raw := doc.source | result := {result with unknown := result.unknown+1}; continue
      let outputFormat := if (Json.parse raw).isOk then DataFormat.json else .text
      let completed ← IO.ofExcept (trace.finish occurrence value.clock.nanos raw outputFormat)
      let located := ObservationContext.locate recorded.head.identity doc completed
      let rows := locations.insert occurrence (located.flatMap (·.rows))
      observed ← IO.ofExcept (advanceObserved currentOriginal (completed, rows) observed fun (prior, privateRows) => do
        let finished ← prior.finish occurrence value.clock.nanos raw outputFormat
        let located := ObservationContext.locate recorded.head.identity doc finished
        return (finished, privateRows.insert occurrence (located.flatMap (·.rows))))
      -- Foreign private work can label usage of this DB's memory, but cannot
      -- publish its terms or consumption edges into the shared DB lane.
      trace := acceptPublishedOutput localId trace completed
      if currentOriginal then locations := rows
      -- A general result does not state which part was requested as a read.
      -- Locate all its consumption witnesses, but do not label every returned
      -- field "missing then read". Native usage needs its own consumption/ACK
      -- evidence; the certified file-read policy stays explicit here.
      let reads := located.filter (·.read.source.file?.isSome)
      if !reads.isEmpty then
        if let some (query, known, _) := starts[occurrence]? then
          let some storedIndex ← usageIndex? source known history |
            result := {result with unknown := result.unknown+1}; continue
          let mut stored := #[]
          let files := reads.foldl (fun files read => files.insert read.read.source.subject) ({} : Std.HashSet Subject)
          for file in files do
            let found ← storedIndex.lookup (.subject file) 100000 deadline
            unless found.complete do throw (IO.userError "incomplete stored-read evidence")
            stored := stored ++ found.facts.filterMap (fun fact => match fact with
              | .read read => if read.occurrence != occurrence then some read.source else none
              | _ => none)
          let shown ← presentation source known history
          let feedback : Feedback := ({graph := usage, delivered := shown} : Feedback).start occurrence
          let feedback ← IO.ofExcept (feedback.completedRead occurrence query (reads.map (·.read.source)) stored)
          usage := feedback.graph
    | .answer occurrence query text known =>
      if known.uncertain then result := {result with unknown := result.unknown+1}; continue
      let shown ← presentation source known history
      let feedback ← IO.ofExcept (({graph := usage, delivered := shown} : Feedback).answer occurrence query text)
      usage := feedback.graph
  let projected ← IO.ofExcept (trace.locate locations)
  let privateTrace ← IO.ofExcept (locateObserved projected observed)
  let feedback ← nativeFeedback source starts privateTrace.graph.snapshot usage deadline history
  return {result with
    consumed := result.consumed ++ projected.graph.snapshot, usage := feedback.graph.snapshot
    unknown := result.unknown+feedback.unknown,ambiguousNativeUses := result.ambiguousNativeUses+feedback.ambiguous}

structure OriginalInput where
  id : Nat
  owner : String
  receipts : Array (Nat × Nat)
  deriving BEq, ToJson, FromJson

/-- These are the mutable inputs to a local original's body projection. The
node frames and payloads of the owner and receipts are immutable in the
source incarnation. Verify the exact live owner and receipt membership. -/
def originalInput? (source : PageMap.Snapshot) (id : Nat) (owner : String) :
    IO (Option OriginalInput) := do
  unless (← Build.ownerId? source owner) == some id do return none
  let receipts ← foldSourceReceipts source id (fun rows receipt ordinal => pure (rows.push (receipt, ordinal))) #[]
  return some ⟨id, owner, receipts⟩

structure TurnInput where
  originals : Array OriginalInput
  consumptionRevision : Nat
  usageIndex : Option String
  deriving BEq, ToJson, FromJson

structure Checkpoint where
  source : PageMap.Head
  index : String
  count : Nat
  implementation : String
  input : Option TurnInput := none
  indexRevision : Option Nat := none
  deriving BEq, ToJson, FromJson

def lane (storage : Sidecar.Storage) : String := if storage == .database then "database" else "user"

def checkpoint? (journal : PageMap.Snapshot) (name : String) : IO (Option Checkpoint) := do
  (← journal.get name).mapM (Index.decode (α := Checkpoint))

def Checkpoint.sameEvents (previous : Checkpoint) (index : String) (count : Nat) : Bool :=
  previous.index == index && previous.count == count &&
    previous.implementation == Eggshell.Synapses.Journal.implementation

theorem Checkpoint.reusedEventCount (previous : Checkpoint) (index : String) (count : Nat)
    (same : previous.sameEvents index count = true) : previous.count = count := by
  simp only [Checkpoint.sameEvents, Bool.and_eq_true, beq_iff_eq] at same
  exact same.1.2

def Checkpoint.sameInput (previous : Checkpoint) (source : PageMap.Snapshot)
    (index : String) (count : Nat) (limit : Nat := 16) : IO Bool := do
  unless previous.sameEvents index count do return false
  Index.sameSources source previous.source limit

def Checkpoint.localInputAgrees (previous : Checkpoint) (source : PageMap.Snapshot)
    (history : SourceDelta.Ancestry source) (reader : Index.Reader) (turn : Turn)
    (usageIndex : Option String) (count : Nat) : IO Bool := do
  unless previous.sameEvents reader.index.head.identity count do return false
  let some input := previous.input | return false
  let revision ← getNat reader.index.get (Index.consumptionRevisionKey turn.session turn.turn)
  unless revision == input.consumptionRevision &&
      input.usageIndex.all (some · == usageIndex) do return false
  unless (← history.at? previous.source).isSome do return false
  input.originals.allM fun expected =>
    return (← originalInput? source expected.id expected.owner) == some expected

/-- Only a wholly local replay is eligible. Every finish must have resolved
to a live local owner. A pinned historical source and any captured index
remain immutable across later appends in the verified incarnations. -/
def localOriginals? (source : PageMap.Snapshot) (history : SourceDelta.Ancestry source)
    (storage : Sidecar.Storage) (index : PageMap.Head) (events : Array Entry) (result : Replay) :
    IO (Option (Array OriginalInput)) := do
  let finishes := events.countP fun entry => entry.payload.kind == "finish"
  unless result.pending == 0 && result.origins.size == finishes && finishes ≤ 64 do return none
  for event in events do
    let observed := match event.payload with
      | .start _ _ _ known | .answer _ _ _ known => some known
      | .finish .. => none
    let some known := observed | continue
    unless (← history.at? known.source).isSome do return none
    if let some archive := known.archive then
      unless (System.FilePath.mk archive).normalize == source.directory.normalize &&
          known.archived == some known.source do return none
    if let some saved := known.indexed then
      if saved.producer == Index.implementation then
        unless saved.storage == storage && saved.head.identity == index.identity &&
            saved.head.authority == index.authority && saved.head.bytes ≤ index.bytes do return none
  let mut originals := #[]
  for id in (result.origins.toList.map (·.owner)).eraseDups do
    let owner := "v" ++ toString (← nodeHash source id)
    let some original ← originalInput? source id owner | return none
    originals := originals.push original
  return some originals

def mark (source : PageMap.Snapshot) (name : String) (checkpoint : Checkpoint) : IO Unit := do
  let bytes ← Index.checkedBytes checkpoint
  withPublication source fun journal => do
    let _ ← PageMap.withWriter journal fun writer => do
      if (← writer.get name) != some bytes then writer.put name (some bytes)

/-- Constant metadata probe; no journal entries or original bodies are read. -/
def required (source : PageMap.Snapshot) (storage : Sidecar.Storage := .database) : IO Bool := do
  let some journal ← open? source | return false
  let some reader ← Index.open? source storage .shared | return true
  let some previous ← checkpoint? journal ("checkpoint:" ++ lane storage) | return true
  unless previous.indexRevision == some reader.index.head.revision do return true
  return !(← previous.sameInput source reader.index.head.identity (← getNat journal.get "count"))

structure Result where
  turns : Nat := 0
  reused : Nat := 0
  consumed : Nat := 0
  usage : Nat := 0
  pending : Nat := 0
  unknown : Nat := 0
  complete : Bool := true
  ambiguousNativeUses : Nat := 0
  deriving ToJson, FromJson

structure Published where
  shared : PageMap.Head
  consumptionRevision : Nat
  usageIndex : Option String

def publish (source : PageMap.Snapshot) (storage : Sidecar.Storage) (turn : Turn)
    (result : Replay) (deadline : Nat) : IO Published := do
  let some shared ← Index.open? source storage .shared | throw (IO.userError "synaptic source index is not warm")
  let mut old := #[]
  for consumer in result.consumers.toList.eraseDups do
    let found ← shared.lookup (.consumer consumer) 100000 deadline
    unless found.complete do throw (IO.userError "incomplete consumer retirement evidence")
    old := old ++ found.facts
  let previous := old.foldl (fun set fact => set.insert fact) ({} : Std.HashSet Fact)
  let wanted := result.consumed.foldl (fun set fact => set.insert fact) ({} : Std.HashSet Fact)
  let revision ← IO.mkRef 0
  let turnStamp := Index.consumptionRevisionKey turn.session turn.turn
  let written ← Index.publishDelta source storage .shared (some shared.manifest.source) {
    removed := old.filter (!wanted.contains ·), added := result.consumed.filter (!previous.contains ·) }
    (fun writer => do revision.set (← getNat writer.get turnStamp))
  let usage ← if result.usage.isEmpty then pure none else do
    let head ← if let some usageReader ← Index.open? source .user .usage then
      Index.publishDelta source .user .usage (some usageReader.manifest.source) {added := result.usage}
    else
      let cache ← Index.prepare source .user .usage
      Index.replace source .user .usage ((← Index.allFacts cache) ++ result.usage)
    pure (some head.identity)
  return ⟨written, ← revision.get, usage⟩

/-- Background replay is bounded by turns and a deadline. Publication is
idempotent; checkpoint failure leaves the same immutable events replayable. -/
def refresh (source : PageMap.Snapshot) (storage : Sidecar.Storage) (deadline : Nat)
    (limit : Nat := 8) : IO Result := do
  let _ ← Build.refresh source storage
  let some journal ← open? source | return {}
  let some reader ← Index.open? source storage .shared | throw (IO.userError "synaptic source index is not warm")
  let count ← getNat journal.get "count"
  let expected : Checkpoint := {
    source := source.head, index := reader.index.head.identity, count, implementation
    indexRevision := some reader.index.head.revision }
  let checkpointKey := "checkpoint:" ++ lane storage
  if let some previous ← checkpoint? journal checkpointKey then
    if previous.indexRevision == expected.indexRevision then
      if ← previous.sameInput source expected.index count (source.head.revision-previous.source.revision+1) then
        if previous != expected then mark source checkpointKey expected
        return {}
  let turns ← journal.foldRange ⟨"turn:", "turn;"⟩ (fun turns row => do
    let some bytes := row.2 | return turns
    let turn ← Index.decode (α := Turn) bytes
    unless row.1 == "turn:" ++ turn.name do throw (IO.userError "foreign event turn directory")
    return turns.push turn) #[]
  let mut result : Result := {}
  let history ← SourceDelta.Ancestry.new source
  let mut usageIndex := (← Index.open? source .user .usage).map (·.index.head.identity)
  let mut shared := reader.index.head
  for turn in turns do
    let count ← getNat journal.get ("latest:" ++ turn.name)
    let checkpoint := {expected with count}
    let turnKey := "processed:" ++ lane storage ++ ":" ++ turn.name
    if let some previous ← checkpoint? journal turnKey then
      if previous.input.isNone || previous.indexRevision == expected.indexRevision then
        if ← previous.sameInput source checkpoint.index count (source.head.revision-previous.source.revision+1) then continue
      if ← previous.localInputAgrees source history reader turn usageIndex count then
        result := {result with reused := result.reused+1}
        continue
    if result.turns ≥ limit || (← IO.monoMsNow) ≥ deadline then
      result := {result with complete := false}
      break
    let events ← turnEntries journal turn
    let replayed ← replay source events deadline (some history)
    if storage == .database then Provenance.requirePublished source replayed.origins
    let published ← publish source storage turn replayed deadline
    shared := published.shared
    usageIndex := published.usageIndex <|> usageIndex
    if replayed.pending == 0 then
      let input ← if published.shared.identity != checkpoint.index then pure none else do
        let originals ← localOriginals? source history storage published.shared events replayed
        pure (originals.map fun originals => ⟨originals,published.consumptionRevision,published.usageIndex⟩)
      let checked := {checkpoint with input, indexRevision := some shared.revision}
      let bounded := (toJson checked).compress.utf8ByteSize ≤ Index.payloadLimit
      mark source turnKey (if bounded then checked else {checked with input := none})
    else result := {result with complete := false}
    result := {result with
      turns := result.turns+1, consumed := result.consumed+replayed.consumed.size
      usage := result.usage+replayed.usage.size, pending := result.pending+replayed.pending, unknown := result.unknown+replayed.unknown,
      ambiguousNativeUses := result.ambiguousNativeUses+replayed.ambiguousNativeUses}
  if result.complete then
    mark source checkpointKey {expected with indexRevision := some shared.revision}
  return result

/-- Native maintenance has no executable or numerical-provider configuration. -/
structure Target where
  owner : Sidecar.Owner
  storage : Sidecar.Storage
  deriving BEq, ToJson, FromJson

def registry : IO System.FilePath := do return (← Paths.dataRoot) / "synaptic-targets"

def register (source : PageMap.Snapshot) (writable : Bool) : IO Unit := do
  let owner := Sidecar.Owner.ofSnapshot source
  let (storage, _) ← Sidecar.destination owner writable
  let target : Target := ⟨owner, storage⟩
  let root ← registry
  FileSystem.rejectSymlinkAncestors root
  FileSystem.privateDirectory root
  FileSystem.immutableBytes (root / (Index.contentKey target ++ ".json")) (← Index.checkedBytes target)

def targets : IO (Array (System.FilePath × Target)) := do
  let root ← registry
  if !(← root.pathExists) then return #[]
  let mut result := #[]
  for entry in ← root.readDir do
    if !entry.fileName.endsWith ".json" then continue
    try
      let bytes ← FileSystem.boundedBytes entry.path 65536
      let target ← Index.decode (α := Target) bytes
      unless entry.fileName == Index.contentKey target ++ ".json" do
        throw (IO.userError "foreign native maintenance target")
      result := result.push (entry.path, target)
    catch error => IO.eprintln s!"Eggshell retained an unreadable native maintenance target: {error}"
  return result

end Eggshell.Synapses.Journal

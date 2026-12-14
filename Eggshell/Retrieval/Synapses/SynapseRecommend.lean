module

public import Eggshell.Retrieval.Synapses.SynapseIndex
public import Eggshell.Retrieval.Synapses.SynapseUsage
public import Eggshell.Retrieval.Source.ObservationContext
public import Eggshell.Retrieval.Source.CanonicalSourceCache
public import Eggshell.Retrieval.Source.CanonicalSourceDelivery
public import Eggshell.Retrieval.Source.ObservedLineIndex
public import Eggshell.Retrieval.ObservedDefinitions
public import Eggshell.Retrieval.Source.ObservedOperationCache
public import Eggshell.Retrieval.PreparedEvidence
public import Eggshell.Retrieval.ReceiverPostings

@[expose] public section

namespace Eggshell.Synapses.Recommend
open Lean DB

def implementation : String := Blake3.hex (Blake3.digest "eggshell.observation-recommendation".toUTF8 [
  (include_str "SynapseRecommend.lean").toUTF8,(include_str "../Source/ObservationContext.lean").toUTF8,
  (include_str "../../Util/JsonScalars.lean").toUTF8,(include_str "SynapseTransport.lean").toUTF8,
  (include_str "SynapseUsage.lean").toUTF8])

/-- Output identity is native occurrence identity. File coordinates are an
additional addressing scheme, never a prerequisite for recommending data. -/
inductive Target where
  | range (source : Range)
  | output (producer : Occurrence)
  deriving DecidableEq, BEq, ToJson

def Target.source? : Target → Option Range
  | .range source => some source
  | .output _ => none

/-- A recommendation names data actually carried by its advisory witness.
Ordinary rereads and changed sources do not reward a candidate. -/
def carries (fact : Fact) : Target → Bool
  | .output producer => match fact with
    | .consumed edge => edge.producer == producer
    | _ => false
  | .range source => match fact with
    | .supports support => support.source == source
    | .consumed edge => edge.rows.contains source
    | .coquoted _ quoted => quoted == source
    | .used usage => usage.source == source &&
        (usage.kind == .omittedThenRead || usage.kind == .omittedThenConsumed || usage.kind == .deliveredThenCited)
    | .read _ => false

structure Offer where
  target : Target
  priority : Nat
  fact : Fact
  identity : String
  identity_exact : identity = Index.contentKey fact
  valid : fact.valid = true
  witness : carries fact target = true

def Offer.check? (target : Target) (priority : Nat) (fact : Fact)
    (identity : {value : String // value = Index.contentKey fact}) : Option Offer :=
  if valid : fact.valid = true then
    if witness : carries fact target = true then
      some ⟨target, priority, fact, identity.val, identity.property, valid, witness⟩ else none
  else none

def Offer.fromChecked? (target : Target) (priority : Nat) (checked : Index.CheckedFact key) : Option Offer :=
  if witness : carries checked.fact target = true then
    some ⟨target, priority, checked.fact, checked.identity, checked.identity_exact, checked.valid, witness⟩
  else none

/-- Passing the index witness preserves the entire offer, including refusal of an unrelated target. -/
theorem Offer.fromChecked_exact (target : Target) (priority : Nat) (checked : Index.CheckedFact key) :
    fromChecked? target priority checked =
      check? target priority checked.fact ⟨Index.contentKey checked.fact, rfl⟩ := by
  rcases checked with ⟨fact, valid, bound, stored, rfl⟩
  simp [fromChecked?, check?, valid]

theorem Offer.consumption_row (offer : Offer) (edge : Consumption) (kind : offer.fact = .consumed edge)
    (source : Range) (target : offer.target = .range source) : source ∈ edge.rows := by
  have witness := offer.witness
  rw [kind,target] at witness
  exact Array.mem_of_contains_eq_true witness

theorem Offer.usage_is_evidence (offer : Offer) (usage : Usage) (kind : offer.fact = .used usage) :
    (usage.kind = .omittedThenRead ∨ usage.kind = .omittedThenConsumed) ∨ usage.kind = .deliveredThenCited := by
  have witness := offer.witness
  cases target : offer.target <;> simp_all [carries, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq]

theorem Offer.output_has_producer (offer : Offer) (producer : Occurrence)
    (target : offer.target = .output producer) :
    ∃ edge, offer.fact = .consumed edge ∧ edge.producer = producer := by
  have witness := offer.witness
  cases kind : offer.fact <;> simp_all [carries,beq_iff_eq]

def Offer.kind (offer : Offer) : String := match offer.fact with
  | .supports _ => "support"
  | .consumed _ => "consumption"
  | .coquoted _ _ => "coquotation"
  | .used usage => usage.kind.label
  | .read _ => "unavailable"

def Offer.json (offer : Offer) : Json := Json.mkObj [
  ("target", toJson offer.target), ("source", toJson offer.target.source?), ("priority", toJson offer.priority),
  ("kind", toJson offer.kind), ("evidence", toJson offer.identity)]

structure Limits where
  requests : Nat := 256
  facts : Nat := 8192
  bytes : Nat := 8*1024*1024

structure Task where
  key : Index.Key
  priority : Nat

deriving instance Hashable for Index.Key

/-- Direct answers and the private query have no incoming search edges. Inspect
these keys before a single producer with many consumers exhausts the walk. -/
def Task.direct (task : Task) : Bool :=
  match task.key with
  | .answer .. | .query .. => true
  | _ => false

/-- A request-local directory of the original lines already available to
the file renderer. Each directory belongs to one pinned database. -/
structure FileRows where
  lines : Std.HashSet (Occurrence × CanonicalSource.Key) := {}
  reads : Std.HashSet Occurrence := {}

def FileRows.insert (rows : FileRows) (read : Occurrence) (key : CanonicalSource.Key) : FileRows :=
  {rows with lines := rows.lines.insert (read,key), reads := rows.reads.insert read}

def FileRows.covers (rows : FileRows) (read : Occurrence) (r : Range) : Bool :=
  match r.file? with
  | none => false
  | some file => r.first ≤ r.last && r.last + 1 - r.first ≤ rows.lines.size &&
    (List.range' r.first (r.last + 1 - r.first)).all fun line =>
      rows.lines.contains (read,⟨file,line⟩)

theorem FileRows.covers_original (rows : FileRows) (read : Occurrence) (r : Range)
    (covered : rows.covers read r = true) :
    ∃ file, r.file? = some file ∧ ∀ line, r.first ≤ line → line ≤ r.last →
      (read, (⟨file,line⟩ : CanonicalSource.Key)) ∈ rows.lines := by
  unfold covers at covered
  split at covered
  · contradiction
  · rename_i file found
    refine ⟨file, found, ?_⟩
    simp only [Bool.and_eq_true, List.all_eq_true] at covered
    intro line lo hi
    exact covered.2 line (by rw [List.mem_range'_1]; omega)

/-- A posting is cached only after its whole lookup has been checked. -/
abbrev AnswerPostings := Std.HashMap (String × Option String × String) (Array Support)

/-- A directly addressable nomination anchors its own investigation only.
Another session or turn still starts from its native output dependencies. -/
def FileRows.anchors (rows : FileRows) (consumers : Array (Occurrence × Nat)) :
    Std.HashSet (String × String) :=
  consumers.foldl (fun set (read,_) => if rows.reads.contains read then
    set.insert (read.session,read.turn) else set) {}

structure Result where
  offers : Array Offer := #[]
  /-- Neighbors of unresolved file citations compete for spare space only.
  They cannot displace primary evidence from another investigation. -/
  repairs : Array Offer := #[]
  postings : AnswerPostings := {}
  directFiles : Nat := 0
  deferredReads : Nat := 0
  requests : Nat := 0
  facts : Nat := 0
  bytes : Nat := 0
  memoHits : Nat := 0
  walkMs : Nat := 0
  complete : Bool := true
  available : Bool := true
  index : Option PageMap.Head := none
  usage : Option PageMap.Head := none
  failure : Option String := none

/-- Only closed walks may drive graph projection or complete memo reuse. -/
def Result.admitted (result : Result) : Array Offer :=
  if result.complete && result.available && result.failure.isNone then result.offers else #[]

theorem Result.repairs_preserve_primary (result : Result) (extra : Array Offer) :
    {result with repairs := extra}.admitted = result.admitted := rfl

/-- A complete posting already has an independent witness. A deadline
between postings may leave hints for a checked file, never completion. -/
def Result.fileHints (result : Result) : Array Offer :=
  if result.available && result.failure.isNone then
    (result.offers ++ result.repairs).filter (fun o => (o.target.source?.bind (·.file?)).isSome)
  else #[]

theorem Result.fileHint_witness (result : Result) (offer : Offer)
    (found : offer ∈ result.fileHints) :
    result.available = true ∧ result.failure = none ∧ offer ∈ result.offers ++ result.repairs ∧
    offer.fact.valid = true ∧ carries offer.fact offer.target = true := by
  unfold fileHints at found
  split at found
  · rename_i h
    simp only [Bool.and_eq_true, Option.isNone_iff_eq_none] at h
    exact ⟨h.1, h.2, (Array.mem_filter.mp found).1, offer.valid, offer.witness⟩
  · simp at found

theorem Result.incomplete_not_admitted (result : Result) (incomplete : result.complete = false) :
    result.admitted = #[] := by simp [admitted, incomplete]

theorem Result.failed_not_admitted (result : Result) (failed : result.failure.isSome = true) :
    result.admitted = #[] := by
  cases found : result.failure <;> simp_all [admitted]

def Result.receipt (result : Result) : Json := Json.mkObj [
  ("available", toJson result.available), ("complete", toJson result.complete),
  ("directFiles", toJson result.directFiles), ("deferredReads", toJson result.deferredReads),
  ("fileNeighbors", toJson result.repairs.size),
  -- An exception can occur after successful reads. Do not report those
  -- interrupted counters as zero observed operations.
  ("requests", if result.failure.isSome then Json.null else toJson result.requests),
  ("facts", if result.failure.isSome then Json.null else toJson result.facts),
  ("bytes", if result.failure.isSome then Json.null else toJson result.bytes),
  ("memoHits", if result.failure.isSome then Json.null else toJson result.memoHits),
  ("walkMs", toJson result.walkMs),
  ("failure", toJson result.failure),
  ("index", toJson result.index), ("usage", toJson result.usage),
  ("offers", toJson (result.admitted.map Offer.json))]

def Result.stamp (result : Result) : String := Index.contentKey result.receipt

def addOffer (result : Result) (target : Target) (priority : Nat) (checked : Index.CheckedFact key) : Result :=
  match Offer.fromChecked? target priority checked with
  | none => result
  | some offer => {result with offers := result.offers.push offer}

def addRepair (result : Result) (source : Range) (priority : Nat) (checked : Index.CheckedFact key) : Result :=
  match Offer.fromChecked? (.range source) priority checked with
  | none => result
  | some offer => {result with repairs := result.repairs.push offer}

/-- Priority is inherited from the original nomination. Coquotation expands
one incidence hop; only reverse consumption is recursive. No score fitting,
whole-producer fallback, graph mutation or certification occurs here. -/
def collect (shared : Index.Reader) (usage : Option Index.Reader)
    (answers : Array (String × Nat)) (initial : Array Range) (query : String)
    (deadline : Nat) (limits : Limits := {}) (consumers : Array (Occurrence × Nat) := #[])
    (rows : FileRows := {}) : IO Result := do
  let started ← IO.monoMsNow
  let database := shared.manifest.source.identity
  let mut roots := answers.map fun (answer, priority) => ({key := .answer database answer, priority} : Task)
  roots := roots ++ initial.map (fun source => ⟨.quoted source, 0⟩)
  let anchors := rows.anchors consumers
  let pending := consumers.filter fun (consumer,_) =>
    !anchors.contains (consumer.session,consumer.turn)
  let mut gaps : Std.HashMap Occurrence (Array Range) := {}
  let mut claims : Std.HashSet Group := {}
  roots := roots ++ pending.map (fun (consumer,priority) => ⟨.consumer consumer,priority⟩)
  if usage.isSome && digest query then roots := roots.push ⟨.query query, 0⟩
  roots := roots.qsort fun a b =>
    if a.priority == b.priority then (toJson a.key).compress < (toJson b.key).compress
    else a.priority < b.priority
  let mut queue := roots.filter Task.direct
  let directCount := queue.size
  let mut deferred := roots.filter (fun task => !task.direct)
  let mut leading := true
  let mut nextRoot := 0
  let mut position := 0
  let mut seen : Std.HashSet Index.Key := {}
  let usageReader := usage.getD shared
  let mut sharedFacts := Index.FactCache.empty shared
  let mut usageFacts := Index.FactCache.empty usageReader
  let mut result : Result := {index := some shared.index.head, usage := usage.map (·.index.head)
                              deferredReads := consumers.size - pending.size}
  -- Only the first frontier is ordered. Descendants still inherit the
  -- best root priority, with FIFO traversal inside each closure.
  repeat
    if leading && position == directCount then
      leading := false
      deferred := ((queue.extract position queue.size ++ deferred).toList.mergeSort
        (fun a b => a.priority ≤ b.priority)).toArray
      queue := #[]
      position := 0
    if position == queue.size then
      let some root := deferred[nextRoot]? | break
      nextRoot := nextRoot+1
      queue := #[root]
      position := 0
    let some task := queue[position]? | break
    position := position+1
    if (← IO.monoMsNow) ≥ deadline then
      result := {result with complete := false}
      break
    if seen.contains task.key then continue
    if result.requests ≥ limits.requests || result.facts ≥ limits.facts || result.bytes ≥ limits.bytes ||
        (← IO.monoMsNow) ≥ deadline then
      result := {result with complete := false}
      break
    seen := seen.insert task.key
    let remaining := limits.facts-result.facts
    let byteLimit := some (limits.bytes-result.bytes)
    let found ← match task.key with
      | .query _ => do
        let (found,retained) ← usageReader.lookupCached task.key remaining deadline usageFacts byteLimit
        usageFacts := retained
        pure found
      | _ => do
        let (found,retained) ← shared.lookupCached task.key remaining deadline sharedFacts byteLimit
        sharedFacts := retained
        pure found
    result := {result with
      requests := result.requests+1
      facts := result.facts+found.checked.size
      bytes := result.bytes+found.payloadBytes
      memoHits := result.memoHits+found.memoHits}
    if !found.complete then result := {result with complete := false}; break
    if let .answer db answer := task.key then
      let key := (db,shared.index.head.root.map (·.checksum),answer)
      let supports := found.checked.filterMap fun w => match w.fact with
        | .supports s => some s
        | _ => none
      result := {result with postings := result.postings.insert key supports}
    for checked in found.checked do
      let fact := checked.fact
      match task.key, fact with
      | .answer .., .supports support =>
        -- An addressable citation goes straight to the original renderer.
        -- Missing lines, other fingerprints and native outputs still need
        -- the graph. Even a partly covered citation reopens its consumer.
        let read := support.read.occurrence
        let repair := anchors.contains (read.session,read.turn) && support.cited.file?.isSome
        if repair && rows.covers read support.cited then
          result := {result with directFiles := result.directFiles+1}
          continue
        if repair then
          gaps := gaps.insert read ((gaps.getD read #[]).push support.cited)
          claims := claims.insert (.claim support.claim)
        else
          result := addOffer result (.range support.source) task.priority checked
        queue := queue.push ⟨.group (.claim support.claim), task.priority⟩
        queue := queue.push ⟨.consumer support.read.occurrence, task.priority⟩
        if !repair then queue := queue.push ⟨.quoted support.source, task.priority⟩
      | .consumer _, .consumed edge =>
        -- A file gap requests the cited interval, not every output of
        -- every earlier tool. Coquotes stay local to the citing claim.
        if let some wanted := gaps[edge.consumer]? then
          for source in edge.rows do
            if wanted.any (fun r => (r.intersection? source).isSome) then
              result := addRepair result source task.priority checked
          continue
        if edge.rows.isEmpty then
          result := addOffer result (.output edge.producer) task.priority checked
        for source in edge.rows do
          result := addOffer result (.range source) task.priority checked
          queue := queue.push ⟨.quoted source, task.priority⟩
        queue := queue.push ⟨.consumer edge.producer, task.priority⟩
      | .quoted _, .coquoted group _ =>
        queue := queue.push ⟨.group group, task.priority⟩
      | .group group, .coquoted _ source =>
        if claims.contains group && source.file?.isSome then
          result := addRepair result source task.priority checked
        else
          result := addOffer result (.range source) task.priority checked
      | .query _, .used value =>
        if value.kind == .omittedThenRead || value.kind == .omittedThenConsumed || value.kind == .deliveredThenCited then
          result := addOffer result (.range value.source) task.priority checked
          queue := queue.push ⟨.quoted value.source, task.priority⟩
      | _, _ => pure ()
  -- A checked omission is the more direct observation. Positive citation
  -- remains useful only where no omission of that same range was observed.
  let missing := result.offers.foldl (fun ranges offer => match offer.fact with
    | .used value => if value.kind == .omittedThenRead || value.kind == .omittedThenConsumed then ranges.insert value.source else ranges
    | _ => ranges) ({} : Std.HashSet Range)
  return {result with walkMs := (← IO.monoMsNow)-started, offers := result.offers.filter fun offer => match offer.fact with
    | .used value => value.kind != .deliveredThenCited || !missing.contains value.source
    | _ => true}

/-- Pin optional index publications once for both memo identity and planning.
An advancing background worker cannot silently change the input mid-request. -/
structure Prepared where
  source : PageMap.Snapshot
  shared : Option Index.Reader
  usage : Option Index.Reader
  failure : Option String := none
  canonical : Option CanonicalSource.Cache.Pinned := none
  canonicalFailure : Option String := none
  operations : Option ObservedOperationCache.Ready := none
  receivers : Option PageMap.Snapshot := none
  operationFailure : Option String := none
  evidenceBasis : Option PageMap.Head := none
  appendedOwners : Std.HashSet Nat := {}

/-- Line lookups use the same checked publication as operation lookups. -/
def Prepared.observedLines (prepared : Prepared) : Option PageMap.Snapshot :=
  prepared.operations.map (·.index)

def prepare (source : PageMap.Snapshot) : IO Prepared := do
  try
    let (operations,operationFailure) ← try pure (← ObservedOperationCache.shared? source,none)
      catch error => pure (none,some error.toString)
    let desired := operations.map CanonicalSource.Cache.operationBasis
    let (canonical,canonicalFailure) ← try
      pure (← CanonicalSource.Cache.pinShared? source desired,none)
      catch error => pure (none,some s!"canonical-open: {error}")
    let mut receivers := none
    for storage in [Sidecar.Storage.database,.user] do
      if let some table ← ReceiverPostings.openAt? source storage then
        receivers := some table
        break
    let shared ← Index.openShared? source
    let history ← if canonical.isNone || shared.isNone || operations.isNone then
        PreparedEvidence.open? source
      else pure none
    let canonical := canonical <|> history.map (·.canonical)
    let shared := shared <|> history.map (·.graph)
    let operations := operations <|> history.bind (·.operations)
    return {
      source,shared
      usage := ← Index.open? source .user .usage,canonical,canonicalFailure,
      operations,receivers,operationFailure,
      evidenceBasis := history.map (·.basis),
      appendedOwners := (history.map (·.appended.owners)).getD {}}
  catch error => return {
    source := source,shared := none,usage := none,failure := some s!"index-open: {error}"}

def Prepared.identity (prepared : Prepared) : Json :=
  toJson (implementation,prepared.source.head.identity, prepared.source.head.authority,
    prepared.shared.map (·.index.head), prepared.usage.map (·.index.head), prepared.failure,
    prepared.canonical.map (·.metadata),prepared.canonicalFailure,CanonicalSource.Delivery.implementation,
    prepared.operations.map (·.index.head),prepared.operationFailure,
    prepared.receivers.map (·.head),
    prepared.evidenceBasis)

def Prepared.collect (prepared : Prepared) (answers : Array (String × Nat)) (query : String)
    (deadline : Nat) (limits : Limits := {}) (consumers : Array (Occurrence × Nat) := #[])
    (rows : FileRows := {}) : IO Result := do
  if prepared.failure.isSome then return {complete := false, available := false, failure := prepared.failure}
  let some shared := prepared.shared | return {available := false}
  try _root_.Eggshell.Synapses.Recommend.collect shared prepared.usage answers #[] query deadline limits consumers rows
  catch error => return {
    complete := false, index := some shared.index.head, usage := prepared.usage.map (·.index.head)
    failure := some s!"index-read: {error}"}

/-- Locate a recommendation only inside an already hydrated original owner.
Fingerprint/range matching never creates a new owner or a control Match. -/
structure Located where
  offer : Offer
  source : Range
  target : offer.target = .range source
  row : Read
  within : source.contains row.source = true

def locate (offers : Array Offer) (rows : Array Read) : Array Located := Id.run do
  let mut found := #[]
  for offer in offers do
    let .range source := offer.target | continue
    if target : offer.target = .range source then
      let matching := rows.filter (source.contains ·.source)
      unless covered source (matching.map (·.source)) do continue
      for row in matching do
        if within : source.contains row.source = true then found := found.push ⟨offer,source,target,row,within⟩
  return found

theorem Located.same_subject (located : Located) :
    located.source.subject = located.row.source.subject := by
  have within := located.within
  simp only [Range.contains, Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at within
  exact within.1.1

structure LocatedOutput (doc : Extraction.Document) where
  offer : Offer
  fragment : ObservationContext.Fragment doc
  target : offer.target = .output fragment.occurrence

def locateOutputUsing (database : String) (prepared : ObservationContext.Prepared doc)
    (offer : Offer) : Option (LocatedOutput doc) := do
  let .output _ := offer.target | none
  let .consumed edge := offer.fact | none
  let fragment ← prepared.locate? database edge
  if target : offer.target = .output fragment.occurrence then some ⟨offer,fragment,target⟩ else none

def locateOutputsUsing (offers : Array Offer) (database : String)
    (prepared : ObservationContext.Prepared doc) : Array (LocatedOutput doc) :=
  offers.filterMap (locateOutputUsing database prepared)

def outputFor (doc : Extraction.Document) (offer : Offer) : Bool :=
  match offer.target with
  | .output occurrence => doc.occurrences.contains occurrence
  | .range _ => false

theorem locateOutputUsing_outside (database : String) (prepared : ObservationContext.Prepared doc)
    (offer : Offer) (outside : outputFor doc offer = false) :
    locateOutputUsing database prepared offer = none := by
  cases kind : offer.target with
  | range source => simp [locateOutputUsing,kind]
  | output occurrence =>
    cases fact : offer.fact with
    | consumed edge =>
      cases found : prepared.locate? database edge with
      | none => simp [locateOutputUsing,kind,fact,found]
      | some fragment =>
        have different : occurrence ≠ fragment.occurrence := by
          intro same
          have absent : doc.occurrences.contains fragment.occurrence = false := by
            simpa only [outputFor,kind,same] using outside
          rw [fragment.origin] at absent
          contradiction
        simp [locateOutputUsing,kind,fact,found,different]
    | _ => simp [locateOutputUsing,kind,fact]

def locateOutputs (offers : Array Offer) (database : String) (doc : Extraction.Document) : Array (LocatedOutput doc) :=
  (ObservationContext.prepare? doc).map (locateOutputsUsing offers database) |>.getD #[]

end Eggshell.Synapses.Recommend

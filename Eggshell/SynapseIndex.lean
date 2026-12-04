module

public import Eggshell.GraphStore
public import Eggshell.SourceDelta
public import Eggshell.SynapseProvenance
public import Eggshell.LexicalReads

@[expose] public section

namespace Eggshell.Synapses.Index
open Lean DB

inductive Scope where
  | shared | usage
  deriving Repr, BEq, ToJson, FromJson

def Scope.directory : Scope → String
  | .shared => "recommendations"
  | .usage => "usage"

def Scope.accepts (scope : Scope) : Fact → Bool
  | .used _ => scope == .usage
  | _ => scope == .shared

theorem shared_rejects_usage (usage : Usage) : Scope.shared.accepts (.used usage) = false := rfl

/-- The implementation key follows source bytes, never a hand-maintained version. -/
def implementation : String :=
  Blake3.hex (Blake3.digest "eggshell.synaptic-index".toUTF8 [
    (include_str "Synapses.lean").toUTF8, (include_str "SynapseExtraction.lean").toUTF8,
    (include_str "../tools/research/CitationRows.lean").toUTF8,
    (include_str "SynapseSource.lean").toUTF8, (include_str "SynapseUsage.lean").toUTF8,
    (include_str "SynapseIndex.lean").toUTF8, (include_str "SynapseBuild.lean").toUTF8,
    (include_str "SynapseProvenance.lean").toUTF8, (include_str "ObservationAge.lean").toUTF8,
    (include_str "JsonScalars.lean").toUTF8,
    (include_str "SynapseQuotes.lean").toUTF8,
    (include_str "ObservationContext.lean").toUTF8,(include_str "Sha256.lean").toUTF8,
    (include_str "SourceEvidence.lean").toUTF8,
    (include_str "SearchUnicode.lean").toUTF8,
    (include_str "../tools/RetrievalCategories.lean").toUTF8])

inductive Key where
  | owner (database owner : String)
  | answer (database owner : String)
  | claim (claim : Claim)
  | consumer (occurrence : Occurrence)
  | producer (occurrence : Occurrence)
  | group (group : Group)
  | quoted (source : Range)
  | source (source : Range)
  | subject (subject : Subject)
  | quotation (digest : String)
  | query (digest : String)
  | usage (source : Range)
  | dependentRead (database owner : String)
  | answerFacts (database owner : String)
  | allReads
  | allConsumption
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq, ToJson, FromJson

def maintenanceAddresses : Fact → Array Key
  | .read read => #[.owner read.binding.database read.binding.owner, .allReads]
  | .supports support => #[.dependentRead support.read.binding.database support.read.binding.owner,
      .answerFacts support.claim.database support.claim.answer]
  | .coquoted (.answer database answer) _ => #[.answerFacts database answer]
  | .coquoted (.claim claim) _ => #[.answerFacts claim.database claim.answer]
  | .consumed _ => #[.allConsumption]
  | .used _ => #[]

def recommendationAddresses : Fact → Array Key
  | .read recorded => #[.source recorded.source, .subject recorded.source.subject] ++
      recorded.quotations.map Key.quotation
  | .supports support => #[
      .answer support.claim.database support.claim.answer, .claim support.claim, .source support.source]
  | .consumed edge => #[.consumer edge.consumer, .producer edge.producer]
  | .coquoted group source => #[.group group, .quoted source]
  | .used usage => #[.query usage.query, .usage usage.source]

def addresses (fact : Fact) : Array Key :=
  recommendationAddresses fact ++ maintenanceAddresses fact

theorem maintenance_address (fact : Fact) (key : Key)
    (bound : key ∈ maintenanceAddresses fact) : key ∈ addresses fact := by
  simp [addresses, bound]

/-- Following uses of a saved output yields only actual consumption facts
whose producer is the requested occurrence. -/
theorem producer_address (p : Occurrence) (fact : Fact) :
    Key.producer p ∈ addresses fact ↔ ∃ edge, fact = .consumed edge ∧ edge.producer = p := by
  cases fact <;> simp [addresses, recommendationAddresses, maintenanceAddresses, eq_comm]
  case coquoted group range => cases group <;> simp

def objectDigest (bytes : ByteArray) : String :=
  Blake3.hex (Blake3.digest "eggshell.synaptic-object".toUTF8 [bytes])

def contentKey [ToJson α] (value : α) : String :=
  objectDigest (toJson value).compress.toUTF8

def factName (fact : Fact) : String := "fact:" ++ contentKey fact

def postingPrefix (key : Key) : String := "lookup:" ++ contentKey key ++ ":"

def postingName (key : Key) (fact : Fact) : String := postingPrefix key ++ contentKey fact

/-- The page key carries both addresses. A present empty value is an edge;
a deleted row has no value. The Fact still certifies the full lookup key. -/
def postingMarker : ByteArray := ByteArray.empty

structure PostingAddress (keyPrefix name : String) where
  fact : String
  exact : name = keyPrefix ++ fact

def postingAddress? (keyPrefix name : String) (value : ByteArray) : Option (PostingAddress keyPrefix name) := do
  guard (value == postingMarker)
  let suffix ← name.dropPrefix? keyPrefix
  let fact := suffix.copy
  guard (digest fact)
  if exact : name = keyPrefix ++ fact then some ⟨fact,exact⟩ else none

def usageName (usage : Usage) : String := match usage.key with
  | .event event => "event:" ++ contentKey event
  | .citation answer source => "citation:" ++ contentKey (answer,source)

def belongs (database : String) : Fact → Bool
  | .read recorded => recorded.binding.database == database
  | .supports support => support.claim.database == database && support.read.binding.database == database
  | .coquoted (.answer owner _) _ => owner == database
  | .coquoted (.claim claim) _ => claim.database == database
  | .consumed _ | .used _ => true

def checkDestination (storage : Sidecar.Storage) (scope : Scope) : IO Unit :=
  if scope == .usage && storage != .user then
    throw (IO.userError "synaptic usage must stay in the private DB overlay")
  else pure ()

structure Manifest where
  source : PageMap.Head
  implementation : String
  scope : Scope
  facts : Nat
  deriving BEq, ToJson, FromJson

def payloadLimit : Nat := 262144

abbrev CanonicalObject (α : Type _) [ToJson α] (bytes : ByteArray) :=
  { value : α // (toJson value).compress.toUTF8 = bytes }

def decodeCanonical [FromJson α] [ToJson α] (bytes : ByteArray) :
    IO (CanonicalObject α bytes) := do
  unless bytes.size ≤ payloadLimit do throw (IO.userError "synaptic record exceeds its byte bound")
  let some text := String.fromUTF8? bytes | throw (IO.userError "invalid synaptic UTF-8")
  let value ← IO.ofExcept (Json.parse text >>= fromJson? (α := α))
  if canonical : (toJson value).compress.toUTF8 = bytes then
    return ⟨value,canonical⟩
  throw (IO.userError "noncanonical synaptic record")

def decode [FromJson α] [ToJson α] (bytes : ByteArray) : IO α := do
  return (← decodeCanonical (α := α) bytes).val

theorem CanonicalObject.same_digest [ToJson α] (decoded : CanonicalObject α bytes) :
    objectDigest bytes = contentKey decoded.val := by
  unfold contentKey
  rw [decoded.property]

def manifest? (snapshot : PageMap.Snapshot) : IO (Option Manifest) := do
  (← snapshot.get "manifest").mapM (decode (α := Manifest))

/-- An old index is usable across derived-only commits, through exact parent heads.
The lookup path examines at most the supplied number of journal entries. -/
def sameSources (snapshot : PageMap.Snapshot) (saved : PageMap.Head) (limit : Nat := 16) : IO Bool := do
  if saved.identity != snapshot.head.identity || saved.authority != snapshot.head.authority then return false
  let mut current := snapshot.head
  for _ in [:limit] do
    if current == saved then return true
    if current.revision ≤ saved.revision then return false
    let publication ← Persistence.Store.readPublication snapshot current.revision
    if !publication.change.neutral then return false
    current := publication.parent
  return current == saved

def directory (snapshot : PageMap.Snapshot) (storage : Sidecar.Storage) (scope : Scope) :
    IO System.FilePath := do
  return (← Sidecar.locate snapshot storage).directory / "synapses" / scope.directory

def prepare (snapshot : PageMap.Snapshot) (storage : Sidecar.Storage) (scope : Scope) :
    IO PageMap.Snapshot := do
  if scope == .usage && storage != .user then
    throw (IO.userError "synaptic usage must stay in the private DB overlay")
  let sidecar ← Sidecar.prepare (Sidecar.Owner.ofSnapshot snapshot) storage
  let parent ← Sidecar.childDirectory sidecar.directory "synapses"
  let path := parent / scope.directory
  match ← PageMap.open? path with
  | some snapshot => return snapshot
  | none => PageMap.create path ("advisory:" ++ snapshot.head.identity ++ ":" ++ scope.directory)

structure Reader where
  index : PageMap.Snapshot
  manifest : Manifest

def at? (source index : PageMap.Snapshot) (scope : Scope) : IO (Option Reader) := do
  unless index.head.authority == "advisory:" ++ source.head.identity ++ ":" ++ scope.directory do return none
  let some metadata ← manifest? index | return none
  unless metadata.implementation == implementation && metadata.scope == scope do return none
  if scope == .shared then
    unless (← index.get "provenance") == some (toJson (← Provenance.stamp source)).compress.toUTF8 do return none
    unless ← SourceDelta.sameSources source metadata.source do return none
  else
    unless metadata.source.identity == source.head.identity &&
        metadata.source.authority == source.head.authority do return none
  return some ⟨index, metadata⟩

/-- Opening never creates an index or prepares a directory inside a shared DB. -/
def open? (source : PageMap.Snapshot) (storage : Sidecar.Storage) (scope : Scope) : IO (Option Reader) := do
  if scope == .usage && storage != .user then return none
  let path ← directory source storage scope
  let some index ← PageMap.open? path | return none
  at? source index scope

def openShared? (source : PageMap.Snapshot) : IO (Option Reader) := do
  if let some reader ← open? source .database .shared then return some reader
  open? source .user .shared

def checkedBytes [ToJson α] (value : α) : IO ByteArray := do
  let bytes := (toJson value).compress.toUTF8
  unless bytes.size ≤ payloadLimit do throw (IO.userError "synaptic record exceeds its byte bound")
  return bytes

def putImmutable (writer : PageMap.Writer) (name : String) (bytes : ByteArray) : IO Bool := do
  if let some previous ← writer.get name then
    unless previous == bytes do
      if name.startsWith "event:" || name.startsWith "citation:" then
        let old : Usage ← decode previous
        let newUse : Usage ← decode bytes
        throw (IO.userError s!"conflicting synaptic usage {name}: sameEvent={old.event == newUse.event} sameQuery={old.query == newUse.query} sameRange={old.source == newUse.source} previousKind={old.kind.label} requestedKind={newUse.kind.label}")
      throw (IO.userError s!"conflicting synaptic content address {name}")
    return false
  writer.put name (some bytes)
  return true

def consumptionRevisionKey (session turn : String) : String :=
  "consumer-turn:" ++ contentKey (session, turn)

def pendingConsumptionPrefix : String := "pending-consumption:"

def pendingConsumptionKey (occurrence : Occurrence) : String :=
  pendingConsumptionPrefix ++ contentKey occurrence

/-- Consumption edits made after a portable preparation are tracked in the
same index transaction as their facts, including edits from native replay. -/
def pendingConsumption (index : PageMap.Snapshot) : IO (Array Occurrence) :=
  index.foldRange ⟨pendingConsumptionPrefix, "pending-consumption;"⟩ (fun occurrences (key, row) => do
    let some encoded := row | return occurrences
    let occurrence ← decode (α := Occurrence) encoded
    unless occurrence.valid && key == pendingConsumptionKey occurrence do
      throw (IO.userError "foreign pending synaptic occurrence")
    return occurrences.push occurrence) #[]

/-- The fact and its inverse postings change in the same transaction as the
turn's stamp, including portable rebuilds that remove native replay facts. -/
def recordConsumptionChange (writer : PageMap.Writer) (fact : Fact) (trackPending : Bool) : IO Unit := do
  if let .consumed edge := fact then
    let name := consumptionRevisionKey edge.consumer.session edge.consumer.turn
    Persistence.Store.putNat writer name (writer.base.head.revision+1)
    if trackPending then
      for occurrence in #[edge.producer, edge.consumer] do
        writer.put (pendingConsumptionKey occurrence) (some (← checkedBytes occurrence))

def insert (writer : PageMap.Writer) (database : String) (scope : Scope) (fact : Fact)
    (trackPending := true) : IO Bool := do
  unless scope.accepts fact && belongs database fact && fact.valid do
    throw (IO.userError "invalid fact or wrong synaptic privacy/DB scope")
  if let .used usage := fact then
    let _ ← putImmutable writer (usageName usage) (← checkedBytes usage)
  let bytes ← checkedBytes fact
  let identity := objectDigest bytes
  let inserted ← putImmutable writer ("fact:" ++ identity) bytes
  for key in addresses fact do
    writer.put (postingPrefix key ++ identity) (some postingMarker)
  if inserted then recordConsumptionChange writer fact trackPending
  return inserted

def erase (writer : PageMap.Writer) (fact : Fact) (trackPending := true) : IO Bool := do
  let bytes := (toJson fact).compress.toUTF8
  let identity := objectDigest bytes
  let name := "fact:" ++ identity
  let some previous ← writer.get name | return false
  unless previous == bytes do
    throw (IO.userError "retired synaptic object differs from its content address")
  writer.put name none
  for key in addresses fact do writer.put (postingPrefix key ++ identity) none
  recordConsumptionChange writer fact trackPending
  -- Retiring a recommendation does not permit relabelling an observed event.
  -- The small immutable witness remains until its owning DB cache is retired.
  return true

structure Delta where
  removed : Array Fact := #[]
  added : Array Fact := #[]

def checkFacts (database : String) (scope : Scope) (facts : Array Fact) : IO Unit :=
  unless facts.all (fun fact => scope.accepts fact && belongs database fact && fact.valid) do
    throw (IO.userError "invalid fact or wrong synaptic privacy/DB scope")

/-- One metadata publication commits facts and all inverse postings together.
An incompatible prior implementation needs a full replacement, never reuse. -/
def commitDelta (source : PageMap.Snapshot) (storage : Sidecar.Storage) (scope : Scope)
    (expected : Option PageMap.Head) (delta : Delta)
    (stage : PageMap.Writer → IO Unit) (expectedIndex : Option PageMap.Head := none) (trackPending := true) :
    IO (PageMap.Head × Nat) := do
  checkDestination storage scope
  checkFacts source.head.identity scope delta.added
  checkFacts source.head.identity scope delta.removed
  let delta := {removed := delta.removed.map Fact.canonicalUsage, added := delta.added.map Fact.canonicalUsage : Delta}
  Sidecar.withIndexClaim (Sidecar.Owner.ofSnapshot source) (fun _ => do
    let index ← prepare source storage scope
    unless expectedIndex.all (· == index.head) do
      throw (IO.userError "synaptic maintenance index advanced before publication")
    let previous ← manifest? index
    if let some previous := previous then
      if scope == .shared && previous.source.revision > source.head.revision then
        throw (IO.userError "older source cannot replace a later synaptic publication")
      unless previous.source == expected.getD source.head && previous.implementation == implementation &&
          previous.scope == scope do throw (IO.userError "stale synaptic index update")
    else if expected.isSome then throw (IO.userError "missing synaptic index update base")
    let (count, head, _) ← PageMap.withWriter index fun writer => do
      let mut count := previous.map (·.facts) |>.getD 0
      for fact in delta.removed do
        if ← erase writer fact trackPending then count := count-1
      for fact in delta.added do
        if ← insert writer source.head.identity scope fact trackPending then count := count+1
      let next : Manifest := ⟨source.head, implementation, scope, count⟩
      let bytes ← checkedBytes next
      if (← writer.get "manifest") != some bytes then writer.put "manifest" (some bytes)
      let provenance := (toJson (← Provenance.stamp source)).compress.toUTF8
      if (← writer.get "provenance") != some provenance then writer.put "provenance" (some provenance)
      stage writer
      return count
    return (head, count)) storage

def publishDelta (source : PageMap.Snapshot) (storage : Sidecar.Storage) (scope : Scope)
    (expected : Option PageMap.Head) (delta : Delta)
    (stage : PageMap.Writer → IO Unit := fun _ => pure ()) : IO PageMap.Head := do
  return (← commitDelta source storage scope expected delta stage).1

def factRows (index : PageMap.Snapshot) : IO (Array (String × Fact)) :=
  index.foldRange ⟨"fact:", "fact;"⟩ (fun facts row => do
    let some bytes := row.2 | return facts
    let decoded ← decodeCanonical (α := Fact) bytes
    unless row.1 == "fact:" ++ objectDigest bytes && decoded.val.valid do
      throw (IO.userError "foreign synaptic fact row")
    return facts.push (row.1,decoded.val)) #[]

def allFacts (index : PageMap.Snapshot) : IO (Array Fact) := do
  return (← factRows index).map Prod.snd

/-- Explicit warm/background replacement; it never runs in a search hook. -/
def replace (source : PageMap.Snapshot) (storage : Sidecar.Storage) (scope : Scope)
    (facts : Array Fact) (stage : PageMap.Writer → IO Unit := fun _ => pure ())
    (trackPending := true) : IO PageMap.Head := do
  checkDestination storage scope
  checkFacts source.head.identity scope facts
  let facts := if scope == .usage then facts.map Fact.canonicalUsage else facts
  Sidecar.withIndexClaim (Sidecar.Owner.ofSnapshot source) (fun _ => do
    let index ← prepare source storage scope
    if let some previous ← manifest? index then
      if scope == .shared && previous.source.revision > source.head.revision then
        throw (IO.userError "older source cannot replace a later synaptic publication")
    let wanted := facts.foldl (fun wanted fact => wanted.insert (factName fact)) ({} : Std.HashSet String)
    let old ← factRows index
    let (_, head, _) ← PageMap.withWriter index fun writer => do
      for (name,fact) in old do
        if !wanted.contains name then let _ ← erase writer fact trackPending; pure ()
      for fact in facts do let _ ← insert writer source.head.identity scope fact trackPending; pure ()
      let next : Manifest := ⟨source.head, implementation, scope, wanted.size⟩
      let bytes ← checkedBytes next
      if (← writer.get "manifest") != some bytes then writer.put "manifest" (some bytes)
      let provenance := (toJson (← Provenance.stamp source)).compress.toUTF8
      if (← writer.get "provenance") != some provenance then writer.put "provenance" (some provenance)
      stage writer
    return head) storage

structure Scan where
  postings : Array String := #[]
  inspected : Nat := 0
  pages : Nat := 0
  complete : Bool := true

/-- Stop in the tree, rather than materializing or traversing all postings. -/
def scanAt (index : PageMap.Snapshot) (ref : PageMap.Ref) (range : PageMap.KeyRange) (keyPrefix : String)
    (limit deadline : Nat) (initial : Scan) : IO Scan := do
  if !initial.complete then return initial
  if initial.inspected ≥ limit || (← IO.monoMsNow) ≥ deadline then return {initial with complete := false}
  let loaded ← index.load ref
  let mut result := {initial with pages := initial.pages+1}
  match loaded.page with
  | .leaf rows =>
    for row in range.select rows do
      if result.inspected ≥ limit || (← IO.monoMsNow) ≥ deadline then return {result with complete := false}
      let some bytes := row.2 | continue
      let some posting := postingAddress? keyPrefix row.1 bytes |
        throw (IO.userError "foreign synaptic posting")
      result := {result with postings := result.postings.push posting.fact, inspected := result.inspected+1}
    return result
  | .branch children =>
    for child in children do
      if range.overlaps child then
        if _smaller : child.height < ref.height then
          result ← scanAt index child range keyPrefix limit deadline result
        else throw (IO.userError "synaptic index height did not decrease")
        if !result.complete then return result
    return result
termination_by ref.height

/-- This certifies the advisory inverse relation, not Work or completion authority. -/
structure CheckedFact (key : Key) where
  fact : Fact
  valid : fact.valid = true
  bound : key ∈ addresses fact
  identity : String
  identity_exact : identity = contentKey fact

def CheckedFact.checkDigest? (key : Key) (fact : Fact) (stored computed : String)
    (digestExact : computed = contentKey fact) : Option (CheckedFact key) :=
  if valid : fact.valid = true then
    if bound : (addresses fact).contains key = true then
      if idOk : (computed == stored) = true then
        some ⟨fact, valid, Array.mem_of_contains_eq_true bound, stored, (eq_of_beq idOk).symm.trans digestExact⟩
      else none
    else none
  else none

def CheckedFact.check? (key : Key) (fact : Fact) (stored : String) : Option (CheckedFact key) :=
  checkDigest? key fact stored (contentKey fact) rfl

def CheckedFact.checkEncoded? (key : Key) (decoded : CanonicalObject Fact bytes) (stored : String) :
    Option (CheckedFact key) :=
  checkDigest? key decoded.val stored (objectDigest bytes) decoded.same_digest

theorem CheckedFact.encoded_exact (key : Key) (decoded : CanonicalObject Fact bytes) (stored : String) :
    checkEncoded? key decoded stored = check? key decoded.val stored := by
  let usingDigest : { hash : String // hash = contentKey decoded.val } → Option (CheckedFact key) :=
    fun digest => checkDigest? key decoded.val stored digest.val digest.property
  have equal : (⟨objectDigest bytes, decoded.same_digest⟩ : { hash : String // hash = contentKey decoded.val })
      = ⟨contentKey decoded.val, rfl⟩ := Subtype.ext decoded.same_digest
  exact congrArg usingDigest equal

theorem CheckedFact.accepts_exactly (key : Key) (fact : Fact) (stored : String) :
    (check? key fact stored).isSome = (fact.valid && (addresses fact).contains key &&
      (contentKey fact == stored)) := by
  cases v : fact.valid <;> cases k : (addresses fact).contains key <;>
    cases h : (contentKey fact == stored) <;> simp_all [check?,checkDigest?]

theorem PostingAddress.bound_to_checked_fact (posting : PostingAddress (postingPrefix key) name)
    (fact : CheckedFact key) (same : fact.identity = posting.fact) :
    name = postingName key fact.fact ∧ key ∈ addresses fact.fact := by
  refine ⟨?_,fact.bound⟩
  rw [posting.exact,← same,fact.identity_exact,postingName]

/-- A checked Fact belongs to one pinned reader. Revisiting the same object
does not repeat its point lookup, canonical decoding, or digest validation. -/
structure FactImage (reader : Reader) where
  fact : Fact
  bytes : Nat
  bytesExact : bytes = (toJson fact).compress.toUTF8.size
  identity : String
  identityExact : identity = contentKey fact
  valid : fact.valid = true
  scope : reader.manifest.scope.accepts fact = true
  origin : belongs reader.manifest.source.identity fact = true

/-- Each inverse key still requires its own incidence check. An image retained
via one key cannot certify an unrelated key. -/
def FactImage.bind? (image : FactImage reader) (key : Key) (stored : String) :
    Option (CheckedFact key) :=
  if bound : (addresses image.fact).contains key = true then
    if same : (image.identity == stored) = true then
      some ⟨image.fact,image.valid,Array.mem_of_contains_eq_true bound,stored,
        (eq_of_beq same).symm.trans image.identityExact⟩
    else none
  else none

theorem FactImage.bind_exact (image : FactImage reader) (key : Key) (stored : String) :
    image.bind? key stored = CheckedFact.check? key image.fact stored := by
  simp [FactImage.bind?,CheckedFact.check?,CheckedFact.checkDigest?,image.valid,
    image.identityExact]

def Reader.decodeFact (reader : Reader) (posting : String)
    (payload : Option ByteArray) (overBudget : Nat → Bool) : IO (Option (FactImage reader)) := do
  let some bytes := payload | throw (IO.userError "dangling synaptic posting")
  if overBudget bytes.size then return none
  let decoded ← decodeCanonical (α := Fact) bytes
  if accepted : reader.manifest.scope.accepts decoded.val = true then
    if original : belongs reader.manifest.source.identity decoded.val = true then
      if valid : decoded.val.valid = true then
        if same : (objectDigest bytes == posting) = true then
          return some ⟨decoded.val,bytes.size,by rw [decoded.property],posting,
            (eq_of_beq same).symm.trans decoded.same_digest,valid,accepted,original⟩
  throw (IO.userError "synaptic posting does not bind its original fact")

def Reader.loadFact (reader : Reader) (posting : String)
    (overBudget : Nat → Bool) : IO (Option (FactImage reader)) := do
  reader.decodeFact posting (← reader.index.get ("fact:" ++ posting)) overBudget

def factCacheEntries : Nat := 256
def factCacheBytes : Nat := 512*1024

/-- This cache is passed by value within one traversal. It owns no lock or
shared mutable state, and its reader includes the fixed source and index. -/
structure FactCache (reader : Reader) where
  entries : Std.HashMap String (FactImage reader) := {}
  charged : Nat := 0
  entryBound : entries.size ≤ factCacheEntries := by simp [factCacheEntries]
  byteBound : charged ≤ factCacheBytes := by simp [factCacheBytes]

def FactCache.empty (reader : Reader) : FactCache reader := {}

def FactCache.keep (cache : FactCache reader) (entry : FactImage reader) : FactCache reader :=
  if room : cache.entries.size < factCacheEntries ∧
      cache.charged+entry.bytes ≤ factCacheBytes ∧ entry.identity ∉ cache.entries then
    ⟨cache.entries.insert entry.identity entry,cache.charged+entry.bytes,
      by simpa [Std.HashMap.size_insert,room.2.2] using Nat.succ_le_of_lt room.1,room.2.1⟩
  else cache

theorem FactCache.keep_existing (cache : FactCache reader) (entry : FactImage reader)
    (key : String) (previous : FactImage reader) (found : cache.entries[key]? = some previous) :
    (cache.keep entry).entries[key]? = some previous := by
  unfold keep
  split
  · rename_i room
    have distinct : entry.identity ≠ key := by
      intro same
      apply room.2.2
      rw [same]
      exact Std.HashMap.mem_iff_isSome_getElem?.mpr (by simp [found])
    simp [Std.HashMap.getElem?_insert, distinct, found]
  · exact found

structure Lookup (key : Key) where
  checked : Array (CheckedFact key)
  complete : Bool
  postingPages : Nat
  index : PageMap.Head
  payloadBytes : Nat := 0
  memoHits : Nat := 0
  gathered : Nat := 0

def Lookup.facts (lookup : Lookup key) : Array Fact := lookup.checked.map (·.fact)

theorem Lookup.returned_bound (lookup : Lookup key) (fact : Fact)
    (present : fact ∈ lookup.facts) :
    fact.valid = true ∧ key ∈ addresses fact := by
  simp only [Lookup.facts, Array.mem_map] at present
  obtain ⟨checked, _, equal⟩ := present
  subst fact
  exact ⟨checked.valid, checked.bound⟩

/-- Gathering a bounded prefix of the missing raw rows shares checked pages
from the same pinned index. Checks and read observations stay in posting order. -/
def Reader.lookupCached (reader : Reader) (key : Key) (limit deadline : Nat)
    (cache : FactCache reader) (byteLimit : Option Nat := none) (remember := true)
    (gather := false) : IO (Lookup key × FactCache reader) := do
  let stem := "lookup:" ++ contentKey key
  let keyPrefix := stem ++ ":"
  let scanned ← match reader.index.head.root with
    | none => pure ({} : Scan)
    | some root => scanAt reader.index root ⟨keyPrefix, stem ++ ";"⟩ keyPrefix limit deadline {}
  let mut retained := cache
  let mut facts := #[]
  let mut complete := scanned.complete
  let mut payloadBytes := 0
  let mut memoHits := 0
  let mut batch : Option LexicalReads.Batch := none
  let mut gatheredUntil := 0
  let mut gathered := 0
  for position in [:scanned.postings.size] do
    if (← IO.monoMsNow) ≥ deadline then
      complete := false
      break
    let posting := scanned.postings[position]!
    let overBudget := fun size => byteLimit.any (payloadBytes+size > ·)
    let cached := retained.entries[posting]?
    if gather && cached.isNone && position ≥ gatheredUntil then
      gatheredUntil := min (position+128) scanned.postings.size
      let missing := (scanned.postings.extract position gatheredUntil).filter
        fun id => !retained.entries.contains id
      batch ← if missing.size ≤ 1 then pure none
        else some <$> LexicalReads.load reader.index (missing.toList.map ("fact:" ++ ·))
      if batch.isSome then gathered := gathered+missing.size
      if (← IO.monoMsNow) ≥ deadline then
        complete := false
        break
    let image ← match cached with
      | some entry => pure (if overBudget entry.bytes then none else some entry)
      | none => match batch with
        | some rows => reader.decodeFact posting (← rows.read ("fact:" ++ posting)) overBudget
        | none => reader.loadFact posting overBudget
    let some image := image |
      complete := false
      break
    let some checked := image.bind? key posting |
      throw (IO.userError "synaptic posting does not bind its original fact")
    if cached.isSome then memoHits := memoHits+1
    else if remember then retained := retained.keep image
    facts := facts.push checked
    payloadBytes := payloadBytes+image.bytes
  return (⟨facts, complete, scanned.pages, reader.index.head, payloadBytes, memoHits, gathered⟩,retained)

def Reader.lookup (reader : Reader) (key : Key) (limit deadline : Nat)
    (byteLimit : Option Nat := none) : IO (Lookup key) := do
  return (← reader.lookupCached key limit deadline (FactCache.empty reader) byteLimit false).1

/-- Background maintenance requires a complete inverse posting at the pinned
root. Its cardinality cannot exceed the number of facts in that root. -/
def Reader.maintenanceFacts (reader : Reader) (key : Key) : IO (Array Fact) := do
  let found ← reader.lookup key (reader.manifest.facts+1) UInt64.size
  unless found.complete && found.checked.size ≤ reader.manifest.facts do
    throw (IO.userError "incomplete synaptic maintenance posting")
  return found.facts

end Eggshell.Synapses.Index

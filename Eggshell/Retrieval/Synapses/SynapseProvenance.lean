module

public import Eggshell.DB.GraphStore
public import Eggshell.Retrieval.Source.ObservationContext
public import Eggshell.Util.ObservationAge

@[expose] public section

namespace Eggshell.Synapses.Provenance
open Lean DB Persistence.Store _root_.Eggshell.Synapses.Extraction

/-- Native observation identity, with semantic positions checked independently
of the Exact session/turn/tool identifiers. -/
def identities (edge : OutcomeEdge) : Array Occurrence :=
  edge.observations.toArray.filterMap fun observation => do
    let .apply .occurrence references := observation | none
    let [(.semantic, result), (.semantic, work), (.exact, session),
        (.exact, turn), (.exact, useId)] := references.toList | none
    if result != edge.outcome || work != edge.work then none else
      some ⟨← text? session, ← text? turn, ← text? useId⟩

def document (reader : NodeReader snapshot) (id : Nat) : IO Document := do
  let edge ← reader.outcome (← reader.locateOutcome id)
  let owner := Persistence.selectionKey edge.relation
  let candidates ← getIds snapshot.get ("owner:" ++ toString (hash edge.relation).toNat)
  let live ← candidates.filterM fun id => return (← snapshot.get (key "member" id)).isSome
  unless live == [id] do throw (IO.userError "ambiguous synaptic source owner")
  return {
    owner, work := Persistence.selectionKey edge.work
    workText := text? edge.work, source := text? edge.outcome
    native := edge.observations.any (Relation.observesOutcomeWork edge.outcome edge.work)
    occurrences := identities edge
    files := ← IO.ofExcept (fileMap ((← reader.sources id).toArray.map toJson)) }

/-- Query-free provenance. The body stays in its original native Outcome. -/
structure Origin where
  owner : Nat
  occurrence : Occurrence
  domain : String
  started : Nat
  finished : Nat
  receivedUnixMs : Option Nat := none
  deriving BEq, FromJson

/-- Absence stays absent, including in original records without a wall clock. -/
instance : ToJson Origin where
  toJson origin := Json.mkObj ([
    ("owner", toJson origin.owner), ("occurrence", toJson origin.occurrence),
    ("domain", toJson origin.domain), ("started", toJson origin.started),
    ("finished", toJson origin.finished)] ++
    origin.receivedUnixMs.toList.map (fun time => ("receivedUnixMs", toJson time)))

def Origin.valid (origin : Origin) : Bool :=
  origin.occurrence.valid && digest origin.domain && origin.started < origin.finished

structure Checked where
  origin : Origin
  valid : origin.valid = true

def Origin.check? (origin : Origin) : Option Checked :=
  if valid : origin.valid = true then some ⟨origin, valid⟩ else none

theorem Checked.time_order (checked : Checked) : checked.origin.started < checked.origin.finished := by
  have := checked.valid
  simp only [Origin.valid, Bool.and_eq_true, decide_eq_true_eq] at this
  exact this.2

def originPrefix : String := "memo:synaptic-origin:"
def stateKey : String := "memo:synaptic-state"

def contentKey [ToJson α] (value : α) : String :=
  Blake3.hex (Blake3.digest "eggshell.synaptic-provenance".toUTF8 [(toJson value).compress.toUTF8])

def name (occurrence : Occurrence) : String := originPrefix ++ contentKey occurrence

def originRow (occurrence : Occurrence) (encoded : ByteArray) : PageMap.Row :=
  (name occurrence, some encoded)

def stateRow (encoded : ByteArray) : PageMap.Row := (stateKey, some encoded)

/-- The actual metadata row constructors preserve all graph and authority
keys. The publication journal is managed separately by the checked writer. -/
theorem metadata_preserves_authority (occurrence : Occurrence) (encoded root : ByteArray)
    (before : String → Option ByteArray) (key : String) (outside : PageMap.derivedKey key = false) :
    PageMap.applyRows [originRow occurrence encoded, stateRow root] before key = before key := by
  apply PageMap.derived_rows_preserve _ _ _ key outside
  simp [originRow, stateRow, name, originPrefix, stateKey, PageMap.derivedKey]

structure State where
  count : Nat := 0
  digest : String := contentKey ("empty" : String)
  deriving BEq, ToJson, FromJson

structure Stored where
  ordinal : Nat
  previous : String
  origin : Origin
  deriving BEq, ToJson, FromJson

def bytes [ToJson α] (value : α) : IO ByteArray := do
  let encoded := (toJson value).compress.toUTF8
  unless encoded.size ≤ 65536 do throw (IO.userError "synaptic provenance exceeds its metadata bound")
  return encoded

def decode [ToJson α] [FromJson α] (encoded : ByteArray) : IO α := do
  unless encoded.size ≤ 65536 do throw (IO.userError "synaptic provenance exceeds its metadata bound")
  let some text := String.fromUTF8? encoded | throw (IO.userError "invalid provenance UTF-8")
  let value ← IO.ofExcept (Json.parse text >>= fromJson? (α := α))
  unless (toJson value).compress.toUTF8 == encoded do throw (IO.userError "noncanonical synaptic provenance")
  return value

def state (source : PageMap.Snapshot) : IO State := do
  let result ← match ← source.get stateKey with
    | none => pure ({} : State)
    | some encoded => decode encoded
  unless Synapses.digest result.digest do throw (IO.userError "invalid synaptic provenance root")
  return result

def stamp (source : PageMap.Snapshot) : IO String := do
  return contentKey (← state source)

def records (source : PageMap.Snapshot) : IO (Array Stored) := do
  let values ← source.foldRange ⟨originPrefix, "memo:synaptic-origin;"⟩ (fun values row => do
    let some encoded := row.2 | return values
    let value ← decode (α := Stored) encoded
    unless row.1 == name value.origin.occurrence && value.origin.valid do
      throw (IO.userError "provenance record is not bound to its original identity")
    return values.push value) #[]
  let values := values.qsort (fun a b => a.ordinal < b.ordinal)
  let mut previous : State := {}
  for value in values do
    unless value.ordinal == previous.count && value.previous == previous.digest do
      throw (IO.userError "incomplete or reordered provenance chain")
    previous := ⟨previous.count+1, contentKey value⟩
  unless previous == (← state source) do throw (IO.userError "provenance records disagree with their published root")
  return values

def checkedDocument (reader : NodeReader source) (origin : Origin) : IO Document := do
  unless origin.valid do throw (IO.userError "invalid native provenance interval")
  let doc ← document reader origin.owner
  unless doc.native && doc.occurrences.contains origin.occurrence do
    throw (IO.userError "provenance does not belong to its original native observation")
  return doc

def checkedStored? (source : PageMap.Snapshot) (occurrence : Occurrence) :
    IO (Option Stored) := do
  let some encoded ← source.get (name occurrence) | return none
  let stored ← decode (α := Stored) encoded
  unless stored.origin.valid && stored.origin.occurrence == occurrence &&
      stored.ordinal < (← state source).count do
    throw (IO.userError "invalid native observation metadata")
  return some stored

/-- A single immutable metadata lookup against a pinned source. The caller's
native owner and occurrence must both agree. -/
def lookup? (source : PageMap.Snapshot) (owner : OutcomeEdge)
    (occurrence : Occurrence) : IO (Option Origin) := do
  unless (identities owner).contains occurrence do return none
  let some stored ← checkedStored? source occurrence | return none
  unless (← findNode? source owner.relation) == some stored.origin.owner &&
      (← source.get (key "member" stored.origin.owner)).isSome do
    throw (IO.userError "native observation metadata has another owner")
  return some stored.origin

private structure ExactOccurrence (work output : Nat) (frame : NodeFrame) where
  session : Nat
  turn : Nat
  call : Nat
  original : frame = .apply .occurrence
    [(.semantic,output),(.semantic,work),(.exact,session),(.exact,turn),(.exact,call)]

private def exactOccurrence? (work output : Nat) (frame : NodeFrame) :
    Option (ExactOccurrence work output frame) :=
  match frame with
  | .apply .occurrence [(.semantic,result),(.semantic,invoked),(.exact,session),(.exact,turn),(.exact,call)] =>
    if sameWork : invoked = work then
      if sameOutput : result = output then
        some ⟨session,turn,call,by rw [sameWork,sameOutput]⟩
      else none
    else none
  | _ => none

private def identifierAt? (source : PageMap.Snapshot) (id : Nat) : IO (Option String) := do
  let .atom := (← readFrame source source.get id).frame | return none
  let size ← IO.ofExcept (payloadSize (← source.get (key "body" id)))
  -- A larger identifier cannot appear in a valid 64 KiB stored origin.
  if size > 65536 then return none
  let raw ← readChunks source source.get "body" id
  return String.fromUTF8? raw

/-- Read native origin rows via a live pinned owner and its Exact observation
frames. Only the three identity Atoms are read. The Work and result bodies
stay in the DB, and a row for another owner cannot supply a clock. -/
@[no_expose] def originalOrigins (source : PageMap.Snapshot) (owner work limit : Nat) :
    IO (List Origin) := do
  let header ← readOutcomeHeader source owner
  if header.work != work then return []
  let mut remaining := limit
  let mut origins := []
  for id in header.observations do
    if remaining == 0 then break
    let checked ← readFrame source source.get id
    let some reference := exactOccurrence? header.work header.outcome checked.frame | continue
    let some session ← identifierAt? source reference.session | continue
    let some turn ← identifierAt? source reference.turn | continue
    let some call ← identifierAt? source reference.call | continue
    remaining := remaining - 1
    let some stored ← checkedStored? source ⟨session,turn,call⟩ | continue
    unless stored.origin.owner == owner do
      throw (IO.userError "native observation metadata has another owner")
    origins := stored.origin :: origins
  return origins.reverse

/-- One checked native observation, still bound to its complete original edge. -/
structure Binding where
  edge : OutcomeEdge
  checked : Checked
  observed : (identities edge).contains checked.origin.occurrence = true

def Binding.check? (edge : OutcomeEdge) (origin : Origin) : Option Binding := do
  let checked ← origin.check?
  if observed : (identities edge).contains checked.origin.occurrence = true then
    some ⟨edge,checked,observed⟩ else none

theorem binding_has_observed_interval (binding : Binding) :
    binding.checked.origin.valid = true ∧
      (identities binding.edge).contains binding.checked.origin.occurrence = true :=
  ⟨binding.checked.valid,binding.observed⟩

def appendRows (writer : PageMap.Writer) (origins : Array Origin) : IO Bool := do
  let initial ← match ← writer.get stateKey with
    | none => pure ({} : State)
    | some encoded => decode encoded
  unless Synapses.digest initial.digest do throw (IO.userError "invalid synaptic provenance root")
  let mut current := initial
  for origin in origins do
    let key := name origin.occurrence
    unless PageMap.derivedKey key do throw (IO.userError "provenance key escaped the non-authoritative namespace")
    if let some encoded ← writer.get key then
      let old ← decode (α := Stored) encoded
      unless old.origin == origin && old.ordinal < current.count do
        throw (IO.userError "conflicting immutable native provenance")
    else
      let value : Stored := ⟨current.count,current.digest,origin⟩
      let row := originRow origin.occurrence (← bytes value)
      writer.put row.1 row.2
      current := ⟨current.count+1,contentKey value⟩
  if current == initial then return false
  let row := stateRow (← bytes current)
  writer.put row.1 row.2
  return true

/-- Stage after the same transaction's original roots. No source ACK can be
returned between body publication and this metadata publication. -/
def stage (intern : Persistence.Store.Intern) (bindings : Array Binding) : IO Bool := do
  for binding in bindings do
    let id ← intern.value binding.edge.relation
    unless id == binding.checked.origin.owner &&
        (← intern.writer.get (key "member" id)).isSome do
      throw (IO.userError "native interval is not bound to its live original root")
  appendRows intern.writer (bindings.map (·.checked.origin))

/-- Background preparation consumes source-published originals. It never
republishes source metadata, even when every proposed row is already present.
Missing intervals remain source-publication debt; only `stage` may create them. -/
def requirePublished (source : PageMap.Snapshot) (origins : Array Origin) : IO Unit := do
  if origins.isEmpty then return
  let some encoded ← source.get stateKey |
    throw (IO.userError "original intervals have not been source-published")
  let state ← decode (α := State) encoded
  unless digest state.digest do throw (IO.userError "invalid native provenance root")
  let reader ← NodeReader.new source
  for origin in origins do
    let _ ← checkedDocument reader origin
    let some encoded ← source.get (name origin.occurrence) |
      throw (IO.userError "original interval awaits its source publication")
    let stored ← decode (α := Stored) encoded
    unless stored.origin == origin && stored.ordinal < state.count do
      throw (IO.userError "source-published original interval disagrees with native replay")

structure Event where
  origin : Origin
  start : Bool

def Event.time (event : Event) : Nat := if event.start then event.origin.started else event.origin.finished

def Origin.group (origin : Origin) : String :=
  (toJson (origin.domain, origin.occurrence.session, origin.occurrence.turn)).compress

def Event.group (event : Event) : String := event.origin.group

structure Derived where
  graph : Graph := .empty
  originals : Nat := 0
  ignored : Nat := 0

/-- Reconstruct only from DB-owned original bodies and observed intervals.
Allocation ordinals validate storage; only actual times determine consumption. -/
def deriveRecords (source : PageMap.Snapshot) (stored : Array Stored) : IO Derived := do
  if stored.isEmpty then return {}
  let reader ← NodeReader.new source
  let mut docs : Std.HashMap Nat Document := {}
  let mut events : Array Event := #[]
  let mut ignored := 0
  for value in stored do
    let origin := value.origin
    if (← source.get (key "member" origin.owner)).isNone then ignored := ignored+1; continue
    let doc ← checkedDocument reader origin
    let some work := doc.workText | ignored := ignored+1; continue
    let some raw := doc.source | ignored := ignored+1; continue
    if (invocationData work).toOption.isNone || (layout raw).toOption.isNone then ignored := ignored+1; continue
    docs := docs.insert origin.owner doc
    events := events.push ⟨origin, true⟩ |>.push ⟨origin, false⟩
  events := events.qsort fun a b =>
    if a.group == b.group then
      if a.time == b.time then name a.origin.occurrence < name b.origin.occurrence else a.time < b.time
    else a.group < b.group
  let mut result : Derived := {ignored, originals := events.size/2}
  let mut trace : Trace := {}
  let mut group := ""
  let mut locations : Std.HashMap Occurrence (Array OutputRow) := {}
  for event in events do
    if group != event.group then
      let located ← IO.ofExcept (trace.locate locations)
      result := {result with graph := ← IO.ofExcept (result.graph.merge located.graph)}
      trace := {}; locations := {}; group := event.group
    let some doc := docs[event.origin.owner]? | throw (IO.userError "missing original provenance body")
    if event.start then
      let (input,format) ← IO.ofExcept (invocationData (doc.workText.getD ""))
      trace ← IO.ofExcept (trace.start event.origin.occurrence event.time input format)
    else
      let raw := doc.source.getD ""
      let format := if (Json.parse raw).isOk then DataFormat.json else .text
      trace ← IO.ofExcept (trace.finish event.origin.occurrence event.time raw format)
      let reads := ObservationContext.locate source.head.identity doc trace
      let rows := reads.filter (·.read.occurrence == event.origin.occurrence) |>.flatMap (·.rows)
      locations := locations.insert event.origin.occurrence rows
  let located ← IO.ofExcept (trace.locate locations)
  return {result with graph := ← IO.ofExcept (result.graph.merge located.graph)}

/-- Full replay is the cold path and equivalence oracle for group reuse. -/
def derive (source : PageMap.Snapshot) : IO Derived := do
  deriveRecords source (← records source)

end Eggshell.Synapses.Provenance

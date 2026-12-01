module
public import Eggshell.DB.Tables
public import Eggshell.DB.Views
public import Eggshell.DB.Counters
public import Eggshell.DB.OrderedTable
public import Eggshell.DB.ShardedOrdered
public import Eggshell.DB.Revocation
@[expose] public section
namespace Eggshell.DB.MemoryIndex
open Lean Storage

/-- Namespace, original location and version are independent identity fields.
Equal body bytes can share storage without merging these source identities. -/
structure Source where
  space : String
  location : String
  version : Option String
  deriving ToJson, FromJson, BEq, DecidableEq

structure SourceFrame where
  space : ObjectRef
  location : ObjectRef
  version : Option ObjectRef

def SourceFrame.encode (frame : SourceFrame) : Object :=
  match frame.version with
  | none => .record "eggshell.source.unversioned.v1" [frame.space, frame.location]
  | some version => .record "eggshell.source.versioned.v1" [frame.space, frame.location, version]

def SourceFrame.decode : Object → Except String SourceFrame
  | .record "eggshell.source.unversioned.v1" [space, location] => .ok ⟨space, location, none⟩
  | .record "eggshell.source.versioned.v1" [space, location, version] => .ok ⟨space, location, some version⟩
  | _ => .error "invalid source frame"

theorem source_frame_roundtrip (frame : SourceFrame) : SourceFrame.decode frame.encode = .ok frame := by
  cases frame with
  | mk space location version => cases version <;> rfl

/-- Source strings are immutable chunks, so neither metadata record limits
nor index key lengths impose a limit on a source URI or version label. -/
def prepareSource (store : ObjectStore) (source : Source) : IO ObjectRef := do
  let space ← putBytes store source.space.toUTF8
  let location ← putBytes store source.location.toUTF8
  let version ← source.version.mapM fun version => putBytes store version.toUTF8
  store.put (SourceFrame.encode ⟨space, location, version⟩)

def readSourceString (store : ObjectStore) (ref : ObjectRef) : IO String := do
  let some value := String.fromUTF8? (← readRange store ref 0 ref.bytes) |
    throw (IO.userError "invalid source string encoding")
  pure value

def readSource (store : ObjectStore) (ref : ObjectRef) : IO Source := do
  let frame ← IO.ofExcept (SourceFrame.decode (← store.get ref))
  pure ⟨← readSourceString store frame.space, ← readSourceString store frame.location,
    ← frame.version.mapM (readSourceString store)⟩

def prepareTarget (store : ObjectStore) (space location : String) : IO ObjectRef := do
  store.put (.record "eggshell.source.target.v1"
    [← putBytes store space.toUTF8, ← putBytes store location.toUTF8])

structure Document where
  normalizer : String := "eggshell.logical.v1"
  source : Source
  work : ObjectRef
  body : ObjectRef
  relation : ObjectRef
  deriving ToJson, FromJson, BEq

structure DocumentFrame where
  source : ObjectRef
  work : ObjectRef
  body : ObjectRef
  relation : ObjectRef

def DocumentFrame.encode (frame : DocumentFrame) : Object :=
  .record "eggshell.index.document.logical.v1" [frame.source, frame.work, frame.body, frame.relation]

def DocumentFrame.decode : Object → Except String DocumentFrame
  | .record "eggshell.index.document.logical.v1" [source, work, body, relation] =>
    .ok ⟨source, work, body, relation⟩
  | _ => .error "invalid indexed document frame"

theorem document_frame_roundtrip (frame : DocumentFrame) : DocumentFrame.decode frame.encode = .ok frame := by
  cases frame; rfl

def readDocumentFrame (store : ObjectStore) (ref : ObjectRef) : IO DocumentFrame := do
  IO.ofExcept (DocumentFrame.decode (← store.get ref))

def readDocument (store : ObjectStore) (ref : ObjectRef) : IO Document := do
  let frame ← readDocumentFrame store ref
  pure {source := ← readSource store frame.source, work := frame.work, body := frame.body, relation := frame.relation}

inductive Field where
  | work | body
  deriving ToJson, FromJson, BEq, DecidableEq

structure Position where
  field : Field
  start : Nat
  stop : Nat
  deriving ToJson, FromJson, BEq, DecidableEq

def Position.valid (position : Position) (document : Document) : Bool :=
  position.start ≤ position.stop && position.stop ≤
    (match position.field with | .work => document.work.bytes | .body => document.body.bytes)

theorem Position.within_body (position : Position) (document : Document)
    (accepted : position.valid document = true) (body : position.field = .body) :
    position.start ≤ position.stop ∧ position.stop ≤ document.body.bytes := by
  simpa [valid, body] using accepted

def postingTable (source : ObjectRef) (term : ObjectRef) : String :=
  (toJson ("ordered-postings.v1", source.id, term.id)).compress

def fieldPostingTable (source : ObjectRef) (field : Field) (term : ObjectRef) : String :=
  (toJson ("ordered-field-postings.v1", source.id, field, term.id)).compress

def layoutKey (owner : ObjectRef) (field : Field) : String :=
  (toJson ("logical-layout", owner.id, field)).compress

def lineTable (owner : ObjectRef) (field : Field) (escaped : Bool) : String :=
  (toJson ("source-lines.v1", owner.id, field, escaped)).compress

def lineLayoutKey (owner : ObjectRef) (field : Field) : String :=
  (toJson ("source-line-layout.v1", owner.id, field)).compress

def ownerSurfacesTable (owner : ObjectRef) (field : Field) : String :=
  (toJson ("owner-surfaces", owner.id, field)).compress

def surfacePostingTable (source : ObjectRef) (field : Field) (surface : ObjectRef) : String :=
  (toJson ("ordered-surface-postings.v1", source.id, field, surface.id)).compress

/-- Source-independent nomination only; admission still checks the owner's
source. This avoids enumerating every historical source directory on a query. -/
def workSurfaceTable (surface : ObjectRef) : String :=
  (toJson ("ordered-work-surfaces.v1", surface.id)).compress

def workSurfaceReady : String := "work-surface-ready.v1"
def workSurfacePopulation : String := "work-surface-population.v1"

def anchorsTable (owner : ObjectRef) (field : Field) (surface : ObjectRef) : String :=
  (toJson ("surface-anchors", owner.id, field, surface.id)).compress

/-- Anchor heads share one fixed-width nested radix.  The addressed value
retains the complete lane and width and is checked on every read, so a digest
collision is rejected rather than aliasing two sources. -/
def anchorHeadsTable : String := "surface-anchor-heads.v4"

def anchorHeadAddress (lane : String) (width : Nat) : Radix.Key :=
  bits (Blake3.digest "eggshell.surface-anchor-head.v4".toUTF8
    [lane.toUTF8, (toString width).toUTF8])

def frequencyKey (term : ObjectRef) : String := (toJson ("frequency", term.id)).compress
def populationKey : String := (toJson ("population", "owners")).compress

def nextOrdinalKey : String := "next-owner-ordinal.v1"
def ordinalKey (owner : ObjectRef) : String := (toJson ("owner-ordinal.v1", owner.id)).compress

/-- Point membership uses the same stable rank as ordered enumeration. Rank
allocation is independent of population, so deletions never reuse a rank. -/
def member (snapshot : Snapshot) (table : String) (owner : ObjectRef) : IO (Option ObjectRef) := do
  let some ordinal ← snapshot.get (ordinalKey owner) | return none
  let rank ← counter snapshot.db.objects.store (some ordinal)
  let result ← OrderedTable.get snapshot.db.objects.store (← snapshot.tableRoot table) rank
  if let some found := result then
    unless found == owner do throw (IO.userError "ordered membership names a different owner")
  pure result

/-- Point membership in the fixed-shard ordered index. The complete logical
namespace is resolved inside the shard before the stable owner rank is read. -/
def shardedMember (snapshot : Snapshot) (scope : String) (owner : ObjectRef) :
    IO (Option ObjectRef) := do
  let some ordinal ← snapshot.get (ordinalKey owner) | return none
  let rank ← counter snapshot.db.objects.store (some ordinal)
  let result ← ShardedOrdered.get snapshot scope rank
  if let some found := result then
    unless found == owner do throw (IO.userError "sharded membership names a different owner")
  pure result

/-- A current-version binding is an explicit assertion by the source owner;
ingesting a historical document never silently advances this binding. -/
def sourceBindingKey (target : ObjectRef) : String :=
  (toJson ("source-binding", target.id)).compress

def bindSource (tx : Transaction) (source : Source) : IO Transaction := do
  let store := tx.base.db.objects.store
  let ref ← prepareSource store source
  let target ← prepareTarget store source.space source.location
  tx.set (sourceBindingKey target) (some ref)

def currentSource (target : ObjectRef) : Query.Plan String ObjectRef (Option ObjectRef) :=
  .read (sourceBindingKey target) Query.Plan.done

def evidence (store : ObjectStore) (document : Document) (position : Position) : IO ByteArray := do
  unless position.valid document do throw (IO.userError "invalid evidence position")
  let ref := match position.field with | .work => document.work | .body => document.body
  readRange store ref position.start (position.stop - position.start)

/-- This builder owns one transaction. No partially indexed document becomes
visible: body references, source postings, positions, owner membership and
statistics are published together by Transaction.commit. -/
structure Builder where
  tx : Transaction
  document : Document
  source : ObjectRef
  owner : ObjectRef
  ordinal : Nat
  replay : Bool

def begin (tx : Transaction) (document : Document) : IO Builder := do
  unless document.normalizer == "eggshell.logical.v1" do
    throw (IO.userError "document normalization profile requires its own index generation")
  let store := tx.base.db.objects.store
  let source ← prepareSource store document.source
  let owner ← store.put (DocumentFrame.encode ⟨source, document.work, document.body, document.relation⟩)
  if ← Revocation.contains tx "revoked-owners" owner then
    throw (IO.userError "this observation was retracted; a new observation or source revision is required")
  let replay := (← tx.tableGet "owners" owner.id).isSome
  let (tx, ordinal) ← if let some saved ← tx.get (ordinalKey owner) then
      pure (tx, ← counter store (some saved))
    else do
      if replay then throw (IO.userError "indexed owner needs an ordered index migration")
      let ordinal ← tx.count nextOrdinalKey
      let tx ← tx.setCount nextOrdinalKey (ordinal + 1)
      pure (← tx.setCount (ordinalKey owner) ordinal, ordinal)
  pure ⟨tx, document, source, owner, ordinal, replay⟩

/-- Feed normalized terms and their original byte positions as they become
available. No list of every term or every old document is required here. -/
def Builder.observeTerm (builder : Builder) (term : ObjectRef) (position : Position) : IO Builder := do
  unless position.valid builder.document do throw (IO.userError "index position exceeds source bytes")
  if builder.replay then return builder
  let table := postingTable builder.source term
  let first := (← OrderedTable.getPending builder.tx table builder.ordinal).isNone
  let fieldTable := fieldPostingTable builder.source position.field term
  let firstInField := (← OrderedTable.getPending builder.tx fieldTable builder.ordinal).isNone
  let mut tx := builder.tx
  if firstInField then
    tx ← OrderedTable.set tx fieldTable builder.ordinal (some builder.owner)
  if first then
    tx ← OrderedTable.set tx table builder.ordinal (some builder.owner)
    tx ← tx.tableSet ("owner-terms:" ++ builder.owner.id) term.id (some term)
    tx ← tx.setCount (frequencyKey term) (Counters.insertCount false (← tx.count (frequencyKey term)))
  pure { builder with tx }

def Builder.observe (builder : Builder) (text : String) (position : Position) : IO Builder := do
  builder.observeTerm (← putBytes builder.tx.base.db.objects.store text.toUTF8) position

def Builder.finish (builder : Builder) : IO Transaction := do
  if builder.replay then return builder.tx
  let tx ← builder.tx.tableSet "owners" builder.owner.id (some builder.owner)
  let tx ← OrderedTable.set tx ("source:" ++ builder.source.id) builder.ordinal (some builder.owner)
  tx.setCount populationKey (Counters.insertCount false (← tx.count populationKey))

/-- Nominating by a source-qualified term reads the posting root and the
current statistics in one snapshot. A missing posting root remains recorded
as a dependency, so a newly matching document invalidates reuse. -/
def nominate (source : ObjectRef) (term : ObjectRef) : Query.Plan String ObjectRef
    (Option TableRoot × Option ObjectRef × Option ObjectRef) :=
  tableRead (postingTable source term) fun postings =>
    .read populationKey fun population =>
      .read (frequencyKey term) fun frequency => .done (postings, population, frequency)

/-- Native Work admission must use this lane: a term that occurs only in an
old result cannot introduce that result as a candidate Work match. -/
def nominateWork (source : ObjectRef) (term : ObjectRef) : Query.Plan String ObjectRef
    (Option TableRoot × Option ObjectRef × Option ObjectRef) :=
  tableRead (fieldPostingTable source .work term) fun postings =>
    .read populationKey fun population =>
      .read (frequencyKey term) fun frequency => .done (postings, population, frequency)

def nominateSurface (source : ObjectRef) (surface : ObjectRef) :
    Query.Plan String ObjectRef ShardedOrdered.Root :=
  ShardedOrdered.readPlan (surfacePostingTable source .work surface)

/-- Retracting an owner follows its own term directory. It never scans other
documents or their bodies. Every affected posting, position root and count is
removed in the same transaction; old immutable snapshots retain their history. -/
def retract (tx : Transaction) (owner : ObjectRef) : IO Transaction := do
  if (← tx.tableGet "owners" owner.id).isNone then return tx
  -- Retraction changes many roots that share persistent paths.  Keep those
  -- paths in the proved aggregate-bounded overlay and publish only its final
  -- frozen image; persisting every intermediate root causes quadratic write
  -- and read amplification as the number of indexed terms grows.
  let mut tx := tx.buffer
  let store := tx.base.db.objects.store
  let document ← readDocumentFrame store owner
  let some ordinalRef ← tx.get (ordinalKey owner) |
    throw (IO.userError "retraction found an owner without its ordinal")
  let ordinal ← counter store (some ordinalRef)
  let termTable := "owner-terms:" ++ owner.id
  let mut cursor := Cursor.begin (← tx.tableRoot termTable)
  while !cursor.todo.isEmpty do
    let page ← rows store cursor
    for term in page.values do
      let count ← tx.count (frequencyKey term)
      unless count > 0 do throw (IO.userError "retraction found an inconsistent term frequency")
      tx ← OrderedTable.set tx (postingTable document.source term) ordinal none
      tx ← OrderedTable.set tx (fieldPostingTable document.source .work term) ordinal none
      tx ← OrderedTable.set tx (fieldPostingTable document.source .body term) ordinal none
      tx ← tx.setCount (frequencyKey term) (count - 1)
    cursor := page.next
  for field in [Field.work, .body] do
    let directory := ownerSurfacesTable owner field
    let mut surfaceCursor := Cursor.begin (← tx.tableRoot directory)
    while !surfaceCursor.todo.isEmpty do
      let page ← rows store surfaceCursor
      for surface in page.values do
        tx ← ShardedOrdered.set tx (surfacePostingTable document.source field surface) ordinal none
        if field == .work then
          tx ← ShardedOrdered.set tx (workSurfaceTable surface) ordinal none
        let lane := anchorsTable owner field surface
        for width in [1, 2, 3] do
          tx ← tx.nestedSet (tableKey anchorHeadsTable) (anchorHeadAddress lane width) none
      surfaceCursor := page.next
    tx ← tx.set (tableKey directory) none
    tx ← tx.set (layoutKey owner field) none
    tx ← tx.set (tableKey (lineTable owner field false)) none
    tx ← tx.set (tableKey (lineTable owner field true)) none
    tx ← tx.set (lineLayoutKey owner field) none
  let count ← tx.count populationKey
  unless count > 0 do throw (IO.userError "retraction found an inconsistent owner population")
  tx ← tx.set (tableKey termTable) none
  tx ← tx.tableSet "owners" owner.id none
  tx ← Revocation.insert tx "revoked-owners" owner
  tx ← OrderedTable.set tx ("source:" ++ document.source.id) ordinal none
  if (← tx.tableGet workSurfaceReady owner.id).isSome then
    let indexed ← tx.count workSurfacePopulation
    unless indexed > 0 do throw (IO.userError "inconsistent Work surface population")
    tx ← tx.tableSet workSurfaceReady owner.id none
    tx ← tx.setCount workSurfacePopulation (indexed - 1)
  tx ← tx.setCount populationKey (count - 1)
  tx.freeze

end Eggshell.DB.MemoryIndex

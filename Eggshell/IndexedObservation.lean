module

public import Eggshell.PluginModel
public import Eggshell.DB.NativeWrite
public import Eggshell.DB.NativeSizeIndex
public import Eggshell.DB.NativeDisplay
public import Eggshell.DB.TextIndex
public import Eggshell.DB.IndexProgress
public import Eggshell.DB.RootCatalog
public import Eggshell.Storage.JsonStream

@[expose] public section
namespace Eggshell.Plugin.IndexedObservation
open Storage GraphCodec DB DB.StoredMeaning

/-- The body is represented by a native Atom frame, backed by immutable
chunks. This writer's interface cannot require materializing that body. -/
structure Input where
  session : ObjectRef
  turn : ObjectRef
  cwd : ObjectRef
  useId : ObjectRef
  work : ObjectRef
  response : ObjectRef
  freshness : Option ObjectRef := none

def Input.occurrenceArguments (input : Input) : List (Authority × ObjectRef) :=
  [(.semantic, input.response), (.semantic, input.work),
    (.exact, input.session), (.exact, input.turn), (.exact, input.useId), (.exact, input.cwd)] ++
    input.freshness.toList.map (fun ref => (.exact, ref))

def Input.occurrence (input : Input) : Object :=
  NativeWrite.relation .occurrence input.occurrenceArguments

def Input.outcomeArguments (input : Input) : List (Authority × ObjectRef) :=
  [(.semantic, input.work), (.semantic, input.response), (.exact, input.occurrence.reference)]

def Input.outcome (input : Input) : Object :=
  NativeWrite.relation .outcome input.outcomeArguments

def Input.cells (input : Input) : List Object :=
  NativeWrite.cells input.occurrenceArguments ++ [input.occurrence] ++
    NativeWrite.cells input.outcomeArguments ++ [input.outcome]

/-- This adapter makes the same native graph constructors as
compileOperationOutcomes; it does not invent a new memory semantics. -/
def Input.write (input : Input) (store : ObjectStore) : IO ObjectRef := do
  let occurrence ← NativeWrite.writeRelation store .occurrence input.occurrenceArguments
  NativeWrite.writeRelation store .outcome
    [(.semantic, input.work), (.semantic, input.response), (.exact, occurrence)]

structure Meaning (image : Image) (input : Input) (session turn : Value)
    (tool : ToolEvent) (cwd : String) : Prop where
  sessionAt : ValueAt image input.session session
  turnAt : ValueAt image input.turn turn
  cwdAt : ValueAt image input.cwd (.text cwd)
  useIdAt : ValueAt image input.useId (.text tool.useId)
  workAt : ValueAt image input.work (.text (canonicalToolWork tool))
  responseAt : ValueAt image input.response (.text (canonicalJson tool.response))
  freshnessAt : NativeWrite.ReferencesAt image
    (input.freshness.toList.map (fun ref => (.exact, ref)))
    ((nativeFreshness tool cwd).toList.map Ref.exact)

/-- Native Outcome identity, orientation and Exact provenance survive writing
references directly. The response bytes occur only in the interpretation. -/
theorem write_meaning (image : Image) (input : Input) (session turn : Value)
    (tool : ToolEvent) (cwd : String) (meaning : Meaning image input session turn tool cwd)
    (stored : NativeWrite.Published image input.cells) :
    ValueAt image input.outcome.reference (compileOperationOutcomes session turn tool cwd).2 := by
  have occurrence : ValueAt image input.occurrence.reference (nativeOccurrence session turn tool cwd) := by
    apply NativeWrite.relation_meaning image .occurrence input.occurrenceArguments
      (nativeOccurrenceArguments session turn tool cwd)
    · exact .cons _ _ _ _ _ meaning.responseAt (.cons _ _ _ _ _ meaning.workAt
        (.cons _ _ _ _ _ meaning.sessionAt (.cons _ _ _ _ _ meaning.turnAt
        (.cons _ _ _ _ _ meaning.useIdAt (.cons _ _ _ _ _ meaning.cwdAt meaning.freshnessAt)))))
    · intro object member
      apply stored object
      simp only [Input.cells, List.mem_append, List.mem_singleton]
      have selected : object ∈ NativeWrite.cells input.occurrenceArguments ∨ object = input.occurrence := by
        simpa only [Input.occurrence, List.mem_append, List.mem_singleton] using member
      exact Or.inl (Or.inl selected)
  apply NativeWrite.relation_meaning image .outcome input.outcomeArguments
    [(.semantic, .text (canonicalToolWork tool)), (.semantic, .text (canonicalJson tool.response)),
      (.exact, nativeOccurrence session turn tool cwd)]
  · exact .cons _ _ _ _ _ meaning.workAt (.cons _ _ _ _ _ meaning.responseAt
      (.cons _ _ _ _ _ occurrence .nil))
  · intro object member
    apply stored object
    simp only [Input.cells, List.mem_append, List.mem_singleton]
    have selected : object ∈ NativeWrite.cells input.outcomeArguments ∨ object = input.outcome := by
      simpa only [Input.outcome, List.mem_append, List.mem_singleton] using member
    rcases selected with earlier | finalCell
    · exact Or.inl (Or.inr earlier)
    · exact Or.inr finalCell

def writeText (store : ObjectStore) (text : String) : IO ObjectRef := do
  let payload ← DB.putBytes store text.toUTF8
  store.put (ValueFrame.atom payload).encode

/-- Compatibility preparation for existing in-memory events. The native
writer and indexer below consume only references, so a streaming capture
adapter can supply these same frames without this preparation step. -/
def prepare (store : ObjectStore) (session turn cwd : String) (tool : ToolEvent) : IO Input := do
  pure {
    session := ← writeText store session, turn := ← writeText store turn,
    cwd := ← writeText store cwd, useId := ← writeText store tool.useId,
    work := ← writeText store (canonicalToolWork tool),
    response := ← writeText store (canonicalJson tool.response),
    freshness := ← (Freshness.observed cwd tool.name tool.input tool.response).mapM
      (fun certificate => writeText store (Lean.toJson certificate).compress) }

/-- The same certificate as the native compiler, with decoded response pages
rather than a resident response String. Only the file-reader input metadata
has a bounded decode; unsupported schemas keep their entire observation. -/
def prepareFreshness (store : ObjectStore) (cwd name : String)
    (input response : ObjectRef) : IO (Option ObjectRef) := do
  unless ["read_file", "Read"].contains name do return none
  if input.bytes > 8192 then return none
  let some text := String.fromUTF8? (← DB.readRange store input 0 input.bytes) |
    throw (IO.userError "invalid reader input UTF-8")
  let some json := (Lean.Json.parse text).toOption | return none
  let some path := Freshness.fullReader name json | return none
  let some relative := Freshness.relativeName cwd path | return none
  if response.bytes < 2 then return none
  unless (← DB.readRange store response 0 1) == "\"".toUTF8 do return none
  let reader ← JsonFields.Reader.createRange store response ⟨0, response.bytes⟩
  let (_, decoded) ← JsonStream.string reader store true
  let some decoded := decoded | throw (IO.userError "missing decoded file evidence")
  unless (← reader.absolute.get) == response.bytes do
    throw (IO.userError "file evidence is not a complete JSON string")
  let mut content := Freshness.initial
  let mut offset := 0
  while offset < decoded.bytes do
    let page ← DB.readRange store decoded offset (min Freshness.pageBytes (decoded.bytes - offset))
    content := Freshness.advance content page
    offset := offset + page.size
  writeText store (Lean.toJson (Freshness.Certificate.mk "eggshell.full-file.v1" name relative content)).compress
    |>.map some

/-- Missing selected fields preserve native `getD null`; an unindexed field
is an error, never silently substituted with null. -/
def normalizeField (source target : ObjectStore) (index : JsonFields.Index) (key : String) : IO ObjectRef := do
  let some (_, span) := index.fields.find? (fun (name, _) => name == key) |
    throw (IO.userError "receipt field was not indexed")
  match span with
  | none => DB.putBytes target "null".toUTF8
  | some span => JsonStream.normalize source target index.source span

/-- A captured hook is consumed directly from immutable field ranges. No
ToolEvent, Json AST, response String, or whole native Value is constructed.
Inline receipts retain their existing explicit compatibility boundary. -/
def prepareReceipt (store : ObjectStore) (files : SessionFiles) (receipt : ToolReceipt)
    (session turn cwd : String) : IO Input := do
  unless files.directory.fileName == some session do
    throw (IO.userError "receipt preparation belongs to another session")
  match ← openToolReceipt files receipt with
  | .inline tool => prepare store session turn cwd tool
  | .captured name useId objects index =>
    let input ← normalizeField objects.store store index "tool_input"
    let response ← normalizeField objects.store store index "tool_response"
    let work ← ByteWriter.create store
    work.text name
    work.text "\n"
    work.copyRange store input 0 input.bytes
    let work ← work.finish
    pure {
      session := ← writeText store session, turn := ← writeText store turn,
      cwd := ← writeText store cwd, useId := ← writeText store useId,
      work := ← store.put (ValueFrame.atom work).encode,
      response := ← store.put (ValueFrame.atom response).encode,
      freshness := ← prepareFreshness store cwd name input response }

/-- A native owner is stored and indexed in the same uncommitted root. The
caller publishes the transaction only after this returns. Native result bytes
are read by TextIndex in pages, not restored into a Value or String. -/
def append (tx : DB.Transaction) (source : MemoryIndex.Source) (input : Input) :
    IO (DB.Transaction × ObjectRef) := do
  let store := tx.base.db.objects.store
  let owner ← input.write store
  let some envelope ← NativeFrame.load store owner |
    throw (IO.userError "written native observation has no Outcome prefix")
  let some work ← NativeFrame.loadAtom store envelope.work |
    throw (IO.userError "native Work is not an Atom")
  let some body ← NativeFrame.loadAtom store envelope.outcome |
    throw (IO.userError "native Outcome is not an Atom")
  let tx ← DB.NativeSizeIndex.ensure tx ⟨.value, owner⟩
  let tx ← DB.NativeDisplay.ensure tx owner
  let indexed ← TextIndex.ingest tx {source, work, body, relation := owner}
  let indexed ← indexed.tableSet "native-observations" owner.id (some owner)
  pure (← RootCatalog.insert indexed owner, owner)

/-- The full binding is indexed, not merely its finite display hash. Each
chat supplies its own Database; no shared execution slot or wait is added. -/
def receiptBinding (receipt : ToolReceipt) (session turn cwd : String)
    (source : MemoryIndex.Source) : String :=
  (Lean.toJson ("eggshell.indexed-receipt.v1", receipt, session, turn, cwd, source)).compress

def receiptProgressKey (db : DB.Head) (binding : String) : String :=
  Blake3.hex (Blake3.digest "eggshell.indexed-progress.v1".toUTF8
    [db.identity.toUTF8, binding.toUTF8])

structure Publication where
  document : ObjectRef
  relation : ObjectRef
  deriving Repr, BEq, DecidableEq

def committedPublicationWith (identity : String) (store : ObjectStore)
    (getKey : String → IO (Option ObjectRef))
    (annotation : ObjectRef → String → IO (Option String))
    (binding : String) : IO (Option Publication) := do
  let tableGet := fun table key => DB.tableLookupWith store getKey table (DB.bits key.toUTF8)
  let some ref ← tableGet "native-receipts" binding | return none
  let .record "eggshell.native.receipt.v1" [document, outcome] ← store.get ref |
    throw (IO.userError "invalid committed native receipt")
  if ← Revocation.containsWith identity store getKey "revoked-owners" document then
    throw (IO.userError "native receipt was retracted; a new observation is required")
  unless (← tableGet "owners" document.id) == some document &&
      (← tableGet "native-observations" outcome.id) == some outcome do
    throw (IO.userError "native receipt is missing its committed index")
  unless ← RootCatalog.memberWith store getKey outcome do
    throw (IO.userError "native receipt has no committed root catalog entry")
  let _ ← DB.NativeSizeIndex.requireWith identity store getKey ⟨.value, outcome⟩
  let _ ← DB.NativeDisplay.requireWith identity annotation outcome
  pure (some ⟨document, outcome⟩)

def committedReceiptWith (identity : String) (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (annotation : ObjectRef → String → IO (Option String))
    (binding : String) : IO (Option ObjectRef) := do
  let publication ← committedPublicationWith identity store getKey annotation binding
  pure (publication.map (·.relation))

def committedPublication (snapshot : DB.Snapshot) (binding : String) : IO (Option Publication) :=
  committedPublicationWith snapshot.head.identity snapshot.db.objects.store snapshot.get
    snapshot.db.session.annotation binding

def committedReceipt (snapshot : DB.Snapshot) (binding : String) : IO (Option ObjectRef) := do
  let publication ← committedPublication snapshot binding
  pure (publication.map (·.relation))

/-- Persist the immutable private root and cursor before acknowledging a
progress step. A crash before publication never exposes incomplete postings.
The original receipt remains durable and is not acknowledged/removed here. -/
def checkpointIndex (identity : ObjectRef) (binding : String)
    (job : TextIndex.Job) : IO Unit := do
  let db := job.builder.tx.base.db
  let root ← db.session.stage fun staged => do
    let progress ← DB.IndexProgress.write (job.withSession staged)
    staged.store.put (.record "eggshell.native.progress.v1" [identity, progress])
  db.checkpoint (receiptProgressKey job.builder.tx.base.head binding) root

/-- The common resumable document publication path for a native tool outcome
or the parent turn's result. No already-completed save reopens its capture. -/
def saveDocumentPublication (db : DB.Database) (binding : String)
    (prepare : ObjectStore → IO MemoryIndex.Document)
    (observe : TextIndex.Job → IO Unit := fun _ => pure ())
    (publish : DB.CommitBoundary → IO Unit := fun _ => pure ())
    (preceding : List ObjectRef := [])
    (prepareRoots : DB.Transaction → IO DB.Transaction := pure) : IO Publication := do
  let snapshot ← db.snapshot
  let key := receiptProgressKey snapshot.head binding
  if let some completed ← committedPublication snapshot binding then
    for root in preceding do
      unless ← RootCatalog.member snapshot root do
        throw (IO.userError "native document publication lost its prefix roots")
    let checked ← prepareRoots (DB.Transaction.begin snapshot)
    -- Versioned derived indexes can be absent in an older native DB. Rebuild
    -- only the replayed roots, with the same CAS publication as a fresh save;
    -- the committed observation and original capture remain untouched.
    let _ ← checked.commit publish
    db.retireProgress key
    return completed
  let store := db.objects.store
  let identity ← DB.putBytes store binding.toUTF8
  let saved ← db.progress key
  let startPrepared := fun (prepare : ObjectStore → IO MemoryIndex.Document) => do
    let prepared ← db.session.stage fun staged => do
      let live : DB.Snapshot := {snapshot with db := {db with session := staged}}
      let job ← TextIndex.start (DB.Transaction.begin live).buffer (← prepare staged.store)
      pure {job with builder := {job.builder with tx := ← job.builder.tx.freeze}}
    pure (prepared.withSession db.session)
  let job ← if let some saved := saved then do
      let .record "eggshell.native.progress.v1" [original, progress] ← store.get saved |
        throw (IO.userError "invalid native index checkpoint")
      unless original == identity do throw (IO.userError "native index checkpoint identity differs")
      let frame ← DB.IndexProgress.inspect store progress
      if DB.publishable frame.base snapshot.head then DB.IndexProgress.read db progress
      else do
        -- Another completed transaction changed global statistics. Keep the
        -- prepared immutable native body, but rebuild this private index from
        -- the new snapshot instead of overwriting the other transaction.
        startPrepared (fun batched => MemoryIndex.readDocument batched frame.owner)
    else do
      startPrepared prepare
  let checkpoint := fun job => do
    checkpointIndex identity binding job
    observe job
  let ready ← job.run checkpoint
  let outcome := ready.builder.document.relation
  -- Size receipts and their disk traversal share the existing private root.
  -- A restart resumes both text indexing and completed structural work; no
  -- search can observe an owner without its final exact measurement.
  let measured ← DB.NativeSizeIndex.ensure ready.builder.tx ⟨.value, outcome⟩ fun tx =>
    checkpoint {ready with builder := {ready.builder with tx}}
  let measured ← DB.NativeDisplay.ensure measured outcome fun tx =>
    checkpoint {ready with builder := {ready.builder with tx}}
  let ready := {ready with builder := {ready.builder with tx := measured}}
  let batched ← db.session.stage fun staged => do
    let current := ready.builder.tx
    let live : DB.Transaction := {current with base := {current.base with db := {db with session := staged}}}
    let receiptRef ← staged.store.put (.record "eggshell.native.receipt.v1" [ready.builder.owner, outcome])
    let tx ← live.buffer.tableSet "native-observations" outcome.id (some outcome)
    let tx ← tx.tableSet "native-receipts" binding (some receiptRef)
    tx.freeze
  let prepared ← prepareRoots {batched with base := {batched.base with db}}
  let batched ← db.session.stage fun staged => do
    let live : DB.Transaction := {prepared with base := {prepared.base with db := {db with session := staged}}}
    let mut tx := live.buffer
    for root in preceding do tx ← RootCatalog.insert tx root
    tx ← RootCatalog.insert tx outcome
    tx.freeze
  let tx := {batched with base := {batched.base with db}}
  let ready := {ready with builder := {ready.builder with tx}}
  checkpointIndex identity binding ready
  let _ ← tx.commit publish
  db.retireProgress key
  pure ⟨ready.builder.owner, outcome⟩

def saveDocument (db : DB.Database) (binding : String)
    (prepare : ObjectStore → IO MemoryIndex.Document)
    (observe : TextIndex.Job → IO Unit := fun _ => pure ())
    (publish : DB.CommitBoundary → IO Unit := fun _ => pure ())
    (preceding : List ObjectRef := [])
    (prepareRoots : DB.Transaction → IO DB.Transaction := pure) : IO ObjectRef := do
  pure (← saveDocumentPublication db binding prepare observe publish preceding prepareRoots).relation

/-- Capture -> native references -> resumable indexing -> atomic publication
of owner, roots, postings, statistics and the completion binding. -/
def saveReceiptPublication (db : DB.Database) (files : SessionFiles) (receipt : ToolReceipt)
    (session turn cwd : String) (source : MemoryIndex.Source)
    (observe : TextIndex.Job → IO Unit := fun _ => pure ())
    (publish : DB.CommitBoundary → IO Unit := fun _ => pure ()) : IO Publication := do
  unless files.directory.fileName == some session do
    throw (IO.userError "receipt save belongs to another session")
  saveDocumentPublication db (receiptBinding receipt session turn cwd source) (fun store => do
    let prepared ← prepareReceipt store files receipt session turn cwd
    let owner ← prepared.write store
    let some envelope ← NativeFrame.load store owner | throw (IO.userError "missing native Outcome")
    let some work ← NativeFrame.loadAtom store envelope.work | throw (IO.userError "missing Work Atom")
    let some body ← NativeFrame.loadAtom store envelope.outcome | throw (IO.userError "missing Outcome Atom")
    pure {source, work, body, relation := owner}) observe publish

def saveReceipt (db : DB.Database) (files : SessionFiles) (receipt : ToolReceipt)
    (session turn cwd : String) (source : MemoryIndex.Source)
    (observe : TextIndex.Job → IO Unit := fun _ => pure ())
    (publish : DB.CommitBoundary → IO Unit := fun _ => pure ()) : IO ObjectRef := do
  pure (← saveReceiptPublication db files receipt session turn cwd source observe publish).relation

end Eggshell.Plugin.IndexedObservation

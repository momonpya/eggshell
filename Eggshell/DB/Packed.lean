module

public import Eggshell.DB.Segment
public import Eggshell.DB.Retention
public import Eggshell.DB.ImmutableCache
public import Eggshell.DB.ObjectRun
public import Eggshell.DB.CandidateLog
public import Eggshell.DB.StageSeen

@[expose] public section
namespace Eggshell.DB.Packed
open Lean Storage

def blockBytes : Nat := 4096

/-- One unpublished object-run batch. Resident rows are bounded and may be
flushed to sealed provisional runs; neither form becomes visible until the
physical catalog publication at the end of `stage`. -/
structure Batch where
  active : IO.Ref Bool
  buffer : IO.Ref ObjectRun.Buffer
  seen : IO.Ref StageSeen.Filter
  runs : IO.Ref (List ObjectRun.Run)
  opened : ObjectRun.Opened
  stage : System.FilePath
  planned : IO.Ref (List String)
  candidates : IO.Ref (List ObjectRef)
  queue : CandidateLog.Cursor
  queueFresh : Bool
  replacedQueue : Option String
  queueWritten : IO.Ref Bool
  retirementQueue : CandidateLog.Cursor
  retirementQueueFresh : Bool
  replacedRetirementQueue : Option String
  retirementQueueWritten : IO.Ref Bool

/-- One chat-local writer owns a non-waiting OS guard. Readers never acquire
this guard: immutable manifest and page addresses survive publication.
No SQL connection, shared queue, PID expiry, or client-count limit is used. -/
structure Session where
  writer : Segment.Writer
  directory : System.FilePath
  alive : IO.Ref Bool
  inStage : IO.Ref Bool
  retainedCache : IO.Ref (List ObjectRef)
  objects : IO.Ref ImmutableCache.Cache
  userTouched : IO.Ref Bool
  staging : Option (IO.Ref Bool) := none
  catalog : IO.Ref ObjectRun.Catalog
  opened : IO.Ref ObjectRun.Opened
  batch : Option Batch := none

def objectCatalog : String := "immutable-objects.v1"
def objectRunDirectory (directory : System.FilePath) : System.FilePath := directory / "object-runs"
def objectStageDirectory (directory : System.FilePath) : System.FilePath :=
  objectRunDirectory directory / "stages"
def objectBufferBytes : Nat := 1024 * 1024

def firstDirectoryEntry? (directory : System.FilePath) : IO (Option String) := do
  let handle ← FileSystem.openDirectory directory.toString
  try FileSystem.nextDirectory handle
  finally FileSystem.closeDirectory handle

def removeEmptyDirectory (directory : System.FilePath) : IO Bool := do
  unless ← directory.pathExists do return false
  if (← firstDirectoryEntry? directory).isSome then return false
  IO.FS.removeDir directory
  pure true

def Batch.reserve (batch : Batch) (run : String) : IO Unit := do
  unless RunFile.validDigest run do throw (IO.userError "invalid staged run identity")
  FileSystem.immutableBytes (batch.stage / run) ByteArray.empty
  batch.planned.modify (run :: ·)

def Batch.clearMarkers (batch : Batch) : IO Unit := do
  for run in ← batch.planned.get do
    let _ ← FileSystem.removeRegular (batch.stage / run).toString
    pure ()
  let _ ← removeEmptyDirectory batch.stage
  for parent in batch.stage.parent do
    let _ ← removeEmptyDirectory parent
    pure ()
  pure ()

def candidateRotateBytes : Nat := 1024 * 1024

def Batch.flushCandidates (batch : Batch) (directory : System.FilePath) : IO Unit := do
  let refs ← batch.candidates.get
  if refs.isEmpty then return
  if batch.queueFresh && !(← batch.queueWritten.get) then batch.reserve batch.queue.run
  CandidateLog.append (objectRunDirectory directory) batch.queue.run refs.reverse
  batch.queueWritten.set true
  batch.candidates.set []

def Batch.addCandidate (batch : Batch) (directory : System.FilePath) (ref : ObjectRef) : IO Unit := do
  batch.candidates.modify (ref :: ·)
  if (← batch.candidates.get).length ≥ CandidateLog.pageItems then
    batch.flushCandidates directory

def retirementRef (retired : ObjectRun.Retired) : ObjectRef :=
  ⟨retired.run, retired.epoch, 0⟩

def retiredFromRef (ref : ObjectRef) : Except String ObjectRun.Retired := do
  unless ref.valid && ref.height == 0 do throw "invalid retired-run queue item"
  pure ⟨ref.id, ref.bytes⟩

def Batch.appendRetirements (batch : Batch) (directory : System.FilePath)
    (items : List ObjectRun.Retired) : IO Unit := do
  if items.isEmpty then return
  if batch.retirementQueueFresh && !(← batch.retirementQueueWritten.get) then
    batch.reserve batch.retirementQueue.run
  CandidateLog.append (objectRunDirectory directory) batch.retirementQueue.run
    (items.map retirementRef)
  batch.retirementQueueWritten.set true

def Session.check (session : Session) : IO Unit := do
  unless ← session.alive.get do throw (IO.userError "indexed database session is closed")
  for scope in session.staging do
    unless ← scope.get do throw (IO.userError "indexed staging scope is closed")

def Session.checkDurable (session : Session) : IO Unit := do
  session.check
  unless session.staging.isNone && !(← session.inStage.get) do
    throw (IO.userError "indexed publication requires completed staging")

def Session.remember (session : Session) (ref : ObjectRef) (object : Object) : IO Unit := do
  session.retainedCache.modify (Retention.remember ref (Segment.dependencies object))
  session.objects.modify (fun cache => ImmutableCache.remember cache ref object)

def Session.findObject? (session : Session) (ref : ObjectRef) : IO (Option Object) := do
  session.check
  for batch in session.batch do
    if let some object ← IO.ofExcept ((← batch.buffer.get).object? ref) then return some object
    if (← batch.seen.get).mayContain ref.id then
      if let some object ← batch.opened.get? ref then return some object
  (← session.opened.get).get? ref

def Session.findCount? (session : Session) (ref : ObjectRef) : IO (Option Nat) := do
  session.check
  for batch in session.batch do
    match (← batch.buffer.get).changes[ObjectRun.countKey ref]? with
    | some none => return none
    | some (some bytes) =>
        let count ← IO.ofExcept (ObjectRun.Count.decode bytes)
        unless count.ref == ref do throw (IO.userError "resident count differs from its key")
        return some count.incoming
    | none =>
        if (← batch.seen.get).mayContain ref.id then
          if let some count ← batch.opened.count? ref then return some count
  (← session.opened.get).count? ref

def Session.readRetained (session : Session) (ref : ObjectRef) : IO Object := do
  session.check
  session.userTouched.set true
  let (object, cache) ← ImmutableCache.readM (fun ref => do
    let some object ← session.findObject? ref | throw (IO.userError "immutable object is missing")
    pure object) (← session.objects.get) ref
  session.objects.set cache
  session.retainedCache.modify (Retention.remember ref (Segment.dependencies object))
  pure object

def Session.flushBatch (session : Session) : IO Unit := do
  let some batch := session.batch | throw (IO.userError "object flush requires an active stage")
  let buffer ← batch.buffer.get
  if buffer.changes.isEmpty then
    batch.flushCandidates session.directory
    return
  let identity ← RunFile.freshIdentity
  batch.reserve identity
  let run ← ObjectRun.writeAt (objectRunDirectory session.directory) identity buffer.changes
  batch.runs.modify (run :: ·)
  batch.buffer.set ObjectRun.empty
  batch.flushCandidates session.directory

def Session.setCountStaged (session : Session) (ref : ObjectRef) (incoming : Nat) : IO Unit := do
  let some batch := session.batch | throw (IO.userError "count update has no active stage")
  let next := (← batch.buffer.get).setCount ref incoming
  batch.buffer.set next
  batch.seen.modify (·.remember ref.id)
  if next.charged ≥ objectBufferBytes then session.flushBatch

def Session.changeCountStaged (session : Session) (ref : ObjectRef) (added : Bool)
    (reason : String := "dependency") : IO Unit := do
  let some incoming ← session.findCount? ref |
    throw (IO.userError "counted immutable object is missing")
  let next ← IO.ofExcept ((ObjectRun.changedCount incoming added).mapError fun message =>
    s!"{message}: {ref.id} incoming={incoming} reason={reason}")
  session.setCountStaged ref next
  if !added && next == 0 then
    let some batch := session.batch | throw (IO.userError "candidate update has no active stage")
    batch.addCandidate session.directory ref

def Session.putStaged (session : Session) (object : Object) : IO ObjectRef := do
  session.check
  session.userTouched.set true
  let some batch := session.batch | throw (IO.userError "immutable write has no active stage")
  let encoded := object.encode
  let decoded ← IO.ofExcept (Object.decode encoded)
  unless decoded = object && encoded.size ≤ Segment.pageBytes do
    throw (IO.userError "invalid immutable object")
  if let .data bytes := object then
    unless bytes.size ≤ blockBytes do throw (IO.userError "data block exceeds indexed partition")
  let ref := object.reference
  for child in Segment.dependencies object do
    unless child.height < ref.height do throw (IO.userError "immutable dependency is non-decreasing")
  -- Content-addressed token and surface objects recur heavily in ordinary
  -- text. A session cache entry was already decoded, reference-checked and
  -- protected by this writer scope. Requiring both the complete ObjectRef and
  -- the complete object prevents a collision from becoming an alias while
  -- avoiding a scan of immutable runs for every repeated token window.
  if let some cached := ImmutableCache.lookup (← session.objects.get) ref then
    unless cached.object == object do throw (IO.userError "immutable cache collision")
    session.remember ref object
    return ref
  for child in Segment.dependencies object do
    let _ ← session.readRetained child
    pure ()
  if let some previous ← session.findObject? ref then
    unless previous = object do throw (IO.userError "immutable object collision")
  else
    if let some incoming ← session.findCount? ref then
      throw (IO.userError s!"immutable body lookup missed an existing count: {ref.id} incoming={incoming}")
    let next ← IO.ofExcept ((← batch.buffer.get).insert object)
    let next := next.setCount ref 0
    batch.buffer.set next
    batch.seen.modify (·.remember ref.id)
    batch.addCandidate session.directory ref
    for child in Segment.dependencies object do session.changeCountStaged child true "new-parent"
    if next.charged ≥ objectBufferBytes then session.flushBatch
  session.remember ref object
  pure ref

/-- A failed batch restores its private index root. Orphaned append bytes are
not visible in the committed index. Escaped or poisoned scopes fail closed.
Logical collection never unlinks old physical reader pages. -/
def Session.stage (session : Session) (action : Session → IO α) : IO α := do
  session.checkDurable
  let before ← session.writer.manifest.get
  let active ← IO.mkRef true
  let publishing ← IO.mkRef false
  let runs ← IO.mkRef ([] : List ObjectRun.Run)
  let current ← session.catalog.get
  let stages := objectStageDirectory session.directory
  FileSystem.durableDirectory stages
  let stage := stages / (← RunFile.freshIdentity)
  FileSystem.durableDirectory stage
  let planned ← IO.mkRef ([] : List String)
  let (queue, queueFresh, replacedQueue) ← match current.queue with
    | none => pure (⟨← RunFile.freshIdentity, RunFile.magic.size, 0⟩, true, none)
    | some queue =>
        let head ← RunFile.readHead (objectRunDirectory session.directory) queue.run
        if queue.offset == head.extent.bytes && queue.index == 0 &&
            candidateRotateBytes ≤ head.extent.bytes then
          pure (⟨← RunFile.freshIdentity, RunFile.magic.size, 0⟩, true, some queue.run)
        else pure (queue, false, none)
  let (retirementQueue, retirementQueueFresh, replacedRetirementQueue) ←
    match current.retirementQueue with
    | none => pure (⟨← RunFile.freshIdentity, RunFile.magic.size, 0⟩, true, none)
    | some queue =>
        let head ← RunFile.readHead (objectRunDirectory session.directory) queue.run
        if queue.offset == head.extent.bytes && queue.index == 0 &&
            candidateRotateBytes ≤ head.extent.bytes then
          pure (⟨← RunFile.freshIdentity, RunFile.magic.size, 0⟩, true, some queue.run)
        else pure (queue, false, none)
  let provisional : ObjectRun.Opened :=
    ⟨objectRunDirectory session.directory, runs, ← IO.mkRef [], ← IO.mkRef {}⟩
  let batch : Batch := ⟨active, ← IO.mkRef ObjectRun.empty, ← IO.mkRef {}, runs, provisional, stage, planned,
    ← IO.mkRef [], queue, queueFresh, replacedQueue, ← IO.mkRef false,
    retirementQueue, retirementQueueFresh, replacedRetirementQueue, ← IO.mkRef false⟩
  let nextCatalog ← IO.mkRef (none : Option ObjectRun.Catalog)
  let nextOpened ← IO.mkRef (none : Option ObjectRun.Opened)
  session.inStage.set true
  try
    let staged := {session with staging := some active, batch := some batch}
    let result ← session.writer.withBuffer do
      let result ← action staged
      staged.check
      staged.flushBatch
      let added ← batch.runs.get
      unless added.isEmpty do
        let compacted ← ObjectRun.compactAdded (objectRunDirectory session.directory) batch.reserve added
          current.runs
        let active := compacted.runs
        let newlyRetired := compacted.retired.map fun run => (⟨run, before.epoch⟩ : ObjectRun.Retired)
        let queueWritten ← batch.queueWritten.get
        let queueRetired := if queueWritten then batch.replacedQueue.toList.map fun run =>
            (⟨run, before.epoch⟩ : ObjectRun.Retired)
          else []
        let retirementQueueRetired := batch.replacedRetirementQueue.toList.map fun run =>
          (⟨run, before.epoch⟩ : ObjectRun.Retired)
        let abandonedMerge := current.merging.toList.map fun plan =>
          (⟨plan.output, before.epoch⟩ : ObjectRun.Retired)
        batch.appendRetirements session.directory
          (newlyRetired ++ queueRetired ++ retirementQueueRetired ++ abandonedMerge)
        let retirementQueueWritten ← batch.retirementQueueWritten.get
        let catalog : ObjectRun.Catalog := {
          runs := active
          retired := current.retired
          merging := none
          queue := if queueWritten then some batch.queue else current.queue
          retirementQueue := if retirementQueueWritten then some batch.retirementQueue
            else current.retirementQueue }
        if retirementQueueWritten then
          session.writer.manifest.modify fun manifest => {manifest with externalRetirement := true}
        unless catalog.valid do
          throw (IO.userError "immutable object compaction produced an invalid catalog")
        let payload := catalog.encode
        unless payload.utf8ByteSize ≤ 49152 do
          throw (IO.userError s!"immutable object catalog requires compaction before publication: runs={catalog.runs.length} retired={catalog.retired.length} bytes={payload.utf8ByteSize} shapes={catalog.runs.take 12 |>.map fun run => (run.input.root.rows, run.input.extent.bytes)}")
        session.writer.setCatalog objectCatalog payload
        nextCatalog.set (some catalog)
        let opened ← session.opened.get
        nextOpened.set (some ⟨opened.directory, ← IO.mkRef active, opened.readers, opened.pages⟩)
      pure result
    publishing.set true
    session.writer.publish
    for catalog in ← nextCatalog.get do session.catalog.set catalog
    for opened in ← nextOpened.get do session.opened.set opened
    try batch.clearMarkers catch _ => pure ()
    pure result
  catch error =>
    if (← publishing.get) || (← session.writer.failed.get) then session.alive.set false
    else session.writer.manifest.set before
    throw error
  finally
    -- Hints derived from a private staging ancestor must not outlive rollback.
    session.retainedCache.set []
    session.objects.set ImmutableCache.empty
    active.set false
    session.inStage.set false

def Session.store (session : Session) : ObjectStore := {
  blockBytes := blockBytes
  validate := session.check
  get := session.readRetained
  put := fun object => do
    session.check
    match session.batch with
    | some _ =>
      try session.putStaged object
      catch error =>
        for active in session.staging do active.set false
        throw error
    | none => session.stage fun staged => staged.putStaged object }

def Session.root (session : Session) (name : String) : IO (Option ObjectRef) := do
  session.checkDurable
  session.userTouched.set true
  try session.writer.root name
  catch error => session.alive.set false; throw error

def Session.contains (session : Session) (ref : ObjectRef) : IO Bool := do
  session.check
  return (← session.findObject? ref).isSome

/-- Acquiring cached metadata protects its object for this operation, exactly
as acquiring its body does, without restoring the immutable body. -/
def Session.annotations (session : Session) (ref : ObjectRef) : IO Annotations.Fields := do
  session.check
  try
    let _ ← session.readRetained ref
    session.writer.externalAnnotations ref
  catch error =>
    match session.staging with
    | some active => active.set false
    | none => session.alive.set false
    throw error

def Session.annotation (session : Session) (ref : ObjectRef) (name : String) : IO (Option String) :=
  (fun fields => Annotations.lookup fields name) <$> session.annotations ref

def Session.annotate (session : Session) (ref : ObjectRef) (name value : String) : IO Unit := do
  session.check
  try
    if session.staging.isNone then session.checkDurable
    let _ ← session.readRetained ref
    session.writer.annotateExternal ref name value
    unless ← session.inStage.get do session.writer.publish
    session.retainedCache.modify (Retention.remember ref [])
  catch error =>
    match session.staging with
    | some active => active.set false
    | none => session.alive.set false
    throw error

def Session.commitRoot (session : Session) (name : String)
    (expected next : Option ObjectRef) (header : Option Segment.HeaderEdit := none) : IO Unit := do
  session.checkDurable
  try
    for ref in next do
      unless ← session.contains ref do throw (IO.userError "external root object is missing")
    session.stage fun staged => do
      staged.writer.editExternalRoot name expected next header
      if expected != next then
        for ref in next do staged.changeCountStaged ref true "root-add"
        for ref in expected do staged.changeCountStaged ref false "root-remove"
  catch error => session.alive.set false; throw error

inductive StagedCleanup where
  | idle | progress | deferred

/-- Inspect at most one durable stage marker. A marker is removed only after
its run is either found in the committed catalog or idempotently unlinked.
Directory traversal is streaming and retains no inventory. -/
def Session.cleanupStagedRun (session : Session) : IO StagedCleanup := do
  let root := objectStageDirectory session.directory
  unless ← root.pathExists do return .idle
  let some stageName ← firstDirectoryEntry? root | do
    IO.FS.removeDir root
    return .progress
  unless RunFile.validDigest stageName do
    throw (IO.userError "invalid object stage identity")
  let stage := root / stageName
  let some marker ← firstDirectoryEntry? stage | do
    IO.FS.removeDir stage
    let _ ← removeEmptyDirectory root
    return .progress
  if marker.startsWith ".egg-object-" then
    let _ ← FileSystem.removeRegular (stage / marker).toString
    return .progress
  unless RunFile.validDigest marker do
    throw (IO.userError "invalid planned object run marker")
  let path := stage / marker
  let some metadata ← FileSystem.regularMetadata? path |
    throw (IO.userError "planned object run marker disappeared")
  unless metadata.byteSize == 0 do throw (IO.userError "planned object run marker is not empty")
  let catalog ← session.catalog.get
  unless catalog.owns marker do
    unless ← ObjectRun.removeRetired (objectRunDirectory session.directory) marker do
      return .deferred
  let _ ← FileSystem.removeRegular path.toString
  let _ ← removeEmptyDirectory stage
  let _ ← removeEmptyDirectory root
  pure .progress

structure Removed (budget : Nat) where
  items : List ObjectRun.Retired := []
  bounded : items.length ≤ budget := by omega
  deferred : Bool := false

/-- Per-run guards may independently defer deletion. Already removed files
remain named by the durable retired catalog until the caller republishes the
shortened catalog, so interruption is idempotent. -/
def removeRetiredWithin (directory : System.FilePath) :
    (items : List ObjectRun.Retired) → (budget : Nat) → IO (Removed budget)
  | _, 0 => pure ⟨[], Nat.zero_le _, false⟩
  | [], Nat.succ budget => pure ⟨[], Nat.zero_le _, false⟩
  | item :: rest, Nat.succ budget => do
      unless ← ObjectRun.removeRetired directory item.run do
        return ⟨[], Nat.zero_le _, true⟩
      let removed ← removeRetiredWithin directory rest budget
      pure ⟨item :: removed.items, by
        simp only [List.length_cons]
        exact Nat.succ_le_succ removed.bounded, removed.deferred⟩

structure Retired (budget : Nat) where
  examined : Nat := 0
  bounded : examined ≤ budget := by omega
  deleted : Nat := 0
  advanced : Bool := false
  deferred : Bool := false

/-- Retire one epoch's run files. Publication of the next reader cohort
precedes deletion. The old cohort stays exclusively locked through unlink and
catalog publication, exactly matching `Epoch.deletable`. -/
def Session.retireRuns (session : Session) (budget : Nat) : IO (Retired budget) := do
  let catalog ← session.catalog.get
  let some first := catalog.retired.head? | return {}
  if budget == 0 then return {deferred := true}
  let before ← session.writer.manifest.get
  if first.epoch != before.epoch && first.epoch + 1 != before.epoch then
    throw (IO.userError "retired object run belongs to a future reader cohort")
  let mut advanced := false
  let mut current := before
  if before.epoch == first.epoch then
    let nextGuard ← Epoch.openGuard session.directory (before.epoch + 1)
    unless ← FileSystem.tryReadLock nextGuard true do return {deferred := true}
    FileSystem.unlockRead nextGuard
    session.writer.manifest.set {before with epoch := before.epoch + 1}
    session.writer.publish
    current ← session.writer.manifest.get
    advanced := true
  unless current.epoch == first.epoch + 1 do
    throw (IO.userError "retired object run outlived its reader cohort")
  let oldGuard ← Epoch.openGuard session.directory first.epoch
  unless ← FileSystem.tryReadLock oldGuard true do
    return {advanced, deferred := true}
  try
    let sameEpoch := catalog.retired.filter (·.epoch == first.epoch)
    let removed ← removeRetiredWithin (objectRunDirectory session.directory) sameEpoch budget
    unless removed.items.isEmpty do
      let ids := removed.items.map (·.run)
      (← session.opened.get).forget ids
      let remaining := catalog.retired.filter fun item =>
        !(removed.items.any fun deleted => deleted == item)
      let next : ObjectRun.Catalog := {catalog with retired := remaining}
      unless next.valid do throw (IO.userError "run retirement broke catalog separation")
      let payload := next.encode
      unless payload.utf8ByteSize ≤ 49152 do
        throw (IO.userError "retired object catalog exceeds its physical budget")
      session.writer.setCatalog objectCatalog payload
      let retirementEmpty ← match next.retirementQueue with
        | none => pure true
        | some cursor => CandidateLog.emptyAt (objectRunDirectory session.directory) cursor
      if remaining.isEmpty && retirementEmpty then
        session.writer.manifest.modify fun manifest => {manifest with externalRetirement := false}
      session.writer.publish
      session.catalog.set next
    pure {
      examined := removed.items.length
      bounded := removed.bounded
      deleted := removed.items.length
      advanced
      deferred := removed.deferred }
  finally FileSystem.unlockRead oldGuard

def Catalog.runLive (catalog : ObjectRun.Catalog) (run : String) : Bool :=
  catalog.runs.any (fun active => active.input.extent.run == run) ||
    catalog.merging.any (fun merge => merge.output == run) ||
    catalog.queue.any (fun queue => queue.run == run) ||
    catalog.retirementQueue.any (fun queue => queue.run == run)

structure QueueRemoval (budget : Nat) where
  cursor : CandidateLog.Cursor
  examined : Nat := 0
  bounded : examined ≤ budget := by omega
  removed : List String := []
  removedBounded : removed.length ≤ examined := by omega
  deferred : Bool := false
  empty : Bool := false

theorem queue_removal_bounded (batch : QueueRemoval budget) :
    batch.removed.length ≤ budget := Nat.le_trans batch.removedBounded batch.bounded

/-- Delete one epoch's bounded log prefix while its reader guard is held.
The cursor is not published here: interruption may repeat already-unlinked
files, which is safe, but can never skip an unlink. -/
def Session.removeRetirementEpoch (session : Session) (catalog : ObjectRun.Catalog)
    (epoch : Nat) : (cursor : CandidateLog.Cursor) →
    (budget : Nat) → IO (QueueRemoval budget)
  | cursor, 0 => pure {cursor, removedBounded := by simp, deferred := true}
  | cursor, budget + 1 => do
      let some event ← CandidateLog.next? (objectRunDirectory session.directory) cursor |
        return {cursor, removedBounded := by simp, empty := true}
      let recorded ← IO.ofExcept (retiredFromRef event.ref)
      if Catalog.runLive catalog recorded.run then
        let rest ← session.removeRetirementEpoch catalog epoch event.next budget
        return {
          cursor := rest.cursor
          examined := rest.examined + 1
          bounded := by have := rest.bounded; omega
          removed := rest.removed
          removedBounded := Nat.le.step rest.removedBounded
          deferred := rest.deferred
          empty := rest.empty }
      if recorded.epoch != epoch then
        return {cursor, removedBounded := by simp}
      unless ← ObjectRun.removeRetired (objectRunDirectory session.directory) recorded.run do
        return {cursor, removedBounded := by simp, deferred := true}
      let rest ← session.removeRetirementEpoch catalog epoch event.next budget
      pure {
        cursor := rest.cursor
        examined := rest.examined + 1
        bounded := by have := rest.bounded; omega
        removed := recorded.run :: rest.removed
        removedBounded := by
          simp only [List.length_cons]
          exact Nat.add_le_add_right rest.removedBounded 1
        deferred := rest.deferred
        empty := rest.empty }

/-- Retire directly from the durable append log.  The physical catalog never
grows a per-file retired list: the log event records the old reader epoch,
the manifest advances before unlink, and the tiny cursor advances only after
the idempotent unlink batch. -/
def Session.retireQueued (session : Session) :
    (budget : Nat) → IO (Retired budget)
  | 0 => pure {deferred := true}
  | budget + 1 => do
      let catalog ← session.catalog.get
      unless catalog.retired.isEmpty do return {deferred := true}
      let some cursor := catalog.retirementQueue | return {}
      let some first ← CandidateLog.next? (objectRunDirectory session.directory) cursor | do
        if (← session.writer.manifest.get).externalRetirement then
          session.writer.manifest.modify fun manifest => {manifest with externalRetirement := false}
          session.writer.publish
        return {}
      let recorded ← IO.ofExcept (retiredFromRef first.ref)
      if Catalog.runLive catalog recorded.run then
        CandidateLog.publishCursor (objectRunDirectory session.directory) cursor first.next
        let next : ObjectRun.Catalog := {catalog with retirementQueue := some first.next}
        session.catalog.set next
        if ← CandidateLog.emptyAt (objectRunDirectory session.directory) first.next then
          session.writer.manifest.modify fun manifest => {manifest with externalRetirement := false}
          session.writer.publish
        return ⟨1, by omega, 0, false, false⟩
      let before ← session.writer.manifest.get
      if recorded.epoch != before.epoch && recorded.epoch + 1 != before.epoch then
        throw (IO.userError "queued object run outlived its reader cohort")
      let mut advanced := false
      if before.epoch == recorded.epoch then
        let nextGuard ← Epoch.openGuard session.directory (before.epoch + 1)
        unless ← FileSystem.tryReadLock nextGuard true do return {deferred := true}
        FileSystem.unlockRead nextGuard
        session.writer.manifest.set {before with epoch := before.epoch + 1}
        session.writer.publish
        advanced := true
      let oldGuard ← Epoch.openGuard session.directory recorded.epoch
      unless ← FileSystem.tryReadLock oldGuard true do return {advanced, deferred := true}
      try
        let removed ← session.removeRetirementEpoch catalog recorded.epoch cursor (budget + 1)
        unless removed.examined == 0 do
          (← session.opened.get).forget removed.removed
          CandidateLog.publishCursor (objectRunDirectory session.directory) cursor removed.cursor
          let next : ObjectRun.Catalog := {catalog with retirementQueue := some removed.cursor}
          session.catalog.set next
          if removed.empty then
            session.writer.manifest.modify fun manifest => {manifest with externalRetirement := false}
            session.writer.publish
        pure {
          examined := removed.examined
          bounded := removed.bounded
          deleted := removed.removed.length
          advanced
          deferred := removed.deferred }
      finally FileSystem.unlockRead oldGuard

structure Merged (budget : Nat) where
  examined : Nat := 0
  bounded : examined ≤ budget := by omega
  planned : Nat := 0
  completed : Nat := 0
  deferred : Bool := false

structure MergeAdvance (budget : Nat) where
  completed : Option RunJob.Input
  examined : Nat
  bounded : examined ≤ budget

/-- Start only after publishing a stable output identity, then advance at most
`budget` input pages. Completion publishes the new active run and both
retirements in one catalog edit; readers therefore see either both inputs or
the complete output. -/
def Session.mergeRuns (session : Session) (budget : Nat) : IO (Merged budget) := do
  let catalog ← session.catalog.get
  let plan ← match catalog.merging with
    | some plan => pure plan
    | none =>
        let some (newer, older) := ObjectRun.mergeCandidate catalog.runs | return {}
        let plan : ObjectRun.Merge := ⟨← RunFile.freshIdentity, newer, older⟩
        let next : ObjectRun.Catalog := {catalog with merging := some plan}
        unless next.valid do throw (IO.userError "invalid durable object merge plan")
        let payload := next.encode
        unless payload.utf8ByteSize ≤ 49152 do
          throw (IO.userError "object merge plan exceeds its physical catalog budget")
        session.writer.setCatalog objectCatalog payload
        session.writer.publish
        session.catalog.set next
        return {planned := 1}
  if budget == 0 then return {deferred := true}
  let directory := objectRunDirectory session.directory
  let head ← RunJob.startAt directory plan.output ObjectRun.schema
    plan.newer.input plan.older.input
  let progress : MergeAdvance budget ← if head.sealed then do
      let .inr root ← RunJob.inspect directory head ObjectRun.schema |
        throw (IO.userError "sealed object merge lacks its completed directory")
      let input : RunJob.Input := ⟨head.extent, head.ticket.generation, root⟩
      pure ⟨some input, 0, Nat.zero_le budget⟩
    else do
      let progress ← RunJob.advance directory ObjectRun.schema ObjectRun.valueCodec head.ticket budget
      pure ⟨progress.completed, progress.reads, progress.bounded⟩
  let some input := progress.completed |
    return {examined := progress.examined, bounded := progress.bounded}
  -- Releasing pins before the catalog swap is safe: canonical inputs remain
  -- active, while a crash resumes the sealed, catalog-planned output.
  RunJob.releaseInputs directory ObjectRun.schema input.ticket
  let output : ObjectRun.Run :=
    ⟨input, (plan.newer.prefixes ++ plan.older.prefixes).eraseDups,
      RunFilter.union plan.newer.filter plan.older.filter⟩
  unless output.valid do throw (IO.userError "completed object merge is invalid")
  ObjectRun.persistFilter directory output.input.extent.run output.filter
  let some active := ObjectRun.replaceAdjacent plan.newer plan.older output catalog.runs |
    throw (IO.userError "completed object merge inputs are no longer adjacent")
  let epoch := (← session.writer.manifest.get).epoch
  let retired := catalog.retired ++ [
    (⟨plan.newer.input.extent.run, epoch⟩ : ObjectRun.Retired),
    (⟨plan.older.input.extent.run, epoch⟩ : ObjectRun.Retired)]
  let next : ObjectRun.Catalog := ⟨active, retired, none, catalog.queue,
    catalog.retirementQueue⟩
  unless next.valid do throw (IO.userError "completed object merge broke catalog separation")
  let payload := next.encode
  unless payload.utf8ByteSize ≤ 49152 do
    throw (IO.userError "completed object merge exceeds its physical catalog budget")
  session.writer.setCatalog objectCatalog payload
  session.writer.manifest.modify fun manifest => {manifest with externalRetirement := true}
  session.writer.publish
  session.catalog.set next
  let opened ← session.opened.get
  session.opened.set ⟨opened.directory, ← IO.mkRef active, opened.readers, opened.pages⟩
  pure {examined := progress.examined, bounded := progress.bounded, completed := 1}

structure CandidateStep (budget : Nat) where
  examined : Nat := 0
  bounded : examined ≤ budget := by omega
  collected : Nat := 0
  collectedBounded : collected ≤ examined := by omega
  deferred : Bool := false

def Session.publishQueueCursor (session : Session) (expected next : CandidateLog.Cursor) : IO Unit := do
  let catalog ← session.catalog.get
  unless catalog.queue == some expected do
    throw (IO.userError "candidate cursor changed during collection")
  let updated : ObjectRun.Catalog := {catalog with queue := some next}
  unless updated.valid do throw (IO.userError "candidate cursor broke the object catalog")
  CandidateLog.publishCursor (objectRunDirectory session.directory) expected next
  session.catalog.set updated

def Session.eraseObjectStaged (session : Session) (ref : ObjectRef) : IO Object := do
  let some batch := session.batch | throw (IO.userError "object collection has no active stage")
  let some object ← session.findObject? ref | throw (IO.userError "collectible object body is missing")
  let some incoming ← session.findCount? ref | throw (IO.userError "collectible object count is missing")
  unless ObjectRun.collectible incoming do throw (IO.userError "object became referenced during collection")
  batch.buffer.modify (·.eraseObject ref)
  session.writer.eraseExternalAnnotations ref
  for child in Segment.dependencies object do session.changeCountStaged child false "collected-parent"
  if (← batch.buffer.get).charged ≥ objectBufferBytes then session.flushBatch
  pure object

structure CandidateBatch (budget : Nat) where
  cursor : CandidateLog.Cursor
  examined : Nat := 0
  bounded : examined ≤ budget := by omega
  collected : Nat := 0
  collectedBounded : collected ≤ examined := by omega

/-- Apply a bounded consecutive candidate-log prefix inside one unpublished
object batch.  Each object still inspects only its direct dependencies. -/
def Session.collectCandidatesStaged (session : Session) :
    (budget : Nat) → CandidateLog.Cursor → IO (CandidateBatch budget)
  | 0, cursor => pure {cursor}
  | budget + 1, cursor => do
      let some item ← CandidateLog.next? (objectRunDirectory session.directory) cursor |
        return {cursor}
      let count ← session.findCount? item.ref
      let body ← session.findObject? item.ref
      let collected ← if count == some 0 && body.isSome then
          let _ ← session.eraseObjectStaged item.ref
          pure true
        else pure false
      let rest ← session.collectCandidatesStaged budget item.next
      pure {
        cursor := rest.cursor
        examined := rest.examined + 1
        bounded := by have := rest.bounded; omega
        collected := rest.collected + if collected then 1 else 0
        collectedBounded := by
          have := rest.collectedBounded
          cases collected <;> simp <;> omega }

theorem candidate_batch_bounded (result : CandidateBatch budget) :
    result.examined ≤ budget ∧ result.collected ≤ result.examined :=
  ⟨result.bounded, result.collectedBounded⟩

inductive CandidateBoundary where
  /-- Object tombstones and cascaded candidates are durable; the input cursor
  may still name the same prefix. -/
  | objectsPublished
  /-- The external cursor durably acknowledges that prefix. -/
  | cursorPublished
  deriving BEq, DecidableEq

/-- Publish at most one object-run/catalog transition for a bounded candidate
prefix, then advance its tiny external cursor.  A crash before the stage
publication changes nothing; a crash after it replays missing bodies and
advances the same prefix, so neither case loses cascading candidates. -/
def Session.collectCandidate (session : Session) :
    (budget : Nat) → (observe : CandidateBoundary → IO Unit := fun _ => pure ()) →
      IO (CandidateStep budget)
  | 0, _ => pure {deferred := true}
  | budget + 1, observe => do
      if ← session.userTouched.get then return {deferred := true}
      let catalog ← session.catalog.get
      let some cursor := catalog.queue | return {}
      if (← CandidateLog.next? (objectRunDirectory session.directory) cursor).isNone then return {}
      let result ← session.stage fun staged =>
        staged.collectCandidatesStaged (budget + 1) cursor
      observe .objectsPublished
      if result.examined > 0 then session.publishQueueCursor cursor result.cursor
      observe .cursorPublished
      let deferred := !(← CandidateLog.emptyAt (objectRunDirectory session.directory) result.cursor)
      pure {
        examined := result.examined
        bounded := result.bounded
        collected := result.collected
        collectedBounded := result.collectedBounded
        deferred }

structure Maintenance (physicalBudget objectBudget : Nat) where
  examined : Nat := 0
  bounded : examined ≤ physicalBudget + objectBudget := by omega
  segments : Nat := 0
  collected : Nat := 0
  retired : Nat := 0
  planned : Nat := 0
  merged : Nat := 0
  staged : Nat := 0
  deferred : Bool := false
  deriving Repr

theorem maintenance_bounded (result : Maintenance physicalBudget objectBudget) :
    result.examined ≤ physicalBudget + objectBudget := result.bounded

def Session.maintenanceDue (session : Session) : IO Bool := do
  session.checkDurable
  let catalog ← session.catalog.get
  let candidateDue ← match catalog.queue with
    | none => pure false
    | some cursor => pure (!(← CandidateLog.emptyAt (objectRunDirectory session.directory) cursor))
  let candidateDue := candidateDue && !(← session.userTouched.get)
  let retirementDue ← match catalog.retirementQueue with
    | none => pure false
    | some cursor => pure (!(← CandidateLog.emptyAt (objectRunDirectory session.directory) cursor))
  let externalRetirement := (← session.writer.manifest.get).externalRetirement
  pure ((← (objectStageDirectory session.directory).pathExists) ||
    !catalog.retired.isEmpty || catalog.merging.isSome ||
    retirementDue || externalRetirement || candidateDue ||
      (ObjectRun.mergeCandidate catalog.runs).isSome ||
    (← session.writer.automaticDue))

/-- Use one bounded publication batch for logical collection and one for
physical relocation. The old root remains durable until each batch commits;
reader-cohort retirement still publishes before unlinking any segment. -/
def Session.maintain (session : Session) (physicalBudget objectBudget : Nat)
    (automatic : Bool := false) : IO (Maintenance physicalBudget objectBudget) := do
  session.checkDurable
  try
    if ← (objectStageDirectory session.directory).pathExists then
      if zero : physicalBudget == 0 then return {deferred := true}
      else
        match ← session.cleanupStagedRun with
        | .deferred => return {deferred := true}
        | .progress => return {
            examined := 1
            bounded := by simp only [beq_iff_eq] at zero; omega
            staged := 1 }
        | .idle => pure ()
    let catalog ← session.catalog.get
    unless catalog.retired.isEmpty do
      let retired ← session.retireRuns physicalBudget
      return {
        examined := retired.examined
        bounded := by have := retired.bounded; omega
        retired := retired.deleted
        deferred := retired.deferred }
    let retirementDue ← match catalog.retirementQueue with
      | none => pure false
      | some cursor => pure (!(← CandidateLog.emptyAt (objectRunDirectory session.directory) cursor))
    if retirementDue || (← session.writer.manifest.get).externalRetirement then
      let retired ← session.retireQueued physicalBudget
      return {
        examined := retired.examined
        bounded := by have := retired.bounded; omega
        retired := retired.deleted
        deferred := retired.deferred }
    let candidateDue ← match catalog.queue with
      | none => pure false
      | some cursor => pure (!(← CandidateLog.emptyAt (objectRunDirectory session.directory) cursor))
    if candidateDue && !(← session.userTouched.get) then
      let collected ← session.collectCandidate objectBudget
      return {
        examined := collected.examined
        bounded := by have := collected.bounded; omega
        collected := collected.collected
        deferred := collected.deferred }
    if catalog.merging.isSome || (ObjectRun.mergeCandidate catalog.runs).isSome then
      let merged ← session.mergeRuns objectBudget
      return {
        examined := merged.examined
        bounded := by have := merged.bounded; omega
        planned := merged.planned
        merged := merged.completed
        deferred := merged.deferred }
    let result ← session.writer.collectBatch objectBudget
    let physical ← session.writer.compact physicalBudget
      (checkpointEveryFrame := false) (automatic := automatic)
    pure {
      examined := result.count + physical.steps
      bounded := by have := result.bounded; have := physical.bounded; omega
      collected := result.count
      segments := physical.deleted
      deferred := physical.deferred}
  catch error => session.alive.set false; throw error

/-- Contention is an explicit scheduling outcome. The busy branch runs without
opening a writer or waiting; the original throwing API is a wrapper below. -/
def withSessionOr (directory : System.FilePath) (busy : IO α)
    (action : Session → IO α) : IO α := do
  unless directory.isAbsolute do throw (IO.userError "indexed database directory must be absolute")
  FileSystem.durableDirectory directory
  let guardPath := directory / "writer.lock"
  FileSystem.rejectSymlinkAncestors guardPath
  let guard ← IO.FS.Handle.mk guardPath .append
  FileSystem.privateFile guardPath
  unless ← guard.tryLock do return ← busy
  try
    let path := Segment.manifestPath directory
    if (← FileSystem.symlinkMetadata? path).isNone then
      for entry in ← directory.readDir do
        unless entry.fileName == "writer.lock" do
          throw (IO.userError "refusing to initialize an unmarked nonempty physical database")
      FileSystem.atomicBytes path (Segment.Manifest.encode {})
    let writer ← Segment.Writer.open directory (← Segment.readManifest directory)
    let catalog ← match ← writer.catalog objectCatalog with
      | none => pure ({} : ObjectRun.Catalog)
      | some payload => ObjectRun.Catalog.decode (objectRunDirectory directory) payload
    let queue ← catalog.queue.mapM (CandidateLog.hydrate (objectRunDirectory directory))
    let retirementQueue ← catalog.retirementQueue.mapM
      (CandidateLog.hydrate (objectRunDirectory directory))
    let catalog : ObjectRun.Catalog := {catalog with queue, retirementQueue}
    let opened ← catalog.open (objectRunDirectory directory)
    let session : Session := ⟨writer, directory, ← IO.mkRef true, ← IO.mkRef false,
      ← IO.mkRef [], ← IO.mkRef ImmutableCache.empty, ← IO.mkRef false, none,
      ← IO.mkRef catalog, ← IO.mkRef opened, none⟩
    try action session
    finally
      session.alive.set false
      session.retainedCache.set []
      session.objects.set ImmutableCache.empty
      session.writer.close
  finally guard.unlock

def withSession (directory : System.FilePath) (action : Session → IO α) : IO α :=
  withSessionOr directory
    (throw (IO.userError "this chat already has a writer; durable work remains queued")) action

end Eggshell.DB.Packed

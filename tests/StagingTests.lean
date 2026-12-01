module

public import Eggshell.DB.IndexProgress
public import Eggshell.DB.ReadView
public import tests.ResourceGuard
public import tests.IndexMeaning
public meta import Lean

@[expose] public section
namespace StagingTests
open Lean Eggshell Eggshell.Storage

run_meta do
  for name in #[``DB.TextIndex.withSession_transparent, ``DB.IndexProgress.capture_withSession,
      ``DB.SubtreeBuffer.put_exact, ``DB.SubtreeBuffer.find_select,
      ``DB.SubtreeBuffer.spill_exact, ``DB.SubtreeBuffer.drainM_exact, ``DB.SubtreeBuffer.flushM_exact,
      ``DB.SubtreeBuffer.erase_same, ``DB.LogicalRoot.aggregate_bounded,
      ``DB.SubtreeBuffer.resident_bounded, ``DB.SubtreeBuffer.entry_count,
      ``DB.SubtreeBuffer.Batch.erase_entries, ``DB.SubtreeBuffer.Batch.put_entries,
      ``DB.SubtreeBuffer.Batch.find_entries, ``DB.SubtreeBuffer.drainSizedM_reference,
      ``DB.WriteBuffer.rebalanceSizedM_reference,
      ``DB.LogicalRoot.expandMeasuredM_reference, ``DB.LogicalRoot.applyMeasured_reference,
      ``DB.ImmutableCache.lookup_exact, ``DB.ImmutableCache.lookup_sound,
      ``DB.ImmutableCache.remember_sound, ``DB.ImmutableCache.retained_bytes,
      ``DB.ImmutableCache.entry_count, ``DB.ImmutableCache.unseen_misses,
      ``DB.ImmutableCache.hit_no_fetch, ``DB.ImmutableCache.readM_sound] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (message : String) : IO Unit := do
  let failed ← try let _ ← action; pure false catch _ => pure true
  check failed message

/-- Compare side effects with the former loop, including a failure after an
earlier spill. Tree tags are independent of the cached accounting values. -/
def measuredBatch : IO Unit := do
  let make := fun n => DB.WriteBuffer.Sized.measure (α := ObjectRef) (ρ := ObjectRef)
    (.node (List.replicate n false) (some (Object.data s!"tree/{n}".toUTF8).reference) .empty .empty)
  let mut batch := DB.SubtreeBuffer.Batch.empty
  for index in [:12] do batch := batch.put s!"table/{index}" (make (index * 101 + 1024))
  batch := batch.put "table/2" (make 4096)
  batch := batch.erase "table/5"
  batch := batch.erase "absent"
  check (batch.weight == DB.SubtreeBuffer.units batch.entries) "batch edit changed cached weight"
  check ((batch.find "table/5").isNone && (batch.find "absent").isNone) "batch erase retained a table"
  let some replaced := batch.find "table/2" | throw (IO.userError "batch replacement disappeared")
  check (replaced.weight == 4097) "batch replacement retained its old weight"
  for failure in [none, some 1] do
    let run := fun measured => do
      let trace ← IO.mkRef (#[] : Array String)
      let persisted ← IO.mkRef 0
      let persist := fun (tree : DB.Tree) => do
        let tag := match tree with
          | .node stem value _ _ => s!"{stem.length}:{value.map ObjectRef.id}"
          | .empty => "empty"
          | .link ref => ref.id
        trace.modify (·.push s!"persist/{tag}")
        let ordinal ← persisted.get
        if failure == some ordinal then throw (IO.userError "injected spill failure")
        persisted.set (ordinal + 1)
        pure (some (Object.data tag.toUTF8).reference)
      let write := fun (catalog : Nat) name (ref : Option ObjectRef) => do
        trace.modify (·.push s!"write/{name}/{ref.map (·.id)}")
        pure (catalog + 1)
      let result ← try
        let (catalog, remaining) ← if measured then do
          let (catalog, remaining) ← DB.SubtreeBuffer.drainSizedM persist write 0 batch
          check (remaining.batch.weight == DB.SubtreeBuffer.units remaining.entries)
            "spill subtraction changed cached weight"
          pure (catalog, remaining.reference)
        else DB.SubtreeBuffer.drainM persist write 0 batch.entries
        pure (some (catalog, remaining.entries.map (·.1), DB.SubtreeBuffer.units remaining.entries))
      catch _ => pure none
      pure (result, ← trace.get)
    let reference ← run false
    let measured ← run true
    check (reference == measured) "measured spill changed calls, order, failure or retained suffix"
    check (measured.1.isSome == failure.isNone) "spill failure fixture did not execute"
  let huge := DB.SubtreeBuffer.Batch.empty.put "oversized" (make 9000)
  let calls ← IO.mkRef 0
  let (_, rest) ← DB.SubtreeBuffer.drainSizedM (fun _ => do calls.modify (· + 1); pure none)
    (fun state _ _ => pure state) () huge
  check ((← calls.get) == 1 && rest.batch.weight == 0 && rest.entries.isEmpty)
    "oversized entry did not drain completely"
  IO.println "PASS measured batches: replacement, absent erase, exact aggregate cost, identical spill/failure trace and oversized-entry drain"

def immutableCache (location : System.FilePath) : IO Unit := do
  let a := Object.data "first verified value".toUTF8
  let b := Object.data "new verified value".toUTF8
  let ar := a.reference
  let br := b.reference
  let reads ← IO.mkRef (0 : Nat)
  let fetch := fun ref => do
    reads.modify (· + 1)
    if ref == ar then pure a else if ref == br then pure b else throw (IO.userError "unexpected immutable key")
  let (first, cache) ← DB.ImmutableCache.readM fetch DB.ImmutableCache.empty ar
  check (decide (first = a) && (← reads.get) == 1) "immutable miss did not fetch the exact object"
  let (again, cache) ← DB.ImmutableCache.readM
    (fun _ => throw (IO.userError "cache hit performed immutable IO")) cache ar
  check (decide (again = a)) "immutable hit returned another object's bytes"
  let (changed, cache) ← DB.ImmutableCache.readM fetch cache br
  check (decide (changed = b) && (← reads.get) == 2) "changed immutable reference reused the old object"
  let mut cache := cache
  let mut oldest := ar
  let mut newest := br
  for n in [:60] do
    let object := Object.data ⟨Array.replicate 1024 (UInt8.ofNat n)⟩
    let ref := object.reference
    if n == 0 then oldest := ref
    newest := ref
    cache := DB.ImmutableCache.remember cache ref object
    check (DB.ImmutableCache.bytes cache.entries ≤ DB.ImmutableCache.budget)
      "immutable cache exceeded its aggregate encoding allowance"
  check ((DB.ImmutableCache.lookup cache oldest).isNone && (DB.ImmutableCache.lookup cache newest).isSome)
    "immutable cache failed to evict old entries or retain the most recent one"
  let (escaped, retained) ← DB.Database.withOpen location fun db => do
    let value ← db.objects.store.put a
    check ((← db.session.objects.get).entries.isEmpty)
      "completed publication retained its private decoded-object cache"
    check (decide ((← db.objects.store.get value) = a)) "product cached read changed content"
    check ((DB.ImmutableCache.lookup (← db.session.objects.get) value).isSome)
      "verified product read did not enter the bounded operation cache"
    pure (db.objects.store, db.session.objects)
  check ((← retained.get).entries.isEmpty) "closed session retained decoded immutable data"
  rejects (escaped.get ar) "closed session served a warmed cached object"
  IO.println "PASS immutable cache: exact hits without IO, changed-reference miss, total byte bound, eviction and closed-capability rejection"

def isolatedScope (location : System.FilePath) : IO Unit :=
  DB.Database.withOpen location fun db => do
    let snapshot ← db.snapshot
    let original := DB.Transaction.begin snapshot
    let (root, escaped) ← db.session.stage fun stagingSession => do
      let inside : DB.Database := {db with session := stagingSession}
      let value ← inside.objects.store.put (.data "batch payload".toUTF8)
      let tx ← ({original with base := {snapshot with db := inside}}).set "batch" (some value)
      rejects tx.commit "staging published a database head"
      rejects (inside.checkpoint "forbidden" value) "staging published a checkpoint"
      rejects (db.checkpoint "alias" value) "original session alias published during staging"
      rejects (db.session.stage (fun _ => pure ())) "nested batch was accepted"
      let frozen ← tx.freeze
      pure (← frozen.savedRoot, inside.objects.store)
    check ((← db.session.objects.get).entries.isEmpty) "successful stage retained private cache entries"
    check ((← db.head) == snapshot.head && (← db.progress "forbidden").isNone &&
      (← db.progress "alias").isNone) "unpublished edits leaked into a named root"
    rejects (escaped.put (.data "escaped".toUTF8)) "escaped batch writer stayed usable"
    let some stagedRoot := root | throw (IO.userError "missing staged root")
    db.session.stage fun current => do
      let _ ← current.store.get stagedRoot
      rejects (escaped.get stagedRoot) "old batch capability reopened in a later batch"
    let committed ← ({original with root := .saved root}).commit
    check ((← committed.get "batch") == some (Object.data "batch payload".toUTF8).reference)
      "durably staged transaction could not publish afterwards"
    let before := (← db.session.writer.manifest.get).root
    rejects (db.session.stage fun stagingSession => do
      let _ ← stagingSession.store.put (.data "rollback-only".toUTF8)
      throw (IO.userError "injected rollback") : IO Unit) "injected failure committed"
    check ((← db.session.writer.manifest.get).root == before) "rollback left partial objects"
    check ((← db.session.objects.get).entries.isEmpty) "rollback retained cached uncommitted objects"
    rejects (db.session.stage fun stagingSession => do
      let _ ← stagingSession.store.put (.data "poison-only".toUTF8)
      rejects (stagingSession.store.put (.record "invalid" [⟨"bad-id", 0, 0⟩]))
        "bad dependency was accepted"
      pure ()) "caught write error allowed a partial batch commit"
    check ((← db.session.writer.manifest.get).root == before) "poisoned batch left partial objects"
    let _ ← db.objects.store.put (.data "write after rollback".toUTF8)
    IO.println "PASS batch scope: publication fence, aliases, closed capabilities, poison rollback and durable manifest publication"

def exactIndex (location : System.FilePath) : IO Unit :=
  DB.Database.withOpen location fun db => do
    let snapshot ← db.snapshot
    let store := db.objects.store
    let work ← DB.putBytes store "inspect src/clock.c 時計 memory".toUTF8
    let body ← DB.putBytes store ("Shared token alpha.\n" ++
      String.join (List.replicate 8 "./src/clock.c 時計 memory 新版 alpha... beta_2\n")).toUTF8
    let relation ← store.put (.record "fixture-relation" [work, body])
    let document : DB.MemoryIndex.Document := {
      source := ⟨"fixture", "/source", some "v1"⟩, work, body, relation }
    let mut plain ← DB.TextIndex.start (DB.Transaction.begin snapshot) document
    let mut batched ← DB.TextIndex.start (DB.Transaction.begin snapshot) document
    let mut pages := 0
    let mut representations := 0
    let initialWritten ← db.session.writer.written.get
    let started ← IO.monoMsNow
    while plain.stage != .ready do
      -- Keep the oracle unpublished across pages.  Continuation fields are
      -- checked per page; its complete logical index is frozen and compared
      -- exhaustively once, after the final page.
      let next ← db.session.stage fun staged =>
        (plain.withSession staged).advance 37
      plain := next.withSession db.session
      batched ← batched.advanceDurable 37
      let expected := DB.IndexProgress.captureRoot plain none
      let actual ← IO.ofExcept (DB.IndexProgress.capture batched)
      check ((toJson {expected with root := actual.root}).compress == (toJson actual).compress)
        "batching changed a restart field other than the semantically checked index root"
      db.session.checkDurable
      let progress ← DB.IndexProgress.write batched
      db.checkpoint "index" progress
      let resumed ← DB.IndexProgress.read db progress
      check ((toJson (← IO.ofExcept (DB.IndexProgress.capture resumed))).compress ==
          (toJson (← IO.ofExcept (DB.IndexProgress.capture batched))).compress) "batch checkpoint did not round-trip"
      batched := resumed
      pages := pages + 1
      let written := (← db.session.writer.written.get) - initialWritten
      check (written ≤ 64 * 1024 * 1024)
        s!"index differential exceeded diagnostic disk budget: {written} bytes after {pages} pages"
      check ((← IO.monoMsNow) - started ≤ 120000)
        s!"index differential exceeded diagnostic time budget after {pages} pages"
    check (batched.stage == .ready && pages > 2) "batch differential fixture skipped page boundaries"
    let frozenPlain ← db.session.stage fun staged => do
      let live := plain.withSession staged
      pure {live with builder := {live.builder with tx := ← live.builder.tx.freeze}}
    plain := frozenPlain.withSession db.session
    let expected ← IO.ofExcept (DB.IndexProgress.capture plain)
    let actual ← IO.ofExcept (DB.IndexProgress.capture batched)
    representations := ← IndexMeaning.compare store expected.root actual.root
    let result ← batched.builder.tx.commit
    check ((← result.count DB.MemoryIndex.populationKey) == 1) "batching duplicated indexed population"
    let manifest ← db.session.writer.manifest.get
    let mut audit := DB.Segment.Audit.start manifest
    while !audit.todo.isEmpty do audit ← db.session.writer.reader.audit manifest audit 64
    check (audit.roots == manifest.roots) "batching left a dangling root"
    IO.println s!"PASS {pages} pages: all catalog/table keys and values match the single-freeze index, restart state exact; {representations} equivalent table encodings, checkpoint resume exact"

def logicalLinks : DB.Tree → Bool
  | .empty => false
  | .link _ => true
  | .node _ _ zero one => logicalLinks zero || logicalLinks one

def logicalBuffer (location : System.FilePath) : IO Unit :=
  DB.Database.withOpen location fun db => do
    let snapshot ← db.snapshot
    let a ← db.objects.store.put (.data "first".toUTF8)
    let b ← db.objects.store.put (.data "second".toUTF8)
    let key := fun i => s!"route/{i}/" ++ String.ofList (List.replicate 64 'x')
    let frozen ← db.session.stage fun staged => do
      let inside := {snapshot with db := {db with session := staged}}
      let mut tx := (DB.Transaction.begin inside).buffer
      for i in [:64] do
        tx ← tx.set (key i) (some a)
        let .buffered resident _ := tx.root | throw (IO.userError "logical buffer silently disabled")
        check (DB.WriteBuffer.units resident.tree ≤ DB.LogicalRoot.bufferUnits) "logical buffer exceeded its allowance"
        check (resident.weight == DB.WriteBuffer.units resident.tree) "logical catalog cached weight differs"
        check ((← tx.get (key i)) == some a) "logical read missed pending insertion"
      check (logicalLinks tx.root.tree) "logical fixture never spilled a subtree"
      for i in [:64] do
        if i % 3 == 0 then tx ← tx.set (key i) none
        else if i % 3 == 1 then tx ← tx.set (key i) (some b)
      for i in [:65] do
        let expected := if i == 64 || i % 3 == 0 then none else if i % 3 == 1 then some b else some a
        check ((← tx.get (key i)) == expected) "logical overlay changed positive/negative/replaced lookup"
      rejects tx.savedRoot "unflushed logical root produced a checkpoint address"
      let work ← DB.putBytes staged.store "inspect".toUTF8
      let document : DB.MemoryIndex.Document := {
        source := ⟨"buffer", "/source", none⟩, work, body := work,
        relation := ← staged.store.put (.record "buffer-fixture" [work]) }
      let job ← DB.TextIndex.start tx document
      check (!(DB.IndexProgress.capture job).isOk) "checkpoint accepted an unflushed logical root"
      rejects (DB.IndexProgress.write job) "unflushed index progress was serialized"
      tx.freeze
    check ((← db.head) == snapshot.head) "logical buffer published an application head"
    let committed ← ({frozen with base := snapshot}).commit
    for i in [:65] do
      let expected := if i == 64 || i % 3 == 0 then none else if i % 3 == 1 then some b else some a
      check ((← committed.get (key i)) == expected) "frozen logical overlay changed its index"
    IO.println "PASS logical buffer: bounded spill, inserted/replaced/deleted/absent keys, checkpoint rejection before freeze, exact publication after freeze"

def nestedBuffer (location : System.FilePath) : IO Unit :=
  DB.Database.withOpen location fun db => do
    let snapshot ← db.snapshot
    let a ← db.objects.store.put (.data "nested-first".toUTF8)
    let b ← db.objects.store.put (.data "nested-second".toUTF8)
    let key := fun i => s!"row/{i}/" ++ String.ofList (List.replicate 64 'x')
    let frozen ← db.session.stage fun staged => do
      let inside := {snapshot with db := {db with session := staged}}
      let mut tx := (DB.Transaction.begin inside).buffer
      let before ← staged.writer.written.get
      for row in [:6] do tx ← tx.tableSet "table/0" (key row) (some a)
      check ((← staged.writer.written.get) == before)
        "pending table edits persisted intermediate versions before overflow"
      check ((← tx.tableGet "table/0" (key 5)) == some a)
        "pending table read missed a newly added key"
      rejects tx.savedRoot "pending tables supplied a publishable root"
      for table in [1:12] do
        for row in [:6] do
          tx ← tx.tableSet s!"table/{table}" (key row) (some a)
          let .buffered _ subtrees := tx.root | throw (IO.userError "nested buffer silently disabled")
          check (DB.SubtreeBuffer.units subtrees.entries ≤ DB.SubtreeBuffer.budget)
            "tables received independent unbounded allowances"
          check (subtrees.batch.weight == DB.SubtreeBuffer.units subtrees.entries)
            "nested tables cached weight differs after spill"
      let some batch := staged.batch | throw (IO.userError "nested fixture has no object-run batch")
      check (!(← batch.buffer.get).changes.isEmpty && (← staged.writer.written.get) == before)
        "nested spill either stayed only in the logical overlay or reintroduced physical body indexing"
      tx ← tx.tableSet "table/0" (key 0) none
      tx ← tx.tableSet "table/0" (key 1) (some b)
      -- Direct root replacement must discard pending edits as well as the
      -- persisted root; later writes cannot resurrect the discarded table.
      tx ← tx.set (DB.tableKey "table/11") none
      tx ← tx.tableSet "table/11" (key 5) (some b)
      for table in [:12] do
        for row in [:7] do
          let expected := if row == 6 || (table == 0 && row == 0) || (table == 11 && row != 5)
            then none else if (table == 0 && row == 1) || table == 11 then some b else some a
          check ((← tx.tableGet s!"table/{table}" (key row)) == expected)
            "spill/delete/root replacement changed a pending table lookup"
      let raw ← tx.get (DB.tableKey "table/11")
      check ((← DB.get staged.store raw (DB.bits (key 5).toUTF8)) == some b)
        "raw root access returned a stale table"
      tx ← DB.OrderedTable.set tx "ordered" 2 (some a)
      tx ← DB.OrderedTable.set tx "ordered" 100 (some b)
      rejects (DB.OrderedTable.set tx "ordered" 2 (some b)) "pending ordinal collision was accepted"
      check ((← DB.OrderedTable.getPending tx "ordered" 100) == some b)
        "ordered read missed pending rank"
      tx.freeze
    check ((← db.head) == snapshot.head && (← snapshot.tableGet "table/0" (key 1)).isNone)
      "buffered table writes escaped snapshot isolation"
    let committed ← ({frozen with base := snapshot}).commit
    for table in [:12] do
      for row in [:7] do
        let expected := if row == 6 || (table == 0 && row == 0) || (table == 11 && row != 5)
          then none else if (table == 0 && row == 1) || table == 11 then some b else some a
        check ((← committed.tableGet s!"table/{table}" (key row)) == expected)
          "freezing changed a table's meaning"
    IO.println "PASS nested tables: write coalescing, aggregate bound, spill, pending reads, root replacement, ordinal collision, snapshot isolation and freeze"

/-- Streaming diagnostic for the small fixture's physical appends. Count
record families without retaining objects or rebuilding a graph. -/
def profileWrites (writer : DB.Segment.Writer) : IO Unit := do
  let manifest ← writer.manifest.get
  let some tail := manifest.tail | throw (IO.userError "profile has no committed tail")
  let mut buckets : Std.HashMap String (Nat × Nat) := {}
  let mut stemBits := 0
  let mut anchorBits := 0
  for serial in [:tail.serial + 1] do
    let id := DB.Segment.segmentId serial
    let limit ← if serial == tail.serial then pure tail.bytes
      else DB.Segment.readExtent writer.reader.directory serial
    let handle ← writer.reader.handle id serial
    let mut offset := DB.Segment.magic.size
    while offset < limit do
      let header ← FileSystem.readPage handle offset.toUInt64 DB.Segment.frameBytes.toUSize
      let frame ← IO.ofExcept (DB.Segment.Frame.decode header)
      check (DB.Segment.frameFits offset frame.size limit) "profile frame exceeds captured extent"
      let payload ← writer.reader.read ⟨offset + DB.Segment.frameBytes, frame.size, frame.digest, serial⟩
      let label ← if payload[0]! == 0 || payload[0]! == 1 || payload[0]! == 2 then do
        match ← IO.ofExcept (Object.decode payload) with
        | .data _ => pure "object.data"
        | .branch _ _ => pure "object.branch"
        | .record metadata _ =>
          pure (if metadata.startsWith "eggshell.radix.page.v2:" then "object.radix"
            else if metadata.startsWith "[\"eggshell.logical.unit.v1\"" then "object.unit"
            else if metadata.startsWith "eggshell.anchor." then "object.anchor-link"
            else if metadata.startsWith "[\"eggshell.position.v1\"" then "object.position"
            else "object.other")
      else do
        let node ← IO.ofExcept (DB.Segment.Node.decode payload)
        stemBits := stemBits + node.stem.length
        anchorBits := anchorBits + node.anchor.length
        pure (match node.value with
          | none => "index.routing"
          | some (.object _) => "index.object"
          | some (.root _ _) => "index.root"
          | some (.externalRoot _ _) => "index.external-root"
          | some (.garbage _ _) => "index.garbage"
          | some (.annotation _ _) => "index.annotation"
          | some (.catalog _ _) => "index.catalog")
      let (count, bytes) := buckets.getD label (0, 0)
      buckets := buckets.insert label (count + 1, bytes + DB.Segment.frameBytes + frame.size)
      offset := DB.Segment.frameEnd offset frame.size
  for (label, count, bytes) in buckets.toArray do
    IO.println s!"PROFILE {label}: {count} frames, {bytes} bytes"
  IO.println s!"PROFILE physical routing bits: {stemBits} stem, {anchorBits} anchor"

/-- Reproduce the 21 KiB repeated-text case. Stop at a checkpoint if resource
consumption exceeds this diagnostic's allowance; this is not a product cap. -/
def denseIndex (location : System.FilePath) (profile : Bool := false) : IO Unit :=
  DB.Database.withOpen location fun db => do
    let snapshot ← db.snapshot
    let store := db.objects.store
    let bodyText := String.join (List.replicate 1024 "oversized historical\n")
    let work ← DB.putBytes store "inspect repeated source".toUTF8
    let body ← DB.putBytes store bodyText.toUTF8
    let relation ← store.put (.record "dense-source" [work, body])
    let document : DB.MemoryIndex.Document := {
      source := ⟨"dense", "/source", none⟩, work, body, relation }
    let started ← IO.monoMsNow
    let initialWritten ← db.session.writer.written.get
    let initialMetadata ← db.session.writer.metadataSubmitted.get
    let initial ← DB.TextIndex.start (DB.Transaction.begin snapshot) document
    let mut job := initial
    let mut pages := 0
    while job.stage != .ready do
      job ← job.advanceDurable 256
      let progress ← DB.IndexProgress.write job
      db.checkpoint "dense" progress
      let resumed ← DB.IndexProgress.read db progress
      check ((toJson (← IO.ofExcept (DB.IndexProgress.capture job))).compress ==
        (toJson (← IO.ofExcept (DB.IndexProgress.capture resumed))).compress)
        "dense checkpoint changed continuation"
      job := resumed
      pages := pages + 1
      if profile && pages == 8 then
        profileWrites db.session.writer
        IO.println "PROFILE stopped after eight checkpoints; this is not a completed dense-index test"
        return
      let written := (← db.session.writer.written.get) - initialWritten
      check (written ≤ 128 * 1024 * 1024) s!"dense index exceeded diagnostic disk budget: {written} bytes after {pages} pages"
      check ((← IO.monoMsNow) - started ≤ 120000)
        s!"dense index exceeded diagnostic time budget after {pages} pages, {written} physical bytes"
    let saved ← job.builder.tx.commit
    let some layout ← saved.get (DB.MemoryIndex.layoutKey job.builder.owner .body) |
      throw (IO.userError "dense body has no completed layout")
    let summary ← IO.ofExcept (DB.SurfaceLayout.Summary.decode (← store.get layout))
    check (summary.count == 2048 && summary.bytes + 1 == bodyText.length) "dense index lost logical positions"
    for word in ["oversized", "historical"] do
      let term ← DB.putBytes store word.toUTF8
      check ((← saved.count (DB.MemoryIndex.frequencyKey term)) == 1) "dense index changed document frequencies"
    let width ← DB.putBytes store "oversized historical".toUTF8
    let mut cursor ← DB.SurfaceLayout.anchorCursor saved job.builder.owner .body width
    let mut anchors := 0
    while !cursor.isEmpty do
      let page ← DB.SurfaceLayout.readAnchors store cursor
      for anchor in page.anchors do
        check (anchor.first == 2 * (1023 - anchors) && anchor.last == anchor.first + 2)
          "dense anchor ordering or width changed"
        anchors := anchors + 1
      cursor := page.next
    check (anchors == 1024) "dense index lost repeated anchors"
    let elapsed := (← IO.monoMsNow) - started
    let written := (← db.session.writer.written.get) - initialWritten
    let metadata := (← db.session.writer.metadataSubmitted.get) - initialMetadata
    IO.println s!"PASS dense index: {bodyText.utf8ByteSize} bytes, {pages} restart-checked pages, 2048 terms, 1024 ordered anchors, {written} segment bytes + {metadata} metadata bytes = {written + metadata} serialized bytes, {elapsed} ms"

/-- Inject a real rename failure at publication. This covers uncertain IO
acknowledgement, not actual filesystem ENOSPC (which needs an isolated volume). -/
def publicationFailure (location : System.FilePath) : IO Unit := do
  DB.Database.withOpen location fun db => do
    let original ← db.head
    let manifest := DB.Segment.manifestPath location
    let retained := location / "retained-manifest"
    IO.FS.rename manifest retained
    IO.FS.createDir manifest
    try
      rejects (db.session.stage fun session => session.store.put (.data "unacknowledged".toUTF8))
        "failed manifest rename returned success"
      rejects db.head "uncertain publication did not close writer"
    finally
      IO.FS.removeDir manifest
      IO.FS.rename retained manifest
      FileSystem.syncPath location.toString true
    DB.ReadView.withOpen location fun view =>
      check (view.head == original) "publication error replaced previous head"
  DB.Database.withOpen location fun db => do
    rejects (db.objects.store.get (Object.data "unacknowledged".toUTF8).reference)
      "unacknowledged append became indexed"
    let value ← db.objects.store.put (.data "after publication recovery".toUTF8)
    db.checkpoint "recovered" value
  IO.println "PASS manifest publication IO failure: closed writer, preserved head and explicit reopen recovery"

def committedObject : Object := .data "previous durable checkpoint".toUTF8
def pendingObject : Object := .record "uncommitted batch" [committedObject.reference]

/-- A newly appended immutable subtree proves that the running batch has
actually spilled, even though its routing ancestors remain unpublished. -/
def freshLink (before : DB.Segment.Tail) : DB.Segment.Tree → Bool
  | .empty => false
  | .link address => before.serial < address.serial ||
      (before.serial == address.serial && before.bytes ≤ address.offset)
  | .node _ _ zero one => freshLink before zero || freshLink before one

def killedChild (location marker : System.FilePath) : IO Unit :=
  DB.Database.withOpen location fun db => do
    let previous ← db.objects.store.put committedObject
    db.checkpoint "recover" previous
    let snapshot ← db.snapshot
    db.session.stage fun stagingSession => do
      let some before := (← stagingSession.writer.manifest.get).tail |
        throw (IO.userError "spill interruption fixture has no preceding tail")
      for n in [:80] do
        let _ ← stagingSession.store.put (.data s!"unpublished spill {n}".toUTF8)
        let some resident ← stagingSession.writer.buffered.get |
          throw (IO.userError "running stage lost its write buffer")
        check (0 < DB.WriteBuffer.units resident.tree &&
          DB.WriteBuffer.units resident.tree ≤ DB.Segment.bufferUnits)
          "ordinary overflow discarded every routing ancestor or exceeded its allowance"
      let some resident ← stagingSession.writer.buffered.get |
        throw (IO.userError "interrupted stage has no write buffer")
      check (freshLink before resident.tree && DB.WriteBuffer.units resident.tree > 0)
        "interrupted stage never spilled its physical buffer"
      let value ← stagingSession.store.put pendingObject
      let mut tx := (DB.Transaction.begin {snapshot with db := {db with session := stagingSession}}).buffer
      for n in [:32] do
        tx ← tx.set (s!"pending/{n}/" ++ String.ofList (List.replicate 64 'x')) (some value)
      check (logicalLinks tx.root.tree) "interruption fixture never spilled a logical subtree"
      for n in [:32] do
        tx ← tx.tableSet "unpublished-table" (s!"row/{n}/" ++ String.ofList (List.replicate 64 'y')) (some value)
      check ((← tx.tableGet "unpublished-table" ("row/31/" ++ String.ofList (List.replicate 64 'y'))) == some value)
        "interruption fixture lost its pending table"
      FileSystem.atomicBytes marker "staged".toUTF8
      repeat IO.sleep 100

def killedRecovery (directory : System.FilePath) : IO Unit := do
  let location := directory / "killed"
  let marker := directory / "ready"
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString
    args := #["child", location.toString, marker.toString] }
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:1000] do
      if ← marker.pathExists then ready := true; break
      if (← child.tryWait).isSome then reaped.set true; break
      IO.sleep 10
    check ready "child did not reach uncommitted batch"
    let manifest ← DB.Segment.readManifest location
    let reader ← DB.Segment.Reader.create location
    check ((← reader.root manifest.root "progress:recover") == some committedObject.reference)
      "reader lost preceding checkpoint while writer staged"
    rejects (reader.get manifest.root pendingObject.reference) "reader observed uncommitted object"
    let killed ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (killed.exitCode == 0) "SIGKILL failed"
    let _ ← child.wait
    reaped.set true
    DB.Database.withOpen location fun db => do
      check ((← db.progress "recover") == some committedObject.reference)
        "killed batch lost acknowledged checkpoint"
      rejects (db.objects.store.get pendingObject.reference) "killed batch survived rollback"
      let root ← db.session.stage fun stagingSession => stagingSession.store.put pendingObject
      check (root == pendingObject.reference) "resuming batch changed immutable identity"
      db.checkpoint "recover" root
      let manifest ← db.session.writer.manifest.get
      let mut audit := DB.Segment.Audit.start manifest
      while !audit.todo.isEmpty do audit ← db.session.writer.reader.audit manifest audit 64
      check (audit.roots == manifest.roots) "killed batch damaged database"
    IO.println "PASS SIGKILL during batch: reader isolation, rollback, prior checkpoint retention and exact retry"
  finally
    unless ← reaped.get do
      if (← child.tryWait).isNone then child.kill; let _ ← child.wait; pure ()

end StagingTests

def main (args : List String) : IO UInt32 := do
  try
    Eggshell.TestResources.requireFixture 65536 128
    if let ["child", location, marker] := args then
      StagingTests.killedChild (.mk location) (.mk marker)
      return 0
    unless args.isEmpty || args == ["io"] || args == ["dense"] || args == ["profile"] || args == ["logical"] || args == ["nested"] || args == ["cache"] || args == ["exact"] do
      throw (IO.userError "unexpected staging test arguments")
    let directory ← IO.FS.realPath (← IO.FS.createTempDir)
    try
      if args == ["cache"] then
        StagingTests.immutableCache (directory / "cache")
        StagingTests.isolatedScope (directory / "scope")
        return 0
      if args == ["dense"] then
        StagingTests.denseIndex (directory / "dense")
        return 0
      if args == ["profile"] then
        StagingTests.denseIndex (directory / "profile") true
        return 0
      if args == ["logical"] then
        StagingTests.logicalBuffer (directory / "logical")
        return 0
      if args == ["nested"] then
        StagingTests.nestedBuffer (directory / "nested")
        return 0
      if args == ["exact"] then
        StagingTests.exactIndex (directory / "index")
        return 0
      if args.isEmpty then
        StagingTests.measuredBatch
        StagingTests.immutableCache (directory / "cache")
        StagingTests.isolatedScope (directory / "scope")
        StagingTests.logicalBuffer (directory / "logical")
        StagingTests.nestedBuffer (directory / "nested")
        StagingTests.exactIndex (directory / "index")
      StagingTests.publicationFailure (directory / "full")
      StagingTests.killedRecovery directory
      pure 0
    finally IO.FS.removeDirAll directory
  catch error => IO.eprintln s!"FAIL {error}"; pure 1

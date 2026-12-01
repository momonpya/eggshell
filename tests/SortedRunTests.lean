module

public import Eggshell.DB.SortedRun
public import Eggshell.DB.RunDirectory
public import Eggshell.DB.RunMerge
public import Eggshell.DB.RunFile
public import Eggshell.DB.RunJob
public import Eggshell.DB.Packed
public import tests.ResourceGuard
public meta import Lean

@[expose] public section
namespace SortedRunTests
open Eggshell Eggshell.Storage

run_meta do
  for name in #[``DB.DeltaBuffer.coalesce_exact, ``DB.DeltaBuffer.replay_exact,
      ``DB.DeltaBuffer.replay_coalesced, ``DB.DeltaBuffer.weight_insert,
      ``DB.DeltaBuffer.weight_rows, ``DB.SortedRun.roundtrip,
      ``DB.SortedRun.lookup_exact, ``DB.SortedRun.single_append,
      ``DB.SortedRun.pairwise_of_ordered,
      ``DB.SortedRun.encoded_size, ``DB.SortedRun.prepare_rejects_before_encoding,
      ``DB.SortedRun.prepared_roundtrip, ``DB.SortedRun.advance_exact,
      ``DB.SortedRun.reads_bounded, ``DB.SortedRun.tombstone_stops,
      ``DB.RunDirectory.branch_roundtrip, ``DB.RunDirectory.branch_decreases,
      ``DB.RunDirectory.select_exact, ``DB.RunDirectory.carry_exact,
      ``DB.RunDirectory.carry_weight, ``DB.RunDirectory.carry_aligned,
      ``DB.RunDirectory.finish_exact, ``DB.RunDirectory.finish_depth,
      ``DB.RunDirectory.reads_bounded, ``DB.RunDirectory.reads_logarithmic,
      ``DB.RunCursor.descend_exact, ``DB.RunCursor.consume_exact,
      ``DB.RunMerge.merge_length, ``DB.RunMerge.merge_lookup,
      ``DB.RunMerge.choose_exact, ``DB.RunMerge.reads_bounded, ``DB.RunMerge.capture_flushed,
      ``DB.RunMerge.restore_capture,
      ``DB.RunFile.accepted_interval, ``DB.RunFile.append_preserves_interval,
      ``DB.RunFile.recover_preserves_interval, ``DB.RunFile.accepts_exact,
      ``DB.RunFile.stale_rejected, ``DB.RunFile.publication_extends,
      ``DB.RunFile.publication_preserves_address, ``DB.RunFile.publication_valid,
      ``DB.RunFile.publication_revokes_ticket, ``DB.RunJob.checkpoint_roundtrip,
      ``DB.RunJob.bound_inputs, ``DB.RunJob.reads_bounded,
      ``DB.RunJob.ownership_roundtrip, ``DB.RunJob.ownership_matches_exact,
      ``DB.RunJob.release_requires_complete, ``DB.RunJob.working_cannot_release,
      ``DB.ObjectRun.prefix_filter_accepts, ``DB.ObjectRun.run_filter_accepts,
      ``DB.ObjectRun.valid_runs, ``DB.ObjectRun.key_count_separate,
      ``DB.ObjectRun.key_count_prefix_same,
      ``DB.ObjectRun.active_retired_disjoint, ``DB.ObjectRun.valid_merge_input_ids,
      ``DB.ObjectRun.valid_merge_output_fresh, ``DB.ObjectRun.retirement_epoch_deletable,
      ``DB.ObjectRun.meaning_reference, ``DB.ObjectRun.increment_exact,
      ``DB.ObjectRun.decrement_exact, ``DB.ObjectRun.collectible_has_no_incoming,
      ``DB.ObjectRun.adjacent_carry_keeps_barrier, ``DB.ObjectRun.run_link_binds_input,
      ``DB.Packed.queue_removal_bounded,
      ``DB.CandidateLog.length_bytes_size, ``DB.CandidateLog.after_same_or_advances] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

def check (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

def key (n : Nat) : DB.Radix.Key := DB.bits s!"key-{n}".toUTF8

def roundtripAndReopen (directory : System.FilePath) : IO Unit := do
  TestResources.requireFixture 65536 128
  let cost := DB.SortedRun.rowCost DB.Wire.natural
  let mut buffer : DB.DeltaBuffer.Buffer Nat cost := DB.DeltaBuffer.empty
  let mut oracle : List (Nat × Option Nat) := []
  for n in [:3072] do
    let slot := (n * 17) % 96
    let value := if n % 5 == 0 then none else some n
    buffer := buffer.set (key slot) value
    oracle := (slot, value) :: oracle.filter (fun row => row.1 != slot)
    check (buffer.charged == DB.DeltaBuffer.weight cost buffer.changes)
      "cached resident charge changed after replacement"
  let some page := DB.SortedRun.prepare DB.Wire.natural buffer |
    throw (IO.userError "bounded fixture did not fit one sorted page")
  check (page.rows.length == 96) "coalescing retained intermediate row versions"
  let (address, appended, calls) ← DB.Packed.withSession directory fun session => do
    let before ← session.writer.written.get
    let calls ← IO.mkRef 0
    let address ← page.writeM fun bytes => do
      calls.modify (· + 1)
      session.writer.append bytes
    session.writer.seal
    pure (address, (← session.writer.written.get) - before, ← calls.get)
  check (calls == 1 && appended == page.bytes.size + DB.Segment.frameBytes + DB.Segment.magic.size)
    "sorted rows introduced per-row objects or hidden index frames"
  -- Reopen only the immutable page reader. This tests the new run page's
  -- disk representation, not application publication or garbage collection.
  let reader ← DB.Segment.Reader.create directory
  try
    for query in [:100] do
      let found ← DB.SortedRun.read DB.Wire.natural reader.read address (key query)
      let wanted := (oracle.find? (fun row => row.1 == query)).map (·.2)
      check (found == wanted) "reopened run changed a value, tombstone, or absent key"
  finally reader.clearCaches
  IO.println s!"PASS direct sorted run: 3072 edits -> 96 final rows, one {page.bytes.size}-byte page, {appended} total physical bytes, reopened values/tombstones/negative reads exact"

def generations (directory : System.FilePath) : IO Unit := do
  let empty : DB.DeltaBuffer.Buffer Nat (DB.SortedRun.rowCost DB.Wire.natural) := DB.DeltaBuffer.empty
  let older := (empty.set (key 1) (some 10)).set (key 2) (some 20)
  let newer := (empty.set (key 1) none).set (key 3) (some 30)
  let some oldPage := DB.SortedRun.prepare DB.Wire.natural older | throw (IO.userError "old page")
  let some newPage := DB.SortedRun.prepare DB.Wire.natural newer | throw (IO.userError "new page")
  let (oldRef, newRef) ← DB.Packed.withSession directory fun session => do
    let oldRef ← oldPage.writeM session.writer.append
    let newRef ← newPage.writeM session.writer.append
    session.writer.seal
    pure (oldRef, newRef)
  let reader ← DB.Segment.Reader.create directory
  try
    let calls ← IO.mkRef 0
    let fetch := fun ref => do calls.modify (· + 1); reader.read ref
    let zero ← DB.SortedRun.readNewest DB.Wire.natural fetch (key 2) 0 [newRef, oldRef]
    let .pending remaining := zero.outcome | throw (IO.userError "zero budget became absence")
    check (remaining == [newRef, oldRef] && (← calls.get) == 0) "zero budget performed IO"
    let first ← DB.SortedRun.readNewest DB.Wire.natural fetch (key 2) 1 remaining
    let .pending remaining := first.outcome | throw (IO.userError "newest miss became absence")
    check (remaining == [oldRef] && first.reads == 1 && (← calls.get) == 1) "read boundary lost its continuation"
    let resumed ← DB.SortedRun.readNewest DB.Wire.natural fetch (key 2) 1 remaining
    let .complete (some 20) := resumed.outcome | throw (IO.userError "resume lost older value")
    for query in [1, 2, 3, 99] do
      calls.set 0
      let result ← DB.SortedRun.readNewest DB.Wire.natural fetch (key query) 2 [newRef, oldRef]
      let .complete found := result.outcome | throw (IO.userError "sufficient budget stayed pending")
      let expected := if query == 2 then some 20 else if query == 3 then some 30 else none
      check (found == expected && result.reads == (← calls.get) && result.reads ≤ 2)
        "generation lookup resurrected a deletion or changed its read count"
      if query == 1 then check (result.reads == 1) "tombstone read an obsolete older value"
    calls.set 0
    let rejected ← try
      let _ ← DB.SortedRun.readNewest DB.Wire.natural (fun ref => do
        calls.modify (· + 1)
        if ref == newRef then pure (ByteArray.empty.push 0) else reader.read ref)
        (key 1) 2 [newRef, oldRef]
      pure false
    catch _ => pure true
    check (rejected && (← calls.get) == 1)
      "corrupt newest page fell back to a revoked older value"
  finally reader.clearCaches
  IO.println "PASS run generations: zero IO at zero budget, exact continuation/resume, tombstones stop older reads, complete misses require all runs, corruption cannot resurrect older data"

def corruption : IO Unit := do
  let rows := [(key 1, some 10), (key 1, none)]
  check (!(DB.SortedRun.decode DB.Wire.natural (DB.SortedRun.encode DB.Wire.natural rows)).isOk)
    "run decoder accepted duplicate keys"
  let unsorted := [(DB.bits "z".toUTF8, some 10), (DB.bits "a".toUTF8, some 20)]
  check (!(DB.SortedRun.decode DB.Wire.natural (DB.SortedRun.encode DB.Wire.natural unsorted)).isOk)
    "run decoder accepted unordered keys"
  let good := DB.SortedRun.encode DB.Wire.natural [(key 1, some 10)]
  check (!(DB.SortedRun.decode DB.Wire.natural (good.push 0)).isOk)
    "run decoder accepted trailing payload"
  check (!(DB.SortedRun.decode DB.Wire.natural (good.extract 0 (good.size - 1))).isOk)
    "run decoder accepted a truncated value"
  let codec := DB.Wire.list DB.Wire.octet
  let empty : DB.DeltaBuffer.Buffer (List UInt8) (DB.SortedRun.rowCost codec) := DB.DeltaBuffer.empty
  let oversize := empty.set [] (some (List.replicate 65536 0))
  check ((DB.SortedRun.prepare codec oversize).isNone)
    "oversized page was admitted without splitting"
  IO.println "PASS sorted run validation: duplicate/unordered keys, trailing/truncated data and oversized page rejection"

def directoryIndex (directory : System.FilePath) : IO Unit := do
  TestResources.requireFixture 65536 128
  let empty : DB.DeltaBuffer.Buffer Nat (DB.SortedRun.rowCost DB.Wire.natural) := DB.DeltaBuffer.empty
  let mut edits := empty
  for n in [:93] do
    edits := edits.set (key n) (if n % 7 == 0 then none else some (n * n))
  let rows := edits.changes.toList
  let appends ← IO.mkRef 0
  let checkpoint := directory / "run-builder.json"
  let priorRoot ← DB.Packed.withSession directory fun session => do
    let append := fun bytes => do appends.modify (· + 1); session.writer.append bytes
    let mut builder : DB.RunDirectory.Builder DB.Segment.Address := {}
    let mut remaining := rows
    for _ in [:5] do
      let buffer := (remaining.take 3).foldl (fun state row => state.set row.1 row.2) empty
      let some page := DB.SortedRun.prepare DB.Wire.natural buffer | throw (IO.userError "directory leaf")
      builder ← builder.push DB.Segment.addressCodec append page
      remaining := remaining.drop 3
    let some priorRoot ← builder.finish DB.Segment.addressCodec append | throw (IO.userError "prefix root")
    session.writer.seal
    FileSystem.atomicBytes checkpoint (Lean.toJson builder).compress.toUTF8
    pure priorRoot
  -- Reopen the writer and reconstruct only the logarithmic carry frontier.
  -- The direct run is not published in the ordinary application's old catalog.
  let root ← DB.Packed.withSession directory fun session => do
    let json ← IO.ofExcept (Lean.Json.parse (← IO.FS.readFile checkpoint))
    let mut builder : DB.RunDirectory.Builder DB.Segment.Address ← IO.ofExcept (Lean.fromJson? json)
    check builder.valid "reopened builder failed its rank or page-count check"
    let append := fun bytes => do appends.modify (· + 1); session.writer.append bytes
    let mut remaining := rows.drop 15
    while !remaining.isEmpty do
      let buffer := (remaining.take 3).foldl (fun state row => state.set row.1 row.2) empty
      let some page := DB.SortedRun.prepare DB.Wire.natural buffer | throw (IO.userError "directory leaf")
      builder ← builder.push DB.Segment.addressCodec append page
      check (builder.frontier.length ≤ builder.leaves.log2 + 1)
        "builder retained a corpus-sized page directory"
      remaining := remaining.drop 3
    let some root ← builder.finish DB.Segment.addressCodec append | throw (IO.userError "completed root")
    session.writer.seal
    check (root.pages == 31 && root.rows == 93 && root.depth == 5)
      "binary carry lost pages/rows or created a deep chain"
    pure root
  -- 31 leaf pages + 30 final directory pages + one old prefix snapshot node.
  check ((← appends.get) == 62) "directory rewrote an existing index page"
  let reader ← DB.Segment.Reader.create directory
  try
    let calls ← IO.mkRef 0
    let fetch := fun ref => do calls.modify (· + 1); reader.read ref
    for query in [:100] do
      calls.set 0
      let actual ← DB.RunDirectory.read DB.Wire.natural DB.Segment.addressCodec fetch root (key query)
      check (actual.value == edits.changes[key query]? && actual.reads == (← calls.get) && actual.reads ≤ 6)
        "directory query differed from the exact map or exceeded one root-to-leaf path"
      let old ← DB.RunDirectory.read DB.Wire.natural DB.Segment.addressCodec reader.read priorRoot (key query)
      check (old.value == DB.SortedRun.lookup (rows.take 15) (key query))
        "continuing the run changed an earlier snapshot"
    let failed ← try
      let _ ← DB.RunDirectory.read DB.Wire.natural DB.Segment.addressCodec reader.read
        {root with depth := root.depth + 1} (key 1)
      pure false
    catch _ => pure true
    check failed "forged directory height was accepted"
  finally reader.clearCaches
  IO.println "PASS run directory: 31 pages/93 rows, restart from 5-page checkpoint, 62 append-only frames including old snapshot, exact old/new lookups in at most 6 page reads"

def mergeResume (directory : System.FilePath) : IO Unit := do
  TestResources.requireFixture 56000 160
  let codec := DB.Wire.list DB.Wire.natural
  let empty : DB.DeltaBuffer.Buffer (List Nat) (DB.SortedRun.rowCost codec) := DB.DeltaBuffer.empty
  let mut older := empty
  let mut newer := empty
  for n in [:80] do older := older.set (key n) (some (List.replicate 350 1))
  for n in [40:120] do
    newer := newer.set (key n) (if n % 7 == 0 then none else some (List.replicate 350 2))
  let oracle := DB.RunMerge.mergeRows newer.changes.toList older.changes.toList
  let make := fun (rows : List (DB.SortedRun.Row (List Nat))) => do
    let initial ← DB.RunFile.fresh directory
    DB.RunFile.withWriter directory initial.ticket fun writer => do
      let mut builder : DB.RunDirectory.Builder DB.RunFile.Address := {}
      let mut todo := rows
      while !todo.isEmpty do
        let buffer := (todo.take 10).foldl (fun state row => state.set row.1 row.2) empty
        let some page := DB.SortedRun.prepare codec buffer | throw (IO.userError "merge input page")
        builder ← builder.push DB.RunFile.addressCodec writer.append page
        todo := todo.drop 10
      let some root ← builder.finish DB.RunFile.addressCodec writer.append |
        throw (IO.userError "merge input root")
      let state ← writer.append (Lean.toJson root).compress.toUTF8
      let head ← writer.publish (some state) true
      pure (root, head, initial.encode.size + (← writer.metadataWritten.get))
  let (oldRoot, oldHead, oldMetadata) ← make older.changes.toList
  let (newRoot, newHead, newMetadata) ← make newer.changes.toList
  let oldReader ← DB.RunFile.Reader.open directory oldHead.extent
  let newReader ← DB.RunFile.Reader.open directory newHead.extent
  let reads ← IO.mkRef 0
  let fetch := fun (ref : DB.RunFile.Address) => do
    reads.modify (· + 1)
    if ref.run == oldHead.extent.run then oldReader.read ref else newReader.read ref
  let initial ← DB.RunFile.fresh directory
  let (emitted, checkpointMetadata) ← DB.RunFile.withWriter directory initial.ticket fun writer => do
    let mut state := DB.RunMerge.State.begin codec newRoot oldRoot
    let before ← reads.get
    let zero ← DB.RunMerge.advance codec DB.RunFile.addressCodec fetch writer.append 0 state
    check (zero.reads == 0 && (← reads.get) == before && zero.state.emitted == 0)
      "zero merge budget touched input or changed output"
    let mut saved := false
    for _ in [:100] do
      let before ← reads.get
      let progress ← DB.RunMerge.advance codec DB.RunFile.addressCodec fetch writer.append 7 state
      check (progress.reads == (← reads.get) - before && progress.reads ≤ 7)
        "merge page budget did not count actual directory reads"
      state := progress.state
      if state.builder.leaves > 0 && !state.output.changes.isEmpty && !state.done then
        check (!(DB.RunMerge.capture state).isOk)
          "merge checkpoint accepted unpublished output rows"
        state ← state.flush DB.RunFile.addressCodec writer.append
        let frame ← IO.ofExcept (DB.RunMerge.capture state)
        let checkpoint ← writer.append (Lean.toJson frame).compress.toUTF8
        let _ ← writer.publish (some checkpoint)
        -- Simulate death after an unacknowledged append. Recovery must trim
        -- this suffix, not the already persisted merge output page.
        let _ ← writer.append "unacknowledged output".toUTF8
        saved := true
        break
    check saved "merge did not checkpoint after a real output spill"
    pure (state.emitted, initial.encode.size + (← writer.metadataWritten.get))
  let saved ← DB.RunFile.readHead directory initial.ticket.run
  let some checkpoint := saved.checkpoint | throw (IO.userError "missing owned merge checkpoint")
  let checkpointReader ← DB.RunFile.Reader.open directory saved.extent
  let some serialized := String.fromUTF8? (← checkpointReader.read checkpoint) |
    throw (IO.userError "invalid merge checkpoint encoding")
  let frame : DB.RunMerge.Frame DB.RunFile.Address ←
    IO.ofExcept (Lean.Json.parse serialized >>= Lean.fromJson?)
  let (root, completed, written, finalMetadata) ← DB.RunFile.withWriter directory saved.ticket fun writer => do
    let mut state ← IO.ofExcept (DB.RunMerge.restore codec frame)
    check (state.newer.resident.isEmpty && state.older.resident.isEmpty && state.emitted == emitted)
      "restart retained source leaf caches or lost its output position"
    let mut done := false
    for _ in [:100] do
      let before ← reads.get
      let progress ← DB.RunMerge.advance codec DB.RunFile.addressCodec fetch writer.append 7 state
      check (progress.reads == (← reads.get) - before && progress.reads ≤ 7)
        "resumed merge exceeded its page budget"
      state := progress.state
      if state.done then done := true; break
    check (done && state.emitted == oracle.length) "resumed merge lost or repeated rows"
    let some root ← state.builder.finish DB.RunFile.addressCodec writer.append |
      throw (IO.userError "merge output root")
    let rootPage ← writer.append (Lean.toJson root).compress.toUTF8
    let completed ← writer.publish (some rootPage) true
    pure (root, completed, ← writer.appended.get, ← writer.metadataWritten.get)
  let reader ← DB.RunFile.Reader.open directory completed.extent
  do
    for n in [:123] do
      let actual ← DB.RunDirectory.read codec DB.RunFile.addressCodec reader.read root (key n)
      check (actual.value == DB.SortedRun.lookup oracle (key n))
        "streaming merge changed replacement, tombstone, preserved row, or miss"
    let mut stream := DB.RunCursor.Stream.begin (α := List Nat) root
    let mut rows := []
    for _ in [:200] do
      if stream.done then break
      if !stream.ready then stream ← stream.advance codec DB.RunFile.addressCodec reader.read
      else
        let some row := stream.resident.head? | throw (IO.userError "ready stream lacks row")
        rows := row :: rows
        stream := stream.consume
    check (stream.done && rows.reverse == oracle) "ordered run enumeration changed after merge"
    let demandReads ← IO.mkRef 0
    let first ← (DB.RunCursor.demandStream codec DB.RunFile.addressCodec
      (fun ref => demandReads.modify (· + 1) *> reader.read ref) root).fold
      none (fun _ row => pure (.done (some row)))
    check (first == oracle.head? && (← demandReads.get) == root.depth + 1)
      "demand cursor fetched a suffix after the consumer stopped"
  check (written < 32768) "resume rewrote the already persisted output prefix"
  let cumulative := oldHead.extent.bytes + newHead.extent.bytes + completed.extent.bytes +
    "unacknowledged output".utf8ByteSize + oldMetadata + newMetadata + checkpointMetadata + finalMetadata
  check (cumulative < 256 * 1024) "small direct-row merge introduced hidden per-row write amplification"
  let oldValue ← DB.RunDirectory.read codec DB.RunFile.addressCodec oldReader.read oldRoot (key 42)
  let newValue ← DB.RunDirectory.read codec DB.RunFile.addressCodec newReader.read newRoot (key 42)
  check (oldValue.value == some (some (List.replicate 350 1)) && newValue.value == some none)
    "merge mutated an input snapshot or resurrected a deletion"
  IO.println s!"PASS bounded streaming merge: 160 input rows -> 120 exact rows including tombstones, spill/checkpoint/reopen, <=7 reads per slice, {written} bytes after restart, {cumulative} cumulative bytes including checkpoint and discarded suffix, input snapshots preserved"

def runFileBoundaries (directory : System.FilePath) : IO Unit := do
  let initial ← DB.RunFile.fresh directory
  let escaped ← IO.mkRef (none : Option DB.RunFile.Writer)
  let rejected := fun (operation : IO Unit) => do
    try operation; pure false
    catch _ => pure true
  let (first, acknowledged, discarded) ← DB.RunFile.withWriter directory initial.ticket fun writer => do
    escaped.set (some writer)
    check (← rejected (DB.RunFile.withWriter directory initial.ticket fun _ => pure ()))
      "second writer entered an already owned output run"
    let first ← writer.append "saved prefix".toUTF8
    let acknowledged ← writer.publish (some first)
    let discarded ← writer.append "incomplete next page".toUTF8
    let reader ← DB.RunFile.Reader.open directory acknowledged.extent
    check ((← reader.read first) == "saved prefix".toUTF8)
      "later append changed acknowledged page"
    check (← rejected (do let _ ← reader.read discarded; pure ()))
      "reader consumed bytes beyond its captured durable extent"
    pure (first, acknowledged, discarded)
  if let some writer ← escaped.get then
    check (← rejected (do let _ ← writer.append "escaped".toUTF8; pure ()))
      "escaped writer remained writable after releasing ownership"
  check (← rejected (DB.RunFile.withWriter directory initial.ticket fun _ => pure ()))
    "stale run recovery request could discard acknowledged output"
  DB.RunFile.withWriter directory acknowledged.ticket fun writer => do
    check ((← writer.bytes.get) == acknowledged.extent.bytes) "recovery kept an unpublished suffix"
    let reader ← DB.RunFile.Reader.open directory acknowledged.extent
    check ((← reader.read first) == "saved prefix".toUTF8) "recovery changed acknowledged prefix"
    let replacement ← writer.append "replacement".toUTF8
    check (replacement.offset == discarded.offset) "recovery did not resume at exact extent"
    let final ← writer.publish (some replacement) true
    let reader ← DB.RunFile.Reader.open directory final.extent
    check (← rejected (do let _ ← reader.read {first with checksum := DB.RunFile.digest "bad".toUTF8}; pure ()))
      "corrupt page checksum was ignored"
    check (← rejected (do let _ ← reader.read {first with run := "../outside"}; pure ()))
      "page address escaped its owned file"
    check ((← reader.read replacement) == "replacement".toUTF8)
      "replacement page did not survive sync/read"
    check (← rejected (do let _ ← writer.append "after seal".toUTF8; pure ()))
      "sealed output remained writable through its live handle"
  let sealed ← DB.RunFile.readHead directory initial.ticket.run
  check (← rejected (DB.RunFile.withWriter directory sealed.ticket fun _ => pure ()))
    "sealed run was reopened for writing"
  IO.println "PASS direct row files: no-wait writer exclusion, stale-owner and closed-writer rejection, sealed immutable output, durable-extent reads, unpublished suffix recovery, checksum and file-identity rejection"

/-- Exercise both sides of the real sync/atomic owner publication order. A
lost reply after publication must not let an older ticket roll the run back. -/
def ownerPublication (directory : System.FilePath) : IO Unit := do
  let rejected := fun (operation : IO Unit) => do
    try operation; pure false
    catch _ => pure true
  for boundary in [DB.RunFile.Boundary.synced, .published] do
    let initial ← DB.RunFile.fresh directory
    let (first, saved, candidate) ← DB.RunFile.withWriter directory initial.ticket fun writer => do
      let first ← writer.append "acknowledged".toUTF8
      let saved ← writer.publish (some first)
      let candidate ← writer.append "candidate".toUTF8
      check (← rejected (do
        let _ ← writer.publish (some candidate) false fun observed =>
          if observed == boundary then throw (IO.userError "injected publication interruption")
          else pure ()
        pure ())) "publication interruption did not reach its boundary"
      check (← rejected (do let _ ← writer.append "continue".toUTF8; pure ()))
        "ambiguous publication did not poison the writer"
      pure (first, saved, candidate)
    let current ← DB.RunFile.readHead directory initial.ticket.run
    let published := boundary == .published
    check (current.checkpoint == (if published then some candidate else some first) &&
      current.ticket.generation == saved.ticket.generation + (if published then 1 else 0))
      "restart chose a checkpoint from the wrong side of publication"
    if published then
      let handle ← FileSystem.openRead (DB.RunFile.path directory initial.ticket.run).toString
      let before ← FileSystem.readVersion handle
      check (← rejected (DB.RunFile.withWriter directory saved.ticket fun _ => pure ()))
        "lost publication reply allowed rollback using an old ticket"
      check ((← FileSystem.readVersion handle).bytes == before.bytes)
        "rejecting stale ownership changed the output file"
    DB.RunFile.withWriter directory current.ticket fun writer => do
      check ((← writer.bytes.get) == current.extent.bytes)
        "restart did not recover to the durable owner extent"
      let reader ← DB.RunFile.Reader.open directory current.extent
      check ((← reader.read first) == "acknowledged".toUTF8)
        "interrupted publication lost the previous acknowledged page"
      if published then
        check ((← reader.read candidate) == "candidate".toUTF8)
          "lost reply discarded a durably published page"
      else
        check (← rejected (do let _ ← reader.read candidate; pure ()))
          "unpublished checkpoint became visible after recovery"
      -- Same extent, different metadata: byte length alone is not an owner
      -- version. Generation must reject the older ticket here as well.
      let next ← writer.publish none
      check (next.extent == current.extent && next.ticket.generation == current.ticket.generation + 1)
        "metadata-only publication lost its generation"
    check (← rejected (DB.RunFile.withWriter directory current.ticket fun _ => pure ()))
      "metadata-only update accepted an older ticket at the same extent"
    let latest ← DB.RunFile.readHead directory initial.ticket.run
    DB.RunFile.withWriter directory latest.ticket fun writer => do
      check (← rejected (do
        let _ ← writer.publish (some { first with run := "../foreign" })
        pure ())) "foreign checkpoint was published"
      let disk ← DB.RunFile.readHead directory initial.ticket.run
      check (disk.ticket == latest.ticket && disk.extent == latest.extent && disk.checkpoint == none)
        "invalid checkpoint changed durable ownership"
      let _ ← writer.publish (some first) true
      pure ()
  IO.println "PASS owner publication: interruptions before/after atomic acknowledgement, poisoned-writer recovery, no rollback after lost reply, metadata-only stale tickets and foreign checkpoints rejected"

/-- Exercise the library's durable merge driver, including a fresh reopen
for every slice. This is separate from the in-memory merge-kernel test. -/
def durableMergeJob (directory : System.FilePath) : IO Unit := do
  TestResources.requireFixture 56000 160
  let codec := DB.Wire.list DB.Wire.natural
  let schema := "test.natural-list.v1"
  let empty : DB.DeltaBuffer.Buffer (List Nat) (DB.SortedRun.rowCost codec) := DB.DeltaBuffer.empty
  let mut older := empty
  let mut newer := empty
  for n in [:80] do older := older.set (key n) (some (List.replicate 350 1))
  for n in [40:120] do
    newer := newer.set (key n) (if n % 7 == 0 then none else some (List.replicate 350 2))
  let oracle := DB.RunMerge.mergeRows newer.changes.toList older.changes.toList
  let metadata ← IO.mkRef 0
  let make := fun (rows : List (DB.SortedRun.Row (List Nat))) => do
    let initial ← DB.RunFile.fresh directory
    metadata.modify (· + initial.encode.size)
    DB.RunFile.withWriter directory initial.ticket fun writer => do
      let mut builder : DB.RunDirectory.Builder DB.RunFile.Address := {}
      let mut todo := rows
      while !todo.isEmpty do
        let buffer := (todo.take 10).foldl (fun state row => state.set row.1 row.2) empty
        let some page := DB.SortedRun.prepare codec buffer | throw (IO.userError "job input page")
        builder ← builder.push DB.RunFile.addressCodec writer.append page
        todo := todo.drop 10
      let some root ← builder.finish DB.RunFile.addressCodec writer.append |
        throw (IO.userError "job input root")
      let input ← DB.RunJob.finish writer schema root
      metadata.modify (· + (← writer.metadataWritten.get))
      pure input
  let oldInput ← make older.changes.toList
  let newInput ← make newer.changes.toList
  let initial ← DB.RunJob.start directory schema newInput oldInput
  let fresh : DB.RunFile.Head :=
    ⟨⟨initial.ticket.run, 0⟩, ⟨initial.ticket.run, DB.RunFile.magic.size⟩, none, false⟩
  metadata.modify (· + fresh.encode.size + initial.encode.size)
  let pins := DB.RunJob.ownershipDirectory directory initial.ticket.run
  let owner ← DB.RunJob.readOwnership directory initial.ticket.run
  metadata.modify (· + owner.encode.size)
  let rejected := fun (operation : IO Unit) => do
    try operation; pure false
    catch _ => pure true
  check (← rejected (DB.RunJob.releaseInputs directory schema initial.ticket))
    "active merge released its restart inputs"
  check (!(← FileSystem.linkRegular (DB.RunFile.path directory newInput.extent.run).toString
    (DB.RunFile.path pins newInput.extent.run).toString)) "same-inode pin was not idempotent"
  check (← rejected (do
    let _ ← FileSystem.linkRegular (DB.RunFile.path directory newInput.extent.run).toString
      (DB.RunFile.path pins oldInput.extent.run).toString
    pure ())) "pin silently replaced a different existing input"
  -- The canonical catalog may retire both names. Restart must depend on the
  -- job's durable links, not paths that happened to exist when it was started.
  for input in [newInput, oldInput] do
    for file in [DB.RunFile.path directory input.extent.run,
        DB.RunFile.headPath directory input.extent.run] do
      let _ ← FileSystem.removeRegular file.toString
      pure ()
  let zero ← DB.RunJob.advance directory schema codec initial.ticket 0
  check (zero.head.ticket == initial.ticket && zero.reads == 0 && zero.appended == 0 && zero.metadataWritten == 0)
    "zero merge slice rewrote its checkpoint or advanced its generation"
  check (← rejected (do
    let _ ← DB.RunJob.advance directory "different.schema" codec initial.ticket 64
    pure ())) "merge resume accepted a different schema"
  -- Death before publication leaves newly written bytes unacknowledged.
  check (← rejected (do
    let _ ← DB.RunJob.advance directory schema codec initial.ticket 64 fun observed =>
      if observed == .synced then throw (IO.userError "death before job publication") else pure ()
    pure ())) "job did not exercise its pre-publication failure"
  let outputHandle ← FileSystem.openRead (DB.RunFile.path directory initial.ticket.run).toString
  let discarded := (← FileSystem.readVersion outputHandle).bytes - initial.extent.bytes
  check (discarded > 0 && (← DB.RunFile.readHead directory initial.ticket.run).ticket == initial.ticket)
    "pre-publication failure acknowledged partial output"
  let first ← DB.RunJob.advance directory schema codec initial.ticket 64
  metadata.modify (· + first.metadataWritten)
  check (!first.head.sealed && first.reads ≤ 64) "first bounded merge slice unexpectedly completed"
  let .inl saved ← DB.RunJob.inspect directory first.head schema |
    throw (IO.userError "first slice has no restart state")
  let some priorRoot := saved.frame.builder.frontier.findSome? id |
    throw (IO.userError "first merge slice did not persist output rows")
  let savedReader ← DB.RunFile.Reader.open directory first.head.extent
  let priorBytes ← savedReader.read priorRoot.address
  -- A lost reply after publication is discovered by reading the owner,
  -- never by retrying an old frame over newly acknowledged rows.
  check (← rejected (do
    let _ ← DB.RunJob.advance directory schema codec first.head.ticket 64 fun observed =>
      if observed == .published then throw (IO.userError "lost job publication reply") else pure ()
    pure ())) "job did not exercise its post-publication failure"
  let mut head ← DB.RunFile.readHead directory initial.ticket.run
  metadata.modify (· + head.encode.size)
  check (head.ticket.generation == first.head.ticket.generation + 1)
    "lost reply failed to acknowledge the new merge cursor"
  check (← rejected (do
    let _ ← DB.RunJob.advance directory schema codec first.head.ticket 64
    pure ())) "older merge cursor overwrote acknowledged work"
  let mut output : Option DB.RunJob.Input := none
  let mut slices := 0
  for _ in [:20] do
    if head.sealed then
      let .inr root ← DB.RunJob.inspect directory head schema |
        throw (IO.userError "sealed job lacks its final root")
      output := some ⟨head.extent, head.ticket.generation, root⟩
      break
    let progress ← DB.RunJob.advance directory schema codec head.ticket 64
    check (progress.reads ≤ 64) "durable merge slice exceeded its input-page budget"
    metadata.modify (· + progress.metadataWritten)
    head := progress.head
    output := progress.completed
    slices := slices + 1
  let some completed := output | throw (IO.userError "durable merge job did not finish")
  check (← rejected (DB.RunJob.releaseInputs directory schema initial.ticket))
    "old output ticket released inputs after a newer completion"
  -- Interrupted cleanup is resumed with its durable owner record intact.
  let _ ← FileSystem.removeRegular (DB.RunFile.path pins newInput.extent.run).toString
  DB.RunJob.releaseInputs directory schema head.ticket
  DB.RunJob.releaseInputs directory schema head.ticket
  check ((← pins.readDir).isEmpty) "completed merge kept input ownership links"
  let reader ← completed.open directory schema
  check ((← reader.read priorRoot.address) == priorBytes)
    "resumed job changed its acknowledged output prefix"
  for n in [:123] do
    let actual ← DB.RunDirectory.read codec DB.RunFile.addressCodec reader.read completed.root (key n)
    check (actual.value == DB.SortedRun.lookup oracle (key n))
      "durable merge restart changed a value, deletion, or miss"
  check (← rejected (do
    let _ ← ({completed with root := newInput.root}).open directory schema
    pure ())) "sealed input accepted a substituted root"
  let cumulative := oldInput.extent.bytes + newInput.extent.bytes + completed.extent.bytes +
    discarded + (← metadata.get)
  check (cumulative < 256 * 1024)
    "durable sliced merge rewrote its prior output or introduced per-row ownership writes"
  IO.println s!"PASS durable run job: 160 inputs -> 120 exact rows, canonical inputs retired before resume, active/stale release rejected, repeated partial cleanup, schema/root binding, reopen every 64-step slice, interrupted/lost acknowledgements, immutable saved prefix, {slices + 2} published slices, {cumulative} cumulative bytes including discarded output and every owner record"

/-- Exercise the catalog-planned background merge through the real packed
session. The writer is closed with a partial job and reopened from its durable
plan; input size is intentionally tiny so this safety gate runs on a laptop. -/
def objectRunMaintenance (directory : System.FilePath) : IO Unit := do
  TestResources.requireFixture 65536 80
  let rejected := fun (operation : IO Unit) => do
    try operation; pure false catch _ => pure true
  let makeObject := fun (batch n : Nat) =>
    let header := s!"object-run-{batch}-{n}:".toUTF8
    let fill := ByteArray.mk (List.replicate (256 - header.size) (batch + n).toUInt8).toArray
    Object.data (header ++ fill)
  let samples ← DB.Packed.withSession directory fun session => do
    let build : Nat → IO (DB.ObjectRun.Run × List ObjectRef) := fun batch => do
      let mut buffer : DB.ObjectRun.Buffer := DB.ObjectRun.empty
      let mut refs := []
      for n in [:40] do
        let object := makeObject batch n
        buffer ← IO.ofExcept (buffer.insert object)
        refs := object.reference :: refs
      pure (← DB.ObjectRun.write (DB.Packed.objectRunDirectory directory) buffer.changes, refs)
    let (firstRun, first) ← build 1
    let (secondRun, second) ← build 2
    let link := firstRun.link
    let changed := (if link.descriptor.startsWith "0" then "1" else "0") ++
      (link.descriptor.drop 1).toString
    check (← rejected (do
      let _ ← {link with descriptor := changed}.open
        (DB.Packed.objectRunDirectory directory)
      pure ()))
      "catalog link accepted a substituted sealed run descriptor"
    let filterPath := DB.ObjectRun.filterPath (DB.Packed.objectRunDirectory directory)
      firstRun.input.extent.run
    let _ ← FileSystem.removeRegular filterPath.toString
    check (← rejected (do
      let _ ← link.open (DB.Packed.objectRunDirectory directory)
      pure ()))
      "catalog link accepted a missing immutable run filter"
    DB.ObjectRun.persistFilter (DB.Packed.objectRunDirectory directory)
      firstRun.input.extent.run firstRun.filter
    let catalog : DB.ObjectRun.Catalog := {runs := [firstRun, secondRun]}
    check (catalog.encode.utf8ByteSize < 2048)
      "small catalog copied fixed-size run filters into every publication"
    session.writer.setCatalog DB.Packed.objectCatalog catalog.encode
    session.writer.publish
    session.catalog.set catalog
    session.opened.set (← catalog.open (DB.Packed.objectRunDirectory directory))
    check ((DB.ObjectRun.mergeCandidate catalog.runs).isSome)
      "same-tier object runs did not schedule a background run merge"
    let planned ← session.maintain 128 1
    check (planned.planned == 1 && (← session.catalog.get).merging.isSome)
      "background run merge was not durably planned before output creation"
    let progressed ← session.maintain 128 1
    check (progressed.examined ≤ 1 && (← session.catalog.get).merging.isSome)
      "background run merge exceeded its slice or completed without a durable plan"
    let some firstHead := first[0]? | throw (IO.userError "missing first sample")
    let some firstTail := first[39]? | throw (IO.userError "missing first tail sample")
    let some secondHead := second[0]? | throw (IO.userError "missing second sample")
    let some secondTail := second[39]? | throw (IO.userError "missing second tail sample")
    pure [firstHead, firstTail, secondHead, secondTail]
  let slices ← DB.Packed.withSession directory fun session => do
    let mut slices := 0
    while ← session.maintenanceDue do
      let progress ← session.maintain 128 16
      check (progress.examined ≤ 144) "object maintenance exceeded its combined page budget"
      slices := slices + 1
      if slices > 128 then throw (IO.userError "object maintenance did not converge")
    let catalog ← session.catalog.get
    check (catalog.merging.isNone && catalog.retired.isEmpty &&
      (DB.ObjectRun.mergeCandidate catalog.runs).isNone)
      "object maintenance left a plan, retirement, or same-tier run pair"
    for ref in samples do
      check ((← session.store.get ref).reference == ref)
        "resumed object merge changed an immutable object lookup"
    let some activeRun := catalog.runs.head? | throw (IO.userError "missing active object run")
    let active := activeRun.input.extent.run
    let activeStage := DB.Packed.objectStageDirectory directory / (← DB.RunFile.freshIdentity)
    FileSystem.durableDirectory activeStage
    FileSystem.immutableBytes (activeStage / active) ByteArray.empty
    let activeCleanup ← session.maintain 1 1
    check (activeCleanup.staged == 1 &&
      (← FileSystem.regularMetadata? (DB.RunFile.path (DB.Packed.objectRunDirectory directory) active)).isSome &&
      (← FileSystem.regularMetadata? (DB.ObjectRun.filterPath
        (DB.Packed.objectRunDirectory directory) active)).isSome)
      "stage recovery deleted a catalog-owned run"
    let orphan ← DB.RunFile.freshIdentity
    let orphanStage := DB.Packed.objectStageDirectory directory / (← DB.RunFile.freshIdentity)
    FileSystem.durableDirectory orphanStage
    FileSystem.immutableBytes (orphanStage / orphan) ByteArray.empty
    let _ ← DB.RunFile.createPlanned (DB.Packed.objectRunDirectory directory) orphan
    DB.ObjectRun.persistFilter (DB.Packed.objectRunDirectory directory) orphan DB.RunFilter.empty
    let orphanCleanup ← session.maintain 1 1
    check (orphanCleanup.staged == 1 &&
      (← FileSystem.symlinkMetadata? (DB.RunFile.path (DB.Packed.objectRunDirectory directory) orphan)).isNone &&
      (← FileSystem.symlinkMetadata? (DB.RunFile.headPath (DB.Packed.objectRunDirectory directory) orphan)).isNone &&
      (← FileSystem.symlinkMetadata? (DB.ObjectRun.filterPath
        (DB.Packed.objectRunDirectory directory) orphan)).isNone)
      "stage recovery retained an unpublished planned run"
    pure slices
  IO.println s!"PASS object-run maintenance: plan-first bounded merge -> close/reopen resume -> epoch retirement, exact sample lookup and one-marker catalog/orphan recovery in {slices} slices"

end SortedRunTests

def main : IO UInt32 := do
  try
    let directory ← IO.FS.realPath (← IO.FS.createTempDir)
    try
      SortedRunTests.roundtripAndReopen directory
      SortedRunTests.generations (directory / "generations")
      SortedRunTests.directoryIndex (directory / "directory")
      SortedRunTests.mergeResume (directory / "merge")
      SortedRunTests.runFileBoundaries (directory / "files")
      SortedRunTests.ownerPublication (directory / "owners")
      SortedRunTests.durableMergeJob (directory / "job")
      SortedRunTests.objectRunMaintenance (directory / "object-maintenance")
      SortedRunTests.corruption
    finally IO.FS.removeDirAll directory
    pure 0
  catch error => IO.eprintln s!"FAIL {error}"; pure 1

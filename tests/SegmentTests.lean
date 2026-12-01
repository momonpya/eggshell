module
public import Eggshell.DB.ReadView
public import Eggshell.DB.Archive
public import tests.ResourceGuard
public meta import Lean

@[expose] public section
namespace SegmentTests
open Lean Eggshell Eggshell.Storage

run_meta do
  for name in #[``DB.Segment.edit_exact, ``DB.Segment.lookup_pages_bounded,
      ``DB.Segment.append_preserves_interval, ``DB.Segment.matched_root_is_expected,
      ``DB.Segment.truncate_preserves_interval, ``DB.Segment.frame_step_bounded,
      ``DB.Segment.scan_complete_exact, ``DB.WriteBuffer.plan_source,
      ``DB.Segment.node_encoding_exact, ``DB.Segment.Address.segment_exact,
      ``DB.Wire.nat_roundtrip, ``DB.Wire.list_roundtrip, ``DB.Wire.octet_exact,
      ``DB.Wire.nat_loop_exact, ``DB.Wire.nat_decode_exact,
      ``DB.Wire.take_bytes_prefix, ``DB.Wire.take_bytes_bounded,
      ``DB.Wire.list_loop_exact,
      ``DB.Wire.bits_exact, ``DB.Wire.unpack_bounded,
      ``DB.WriteBuffer.plan_bounded, ``DB.WriteBuffer.rebalance_exact,
      ``DB.suffix_tail_lt, ``DB.WriteBuffer.update_units, ``DB.WriteBuffer.keepSized_exact,
      ``DB.WriteBuffer.Sized.pruned_exact, ``DB.WriteBuffer.Counts.exact, ``DB.WriteBuffer.planMeasured_exact,
      ``DB.WriteBuffer.Plan.realizeM_pure] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

def check (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

def rejects (action : IO α) (message : String) : IO Unit := do
  let failed ← try let _ ← action; pure false catch _ => pure true
  check failed message

def value (n : Nat) : Object := .data s!"portable-memory-{n}".toUTF8

/-- Mixed edits exercise prefix splits, replacements, absent deletions and
complete subtree removal. The oracle is an independent finite association list. -/
def measuredEdits : IO Unit := do
  let shared := String.ofList (List.replicate 512 'x')
  let keys := ["", "a", "ab", "abc", "abd", "b", "ba", "時計", "a\u0000b",
    shared, shared ++ "0", shared ++ "1"]
  let edits := keys.zipIdx |>.map (fun (key, n) => (key, some n))
  let edits := edits ++ [("ab", some 99), ("absent", none), (shared ++ "missing", none)] ++
    (keys.reverse.map (fun key => (key, none)))
  let mut tree : DB.WriteBuffer.Sized Nat Nat := DB.WriteBuffer.Sized.measure .empty
  let mut expected : List (String × Nat) := []
  for (key, value) in edits do
    let route := DB.bits key.toUTF8
    let next ← match accepted : DB.Radix.update tree.tree route value with
      | .ok next => pure (tree.updated route value next accepted)
      | .error _ => throw (IO.userError "pure measured fixture encountered a link")
    tree := if value.isNone then next.pruned else next
    expected := expected.filter (fun row => row.1 != key)
    for value in value do expected := (key, value) :: expected
    for query in keys ++ ["absent", "ac", shared ++ "missing"] do
      let wanted := (expected.find? (fun row => row.1 == query)).map (·.2)
      check (DB.Radix.lookup (fun _ _ => none) tree.tree (DB.bits query.toUTF8) == wanted)
        "measured edit changed a present or absent key"
    check (tree.weight == DB.WriteBuffer.units tree.tree) "incremental buffer accounting drifted"
    check ((DB.WriteBuffer.keepSized tree.weight tree).isSome &&
      (tree.weight == 0 || (DB.WriteBuffer.keepSized (tree.weight - 1) tree).isNone))
      "cached accounting admitted an oversized overlay or rejected an exact fit"
  check (tree.weight == 0) "deleting every key retained resident routing cells"
  IO.println "PASS measured edits: exact independent key oracle, shared/prefix/Unicode keys, replacements, absent deletion, full pruning and budget boundaries"

def binaryNodes : IO Unit := do
  TestResources.requireFixture 65536 128
  for n in [0, 1, 127, 128, 255, 256, 16383, 16384, 2 ^ 80, 2 ^ 256] do
    let decoded ← IO.ofExcept (DB.Wire.natural.decode (DB.Wire.natural.encode n ++ [93]))
    check (decoded == (n, [93]))
      "binary natural changed its value or trailing bytes"
  for bytes in [([128, 0] : List UInt8), [128], [255, 128, 0]] do
    check (!(DB.Wire.decodeNat bytes).isOk) "noncanonical or truncated natural accepted"
  for n in [:256] do
    let bits := (List.range 8).map fun bit => n / 2 ^ bit % 2 == 1
    let decoded ← IO.ofExcept (DB.Wire.bits.decode (DB.Wire.bits.encode bits ++ [93]))
    check (decoded == (bits, [93]))
      "packed octet changed its bits or suffix"
  for count in [:18] do
    let bits := (List.range count).map fun bit => bit % 3 == 1
    let decoded ← IO.ofExcept (DB.Wire.bits.decode (DB.Wire.bits.encode bits))
    check (decoded == (bits, []))
      "packed final octet changed its exact bit length"
  for malformed in [(10 ^ 80, ([0] : List UInt8)), (1, [2]), (0, [0])] do
    let encoded := (DB.Wire.natural.product DB.Wire.blob).encode malformed
    check (!(DB.Wire.bits.decode encoded).isOk) "forged bit length or nonzero padding accepted"
  let fullPageInteger := (3 :: (List.replicate (DB.Segment.pageBytes - 2) (128 : UInt8)) ++ [1]).toByteArray
  check (!(DB.Segment.Node.decode fullPageInteger).isOk)
    "full-page continuation integer supplied missing node fields"
  let manyFields : List UInt8 := (List.range 60000).map (fun n => if n % 3 == 0 then 1 else 0) ++ [0, 93]
  let (fields, suffix) ← IO.ofExcept ((DB.Wire.list (DB.Wire.text.product DB.Wire.text)).decode manyFields)
  check (fields.length == 20000 && fields.all (· == ("", "")) && suffix == [93])
    "many short fields lost values or the trailing input"
  check (!(DB.Wire.text.decode (DB.Wire.blob.encode [255])).isOk) "invalid UTF-8 accepted"
  check (!(DB.Wire.blob.decode (DB.Wire.natural.encode (10 ^ 80) ++ [1])).isOk)
    "oversized untrusted byte count accepted"
  let blank : DB.Segment.Node := ⟨[], none, none, none, []⟩
  check (blank.encode == ([4, 0, 0, 0, 0, 0, 0, 0] : List UInt8).toByteArray)
    "binary node format no longer matches its golden empty node"
  let ref := (value 401).reference
  let address : DB.Segment.Address := ⟨DB.Segment.magic.size + DB.Segment.frameBytes,
    1, ref.id, 2 ^ 80⟩
  let info : DB.Segment.ObjectInfo := ⟨ref, address, 2 ^ 96, 2 ^ 80,
    [("検証", "時計\n\"quoted\"\u0000") ]⟩
  let entries := [none, some (.object info), some (.root "共有/時計" ref), some (.garbage (2 ^ 80) ref)]
  for entry in entries do
    let node : DB.Segment.Node := ⟨(List.range 513).map (fun n => n % 5 == 2),
      entry, some address, some address, [true, false, true]⟩
    check node.valid "binary fixture has invalid ownership metadata"
    let decoded ← IO.ofExcept (DB.Segment.Node.decode node.encode)
    check ((toJson decoded).compress == (toJson node).compress)
      "binary node changed metadata, addresses, Unicode annotations or routing bits"
    for length in [:node.encode.size] do
      check (!(DB.Segment.Node.decode (node.encode.extract 0 length)).isOk)
        "truncated binary node accepted"
    check (!(DB.Segment.Node.decode (node.encode.push 0)).isOk)
      "trailing binary bytes accepted"
  check (!(DB.Segment.Node.decode "[\"eggshell.pack.radix.v5\",{}]".toUTF8).isOk)
    "legacy JSON accepted as current binary format"
  let old : DB.Segment.Manifest := {format := "eggshell.pack.v7"}
  check (!(DB.Segment.Manifest.decode old.encode).isOk) "old physical generation accepted silently"
  IO.println "PASS binary nodes: exact fields and suffixes, all octets, large ordinals, Unicode, every truncation, forged lengths, padding, trailing bytes and format rejection"

/-- Exercise the real physical persister, including non-root anchor positions.
Every budget must preserve present and absent keys. Tiny/zero allowances spill
more pages; they must not exclude data or change the reconstructed index. -/
def partialSpill (path : System.FilePath) : IO Unit := do
  DB.Database.withOpen path fun db => do
    let ref ← db.objects.store.put (value 400)
    let mut tree : DB.Segment.Tree := .empty
    for n in [:32] do
      let key := DB.bits s!"split-{n}".toUTF8
      let entry := DB.Segment.Entry.root s!"name-{n}" ref
      let .ok next := DB.Radix.update tree key (some entry) |
        throw (IO.userError "pure spill fixture has an unexpected link")
      tree := next.tree
    for budget in [0, 64, 512, 32768] do
      let calls ← IO.mkRef ([] : List (DB.Segment.Address × DB.Radix.Key))
      let resident ← DB.WriteBuffer.rebalanceM budget (fun subtree anchor => do
        let ref ← db.session.writer.persist subtree anchor
        for address in ref do calls.modify ((address, anchor) :: ·)
        pure ref) tree
      check (DB.WriteBuffer.units resident.tree ≤ budget) "partial spill exceeded its memory allowance"
      check (resident.weight == DB.WriteBuffer.units resident.tree) "spill returned a stale cached size"
      for n in [:40] do
        let key := DB.bits s!"split-{n}".toUTF8
        let expected := DB.Radix.lookup (fun _ _ => none) tree key
        check ((← db.session.writer.reader.treeEntry resident.tree key) == expected)
          "partial spill changed a present or absent lookup"
      let root ← db.session.writer.persist resident.tree
      for (address, anchor) in ← calls.get do
        check ((← db.session.writer.reader.nodeAt root anchor) == some address)
          "partial spill lost its physical routing anchor"
      if budget == 64 then
        check (!(← calls.get).isEmpty && DB.WriteBuffer.units resident.tree > 0)
          "overflow failed to retain routing ancestors"
      if budget == 32768 then
        check (← calls.get).isEmpty "fitting overlay was needlessly spilled"
  IO.println "PASS partial spill: four budgets, exact positive/negative lookups, retained ancestors and physical anchors"

def appendBoundary (path : System.FilePath) : IO Unit := do
  FileSystem.atomicBytes path "stable".toUTF8
  let handle ← FileSystem.openAppend path.toString
  FileSystem.appendAt handle 6 "later".toUTF8
  rejects (FileSystem.appendAt handle 6 "overwrite".toUTF8) "stale append offset overwrote existing bytes"
  rejects (FileSystem.truncateAppend handle 6 4) "stale EOF permitted truncation"
  rejects (FileSystem.truncateAppend handle 11 12) "tail recovery extended the file"
  FileSystem.truncateAppend handle 11 6
  check ((← FileSystem.boundedBytes path 32) == "stable".toUTF8) "tail recovery changed the retained prefix"
  FileSystem.appendAt handle 6 "later".toUTF8
  FileSystem.syncAppend handle
  FileSystem.closeAppend handle
  rejects (FileSystem.appendAt handle 11 "closed".toUTF8) "closed append descriptor remained writable"
  rejects (FileSystem.truncateAppend handle 11 6) "closed append descriptor permitted truncation"
  FileSystem.closeAppend handle
  check ((← FileSystem.boundedBytes path 32) == "stablelater".toUTF8) "append boundary changed old bytes"
  IO.println "PASS OS append/recovery boundary: expected EOF, no extension, preserved prefix and closed descriptor"

def scanAll (reader : DB.Segment.Reader) (cursor : DB.Segment.ScanCursor)
    (budget : Nat) : IO (Array DB.Segment.Address) := do
  let mut cursor := cursor
  let mut result := #[]
  for _ in [:4096] do
    let before := cursor
    let page ← reader.scan cursor budget
    check (page.records.size ≤ budget) "physical scan exceeded its page budget"
    check (page.cursor.limit == before.limit && page.cursor.segment == before.segment)
      "physical scan changed its captured extent"
    unless before.complete do check (page.cursor.next > before.next) "physical scan failed to advance"
    result := result ++ page.records
    if page.cursor.complete then return result
    -- No open handle or in-memory corpus is necessary to resume a cursor.
    cursor ← IO.ofExcept (fromJson? (toJson page.cursor))
  throw (IO.userError "small framed fixture did not terminate")

def framing (path : System.FilePath) : IO Unit := do
  let addresses ← DB.Database.withOpen path fun db => do
    let mut addresses := #[]
    for n in [300:303] do
      let ref ← db.objects.store.put (value n)
      db.checkpoint s!"frame-{n}" ref
      let some address := (← db.session.writer.manifest.get).root |
        throw (IO.userError "missing framed routing root")
      addresses := addresses.push address
    pure addresses
  let manifest ← DB.Segment.readManifest path
  let some tail := manifest.tail | throw (IO.userError "missing framed tail")
  let reader ← DB.Segment.Reader.create path
  let start := DB.Segment.ScanCursor.start tail
  let singles ← scanAll reader start 1
  check (singles == (← scanAll (← DB.Segment.Reader.create path) start 17))
    "framed scan depends on pagination"
  for address in addresses do
    check (singles.contains address) "framed scan omitted a stored object"
  let first ← reader.scan start 1
  let restored : DB.Segment.ScanCursor ← IO.ofExcept (fromJson? (toJson first.cursor))
  let rest ← scanAll (← DB.Segment.Reader.create path) restored 3
  check (first.records ++ rest == singles) "resumed scan differs from uninterrupted scan"
  DB.Database.withOpen path fun db => do
    let _ ← db.objects.store.put (value 304)
    check ((← scanAll reader start 2) == singles) "captured extent included subsequent appends"
  rejects (reader.scan start 0) "zero scan budget was accepted"
  rejects (reader.scan start 257) "oversized scan budget was accepted"
  rejects (reader.scan {start with next := start.limit + 1} 1) "backward scan extent was accepted"
  rejects (scanAll reader {start with limit := start.limit - 1} 1)
    "incomplete committed payload became normal end of scan"
  rejects (reader.scan {start with limit := start.next + 1} 1)
    "incomplete committed header became normal end of scan"
  let segment := DB.Segment.segmentPath path tail.segment
  let original ← FileSystem.boundedBytes segment 262144
  let some initial := first.records[0]? | throw (IO.userError "framed fixture has no initial record")
  for offset in [start.next, start.next + 4, initial.offset] do
    IO.FS.writeBinFile segment (original.set! offset 255)
    try
      rejects ((← DB.Segment.Reader.create path).scan start 1)
        "corrupt physical frame was accepted by the streaming scanner"
    finally IO.FS.writeBinFile segment original
  IO.println s!"PASS physical framing: {singles.size} records, bounded/resumed scans, immutable extent and corruption rejection"

def recoverTail (path : System.FilePath) : IO Unit := do
  DB.Database.withOpen path fun db => do
    db.checkpoint "committed" (← db.objects.store.put (value 310))
  let manifest ← DB.Segment.readManifest path
  let some tail := manifest.tail | throw (IO.userError "missing recovery tail")
  let segment := DB.Segment.segmentPath path tail.segment
  let original ← FileSystem.boundedBytes segment 262144
  let payload := (value 311).encode
  let abandoned := (DB.Segment.Frame.mk payload.size (DB.Segment.digest payload)).encode ++ payload
  DB.ReadView.withOpen path fun old => do
    -- Interrupt at magic, length, digest, header/payload boundary and within
    -- the payload. None is a committed record; no content guessing is used.
    for cut in [1, 4, 11, 75, 76, 77, abandoned.size - 1, abandoned.size] do
      let handle ← FileSystem.openAppend segment.toString
      FileSystem.appendAt handle tail.bytes.toUInt64 (abandoned.extract 0 cut)
      FileSystem.syncAppend handle
      FileSystem.closeAppend handle
      DB.Packed.withSession path fun session => do
        check ((← FileSystem.boundedBytes segment 262144) == original)
          "recovery did not remove exactly the unpublished tail"
        check ((← DB.Segment.readManifest path) == manifest) "tail recovery changed a committed root"
        check ((← session.writer.root "progress:committed") == some (value 310).reference) "tail recovery lost a checkpoint"
        check (!(← session.contains (value 311).reference)) "tail recovery indexed abandoned bytes"
        let _ ← old.store.get (value 310).reference
        let _ ← scanAll session.writer.reader (DB.Segment.ScanCursor.start tail) 1
        pure ()
  -- Truncation inside the committed range is corruption, not recoverable tail.
  IO.FS.writeBinFile segment (original.extract 0 (original.size - 1))
  rejects (DB.Database.withOpen path (fun _ => pure ())) "committed truncation was silently repaired"
  IO.FS.writeBinFile segment original
  DB.Database.withOpen path fun db => do
    db.checkpoint "next" (← db.objects.store.put (value 312))
  IO.println "PASS unpublished tail recovery at eight boundaries: exact prefix, live reader and checkpoint preserved"

def routes (path : System.FilePath) : IO Unit := do
  DB.Database.withOpen path fun db => do
    let first ← db.snapshot
    let mut tx := DB.Transaction.begin first
    for n in [:32] do
      let ref ← db.objects.store.put (value n)
      tx ← tx.set s!"key-{n}" (some ref)
    let saved ← tx.commit
    let same ← DB.Segment.readManifest path
    let _ ← db.objects.store.put (value 0)
    check ((← DB.Segment.readManifest path) == same) "duplicate immutable put rewrote the manifest"
    let _ ← db.session.stage fun stage => stage.store.put (value 0)
    check ((← DB.Segment.readManifest path) == same) "duplicate-only batch rewrote the manifest"
    DB.ReadView.withOpen path fun old => do
      let started ← IO.monoMsNow
      rejects (DB.Database.withOpen path (fun _ => pure ())) "second writer was admitted"
      check ((← IO.monoMsNow) - started < 1000) "writer ownership waited"
      DB.Database.withOpen (path / "independent") fun other => do
        let _ ← other.objects.store.put (.data "other chat".toUTF8)
        pure ()
      let mut next := DB.Transaction.begin saved
      for n in [:32] do
        if n % 3 == 0 then next ← next.set s!"key-{n}" none
        else if n % 3 == 1 then next ← next.set s!"key-{n}" (some (← db.objects.store.put (value (n + 32))))
      let current ← next.commit
      rejects tx.commit "stale logical transaction overwrote the new head"
      for n in [:32] do
        check ((← old.get s!"key-{n}") == some (value n).reference) "old reader changed during publication"
        let _ ← old.store.get (value n).reference
        let expected := if n % 3 == 0 then none else some (value (if n % 3 == 1 then n + 32 else n)).reference
        check ((← current.get s!"key-{n}") == expected) "physical index differs from reference map"
      check ((← old.get "absent").isNone) "missing key became present"
      let _ ← db.objects.store.put (value 99)
      rejects (old.store.get (value 99).reference) "old read snapshot observed an unpublished-to-it object"
    check (!(← (path / "foreign-store.bin").pathExists))
      "indexed route created an unrelated database file"
    let manifest ← db.session.writer.manifest.get
    let mut audit := DB.Segment.Audit.start manifest
    while !audit.todo.isEmpty do
      audit ← db.session.writer.reader.audit manifest audit 7
    check (audit.roots == manifest.roots && audit.objects == 0)
      "paged physical audit lost roots or retained migrated object bodies"
    let backup := path / "backup"
    DB.Archive.backup (← db.snapshot) backup
    DB.ReadView.withOpen backup fun copy => do
      check (copy.head == (← db.head)) "backup changed logical identity or root"
      for n in [:32] do
        check ((← copy.get s!"key-{n}") == (← (← db.snapshot).get s!"key-{n}")) "backup changed an indexed row"
  DB.ReadView.withOpen path fun reopened => do
    check ((← reopened.get "key-1") == some (value 33).reference) "reopen lost committed root"
  IO.println "PASS custom physical index: reference map, immutable readers, non-waiting writer isolation, reopen and backup"

def staging (path : System.FilePath) : IO Unit := do
  DB.Database.withOpen path fun db => do
    let before ← db.head
    let (ref, escaped) ← db.session.stage fun stage => do
      let ref ← stage.store.put (value 200)
      rejects (db.checkpoint "alias" ref) "original session published inside staging"
      rejects (db.objects.store.put (value 201)) "original writer alias wrote inside staging"
      rejects (db.session.stage (fun _ => pure ())) "nested staging succeeded"
      DB.ReadView.withOpen path fun reader => do
        check (reader.head == before) "staging exposed a new head"
        rejects (reader.store.get ref) "staging exposed an uncommitted object"
      pure (ref, stage.store)
    rejects (escaped.get ref) "escaped staging capability is still live"
    db.checkpoint "resume" ref
    rejects (db.session.stage fun stage => do
      let _ ← stage.store.put (value 202)
      throw (IO.userError "rollback") : IO Unit) "failing stage succeeded"
    check (!(← db.session.contains (value 202).reference)) "failed stage became indexed"
    rejects (db.session.stage fun stage => do
      let _ ← stage.store.put (value 203)
      rejects (stage.store.put (.record "bad" [⟨"invalid", 0, 0⟩])) "invalid dependency succeeded"
      pure ()) "caught write failure did not poison stage"
    check (!(← db.session.contains (value 203).reference)) "poisoned stage became indexed"
    let unchanged ← DB.Segment.readManifest path
    let _ ← db.objects.store.put (value 200)
    check ((← DB.Segment.readManifest path) == unchanged)
      "duplicate after rollback published abandoned append bytes"
    check ((← db.head) == before) "rollback changed published graph"
  DB.Database.withOpen path fun db => do
    check ((← db.progress "resume") == some (value 200).reference) "durable checkpoint disappeared"
    let _ ← db.objects.store.get (value 200).reference
    db.retireProgress "resume"
    check ((← db.progress "resume").isNone) "retired checkpoint resurrected"
  IO.println "PASS custom staging: publication fence, rollback, poisoned/escaped capabilities and checkpoint recovery"

def interrupted (path : System.FilePath) : IO Unit := do
  DB.Database.withOpen path fun db => do
    db.checkpoint "previous" (← db.objects.store.put (value 240))
  let before ← DB.Segment.readManifest path
  let some tail := before.tail | throw (IO.userError "missing crash tail")
  let marker := path / "ready"
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString
    args := #["crash-stage", path.toString, marker.toString]
    stdout := .inherit
    stderr := .inherit }
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:200] do
      if ← marker.pathExists then ready := true; break
      IO.sleep 10
    check ready "child never reached staged append boundary"
    let killed ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (killed.exitCode == 0) "could not SIGKILL owned fixture child"
    let _ ← child.wait
    reaped.set true
    DB.Database.withOpen path fun db => do
      check ((← (DB.Segment.segmentPath path tail.segment).metadata).byteSize.toNat == tail.bytes)
        "process death left unpublished bytes in the reopened tail"
      check ((← db.progress "previous") == some (value 240).reference) "process death lost checkpoint"
      check (!(← db.session.contains (value 241).reference)) "process death published partial stage"
      db.checkpoint "recovered" (← db.objects.store.put (value 242))
      check ((← db.progress "recovered") == some (value 242).reference) "append after crash could not recover"
  finally
    unless ← reaped.get do
      try child.kill catch _ => pure ()
      let _ ← child.wait
      pure ()
  IO.println "PASS real process death: last checkpoint preserved, partial stage invisible, append recovery"

def corrupt (path : System.FilePath) : IO Unit := do
  let address ← DB.Database.withOpen path fun db => do
    let ref ← db.objects.store.put (value 250)
    db.checkpoint "preserved" ref
    let opened ← db.session.opened.get
    let rec find : List DB.ObjectRun.Run → IO DB.RunFile.Address
      | [] => throw (IO.userError "missing object-run fixture address")
      | run :: rest => do
          let reader ← opened.reader run
          match ← opened.lookup run reader run.input.root (DB.ObjectRun.key ref) with
          | some (some _) => pure run.input.root.address
          | _ => find rest
    find (← db.session.catalog.get).runs
  -- Corrupt only the small immutable run page, using a bounded load.
  let segment := DB.RunFile.path (DB.Packed.objectRunDirectory path) address.run
  let bytes ← FileSystem.boundedBytes segment 262144
  let bytes := bytes.set! address.offset 255
  IO.FS.writeBinFile segment bytes
  DB.ReadView.withOpen path fun view =>
    rejects (view.store.get (value 250).reference) "corrupt object was accepted"
  let manifest := DB.Segment.manifestPath path
  IO.FS.writeFile manifest "broken"
  rejects (DB.ReadView.withOpen path (fun _ => pure ())) "corrupt manifest became an empty view"
  rejects (DB.Database.withOpen path (fun _ => pure ())) "corrupt manifest was reinitialized"
  IO.println "PASS corruption fails closed without reinitializing the database"

end SegmentTests

def main (args : List String) : IO UInt32 := do
  match args with
  | ["wire"] => SegmentTests.binaryNodes; pure 0
  | ["measured"] => SegmentTests.measuredEdits; pure 0
  | ["crash-stage", path, marker] =>
    Eggshell.DB.Database.withOpen (.mk path) fun db => do
      db.session.stage fun stage => do
        let _ ← stage.store.put (SegmentTests.value 241)
        IO.FS.writeFile (.mk marker) "ready"
        IO.sleep 60000
    pure 0
  | [] =>
    Eggshell.TestResources.requireFixture 16384 128
    SegmentTests.measuredEdits
    SegmentTests.binaryNodes
    IO.FS.withTempDir fun root => do
      let root ← IO.FS.realPath root
      SegmentTests.appendBoundary (root / "append.bin")
      SegmentTests.framing (root / "framing")
      SegmentTests.recoverTail (root / "recover-tail")
      SegmentTests.routes (root / "routes")
      SegmentTests.partialSpill (root / "partial-spill")
      SegmentTests.staging (root / "staging")
      SegmentTests.interrupted (root / "crash")
      SegmentTests.corrupt (root / "corrupt")
    pure 0
  | _ => throw (IO.userError "invalid segment fixture arguments")

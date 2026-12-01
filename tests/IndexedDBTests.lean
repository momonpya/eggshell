module

public import Eggshell.DB.Store
public import Eggshell.DB.Query
public import Eggshell.DB.MemoryIndex
public import Eggshell.DB.Saturation
public import Eggshell.DB.UnionRules
public import Eggshell.DB.StoredMeaning
public import Eggshell.DB.KeyCodec
public import tests.ResourceGuard
public import tests.IndexedSaturationTests
public import tests.IndexedTextTests
public import tests.IndexedDemandTests
public import tests.RadixPageTests
public meta import Lean

@[expose] public section
open Lean Eggshell Eggshell.Storage

run_meta do
  for name in #[``DB.Radix.update_lookup, ``DB.Radix.prune_lookup,
      ``DB.OrderedKey.encode_less, ``DB.OrderedKey.encode_injective, ``DB.OrderedKey.encode_length,
      ``DB.OrderedTable.edit_exact, ``DB.Page.fanout, ``DB.publishable_exact,
      ``DB.lookup_nodes_bounded, ``DB.lookup_stem_bits_bounded,
      ``DB.Query.run_valid, ``DB.Query.reuse_exact, ``DB.Query.validate_sound,
      ``DB.Query.new_match_invalidates, ``DB.Query.runM_identity,
      ``DB.Query.run_map, ``DB.IndexedContext.select_exact,
      ``DB.IndexedContext.occurrences_bounded,
      ``DB.MemoryIndex.Position.within_body, ``DB.Rows.advance_exact,
      ``DB.Delta.round_exact, ``DB.Delta.saturate_closed, ``DB.Delta.Round.unique,
      ``DB.Delta.Round.decreases, ``DB.Delta.resumed_equals_fresh,
      ``DB.UnionRules.round_sound, ``DB.UnionRules.saturation_preserves_exact,
      ``DB.StoredMeaning.Bytes.unique, ``DB.StoredMeaning.ValueAt.unique,
      ``DB.StoredMeaning.RefsAt.unique, ``DB.StoredMeaning.reference_preserves_exact,
      ``DB.bits_injective, ``DB.stemBits_roundtrip,
      ``DB.Saturation.rule_roundtrip, ``DB.TokenRanges.summary_exact,
      ``DB.TokenRanges.canonical_range, ``DB.TextIndex.Scanner.step_bound,
      ``DB.Windows.push_exact, ``DB.Windows.emit_exact, ``DB.Windows.window_bound,
      ``DB.SurfaceLayout.place_length, ``DB.SurfaceLayout.place_source, ``DB.SurfaceLayout.advance_window,
      ``DB.SurfaceLayout.link_roundtrip, ``DB.SurfaceLayout.occurrence_order,
      ``DB.SurfaceLayout.link_step_exact, ``DB.SurfaceLayout.link_dependencies,
      ``DB.SurfaceLayout.link_height_decreases, ``DB.SurfaceLayout.AnchorPage.advance_exact,
      ``DB.Wire.unhex_exact, ``DB.Wire.hex_exact,
      ``DB.Counters.insertCount_exact, ``DB.Counters.frequency_exact, ``DB.Counters.observe_exact,
      ``DB.MemoryIndex.source_frame_roundtrip, ``DB.MemoryIndex.document_frame_roundtrip] do
    let dependencies ← Lean.collectAxioms name
    for dependency in dependencies do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

def requireDB (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def rejectedDB (action : IO α) : IO Bool := do
  try let _ ← action; pure false catch _ => pure true

def main : IO UInt32 := do
  TestResources.requireFixture 65536 256
  RadixPageTests.codec
  let directory ← IO.FS.createTempDir
  let directory ← IO.FS.realPath directory
  try
    let result : UInt32 ← DB.Database.withOpen (directory / "memory.db") fun db => do
      let _ ← db.create
      let initial ← db.snapshot
      let store := db.objects.store
      RadixPageTests.storage store
      let first ← DB.putBytes store "first".toUTF8
      let second ← DB.putBytes store "second".toUTF8
      let body ← DB.putBytes store (String.ofList (List.replicate 32000 'z')).toUTF8
      let mut tx := DB.Transaction.begin initial
      let keys := ["", "a", "ab", "abc", "abd", "b", "ba", "時計", "時刻", "a\u0000b",
        "source:/product/v1/clock.c", "source:/product/v2/clock.c"] ++
        (List.range 48).map (fun n => s!"postings/term-{n}/owner-{n % 7}")
      for key in keys do
        tx ← tx.set key (some first)
        -- Check the edited path now; the complete key set is checked after
        -- publication through fresh immutable snapshot reads below.
        requireDB ((← tx.get key) == some first) s!"insert lost {key}"
      tx ← tx.set "payload" (some body)
      let saved ← tx.commit
      requireDB (saved.head.generation == 1) "batch exposed more than one generation"
      for key in keys do
        let visited ← IO.mkRef 0
        let result ← DB.lookup store saved.head.root (DB.bits key.toUTF8)
          (fun _ => visited.modify (· + 1))
        requireDB (result.value == some first)
          s!"cold lookup lost {key}"
        requireDB (result.nodes == (← visited.get) && result.nodes ≤ key.utf8ByteSize * 8 + 1 &&
          result.keyBits ≤ key.utf8ByteSize * 8) "certified costs differ from executed lookup"
        requireDB ((← initial.get key).isNone) "new commit mutated an old snapshot"
      for key in ["ac", "abcd", "clock", "時", "postings/absent", "a\u0000"] do
        requireDB ((← saved.get key).isNone) s!"absent lookup produced {key}"
      -- A separate cold reader can open while the chat's writer is held.
      -- A second writer is intentionally excluded by the production guard.
      DB.ReadView.withOpen db.directory fun reader => do
        requireDB ((← reader.get "payload") == some body) "cold reader lost payload reference"
        IO.println "PASS custom DB: shared prefixes, binary/Unicode keys, cold lookup and immutable snapshots"

        let mut replacement := DB.Transaction.begin saved
        replacement ← replacement.set "ab" (some second)
        replacement ← replacement.set "abc" none
        let changed ← replacement.commit
        requireDB ((← changed.get "ab") == some second && (← changed.get "abc").isNone &&
          (← changed.get "abd") == some first && (← saved.get "abc") == some first)
          "replacement/deletion changed another key or an old generation"
        requireDB (← rejectedDB ((← (DB.Transaction.begin saved).set "stale" (some first)).commit))
          "stale writer overwrote a newer generation"
        let noOp ← ((DB.Transaction.begin changed).set "ab" (some second))
        requireDB ((← noOp.commit).head.generation == changed.head.generation) "replay published a new generation"
        IO.println "PASS custom DB: exact replacement/deletion, stale-writer rejection and idempotent replay"

        let pending ← (DB.Transaction.begin changed).set "atomic-a" (some first)
        let pending ← pending.set "atomic-b" (some second)
        requireDB (← rejectedDB (pending.commit fun stage =>
          if stage == .ready then throw (IO.userError "injected before publication") else pure ()))
          "publication fault injection did not run"
        let beforePublish ← db.snapshot
        requireDB ((← beforePublish.get "atomic-a").isNone && (← beforePublish.get "atomic-b").isNone)
          "unpublished transaction leaked a partial update"
        requireDB (← rejectedDB (pending.commit fun stage =>
          if stage == .published then throw (IO.userError "injected after publication") else pure ()))
          "post-publication fault injection did not run"
        let published ← db.snapshot
        requireDB ((← published.get "atomic-a") == some first && (← published.get "atomic-b") == some second)
          "post-publication error lost a complete committed generation"
        IO.println "PASS custom DB: failures on both sides of atomic root publication"

        let longKey := "long/" ++ String.ofList (List.replicate 1024 'k')
        let withLong ← (← (DB.Transaction.begin published).set longKey (some body)).commit
        let shorter ← (← (DB.Transaction.begin withLong).set "long/" (some second)).commit
        requireDB ((← shorter.get longKey) == some body && (← shorter.get "long/") == some second)
          "splitting a long immutable stem lost its suffix or value"
        let touched ← IO.mkRef ([] : List String)
        let tracked : ObjectStore := { store with get := fun ref => do
          touched.modify (ref.id :: ·)
          store.get ref }
        requireDB ((← DB.get tracked shorter.head.root (DB.bits "payload".toUTF8)) == some body)
          "indexed payload lookup failed"
        requireDB (!(← touched.get).contains body.id) "index lookup opened its large payload"
        IO.println "PASS custom DB: long-stem splitting and lookup without reading payload bodies"

        let plan : DB.Query.Plan String Nat Nat := .read "postings/clock" fun hit =>
          .read "population" fun population => .done (hit.getD 0 + population.getD 0)
        let old := fun key => if key == "population" then some 3 else none
        let result := DB.Query.run old plan
        let unrelated := fun key => if key == "unrelated" then some 99 else old key
        let newMatch := fun key => if key == "postings/clock" then some 4 else old key
        let newCount := fun key => if key == "population" then some 4 else old key
        requireDB (DB.Query.validate unrelated result.reads &&
          !DB.Query.validate newMatch result.reads && !DB.Query.validate newCount result.reads)
          "dependency validation missed negative or aggregate dependencies"
        IO.println "PASS query dependencies: unrelated edits reused; new matches and statistics invalidate"

        DB.Database.withOpen (directory / "search.db") fun index => do
          let _ ← index.create
          let empty ← index.snapshot
          let objects := index.objects.store
          let clockTerm ← DB.putBytes objects "clock".toUTF8
          let eastTerm ← DB.putBytes objects "東".toUTF8
          let source : DB.MemoryIndex.Source := ⟨"product", "/source/v1/clock.c", some "rev-a"⟩
          let alternate : DB.MemoryIndex.Source := {source with location := "/source/v2/clock.c"}
          let sourceRef ← DB.MemoryIndex.prepareSource objects source
          let alternateRef ← DB.MemoryIndex.prepareSource objects alternate
          let sourceTarget ← DB.MemoryIndex.prepareTarget objects source.space source.location
          let document : DB.MemoryIndex.Document := {
            source, work := ← DB.putBytes objects "inspect clock".toUTF8,
            body := ← DB.putBytes objects "clock clock 東京".toUTF8,
            relation := ← objects.put (.record "native outcome owner" []) }
          let demand ← DB.Demand.create (DB.MemoryIndex.nominate sourceRef clockTerm)
          let (demand, absent, reused) ← demand.evaluate empty
          requireDB (!reused && absent.1.isNone) "first demand pretended to reuse an old result"
          let builder ← DB.MemoryIndex.begin (DB.Transaction.begin empty) document
          let owner := builder.owner
          let builder ← builder.observe "clock" ⟨.work, 8, 13⟩
          let builder ← builder.observe "clock" ⟨.body, 0, 5⟩
          let builder ← builder.observe "clock" ⟨.body, 6, 11⟩
          let builder ← builder.observe "東" ⟨.body, 12, 15⟩
          requireDB ((← (← index.snapshot).count DB.MemoryIndex.populationKey) == 0)
            "partially indexed document became visible"
          requireDB (← rejectedDB (builder.observe "bad" ⟨.body, 10, 100⟩))
            "out-of-range evidence entered index"
          let committed ← (← builder.finish).commit
          requireDB ((← committed.count DB.MemoryIndex.populationKey) == 1 &&
            (← committed.count (DB.MemoryIndex.frequencyKey clockTerm)) == 1)
            "repeated positions inflated owner population or document frequency"
          let (demand, hit, reused) ← demand.evaluate committed
          requireDB (!reused && hit.1.isSome) "negative read hid a new matching document"
          let (_, sameHit, reused) ← demand.evaluate committed
          requireDB (reused && sameHit == hit) "unchanged indexed demand was recomputed"
          let cursor ← committed.tableCursor (DB.MemoryIndex.postingTable sourceRef clockTerm)
          let posting ← DB.rows objects cursor 1
          requireDB (posting.values == #[owner]) "posting did not point to the owning relation"
          let positionCursor ← committed.tableCursor (DB.MemoryIndex.positionsTable owner.id eastTerm)
          let positions ← DB.rows objects positionCursor 1
          requireDB (positions.values.size == 1) "UTF-8 source position was lost"
          let some positionRef := positions.values[0]? | throw (IO.userError "missing evidence position")
          let position ← DB.MemoryIndex.readPosition objects positionRef
          requireDB ((← DB.MemoryIndex.evidence objects document position) == "東".toUTF8)
            "source range did not reproduce the original evidence bytes"
          let replay ← DB.MemoryIndex.begin (DB.Transaction.begin committed) document
          let replay ← (← replay.finish).commit
          requireDB (replay.head == committed.head) "replaying a complete document changed the index"
          let other ← DB.MemoryIndex.begin (DB.Transaction.begin committed) { document with source := alternate }
          let otherOwner := other.owner
          let other ← other.observe "clock" ⟨.body, 0, 5⟩
          let updated ← (← other.finish).commit
          requireDB (otherOwner != owner &&
            (← updated.count (DB.MemoryIndex.frequencyKey clockTerm)) == 2)
            "equal body bytes merged different source identities"
          let (demand, _, reused) ← demand.evaluate updated
          requireDB (!reused) "global frequency or population change left a score cache valid"
          let unrelated ← (← (DB.Transaction.begin updated).set "unrelated" (some document.body)).commit
          let (_, _, reused) ← demand.evaluate unrelated
          requireDB reused "unrelated database changes invalidated a demanded result"
          let versionDemand ← DB.Demand.create (DB.MemoryIndex.currentSource sourceTarget)
          let (versionDemand, version, _) ← versionDemand.evaluate unrelated
          requireDB version.isNone "historical ingestion silently chose a current version"
          let bound ← (← DB.MemoryIndex.bindSource (DB.Transaction.begin unrelated) source).commit
          let (versionDemand, version, reused) ← versionDemand.evaluate bound
          requireDB (!reused && version.isSome) "new source binding was not observed"
          let rebound ← (← DB.MemoryIndex.bindSource (DB.Transaction.begin bound)
            {source with version := some "rev-b"}).commit
          let (_, newVersion, reused) ← versionDemand.evaluate rebound
          requireDB (!reused && newVersion != version) "source version update reused an old binding"
          let removed ← (← DB.MemoryIndex.retract (DB.Transaction.begin rebound) owner).commit
          requireDB ((← removed.count DB.MemoryIndex.populationKey) == 1 &&
            (← removed.count (DB.MemoryIndex.frequencyKey clockTerm)) == 1 &&
            (← removed.count (DB.MemoryIndex.frequencyKey eastTerm)) == 0 &&
            (← DB.MemoryIndex.member removed (DB.MemoryIndex.postingTable sourceRef clockTerm) owner).isNone &&
            (← DB.MemoryIndex.member removed (DB.MemoryIndex.postingTable alternateRef clockTerm) otherOwner) == some otherOwner)
            "retraction lost an unrelated source or kept a stale statistic/posting"
          let removedAgain ← (← DB.MemoryIndex.retract (DB.Transaction.begin removed) owner).commit
          requireDB (removedAgain.head == removed.head &&
            (← DB.MemoryIndex.member committed (DB.MemoryIndex.postingTable sourceRef clockTerm) owner) == some owner)
            "repeated retraction mutated counts or historical snapshot"
          requireDB (← rejectedDB (DB.MemoryIndex.begin (DB.Transaction.begin removed) document))
            "late observation replay resurrected a retracted owner"
          let workDemand ← DB.Demand.create (DB.MemoryIndex.nominateWork sourceRef eastTerm)
          let (_, resultOnly, _) ← workDemand.evaluate committed
          requireDB resultOnly.1.isNone "result-only term nominated a native Work owner"
          let longSource : DB.MemoryIndex.Source := {
            source with
            location := "https://example.test/" ++ String.ofList (List.replicate 8192 'p') }
          let longSourceRef ← DB.MemoryIndex.prepareSource objects longSource
          requireDB ((← DB.MemoryIndex.readSource objects longSourceRef) == longSource)
            "large source URI was truncated by a metadata page limit"
          let longDocument := {document with source := longSource}
          let longSaved ← (← DB.TextIndex.ingest (DB.Transaction.begin removed) longDocument).commit
          let longOwner := (← DB.MemoryIndex.begin (DB.Transaction.begin longSaved) longDocument).owner
          requireDB ((← DB.MemoryIndex.member longSaved (DB.MemoryIndex.postingTable longSourceRef clockTerm)
            longOwner) == some longOwner) "long source URI did not produce a searchable indexed document"
          IO.println "PASS memory index: atomic postings/positions/statistics, source separation and demanded reuse"

          IndexedSaturationTests.run directory
          IndexedTextTests.run directory
          IndexedDemandTests.run directory
          pure 0
    -- Actual writer reopen happens after the previous operation is closed.
    DB.Database.withOpen (directory / "memory.db") fun reopened => do
      let some body ← (← reopened.snapshot).get "payload" |
        throw (IO.userError "reopened writer lost its payload")
      requireDB ((← DB.readRange reopened.objects.store body 0 body.bytes) ==
        (String.ofList (List.replicate 32000 'z')).toUTF8)
        "writer reopen changed the committed source bytes"
      IO.println "PASS closed-writer reopen: committed index and complete payload remain readable"
    pure result
  finally IO.FS.removeDirAll directory

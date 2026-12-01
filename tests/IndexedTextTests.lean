module

public import Eggshell.DB.TextIndex
public import Eggshell.DB.IndexProgress
public import Eggshell.DB.IndexedContext
public import Eggshell.UnitStream
public import tests.IndexMeaning

public section
namespace IndexedTextTests
open Eggshell Eggshell.Storage

private def requireText (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def inlineAnchors (directory : System.FilePath) : IO Unit := do
  let bytes := (List.range 256).map UInt8.ofNat
  requireText ((← IO.ofExcept (DB.Wire.fromHex (DB.Wire.hex bytes))) == bytes)
    "hex metadata changed an octet"
  for invalid in ["0", "aaG0", "FF", "é0"] do
    requireText (!(DB.Wire.fromHex invalid).isOk) "noncanonical hex metadata accepted"
  let continuation := (Object.data "next".toUTF8).reference
  for anchor in ([⟨0, 1, 0, 7, 0, 7⟩,
      ⟨2^100, 2^100+3, 2^120, 2^120+64, 2^110, 2^110+32⟩] :
      List DB.SurfaceLayout.Anchor) do
    for next in [none, some continuation] do
      let link : DB.SurfaceLayout.Link := ⟨anchor, next, []⟩
      let decoded ← IO.ofExcept (DB.SurfaceLayout.Link.decode link.encode)
      requireText (decoded == link) "inline anchor changed coordinates or continuation"
      let physical ← IO.ofExcept (Object.decode link.encode.encode)
      requireText ((← IO.ofExcept (DB.SurfaceLayout.Link.decode physical)) == link)
        "physical object envelope changed inline coordinates"
      let .record metadata dependencies := link.encode | throw (IO.userError "missing inline record")
      for malformed in [Object.record (metadata ++ "00") dependencies,
          .record (metadata.dropEnd 1).toString dependencies,
          .record metadata [continuation, continuation],
          .record "eggshell.anchor.last.v1" dependencies] do
        requireText (!(DB.SurfaceLayout.Link.decode malformed).isOk)
          "malformed or obsolete anchor link accepted"
  for invalid in ([⟨2, 2, 0, 1, 0, 1⟩, ⟨0, 4, 0, 1, 0, 1⟩,
      ⟨0, 1, 8, 8, 8, 8⟩] : List DB.SurfaceLayout.Anchor) do
    requireText (!(DB.SurfaceLayout.Link.decode (DB.SurfaceLayout.Link.encode ⟨invalid, none, []⟩)).isOk)
      "invalid inline coordinates accepted"
  let legacy : DB.Head := {format := "eggshell.db.v2", identity := "old", generation := 0, root := none}
  requireText (!(DB.Head.decode legacy.encode).isOk) "old logical schema was opened as the inline layout"
  let owner := (Object.data "owner".toUTF8).reference
  let surface := (Object.data "surface".toUTF8).reference
  let table := DB.MemoryIndex.anchorsTable owner .body surface
  let anchors : List DB.SurfaceLayout.Anchor :=
    [⟨0, 1, 0, 5, 0, 5⟩, ⟨0, 2, 0, 10, 0, 10⟩, ⟨1, 2, 5, 10, 5, 10⟩,
     ⟨0, 3, 0, 15, 0, 15⟩, ⟨1, 3, 5, 15, 5, 15⟩, ⟨2, 3, 10, 15, 10, 15⟩]
  let expected := [1, 2, 3].flatMap fun width =>
    (anchors.filter fun anchor => anchor.last - anchor.first == width).reverse
  DB.Database.withOpen (directory / "inline.db") fun db => do
    let mut tx := DB.Transaction.begin (← db.snapshot)
    for anchor in anchors do tx ← DB.SurfaceLayout.appendAnchor tx table anchor
    let saved ← tx.commit
    let before ← DB.SurfaceLayout.anchorCursor saved owner .body surface
    let updated ← (← DB.SurfaceLayout.appendAnchor (DB.Transaction.begin saved) table
      ⟨3, 4, 15, 20, 15, 20⟩).commit
    let reads ← IO.mkRef 0
    let store := db.objects.store
    let counted : ObjectStore := {store with get := fun ref => do
      reads.modify (· + 1)
      store.get ref }
    for budget in [1, 2, 5] do
      reads.set 0
      let mut cursor := before
      let mut actual : Array DB.SurfaceLayout.Anchor := #[]
      while !cursor.isEmpty do
        let page ← DB.SurfaceLayout.readAnchors counted cursor budget
        actual := actual ++ page.anchors
        cursor := page.next
      requireText (actual.toList == expected && 0 < (← reads.get) && (← reads.get) ≤ anchors.length)
        "page continuation lost anchor ordering, changed the old snapshot, or reread occurrence blocks"
    let page ← DB.SurfaceLayout.readAnchors store
      (← DB.SurfaceLayout.anchorCursor updated owner .body surface) 1
    requireText (page.anchors.toList == [⟨3, 4, 15, 20, 15, 20⟩])
      "updated occurrence head did not advance"
  DB.Database.withOpen (directory / "inline.db") fun db => do
    let saved ← db.snapshot
    let mut cursor ← DB.SurfaceLayout.anchorCursor saved owner .body surface
    let mut count := 0
    while !cursor.isEmpty do
      let page ← DB.SurfaceLayout.readAnchors db.objects.store cursor 2
      count := count + page.anchors.size
      cursor := page.next
    requireText (count == anchors.length + 1) "reopening lost a continuation dependency"
  IO.println "PASS inline anchors: checked physical roundtrip, corruption/schema rejection, one read per occurrence, exact paged order, snapshot isolation and reopen"

/-- Mixed tables/widths cross both a write-block and a read-quota boundary.
The oracle is the former per-occurrence prepend fold, not the new writer. -/
def anchorBlocks (directory : System.FilePath) : IO Unit := do
  let owner := (Object.data "block-owner".toUTF8).reference
  let surfaces := ["left", "right"].map fun text => (Object.data text.toUTF8).reference
  let events := (List.range 255).map fun n =>
    let surface := surfaces[n % 2]?.getD (Object.data "left".toUTF8).reference
    let anchor : DB.SurfaceLayout.Anchor :=
      ⟨n, n + 1 + n % 3, n * 10, n * 10 + 7, n * 11, n * 11 + 8⟩
    (DB.MemoryIndex.anchorsTable owner .body surface, anchor)
  let readAll := fun (store : ObjectStore) (cursor : DB.SurfaceLayout.AnchorCursor) budget => do
    let mut cursor := cursor
    let mut found := []
    while !cursor.isEmpty do
      let page ← DB.SurfaceLayout.readAnchors store cursor budget
      found := found ++ page.anchors.toList
      cursor := page.next
    pure found
  DB.Database.withOpen (directory / "blocks.db") fun db => do
    let mut tx := DB.Transaction.begin (← db.snapshot)
    tx ← DB.SurfaceLayout.appendAnchors tx events
    let saved ← tx.commit
    for surface in surfaces do
      let table := DB.MemoryIndex.anchorsTable owner .body surface
      let expected := [1, 2, 3].flatMap fun width =>
        events.foldl (fun earlier (name, anchor) =>
          if name == table && anchor.last - anchor.first == width then anchor :: earlier else earlier) []
      for budget in [1, 2, 7, 32, 64] do
        let cursor ← DB.SurfaceLayout.anchorCursor saved owner .body surface
        requireText ((← readAll db.objects.store cursor budget) == expected)
          "coordinate block changed table/width order or lost an occurrence across a quota boundary"
      let root ← saved.tableRoot DB.MemoryIndex.anchorHeadsTable
      let some head ← DB.SurfaceLayout.storedHead db.objects.store root table 1 |
        throw (IO.userError "missing occurrence block")
      let link ← IO.ofExcept (DB.SurfaceLayout.Link.decode (← db.objects.store.get head))
      requireText (!link.following.isEmpty && link.anchors.length ≤ 32)
        "batch still wrote one object for every repeated occurrence"
      requireText (!(link.step head link.anchors.length []).isOk)
        "out-of-range block cursor skipped data instead of failing"
      requireText (!(DB.SurfaceLayout.Link.decode {link with following := List.replicate 32 link.anchor}.encode).isOk)
        "oversized occurrence block was accepted"
      let newer ← (← DB.SurfaceLayout.appendAnchors (DB.Transaction.begin (← db.snapshot))
        [(table, ⟨100, 101, 1000, 1007, 1100, 1108⟩)]).commit
      requireText (newer.head != saved.head &&
        (← readAll db.objects.store (← DB.SurfaceLayout.anchorCursor saved owner .body surface) 3) == expected)
        "appending a block changed the captured older snapshot"
      let stale ← try
        let _ ← (← DB.SurfaceLayout.appendAnchors (DB.Transaction.begin saved)
          [(table, ⟨101, 102, 1010, 1017, 1111, 1119⟩)]).commit
        pure false
      catch _ => pure true
      requireText stale "stale coordinate block overwrote the current head"
  DB.Database.withOpen (directory / "blocks.db") fun db => do
    let saved ← db.snapshot
    for surface in surfaces do
      let cursor ← DB.SurfaceLayout.anchorCursor saved owner .body surface
      let result ← readAll db.objects.store cursor 5
      let original := (events.filter fun event => event.1 == DB.MemoryIndex.anchorsTable owner .body surface).length
      requireText (result.length == original + 1)
        "reopening a coordinate block lost a continuation"
  IO.println "PASS occurrence blocks: 255 mixed events, >32 occurrences per route, exact prepend oracle, within-block resumes, stale publication, schema bounds and reopen"

def run (directory : System.FilePath) : IO Unit := do
  inlineAnchors directory
  anchorBlocks directory
  DB.Database.withOpen (directory / "text.db") fun db => do
    let _ ← db.create
    let store := db.objects.store
    let text := String.ofList (List.replicate 4095 ' ') ++ "東A....\n./" ++
      String.ofList (List.replicate 8192 'K') ++ "...\nAa_bb/v2.c... 😀\n ... .. ./ ./A... a/b.c\n" ++
      "東...京 東./京 東A...京 東,京 東　京 a; a\tA A東 A 東\n"
    let work := "inspect source bytes"
    let source : DB.MemoryIndex.Source := ⟨"team", "/source/release-a.c", some "revision-1"⟩
    let sourceRef ← DB.MemoryIndex.prepareSource store source
    let document : DB.MemoryIndex.Document := {
      source, work := ← DB.putBytes store work.toUTF8,
      body := ← DB.putBytes store text.toUTF8,
      relation := ← store.put (.record "outcome" []) }
    let snapshot ← db.snapshot
    let tx ← DB.TextIndex.ingest (DB.Transaction.begin snapshot) document
    let first ← (← DB.TextIndex.start (DB.Transaction.begin snapshot) document).advanceDurable
    requireText (first.stage == .body) "resumable index did not finish Work first"
    let split ← first.advanceDurable
    requireText (split.cursor.acquired == 4096 && split.cursor.pending.data.size == 1)
      "resume fixture did not split the first Unicode scalar"
    let progress ← DB.IndexProgress.write split
    requireText ((← db.head) == snapshot.head) "private index progress changed the published snapshot"
    let restored ← DB.IndexProgress.read db progress
    let splitAgain ← restored.advanceDurable 1
    requireText (splitAgain.cursor.acquired == 4097 && splitAgain.cursor.pending.data.size == 2)
      "restored cursor lost unfinished Unicode bytes"
    let secondProgress ← DB.IndexProgress.write splitAgain
    let resumed ← (← DB.IndexProgress.read db secondProgress).run
    let _ ← IndexMeaning.compare store (← resumed.builder.tx.savedRoot) (← tx.savedRoot)
    let saved ← tx.commit
    let stale ← try
      let _ ← DB.IndexProgress.read db secondProgress
      pure false
    catch _ => pure true
    requireText stale "old private index snapshot was accepted over a published update"
    let builder ← DB.MemoryIndex.begin (DB.Transaction.begin saved) document
    let owner := builder.owner
    let expected := LogicalText.build LogicalText.logicalNormalizer text
    let workExpected := LogicalText.build LogicalText.logicalNormalizer work
    for (field, units) in [(DB.MemoryIndex.Field.work, workExpected.units), (.body, expected.units)] do
      for unit in units do
        let term ← DB.putBytes store unit.text.toUTF8
        requireText ((← DB.MemoryIndex.member saved (DB.MemoryIndex.postingTable sourceRef term) owner) == some owner)
          "chunk normalizer omitted a reference token"
        requireText ((← saved.count (DB.MemoryIndex.frequencyKey term)) == 1)
          "chunked/repeated term inflated document frequency"
      let reference := if field == .work then workExpected else expected
      let expectedAnchors := (LogicalText.grams reference).filterMap fun gram => do
        let source ← LogicalText.sourceSpan? reference gram.span
        pure (gram.text, gram.first, gram.last, gram.span.start, gram.span.stop,
          source.start, source.stop)
      let mut surfaceCursor ← saved.tableCursor (DB.MemoryIndex.ownerSurfacesTable owner field)
      let mut actualAnchors : List (String × Nat × Nat × Nat × Nat × Nat × Nat) := []
      while !surfaceCursor.todo.isEmpty do
        let surfacePage ← DB.rows store surfaceCursor
        for surface in surfacePage.values do
          let some surfaceText := String.fromUTF8? (← DB.readRange store surface 0 surface.bytes) |
            throw (IO.userError "invalid normalized surface")
          requireText ((← DB.MemoryIndex.shardedMember saved (DB.MemoryIndex.surfacePostingTable sourceRef field surface) owner) == some owner)
            "surface anchor has no source-qualified posting"
          let mut anchorCursor ← DB.SurfaceLayout.anchorCursor saved owner field surface
          let mut ordered : List (Nat × Nat × Nat × Nat × Nat × Nat) := []
          while !anchorCursor.isEmpty do
            let anchorPage ← DB.SurfaceLayout.readAnchors store anchorCursor 2
            for anchor in anchorPage.anchors do
              actualAnchors := (surfaceText, anchor.first, anchor.last, anchor.logicalStart,
                anchor.logicalStop, anchor.sourceStart, anchor.sourceStop) :: actualAnchors
              ordered := (anchor.first, anchor.last, anchor.logicalStart, anchor.logicalStop,
                anchor.sourceStart, anchor.sourceStop) :: ordered
            anchorCursor := anchorPage.next
          let originalOrder := (LogicalText.grams reference).reverse.filterMap fun gram => do
            if gram.text != surfaceText then none else
            let source ← LogicalText.sourceSpan? reference gram.span
            pure (gram.first, gram.last, gram.span.start, gram.span.stop, source.start, source.stop)
          requireText (ordered.reverse == originalOrder)
            "paged anchor cursor changed native surfaceIndex occurrence order"
        surfaceCursor := surfacePage.next
      requireText (actualAnchors.length == expectedAnchors.length &&
        actualAnchors.all expectedAnchors.contains && expectedAnchors.all actualAnchors.contains)
        "streaming 1-3 unit anchors differ from complete native surface compilation"
    let expectedTerms := ((workExpected.units ++ expected.units).map (·.text)).eraseDups
    let mut cursor ← saved.tableCursor ("owner-terms:" ++ owner.id)
    let mut actualTerms : List String := []
    while !cursor.todo.isEmpty do
      let page ← DB.rows store cursor
      for ref in page.values do
        -- Deliberate full reads belong only to this small reference comparison.
        let bytes ← DB.readRange store ref 0 ref.bytes
        let some term := String.fromUTF8? bytes | throw (IO.userError "invalid indexed term")
        actualTerms := term :: actualTerms
      cursor := page.next
    requireText (actualTerms.length == expectedTerms.length && actualTerms.all expectedTerms.contains)
      "chunk normalizer introduced a term absent from full normalization"
    let query := (LogicalText.logical "東 東 A A absent Aa_bb/v2.c").units
    let weights := (List.range query.length).map (· + 1)
    let terms ← DB.IndexedContext.prepare store query
    let demands ← DB.Query.runM (m := IO) saved.get (DB.IndexedContext.roots owner .body terms)
    let mut sourceObjects : Std.HashSet String := {}
    let mut pending := [document.body, document.work]
    while !pending.isEmpty do
      let ref :: rest := pending | break
      sourceObjects := sourceObjects.insert ref.id
      pending := rest
      if let .branch left right ← store.get ref then pending := left :: right :: pending
    let sourceReads ← IO.mkRef 0
    let guarded : ObjectStore := {store with get := fun ref => do
      if sourceObjects.contains ref.id then sourceReads.modify (· + 1)
      store.get ref }
    let occurrences ← DB.IndexedContext.materialize guarded demands.value
    let actual := ContextIndex.select (fun key => occurrences.getD key []) query weights {}
    let reference := ContextIndex.selectFromText LogicalText.logicalNormalizer query weights text
    requireText (decide (actual = reference) && (← sourceReads.get) == 0)
      "indexed context selection changed native hits or opened an original source body"
    requireText ((ContextIndex.retainedOccurrences occurrences) ≤ query.length)
      "indexed context selection retained more occurrences than the query can consume"
    let replay ← (← DB.TextIndex.ingest (DB.Transaction.begin saved) document).commit
    requireText (replay.head == saved.head) "streaming document replay published another generation"
    let partialLayout ← (DB.Transaction.begin saved).set (DB.MemoryIndex.layoutKey owner .body) none
    let acceptedIncomplete ← try
      let _ ← DB.TextIndex.ingest partialLayout document
      pure true
    catch _ => pure false
    requireText (!acceptedIncomplete && (← db.head) == saved.head)
      "incomplete published layout was silently rebuilt over existing anchor occurrences"
    let invalidBody ← DB.putBytes store (ByteArray.mk #[65, 255])
    let accepted ← try
      let _ ← DB.TextIndex.ingest (DB.Transaction.begin saved) {document with body := invalidBody}
      pure true
    catch _ => pure false
    requireText (!accepted && (← db.head) == saved.head) "invalid UTF-8 published a partial index"
    let anchor ← DB.putBytes store "inspect source".toUTF8
    let demand ← DB.Demand.create (DB.MemoryIndex.nominateSurface sourceRef anchor)
    let (demand, initial, _) ← demand.evaluate saved
    requireText ((← initial.resolve store).isSome) "multi-unit Work anchor failed nomination"
    let removed ← (← DB.MemoryIndex.retract (DB.Transaction.begin saved) owner).commit
    let (_, _, reused) ← demand.evaluate removed
    requireText (!reused && (← DB.MemoryIndex.shardedMember removed (DB.MemoryIndex.surfacePostingTable sourceRef .work anchor) owner).isNone &&
      (← removed.get (DB.MemoryIndex.layoutKey owner .work)).isNone &&
      (← DB.MemoryIndex.shardedMember saved (DB.MemoryIndex.surfacePostingTable sourceRef .work anchor) owner).isSome)
      "retraction retained a derived anchor or changed a historical snapshot"
    IO.println "PASS chunked text index: exact units/ordered anchors/context hits, persisted UTF-8/8 KiB word resume, stale rejection and retraction"

end IndexedTextTests

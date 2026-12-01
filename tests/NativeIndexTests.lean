module

public import Eggshell.IndexedObservation
public import Eggshell.DB.IndexedContext
public import Eggshell.DB.IndexedNomination
public import Eggshell.DB.ShardedChatOrder
public import Eggshell.Matcher
public import Eggshell.ContextIndex
public import Eggshell.Storage.GraphCodec
public import tests.ResourceGuard
public meta import Lean

public section
namespace NativeIndexTests
open Lean Eggshell Eggshell.Plugin Eggshell.Storage

run_meta do
  for name in #[``Storage.GraphCodec.value_frame_decode_sound,
      ``Storage.GraphCodec.reference_frame_decode_sound,
      ``DB.NativeFrame.inspect_sound, ``DB.NativeFrame.inspect_prefix, ``DB.NativeFrame.inspect_reads,
      ``DB.NativeFrame.prefix_meaning, ``DB.NativeFrame.atom_meaning,
      ``DB.NativeWrite.references_meaning, ``DB.NativeWrite.relation_meaning,
      ``DB.NativeWrite.reference_cell_fanout, ``Plugin.IndexedObservation.write_meaning,
      ``DB.OrderedKey.encode_less, ``DB.OrderedKey.encode_length,
      ``DB.OrderedTable.edit_exact, ``DB.Radix.prune_lookup,
      ``DB.ShardedChatOrder.chatKey_injective,
      ``DB.ShardedChatOrder.chat_edit_separates,
      ``DB.ShardedChatOrder.page_bounded,
      ``DB.IndexedNomination.least_member, ``DB.IndexedNomination.least_le,
      ``DB.IndexedNomination.least_is_global_minimum, ``DB.IndexedNomination.dropSelected_exact,
      ``DB.IndexedNomination.page_bounded] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

private def requireNative (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def collectRows (store : ObjectStore) (cursor : DB.Cursor) : IO (List ObjectRef) := do
  let mut todo := cursor
  let mut values : List ObjectRef := []
  while !todo.todo.isEmpty do
    let page ← DB.rows store todo 3 7
    values := values ++ page.values.toList
    todo := page.next
  pure values

/-- These small fixtures include ranks beyond UInt64, sparse insertions,
empty intermediate pages, and deletion of the entire reachable index. -/
def orderedTable (db : DB.Database) : IO Unit := do
  let store := db.objects.store
  let ranks := [0, 1, 2, 3, 6, 7, 8, 14, 15, 16, 30, 31, 32, 62, 63, 64,
    126, 127, 128, 255, 256, 2^32, 2^64, 2^128]
  let mut tx := DB.Transaction.begin (← db.snapshot)
  let mut expected : List ObjectRef := []
  for rank in ranks.reverse do
    let ref ← store.put (.record (toJson ("rank-test", rank)).compress [])
    tx ← DB.OrderedTable.set tx "order-test" rank (some ref)
    expected := ref :: expected
  let saved ← tx.commit
  requireNative ((← collectRows store (← saved.tableCursor "order-test")) == expected)
    "ordered index followed insertion/hash order instead of ordinal order"
  let mut removed := DB.Transaction.begin saved
  for rank in ranks do removed ← DB.OrderedTable.set removed "order-test" rank none
  let deleted ← removed.commit
  requireNative ((← deleted.get (DB.tableKey "order-test")).isNone &&
    (← collectRows store (← saved.tableCursor "order-test")) == expected)
    "deletion left an empty traversal tree or modified a historical snapshot"
  IO.println "PASS ordered postings: sparse ranks beyond UInt64, paged order and empty-root pruning"

def shardedChatOrder (db : DB.Database) : IO Unit := do
  let store := db.objects.store
  let scope := "work-surface:clock"
  let rows : List (String × Nat) := [
    ("b", 2), ("a", 9), ("a", 1), ("ab", 0), ("時計", 2^128)]
  let mut tx := DB.Transaction.begin (← db.snapshot)
  let mut inserted : List (String × Nat × ObjectRef) := []
  for (chat, ordinal) in rows do
    let owner ← store.put (.record (toJson ("chat-order-owner", chat, ordinal)).compress [])
    tx ← DB.ShardedChatOrder.set tx scope chat ordinal (some owner)
    inserted := (chat, ordinal, owner) :: inserted
  let saved ← tx.commit
  let root ← DB.ShardedChatOrder.root saved.get scope
  let mut cursor ← DB.ShardedChatOrder.start store root
  let mut actual : List (String × ObjectRef) := []
  let mut pages := 0
  while !cursor.complete do
    let page ← DB.ShardedChatOrder.readPage store cursor 2 5
    requireNative (page.entries.size ≤ 2) "sharded chat traversal exceeded its page bound"
    actual := actual ++ page.entries.toList.map fun entry => (entry.chat, entry.owner)
    cursor := page.next
    pages := pages + 1
    requireNative (pages < 64) "sharded chat traversal failed to make bounded progress"
  let byChat := fun left : String × Nat × ObjectRef => fun right : String × Nat × ObjectRef =>
    if left.1 != right.1 then decide (left.1 ≤ right.1) else decide (left.2.1 ≤ right.2.1)
  let expectedSorted := (inserted.mergeSort byChat).map fun item => (item.1, item.2.2)
  requireNative (actual == expectedSorted)
    "two-level route index changed exact chat/source-ordinal order"
  let some aOne := inserted.find? (fun item => item.1 == "a" && item.2.1 == 1) |
    throw (IO.userError "missing a/1 fixture")
  let replay ← DB.ShardedChatOrder.set (DB.Transaction.begin saved) scope "a" 1
    (some aOne.2.2)
  requireNative ((← replay.commit).head == saved.head)
    "sharded chat replay published a new generation"
  let some removedEntry := inserted.find? (fun item => item.1 == "ab") |
    throw (IO.userError "missing ab fixture")
  let removeOwner := removedEntry.2.2
  let removed ← (← DB.ShardedChatOrder.set (DB.Transaction.begin saved)
    scope "ab" 0 none).commit
  let oldRoot ← DB.ShardedChatOrder.root saved.get scope
  let newRoot ← DB.ShardedChatOrder.root removed.get scope
  let oldCursor ← DB.ShardedChatOrder.start store oldRoot
  let newCursor ← DB.ShardedChatOrder.start store newRoot
  let oldPage ← DB.ShardedChatOrder.readPage store oldCursor 16 64
  let newPage ← DB.ShardedChatOrder.readPage store newCursor 16 64
  requireNative (oldPage.entries.toList.any (·.owner == removeOwner) &&
      !newPage.entries.toList.any (·.owner == removeOwner))
    "chat deletion changed an old snapshot or remained in the new index"
  IO.println "PASS sharded chat order: exact UTF-8 chat/ordinal order, bounded pages, replay and snapshot-preserving deletion"

def run (directory : System.FilePath) : IO Unit := do
  DB.Database.withOpen (directory / "native-index.db") fun db => do
    let suiteStarted ← IO.monoMsNow
    let _ ← db.create
    orderedTable db
    shardedChatOrder db
    let orderedFinished ← IO.monoMsNow
    IO.println s!"TIME ordered postings: {orderedFinished - suiteStarted} ms"
    let store := db.objects.store
    let response := (Json.mkObj [("output", .str (String.ofList (List.replicate 4095 ' ') ++
      "時計 source_revision alpha\nclock beta\nalpha source_revision"))]).compress
    let tool : ToolEvent := {
      name := "shell", useId := "native-1",
      input := (Json.mkObj [("command", .str "cat src/clock.c")]).compress,
      response }
    let input ← IndexedObservation.prepare store "session" "turn" "/release/v1" tool
    let owner ← input.write store
    let native := (compileOperationOutcomes (.text "session") (.text "turn") tool "/release/v1").2
    let reference ← GraphCodec.writeValue store (← IO.mkRef {}) native
    requireNative (owner == reference && owner == input.outcome.reference)
      "reference writer changed the native Outcome or Exact occurrence"
    let reads ← IO.mkRef 0
    let metadataOnly : ObjectStore := {store with get := fun ref => do
      reads.modify (· + 1)
      let object ← store.get ref
      match object with
      | .record .. => pure object
      | _ => throw (IO.userError "native prefix reader opened an Atom body") }
    let some envelope ← DB.NativeFrame.load metadataOnly owner |
      throw (IO.userError "native Outcome was not recognized")
    requireNative ((← reads.get) == 3 && envelope.work == input.work && envelope.outcome == input.response)
      "native prefix lookup changed its fields or read beyond its three metadata frames"
    let some work ← DB.NativeFrame.loadAtom metadataOnly envelope.work |
      throw (IO.userError "missing native Work Atom")
    let some body ← DB.NativeFrame.loadAtom metadataOnly envelope.outcome |
      throw (IO.userError "missing native Outcome Atom")
    requireNative ((← reads.get) == 5) "Atom references required body reads"

    let before ← db.snapshot
    let source : DB.MemoryIndex.Source := ⟨"native", "/release/v1/src/clock.c", some "revision-1"⟩
    let (tx, indexedOwner) ← IndexedObservation.append (DB.Transaction.begin before) source input
    requireNative (indexedOwner == owner) "index publication changed the native relation reference"
    let failed ← try
      let _ ← tx.commit (fun stage => if stage == .ready then
        throw (IO.userError "interrupt before native index publication") else pure ())
      pure false
    catch _ => pure true
    requireNative (failed && (← db.head) == before.head &&
      (← before.tableGet "native-observations" owner.id).isNone)
      "native owner became visible before its searchable index"
    let saved ← tx.commit
    requireNative ((← saved.tableGet "native-observations" owner.id) == some owner)
      "native owner and index were not published together"
    let document : DB.MemoryIndex.Document := {source, work, body, relation := owner}
    let builder ← DB.MemoryIndex.begin (DB.Transaction.begin saved) document
    let query := (LogicalText.logical "alpha 時計 source_revision absent").units
    let weights := (List.range query.length).map (· + 1)
    let actual ← DB.IndexedContext.hits saved builder.owner .body query weights
    let expected := ContextIndex.selectFromText LogicalText.logicalNormalizer query weights
      (canonicalJson tool.response)
    requireNative (decide (actual = expected))
      "native writer to persistent index changed the reference context hits"
    let (replayed, sameOwner) ← IndexedObservation.append (DB.Transaction.begin saved) source input
    requireNative (sameOwner == owner && (← replayed.commit).head == saved.head)
      "native observation replay changed identity, frequencies or index generation"
    IO.println "PASS native observation -> chunk references -> atomic index: exact codec, 3-frame reads, context hits and replay"
    let observationFinished ← IO.monoMsNow
    IO.println s!"TIME first native observation and replay: {observationFinished - orderedFinished} ms"

    let mut latest := saved
    let mut expected := [builder.owner]
    let mut ordinals := [builder.ordinal]
    let mut nativeValues := [native]
    let mut nativeOwners := [owner]
    for useId in ["native-2", "native-3"] do
      let nextTool := {tool with useId, response := "small result"}
      let nextInput ← IndexedObservation.prepare store "session" "turn" "/release/v1" nextTool
      let (next, relation) ← IndexedObservation.append (DB.Transaction.begin latest) source nextInput
      latest ← next.commit
      let some envelope ← DB.NativeFrame.load store relation | throw (IO.userError "missing next observation")
      let some work ← DB.NativeFrame.loadAtom store envelope.work | throw (IO.userError "missing next Work")
      let some body ← DB.NativeFrame.loadAtom store envelope.outcome | throw (IO.userError "missing next body")
      let nextBuilder ← DB.MemoryIndex.begin (DB.Transaction.begin latest) {source, work, body, relation}
      expected := expected ++ [nextBuilder.owner]
      ordinals := ordinals ++ [nextBuilder.ordinal]
      nativeValues := nativeValues ++ [(compileOperationOutcomes (.text "session") (.text "turn") nextTool "/release/v1").2]
      nativeOwners := nativeOwners ++ [relation]
    let surface ← DB.putBytes store "src/clock.c".toUTF8
    let sourceRef ← DB.MemoryIndex.prepareSource store source
    let table := DB.MemoryIndex.surfacePostingTable sourceRef .work surface
    requireNative ((← collectRows store (← DB.ShardedOrdered.cursor latest table)) == expected && ordinals == [0, 1, 2])
      "native Work posting order or replay-stable ordinals differ from the source stream"
    let queryText := "inspect src/clock.c small_result absent"
    let queryPattern := Matcher.compile LogicalText.logicalNormalizer queryText
    let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer (WorkGraph.fromValues nativeValues)
    let admitted := Matcher.admittedCandidates queryPattern corpus {}
    requireNative (admitted.length == 3) "reference native admission fixture changed"
    let surfaceRefs ← queryPattern.surfaces.toList.mapM (fun text => DB.putBytes store text.toUTF8)
    let demand ← DB.Demand.create (DB.IndexedNomination.roots sourceRef surfaceRefs)
    let (demand, postingRoots, reused) ← demand.evaluate latest
    requireNative (!reused) "first native nomination claimed to reuse an old demand"
    let cursor := DB.IndexedNomination.start latest postingRoots
    let readOnlyMetadata : ObjectStore := {store with get := fun ref => do
      requireNative (!nativeOwners.contains ref && ref != work && ref != body)
        "nomination opened native Work/Outcome content instead of postings"
      store.get ref }
    let firstPage ← DB.IndexedNomination.readPageWith latest.head latest.get readOnlyMetadata cursor 1 1
    requireNative (firstPage.entries.isEmpty && !firstPage.next.complete)
      "partial stream preparation was treated as a completed empty query"
    let mut stream := firstPage.next
    let mut nominations := []
    while !stream.complete do
      let page ← DB.IndexedNomination.readPageWith latest.head latest.get readOnlyMetadata stream 1 2
      nominations := nominations ++ page.entries.toList.map (·.owner)
      stream := page.next
    let selectedRelations ← nominations.mapM (fun document =>
      return (← DB.MemoryIndex.readDocumentFrame store document).relation)
    let referenceRelations ← admitted.mapM (fun candidate => do
      GraphCodec.writeValue store (← IO.mkRef {}) candidate.edge.relation)
    requireNative (selectedRelations == referenceRelations && nominations == expected)
      "paged Work nomination changed the full native candidate order or duplicated an owner"
    let (_, sameRoots, reused) ← demand.evaluate latest
    requireNative (reused && sameRoots == postingRoots) "unchanged nomination roots were recomputed"
    let removed ← (← DB.MemoryIndex.retract (DB.Transaction.begin latest) builder.owner).commit
    requireNative ((← removed.count DB.MemoryIndex.nextOrdinalKey) == 3 &&
      (← removed.count DB.MemoryIndex.populationKey) == 2 &&
      (← collectRows store (← DB.ShardedOrdered.cursor removed table)) == expected.drop 1)
      "retraction reused a rank, changed remaining order or changed population incorrectly"
    let (_, changedRoots, reused) ← demand.evaluate removed
    requireNative (!reused && changedRoots != postingRoots) "deleted candidate did not invalidate demanded nomination"
    let rejected ← try
      let _ ← DB.IndexedNomination.readPage removed cursor
      pure false
    catch _ => pure true
    requireNative rejected "nomination cursor mixed different index snapshots"
    IO.println "PASS native ordered Work postings: source order, duplicate replay and stable ranks after retraction"
    IO.println "PASS paged native nomination: full-corpus order, overlapping postings, explicit continuation and demand invalidation"
    let nominationFinished ← IO.monoMsNow
    IO.println s!"TIME two additions, nomination and retraction: {nominationFinished - observationFinished} ms"

    let newSurface ← DB.putBytes store "improved_symbol".toUTF8
    let negative ← DB.Demand.create (DB.IndexedNomination.roots sourceRef [newSurface])
    let (negative, missingRoots, _) ← negative.evaluate removed
    let missing ← DB.IndexedNomination.readPage removed
      (DB.IndexedNomination.start removed missingRoots) 1 1
    requireNative (missing.entries.isEmpty && missing.next.complete)
      "absent native Work surface was already populated"
    let newTool : ToolEvent := {
      tool with
      useId := "native-4",
      input := (Json.mkObj [("command", .str "rg improved_symbol src/clock.c")]).compress,
      response := "observed symbol"}
    let newInput ← IndexedObservation.prepare store "session" "turn" "/release/v1" newTool
    let (added, newOwner) ← IndexedObservation.append (DB.Transaction.begin removed) source newInput
    let added ← added.commit
    let (_, populatedRoots, reused) ← negative.evaluate added
    requireNative (!reused && populatedRoots != missingRoots &&
      (← added.count DB.MemoryIndex.nextOrdinalKey) == 4 &&
      (← added.count DB.MemoryIndex.populationKey) == 3)
      "new matching Work reused negative lookup or recycled a deleted owner's rank"
    let newNative := (compileOperationOutcomes (.text "session") (.text "turn") newTool "/release/v1").2
    let newCorpus := Matcher.Corpus.build LogicalText.logicalNormalizer
      (WorkGraph.fromValues (nativeValues.drop 1 ++ [newNative]))
    let newExpected := Matcher.admittedCandidates (Matcher.compile LogicalText.logicalNormalizer "improved_symbol") newCorpus {}
    requireNative (newExpected.length == 1) "new-match reference fixture changed"
    let newPage ← DB.IndexedNomination.readPage added (DB.IndexedNomination.start added populatedRoots)
    let some entry := newPage.entries[0]? | throw (IO.userError "new native candidate was missed")
    requireNative (newPage.next.complete && newPage.entries.size == 1 && entry.ordinal == 3 &&
      (← DB.MemoryIndex.readDocumentFrame store entry.owner).relation == newOwner)
      "new matching owner was omitted or admitted with a reused rank"
    IO.println "PASS demanded negative lookup: newly matching native Work is found after deletion and publication"
    let negativeFinished ← IO.monoMsNow
    IO.println s!"TIME negative invalidation and addition: {negativeFinished - nominationFinished} ms"
    IO.println s!"TIME full native index suite body: {negativeFinished - suiteStarted} ms"

end NativeIndexTests

def main : IO UInt32 := do
  Eggshell.TestResources.requireFixture 32768 128
  let directory ← IO.FS.realPath (← IO.FS.createTempDir)
  try
    NativeIndexTests.run directory
    pure 0
  finally IO.FS.removeDirAll directory

import Eggshell.Retrieval.Vector.KeyedSearchProvider
import Eggshell.Retrieval.Vector.MiniLM

open Lean Eggshell DB Persistence.Store

private def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

private def outcome (name : String) : Value :=
  .apply .outcome (.semantic (.text ("inspect " ++ name))
    (.semantic (.text ("independent sharedterm evidence " ++ name)) .nil))

private def publish (source : Snapshot) (name : String) (removed : List Nat := [])
    (otherRoots : Nat := 0) :
    IO (Snapshot × Nat) := do
  let (owner,_,_) ← PageMap.withWriter source fun writer => do
    for id in removed do removeRoot writer id
    let intern : Intern := ⟨writer,← IO.mkRef {}⟩
    let owner ← intern.root (outcome name)
    let others ← (List.range otherRoots).mapM fun i => intern.root (.text s!"metadata {i}")
    writeChange writer {added := owner :: others,removed,unionsChanged := false}
    return owner
  return (← PageMap.pin source.directory,owner)

private def countPublishedHeadReads (directory : System.FilePath) : IO Unit := do
  let initial ← PageMap.create (directory / "head-race.egg") "concurrent head read fixture"
  let writing ← IO.mkRef true
  let ready ← IO.mkRef false
  let writer ← IO.asTask (prio := .dedicated) do
    try
      repeat
        if ← ready.get then break
        IO.sleep 1
      let mut source := initial
      for revision in [:128] do
        let (next,_) ← publish source s!"observation {revision}"
        source := next
      return source
    finally
      writing.set false
  let counts ← (do
    let mut opened := 0
    let mut unstable := 0
    ready.set true
    while ← writing.get do
      try
        let observed ← PageMap.pin initial.directory
        check (observed.head.identity == initial.head.identity && observed.head.revision ≤ 128)
          "concurrent reader opened an unrelated head"
        opened := opened + 1
      catch error =>
        unless error.toString.contains "storage object mutated during read" do throw error
        unstable := unstable + 1
    return (opened,unstable) : IO (Nat × Nat)).toBaseIO
  let final ← IO.ofExcept (← IO.wait writer)
  let (opened,unstable) ← IO.ofExcept counts
  check (opened > 0 && final.head.revision == 128) "reader and writer did not complete the publication fixture"
  IO.println s!"published-head fixture: {opened} successful pins, {unstable} unstable reads, {final.head.revision} publications"

private def checkPublishedHead (directory : System.FilePath) : IO Unit := do
  let db ← PageMap.create (directory / "replaced-head.egg") "atomic head read fixture"
  let path := db.directory / "head"
  let original ← FileSystem.boundedBytes path 16384
  let opens ← IO.mkRef (0 : Nat)
  let openFile := do
    opens.modify (· + 1)
    FileSystem.openRead path.toString
  let actual ← FileSystem.boundedPublishedReadUsing openFile 16384 fun handle offset count => do
    let first ← opens.get
    if first == 1 then
      IO.sleep 5
      discard <| publish db "published during the read"
    let bytes ← FileSystem.readPage handle offset count
    if first == 1 then
      check (bytes == original) "head replacement changed the bytes inside the old descriptor"
    return bytes
  let snapshot ← PageMap.pin db.directory
  check ((← opens.get) == 2 && snapshot.head.revision == 1 &&
    actual == (toJson snapshot.head).compress.toUTF8) "read did not reopen the current publication"

  opens.set 0
  let short ← try
    discard <| FileSystem.boundedPublishedReadUsing openFile 16384 fun _ _ _ => pure ByteArray.empty
    pure false
  catch error => pure (error.toString.contains "truncated storage object")
  check (short && (← opens.get) == 1) "a short page triggered a publication retry"

  let churning := directory / "churning-checkpoint"
  FileSystem.atomicBytes churning "a".toUTF8
  opens.set 0
  let unstable ← try
    discard <| FileSystem.boundedPublishedReadUsing (do
      opens.modify (· + 1)
      FileSystem.openRead churning.toString) 1 fun handle offset count => do
      let attempt ← opens.get
      IO.sleep 5
      FileSystem.atomicExistingBytes churning (if attempt % 2 == 0 then "a" else "b").toUTF8
      FileSystem.readPage handle offset count
    pure false
  catch error => pure (error.toString.contains "storage object mutated during read")
  check (unstable && (← opens.get) == 3) "publication retry was not bounded by three attempts"
  IO.println "publication metadata passed: exact new head, short-read rejection, three attempts under continuous replacement"

private def vector : String := "000000000000f03f0000000000000000"

private def checkPrivateProjection (directory : System.FilePath) : IO Unit := do
  let source ← PageMap.create (directory / "readonly-projection.egg") "private projection fixture"
  let owner := Sidecar.Owner.ofSnapshot source
  let project := (← Sidecar.locate source .database).semantic
  let privateCache := (← Sidecar.prepare owner .user).semantic
  let window := Sha256.hex "original window".toUTF8
  let coverage := (toJson (⟨1,1,1,1,1,1,128,16,true⟩ : SearchProvider.EncodingCoverage)).compress
  let model := MiniLM.model
  let encoder := SearchProvider.encoderContract
  let absent := VectorMatrix.folder project model encoder
  IO.FS.createDirAll absent
  let _ ← VectorMatrix.ensureUsing privateCache model encoder [window] fun key =>
    return ⟨key,coverage,vector⟩
  let cache ← ProjectionCache.Cache.make
  let pages ← IO.mkRef ({} : PageMap.PageCache)
  let request := (Json.mkObj [("queries",toJson #[vector]),
    ("blockRows",toJson #[BlockScore.Input.indexed owner window])]).compress
  let assemble := BlockScore.prepare model cache pages request ((← IO.monoMsNow) + 10000) (pure false)
  let frame ← assemble
  let original ← IO.ofExcept (VectorMatrix.decodeHex vector)
  check (frame.raw == original ++ original && frame.coverage == #[some coverage])
    "an unpublished shared directory suppressed the checked private projection"
  let keys := ["two","three","four"].map (fun name => Sha256.hex name.toUTF8)
  let _ ← VectorMatrix.ensureUsing privateCache model encoder keys fun key =>
    return ⟨key,coverage,vector⟩
  let again ← assemble
  check (again.raw == frame.raw && again.projectionHits == 1)
    "appending unrelated projections invalidated an unchanged row"
  let some matrix ← VectorMatrix.open? privateCache model encoder |
    throw (IO.userError "updated private matrix not found")
  let tiny ← ProjectionCache.Cache.make (original.size * 3)
  for key in window :: keys do
    discard <| ProjectionCache.read matrix tiny (ProjectionCache.scope matrix) key
  let (_,hit) ← ProjectionCache.lookup matrix tiny (ProjectionCache.scope matrix) keys[1]!
  check (hit && (← tiny.state.get).bytes ≤ original.size * 3)
    "overflow evicted the entire cache or exceeded its byte ceiling"
  IO.FS.writeFile (absent / "head") "invalid"
  let rejects ← try
    discard assemble
    pure false
  catch _ => pure true
  check rejects "a malformed shared projection head was treated as absent"

private def prepare (source : Snapshot) : IO VectorMatrix.Ready := do
  let root := (← Sidecar.prepare (Sidecar.Owner.ofSnapshot source) .database).semantic
  let keys := (← SourceCatalogue.references source).toList.map Prod.fst
  let metadata := (toJson (⟨1,1,1,1,1,1,128,16,true⟩ : SearchProvider.EncodingCoverage)).compress
  let _ ← VectorMatrix.ensureUsing root MiniLM.model SearchProvider.encoderContract keys fun key =>
    return ⟨key,metadata,vector⟩
  let some matrix ← VectorMatrix.open? root MiniLM.model SearchProvider.encoderContract |
    throw (IO.userError "test matrix did not open")
  let _ ← WindowOwners.refresh source .database
  let _ ← RetrievalResearch.Index.warm source .database
  let _ ← PartitionBuild.prepare root MiniLM.model SearchProvider.encoderContract source matrix
  return matrix

private def checkFairOwners (directory : System.FilePath) : IO Unit := do
  let initial ← PageMap.create (directory / "fair.egg") "bounded continuation"
  let common := Sha256.hex "common".toUTF8
  let rare := Sha256.hex "rare".toUTF8
  let _ ← PageMap.withWriter initial fun writer => do
    for i in [:701] do
      let row : WindowOwners.Occurrence := ⟨i,i,i,0⟩
      let key := WindowOwners.postingKey (if i < 700 then common else rare) row
      writer.put key (some (WindowOwners.occurrenceCodec.encode row).toByteArray)
  let index ← PageMap.pin initial.directory
  let ready : WindowOwners.Ready := ⟨index, ⟨index.head, ← SourceCatalogue.stamp index, 701⟩⟩
  let probe ← WindowOwners.lookup ready [common,rare] 33
  check (probe.val.physicalRows == 33 && probe.val.occurrences.length == 33 &&
      (probe.val.occurrences.map (·.2.owner)).eraseDups.length == 33 &&
      probe.val.occurrences.any (·.2.owner == 700) && probe.val.partialKeys == [common])
    "a common posting starved another key or repeated a physical row"
  let full ← WindowOwners.lookup ready [common,rare] 701
  check (full.val.occurrences.length == 701 && full.val.partialKeys.isEmpty)
    "successive leaf reads omitted original entries"
  let _ ← PageMap.withWriter index fun writer => do
    for i in [:700] do writer.put (WindowOwners.postingKey common ⟨i,i,i,0⟩) none
    writer.flush (retire := true)
  let compact ← PageMap.pin initial.directory
  let live ← WindowOwners.lookup {ready with snapshot := compact} [common,rare] 1
  let retained ← WindowOwners.lookup ready [common] 1
  check (compact.head.root.any (·.rows == 1) && live.val.occurrences.any (·.2.owner == 700) &&
      retained.val.occurrences.length == 1) "dense removal altered a pinned reader or spent a dead slot"
  check (PartitionBuild.needsTraining 256 512 256 && PartitionBuild.needsTraining 256 256 256 &&
      PartitionBuild.needsTraining 256 128 128 && !PartitionBuild.needsTraining 256 257 1)
    "router failed to separate an ordinary append from growth, churn or shrinkage"
  IO.println "PASS fair continuation, live-only membership, pinned readers and training bounds"

def main (args : List String) : IO Unit := do
  if let ["head-race",directory] := args then
    let directory : System.FilePath := .mk directory
    check (!(← directory.pathExists)) "fixture must be new"
    IO.FS.createDirAll directory
    return ← countPublishedHeadReads directory
  let [directory] := args | throw (IO.userError "expected a fresh fixture directory")
  let directory : System.FilePath := .mk directory
  check (!(← directory.pathExists)) "fixture must be new"
  IO.FS.createDirAll directory
  checkPublishedHead directory
  checkPrivateProjection directory
  checkFairOwners directory
  let empty ← PageMap.create (directory / "source.egg") "keyed publication delta fixture"
  let (first,kept) ← publish empty "kept"
  let (base,removed) ← publish first "removed"
  let before ← prepare base
  let (captured,added) ← publish base "newlydurable" [removed] 130
  let (newer,future) ← publish captured "futureonly"
  let after ← prepare newer
  let root := (← Sidecar.locate base .database).semantic
  let options : SearchProvider.Options := {cache := root,models := directory / "unused-models"}
  check (before.snapshot.head != after.snapshot.head) "fixture did not advance numerical storage"
  check ((← WindowOwners.openShared? captured).isNone && (← RetrievalResearch.Index.open? captured).isNone)
    "fixture unexpectedly prepared the skipped source"
  let rejections ← IO.mkRef (#[] : Array (Nat × String))
  let some view ← KeyedSearchProvider.readView captured options true (some rejections) |
    throw (IO.userError "skipped publication lost its prepared vector ancestry")
  check ((← rejections.get) == #[(captured.head.revision,"window-owners")])
    "view diagnostic did not identify the absent current window index"
  check (view.basis.head == base.head && view.partition.any (fun pair => pair.1.header.basis.matrix == before.snapshot.head))
    "overlay substituted a future source or projection"
  let .overlay changes := view.cut | throw (IO.userError "expected the captured publication delta")
  check (changes.original.owners.length == 132 && changes.owners.length == 2 &&
    changes.owners.contains added && changes.owners.contains removed)
    "search allowance did not isolate changed candidates at either endpoint"
  let ranked ← view.query "sharedterm newlydurable" none
  check (ranked.ranked == [added,kept] && !ranked.ranked.contains removed && !ranked.ranked.contains future)
    "lexical overlay lost the new original or kept an invalid owner"
  let independent ← view.query "nomatchxyz" none ["newlydurable","sharedterm","newlydurable"]
  let requested := hashDistinct independent.referenceRanks.flatten
  check (independent.ranked.isEmpty && independent.anchors.isEmpty &&
      requested.contains added && requested.contains kept && !requested.contains removed &&
      !requested.contains future && requested.length == 2)
    "a reference changed the primary rank, lost a delta owner, or escaped its pinned view"
  let restored ← LexicalAdvice.originals independent requested
  check (restored.map (·.owner) == requested)
    "a literal missing from the primary query could not be validated on the same cut"
  let confirmed ← LexicalAdvice.originals ranked ranked.ranked
  check (confirmed.map (·.owner) == [added,kept]) "overlay choices were not consumed at the original pinned source"
  let request : KeyedProtocol.Request := ⟨"sharedterm newlydurable",#[KeyedProtocol.Scope.ofSnapshot captured],4096,8192,none⟩
  let plan ← KeyedSearchProvider.planSource captured 0 1 options true request #[Json.str vector]
  check (plan.choices.any (·.owner == kept) && plan.choices.any (·.owner == added) &&
    !plan.choices.any (fun choice => choice.owner == removed || choice.owner == future) &&
    plan.changed.contains added && !plan.changed.contains kept)
    "combined keyed plan did not distinguish prepared and pending owners"
  let cold : Snapshot := {captured with head := {captured.head with authority := "foreign"}}
  let foreign ← try KeyedSearchProvider.priorView cold options true catch _ => pure none
  check foreign.isNone "foreign editor history was accepted"
  unless (← PageMap.pin newer.directory).head == newer.head do
    throw (IO.userError "query changed the stored source")
  let lagged ← PageMap.create (directory / "large-delta.egg") "retained partition fixture"
  let (first,live) ← publish lagged "retained first"
  let (basis,retired) ← publish first "retained second"
  let _ ← prepare basis
  let (initial,added) ← publish basis "unembedded_new_term" [retired]
  let mut head := initial
  for i in [:129] do
    let (next,_) ← publish head s!"appended unrelated item {i}"
    head := next
  let _ ← RetrievalResearch.Index.warm head .database
  check ((← KeyedSearchProvider.readView head options true).isNone)
    "fixture did not cross the previous warm view limit"
  let request : KeyedProtocol.Request :=
    ⟨"unembedded_new_term",#[KeyedProtocol.Scope.ofSnapshot head],4096,8192,none⟩
  let plan ← KeyedSearchProvider.planSource head 0 1 options true request #[Json.str vector]
  check (plan.choices.any (·.owner == live) && plan.choices.any (·.owner == added) &&
      !plan.choices.any (·.owner == retired) && plan.changed.contains added &&
      !plan.changed.contains live && plan.coverage.routeKeys > 0)
    "old semantic index failed to retain live evidence alongside current lexical evidence"
  let _ ← WindowOwners.refresh head .database
  let [addedDocument] ← SourceDelta.documents head [added] |
    throw (IO.userError "new lexical candidate disappeared from the current publication")
  let retainedRoot := (← Sidecar.locate head .database).semantic
  let metadata := (toJson (⟨1,1,1,1,1,1,128,16,true⟩ : SearchProvider.EncodingCoverage)).compress
  let _ ← VectorMatrix.ensureUsing retainedRoot options.model SearchProvider.encoderContract
    (hashDistinct addedDocument.windows) fun key => return ⟨key,metadata,vector⟩
  let ready ← KeyedSearchProvider.planSource head 0 1 options true request #[Json.str vector]
  check (ready.choices.any (·.owner == added) && !ready.changed.contains added &&
      !ready.choices.any (·.owner == retired) && ready.coverage.routeKeys == plan.coverage.routeKeys)
    "incrementally prepared vectors could not be scored before the partition was rebuilt"
  IO.println "checked retained semantic search with a 130-publication backlog and live lexical postings"
  IO.println "checked skipped publication, retired and future owners, exact lexical order and retained vector projection"

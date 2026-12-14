import Eggshell.Retrieval.Synapses.SynapseIndex

open Lean Eggshell Eggshell.Synapses Eggshell.Synapses.Index

private def check (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

private def reject (action : IO α) (message : String) : IO Unit := do
  let failed ← try let _ ← action; pure false catch _ => pure true
  check failed message

private def source (first := 10) (last := 12) : Range :=
  ⟨.file ⟨"src/source.cpp", String.ofList (List.replicate 64 'a'), 1000⟩, first, last⟩

private def occurrence (name : String) : Occurrence := ⟨"session", "turn", name⟩

private def readFact (database owner : String) : Fact :=
  .read {occurrence := occurrence owner,source,binding := ⟨database,owner,"work",0,100⟩}

private def needReader (source : DB.PageMap.Snapshot) (storage := DB.Sidecar.Storage.database)
    (scope := Scope.shared) : IO Reader := do
  let some reader ← Index.open? source storage scope | throw (IO.userError "missing current synaptic index")
  return reader

private def lookup (reader : Reader) (key : Key) (limit := 256) : IO (Lookup key) := do
  reader.lookup key limit ((← IO.monoMsNow) + 3000)

private def neutral (source : DB.PageMap.Snapshot) : IO DB.PageMap.Snapshot := do
  let _ ← DB.PageMap.withWriter source fun writer => do
    writer.put "memo:synapse-test" (some (ByteArray.mk #[1]))
    Persistence.Store.writeChange writer ⟨[], [], false⟩
  DB.PageMap.pin source.directory

private def changed (source : DB.PageMap.Snapshot) : IO DB.PageMap.Snapshot := do
  let _ ← DB.PageMap.withWriter source fun writer => do
    writer.put "fixture" (some (ByteArray.mk #[1]))
    Persistence.Store.writeChange writer ⟨[], [], true⟩
  DB.PageMap.pin source.directory

private def basics (root : System.FilePath) : IO Unit := do
  let snapshot ← DB.PageMap.create (root / "source.egg") "source-authority"
  let database := snapshot.head.identity
  let fact := readFact database "observed"
  check ((← Index.openShared? snapshot).isNone) "cold read invented an index"
  check (!(← (snapshot.directory / "derived").pathExists)) "cold read wrote into its DB"
  let first ← Index.replace snapshot .database .shared #[fact]
  check ((← DB.PageMap.pin snapshot.directory).head == snapshot.head) "derived index modified graph publication"
  let reader ← needReader snapshot
  let result ← lookup reader (.owner database "observed")
  check (result.complete && result.facts == #[fact]) "DB-owned index lost the original fact"
  let deadline := (← IO.monoMsNow) + 3000
  let (_,retained) ← reader.lookupCached (.owner database "observed") 256 deadline (FactCache.empty reader)
  let (memoized,_) ← reader.lookupCached (.source source) 256 deadline retained
  check (memoized.facts == #[fact] && memoized.memoHits == 1 &&
    memoized.payloadBytes == result.payloadBytes) "retained fact changed bytes or lost cross-key reuse"
  let (underBudget,_) ← reader.lookupCached (.source source) 256 deadline retained
    (some (result.payloadBytes - 1))
  check (!underBudget.complete && underBudget.facts.isEmpty && underBudget.payloadBytes == 0)
    "memoized fact bypassed the payload allowance"
  let (expired,_) ← reader.lookupCached (.source source) 256 0 retained
  check (!expired.complete && expired.facts.isEmpty && expired.memoHits == 0)
    "expired traversal admitted a retained fact"
  let second ← Index.replace snapshot .database .shared #[fact, fact]
  check (second == first) "warm replay appended identical derived pages"
  let other := readFact database "second"
  let _ ← Index.publishDelta snapshot .database .shared (some snapshot.head) {added := #[other]}
  let fresh ← needReader snapshot
  check ((← lookup fresh (.owner database "second")).facts == #[other]) "incremental publication missing"
  let _ ← Index.publishDelta snapshot .database .shared (some snapshot.head) {removed := #[other]}
  let fresh ← needReader snapshot
  check ((← lookup fresh (.owner database "second")).facts.isEmpty) "retired fact left a stale posting"
  let foreign := readFact "another-database" "foreign"
  let before := fresh.index.head
  reject (Index.publishDelta snapshot .database .shared (some snapshot.head) {added := #[foreign]})
    "foreign DB fact was accepted"
  check ((← needReader snapshot).index.head == before) "rejected batch published part of its index"
  let derived ← neutral snapshot
  check ((← Index.openShared? derived).isSome) "derived-only memo invalidated original source evidence"
  let mutated ← changed derived
  check ((← Index.openShared? mutated).isNone) "source change reused a stale source index"
  let _ ← Index.replace mutated .database .shared #[fact]
  check ((← Index.openShared? mutated).isSome) "explicit refresh did not publish new source boundary"
  let before := (← needReader mutated).index.head
  reject (Index.publishDelta mutated .database .shared (some snapshot.head) {added := #[other]})
    "stale updater overwrote a later source boundary"
  check ((← needReader mutated).index.head == before) "stale updater changed current metadata"
  reject (Index.replace snapshot .database .shared #[fact]) "old warm replaced a later source publication"

private def producerUses (root : System.FilePath) : IO Unit := do
  let db ← DB.PageMap.create (root / "uses.egg") "producer reads"
  let p := occurrence "p"
  let q := occurrence "q"
  let edge : Consumption := {
    producer := p, consumer := q, producerFinish := 1, consumerStart := 2,
    kind := .identifier, term := "field", inputFirst := 0, inputLimit := 5,
    outputFirst := 0, outputLimit := 5, rows := #[source] }
  let fact := Fact.consumed edge
  let unattached := Fact.consumed {edge with rows := #[]}
  check ((Index.addresses unattached).contains (.producer p) &&
    !(Index.addresses unattached).contains (.fileProducer p))
    "an unattached edge was lost or charged to the file projection"
  let _ ← Index.replace db .database .shared #[fact]
  let before ← needReader db
  let uses ← lookup before (.producer p)
  check ((← lookup before (.fileProducer p)).facts == #[fact]) "file-backed use missing"
  check (uses.complete && uses.facts == #[fact] && (← lookup before (.consumer q)).facts == #[fact] &&
    (← lookup before (.producer q)).facts.isEmpty) "consumption direction lost"
  let _ ← Index.publishDelta db .database .shared (some db.head) {removed := #[fact]}
  let after ← needReader db
  check ((← lookup after (.fileProducer p)).facts.isEmpty &&
    (← lookup before (.fileProducer p)).facts == #[fact]) "file projection lost snapshot isolation"
  check ((← lookup after (.producer p)).facts.isEmpty && (← lookup after (.consumer q)).facts.isEmpty &&
    (← lookup before (.producer p)).facts == #[fact]) "retraction or pinned producer lookup differs"
  let _ ← Index.publishDelta db .database .shared (some db.head) {added := #[fact]}
  let clean ← needReader db
  let replacement := Fact.consumed {edge with producerFinish := 0}
  check (replacement.valid && Index.addresses replacement == Index.addresses fact &&
    Index.contentKey replacement != Index.contentKey fact) "expected a valid substitute at the same address"
  let _ ← DB.PageMap.withWriter clean.index fun writer => do
    writer.put (Index.factName fact) (some (← Index.checkedBytes replacement))
  let damaged ← needReader db
  reject (lookup damaged (.producer p)) "reader trusted a stored digest for a different valid fact"
  check ((← lookup clean (.producer p)).facts == #[fact]) "a substituted body changed an earlier reader"
  let wrongKey := Key.producer q
  let _ ← DB.PageMap.withWriter damaged.index fun writer => do
    writer.put (Index.factName fact) (some (← Index.checkedBytes fact))
    writer.put (Index.postingName wrongKey fact) (some Index.postingMarker)
    writer.put (Index.postingName (.consumer q) fact) (some (ByteArray.mk #[1]))
  let misposted ← needReader db
  reject (lookup misposted wrongKey) "inverse marker skipped the full fact-key check"
  let deadline := (← IO.monoMsNow) + 3000
  let (_,retained) ← misposted.lookupCached (.producer p) 256 deadline (FactCache.empty misposted)
  reject (misposted.lookupCached wrongKey 256 deadline retained)
    "a retained object vouched for an unrelated inverse key"
  reject (lookup misposted (.consumer q)) "inverse posting accepted a foreign marker"
  check ((← lookup misposted (.producer p)).facts == #[fact]) "a bad posting hid a sound inverse key"

private def bounded (root : System.FilePath) : IO Unit := do
  let snapshot ← DB.PageMap.create (root / "large.egg") "source-authority"
  let group := Group.answer snapshot.head.identity "many-citations"
  let facts := (Array.range 1000).map fun i => Fact.coquoted group (source (i+1) (i+1))
  let _ ← Index.replace snapshot .database .shared facts
  let reader ← needReader snapshot
  let result ← lookup reader (.group group) 7
  check (!result.complete && result.facts.size == 7) "bounded lookup traversed or materialized the whole group"
  let expired ← reader.lookup (.group group) 1000 0
  check (!expired.complete && expired.facts.isEmpty && expired.postingPages == 0) "expired lookup read a cache page"
  let complete ← lookup reader (.group group) 1001
  check (complete.complete && complete.facts.size == 1000) "complete lookup lost coquotation incidence"
  IO.println s!"bounded posting scan pages={result.postingPages}; full posting scan pages={complete.postingPages}"

private def citationReplay (root : System.FilePath) : IO Unit := do
  let db ← DB.PageMap.create (root / "citations.egg") "project"
  let query := String.ofList (List.replicate 64 'b')
  let cited := fun (ordinal : Nat) (range : Range) => Fact.used
    {event := ⟨occurrence "answer",ordinal,none⟩,query,source := range,kind := .deliveredThenCited}
  let a := source 1 2
  let b := source 9 10
  let old := cited 3 a
  let cache ← Index.prepare db .user .usage
  let _ ← DB.PageMap.withWriter cache fun writer => do
    let .used usage := old | throw (IO.userError "expected usage")
    writer.put ("event:" ++ Index.contentKey usage.event) (some (← Index.checkedBytes usage))
    writer.put (Index.factName old) (some (← Index.checkedBytes old))
    for key in Index.addresses old do
      writer.put (Index.postingName key old) (some Index.postingMarker)
  let pinned ← DB.PageMap.pin cache.directory
  let previous ← Index.allFacts pinned
  let _ ← Index.replace db .user .usage (previous ++ #[cited 0 b,cited 1 a])
  let once ← needReader db .user .usage
  let _ ← Index.publishDelta db .user .usage (some db.head) {added := #[cited 1 b,cited 0 a]}
  let twice ← needReader db .user .usage
  let result ← lookup twice (.query query)
  let graph ← IO.ofExcept (Graph.ofFacts (previous ++ result.facts))
  check (result.complete && result.facts.size == 2 && once.index.head == twice.index.head &&
    (graph.usageCounts a).deliveredThenCited == 1 && (graph.usageCounts b).deliveredThenCited == 1)
    "citation enumeration order changed the published votes"
  check ((← Index.allFacts pinned) == #[old] && (← Index.allFacts twice.index).size == 2)
    "replacement damaged the pinned generation or kept duplicate legacy votes"

private def privacy (root : System.FilePath) : IO Unit := do
  let snapshot ← DB.PageMap.create (root / "readonly.egg") "source-authority"
  let usage : Fact := .used {
    event := ⟨occurrence "missing", 0, none⟩
    query := String.ofList (List.replicate 64 'b')
    source := source
    kind := .omittedThenRead }
  reject (Index.replace snapshot .database .usage #[usage]) "usage was written into the shared DB"
  check (!(← (snapshot.directory / "derived").pathExists)) "rejected usage request prepared the shared DB"
  let before ← IO.FS.readBinFile (snapshot.directory / "head")
  let _ ← Index.replace snapshot .user .usage #[usage]
  let reader ← needReader snapshot .user .usage
  check ((← lookup reader (.query (String.ofList (List.replicate 64 'b')))).facts == #[usage])
    "private cross-chat usage was not persisted"
  let conflict : Fact := .used {
    event := ⟨occurrence "missing", 0, none⟩
    query := String.ofList (List.replicate 64 'b')
    source := source
    kind := .reread }
  reject (Index.publishDelta snapshot .user .usage (some snapshot.head) {added := #[conflict]})
    "persisted usage event acquired two incompatible labels"
  reject (Index.publishDelta snapshot .user .usage (some snapshot.head) {removed := #[usage], added := #[conflict]})
    "retirement allowed a persisted event to be relabelled"
  reject (Index.replace snapshot .user .usage #[conflict])
    "full refresh allowed a persisted event to be relabelled"
  check ((← needReader snapshot .user .usage).index.head == reader.index.head)
    "conflicting usage event was partially committed"
  let fact := readFact snapshot.head.identity "private-reader"
  let _ ← Index.replace snapshot .user .shared #[fact]
  check ((← Index.openShared? snapshot).isSome) "new reader did not discover its DB-owned private overlay"
  check (!(← (snapshot.directory / "derived").pathExists)) "private maintenance created shared derived files"
  check ((← IO.FS.readBinFile (snapshot.directory / "head")) == before) "private maintenance mutated source head"
  reject (Index.publishDelta snapshot .user .shared (some snapshot.head) {added := #[usage]})
    "shared recommendation lane accepted query usage"
  let modified ← changed snapshot
  check ((← Index.open? modified .user .usage).isSome) "DB growth erased prior private usage evidence"
  check ((← Index.openShared? modified).isNone) "DB growth reused stale shared recommendation facts"

private partial def readOnly (path : System.FilePath) (readonly : Bool) : IO Unit := do
  let metadata ← path.symlinkMetadata
  let directory := metadata.type == .dir
  if directory then for entry in ← path.readDir do readOnly entry.path readonly
  IO.setAccessRights path {
    user := {read := true, write := !readonly, execution := directory}
    group := {}, other := {} }

private def filesystemReadOnly (root : System.FilePath) : IO Unit := do
  let snapshot ← DB.PageMap.create (root / "filesystem-readonly.egg") "source-authority"
  let before ← IO.FS.readBinFile (snapshot.directory / "head")
  let entries := (← snapshot.directory.readDir).map (·.fileName) |>.qsort (· < ·)
  readOnly snapshot.directory true
  try
    let (storage, _) ← DB.Sidecar.destination (DB.Sidecar.Owner.ofSnapshot snapshot) true
    check (storage == .user) "filesystem write refusal did not select the private overlay"
    let _ ← Index.replace snapshot storage .shared #[readFact snapshot.head.identity "readonly"]
    check ((← Index.openShared? snapshot).isSome) "filesystem-readonly DB could not reuse its index"
    check ((← IO.FS.readBinFile (snapshot.directory / "head")) == before)
      "filesystem-readonly warm changed original publication"
    check (((← snapshot.directory.readDir).map (·.fileName) |>.qsort (· < ·)) == entries)
      "filesystem-readonly warm created shared files"
  finally readOnly snapshot.directory false

def main (args : List String) : IO Unit := do
  let [directory] := args | throw (IO.userError "SynapseIndexTests NEW-DIRECTORY")
  let root := System.FilePath.mk directory
  unless root.isAbsolute && !(← root.pathExists) do throw (IO.userError "test directory must be new and absolute")
  IO.FS.createDirAll root
  basics root
  producerUses root
  bounded root
  privacy root
  citationReplay root
  filesystemReadOnly root
  IO.println "native synaptic index checks passed: atomic delta, idempotence, bounded reads, source invalidation, private usage and cross-chat reuse"

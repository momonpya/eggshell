module

public import Eggshell.Codex.Install

@[expose] public section

namespace Eggshell.WarmTests
open Lean Plugin

def check (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

def configure (path database : System.FilePath) (command : List String) : IO Unit :=
  IO.FS.writeFile path ("default = \"work\"\nsemantic_matcher = " ++ (toJson command).compress ++
    "\n[eggs]\nwork = " ++ (toJson database.toString).compress ++
    "\n[profiles.work]\nread = [\"work\"]\nwrite = \"work\"\n")

def cli (binary root config : System.FilePath) (arguments : List String) : IO Json := do
  let result ← IO.Process.output {
    cmd := binary.toString, args := #["egg"] ++ arguments.toArray
    cwd := some root.toString
    env := #[("EGGSHELL_CONFIG", some config.toString), ("CODEX_THREAD_ID", none),
      ("EGGSHELL_DATA_ROOT", some (root / "runtime").toString), ("HF_HUB_OFFLINE", some "1")] }
  unless result.exitCode == 0 do throw (IO.userError result.stderr)
  IO.ofExcept (Json.parse result.stdout)

def firstDatabase (response : Json) : IO Json := do
  let rows ← IO.ofExcept (response.getObjValAs? (List Json) "databases" |>.mapError
    (fun error => s!"missing CLI databases in {response.compress}: {error}"))
  let some row := rows.head? | throw (IO.userError "missing CLI database result")
  pure row

def nat (json : Json) (field : String) : IO Nat :=
  IO.ofExcept (json.getObjValAs? Nat field)

def records (options : SearchProvider.Options) : IO (List (String × FileSystem.ReadVersion)) := do
  let entries := ((← (options.cache / "vectors").readDir).toList.filter (·.fileName.endsWith ".json"))
    |>.mergeSort (fun a b => a.fileName ≤ b.fileName)
  entries.mapM fun entry => do
    pure (entry.fileName, ← FileSystem.readVersion (← FileSystem.openRead entry.path.toString))

def ranking (snapshot : DB.PageMap.Snapshot) (command : List String) : IO Json := do
  let documents ← Persistence.Store.searchDocuments snapshot
  let some found ← SemanticMatcher.nominateIndexed command "kernel realtime clock observation" documents [] []
      (fun document index => Persistence.Store.readSearchWindow snapshot document index.val) |
    throw (IO.userError "warm transport fixture could not score its complete corpus")
  let signature := fun (rows : List (SemanticMatcher.IndexedNomination documents)) =>
    rows.map fun row => (row.document.owner, row.indices)
  pure (Json.mkObj [("order", toJson found.order.indices),
    ("related", toJson (signature found.related)), ("ranking", toJson (signature found.ranking))])

def scenario (temporary : System.FilePath) : IO Unit := do
  let root ← IO.FS.realPath temporary
  let binary := (← IO.appPath).withFileName "eggshell"
  let command := [binary.toString, "search-provider", "--mode", "hybrid", "--threshold", "0",
    "--model-cache", (MiniLM.layout (← Paths.installRoot)).models.toString]
  let database := root / "original.egg"
  let config := root / "fixture.toml"
  configure config database command
  let text := String.intercalate "\n" ((List.range 210).map fun index =>
    s!"clock {index}: kernel realtime 調査 src/clock{index}.c original source window and measurement")
  let pending : PendingTurn := {
    sessionId := "warm-fixture", turnId := "initial", cwd := root.toString
    prompt := text, profile := "work", semanticMatcher := some command
    read := [database.toString], write := some database.toString, handoffChars := 24000
    projection := .automatic, finalMessage := some "original observed clock result" }
  let _ ← NativePublication.run pending database false
  let snapshot ← DB.PageMap.pin database
  let options ← Warm.options snapshot command
  let initial ← Warm.inspect snapshot options
  check (initial.coverage.windows > 32 && initial.coverage.missing == initial.coverage.windows)
    "warm fixture did not require multiple bounded batches"
  let head ← IO.FS.readFile (database / "head")
  let cold ← firstDatabase (← cli binary root config ["doctor"])
  check (cold.getObjValD "state" == .str "cold" && !(← (database / "derived").pathExists))
    "doctor hid cold coverage or created cache state"
  let first ← firstDatabase (← cli binary root config ["warm", "work"])
  let total ← nat (first.getObjValD "after") "windows"
  check ((← nat first "requested") == total && (← nat first "batches") == (total + 31) / 32 &&
      (← nat (first.getObjValD "after") "valid") == total &&
      (← records options).length == total && (← IO.FS.readFile (database / "head")) == head)
    "cold warm skipped a live key, generated extra overlapping windows or changed graph facts"
  let originalRecords ← records options
  let checkpointTarget : IndexTarget := {owner := DB.Sidecar.Owner.ofSnapshot snapshot, command}
  let _ ← DB.PageMap.withWriter snapshot fun writer => do
    writer.put "memo:warm-test" (some "derived-only".toUTF8)
    Persistence.Store.writeChange writer ⟨[],[],false⟩
  let memoOnly ← DB.PageMap.pin database
  check (memoOnly.head.revision > snapshot.head.revision && !(← Warm.required checkpointTarget memoOnly))
    "a query memo publication invalidated the source-window warm checkpoint"
  let unavailable := "/missing-numerical-provider" :: command.drop 1
  configure config database unavailable
  let repeated ← firstDatabase (← cli binary root config ["warm"])
  check ((← nat repeated "requested") == 0 && (← nat repeated "batches") == 0 &&
      (← records options) == originalRecords)
    "already warm data started an unavailable provider or rewrote a valid record"
  configure config database command
  let _ ← NativePublication.run {pending with
    turnId := "new-window", prompt := "distinct monotonic timer change"
    finalMessage := some "new observed monotonic timer result"} database false
  let updated ← DB.PageMap.pin database
  let delta ← Warm.inspect updated options
  check (delta.coverage.valid == total && delta.coverage.missing > 0 &&
      (← Warm.required checkpointTarget updated))
    "an appended window invalidated existing cached source windows"
  let added ← firstDatabase (← cli binary root config ["warm"])
  let appendedRecords ← records options
  check ((← nat added "requested") == delta.coverage.missing &&
      originalRecords.all appendedRecords.contains)
    "incremental warm re-encoded retained source windows"
  let some damaged := originalRecords.head? | throw (IO.userError "missing warm cache fixture")
  IO.FS.writeFile (options.cache / "vectors" / damaged.1) "damaged vector"
  let broken ← firstDatabase (← cli binary root config ["doctor"])
  check (broken.getObjValD "state" == .str "invalid" &&
      (← nat (broken.getObjValD "coverage") "invalid") == 1)
    "doctor counted a damaged hint as usable coverage"
  let repaired ← firstDatabase (← cli binary root config ["warm", "--verify"])
  check ((← nat repaired "requested") == 1 && (← Warm.inspect updated options).needed.isEmpty)
    "warm did not repair precisely the damaged source window"
  let changed ← Warm.inspect updated {options with model := "different-model"}
  check (changed.coverage.valid == 0 && changed.coverage.missing == changed.coverage.windows)
    "a model change reused a foreign model's numerical hints"
  let expected ← ranking updated command
  let imported := root / "imported.egg"
  let copy ← IO.Process.output {cmd := "cp", args := #["-R", database.toString, imported.toString]}
  check (copy.exitCode == 0) "DB-only import fixture copy failed"
  IO.FS.removeDirAll (imported / "derived")
  let importedConfig := root / "imported.toml"
  configure importedConfig imported command
  let warmedImport ← firstDatabase (← cli binary root importedConfig ["warm", imported.toString])
  let importedSnapshot ← DB.PageMap.pin imported
  check ((← nat warmedImport "requested") == delta.coverage.windows &&
      (← ranking importedSnapshot command) == expected)
    "DB-only warm did not reproduce complete ranking and evidence positions"
  let documents ← Persistence.Store.searchDocuments updated
  let some removed := (documents.mergeSort (fun a b => a.windows.length ≥ b.windows.length)).head? |
    throw (IO.userError "missing root-removal fixture")
  let _ ← DB.PageMap.withWriter updated fun writer => Persistence.Store.removeRoot writer removed.owner
  let reducedSnapshot ← DB.PageMap.pin database
  let reduced ← Warm.inspect reducedSnapshot options
  check (reduced.coverage.windows < delta.coverage.windows && reduced.needed.isEmpty &&
      (← records options).length > reduced.coverage.windows && (← Warm.required checkpointTarget reducedSnapshot))
    "retired source windows remained in doctor's live coverage denominator"
  IO.println s!"PASS native warm/doctor: {total} exact windows, bounded batches, no-provider repeat, append-only difference, corruption/model checks, DB-only rank/evidence reproduction and retired-window coverage"

/-- Reproduce a publisher coalescing a captured source with a query memo before
preparing it. Direct commits make the order independent of daemon timing. -/
def publicationGap (root : System.FilePath) : IO Unit := do
  let database := root / "publication-gap.egg"
  let binary ← IO.appPath
  let command := [binary.toString,"search-provider","--threshold","0"]
  let initial ← DB.PageMap.create database (Persistence.valueToJson (.text "fixture authority")).compress
  let publish := fun source name => do
    let (owner,_,_) ← DB.PageMap.withWriter source fun writer => do
      let intern : Persistence.Store.Intern := ⟨writer,← IO.mkRef {}⟩
      let value : Value := .apply .outcome (.semantic (.text ("inspect " ++ name))
        (.semantic (.text ("Original evidence for " ++ name)) .nil))
      let owner ← intern.root value
      Persistence.Store.writeChange writer ⟨[owner],[],false⟩
      pure owner
    return (← DB.PageMap.pin database,owner)
  let (older,_) ← publish initial "monotonic clock"
  let target : IndexTarget := ⟨DB.Sidecar.Owner.ofSnapshot older,command,.database⟩
  let _ ← Warm.runTarget older target
  let (captured,addedOwner) ← publish older "capture new cursor"
  check ((← WindowOwners.openShared? captured).isNone)
    "older preparation was used across a real source change"
  let _ ← DB.PageMap.withWriter captured fun writer => do
    writer.put "memo:after-capture" (some "derived-only".toUTF8)
    Persistence.Store.writeChange writer ⟨[],[],false⟩
  let coalesced ← DB.PageMap.pin database
  let _ ← Warm.runTarget coalesced target
  check (coalesced.head.revision == captured.head.revision + 1 &&
      (← SourceDelta.sameSources captured coalesced.head) &&
      (← SourceDelta.sameSources coalesced captured.head) &&
      !(← SourceDelta.sameSources captured coalesced.head 0) &&
      !(← SourceDelta.sameSources older coalesced.head))
    "memo-only later preparation was confused with an original change or exceeded its bound"
  let forged := {coalesced.head with bytes := coalesced.head.bytes+1}
  check (!(← SourceDelta.sameSources captured forged))
    "an unretained later source extent certified readiness"
  let some prepared ← WindowOwners.openShared? captured |
    throw (IO.userError "pinned source could not open window owners prepared across a memo")
  check (prepared.manifest.source == coalesced.head &&
      !(← Warm.required target captured) &&
      !(← Synapses.Build.required captured .database))
    "the pinned source did not borrow the saved lexical, numerical, and synaptic views"
  let query := "capture new cursor original evidence"
  let some pinned ← KeyedSearchClient.nominate command #[captured] query (inWorker := pure true) |
    throw (IO.userError "keyed semantic search failed on the pinned source")
  let some latest ← KeyedSearchClient.nominate command #[coalesced] query (inWorker := pure true) |
    throw (IO.userError "keyed semantic search failed on the prepared source")
  check (pinned.ranked.map (·.choice) == latest.ranked.map (·.choice) &&
      pinned.related.map (·.choice) == latest.related.map (·.choice) &&
      pinned.related.any (fun row => row.choice.owner == addedOwner && !row.choice.windows.isEmpty))
    "keyed semantic search lost original windows when borrowing the later view"
  let (further,_) ← publish coalesced "separate source change"
  check (!(← SourceDelta.sameSources captured further.head) &&
      (← SourceDelta.sameSources captured coalesced.head) &&
      (← WindowOwners.openShared? further).isNone)
    "a subsequent real source change passed the neutral-lineage check"
  IO.println "PASS coalesced warm: checked later view, identical numerical nominations, original window retained, foreign extents and real changes rejected"

/-- Installing an immutable file must not leave a second name whose removal
changes its ReadVersion after another process has opened the winner. -/
def immutableRegistration (root : System.FilePath) : IO Unit := do
  let path := root / "registration"
  let bytes := "same registration".toUTF8
  let installed ← IO.mkRef (none : Option FileSystem.ReadVersion)
  FileSystem.immutableBytesWith path bytes fun phase => do
    if phase == .installed then
      let version ← FileSystem.readVersion (← FileSystem.openRead path.toString)
      installed.set (some version)
      FileSystem.immutableBytes path bytes
      check (!(← root.readDir).any (FileSystem.isPublicationTemporary ·.fileName))
        "installed file still has a temporary alias"
  let version ← FileSystem.readVersion (← FileSystem.openRead path.toString)
  check ((← installed.get) == some version) "registration changed during cleanup"
  let refused ← try
    FileSystem.immutableBytes path "peer registration".toUTF8
    pure false
  catch _ => pure true
  check (refused && (← IO.FS.readBinFile path) == bytes) "conflicting registration overwrote the winner"

def concurrentPreparation (root : System.FilePath) : IO Unit := do
  immutableRegistration root
  let db := root / "project.egg"
  let cmd := [(← IO.appPath).toString,"search-provider","--mode","lexical"]
  let save := fun (name : String) => do
    let pending : PendingTurn := {
      sessionId := name, turnId := name, cwd := root.toString, prompt := "read " ++ name,
      profile := "work", semanticMatcher := none, read := [db.toString], write := some db.toString,
      handoffChars := 24000, projection := .automatic, finalMessage := some ("result " ++ name)}
    let _ ← NativePublication.run pending db false
    DB.PageMap.pin db
  let initial ← save "a"
  let _ ← Warm.run initial cmd
  let some old ← Synapses.ObservedOperationCache.shared? initial |
    throw (IO.userError "missing initial operations")
  let sidecar := DB.Sidecar.ofSnapshot initial
  let lane := sidecar.directory / indexDrainName initial.head.identity .database
  let some next ← withIndexDrainClaim lane (do
    check (← withIndexDrainClaim lane (pure ())).isNone "duplicate background admission"
    let next ← save "b"
    let some prior ← Synapses.ObservedOperationCache.shared? initial |
      throw (IO.userError "reader lost its pinned view during publication")
    check (old.index.head == prior.index.head && next.head.revision > initial.head.revision)
      "preparation excluded a source writer or changed a pinned reader"
    pure next) | throw (IO.userError "cannot enter fixture lane")
  let _ ← Synapses.Build.refresh next .database
  let some refused ← DB.Sidecar.claim? (sidecar.directory / "index.guard") (do
    try
      let _ ← Synapses.ObservedOperationCache.refresh next .database root
      pure false
    catch e => pure (e.toString == DB.Sidecar.indexBusy)) |
      throw (IO.userError "cannot hold component claim")
  check refused "operation publication bypassed its DB's component claim"
  -- Two commands can start on different heads. Both must use the latest
  -- source after admission. A callback with the old snapshot cannot rewind it.
  let gate ← IO.Promise.new (α := Unit)
  let jobs ← #[initial,next].mapM fun snapshot => IO.asTask (do
    let _ ← IO.wait gate.result?
    Warm.run snapshot cmd) .dedicated
  gate.resolve ()
  for job in jobs do
    let result ← IO.ofExcept (← IO.wait job)
    check (result.after.revision == next.head.revision) "warm did not re-pin after admission"
  let some current ← Synapses.ObservedOperationCache.shared? next |
    throw (IO.userError "concurrent warm did not publish the latest operations")
  check (current.manifest.source == next.head && (← DB.PageMap.pin db).head == next.head)
    "wrong operation head or a derived write mutated the source"
  IO.println "PASS immutable registration, pinned reads, concurrent source append and explicit preparation"

def run : IO Unit := do
  let some data ← IO.getEnv "EGGSHELL_DATA_ROOT" |
    throw (IO.userError "warm tests require an isolated EGGSHELL_DATA_ROOT")
  check ((System.FilePath.mk data).isAbsolute &&
      (System.FilePath.mk data).normalize != (← Paths.installRoot) / "share" / "eggshell" / "plugin")
    "warm tests refuse to use installation state"
  IO.FS.withTempDir publicationGap
  IO.FS.withTempDir scenario

end Eggshell.WarmTests

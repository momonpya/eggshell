module

public import Eggshell.Worker
public import Eggshell.PluginHooks
public import Eggshell.IndexedObservation
public import tests.ResourceGuard
import Eggshell.ContractAudit

@[expose] public section
namespace FreshnessTests
open Lean Eggshell Eggshell.Plugin Eggshell.Storage

def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def reader (path contents : String) : ToolEvent := {
  name := "read_file", useId := "read-source",
  input := (Json.mkObj [("path", .str path)]).compress,
  response := (Json.str contents).compress }

def pending (cwd : String) (tool : ToolEvent) : PendingTurn := {
  sessionId := "fresh-seed", turnId := "turn", cwd,
  prompt := "Inspect the product limit", profile := "work", semanticMatcher := none,
  read := [], write := none, handoffChars := 24000, projection := .automatic, tools := [tool] }

def fingerprintTests (root : System.FilePath) : IO Unit := do
  for count in [0, 1, 4095, 4096, 4097, 8192] do
    let bytes := ByteArray.mk ((Array.range count).map (fun n => (n % 251).toUInt8))
    let path := root / "binary"
    IO.FS.writeBinFile path bytes
    let actual ← Freshness.fileFingerprint path ((← IO.monoMsNow) + 10000)
    check (actual == some (Freshness.fingerprint bytes)) "stream and captured fingerprint differ"
    check ((Freshness.fingerprint bytes).bytes == count) "fingerprint lost exact length"
  check ((← Freshness.fileFingerprint (root / "binary") 0).isNone)
    "expired work budget returned a partial digest as current"
  check ((← Freshness.fileFingerprint (root / "missing") ((← IO.monoMsNow) + 1000)).isNone)
    "unavailable dependency passed validation"
  check (Freshness.relativeName "/old" "/old/src/a" == some "src/a" &&
    Freshness.relativeName "/new" "./src/a" == some "src/a" &&
    (Freshness.relativeName "/old" "/older/src/a").isNone &&
    (Freshness.relativeName "/old" "../new/src/a").isNone)
    "portable path identity crossed a source boundary"
  let full := reader "src/a" "content"
  check ((Freshness.observed "/old" full.name full.input full.response).isSome)
    "complete file response did not produce evidence"
  check ((Freshness.observed "/old" "shell" full.input full.response).isNone &&
    (Freshness.observed "/old" full.name full.input "{\"content\":\"content\",\"truncated\":true}").isNone &&
    (Freshness.observed "/old" full.name "{\"path\":\"src/a\",\"limit\":10}" full.response).isNone)
    "incomplete or opaque dependency scope was certified"
  IO.println "PASS freshness: exact canonical pages, EOF, binary bytes, missing/expired checks and complete-scope admission"

def fileIdentityTests (root : System.FilePath) : IO Unit := do
  let path := root / "identity"
  let replacement := root / "replacement"
  IO.FS.writeFile path "version-one"
  IO.FS.writeFile replacement "version-two"
  let held ← FileSystem.openRead path.toString
  let before ← FileSystem.readVersion held
  let preserve ← IO.Process.output {cmd := "touch", args := #["-r", path.toString, replacement.toString]}
  check (preserve.exitCode == 0) "could not preserve replacement mtime"
  IO.FS.rename replacement path
  let after ← FileSystem.readVersion held
  let current ← FileSystem.readVersion (← FileSystem.openRead path.toString)
  check (!FileSystem.stableRead before after current 11)
    "same-size, same-mtime file replacement passed validation"
  check ((← FileSystem.readPage held 0 4096) == "version-one".toUTF8 &&
    (← FileSystem.readPage (← FileSystem.openRead path.toString) 0 4096) == "version-two".toUTF8)
    "descriptor reads silently switched to the replacement path"
  IO.FS.writeFile replacement "version-two"
  let original ← FileSystem.openRead path.toString
  let before ← FileSystem.readVersion original
  let preserve ← IO.Process.output {cmd := "touch", args := #["-r", path.toString, replacement.toString]}
  check (preserve.exitCode == 0) "could not retain original mtime"
  IO.FS.writeFile path "version-new"
  let restore ← IO.Process.output {cmd := "touch", args := #["-r", replacement.toString, path.toString]}
  check (restore.exitCode == 0) "could not restore original mtime"
  let after ← FileSystem.readVersion original
  check (!FileSystem.stableRead before after after 11)
    "in-place edit with restored mtime passed validation"
  let alias := root / "linked-parent"
  let linked ← IO.Process.output {cmd := "ln", args := #["-s", root.toString, alias.toString]}
  check (linked.exitCode == 0) "could not create ancestor-symlink fixture"
  check ((← Freshness.fileFingerprint (alias / "identity") ((← IO.monoMsNow) + 1000)).isNone)
    "source validation followed an ancestor symlink"
  let pipe := root / "pipe"
  let made ← IO.Process.output {cmd := "mkfifo", args := #[pipe.toString]}
  check (made.exitCode == 0) "could not create nonregular-file fixture"
  check ((← Freshness.fileFingerprint pipe ((← IO.monoMsNow) + 1000)).isNone)
    "nonregular file was certified"
  IO.FS.removeFile pipe
  IO.FS.removeFile alias
  IO.println "PASS freshness: descriptor identity, atomic replacement, restored mtime, symlink and FIFO rejection"

def compiled (cwd : String) (tool : ToolEvent) : IO (List Value × WorkGraph) := do
  let (values, _) ← IO.ofExcept (compileRoots (pending cwd tool) "shared.egg")
  pure (values, WorkGraph.fromValues values)

def discover (values : List Value) (graph : WorkGraph) (cwd : String)
    (tool : ToolEvent) (verification : Option Freshness.Certificate) : IO Matcher.Discovery := do
  let current := canonicalToolWork tool
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer graph
  let some result := Matcher.discoverIn? LogicalText.logicalNormalizer (.text current)
    values [] graph corpus current none {} true true
    (SourceBoundary.policy cwd current true verification) |
      throw (IO.userError "freshness discovery failed")
  pure result

def sourceTests (root : System.FilePath) : IO Unit := do
  let old := root / "original"
  let moved := root / "relocated"
  IO.FS.createDirAll (old / "src")
  IO.FS.createDirAll (moved / "src")
  let contents := "CURRENT_LIMIT_IS_TEN\n時計 source\n"
  IO.FS.writeFile (old / "src/limits.h") contents
  IO.FS.writeFile (moved / "src/limits.h") contents
  let tool := reader "src/limits.h" contents
  let (values, graph) ← compiled old.toString tool
  for cwd in [old, moved] do
    let verified ← SourceBoundary.inspectCurrent cwd.toString (canonicalToolWork tool) 10000
    let result ← discover values graph cwd.toString tool verified
    check (!(Matcher.extraction result).selection.completedUses.isEmpty)
      "unchanged portable file lost verified reuse"
    check ((renderAutomatic [] 24000 (canonicalToolWork tool) [] true true result).any (·.blocksCurrent))
      "verified native file failed to cover repeated Work"
  IO.FS.writeFile (moved / "src/limits.h") "CURRENT_LIMIT_IS_TWENTY\n"
  let changed ← SourceBoundary.inspectCurrent moved.toString (canonicalToolWork tool) 10000
  let foreign ← discover values graph moved.toString tool changed
  check foreign.hits.isEmpty "different product bytes crossed the portable source boundary"
  IO.FS.writeFile (old / "src/limits.h") "CURRENT_LIMIT_IS_TWENTY\n"
  let changed ← SourceBoundary.inspectCurrent old.toString (canonicalToolWork tool) 10000
  for verification in [changed, none] do
    let result ← discover values graph old.toString tool verification
    check (result.hits.all (·.retrieved) && result.view.localUnions.isEmpty &&
      (Matcher.extraction result).selection.completedUses.isEmpty)
      "stale or unverified context completed current Work after saturation"
    let text := (renderAutomatic [] 24000 (canonicalToolWork tool) [] true true result).map (·.text) |>.getD ""
    check (text.contains "CURRENT_LIMIT_IS_TEN" && text.contains "Historical context")
      "stale data was erased or delivered without its validity status"
  IO.FS.removeFile (old / "src/limits.h")
  check ((← SourceBoundary.inspectCurrent old.toString (canonicalToolWork tool)).isNone)
    "deleted file remained current"
  IO.println "PASS freshness: relocation reuse, version separation, stale history retained, no unchecked completion or Local Union"

def referenceWriter (root : System.FilePath) : IO Unit := do
  let files : SessionFiles := {
    directory := root / "sessions" / "fresh-seed", state := root / "state",
    pending := root / "pending", lock := root / "lock" }
  let contents := String.ofList (List.replicate 4095 'a') ++ "時計\n\"evidence\"\\tail"
  let tool := reader "src/limits.h" contents
  DB.Database.withOpen (root / "native.db") fun db => do
    let store := db.objects.store
    let prepared ← IndexedObservation.prepare store "fresh-seed" "turn" "/repo" tool
    check prepared.freshness.isSome "native writer omitted the dependency certificate"
    let expected ← GraphCodec.writeValue store (← IO.mkRef {})
      (compileOperationOutcomes (.text "fresh-seed") (.text "turn") tool "/repo").2
    check ((← prepared.write store) == expected) "native compiler and direct writer disagree"
    let job := "00000000000000000000000000000001"
    let incoming := { (← files.ingressObjects) with directory := (← files.ingressObjects).directory / job }
    let original := Json.mkObj [
      ("hook_event_name", .str "PostToolUse"), ("session_id", .str "fresh-seed"),
      ("turn_id", .str "turn"), ("tool_name", .str tool.name), ("tool_use_id", .str tool.useId),
      ("tool_input", ← IO.ofExcept (Json.parse tool.input)), ("tool_response", .str contents)]
    let raw ← DB.putBytes incoming.store original.compress.toUTF8
    let index ← JsonFields.scan incoming.store raw hookFieldKeys
    let receipt ← storeHookReceipt files tool.useId ⟨raw, job⟩ (some index)
    let streamed ← IndexedObservation.prepareReceipt store files receipt "fresh-seed" "turn" "/repo"
    check (streamed.freshness == prepared.freshness && (← streamed.write store) == expected)
      "streaming capture changed freshness, Unicode, escaping or native identity"
    let source : DB.MemoryIndex.Source := ⟨"native", "src/limits.h", none⟩
    let saved ← IndexedObservation.saveReceipt db files receipt "fresh-seed" "turn" "/repo" source
    check (saved == expected &&
      (← IndexedObservation.saveReceipt db files receipt "fresh-seed" "turn" "/repo" source) == saved)
      "checkpointed DB save/replay dropped the certificate"
  IO.println "PASS freshness: native and streamed writer exact identity, Unicode page boundary, DB publication and replay"

def workerTest (root : System.FilePath) : IO Unit := do
  let cwd := root / "worker"
  IO.FS.createDirAll cwd
  let text := "WORKER_CURRENT_LIMIT_10"
  IO.FS.writeFile (cwd / "limits.h") text
  let tool := reader "limits.h" text
  let target := root / "worker.egg"
  let saved := pending cwd.toString tool
  let files ← sessionFiles saved.sessionId
  FileSystem.durableDirectory files.directory
  let _ ← IndexedAuthority.create target
  let published ← IndexedAuthority.withChat target saved.sessionId fun db =>
    IndexedTurn.save db files saved target.toString .checkpoint
  check (!published.observations.isEmpty)
    "native freshness fixture did not publish its observation"
  let request : Worker.Search := {
    pending := {pending cwd.toString tool with
      sessionId := "fresh-worker", tools := [], read := [target.toString]},
    state := {profile := "work"}, work := canonicalToolWork tool, enforce := true }
  let some first ← Worker.search request | throw (IO.userError "valid file produced no handoff")
  check (first.blocksCurrent && !first.validity.isEmpty && first.validity.all (·.current))
    "real worker did not recheck a valid file and record its validity"
  IO.FS.writeFile (cwd / "limits.h") "WORKER_CURRENT_LIMIT_20"
  let changed ← Worker.search request
  check (!changed.any (·.blocksCurrent) && changed.any (·.text.contains "Historical context"))
    "warm worker cache suppressed a changed file"
  let delivered := {request.state with
    deliveredGraphs := first.deliveredGraphs, validity := first.validity}
  let some notice ← Worker.search {request with state := delivered} |
    throw (IO.userError "delivery deduplication hid the invalidation")
  check (!notice.blocksCurrent && notice.deliveredGraphs.isEmpty &&
    notice.text.contains "earlier COVERED status" && !notice.text.contains text &&
    notice.validity.all (! ·.current))
    "invalidation repeated the body or retained current status"
  let now ← IO.monoMsNow
  let offer : DeliveryOffer := {
    id := "changed", stamp := {turn := "turn", epoch := delivered.epoch, deadline := now + 1000},
    graphs := notice.deliveredGraphs, text := notice.text, reason := notice.reason,
    validity := notice.validity }
  let unacknowledged := acceptOffer delivered "wrong-turn" now offer
  check (unacknowledged.validity == delivered.validity)
    "a stale delivery receipt consumed the invalidation"
  let acknowledged := acceptOffer delivered "turn" now offer
  check ((← Worker.search {request with state := acknowledged}).isNone)
    "acknowledged invalidation was repeated"
  IO.FS.writeFile (cwd / "limits.h") text
  let some restored ← Worker.search {request with state := acknowledged} |
    throw (IO.userError "restored source did not update its delivered status")
  check (!restored.blocksCurrent && restored.text.contains "source rechecked" &&
    restored.validity.all (·.current)) "restoration lost its receipt or re-armed a checkpoint"
  let restoredState := {acknowledged with
    validity := DeliveryValidity.merge acknowledged.validity restored.validity}
  IO.FS.removeFile (cwd / "limits.h")
  check (!(← Worker.search request).any (·.blocksCurrent)) "warm worker cache suppressed a missing file"
  check ((← Worker.search {request with state := restoredState}).any (·.text.contains "earlier COVERED status"))
    "the second invalidation was hidden by the first receipt"
  IO.println "PASS freshness: actual worker, warm cache, invalidation/restoration, body deduplication, acknowledgement and repeated transitions"

def legacyDeliveryTest (root : System.FilePath) : IO Unit := do
  let legacyOffer := Json.mkObj [
    ("id", .str "legacy"), ("stamp", toJson ({turn := "turn", epoch := 1, deadline := 100} : RequestStamp)),
    ("graphs", toJson (["g:old"] : List String)), ("text", .str "old evidence"), ("reason", .str "old")]
  let state := toJson ({profile := "work", epoch := 1} : ThreadState)
  let fields ← IO.ofExcept state.getObj?
  let legacy := (Json.mkObj (fields.toList.filter (fun field => field.1 != "validity"))).setObjVal!
    "offers" (.arr #[legacyOffer])
  let path := root / "legacy-state.json"
  IO.FS.writeFile path legacy.compress
  let some loaded ← (readJson? path stateJsonDefaults : IO (Option ThreadState)) |
    throw (IO.userError "legacy state disappeared")
  check (loaded.validity.isEmpty && loaded.offers.length == 1 && loaded.offers.all (·.validity.isEmpty))
    "legacy delivery state could not migrate without losing receipt fences"
  let malformed := legacyOffer.setObjVal! "validity" (.str "bad")
  check ((fromJson? malformed : Except String DeliveryOffer).toOption.isNone)
    "malformed validity metadata was silently accepted"
  let graph := "graph"
  let mut status : List DeliveryValidity.Notice := []
  for n in List.range 32 do
    status := DeliveryValidity.update status ⟨graph, n % 2 == 0⟩
  check (status.length == 1) "status transitions grew delivery state with historical versions"
  IO.println "PASS freshness: legacy receipt migration, strict metadata and constant state across validity transitions"

end FreshnessTests

def main : IO UInt32 := do
  Eggshell.TestResources.requireFixture 49152 192
  let some root ← IO.getEnv "EGGSHELL_DATA_ROOT" |
    throw (IO.userError "freshness tests require isolated EGGSHELL_DATA_ROOT")
  let root := System.FilePath.mk root
  unless root.isAbsolute && root.toString.contains "freshness-test" do
    throw (IO.userError "freshness tests require an absolute freshness-test directory")
  Eggshell.FileSystem.durableDirectory root
  try
    FreshnessTests.fingerprintTests root
    FreshnessTests.fileIdentityTests root
    FreshnessTests.sourceTests root
    FreshnessTests.referenceWriter root
    FreshnessTests.workerTest root
    FreshnessTests.legacyDeliveryTest root
    pure 0
  finally IO.FS.removeDirAll root

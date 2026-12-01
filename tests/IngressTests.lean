module

public import Eggshell.PluginHooks
public import Eggshell.IndexedObservation
public import tests.ResourceGuard
public meta import Lean

public section
namespace IngressTests
open Lean Eggshell Eggshell.Plugin Eggshell.Storage Ingress

run_meta do
  for name in #[``Prefix.pull_bound, ``Prefix.pull_exact, ``Prefix.pull_position,
      ``Prefix.pull_valid, ``accumulate_exact, ``accumulate_bound,
      ``Progress.valid_counts, ``Progress.complete_size] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

run_meta do
  for name in #[``JsonFields.assign_keys, ``JsonFields.assign_size, ``JsonFields.assign_last,
      ``JsonFields.assign_other, ``JsonFields.collect_exact, ``JsonFields.collect_size,
      ``JsonFields.Probe.append_none, ``JsonFields.Probe.append_exact,
      ``JsonFields.no_array_trailing_comma, ``JsonFields.no_object_trailing_comma,
      ``JsonFields.no_root_suffix, ``JsonFields.push_finishes_parent,
      ``JsonFields.cappedDigit_bound, ``JsonFields.cappedDigit_exact,
      ``JsonFields.asciiEnd_between, ``JsonFields.asciiEnd_progress] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

private def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def reader (bytes : ByteArray) (fragment : Nat) (offset : IO.Ref Nat) : USize → IO ByteArray := fun requested => do
  let start ← offset.get
  let stop := min bytes.size (start + min fragment requested.toNat)
  offset.set stop
  pure (bytes.extract start stop)

def capture (objects : Objects) (inbox : System.FilePath) (bytes : ByteArray)
    (fragment : Nat) (budget : Nat := 128) : IO Input := do
  let offset ← IO.mkRef 0
  receive objects inbox (reader bytes fragment offset) budget

def rawHook : Json := Json.mkObj [
  ("hook_event_name", .str "PostToolUse"), ("session_id", .str "ingress-chat"),
  ("turn_id", .str "turn"), ("tool_name", .str "shell"), ("tool_use_id", .str "probe"),
  ("cwd", .str "/release/v2"), ("tool_input", Json.mkObj [("command", .str "cat src/時計.c")]),
  ("tool_response", Json.mkObj [("output", .str
    (String.ofList (List.replicate 5000 'x') ++ "\n時計 \\\" quoted\n")),
    ("values", .arr #[.null, .bool true, .num (-125)] )])]

def smallAndFragments (objects : Objects) (inbox : System.FilePath) : IO Unit := do
  let small ← capture objects inbox "{\"message\":\"時計\"}".toUTF8 1
  check small.reference?.isNone "small input unnecessarily created an ingress job"
  check ((← decode objects small).getObjValD "message" == .str "時計") "split UTF-8 was altered"
  let bytes := (" \n" ++ rawHook.compress ++ "\n ").toUTF8
  let mut previous : Option ObjectRef := none
  for fragment in [1, 3, 17, 1000] do
    let input ← capture objects inbox bytes fragment
    let some reference := input.reference? | throw (IO.userError "large input was kept resident")
    check ((← readComplete objects reference) == bytes && (← decode objects input) == rawHook)
      "chunked capture changed bytes or JSON interpretation"
    if let some before := previous then
      check (before == reference.root) "short reads changed canonical chunk boundaries"
    previous := some reference.root
    if let .stored completed := input then
      let progress ← IO.ofExcept (Json.parse (← IO.FS.readFile completed.checkpoint) >>= fromJson? (α := Progress))
      check (progress.valid && progress.complete == some reference.root && progress.bytes == bytes.size)
        "EOF publication did not bind the complete captured input"
    discard objects input
    check (!(← (← IO.ofExcept (reference.objects objects)).directory.pathExists))
      "discard left an exclusively owned capture directory"
  IO.println "PASS exact bounded ingress, split UTF-8, canonical fragments, complete marker and owned cleanup"

def interruption (objects : Objects) (inbox : System.FilePath) : IO Unit := do
  let bytes := rawHook.compress.toUTF8
  let offset ← IO.mkRef 0
  let failed ← try
    let _ ← receive objects inbox (reader bytes 31 offset) 128 (fun progress =>
      if progress.bytes ≥ objects.blockBytes && progress.complete.isNone then
        throw (IO.userError "injected capture interruption") else pure ())
    pure false
  catch _ => pure true
  check failed "capture interruption did not stop reception"
  let entries ← inbox.readDir
  check (entries.size == 1) "interruption lost or duplicated its recovery checkpoint"
  for entry in entries do
    let progress ← IO.ofExcept (Json.parse (← IO.FS.readFile entry.path) >>= fromJson? (α := Progress))
    check (progress.valid && progress.complete.isNone && progress.bytes > 0)
      "partial input was marked complete"
    let job := (entry.fileName.dropEnd 5).toString
    let owned := {objects with directory := objects.directory / job}
    let partialRoot ← owned.store.finish progress.frontier
    check ((← readComplete objects ⟨partialRoot, job⟩) == bytes.extract 0 progress.bytes)
      "durable partial input was not the exact received prefix"
    let resumeOffset ← IO.mkRef progress.bytes
    let complete ← owned.store.resumeFrom progress.frontier progress.bytes (reader bytes 7 resumeOffset)
    check ((← readComplete objects ⟨complete, job⟩) == bytes) "resuming a frozen source dropped/duplicated bytes"
    IO.FS.removeDirAll owned.directory
    IO.FS.removeFile entry.path
  IO.println "PASS interrupted capture retains exact durable prefix and resumes without missing/duplicate bytes"

def deferredReceipt : IO Unit := do
  let files ← sessionFiles "ingress-chat"
  let base ← files.ingressObjects
  let job := String.ofList (List.replicate 32 'e')
  let objects : Objects := {base with directory := base.directory / job, blockBytes := 256}
  let source ← DB.putBytes objects.store rawHook.compress.toUTF8
  let index ← JsonFields.scan objects.store source hookFieldKeys
  let receipt ← storeHookReceipt files "probe" ⟨source, job⟩ (some index)
  let missing := (Object.data (String.ofList (List.replicate 256 'x')).toUTF8).reference
  let path ← objects.path missing
  check (← path.pathExists) "deferred receipt fixture lacks a separate body leaf"
  let hidden := path.withExtension "temporarily-hidden"
  IO.FS.rename path hidden
  let prepared ← try
    let prepared ← ObservationRequest.prepare files receipt
    let expected ← IO.ofExcept (toolFromHook rawHook true)
    check ((← prepared.work ()) == canonicalToolWork expected)
      "reference request changed invocation or opened unrelated response bytes"
    let some evidence := prepared.evidence | throw (IO.userError "captured response lost its evidence capability")
    let failed ← try let _ ← evidence (); pure false catch _ => pure true
    check failed "missing demanded evidence became an empty successful result"
    pure prepared
  finally IO.FS.rename hidden path
  let some evidence := prepared.evidence | throw (IO.userError "missing deferred evidence")
  let some expected ← evidence () | throw (IO.userError "repaired evidence was cached as absent")
  let original ← IO.ofExcept (toolFromHook rawHook true)
  let reference := Matcher.compile LogicalText.logicalNormalizer (canonicalJson original.response)
  check (decide (expected.logical = reference.logical))
    "deferred receipt changed the original canonical evidence pattern"
  IO.FS.rename path hidden
  try
    let some repeated ← evidence () | throw (IO.userError "completed evidence was lost")
    check (decide (repeated.logical = expected.logical)) "cached evidence changed or reread its body"
  finally IO.FS.rename hidden path
  let denied := {objects.store with get := fun _ => throw (IO.userError "oversized field opened source")}
  let bounded ← try
    let _ ← index.read denied "tool_response" (some 16)
    pure false
    catch error => pure (error.toString.contains "needs streaming interpretation")
  check bounded "oversized query field read source or became truncated evidence"
  IO.println "PASS deferred native receipt: invocation survives unavailable response pages, demanded failure propagates, recovery is retried, completed pattern is reused without reads and oversized fields are rejected before source IO"

def nativeReceipt : IO Unit := do
  let objects ← ingressObjects
  let inbox ← ingressInbox
  let files ← sessionFiles "ingress-chat"
  let input ← capture objects inbox rawHook.compress.toUTF8 19
  let some reference := input.reference? | throw (IO.userError "receipt fixture did not spill")
  let (decoded, index) ← decodeHookInput objects input
  check (index.isSome && !(decoded.getObjVal? "tool_response").isOk &&
    !(decoded.getObjVal? "tool_input").isOk) "terminal body was expanded by hook decoding"
  let (control, retained) ← captureTerminalOwned decoded (some reference) index
  check retained "chunked capture was not transferred to a durable receipt"
  check (control.getObjValD "tool_input" == .null && control.getObjValD "tool_response" == .null)
    "large payload crossed the manager control channel"
  let receipt ← IO.ofExcept (control.getObjValAs? ToolReceipt "_eggshell_tool_receipt")
  check (receipt.bytes < 1024) "chunked receipt materialized the hook again"
  let expected ← IO.ofExcept (toolFromHook rawHook true)
  let actual ← loadToolReceipt files receipt
  check (decide (expected = actual) && decide
    ((compileOperationOutcomes (.text "ingress-chat") (.text "turn") expected "/release/v2").2 =
     (compileOperationOutcomes (.text "ingress-chat") (.text "turn") actual "/release/v2").2))
    "chunk-backed receipt changed native Work, Outcome or Exact occurrence"
  let source : DB.MemoryIndex.Source := ⟨"hook", "/release/v2/src/時計.c", some "v2"⟩
  let indexDirectory := files.directory / "receipt-index.db"
  let expectedRoot ← DB.Database.withOpen indexDirectory fun indexed => do
    let _ ← indexed.create
    let store := indexed.objects.store
    let prepared ← IndexedObservation.prepareReceipt store files receipt "ingress-chat" "turn" "/release/v2"
    let native := (compileOperationOutcomes (.text "ingress-chat") (.text "turn") expected "/release/v2").2
    let expectedRoot ← GraphCodec.writeValue store (← IO.mkRef {}) native
    check ((← prepared.write store) == expectedRoot)
      "streamed receipt changed canonical native Work/Outcome/Exact identity"
    let base ← indexed.snapshot
    let (transaction, owner) ← IndexedObservation.append (DB.Transaction.begin base) source prepared
    let committed ← transaction.commit
    check (owner == expectedRoot && (← committed.tableGet "native-observations" owner.id) == some owner)
      "streamed receipt was not atomically indexed with its native owner"
    let replayed ← IndexedObservation.prepareReceipt store files receipt "ingress-chat" "turn" "/release/v2"
    let (replay, replayOwner) ← IndexedObservation.append (DB.Transaction.begin committed) source replayed
    check (replayOwner == owner && (← replay.commit).head == committed.head)
      "streamed receipt replay changed native identity or index generation"
    let mismatch := {receipt with useId := "another-operation"}
    let rejectedIdentity ← try
      let _ ← IndexedObservation.prepareReceipt store files mismatch "ingress-chat" "turn" "/release/v2"
      pure false
    catch _ => pure true
    check rejectedIdentity "reference receipt accepted another operation identity"
    let rejectedSession ← try
      let _ ← IndexedObservation.prepareReceipt store files receipt "another-session" "turn" "/release/v2"
      pure false
    catch _ => pure true
    check rejectedSession "reference receipt accepted another session identity"
    pure expectedRoot
  IO.FS.removeDirAll indexDirectory
  let capturedObjects ← IO.ofExcept (reference.objects objects)
  let temporarilyUnavailable := capturedObjects.directory.withFileName
    ((capturedObjects.directory.fileName.getD "capture") ++ "-unavailable")
  let durableDirectory := files.directory / "durable-receipt.db"
  -- Release the initializer's writer before the child acquires this chat.
  let initial ← DB.Database.withOpen durableDirectory (·.create)
  let childReceipt := files.directory / "index-child.json"
  let childReady := files.directory / "index-child-ready"
  writeJson childReceipt receipt
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString,
    args := #["index-child", childReceipt.toString, childReady.toString],
    stdin := .null, stdout := .null, stderr := .inherit }
  let reaped ← IO.mkRef false
  try
    let mut ready := false
    for _ in [:1500] do
      if ← childReady.pathExists then ready := true; break
      if (← child.tryWait).isSome then reaped.set true; break
      IO.sleep 10
    check ready "index child did not reach a durable page checkpoint"
    let busy ← DB.Database.withOpenOr durableDirectory (pure true) (fun _ => pure false)
    check busy "parent acquired the child's live writer"
    let visible ← DB.ReadView.withOpen durableDirectory (fun view => pure view.head)
    check (visible == initial) "private checkpoint exposed an incomplete generation to a reader"
    let killed ← IO.Process.output {cmd := "/bin/kill", args := #["-KILL", toString child.pid]}
    check (killed.exitCode == 0) "could not SIGKILL the index child"
    let _ ← child.wait
    reaped.set true
  finally
    unless ← reaped.get do
      try child.kill catch _ => pure ()
      let _ ← child.wait
      pure ()
  DB.Database.withOpen durableDirectory fun durable => do
    check ((← durable.head) == initial) "killed private indexing exposed an incomplete generation"
    -- Collection must reclaim the killed operation's scratch pages without
    -- deleting its last durable scanner/index checkpoint.
    let beforeCollection ← durable.session.writer.written.get
    for _ in [:64] do
      let _ ← durable.maintain 8 128
      pure ()
    IO.println s!"DIAG native receipt maintenance appended {(← durable.session.writer.written.get) - beforeCollection} bytes"
    let binding := IndexedObservation.receiptBinding receipt "ingress-chat" "turn" "/release/v2" source
    let savedRef ← durable.progress (IndexedObservation.receiptProgressKey initial binding)
    let some savedRef := savedRef | throw (IO.userError "missing durable native progress")
    let .record "eggshell.native.progress.v1" [_, jobRef] ← durable.objects.store.get savedRef |
      throw (IO.userError "invalid durable progress fixture")
    let progress ← DB.IndexProgress.read durable jobRef
    check (progress.stage == .body && progress.cursor.acquired == 4096)
      "progress did not restore the exact acquired body prefix"
    IO.FS.rename capturedObjects.directory temporarilyUnavailable
    try
      let resumed ← IO.mkRef false
      let beforePublication ← try
        let _ ← IndexedObservation.saveReceipt durable files receipt "ingress-chat" "turn" "/release/v2" source
          (fun job => do
            if !(← resumed.get) then
              check (job.stage == .body && job.cursor.acquired == 4096)
                "resume rescanned the original prefix"
              resumed.set true)
          (fun stage => if stage == .ready then throw (IO.userError "interrupt before index publication") else pure ())
        pure false
      catch _ => pure true
      check (beforePublication && (← resumed.get) && (← durable.head) == initial)
        "resume needed the original capture or exposed the uncommitted index"
      let afterPublication ← try
        let _ ← IndexedObservation.saveReceipt durable files receipt "ingress-chat" "turn" "/release/v2" source
          (publish := fun stage => if stage == .published then throw (IO.userError "interrupt after index publication") else pure ())
        pure false
      catch _ => pure true
      let committed ← durable.snapshot
      check (afterPublication && committed.head.generation == initial.generation + 1)
        "publication fault did not leave one complete durable generation"
      let completed ← IndexedObservation.saveReceipt durable files receipt "ingress-chat" "turn" "/release/v2" source
        (observe := fun _ => throw (IO.userError "completed replay restarted indexing"))
      check (completed == expectedRoot && (← durable.head) == committed.head &&
        (← committed.count DB.MemoryIndex.populationKey) == 1)
        "acknowledgement retry changed the native owner, corpus count, or generation"
      let term ← DB.putBytes durable.objects.store "quoted".toUTF8
      check ((← committed.count (DB.MemoryIndex.frequencyKey term)) == 1)
        "resumed receipt indexed a repeated prefix twice"
      let some completion ← committed.tableGet "native-receipts" binding |
        throw (IO.userError "missing committed receipt binding")
      let .record "eggshell.native.receipt.v1" [document, _] ← durable.objects.store.get completion |
        throw (IO.userError "invalid committed receipt binding")
      let revoked ← (← DB.MemoryIndex.retract (DB.Transaction.begin committed) document).commit
      let rejectedRevocation ← try
        let _ ← IndexedObservation.saveReceipt durable files receipt "ingress-chat" "turn" "/release/v2" source
        pure false
      catch _ => pure true
      check (rejectedRevocation && (← durable.head) == revoked.head)
        "completed-receipt replay resurrected a retracted observation"
    finally IO.FS.rename temporarilyUnavailable capturedObjects.directory
    IO.println s!"DIAG native receipt recovery cumulative appended {← durable.session.writer.written.get} bytes"
  IO.println "PASS native receipt publication: live writer exclusion, reader isolation, SIGKILL recovery, publication faults, replay and revocation"
  IO.FS.removeDirAll durableDirectory
  DB.Database.withOpen (files.directory / "rebase-receipt.db") fun rebaseDB => do
    let rebaseInitial ← rebaseDB.create
    let paused ← try
      let _ ← IndexedObservation.saveReceipt rebaseDB files receipt "ingress-chat" "turn" "/release/v2" source
        (fun job => if job.stage == .body && job.cursor.acquired > 0 then
          throw (IO.userError "interrupt before unrelated publication") else pure ())
      pure false
    catch _ => pure true
    check (paused && (← rebaseDB.head) == rebaseInitial)
      "interrupted private indexing changed the published head"
    let preserved ← DB.putBytes rebaseDB.objects.store "unrelated committed value".toUTF8
    let beforeRebase ← rebaseDB.snapshot
    let unrelated ← (← (DB.Transaction.begin beforeRebase).set "unrelated" (some preserved)).commit
    IO.FS.rename capturedObjects.directory temporarilyUnavailable
    try
      let rebased ← IndexedObservation.saveReceipt rebaseDB files receipt "ingress-chat" "turn" "/release/v2" source
      let afterRebase ← rebaseDB.snapshot
      check (rebased == expectedRoot && (← afterRebase.get "unrelated") == some preserved &&
        afterRebase.head.generation == unrelated.head.generation + 1)
        "stale progress overwrote another commit or required redecoding the absent capture"
    finally IO.FS.rename temporarilyUnavailable capturedObjects.directory
    acknowledged input
    if let .stored capture := input then
      check (!(← capture.checkpoint.pathExists)) "durable receipt left an unclaimed checkpoint"
    let reloaded ← loadToolReceipt files receipt
    check (decide (reloaded = expected)) "acknowledgement removed a receipt's data"
    let disabled : ThreadState := {profile := "work", enabled := false}
    writeJson files.state disabled
    let skipped ← capture objects inbox rawHook.compress.toUTF8 11
    let (_, owned) ← captureTerminalOwned (← decode objects skipped) skipped.reference?
    check (!owned) "disabled memory claimed a raw capture"
    discard objects skipped
    let source ← IO.ofExcept (reference.objects objects)
    let path ← source.path reference.root
    IO.FS.writeFile path "corrupt"
    let rejected ← try
      let _ ← loadToolReceipt files receipt
      pure false
    catch _ => pure true
    check rejected "corrupt chunked hook became a valid receipt"
    let rejectedReference ← try
      let _ ← IndexedObservation.prepareReceipt rebaseDB.objects.store files receipt "ingress-chat" "turn" "/release/v2"
      pure false
    catch _ => pure true
    check rejectedReference "corrupt chunked hook became a native reference input"
    IO.println "PASS captured receipt -> streamed native references -> atomic DB index, SIGKILL/page recovery, publication faults, exact identity, replay and ownership"

def fieldIndex (objects : Objects) : IO Unit := do
  let keys := ["z", "value", "missing", "a"]
  let cases := [
    "{}", " {\"z\":1,\"a\":null} ",
    "{\"z\":{\"nested\":[1,true,false,null,{}]},\"value\":\"時計\"}",
    "{\"z\":1,\"z\":2,\"value\":{},\"value\":false}",
    "{\"\\u007a\":\"first\",\"z\":\"last\"}",
    "{\"value\":\"\\uD83D\\uDE00 \\uD800x \\udfff \\uD800\\u0041\"}",
    "{\"value\":\"\\\\\\\"\\/\\b\\f\\n\\r\\t\",\"a\":-0.000100e+02}",
    "{\"value\":[1e-999999999999999999999,12e00,0E+1,-1e-5]}"]
  for raw in cases do
    let root ← DB.putBytes objects.store raw.toUTF8
    let expected ← IO.ofExcept (Json.parse raw)
    let indexed ← JsonFields.scan objects.store root keys
    check (indexed.valid && indexed.fields.map Prod.fst == keys) "invalid root-field index"
    let projected ← indexed.project objects.store keys
    for key in keys do
      check ((projected.getObjVal? key).toOption == (expected.getObjVal? key).toOption)
        "indexed field differs from native JSON parsing"
  for padding in [4082, 4083, 4084, 4085, 4086, 4087, 4088, 4089, 4090] do
    let raw := "{\"value\":\"" ++ String.ofList (List.replicate padding 'x') ++
      "時計\\uD83D\\uDE00\\n\"}"
    let root ← DB.putBytes objects.store raw.toUTF8
    let indexed ← JsonFields.scan objects.store root ["value"]
    let expected ← IO.ofExcept (Json.parse raw)
    check ((← indexed.read objects.store "value") == (expected.getObjVal? "value").toOption)
      "page boundary changed UTF-8 or escaped scalar"
  let longKey := String.ofList (List.replicate 5000 'x')
  let deep := String.join (List.replicate 128 "[") ++ "7" ++ String.join (List.replicate 128 "]")
  let large := "{\"value\":42,\"" ++ longKey ++ "\":\"" ++
    String.ofList (List.replicate 24000 'y') ++ "\",\"deep\":" ++ deep ++ "}"
  let root ← DB.putBytes objects.store large.toUTF8
  let indexed ← JsonFields.scan objects.store root ["value"]
  let unindexed ← try let _ ← indexed.read objects.store "not-indexed"; pure true catch _ => pure false
  check (!unindexed) "unindexed field was silently reported as absent"
  let reads ← IO.mkRef ([] : List ObjectRef)
  let observed := {objects.store with get := fun ref => do
    reads.modify (ref :: ·)
    objects.get ref}
  check ((← indexed.read observed "value") == some (.num 42)) "long key/deep body changed requested field"
  let opened ← reads.get
  let mut openedBytes := 0
  for ref in opened do
    if let .data bytes ← objects.get ref then openedBytes := openedBytes + bytes.size
  check (openedBytes ≤ objects.blockBytes && openedBytes < root.bytes)
    "selected read restored unselected body chunks"
  let invalid := ["", "{", "{\"z\":", "{\"z\":1,}", "{\"z\":[1,]}",
    "{\"z\":[1 2]}", "{\"z\":01}", "{\"z\":-}", "{\"z\":1.}",
    "{\"z\":1e+}", "{\"z\":1e18446744073709551617}", "{\"z\":truefalse}",
    "{\"z\":\"\\x\"}", "{\"z\":\"\\u00xz\"}", "{\"z\":\"bad\ntext\"}",
    "{\"z\":[1}}", "{\"z\":1}{\"a\":2}", "{\"ignored\":[false,]}"]
  for raw in invalid do
    check (!(Json.parse raw).isOk) "invalid fixture is accepted by native parser"
    let root ← DB.putBytes objects.store raw.toUTF8
    let accepted ← try let _ ← JsonFields.scan objects.store root keys; pure true catch _ => pure false
    check (!accepted) "invalid unselected JSON was accepted"
  for suffix in [ByteArray.mk #[0x80], ByteArray.mk #[0xc0, 0xaf], ByteArray.mk #[0xf4, 0x90, 0x80, 0x80]] do
    let root ← DB.putBytes objects.store ("{\"ignored\":\"".toUTF8 ++ suffix ++ "\"}".toUTF8)
    let accepted ← try let _ ← JsonFields.scan objects.store root keys; pure true catch _ => pure false
    check (!accepted) "invalid unselected UTF-8 was accepted"
  IO.println "PASS native field equivalence, duplicate/escaped keys, surrogates, bounded selected reads, deep nesting and invalid skipped bodies"

end IngressTests

def main (args : List String) : IO UInt32 := do
  try
    Eggshell.TestResources.requireFixture 49152 256
    if let ["index-child", receiptPath, marker] := args then
      let files ← Eggshell.Plugin.sessionFiles "ingress-chat"
      let some receipt ← (Eggshell.Plugin.readJson? (.mk receiptPath) :
          IO (Option Eggshell.Plugin.ToolReceipt)) | throw (IO.userError "missing child receipt")
      return ← Eggshell.DB.Database.withOpen (files.directory / "durable-receipt.db") fun db => do
        let source : Eggshell.DB.MemoryIndex.Source := ⟨"hook", "/release/v2/src/時計.c", some "v2"⟩
        let _ ← Eggshell.Plugin.IndexedObservation.saveReceipt db files receipt "ingress-chat" "turn" "/release/v2" source
          (fun job => do
            if job.stage == .body && job.cursor.acquired > 0 then
              Eggshell.FileSystem.atomicBytes (.mk marker) "checkpointed".toUTF8
              repeat IO.sleep 100)
        return 0
    unless args.isEmpty do throw (IO.userError "unexpected ingress test arguments")
    let some root ← IO.getEnv "EGGSHELL_DATA_ROOT" |
      throw (IO.userError "ingress tests require isolated EGGSHELL_DATA_ROOT")
    let directory := System.FilePath.mk root
    unless directory.isAbsolute && directory.toString.contains "ingress-test" do
      throw (IO.userError "ingress tests require an absolute ingress-test directory")
    if ← directory.pathExists then IO.FS.removeDirAll directory
    let objects : Eggshell.Storage.Objects := ⟨directory / "fixture-objects", 1024⟩
    let inbox := directory / "fixture-inbox"
    IngressTests.smallAndFragments objects inbox
    IngressTests.interruption objects inbox
    IngressTests.fieldIndex objects
    IngressTests.deferredReceipt
    IngressTests.nativeReceipt
    IO.FS.removeDirAll directory
    pure 0
  catch error =>
    IO.eprintln s!"FAIL {error}"
    pure 1

module

public import Eggshell.Codex.Install
public import Eggshell.Retrieval.SearchProvider
import Eggshell.Proofs.ContractAudit
public import Eggshell.Retrieval.Vector.KeyedSearchProvider
public import Eggshell.Retrieval.Vector.Numerical
public import Eggshell.DB.PublicationService
public import tests.unit.PageDBTests
public import tests.unit.SourceEvidenceTests
public import tests.unit.SourceObservationTests
public import tests.proofs.EqualityDependencyTests
public import tests.unit.ReadOnlyCacheTests
public import tests.unit.DatabaseIndexTests
public import tests.unit.TimeoutRecoveryTests
public import tests.unit.WarmTests
public import tests.unit.SemanticDeadlineTests
import tests.proofs.KernelFixtures
import tests.proofs.MatcherFixtures
public import tests.proofs.Blake3Fixtures
import tests.proofs.ProofBoundaryAudit
public import tests.proofs.MemoReplayTests
public import tests.unit.HookTests

@[expose] public section

open Eggshell Eggshell.Plugin Eggshell.TestOracle

def testIncompleteSearchDelivery : IO Unit := do
  check (Plugin.Daemon.rpcDeadline 1000 (some 29850) == 29850 &&
      Plugin.Daemon.rpcDeadline 29800 (some 29850) == 29850 &&
      Plugin.Daemon.rpcDeadline 30000 (some 29850) == 29850)
    "RPC restarted or shortened the hook's absolute transport deadline"
  testNativeRpcDeadline
  let stamp : RequestStamp := { turn := "active", epoch := 3, deadline := 100 }
  let absent := Worker.SearchDelivery.ofReply stamp "active" 3 99 24000 none
  let empty := Worker.SearchDelivery.ofReply stamp "active" 3 99 24000 (some Lean.Json.null)
  check (absent.handoff.any (·.text == pendingSearch.text) && empty.handoff.isNone)
    "missing worker response was conflated with a completed empty search"
  let overflowText := String.ofList (List.replicate (Config.nativeHandoffBytes / 3 + 1) '界')
  let unicode := {pendingSearch with text := overflowText}
  let oversized := Worker.SearchDelivery.ofReply stamp "active" 3 99 120000 (some (Lean.toJson (some unicode)))
  check (unicode.text.length < 120000 && unicode.text.utf8ByteSize > Config.nativeHandoffBytes &&
      oversized.handoff.any (fun h => h.text == pendingSearch.text && h.completed == 0 &&
        !h.blocksCurrent && h.deliveredGraphs.isEmpty))
    "a character-fitting Unicode response crossed the native byte bound"
  let boundaryText := String.ofList (List.replicate (Config.nativeHandoffBytes / 3) '界') ++
    String.ofList (List.replicate (Config.nativeHandoffBytes % 3) 'a')
  let atBoundary := {pendingSearch with text := boundaryText}
  let accepted := Worker.SearchDelivery.ofReply stamp "active" 3 99 120000
    (some (Lean.toJson (some atBoundary)))
  check (atBoundary.text.utf8ByteSize == Config.nativeHandoffBytes &&
      accepted.handoff.any (·.text == atBoundary.text))
    "the native byte ceiling rejected a complete valid UTF-8 packet at its exact boundary"
  for raw in [none, some (Lean.Json.mkObj [("error", .str "reader failed")]),
      some (Lean.Json.str "invalid search payload")] do
    let result := Worker.SearchDelivery.ofReply stamp "active" 3 99 24000 raw
    check (result.handoff.any fun h => h.completed == 0 && !h.blocksCurrent &&
        h.deliveredGraphs.isEmpty && h.coveredFragments.isEmpty)
      "incomplete worker response certified or suppressed native work"
  let expired := Worker.SearchDelivery.ofReply stamp "active" 3 100 24000 (some Lean.Json.null)
  check (expired.handoff.any (·.text == pendingSearch.text))
    "deadline expiry hid the search status"
  check ((Worker.SearchDelivery.ofReply stamp "new-turn" 3 99 24000 none).handoff.isNone &&
      (Worker.SearchDelivery.ofReply stamp "active" 4 99 24000 none).handoff.isNone)
    "an obsolete search delivered a notice into a different context"
  for event in ["UserPromptSubmit", "PreToolUse", "PostToolUse"] do
    for raw in [none, some (Lean.Json.mkObj [("error", .str "RPC failed")]),
        some (Lean.Json.mkObj [("output", .str "true")]),
        some (Lean.Json.mkObj [("output", .str "not-json")])] do
      let reply := Plugin.Daemon.decodeHookReply raw
      let output ← IO.ofExcept (Lean.Json.parse (reply.output event))
      check (!reply.isComplete &&
          (output.getObjVal? "hookSpecificOutput").toOption.any (fun o =>
            (optionalString o "additionalContext") == some pendingSearch.text &&
            (optionalString o "permissionDecision").isNone))
        "an incomplete native hook became empty, authoritative or a tool denial"
    let normal := hookContext event "unchanged prior evidence"
    let reply := Plugin.Daemon.decodeHookReply
      (some (Lean.Json.mkObj [("output", .str normal)]))
    check (reply.isComplete && reply.output event == normal)
      "native reply validation changed successful handoff bytes"
  let completedEmpty := Plugin.Daemon.decodeHookReply
    (some (Lean.Json.mkObj [("output", .str emptyHook)]))
  check (completedEmpty.isComplete && completedEmpty.output "UserPromptSubmit" == emptyHook)
    "a valid empty native hook was misreported as incomplete"

  -- Search failure must not discard the already journaled native observation.
  let root := ((← IO.currentDir) / testRoot / "incomplete-search").normalize
  IO.FS.createDirAll root
  let corrupt := root / "corrupt.egg"
  let saved := root / "saved.egg"
  IO.FS.writeFile corrupt "not an Eggshell graph"
  let session := "incomplete-search"
  let files ← sessionFiles session
  let pending : PendingTurn := { seed with
    sessionId := session, turnId := "observed", read := [corrupt.toString]
    write := some saved.toString, semanticMatcher := none, finalMessage := none
    tools := [], inFlight := [], closed := false, handoffChars := 24000 }
  writeJson files.state ({ profile := "work" } : ThreadState)
  writeJson files.pending pending
  let post := Lean.Json.mkObj [
    ("hook_event_name", .str "PostToolUse"), ("session_id", .str session),
    ("turn_id", .str pending.turnId), ("tool_name", .str "shell"),
    ("tool_use_id", .str "durable-result"),
    ("tool_input", Lean.Json.mkObj [("command", .str "inspect durable evidence")]),
    ("tool_response", Lean.Json.mkObj [("output", .str "preserved-evidence-917c")])]
  captureTerminal post
  let failed ← postToolUse post
  check (failed == hookContext "PostToolUse" pendingSearch.text)
    "a real storage-reader error silently omitted its handoff"
  let some state ← readState? files | throw (IO.userError "failure lost state")
  check (state.offers.isEmpty)
    "incomplete search created a completion offer"
  let some journal ← readPending? files | throw (IO.userError "failure lost pending turn")
  check (journal.tools.length == 1 &&
      journal.tools.head?.any (·.response.contains "preserved-evidence-917c"))
    "search failure discarded the journaled native result"
  flushDeferred session ((← IO.monoMsNow) + 3000)
  let persisted ← Persistence.load saved
  check ((observedRoots journal).all persisted.values.contains)
    "search failure prevented independent durable saving"
  let noMatches : PendingTurn := { pending with read := [(root / "absent.egg").toString] }
  writeJson files.pending noMatches
  check (← (deliverForWork (Lean.Json.mkObj []) noMatches "unrelated query" false).map
      (·.isNone))
    "a finished search of empty memory was incorrectly reported as failed"

  -- The production pipe deadline cancels a live provider, not just a model of
  -- a timeout. Its process-group child must be gone before returning.
  let executable ← IO.appPath
  let ready := root / "provider.pid"
  let stalled : PendingTurn := { pending with
    read := [semanticEgg.toString]
    semanticMatcher := some [executable.toString, "stalled-semantic-provider", ready.toString] }
  writeJson files.pending stalled
  let before ← IO.FS.readFile (saved / "head")
  let start ← IO.monoMsNow
  let input := Lean.Json.mkObj [("_eggshell_deadline", Lean.toJson (start + 1000))]
  let notice ← deliverForWork input stalled "different evidence inquiry" false
  let elapsed := (← IO.monoMsNow) - start
  check (notice.any (·.text == pendingSearch.text) && elapsed < 2000 &&
      (← ready.pathExists))
    s!"live search timeout: elapsed={elapsed}ms notice={notice.map (·.reason)} ready={← ready.pathExists}"
  let pid := (← IO.FS.readFile ready).trimAscii.copy
  let alive ← IO.Process.output { cmd := "/bin/kill", args := #["-0", pid] }
  check (alive.exitCode != 0)
    "search timeout left its numerical/provider child alive"
  check ((← IO.FS.readFile (saved / "head")) == before &&
      (← readPending? files).any (fun p => p.tools.length == 1))
    "search cancellation mutated durable memory or lost its journal"
  let some state ← readState? files | throw (IO.userError "timeout lost state")
  check (state.offers.isEmpty)
    "expired search reserved a checkpoint or delivery offer"
  let rpcReady := root / "rpc.pid"
  let rpcStart ← IO.monoMsNow
  let rpc ← Plugin.Daemon.boundedRpc ("stalled-rpc:" ++ rpcReady.toString)
    (Lean.Json.mkObj []) (rpcStart + 1000)
  let rpcElapsed := (← IO.monoMsNow) - rpcStart
  check (rpc.isNone && rpcElapsed < 2000 && (← rpcReady.pathExists) &&
      (Plugin.Daemon.decodeHookReply none).output "PreToolUse" ==
        hookContext "PreToolUse" pendingSearch.text)
    "a live native RPC timeout hid its incomplete status"
  let rpcPid := (← IO.FS.readFile rpcReady).trimAscii.copy
  let rpcAlive ← IO.Process.output { cmd := "/bin/kill", args := #["-0", rpcPid] }
  check (rpcAlive.exitCode != 0)
    "RPC timeout left its supervised child alive"
  let nativeWithInput ← IO.Process.spawn {
    cmd := executable.toString, args := #["codex-hook"]
    stdin := .piped, stdout := .piped, stderr := .null }
  let native ← do
    let (stdin, native) ← nativeWithInput.takeStdin
    stdin.putStr ((Lean.Json.mkObj [("hook_event_name", .str "PreToolUse"),
      ("session_id", Lean.toJson (42 : Nat))]).compress ++ "\n")
    stdin.flush
    pure native
  let nativeOutput ← native.stdout.readToEnd
  let code ← native.wait
  check (code == 0 && nativeOutput.trimAscii.copy ==
      hookContext "PreToolUse" pendingSearch.text)
    "a real RPC error was emitted by codex-hook as a completed empty response"
  IO.println s!"PASS incomplete search/RPC states, live {elapsed}ms/{rpcElapsed}ms timeouts and durable saving"

def testIncrementalSearch : IO Unit := do
  let owner := OutcomeEdge.make (.text "alpha common") (.text "answer one") [] (by simp) (by simp)
  let added := OutcomeEdge.make (.text "beta common") (.text "answer two") [] (by simp) (by simp)
  let corrected := OutcomeEdge.make owner.work (.text "answer new") [] (by simp) (by simp)
  let graph : WorkGraph := { outcomes := [owner] }
  let prepared := TestOracle.CorpusCache.prepare LogicalText.logicalNormalizer {} graph
  let repeated := TestOracle.CorpusCache.prepare LogicalText.logicalNormalizer prepared.index graph
  check (prepared.freshCompiles == 1 && repeated.freshCompiles == 0)
    "unchanged owners were recompiled"
  let grown : WorkGraph := { outcomes := [owner, added] }
  let next := TestOracle.CorpusCache.prepare LogicalText.logicalNormalizer prepared.index grown
  check (next.freshCompiles == 1 && next.corpus.frequency "common" == 2)
    "new matches or global frequency changes were missed"
  let reordered := TestOracle.CorpusCache.prepare LogicalText.logicalNormalizer next.index
    { outcomes := [added, owner] }
  check (reordered.freshCompiles == 0 &&
      reordered.corpus.candidates.map (·.edge.relation) == [added.relation, owner.relation])
    "incremental corpus changed the reference candidate order"
  let replaced := TestOracle.CorpusCache.prepare LogicalText.logicalNormalizer next.index
    { outcomes := [corrected, added] }
  check (replaced.freshCompiles == 1 && replaced.index.entries[owner.relation]?.isNone)
    "a corrected owner retained stale compilation"
  let removed := TestOracle.CorpusCache.prepare LogicalText.logicalNormalizer next.index graph
  check (removed.freshCompiles == 0 && removed.corpus.frequency "common" == 1 &&
      removed.index.entries[added.relation]?.isNone)
    "removed owners survived in the corpus or frequency index"
  let input : SearchMemo.Input := {
    sources := ["source-a"], authorities := [], origins := [], unionOrigins := []
    values := [owner.relation], unions := [], graph, current := "alpha common"
    evidence := none, semantic := {}, localUnion := true, native := false }
  let (_, cache) := SearchMemo.get none input prepared
  check (SearchMemo.lookup cache input |>.isSome)
    "identical semantic request did not reuse discovery and extraction"
  for changed in [
      {input with sources := ["source-b"]},
      {input with authorities := [.text "new authority"]},
      {input with values := [owner.relation, added.relation], graph := grown},
      {input with values := [corrected.relation], graph := {outcomes := [corrected]}},
      {input with current := "different demand"},
      {input with semantic := {related := [added.relation]}},
      {input with evidence := some "new evidence"},
      {input with localUnion := false}, {input with native := true}] do
    check (SearchMemo.lookup cache changed |>.isNone)
      "changed semantic dependency reused an old result"
  let edge : UnionEdge := ⟨.text "alpha", .text "beta", .run (.text "request"), by intro _; rfl⟩
  let more : UnionEdge := ⟨.text "beta", .text "gamma", edge.scope, by intro _; rfl⟩
  let index := QuotientBuilder.AtomQuotient.Index.empty.append [edge] (by
    intro item member; simp only [List.mem_singleton] at member; subst item; rfl)
  let extended := index.append [more, edge] (by
    intro item member; simp at member
    rcases member with rfl | rfl <;> rfl)
  check (extended.partition == QuotientBuilder.mergeExplicit [] [edge, more, edge])
    "incremental transitive/duplicate Union differs from a fresh fold"
  let correctedIndex := QuotientBuilder.AtomQuotient.prepare [more]
  check (correctedIndex.any fun corrected =>
      !QuotientBuilder.same corrected.partition edge.left edge.right)
    "replacement retained a retracted Union"
  IO.println "PASS incremental owners, frequency/order/correction/removal, complete memo invalidation and delta Union"

def testSignatureDependencies : IO Unit := do
  let a := Value.text "alpha"
  let b := Value.text "beta"
  let c := Value.text "corrected"
  let leaves := [a, b, c]
  let references := [Refs.nil, .semantic a .nil, .exact a .nil,
    .semantic a (.exact b .nil), .exact a (.semantic b .nil),
    .semantic a (.semantic a .nil), .semantic b (.exact c (.semantic a .nil))]
  let values := leaves ++ Operator.allValues.flatMap fun operator =>
    references.map (Value.apply operator)
  let indexes : List QuotientBuilder.Representatives := [{},
    Std.HashMap.ofList [(a, b)], Std.HashMap.ofList [(a, c), (b, c)],
    Std.HashMap.ofList [(a, a), (b, b), (c, c)], Std.HashMap.ofList [(a, b), (b, a)]]
  let mut comparisons := 0
  for index in indexes do
    -- Includes valid former signatures, unrelated values and changed
    -- operator/authority/length. Current classes decide every reuse.
    let observations := values ++ values.map (QuotientBuilder.signature index)
    for source in values do
      let expected := QuotientBuilder.signature index source
      let cold := QuotientBuilder.CongruenceMemo.prepareSignature none index source
      check (cold.key.value == expected && !cold.reused)
        "cold signature dependency compilation changed the canonical signature"
      for observed in observations do
        let key := QuotientBuilder.CongruenceMemo.Key.make observed
        let prepared := QuotientBuilder.CongruenceMemo.prepareSignature (some key) index source
        check (prepared.key.value == expected && prepared.reused == (observed == expected))
          "current signature dependency check accepted stale classes or missed a valid key"
        comparisons := comparisons + 1
  let a2 := Value.text "other alpha"
  let b2 := Value.text "other beta"
  let apply := fun value => Value.applyList .inquiry [Ref.semantic value]
  let pinned := fun value => Value.applyList .receipt [Ref.exact value]
  let index : QuotientBuilder.Representatives := Std.HashMap.ofList [(a2, a), (b2, b)]
  let originals := [apply a, apply b, apply a2, apply b2, pinned a, pinned b]
  let originalRows := QuotientBuilder.CongruenceMemo.prepareRows [] index originals
  let script := QuotientBuilder.CongruenceMemo.Script.make {} originalRows.rows
  for first in [apply c, apply a2] do
    let updated := first :: originals.tail
    let rows := QuotientBuilder.CongruenceMemo.prepareRows (originalRows.rows.map Prod.fst) index updated
    let repaired := script.repair {} originalRows.rows rows.rows
    check (repaired.instructions == QuotientBuilder.CongruenceMemo.instructions {} rows.rows &&
      repaired.reused == 4 && repaired.computed == 2)
      "one corrected signature rebuilt unrelated keys or retained the withdrawn first source"
  for updated in [originals.tail, originals.reverse, originals ++ [apply c],
      [pinned a, apply b, apply a2, apply b2, pinned a, pinned b], []] do
    let rows := QuotientBuilder.CongruenceMemo.prepareRows (originalRows.rows.map Prod.fst) index updated
    let repaired := script.repair {} originalRows.rows rows.rows
    check (repaired.instructions == QuotientBuilder.CongruenceMemo.instructions {} rows.rows &&
      repaired.reused + repaired.computed == rows.rows.length)
      "sparse join dependencies missed deletion, reordering, new negative/positive keys or authority correction"
  IO.println ((Lean.Json.mkObj [("kind", .str "signature_dependencies"),
    ("complete_signature_comparisons", Lean.toJson comparisons),
    ("operators", Lean.toJson Operator.allValues.length)]).compress)
  IO.println "PASS exact current signature dependencies: every operator, Semantic/Exact, missing/extra references, changed/split representatives, arbitrary old keys, sparse correction across unaffected joins and canonical cold repair"

namespace SignatureBefore
open QuotientBuilder CongruenceMemo

/-- Frozen predecessor, test-only. It constructs every replacement before
checking whether the old key was actually unchanged. -/
def prepare (previous : Option Key) (value : Value) : Prepared value :=
  match previous with
  | some key =>
      if same : key.value = value then ⟨key, same, true⟩
      else ⟨Key.make value, rfl, false⟩
  | none => ⟨Key.make value, rfl, false⟩

def rows (previous : List Key) (index : Representatives) :
    (values : List Value) → Rows index values
  | [] => ⟨[], rfl, 0, 0⟩
  | .atom _ :: values =>
      let rest := rows previous index values
      ⟨rest.rows, rest.exact, rest.reused, rest.computed⟩
  | .apply operator arguments :: values =>
      let value := Value.apply operator arguments
      let prepared := prepare previous.head? (signature index value)
      let rest := rows previous.tail index values
      ⟨(prepared.key, value) :: rest.rows,
        by simp only [CongruenceMemo.rows, List.filterMap_cons]; rw [prepared.canonical, rest.exact]; rfl,
        rest.reused + if prepared.reused then 1 else 0,
        rest.computed + if prepared.reused then 0 else 1⟩

end SignatureBefore

def testSignatureDependencyPerformance : IO Unit := do
  let payload := Value.atom (.mk (Array.replicate (1024 * 1024) (255 : UInt8)))
  let mut samples : List Lean.Json := []
  for run in List.range 4 do
    let values := (List.range 48).map fun index =>
      Value.applyList .receipt [Ref.semantic (.text s!"signature-{run}-{index}"), Ref.exact payload]
    let index : QuotientBuilder.Representatives := {}
    let cold := QuotientBuilder.CongruenceMemo.prepareRows [] index values
    let previous := cold.rows.map Prod.fst
    let old := do
      let start ← IO.monoNanosNow
      let result := SignatureBefore.rows previous index values
      check (result.reused == values.length && result.computed == 0)
        "signature predecessor fixture failed to retain every unchanged key"
      pure (result.rows, (← IO.monoNanosNow) - start)
    let current := do
      let start ← IO.monoNanosNow
      let result := QuotientBuilder.CongruenceMemo.prepareRows previous index values
      check (result.reused == values.length && result.computed == 0)
        "current signature dependencies recomputed an unchanged key"
      pure (result.rows, (← IO.monoNanosNow) - start)
    let (before, after) ← if run % 2 == 0 then do
        let before ← old
        let after ← current
        pure (before, after)
      else do
        let after ← current
        let before ← old
        pure (before, after)
    check (decide (before.1 = after.1) && before.1.map (fun row => row.1.value) ==
      values.map (QuotientBuilder.signature index))
      "signature dependency timing changed a complete ordered row or its cached hash"
    samples := samples ++ [Lean.Json.mkObj [("run", Lean.toJson run),
      ("before_ns", Lean.toJson before.2), ("current_ns", Lean.toJson after.2)]]
  IO.println ((Lean.Json.mkObj [("kind", .str "signature_dependency_phase"),
    ("applications", Lean.toJson (48 : Nat)), ("shared_exact_bytes", Lean.toJson (1024 * 1024 : Nat)),
    ("samples", Lean.toJson samples)]).compress)

def testGeneralCongruenceMemo : IO Unit := do
  let a := Value.text "source alpha"
  let b := Value.text "source beta"
  let c := Value.text "source corrected"
  let unary := fun value => Value.applyList .inquiry [Ref.semantic value]
  let outer := fun value => Value.applyList .receipt [Ref.semantic value]
  let pinned := fun value => Value.applyList .inquiry [Ref.exact value]
  let fa := unary a
  let fb := unary b
  let ga := outer fa
  let gb := outer fb
  let ea := pinned a
  let eb := pinned b
  let values := [a, b, c, fa, fb, ga, gb, ea, eb]
  let ab : UnionEdge := ⟨a, b, .run (.text "demand"), by intro _; rfl⟩
  let bc : UnionEdge := ⟨b, c, ab.scope, by intro _; rfl⟩
  let initial := QuotientBuilder.mergeExplicit (QuotientBuilder.initial values) [ab]
  let first := QuotientBuilder.CongruenceMemo.pass [] values initial
  let second := QuotientBuilder.CongruenceMemo.pass first.keys values first.partition
  let third := QuotientBuilder.CongruenceMemo.pass second.keys values second.partition
  let warm := QuotientBuilder.CongruenceMemo.pass third.keys values third.partition
  let replay := QuotientBuilder.CongruenceMemo.pass warm.keys values warm.partition (some warm.plan)
  check (replay.partition == warm.partition && replay.plan.script.computed == 0 &&
      replay.plan.script.reused == warm.keys.length)
    "unchanged complete dependencies rediscovered congruence joins"
  let extended := QuotientBuilder.CongruenceMemo.pass warm.keys
    (values ++ [unary c]) warm.partition (some warm.plan)
  check (extended.plan.script.reused == warm.keys.length && extended.plan.script.computed == 1 &&
      extended.partition == QuotientBuilder.referenceCongruencePass (values ++ [unary c]) warm.partition)
    "an appended dependency rebuilt the unchanged prefix or missed a new matching application"
  let invalid := QuotientBuilder.CongruenceMemo.Script.check? {}
    warm.plan.rows (warm.plan.script.instructions ++ [some a])
  check invalid.isNone "a malformed persisted join script obtained a producer certificate"
  check (first.computed == 6 && warm.computed == 0 && warm.reused == 6)
    "unchanged application signatures were recomputed or retained Atom keys"
  check (QuotientBuilder.same warm.partition fa fb &&
      QuotientBuilder.same warm.partition ga gb &&
      !QuotientBuilder.same warm.partition ea eb)
    "general congruence missed a nested union or substituted Exact authority"
  -- The old keys survive each edit deliberately. Their ordinals nominate a
  -- calculation; only the complete current signature authorizes its reuse.
  for (changed, edges) in [
      (values, [ab]), (values, [ab, bc]), (values, [bc]), (values, []),
      ([a, b, c, unary c, fb, outer (unary c), gb, ea, eb], [bc]),
      ([a, b, c, fb, gb, eb], [ab]),
      (values.reverse, [ab]), (values ++ [unary c, outer (unary c)], [ab, bc]),
      (values ++ [fa, fa], [ab, ab])] do
    let partition := QuotientBuilder.mergeExplicit (QuotientBuilder.initial changed) edges
    let pass := QuotientBuilder.CongruenceMemo.pass warm.keys changed partition (some warm.plan)
    check (pass.partition == QuotientBuilder.referenceCongruencePass changed partition)
      "a correction, deletion, reorder or new match retained stale congruence"
    let actual := QuotientBuilder.memoSaturateCongruence changed warm.keys changed.length partition
    let repaired := QuotientBuilder.plannedSaturateCongruence changed warm.keys
      (some warm.plan) changed.length partition
    let reference := QuotientBuilder.referenceSaturateCongruence changed changed.length partition
    check (actual == reference && repaired.partition == reference)
      "memoized general saturation changed the exact ordered full-scan partition"
    let actual := QuotientBuilder.build? changed [] edges
    let reference := QuotientBuilder.referenceBuild? changed [] edges
    check (actual.isSome == reference.isSome)
      "production general quotient changed the reference acceptance decision"
    if let (some actual, some reference) := (actual, reference) then
      check (changed.all fun value => actual.canonical value == reference.canonical value)
        "production general quotient changed a representative after mutation"
  let split := QuotientBuilder.CongruenceMemo.pass warm.keys values
    (QuotientBuilder.initial values)
  check (split.computed > 0 && !QuotientBuilder.same split.partition fa fb)
    "removing an equality retained its derived application equality"
  IO.println "PASS general congruence: certified join-prefix repair, new keys, nested Semantic, Exact, additions/corrections/deletions/reorders and exact ordered full-scan equality"

def testGeneratedCongruence : IO Unit := do
  let a := Value.text "current alpha"
  let b := Value.text "current beta"
  let c := Value.text "replacement gamma"
  let apply := fun value => Value.applyList .inquiry [Ref.semantic value]
  let outer := fun value => Value.applyList .receipt [Ref.semantic value]
  let exact := fun value => Value.applyList .inquiry [Ref.exact value]
  let makeEdge := fun left right => do
    if safe : Value.sameExactFootprint left right then
      pure (⟨left, right, .run (.text "current provenance"),
        Value.sameExactFootprint_sound safe⟩ : UnionEdge)
    else throw (IO.userError "invalid generated-equality fixture")
  let ab ← makeEdge a b
  let bc ← makeEdge b c
  let mixed ← makeEdge a (apply b)
  let recursive ← makeEdge a (apply a)
  let structured ← makeEdge (apply a) (apply b)
  let replacedStructured ← makeEdge (apply a) (apply c)
  let roots := [a, b, c, apply a, apply b, apply c, outer (apply a),
    outer (apply b), outer (apply c), apply (apply b), exact a, exact b]
  let topology ← if valid : [a] ≠ [] ∧ apply a ∉ [a] then
    pure (AllEdge.make (apply a) [a] valid.1 valid.2)
    else throw (IO.userError "invalid generated structured topology")
  let graph : WorkGraph := {all := [topology]}
  let payload := Value.text (String.ofList (List.replicate (64 * 1024) 'x'))
  let owner := OutcomeEdge.make a payload [] (by simp) (by simp)
  let fullRoots := roots ++ [owner.relation, outer (apply (apply c))]
  let fragments := [a, b, c, Value.text "new fragment outside both catalogues"]
  -- Both Atoms have an empty Exact footprint: the old safety certificate
  -- alone accepts this unsupported class. The generated producer must not.
  let some arbitrary := QuotientBuilder.certify [[a, b]] |
    throw (IO.userError "authority-only witness unexpectedly failed")
  check (arbitrary.toEquality.same a b)
    "unsupported witness did not exercise the distinction between safety and derivation"
  let mut retained : Plugin.SaturationMemo.Saved := []
  let mut plan : Option QuotientBuilder.CongruenceMemo.Entry := none
  let history := [[ab], [ab, bc], [bc], [], [structured], [ab, structured],
    [replacedStructured], [], [mixed], [recursive], [], [ab, ab], [bc, ab]]
  for edges in history do
    let planned := QuotientBuilder.plannedBuild? roots edges [] plan
    let some checked := QuotientBuilder.CongruenceSound.attach roots edges [] planned.quotient planned.exact |
      throw (IO.userError "current generated build failed")
    let provider := Plugin.SaturationMemo.viewProvider retained
    let atomIndex := QuotientBuilder.AtomQuotient.prepare edges |>.map (·.beginRun)
    check (atomIndex.isSome == !(edges == [mixed] || edges == [recursive]))
      "constructor-preserving Union index rejected structured-only edges or accepted mixed constructors"
    let some accelerated := (provider graph roots edges [] atomIndex).val |
      throw (IO.userError "current persisted generated view failed")
    let some ordinary := RunView.make? graph roots edges [] |
      throw (IO.userError "current full reference view failed")
    let some full := QuotientBuilder.referenceBuild? fullRoots edges [] |
      throw (IO.userError "unpruned full-source reference failed")
    let producedExtended := provider graph fullRoots edges [] atomIndex
    let some extended := producedExtended.val |
      throw (IO.userError "extended persisted generated view failed")
    for left in roots do
      for right in roots do
        check (checked.quotient.toEquality.same left right == ordinary.quotient.toEquality.same left right &&
          accelerated.quotient.toEquality.same left right == ordinary.quotient.toEquality.same left right)
          "typed current-edge provenance changed an equality or reused a retired derivation"
        check (accelerated.quotient.toEquality.same left right == full.toEquality.same left right &&
          extended.quotient.toEquality.same left right == full.toEquality.same left right)
          "pruning original Outcome bodies changed required Work equality"
    for left in fragments do
      for right in fragments do
        check (accelerated.quotient.toEquality.same left right == full.toEquality.same left right)
          "an unmentioned text fragment acquired a false alias after source pruning"
    if let some index := atomIndex then
      let some fast := (provider {} roots edges [] (some index)).val |
        throw (IO.userError "current Atom extension view failed")
      check ([a, b, c].all fun left => roots.all fun right =>
        fast.quotient.toEquality.same left right == ordinary.quotient.toEquality.same left right)
        "typed current-edge provenance changed the Atom extension lane"
    check (!accelerated.quotient.toEquality.same (exact a) (exact b))
      "generated semantic congruence substituted an Exact reference"
    if edges.isEmpty then
      check (!accelerated.quotient.toEquality.same a b &&
        !accelerated.quotient.toEquality.same (apply a) (apply b))
        "all-edge retraction retained an authority-safe but unsupported equality"
    if edges == [recursive] then
      check (accelerated.quotient.toEquality.same a (apply a) &&
        accelerated.quotient.toEquality.same a (outer (apply a)) == false)
        "recursive explicit equality was dropped or crossed a different operator"
    if edges == [ab, bc] then
      check (accelerated.quotient.toEquality.same (apply a) (apply c))
        "current transitive Semantic congruence was omitted"
    let values := Plugin.SaturationMemo.kernelValues roots edges
    let partition := QuotientBuilder.kernelPartition roots edges
    check (QuotientBuilder.referenceCongruencePass values partition == partition)
      "current producer exhausted its fuel before reaching congruence closure"
    let fullValues := Plugin.SaturationMemo.kernelValues fullRoots edges
    let basis := Plugin.SaturationMemo.Basis.make fullValues
    retained := producedExtended.plan.map (Plugin.SaturationMemo.capturePlan basis) |>.getD []
    plan := planned.plan
  -- Structured comparisons require their Work terms to be included. Merely
  -- retaining Atom endpoints is not a complete producer for unasked Applys.
  let some unasked := QuotientBuilder.build? [a, b] [ab] [] |
    throw (IO.userError "unasked structured fixture failed")
  let some asked := QuotientBuilder.build? [apply a, apply b] [ab] [] |
    throw (IO.userError "asked structured fixture failed")
  check (!unasked.toEquality.same (apply a) (apply b) &&
    asked.toEquality.same (apply a) (apply b))
    "required structured Work membership ceased to distinguish a complete query domain"
  let workRoots := Plugin.quotientWorkRoots [] [owner] []
  let workValues := QuotientBuilder.kernelValues workRoots []
  check (workValues.contains owner.work && !workValues.contains payload &&
    !workValues.contains owner.relation && owner.outcome == payload)
    "production Work roots retained unrelated result bytes or altered the original owner"
  let payloadEdge ← makeEdge payload b
  check ((QuotientBuilder.kernelValues workRoots [payloadEdge]).contains payload &&
    (QuotientBuilder.kernelValues (Plugin.quotientWorkRoots [topology] [owner] []) []).contains topology.relation &&
    (QuotientBuilder.kernelValues (Plugin.quotientWorkRoots [] [owner] [owner.relation]) []).contains payload)
    "Work pruning omitted an explicit endpoint, topology or staged dependency"
  let nest := fun depth value => (List.range depth).foldl (fun current _ => apply current) value
  let deep := [nest 8 a, nest 8 b]
  let values := QuotientBuilder.kernelValues deep [ab]
  let explicit := QuotientBuilder.mergeExplicit (QuotientBuilder.initial values) [ab]
  let insufficient := QuotientBuilder.saturateCongruence values 1 explicit
  check (QuotientBuilder.congruencePass values insufficient != insufficient)
    "nested fixture does not expose premature iteration cutoff"
  let complete := QuotientBuilder.kernelPartition deep [ab]
  let minimal := QuotientBuilder.saturateCongruence values explicit.length explicit
  check (QuotientBuilder.same complete (nest 8 a) (nest 8 b) &&
    QuotientBuilder.referenceCongruencePass values complete == complete && minimal == complete)
    "remaining-class fuel failed to close nested Semantic congruence"
  IO.println "PASS typed generated equality and complete demanded-domain saturation, pruned/full source equality, unseen fragments, required structured Work, original 64-KiB Outcome retention outside equality, explicit/staged dependencies, unsupported authority-only partition, insufficient-fuel counterexample, depth-eight completion, retained hints/plans, mixed/recursive edges, duplicate/reorder, deletion/correction and Exact"

def testGeneralCongruencePerformance : IO Unit := do
  let payload := Value.text (String.ofList (List.replicate (256 * 1024) 'x'))
  let mut samples : List Lean.Json := []
  for run in List.range 5 do
    -- A new corpus for each sample prevents the compiler hoisting one pure
    -- full scan out of the measurement loop. Each arm gets the same corpus.
    let values := (List.range 12).map fun index =>
      Value.applyList .receipt [Ref.semantic (.text s!"job-{run}-{index}"), Ref.exact payload]
    let partition := QuotientBuilder.initial values
    let warm := QuotientBuilder.CongruenceMemo.pass [] values partition
    let full := do
      let start ← IO.monoNanosNow
      let result := QuotientBuilder.congruencePass values partition
      check (result == partition) "performance reference unexpectedly changed its partition"
      pure (result, (← IO.monoNanosNow) - start)
    let delta := do
      let start ← IO.monoNanosNow
      let result := QuotientBuilder.CongruenceMemo.pass warm.keys values partition
      check (result.partition == partition && result.reused == values.length && result.computed == 0)
        "performance memo changed output or rehashed an unchanged signature"
      pure (result.partition, (← IO.monoNanosNow) - start)
    let measured ← if run % 2 == 0 then do
        let f ← full
        let d ← delta
        pure (f, d)
      else do
        let d ← delta
        let f ← full
        pure (f, d)
    let ((fullResult, fullNs), (deltaResult, deltaNs)) := measured
    check (fullResult == deltaResult) "timing arms returned different general partitions"
    samples := samples ++ [Lean.Json.mkObj [("run", Lean.toJson run),
      ("full_ns", Lean.toJson fullNs), ("memo_ns", Lean.toJson deltaNs)]]
  IO.println ((Lean.Json.mkObj [("kind", .str "general_congruence_signature_memo"),
    ("applications", Lean.toJson (12 : Nat)), ("exact_payload_bytes", Lean.toJson (256 * 1024 : Nat)),
    ("samples", Lean.toJson samples)]).compress)

def testFrequencyDelta : IO Unit := do
  let normalizer := LogicalText.logicalNormalizer
  let owner := OutcomeEdge.make (.text "alpha common") (.text "answer old") [] (by simp) (by simp)
  let added := OutcomeEdge.make (.text "beta common") (.text "answer new") [] (by simp) (by simp)
  let corrected := OutcomeEdge.make owner.work (.text "replacement result") [] (by simp) (by simp)
  let nonText := OutcomeEdge.make (.apply .all .nil) (.text "opaque outcome") [] (by simp) (by simp)
  let first := TestOracle.CorpusCache.prepare normalizer {} {outcomes := [owner]}
  let same := TestOracle.CorpusCache.prepare normalizer first.index {outcomes := [owner]}
  check (same.frequencyTouches == 0 && same.freshCompiles == 0)
    "an unchanged corpus visited term rows or recompiled owners"
  let appended := TestOracle.CorpusCache.prepare normalizer first.index {outcomes := [owner, added]}
  let prepended := TestOracle.CorpusCache.prepare normalizer first.index {outcomes := [added, owner]}
  let addedTerms := ((Matcher.Corpus.compileCandidate normalizer added).toList.map
    Matcher.Corpus.candidateTerms).flatten
  check (appended.frequencyTouches == addedTerms.length &&
    prepended.frequencyTouches == addedTerms.length)
    "an append or prepend rescanned terms of a retained owner"
  let changed := TestOracle.CorpusCache.prepare normalizer appended.index
    {outcomes := [corrected, added]}
  let oldTerms := first.index.rows.flatten
  let changedTerms := ((Matcher.Corpus.compileCandidate normalizer corrected).toList.map
    Matcher.Corpus.candidateTerms).flatten
  check (changed.frequencyTouches == oldTerms.length + changedTerms.length)
    "a correction rescanned the unchanged suffix's terms"
  let deleted := TestOracle.CorpusCache.prepare normalizer appended.index {outcomes := [added]}
  check (deleted.frequencyTouches == oldTerms.length)
    "deleting the first owner rescanned the unchanged suffix"
  let erased := TestOracle.CorpusCache.prepare normalizer appended.index {}
  check (erased.index.frequencies.counts.isEmpty)
    "zero-frequency terms leaked into the retained map"

  let mut previous := first.index
  let mut memo : SearchMemo.Cache := none
  for owners in [[owner, added], [added, owner], [corrected, added], [added],
      [added, added], [nonText, added], [nonText], [], [owner, nonText, added],
      [corrected, nonText, owner, added], [owner, added], [owner, added]] do
    let graph : WorkGraph := {outcomes := owners}
    let prepared := TestOracle.CorpusCache.prepare normalizer previous graph
    let reference := Matcher.Corpus.build normalizer graph
    let terms := (prepared.index.rows.flatten ++ ["absent"]).eraseDups
    check (prepared.corpus.candidates.map (·.edge.relation) ==
      reference.candidates.map (·.edge.relation) && terms.all fun term =>
        prepared.corpus.frequency term == reference.frequency term &&
        prepared.corpus.unitWeight term == reference.unitWeight term)
      "frequency delta changed candidate order, a document count or its ranking weight"
    check (prepared.index.frequencies.counts.toList.all (fun (_, count) => count > 0))
      "a completed frequency update retained a negative or zero count"
    let input : SearchMemo.Input := {
      sources := ["same-source"], authorities := [], origins := [], unionOrigins := []
      values := owners.map (·.relation), unions := [], graph, current := "alpha common"
      evidence := none, semantic := {}, localUnion := true, native := false }
    let render := fun (result : Option SearchMemo.PreparedDiscovery) => result.bind fun found =>
      renderAutomatic [] 24000 input.current [] false true found.discovery
        ⟨found.extraction, found.exact⟩
    let (found, updated) := SearchMemo.get memo input prepared
    let actual := render found.result
    let fresh := render (SearchMemo.reference input)
    check ((Lean.toJson actual).compress == (Lean.toJson fresh).compress)
      "an updated frequency index changed the full search/selection/handoff"
    previous := prepared.index
    memo := updated
  IO.println "PASS delta frequencies and weights: no-op/append/prepend/correction/deletion/duplicates/reorder/opaque owners, zero-key reclamation and full handoff oracle"

def testLexicalFrequencyDelta : IO Unit := do
  let versions : List (List String) := [
    ["alpha alpha /lib/a.cc", "beta /lib/b.cc", "STRASSE 日本語", ""],
    ["alpha alpha /lib/a.cc", "alpha beta /lib/b.cc", "STRASSE 日本語", ""],
    ["alpha beta /lib/b.cc", "STRASSE 日本語", ""],
    ["alpha beta /lib/b.cc", "STRASSE 日本語", "", "unseen delta /lib/new.cc"],
    ["", "STRASSE 日本語", "unseen delta /lib/new.cc", "alpha beta /lib/b.cc"],
    ["beta", "beta", "alpha"], [], ["restored beta /lib/new.cc"]]
  let previous ← IO.mkRef (none : Option SearchProvider.RetainedCorpus)
  let options : SearchProvider.Options := {
    cache := ".lake/lexical-frequency-test", models := ".lake/unused-models", mode := "lexical" }
  for documents in versions do
    let cold := SearchRank.Corpus.build documents
    let repaired := match ← previous.get with
      | some retained => retained.corpus.revise documents
      | none => cold
    check (repaired.documents == cold.documents) "a corrected lexical corpus retained old terms"
    for term in (documents.flatMap SearchRank.terms ++ ["absent", "retired"]).eraseDups do
      check ((repaired.frequencies.counts.getD term 0).toNat ==
        ((documents.map SearchRank.terms).filter (·.contains term)).length)
        "delta document frequency differs from complete membership counting"
    for query in ["alpha beta", "/lib/a.cc /lib/new.cc", "unseen", "STRASSE 日本語", "absent", ""] do
      let full := SearchRank.referenceLexical query documents
      let anchor := SearchRank.referenceLexical query documents true
      check (repaired.rank query == full && repaired.rank query true == anchor)
        "signed frequency repair changed a lexical or anchor rank"
      let request := Lean.Json.mkObj [
        ("query", Lean.Json.mkObj [("text", .str query)]),
        ("candidates", .arr (documents.toArray.map fun text =>
          Lean.Json.mkObj [("id", .str text), ("text", .str text)]))]
      let some response ← SearchProvider.handle options none previous request |
        throw (IO.userError "lexical provider returned no result")
      let selected ← IO.ofExcept (response.getObjValAs? (List Nat) "related")
      check (selected == SearchRank.select documents.length options.topK
        (anchor.take options.anchorK) full)
        "the production provider changed nominations during a correction, deletion or new match"
    let some retained ← previous.get | throw (IO.userError "small corpus was not retained")
    check (retained.texts == documents) "the provider retained another candidate sequence"
  IO.println "PASS production lexical/anchor frequency delta, correction/deletion, new/negative matches, duplicates, order, Unicode and full-ranking equivalence"

def syntheticEncodingCoverage (text : String) : SearchProvider.EncodingCoverage :=
  { characters := text.length, visibleCharacters := text.length,
    tokenizerMappedCharacters := text.length, embeddedCharacters := text.length,
    sourceTokens := text.length, segments := 1, contextTokens := text.length+3,
    overlapTokens := 0, completeTokenOffsets := true }

def saveSyntheticVector (options : SearchProvider.Options) (text : String)
    (vector : Lean.Json) : IO Unit :=
  SearchProvider.saveVector options text (.arr #[vector]) (syntheticEncodingCoverage text)

def testIndexedNumericalWindows : IO Unit := do
  let root := ((← IO.currentDir) / testRoot / "indexed-numerical").normalize
  if ← root.pathExists then IO.FS.removeDirAll root
  Persistence.privateDirectory root
  let query := "needle /path/42"
  let texts := ["", (String.ofList (List.replicate 40000 'a')) ++ " needle",
    "opposite", "needle /path/42", "unrelated"] ++ (List.range 35).map fun index =>
      if index % 3 == 0 then s!"needle additional source {index}"
      else if index % 3 == 1 then s!"opposite additional source {index}"
      else s!"neutral additional source {index}"
  let parts := ((texts ++ [query]).flatMap SearchRank.windows).eraseDups
  let base : SearchProvider.Options := {
    cache := root, models := root / "unused-models", model := "synthetic-cache-test-only" }
  -- Synthetic finite two-dimensional vectors isolate numerical batching from
  -- model variation. Every query/window is prefilled: no inference is needed.
  for part in parts do
    let vector : Lean.Json ← IO.ofExcept (Lean.Json.parse
      (if part.contains "needle" then "[1,0]" else if part.contains "opposite" then "[-1,0]" else "[0,1]"))
    saveSyntheticVector base part vector
    if (SearchRank.windows query).contains part then
      saveSyntheticVector (← SearchProvider.queryOptions base) part vector
  check ((SearchRank.windows texts[1]!).length > 32)
    "numerical fixture did not cross a window batch boundary"
  for mode in ["semantic", "hybrid", "lexical"] do
    let options := { base with
      mode := mode
      trace := some (root / (mode ++ "-trace.jsonl")) }
    let child ← if mode == "lexical" then pure none else some <$> SearchProvider.encoder options
    try
      let candidates := texts.zipIdx.map fun (text, id) => Lean.Json.mkObj [
        ("id", Lean.toJson id), ("text", .str text)]
      let documents := texts.zipIdx.map fun (text, id) => Lean.Json.mkObj [
        ("id", Lean.toJson id), ("windows", Lean.toJson ((SearchRank.windows text).map Persistence.Store.windowKey))]
      let referenceRequest := Lean.Json.mkObj [
        ("query", Lean.Json.mkObj [("text", .str query)]), ("candidates", Lean.toJson candidates)]
      let indexedRequest := Lean.Json.mkObj [
        ("query", Lean.Json.mkObj [("text", .str query)]), ("documents", Lean.toJson documents),
        ("lexical", Lean.toJson (SearchRank.referenceLexical query texts)),
        ("anchors", Lean.toJson (SearchRank.referenceLexical query texts true))]
      let previous ← IO.mkRef (none : Option SearchProvider.RetainedCorpus)
      let some expected ← SearchProvider.handle options child previous referenceRequest |
        throw (IO.userError "reference provider returned no response")
      let actual ← SearchProvider.handleIndexed options child query indexedRequest
      let ranked ← IO.ofExcept (actual.getObjValAs? (List Nat) "ranked")
      check ((SemanticMatcher.IndexedOrder.check? ((List.range texts.length).map fun index =>
        ({owner := index, work := index, windows := ["window"]} : Persistence.Store.SearchDocument)) ranked).isSome)
        "numerical peripheral evidence order omitted, duplicated or invented a document"
      check (actual.getObjValD "ranked" == expected.getObjValD "ranked")
        "indexed surrounding evidence order differs from the complete numerical reference"
      check (actual.getObjValD "related" == expected.getObjValD "related")
        "streamed numerical windows changed complete semantic/hybrid/lexical nominations"
      let lines := (← IO.FS.readFile (root / (mode ++ "-trace.jsonl"))).splitOn "\n" |>.filter (!·.isEmpty)
      check (lines.length == 3 && lines[0]? == lines[1]?)
        "streamed numerical windows changed complete ranks, stable ties, or selection"
      let choices ← IO.ofExcept (actual.getObjValAs? (List SemanticMatcher.WindowChoice) "evidence")
      for choice in choices do
        let some text := texts[choice.document]? | throw (IO.userError "foreign evidence document")
        check (choice.indices.length ≤ 16 && choice.indices.eraseDups == choice.indices &&
            choice.indices.all (fun index => index < (SearchRank.windows text).length))
          "ranked evidence hints were unbounded, repeated or foreign to the original document"
        let expectedPositions := ((SearchRank.windows text).zipIdx.map fun (part, index) =>
          ((if part.contains "needle" then 1.0 else if part.contains "opposite" then -1.0 else 0.0 : Float), index))
          |>.mergeSort SearchRank.scoreOrder |>.take 16 |>.map Prod.snd
        check (choice.indices == expectedPositions)
          "cross-document scoring changed original positions or stable per-window ties"
      if mode != "lexical" then
        let source := (SearchRank.windows texts[1]!).getLast!
        let path := options.cache / "vectors" / (SearchProvider.cacheKey options.model source ++ ".json")
        removeIfExists path
        let repairs ← IO.mkRef ([] : List (Nat × List (Nat × String)))
        let repair : SearchProvider.RepairWindows := fun document windows => do
          check (windows.length ≤ 32) "repair batch exceeded its window budget"
          repairs.modify (· ++ [(document, windows)])
          let some text := texts[document]? | throw (IO.userError "foreign repair document")
          windows.mapM fun (index, digest) => do
            let some part := (SearchRank.windows text)[index]? |
              throw (IO.userError "foreign repair window")
            check (Persistence.Store.windowKey part == digest) "repair selected another source"
            let vector ← IO.ofExcept (Lean.Json.parse
              (if part.contains "needle" then "[1,0]" else if part.contains "opposite" then "[-1,0]" else "[0,1]"))
            saveSyntheticVector options part vector
            pure part
        let recovered ← SearchProvider.handleIndexed options child query indexedRequest repair
        check (recovered == actual && !(← repairs.get).isEmpty)
          "cache loss was not repaired from exact bounded windows without changing nominations"
        removeIfExists path
        let rejected ← try
            let _ ← SearchProvider.handleIndexed options child query indexedRequest
              (fun _ windows => pure (windows.map fun _ => "invented substitute"))
            pure false
          catch _ => pure true
        check rejected "a substituted repair body was accepted under another source window"
        let _ ← SearchProvider.handleIndexed options child query indexedRequest repair
        let broken := indexedRequest.setObjVal! "documents" (Lean.toJson [Lean.Json.mkObj [
          ("id", Lean.toJson (0 : Nat)), ("windows", Lean.toJson [String.ofList (List.replicate 64 '0')])]])
        let rejected ← try
            let _ ← SearchProvider.handleIndexed options child query broken
            pure false
          catch _ => pure true
        check rejected "a missing indexed vector was omitted instead of failing explicitly"
        let late := (SearchRank.windows texts.getLast!).getLast!
        removeIfExists (options.cache / "vectors" / (SearchProvider.cacheKey options.model late ++ ".json"))
        let rejected ← try
            let _ ← SearchProvider.handleIndexed options child query indexedRequest
            pure false
          catch _ => pure true
        check rejected "a late missing vector returned an already-scored subset as complete"
        let restored ← IO.ofExcept (Lean.Json.parse
          (if late.contains "needle" then "[1,0]" else if late.contains "opposite" then "[-1,0]" else "[0,1]"))
        saveSyntheticVector options late restored
        check ((← SearchProvider.handleIndexed options child query indexedRequest) == actual)
          "a failed partial batch leaked scores or window coordinates into the next request"
    finally
      if let some child := child then
        child.close
  let oversized := root / "oversized-vector.json"
  IO.FS.writeFile oversized (String.ofList (List.replicate (1048576 + 1) 'x'))
  let rejected ← try
      let _ ← SearchProvider.loadVector oversized
      pure false
    catch _ => pure true
  check rejected "an oversized optional numerical cache record was allocated/decoded without a bound"
  let bad := root / "nonfinite-vector.json"
  let badVector : SearchProvider.CachedVector := {
    model := base.model, window := Persistence.Store.windowKey "needle",
    contract := SearchProvider.encoderContract, coverage := syntheticEncodingCoverage "needle",
    vector := #["000000000000f07f"]}
  IO.FS.writeFile bad (Lean.toJson badVector).compress
  let rejected ← try
      let _ ← SearchProvider.loadVector bad
      pure false
    catch _ => pure true
  check rejected "a nonfinite cached vector reached numerical scoring"
  let rejected ← try
      let vector ← IO.ofExcept (Lean.Json.parse "[1e999]")
      saveSyntheticVector base "needle" vector
      pure false
    catch _ => pure true
  check rejected "the indexer acknowledged a nonfinite vector that search would reject"
  let dimension := root / "full-dimension-vector.json"
  let vector ← IO.ofExcept (Lean.Json.parse
    ("[" ++ String.intercalate "," (List.replicate 384 "0.12345678901234567") ++ "]"))
  let packed ← IO.ofExcept (SearchProvider.packVector vector)
  let cached : SearchProvider.CachedVector := {
    model := base.model, window := Persistence.Store.windowKey "needle",
    contract := SearchProvider.encoderContract, coverage := syntheticEncodingCoverage "needle",
    vector := #[packed]}
  let encoded := (Lean.toJson cached).compress
  check (encoded.utf8ByteSize > 4096) "384-dimensional vector did not exceed one page"
  IO.FS.writeFile dimension encoded
  let observed ← SearchProvider.loadVector dimension
  check (observed.vector == #[packed] && observed.window == cached.window)
    "a valid multi-page numerical cache record was rejected or truncated"
  for high in [:65536] do
    let bits := high.toUInt64 <<< 48
    let mut bytes := ByteArray.empty
    for index in [:8] do bytes := bytes.push ((bits >>> (index * 8).toUInt64).toUInt8)
    check (SearchProvider.packedFinite (Blake3.hex bytes) == (Float.ofBits bits).isFinite)
      "packed finite check disagrees with IEEE sign/exponent/mantissa classification"
  for invalid in ["", "0", "000000000000f03", "000000000000f03g", "000000000000F03F",
      "000000000000f07f", "010000000000f07f", "000000000000f0ff", "000000000000f87f"] do
    check (!SearchProvider.packedFinite invalid) "malformed or nonfinite packed vector was accepted"
  IO.println "PASS bounded numerical window batches preserve complete semantic/hybrid/lexical ranks and reject missing indexed vectors"

def testDatabaseVectorCaches : IO Unit := IO.FS.withTempDir fun root => do
  let root ← IO.FS.realPath root
  let leftPath := root / "left.egg"
  let rightPath := root / "right.egg"
  let authority := (Persistence.valueToJson (.text "same authority, distinct databases")).compress
  let left ← DB.PageMap.create leftPath authority
  let right ← DB.PageMap.create rightPath authority
  let leftCache := DB.Sidecar.ofSnapshot left
  let rightCache := DB.Sidecar.ofSnapshot right
  let leftOwner := DB.Sidecar.Owner.ofSnapshot left
  let rightOwner := DB.Sidecar.Owner.ofSnapshot right
  check (leftCache.database != rightCache.database && leftCache.semantic != rightCache.semantic)
    "different DB incarnations shared a numerical cache"
  let priorFor := fun (path : System.FilePath) (prompt : String) => {seed with
    cwd := root.toString, prompt, tools := [], finalMessage := some "observed answer"
    read := [path.toString], write := some path.toString}
  let _ ← promote (priorFor leftPath "left source") leftPath
  let _ ← promote (priorFor rightPath "right source") rightPath
  let updated ← DB.PageMap.pin leftPath
  check (updated.head.revision > left.head.revision &&
      (DB.Sidecar.ofSnapshot updated).semantic == leftCache.semantic)
    "a new publication discarded the DB's stable cache identity"
  let leftDocs ← Persistence.Store.searchDocuments updated
  let rightDocs ← Persistence.Store.searchDocuments (← DB.PageMap.pin rightPath)
  check (!leftDocs.isEmpty && !rightDocs.isEmpty &&
      leftDocs.all (·.cache == some leftOwner) &&
      rightDocs.all (·.cache == some rightOwner))
    "pinned search documents lost their DB cache owner"
  let optionsFor : System.FilePath → SearchProvider.Options := fun cache => {
    cache := cache
    models := root / "unused-models"
    model := "synthetic-db-cache-test-only" }
  let leftOptions ← SearchProvider.cacheOptions (optionsFor leftCache.semantic)
    (Lean.Json.mkObj [("cache", Lean.toJson leftOwner)]) (some .database)
  let rightOptions ← SearchProvider.cacheOptions (optionsFor rightCache.semantic)
    (Lean.Json.mkObj [("cache", Lean.toJson rightOwner)]) (some .database)
  let reference := optionsFor (root / "reference")
  let scratch := optionsFor (root / "scratch")
  let query := "needle"
  let texts := ["needle left source", "opposite right source", "neutral right source", "other needle"]
  let vectorFor := fun (text : String) => IO.ofExcept (Lean.Json.parse
    (if text.contains "needle" then "[1,0]" else if text.contains "opposite" then "[-1,0]" else "[0,1]"))
  saveSyntheticVector (← SearchProvider.queryOptions leftOptions) query (← vectorFor query)
  for (text, index) in texts.zipIdx do
    let options := if index == 0 then leftOptions else rightOptions
    saveSyntheticVector options text (← vectorFor text)
  let keys := texts.map Persistence.Store.windowKey
  discard <| SearchProvider.prepareMatrix leftOptions (keys.take 1)
  discard <| SearchProvider.prepareMatrix rightOptions (keys.drop 1)
  check ((← SearchProvider.readVector leftOptions texts[0]!).isSome &&
      (← SearchProvider.readVector rightOptions texts[0]!).isNone)
    "a vector leaked into another DB's cache"
  for text in query :: texts do saveSyntheticVector reference text (← vectorFor text)
  let documents := texts.zipIdx.map fun (text, index) => Lean.Json.mkObj [
    ("id", Lean.toJson index),
    ("windows", Lean.toJson ((SearchRank.windows text).map Persistence.Store.windowKey))]
  let owned := documents.zipIdx.map fun (document, index) => document.setObjVal! "cache"
    (Lean.toJson (if index == 0 then leftOwner else rightOwner))
  let request := Lean.Json.mkObj [("documents", Lean.toJson documents),
    ("lexical", Lean.toJson (SearchRank.referenceLexical query texts)),
    ("anchors", Lean.toJson (SearchRank.referenceLexical query texts true))]
  for mode in ["semantic", "hybrid", "lexical"] do
    let options := {scratch with mode}
    let child ← if mode == "lexical" then pure none else some <$> SearchProvider.encoder options
    try
      let expected ← SearchProvider.handleIndexed {reference with mode} child query request
      let actual ← SearchProvider.handleIndexed options child query
        (request.setObjVal! "documents" (Lean.toJson owned))
      check (actual == expected)
        s!"DB-scoped caches changed the complete {mode} order, nominations or evidence"
    finally
      if let some child := child then
        child.close
  check (!(← scratch.cache.pathExists))
    "persisted DB scoring wrote a process/chat-owned vector cache"
  -- Exercise the real indexed provider wire, not just the cache reader.
  let provider := root / "provider"
  Persistence.privateDirectory provider
  let docs := (leftDocs ++ rightDocs).zipIdx.map fun (document, index) =>
    {document with owner := index, work := index}
  writeJson (provider / "response.json") (Lean.Json.mkObj [
    ("related", Lean.toJson ([] : List Nat)), ("ranked", Lean.toJson (List.range docs.length)),
    ("evidence", Lean.toJson ([] : List SemanticMatcher.WindowChoice))])
  let some _ ← SemanticMatcher.nominateIndexed
      [(← IO.appPath).toString, "observed-search-provider", provider.toString] query docs [] []
      (fun _ _ => throw (IO.userError "fixture unexpectedly requested a body")) |
    throw (IO.userError "DB-owned provider request failed")
  let observed ← IO.ofExcept (Lean.Json.parse (← IO.FS.readFile (provider / "request.json")))
  let sent ← IO.ofExcept (observed.getObjValAs? (List Lean.Json) "documents")
  check ((sent.map fun row => row.getObjValD "cache") == docs.map (Lean.toJson ∘ (·.cache)))
    "provider transport replaced or dropped one DB's cache owner"
  let reopened ← DB.PageMap.pin leftPath
  let reopenedDocs ← Persistence.Store.searchDocuments reopened
  check (!reopenedDocs.isEmpty && reopenedDocs.all (·.cache == some leftOwner))
    "a new checked reader selected a different vector-cache owner for the same DB"
  let moved := root / "moved.egg"
  IO.FS.rename leftPath moved
  let movedSource ← DB.PageMap.pin moved
  let movedCache := DB.Sidecar.ofSnapshot movedSource
  check (movedCache.database == leftCache.database &&
      (← SearchProvider.readVector (optionsFor movedCache.semantic) texts[0]!).isSome)
    "moving a DB lost its cache identity or stored windows"
  let copied := root / "copied.egg"
  let copy ← IO.Process.output {cmd := "cp", args := #["-R", moved.toString, copied.toString]}
  check (copy.exitCode == 0) "DB cache fixture copy failed"
  let copiedCache := DB.Sidecar.ofSnapshot (← DB.PageMap.pin copied)
  check (copiedCache.database == leftCache.database &&
      (← SearchProvider.readVector (optionsFor copiedCache.semantic) texts[0]!).isSome)
    "copying a DB detached its numerical sidecar"
  IO.FS.removeDirAll moved
  check (!(← movedCache.semantic.pathExists) &&
      (← SearchProvider.readVector rightOptions texts[1]!).isSome &&
      (← SearchProvider.readVector (optionsFor copiedCache.semantic) texts[0]!).isSome)
    "deleting one DB left its cache behind or removed another DB's cache"
  check ((← SearchProvider.readVector {rightOptions with model := "different-model"} texts[1]!).isNone)
    "a changed model reused another model's vectors"
  let rejected ← try
      let _ ← SearchProvider.cacheOptions leftOptions (Lean.Json.mkObj [("cache", Lean.toJson leftOwner)])
      pure false
    catch _ => pure true
  check (rejected && !(← leftPath.pathExists)) "a stale cache owner recreated its moved DB"
  let rejected ← try
      FileSystem.atomicExistingBytesWith (copiedCache.semantic / "vectors" / "delete-race.json") "data".toUTF8
        (fun phase => match phase with
          | .synced => IO.FS.removeDirAll copied
          | _ => pure ())
      pure false
    catch _ => pure true
  check (rejected && !(← copied.pathExists)) "cache publication resurrected a concurrently deleted DB"
  IO.FS.removeDirAll rightPath
  let rejected ← try saveSyntheticVector rightOptions "late write" (← vectorFor query); pure false
    catch _ => pure true
  check (rejected && !(← rightPath.pathExists)) "a late vector write recreated its removed DB"
  IO.println "PASS DB-owned numerical caches: publication/session stability, isolation, complete federated ranks, provider wire, move/copy/delete and model identity"

/-- Read-only phase timing for a recorded source. This does not run an LLM
or stand in for the actual hook/token acceptance experiment. -/
def indexedQueryTiming (path cache input : System.FilePath) : IO Unit := do
  let event ← IO.ofExcept (Lean.Json.parse (← IO.FS.readFile input))
  let query ← IO.ofExcept (event.getObjValAs? String "prompt")
  let layout := MiniLM.layout (← Paths.installRoot)
  let command := [(← IO.appPath).toString, "search-provider", "--cache", cache.toString,
    "--model-cache", layout.models.toString, "--mode", "hybrid", "--top-k", "8", "--threshold", "0.38"]
  let selection : Config.Selection := {
    label := "timing"
    read := [⟨"work", path⟩]
    write := none
    semanticMatcher := some command
    handoffChars := 24000
  }
  let source ← DB.PageMap.pin path
  let started ← IO.monoNanosNow
  let some topology ← Persistence.Store.atomTopology? source | throw (IO.userError "non-Atom timing source")
  let some nominated ← indexedSemanticOwners source topology command query |
    throw (IO.userError "incomplete semantic timing source")
  let nominateNs := (← IO.monoNanosNow) - started
  let mut rows : List Lean.Json := [Lean.Json.mkObj [
    ("phase", .str "catalogue-and-numerical-nominations"), ("elapsed_ns", Lean.toJson nominateNs),
    ("nominated", Lean.toJson nominated.length), ("db_read_bytes", Lean.toJson (← source.readBytes.get)),
    ("db_page_reads", Lean.toJson (← source.reads.get))]]
  let mut expected : Option String := none
  for full in [false, true] do
    runtimeCache.set {}
    let source ← DB.PageMap.pin path
    let started ← IO.monoNanosNow
    let result ← if full then computeGeneralAutomaticHandoff selection [some source] query [] false
      else computeAutomaticHandoff selection [some source] query [] false
    let ns := (← IO.monoNanosNow) - started
    let encoded := (Lean.toJson result).compress
    if let some previous := expected then check (previous == encoded) "timing changed the complete handoff"
    expected := some encoded
    rows := rows ++ [Lean.Json.mkObj [
      ("phase", .str (if full then "full-discovery" else "indexed-discovery")),
      ("elapsed_ns", Lean.toJson ns), ("db_read_bytes", Lean.toJson (← source.readBytes.get)),
      ("db_page_reads", Lean.toJson (← source.reads.get))]]
  IO.println ((Lean.Json.mkObj [("generative_calls", Lean.toJson (0 : Nat)),
    ("exact_handoff_equal", Lean.toJson true), ("samples", Lean.toJson rows)]).compress)

def testRankingDelta : IO Unit := do
  let normalizer := LogicalText.logicalNormalizer
  let owner := OutcomeEdge.make (.text "alpha common target") (.text "saved response") [] (by simp) (by simp)
  let another := OutcomeEdge.make (.text "unrelated delta") (.text "other response") [] (by simp) (by simp)
  let graph : WorkGraph := {outcomes := [owner, another]}
  let corpus := Matcher.Corpus.build normalizer graph
  let requests := Matcher.GeometryMemo.inputs normalizer corpus "alpha common other" {} false
  check (!requests.isEmpty) "ranking fixture produced no demanded comparisons"
  let first := Matcher.GeometryMemo.prepare {} requests
  let repeated := Matcher.GeometryMemo.prepare first.cache requests
  check (first.computed == requests.length && repeated.computed == 0 &&
      repeated.reused == requests.length)
    "unchanged ranking inputs were recomputed"
  let changed := requests.map fun input => {input with novelty := input.novelty + 1}
  let updated := Matcher.GeometryMemo.prepare repeated.cache changed
  check (updated.computed == changed.length && updated.reused == 0)
    "a changed document count reused stale rankings"
  for change in [
      fun (input : Matcher.GeometryMemo.Input) => {input with pastWeights := input.pastWeights.map (· + 1)},
      fun input => {input with currentWeights := input.currentWeights.map (· + 1)},
      fun input => {input with past := LogicalText.logical "different original positions"},
      fun input => {input with current := LogicalText.logical "different current work"}] do
    let newInputs := requests.map change
    let revised := Matcher.GeometryMemo.prepare repeated.cache newInputs
    check (revised.computed == newInputs.length && revised.reused == 0)
      "changed term weights, text or spans reused old ranking"
  let negative : Matcher.GeometryMemo.Input := {
    past := LogicalText.logical "never previous", current := LogicalText.logical "future absent"
    pastWeights := [1, 1], currentWeights := [1, 1], novelty := 2 }
  let saved := Matcher.GeometryMemo.prepare {} [negative]
  let empty := Matcher.GeometryMemo.prepare saved.cache [negative]
  check ((Matcher.GeometryMemo.get empty.cache negative).result.isEmpty &&
      empty.reused == 1 && empty.computed == 0)
    "completed negative geometry was not reusable"
  let pruned := Matcher.GeometryMemo.prepare repeated.cache []
  check (pruned.cache.isEmpty) "unused ranking demands were retained or refreshed"
  let query := Matcher.compile normalizer "alpha common other"
  let direct := Matcher.findIn normalizer Quotient.literal corpus (.text "alpha common other")
    "alpha common other"
  let cached := Matcher.findInUsing normalizer (Matcher.CompiledDemand.make normalizer)
    (Matcher.GeometryMemo.provider repeated.cache)
    Quotient.literal corpus (.text "alpha common other") "alpha common other"
  check (cached.map (·.projectionWork) == direct.map (·.projectionWork) &&
      cached.map (fun m => m.work.alignment?.map (·.priorInDemand)) ==
        direct.map (fun m => m.work.alignment?.map (·.priorInDemand)) &&
      cached.map (fun m => m.work.alignment?.map (·.demandInPrior)) ==
        direct.map (fun m => m.work.alignment?.map (·.demandInPrior)) &&
      (Matcher.GeometryMemo.provider repeated.cache query query [1, 1, 1] [1, 1, 1] 3) ==
      (Matcher.pairedCoverages query query [1, 1, 1] [1, 1, 1] 3))
    "memoized ranking changed actual Match coverage or projection"
  IO.println "PASS demanded ranking reuse, weights/count/text/span invalidation, negative results, pruning and production Match oracle"

/-- Compare the previous full frequency fold with the connected incremental
prepare, using the same compiled-owner cache and alternating timing order.
This measures corpus preparation, not model tokens or end-to-end hook time. -/
def testFrequencyPerformance : IO Unit := do
  let normalize := LogicalText.logicalNormalizer
  let shared := String.intercalate " " ((List.range 24).map fun n => s!"shared{n}")
  let makeOwner := fun n => OutcomeEdge.make (.text s!"inspect record{n} {shared}")
    (.text s!"observed result{n}") [] (by simp) (by simp)
  let retained := (List.range 128).map makeOwner
  let mut previous := (TestOracle.CorpusCache.prepare normalize {} {outcomes := retained}).index
  let mut samples : List Lean.Json := []
  for run in List.range 20 do
    let owners := retained ++ [makeOwner (128 + run)]
    let graph : WorkGraph := {outcomes := owners}
    let full := do
      let started ← IO.monoNanosNow
      let batch := TestOracle.CorpusCache.prepareOwners normalize previous owners
      let reference := Matcher.Corpus.fromCandidates batch.candidates graph.subworks graph.all
      let observed := reference.frequency "shared1" + reference.frequency s!"record{128 + run}"
      check (observed == 130) "full frequency baseline did not execute the same update"
      pure ((← IO.monoNanosNow) - started)
    let delta := do
      let started ← IO.monoNanosNow
      let prepared := TestOracle.CorpusCache.prepare normalize previous graph
      let observed := prepared.corpus.frequency "shared1" + prepared.corpus.frequency s!"record{128 + run}"
      check (observed == 130 && prepared.freshCompiles == 1)
        "incremental timing did not execute the same owner update"
      pure (prepared, (← IO.monoNanosNow) - started)
    let measured : TestOracle.CorpusCache.Prepared normalize graph × Nat × Nat ←
      if run % 2 == 0 then do
      let fullNs ← full
      let (prepared, deltaNs) ← delta
      pure (prepared, fullNs, deltaNs)
      else do
      let (prepared, deltaNs) ← delta
      let fullNs ← full
      pure (prepared, fullNs, deltaNs)
    let (prepared, fullNs, deltaNs) := measured
    check (prepared.frequencyTouches ≤ 64)
      "an update revisited terms of the 128 retained owners"
    samples := samples ++ [Lean.Json.mkObj [
      ("run", Lean.toJson run), ("full_ns", Lean.toJson fullNs),
      ("delta_ns", Lean.toJson deltaNs), ("frequency_touches", Lean.toJson prepared.frequencyTouches)]]
    previous := prepared.index
  IO.println ((Lean.Json.mkObj [
    ("kind", .str "compiled_owner_corpus_preparation"),
    ("retained_owners", Lean.toJson (128 : Nat)), ("samples", Lean.toJson samples)]).compress)

/-- Compare the complete pure discovery+saturation+extraction path under
result corrections. Includes demanded ranking preparation in the delta arm.
Both arms use the same already compiled corpus and alternate execution order. -/
def testRankingPerformance : IO Unit := do
  let normalize := LogicalText.logicalNormalizer
  let makeOwner := fun n revision => OutcomeEdge.make
    (.text s!"inspect shared{n} symbol{n} source{n} common evidence")
    (.text s!"shared{n} symbol{n} source{n} saved evidence revision{revision}")
    [] (by simp) (by simp)
  let owners := (List.range 16).map (makeOwner · (0 : Nat))
  let initial : WorkGraph := {outcomes := owners}
  let mut index := (TestOracle.CorpusCache.prepare normalize {} initial).index
  let mut cache : SearchMemo.Cache := none
  let mut samples : List Lean.Json := []
  for run in List.range 20 do
    let owners := owners.dropLast ++ [makeOwner 15 run]
    let graph : WorkGraph := {outcomes := owners}
    let prepared := TestOracle.CorpusCache.prepare normalize index graph
    let input : SearchMemo.Input := {
      sources := ["ranking-performance"], authorities := [], origins := [], unionOrigins := []
      values := owners.map (·.relation), unions := [], graph
      current := "inspect shared0 symbol0 source0 common evidence"
      evidence := none, semantic := {}, localUnion := true, native := false }
    let full := do
      let start ← IO.monoNanosNow
      let result := SearchMemo.evaluate input prepared
      let size := result.map (·.discovery.hits.length) |>.getD 0
      check (size > 0) "performance reference had no actual discovery"
      let elapsed := (← IO.monoNanosNow) - start
      pure (result, elapsed)
    let delta := do
      let start ← IO.monoNanosNow
      let found := SearchMemo.get cache input prepared
      let size := found.1.result.map (·.discovery.hits.length) |>.getD 0
      check (size > 0) "performance delta had no actual discovery"
      let elapsed := (← IO.monoNanosNow) - start
      pure (found, elapsed)
    let measured : (Option SearchMemo.PreparedDiscovery × Nat) ×
        ((SearchMemo.Result input × SearchMemo.Cache) × Nat) ←
      if run % 2 == 0 then do
        let reference ← full
        let actual ← delta
        pure (reference, actual)
      else do
        let actual ← delta
        let reference ← full
        pure (reference, actual)
    let ((reference, fullNs), ((actual, updated), deltaNs)) := measured
    let render := fun (result : Option SearchMemo.PreparedDiscovery) => result.bind fun found =>
      renderAutomatic [] 24000 input.current [] false true found.discovery
        ⟨found.extraction, found.exact⟩
    check ((Lean.toJson (render reference)).compress ==
        (Lean.toJson (render actual.result)).compress)
      "ranking performance changed full rendered handoff after a correction"
    samples := samples ++ [Lean.Json.mkObj [
      ("run", Lean.toJson run), ("full_ns", Lean.toJson fullNs), ("delta_ns", Lean.toJson deltaNs)]]
    index := prepared.index
    cache := updated
  IO.println ((Lean.Json.mkObj [("kind", .str "discovery_saturation_extraction"),
    ("owners", Lean.toJson (16 : Nat)), ("samples", Lean.toJson samples)]).compress)

structure ContextQueryFixture (text : String) where
  demand : Matcher.CompiledDemand LogicalText.logicalNormalizer text false
  candidate : Matcher.Candidate
  work : Matcher.WorkAlignment

def contextQueryFixture (text : String) : IO (ContextQueryFixture text) := do
  let normalize := LogicalText.logicalNormalizer
  let owner := OutcomeEdge.make (.text text) (.text "stored original evidence") [] (by simp) (by simp)
  let some candidate := Matcher.Corpus.compileCandidate normalize owner |
    throw (IO.userError "context query fixture lost its textual owner")
  let corpus := Matcher.Corpus.fromCandidates [candidate] []
  let demand := Matcher.CompiledDemand.make normalize text false
  let some (work, _) := (candidate.preparedWorks Matcher.pairedCoverages Quotient.literal corpus
      (.text text) demand.pattern demand.workPatterns {} false).head? |
    throw (IO.userError "context query fixture did not produce an actual Work alignment")
  pure {demand, candidate, work}

/-- Test-only observation of evaluations; production normalizers stay pure.
The implementation returns exactly the supplied normalizer's pieces. -/
unsafe def observedNormalizerImpl (trace : IO.Ref (List String))
    (normalize : LogicalText.Normalizer) (text : String) : List LogicalText.Piece :=
  match unsafeIO (do
      trace.modify (text :: ·)
      pure (normalize text)) with
  | .ok pieces => pieces
  | .error error => panic! toString error

@[implemented_by observedNormalizerImpl]
def observedNormalizer (_trace : IO.Ref (List String))
    (normalize : LogicalText.Normalizer) (text : String) : List LogicalText.Piece :=
  normalize text

def checkFullPattern (actual expected : Matcher.Pattern) : IO Unit := do
  check (actual.logical == expected.logical && actual.locator == expected.locator &&
      actual.surface.toList == expected.surface.toList &&
      actual.surfaces.toList == expected.surfaces.toList &&
      actual.contextSurface.toList == expected.contextSurface.toList)
    "lazy normalization changed canonical text, positions, ordered anchors, context or locator"

def testLazyNormalization : IO Unit := do
  let huge := String.intercalate "\n" ((List.range 32768).map fun i => s!"unused_evidence_{i}")
  let whole : LogicalText.Normalizer := fun text =>
    [{text, source := {start := 0, stop := text.utf8ByteSize}}]
  let mut comparisons := 0
  for normalizer in [LogicalText.logicalNormalizer, whole] do
    for text in ["", "alpha alpha beta", "αβ 日本語 🥚",
        "./src/old.cc https://example.invalid/v1/file.cc symbol_name",
        "{\"text\":\"alpha\\nbeta\"}"] do
      let trace ← IO.mkRef ([] : List String)
      let source ← IO.mkRef text
      let compiled ← IO.mkRef (Matcher.compile (observedNormalizer trace normalizer) (← source.get))
      check ((← trace.get).isEmpty) "Pattern construction eagerly normalized its source"
      let control ← IO.mkRef (Matcher.makePattern
        (LogicalText.build (observedNormalizer trace normalizer) (← source.get)))
      check ((← trace.get) == [text]) "eager negative control did not observe normalization"
      trace.set []
      let actual ← compiled.get
      let expected ← control.get
      for _ in [:3] do
        checkFullPattern actual expected
      check ((← trace.get) == [text]) "canonical fields normalized the same source more than once"
      comparisons := comparisons + 1
  -- This is the actual complete compiler and matcher, not only Thunk.get.
  -- Construction and a rejected Work match must leave the giant body unused.
  let trace ← IO.mkRef ([] : List String)
  let normalize := observedNormalizer trace LogicalText.logicalNormalizer
  let source ← IO.mkRef huge
  let body ← source.get
  let edge := OutcomeEdge.make (.text "inspect alpha parser") (.text body) [] (by simp) (by simp)
  let some candidate := Matcher.Corpus.compileCandidate normalize edge |
    throw (IO.userError "lazy compilation lost a textual owner")
  let retained ← IO.mkRef candidate
  check ((← trace.get).isEmpty) "complete candidate compiler eagerly normalized Work or Outcome"
  let currentText := "unrelated omega zeta"
  let current := Value.text currentText
  let demand := Matcher.CompiledDemand.make normalize currentText false
  let corpus : Matcher.Corpus := {candidates := [candidate], frequency := fun _ => 0, subworks := []}
  check ((candidate.findMatches normalize Matcher.pairedCoverages Quotient.literal corpus current
      currentText false demand none {}).isEmpty) "disjoint Work unexpectedly matched"
  check (!((← trace.get).contains body)) "rejected Work normalized an unused giant Outcome"
  let some outcome := (← retained.get).outcome |
    throw (IO.userError "lazy compiler lost its original textual Outcome")
  -- Logical units force one evaluation; later fields and repeated reads use it.
  check (outcome.logical.units.length == 32768) "forced giant body has incomplete units"
  check (outcome.locator == hash outcome.logical) "lazy locator diverged from complete logical text"
  check (outcome.logical.original == body) "lazy Outcome replaced its original evidence"
  check (((← trace.get).filter (· == body)).length == 1)
    "unused/forced giant Outcome was normalized repeatedly"
  trace.set []
  let some work := Matcher.Corpus.compileWorkCandidate normalize edge |
    throw (IO.userError "Work phase lost its owner")
  let finished ← IO.mkRef (Matcher.Corpus.finishCandidate normalize work)
  check ((← trace.get).isEmpty) "phase completion eagerly normalized its Outcome"
  let memo := Matcher.Corpus.OutcomeMemo.prepare ({} : Matcher.Corpus.OutcomeMemo.Cache normalize)
    edge.outcome
  let memoRef ← IO.mkRef memo
  check ((← trace.get).isEmpty) "Outcome memo preparation eagerly normalized its body"
  let prepared ← memoRef.get
  let reused := Matcher.Corpus.OutcomeMemo.prepare prepared.cache edge.outcome
  check reused.reused "equal original body did not retain its canonical memo"
  let some cached := reused.compiled.pattern | throw (IO.userError "memo lost the textual Outcome")
  check (cached.logical == outcome.logical) "memo normalization differs from complete candidate"
  let some finishedPattern := (← finished.get).outcome | throw (IO.userError "finish lost its Outcome")
  check (finishedPattern.logical == outcome.logical) "phase completion changed complete normalization"
  check (((← trace.get).filter (· == body)).length == 2)
    "independent finish/memo normalized before demand or memo reuse recomputed its body"
  trace.set []
  for result in [Value.atom (ByteArray.mk #[255]), Value.applyList .all [.semantic (.text body)]] do
    let owner := OutcomeEdge.make (.text "inspect alpha parser") result [] (by simp) (by simp)
    let some compiled := Matcher.Corpus.compileCandidate normalize owner |
      throw (IO.userError "nontextual Outcome lost its Work owner")
    check compiled.outcome.isNone "nontextual Outcome acquired a text Pattern"
  check ((← trace.get).isEmpty) "nontextual/invalid UTF-8 Outcome invoked the normalizer"
  IO.println s!"PASS lazy canonical normalization: {comparisons} complete eager comparisons; construction/rejected Work/phase completion/memo reuse, 32768-unit unused body, exact-once demand and nontextual Outcomes"

/-- Frozen pre-reuse factory for a phase comparison, not another search lane. -/
def contextRowBeforeReuse (text : String) (candidate : Matcher.Candidate) (work : Matcher.WorkAlignment) :
    Matcher.PreparedMatch LogicalText.logicalNormalizer (.text text) text := {
  candidate, work, retrieved := false
  contextQuery := candidate.outcome.map (fun _ => Matcher.contextPattern LogicalText.logicalNormalizer
    (.text text) text work)
  contextExact := rfl }

def contextTermsBeforeStreaming (rows : List (Matcher.PreparedMatch normalize current text))
    (reverse : Bool) : List String :=
  hashDistinct (rows.flatMap fun row =>
    (row.contextQuery.toList ++ if reverse then row.candidate.outcome.toList else []).flatMap
      fun pattern => pattern.logical.units.map (·.text))

def testContextQueryReuse : IO Unit := do
  let mut comparisons := 0
  for text in ["inspect alpha parser", "inspect ./src/旧版.cc https://example.invalid/path",
      "共有 日本語 αβγ", "shell\n{\"command\":\"read alpha_parser\"}"] do
    let fixture ← contextQueryFixture text
    let current := Value.text text
    for child in [false, true] do
      for fragment in [text, "alpha parser", "共有 日本語"] do
        let work := {fixture.work with subwork := child, currentFragment := .text fragment}
        let cached := Matcher.reusedContextPattern fixture.demand current work
        let expected := Matcher.contextPattern LogicalText.logicalNormalizer current text work
        check (cached.val.logical == expected.logical && cached.val.locator == expected.locator &&
            cached.val.surface.toList == expected.surface.toList &&
            cached.val.surfaces.toList == expected.surfaces.toList)
          "query sharing changed source bytes, logical units, spans, surfaces or locator"
        let actual := Matcher.PreparedMatch.make LogicalText.logicalNormalizer current text fixture.demand
          fixture.candidate work false
        let before := contextRowBeforeReuse text fixture.candidate work
        for reverse in [false, true] do
          let rows := List.replicate 32 actual
          check (Matcher.contextTerms rows reverse == contextTermsBeforeStreaming
              (List.replicate 32 before) reverse)
            "streamed frequency terms changed repeated query order or reverse Outcome requirements"
        comparisons := comparisons + 1
  IO.println s!"PASS context query reuse: {comparisons} complete pattern comparisons, byte-equal parent/current, distinct derived child, Unicode/path/URI/native text and streamed forward/reverse domains"

def testContextUnitIndex : IO Unit := do
  for text in ["", "abc", "αβ 日本語 🥚", "{\"text\":\"alpha\\nbeta\"}"] do
    let prepared := LogicalText.ByteSource.make text
    for start in [:text.utf8ByteSize + 2] do
      for stop in [:text.utf8ByteSize + 2] do
        let span : LogicalText.ByteSpan := {start, stop}
        check (prepared.slice? span == LogicalText.byteSlice? text span)
          "prepared bytes changed empty, reversed, out-of-bounds or split UTF-8 slice"
  let normalizeWhole : LogicalText.Normalizer := fun text =>
    [{text, source := {start := 0, stop := text.utf8ByteSize}}]
  let mut comparisons := 0
  for normalize in [LogicalText.logicalNormalizer, normalizeWhole] do
    for source in ["", "alpha alpha alpha", "alpha beta alpha\nbeta αβ 日本語",
        "./src/old.cc https://example.invalid/v1/file.cc symbol_name",
        "{\"text\":\"alpha\\nbeta\\nalpha\"}",
        String.intercalate " " (List.replicate 128 (String.ofList (List.replicate 128 'a')))] do
      let target := Matcher.compile normalize source
      for key in target.surfaces.toList ++ ["missing", "alpha", "alpha alpha"] do
        check (target.contextSurface.getD key [] ==
            (target.surface.getD key []).filter LogicalText.singleUnit)
          "unit context directory changed repeated occurrence order or byte positions"
      for text in ["", "alpha", "alpha alpha alpha alpha", "alpha beta", "日本語 αβ",
          "./src/old.cc", "missing"] do
        let query := Matcher.compile normalize text
        for reverse in [false, true] do
          let (query, target) := if reverse then (target, query) else (query, target)
          let requested := Std.HashSet.ofList (query.logical.units.map (·.text))
          let directory := target.contextDemand query
          for key in requested.toList do
            check (directory.getD key [] == target.contextSurface.getD key [])
              "demanded context lost a repeated, negative or ordered unit lookup"
          check (directory.toList.all (fun entry => requested.contains entry.1))
            "demanded context retained an unrequested unit key"
          for validWeights in [false, true] do
            let weights := List.replicate
              (query.logical.units.length + if validWeights then 0 else 1) 7
            let actual := Matcher.surfaceContextCover query target weights 9
            let expected := Matcher.surfaceContextCoverWith target.surface query target weights 9
            check (decide (actual = expected))
              "unit-only context changed complete coverage, misses, weights or source spans"
            for native in [false, true] do
              let actualFragment := actual.bind fun coverage =>
                Matcher.materializeContext target.logical coverage.targetSpans native
              let expectedFragment := expected.bind fun coverage =>
                Matcher.materializeContext target.logical coverage.targetSpans native
              check (actualFragment == expectedFragment)
                "unit-only context changed authoritative source projection"
            comparisons := comparisons + 1
  let malformed : LogicalText.T := {original := "abc", text := "abc", units := [
    {logical := {start := 0, stop := 2}, source := {start := 0, stop := 1}, text := "different"},
    {logical := {start := 2, stop := 1}, source := {start := 8, stop := 9}, text := "backwards"},
    {logical := {start := 0, stop := 9}, source := {start := 0, stop := 3}, text := "out-of-bounds"}]}
  let pattern := Matcher.makePattern malformed
  for key in pattern.surfaces.toList ++ ["different", "backwards", "out-of-bounds"] do
    check (pattern.contextSurface.getD key [] ==
      (pattern.surface.getD key []).filter LogicalText.singleUnit)
      "unit directory assumed valid or disjoint arbitrary normalizer spans"
    let query := Matcher.compile LogicalText.logicalNormalizer key
    check (decide (Matcher.surfaceContextCover query pattern [7] 9 =
      Matcher.surfaceContextCoverWith pattern.contextSurface query pattern [7] 9))
      "demanded context assumed unit.text equals an arbitrary logical byte slice"
  IO.println s!"PASS prepared byte slices and context unit index: {comparisons} complete forward/reverse coverages, source fragments, repeats, Unicode/path/URI/native JSON, invalid weights and arbitrary spans"

/-- Controlled old eager/full versus demanded unit preparation. Only this
phase is timed; complete native hook comparisons are recorded separately. -/
def contextColdProcess (mode : String) (path : System.FilePath) : IO UInt32 := do
  check (mode == "write" || mode == "read") "context cold process expects write/read"
  let path ← DB.PageMap.absolute path
  let snapshot ← if mode == "write" then do
      if ← path.pathExists then IO.FS.removeDirAll path
      DB.PageMap.create path (Persistence.valueToJson (.text "cold-context-process")).compress
    else DB.PageMap.pin path
  let normalize := LogicalText.logicalNormalizer
  let query := Matcher.compile normalize (String.intercalate " " (List.replicate 32 "alpha") ++ " missing")
  let outcome := Matcher.compile normalize (String.intercalate " " (List.replicate 64 "alpha"))
  let corpus : Matcher.Corpus := {
    candidates := [], subworks := []
    population := if mode == "write" then 8 else 64,
    frequency := fun _ => if mode == "write" then 1 else 33}
  let reader ← Matcher.RankMemo.Reader.new snapshot .context
  let (actual, state) ← Matcher.GeometryMemo.Context.groundPatternsM normalize corpus false false none
    outcome query (some reader) {}
  let signature := fun (context : Option Matcher.ContextAlignment) =>
    context.map fun value => (value.demandInOutcome, value.outcomeFragment, value.alreadyVisible)
  check (signature actual.val == signature (Matcher.groundContextPatterns normalize corpus false false none outcome query))
    "independent process context differs from the complete reference"
  check (state.saved.length == 1 && (if mode == "write" then state.repaired == 1 && state.reused == 0
    else state.repaired == 0 && state.reused == 1)) "independent process failed to produce/replay its durable plan"
  Matcher.RankMemo.publish path state.saved .context
  let final ← DB.PageMap.pin path
  if mode == "read" then check (final.head == snapshot.head) "cold rescore rewrote identical context bytes"
  IO.println ((Lean.Json.mkObj [
    ("kind", .str "independent_context_process"), ("mode", .str mode),
    ("replayed", Lean.toJson state.reused), ("repaired", Lean.toJson state.repaired),
    ("charged", Lean.toJson state.charged), ("read_bytes", Lean.toJson (← snapshot.readBytes.get)),
    ("appended_bytes", Lean.toJson (final.head.bytes - snapshot.head.bytes)),
    ("covered_weight", Lean.toJson (actual.val.map (·.demandInOutcome.coveredWeight)))]).compress)
  IO.println s!"PASS separate process context {mode} with current frequency score and exact original coverage"
  pure 0

def contextReplayTiming : IO UInt32 := do
  let normalize := LogicalText.logicalNormalizer
  let query := Matcher.compile normalize (String.intercalate " " (List.replicate 512 "alpha"))
  let target := Matcher.compile normalize (String.intercalate " " (List.replicate 65536 "alpha"))
  let state ← Matcher.GeometryMemo.Context.Prepared.addM {} none query target
  let fixture ← IO.mkRef (query, target)
  let observed ← IO.mkRef (none : Option Matcher.Coverage)
  let mut samples : List Lean.Json := []
  for run in [:3] do
    let weights := List.replicate 512 (run + 3)
    let measure := fun current => do
      let (query, target) ← fixture.get
      let begin ← IO.monoNanosNow
      observed.set (if current then Matcher.GeometryMemo.Context.provider state.cache query target weights 100
        else Matcher.surfaceContextCover query target weights 100)
      let elapsed := (← IO.monoNanosNow) - begin
      return (← observed.get, elapsed)
    let (current, full) ← if run % 2 == 0 then do
      let full ← measure false
      let current ← measure true
      pure (current, full)
    else do
      let current ← measure true
      let full ← measure false
      pure (current, full)
    check (decide (current.1 = full.1) && current.1.any (fun c =>
      c.coveredUnits.length == 512 && c.coveredWeight == 512 * (run + 3)))
      "warm geometry timing changed complete coverage under new frequency scores"
    samples := samples ++ [Lean.Json.mkObj [("run", Lean.toJson run),
      ("current_ns", Lean.toJson current.2), ("directory_ns", Lean.toJson full.2)]]
  IO.println ((Lean.Json.mkObj [("kind", .str "context_frequency_rescore"),
    ("query_units", Lean.toJson (512 : Nat)), ("target_units", Lean.toJson (65536 : Nat)),
    ("samples", Lean.toJson samples), ("generative_calls", Lean.toJson (0 : Nat)),
    ("scope", .str "Warm certified context geometry plus complete fresh scoring after canonical normalization. Both lanes use identical current weights and complete Coverage comparison. Directory is rebuilt only in the current uncached reference. No whole-hook, storage or token claim.")]).compress)
  pure 0

def testContextReplay : IO Unit := do
  let normalize := LogicalText.logicalNormalizer
  let signature := fun (context : Option Matcher.ContextAlignment) =>
    context.map fun value => (value.demandInOutcome, value.outcomeFragment, value.alreadyVisible)
  let mut checks := 0
  for queryText in ["", "alpha alpha beta missing", "./src/old.cc 日本語 λ",
      String.intercalate " " (List.replicate 40 "alpha")] do
    let query := Matcher.compile normalize queryText
    for targetText in ["", "alpha alpha beta", "beta alpha alpha", "prefix alpha beta missing",
        "./src/old.cc 日本語 λ", String.intercalate " " (List.replicate 80 "alpha")] do
      let target := Matcher.compile normalize targetText
      let input : Matcher.GeometryMemo.Context.Input :=
        ⟨query.logical, target.logical, query.locator, target.locator⟩
      let original := Matcher.GeometryMemo.Context.obtain none input
      let encoded := Matcher.ContextPlan.encode original.1.instructions
      check (Matcher.ContextPlan.decode encoded == some original.1.instructions)
        "canonical context instruction codec changed a negative or original span"
      let replay := Matcher.GeometryMemo.Context.obtain (some encoded) input
      check replay.2 "a complete producer context plan did not certify"
      for hint in [encoded, [], encoded.tail, encoded.reverse, encoded ++ [0],
          encoded.map (· + 1), [1], [1, 1000000000], List.replicate 40 0] do
        let entry := (Matcher.GeometryMemo.Context.obtain (some hint) input).1
        let cache := ({} : Matcher.GeometryMemo.Context.Cache).insert input.locator entry
        for weights in [[], query.logical.units.map (fun _ => 3),
            query.logical.units.zipIdx.map (fun (_, n) => n + 1)] do
          for ceiling in [1, 8, 100] do
            check (decide (Matcher.GeometryMemo.Context.provider cache query target weights ceiling =
              Matcher.surfaceContextCover query target weights ceiling))
              "corrupt/truncated/negative context plan changed complete coverage or today's score"
            checks := checks + 1
      let changed := Matcher.compile normalize (targetText ++ " newly_matched")
      let changedInput := {input with target := changed.logical}
      let collision := ({} : Matcher.GeometryMemo.Context.Cache).insert changedInput.locator original.1
      check (Matcher.GeometryMemo.Context.lookup collision changedInput |>.isNone)
        "full source geometry was bypassed by a forced locator collision"
  let root ← DB.PageMap.absolute ".lake/context-replay"
  if ← root.pathExists then IO.FS.removeDirAll root
  let snapshot ← DB.PageMap.create root (Persistence.valueToJson (.text "context-replay")).compress
  let reader ← Matcher.RankMemo.Reader.new snapshot .context
  let queryText := String.intercalate " " (List.replicate 32 "alpha") ++ " missing"
  let query := Matcher.compile normalize queryText
  let outcomeText := String.intercalate " " (List.replicate 64 "alpha")
  let outcome := Matcher.compile normalize outcomeText
  let firstCorpus : Matcher.Corpus := {candidates := [], subworks := [], population := 8, frequency := fun _ => 1}
  let (first, state) ← Matcher.GeometryMemo.Context.groundPatternsM normalize firstCorpus false false
    (some "unused reverse evidence") outcome query (some reader) {}
  check (signature first.val == signature (Matcher.groundContextPatterns normalize firstCorpus false false
      (some "unused reverse evidence") outcome query) && state.repaired == 1 && state.reused == 0 &&
      state.saved.length == 1 && (← reader.loads.get) == 1)
    "actual forward grounding prepared an unused reverse demand or changed the original fragment"
  Matcher.RankMemo.publish root state.saved .context
  let published ← DB.PageMap.pin root
  let cold ← Matcher.RankMemo.Reader.new published .context
  let revised : Matcher.Corpus := {candidates := [], subworks := [], population := 64, frequency := fun _ => 33}
  let (second, repeated) ← Matcher.GeometryMemo.Context.groundPatternsM normalize revised true true
    none outcome query (some cold) {}
  check (repeated.reused == 1 && repeated.repaired == 0 &&
    signature second.val == signature (Matcher.groundContextPatterns normalize revised true true none outcome query) &&
    (second.val.map (·.demandInOutcome.coveredWeight)) != (first.val.map (·.demandInOutcome.coveredWeight)))
    "cold persisted geometry did not reuse the plan and reconstruct changed frequency/population/native scores"
  let (_, inMemory) ← Matcher.GeometryMemo.Context.groundPatternsM normalize firstCorpus false false
    none outcome query (some cold) repeated
  check (inMemory.memoryReused == 1 && inMemory.repaired == 0 && (← cold.loads.get) == 1)
    "unchanged source geometry was reloaded or recomputed for a new frequency demand"
  Matcher.RankMemo.publish root repeated.saved .context
  check ((← DB.PageMap.pin root).head == published.head)
    "frequency-only changes rewrote the identical durable geometric plan"
  check ((← Matcher.RankMemo.read published).isEmpty &&
      (← Matcher.RankMemo.read published .selection).isEmpty)
    "context plans entered the rank or selection namespace"
  -- Exercise the production PreparedMatch caller. The old plan must remain
  -- reachable after the source body changes, without copying it manually to
  -- the new body's hash. Every result is still checked against fresh grounding.
  let fixture ← contextQueryFixture queryText
  let makeRow := fun body => do
    let owner := OutcomeEdge.make (.text queryText) (.text body) [] (by simp) (by simp)
    let some candidate := Matcher.Corpus.compileCandidate normalize owner |
      throw (IO.userError "operation-bound context lost its candidate")
    return Matcher.PreparedMatch.make normalize (.text queryText) queryText fixture.demand
      candidate fixture.work false
  let originalRow ← makeRow outcomeText
  let (_, produced) ← Matcher.GeometryMemo.Context.groundRowM originalRow firstCorpus false none
    (some (← Matcher.RankMemo.Reader.new (← DB.PageMap.pin root) .context)) {}
  check (produced.saved.length == 1 && produced.saved.head!.1 ==
      Matcher.GeometryMemo.Context.hintKey query originalRow.candidate.work.locator)
    "production context used the changing body locator instead of the stable operation hint"
  Matcher.RankMemo.publish root produced.saved .context
  for (body, unchanged) in [(outcomeText ++ " unrequested_new_fact", true),
      (outcomeText ++ " missing", false), ("prefix " ++ outcomeText, false),
      (String.intercalate " " (List.replicate 31 "alpha"), false)] do
    let row ← makeRow body
    let reader ← Matcher.RankMemo.Reader.new (← DB.PageMap.pin root) .context
    let (actual, repaired) ← Matcher.GeometryMemo.Context.groundRowM row revised false none
      (some reader) {}
    let wanted := row.ground revised false none
    check (actual.val.demand == wanted.demand && actual.val.edge.relation == wanted.edge.relation &&
        actual.val.retrieved == wanted.retrieved && signature actual.val.context == signature wanted.context &&
        repaired.saved.head!.1 == produced.saved.head!.1 &&
        (← reader.loads.get) == 1 &&
        (if unchanged then repaired.reused == 1 && repaired.repaired == 0
          else repaired.reused == 0 && repaired.repaired == 1))
      "changed production body missed stable operation advice or diverged from full current grounding"
  -- Retain the old locator deliberately: actual input certification, rather
  -- than its address, must decide new/removed matches and shifted byte spans.
  for changedText in [outcomeText ++ " missing", "prefix " ++ outcomeText,
      "deleted_result", String.intercalate " " (List.replicate 31 "alpha")] do
    let changed := Matcher.compile normalize changedText
    -- Nominate the stale trace under the new address, so certification is
    -- exercised rather than merely missing the optional slot.
    let oldTrace := state.saved.head!.2
    Matcher.RankMemo.publish root [(Matcher.RankMemo.binding query changed, oldTrace)] .context
    let changedReader ← Matcher.RankMemo.Reader.new (← DB.PageMap.pin root) .context
    let (actual, repaired) ← Matcher.GeometryMemo.Context.groundPatternsM normalize firstCorpus false false
      none changed query (some changedReader) {}
    check (repaired.reused == 0 && repaired.repaired == 1 &&
      signature actual.val == signature (Matcher.groundContextPatterns normalize firstCorpus false false none changed query))
      "a new match, correction, deletion or changed span retained obsolete context"
  let missing := Matcher.compile normalize (String.intercalate " " (List.replicate 32 "absent"))
  let reverseEvidence := some (outcomeText ++ " evidence")
  let (reverse, reverseState) ← Matcher.GeometryMemo.Context.groundPatternsM normalize firstCorpus false false
    reverseEvidence outcome missing (some cold) {}
  check (reverseState.repaired == 2 && reverse.val.any (·.alreadyVisible) &&
    signature reverse.val == signature (Matcher.groundContextPatterns normalize firstCorpus false false
      reverseEvidence outcome missing))
    "failed forward grounding did not execute exactly the original evidence reverse lane"
  let _ ← DB.PageMap.withWriter (← DB.PageMap.pin root) fun writer => do
    for (key, _) in state.saved do
      Persistence.Store.putNat writer (Persistence.Store.key (Matcher.RankMemo.row key .context) 0) (10^12)
    Persistence.Store.writeChange writer ⟨[], [], false⟩
  let damaged ← Matcher.RankMemo.Reader.new (← DB.PageMap.pin root) .context
  let (recovered, repaired) ← Matcher.GeometryMemo.Context.groundPatternsM normalize firstCorpus false false
    none outcome query (some damaged) {}
  check (repaired.repaired == 1 && repaired.reused == 0 &&
    signature recovered.val == signature (Matcher.groundContextPatterns normalize firstCorpus false false none outcome query))
    "an oversized corrupt optional hint changed the authoritative result or prevented recovery"
  IO.println s!"PASS context geometry: {checks} full coverage oracles, canonical wire, cold/current scores, stable operation-bound repair after body changes, negative/new/deleted matches, collisions, corruption, separate DB lanes and unchanged publication"

def testContextQueue : IO Unit := do
  -- Preserve the original rarity interpreter independently of the array
  -- implementation, including invalid ordinals and weight defaults.
  let originalAnchors := fun (query : Matcher.Pattern) (weights : List Nat)
      (ceiling : Nat) (covered : List Nat) =>
    (covered.filterMap fun ordinal =>
      if Matcher.rareAnchor ceiling (weights.getD ordinal 0) then
        match query.logical.units[ordinal]? with
        | some unit => if unit.text.isEmpty then none else some unit.text
        | none => none
      else none).eraseDups.length
  let mut comparisons := 0
  for text in ["", "alpha alpha beta", "./src/old.cc https://example.invalid/v1", "日本語 αβ 🥚"] do
    let query := Matcher.compile LogicalText.logicalNormalizer text
    for weights in [[], List.replicate query.logical.units.length 7,
        (List.range (query.logical.units.length + 3)).map (fun n => n % 11)] do
      for covered in [[], [0, 0, 1, 9, 90000], List.range query.logical.units.length] do
        for ceiling in [0, 1, 3, 9, 10000] do
          check (Matcher.distinctiveAnchorCount query weights ceiling covered ==
              originalAnchors query weights ceiling covered)
            "array-backed rarity changed duplicates, absent weights or source units"
          comparisons := comparisons + 1
  let queryText := String.intercalate " " (List.replicate 8192 "alpha")
  let targetText := String.intercalate " " (List.replicate 16384 "alpha")
  let queries ← IO.mkRef (Matcher.compile LogicalText.logicalNormalizer queryText)
  let targets ← IO.mkRef (Matcher.compile LogicalText.logicalNormalizer targetText)
  let weights := List.replicate 8192 9
  -- Warm only canonical normalization. Both timed lanes construct the same
  -- demanded directory; neither gets an already built occurrence queue.
  check ((← queries.get).logical.units.length == 8192 &&
      (← targets.get).logical.units.length == 16384) "repeated-word fixture did not contain its complete units"
  let observed ← IO.mkRef (none : Option Matcher.Coverage)
  let mut currentTimes : List Nat := []
  let mut referenceTimes : List Nat := []
  let mut signature : Option (Option Matcher.Coverage) := none
  for run in [:3] do
    -- Alternate order; keep pure calls behind dynamic Ref reads and store
    -- their complete result before reading the ending clock.
    for current in (if run % 2 == 0 then [true, false] else [false, true]) do
      let query ← queries.get
      let target ← targets.get
      let begin ← IO.monoNanosNow
      observed.set (if current then Matcher.surfaceContextCover query target weights 9
        else Matcher.surfaceContextCoverWith (target.contextDemand query) query target weights 9)
      let elapsed := (← IO.monoNanosNow) - begin
      let result ← observed.get
      if let some previous := signature then
        check (decide (result = previous)) "queue optimization changed full coverage, positions or score"
      signature := some result
      if current then currentTimes := currentTimes ++ [elapsed]
      else referenceTimes := referenceTimes ++ [elapsed]
  let some (some result) := signature | throw (IO.userError "repeated words produced no complete coverage")
  check (result.coveredUnits == List.range 8192 && result.coveredWeight == 8192 * 9 &&
      result.distinctiveAnchors == 1 && result.querySpans.length == 8192 && result.targetSpans.length == 8192)
    "queue optimization lost repeated occurrences or double-counted a rarity anchor"
  check (currentTimes.all (fun n => n * 2 < referenceTimes.foldl Nat.min (referenceTimes.headD 0)))
    "certified occurrence queues showed no repeatable gain on the quadratic negative control"
  IO.println ((Lean.Json.mkObj [("kind", .str "certified_context_queue"),
    ("query_units", Lean.toJson (8192 : Nat)), ("target_units", Lean.toJson (16384 : Nat)),
    ("anchor_oracle_comparisons", Lean.toJson comparisons), ("current_ns", Lean.toJson currentTimes),
    ("filtered_queue_ns", Lean.toJson referenceTimes), ("complete_coverage_equal", .bool true),
    ("generative_calls", Lean.toJson (0 : Nat)),
    ("scope", .str "Demand directory construction and complete context coverage after canonical normalization. Three alternating measurements with dynamic inputs. Both lanes use current scoring; the reference retains the old repeated filtering. Not whole-hook or token evidence.")]).compress)
  IO.println "PASS certified context queues: complete original coverage, repeated/absent units, arbitrary spans in the unit suite, stale weight/position defaults, rare-anchor oracle and repeated phase gain"

def contextUnitTiming (mode : String) : IO UInt32 := do
  check (mode == "before" || mode == "unit" || mode == "current")
    "context unit timing expects before, unit or current"
  let text := String.intercalate "\n" ((List.range 65536).map fun i => s!"dependency_symbol_{i}")
  let query := Matcher.compile LogicalText.logicalNormalizer
    "dependency_symbol_17 dependency_symbol_4095 dependency_symbol_65535 dependency_symbol_17 missing"
  let weights := List.replicate query.logical.units.length 7
  let mut samples : List Nat := []
  let mut signature : Option String := none
  let mut forcedKeys := 0
  for run in [:4] do
    let begin ← IO.monoNanosNow
    -- Each iteration has distinct bytes. Otherwise pure preparation can be
    -- shared and cached thunks measure only replay after the first sample.
    let target := Matcher.compile LogicalText.logicalNormalizer (text ++ s!"\ntrial_{run}")
    let (coverage, keys) := if mode == "before" then
      (Matcher.surfaceContextCoverWith target.surface query target weights 9, target.surfaces.size)
    else if mode == "unit" then
      (Matcher.surfaceContextCoverWith target.contextSurface query target weights 9, 0)
    else (Matcher.surfaceContextCover query target weights 9, 0)
    let observed := reprStr coverage
    let fingerprint := s!"{keys}: {observed}"
    let elapsed := (← IO.monoNanosNow) - begin
    forcedKeys := forcedKeys + keys
    if let some previous := signature then
      check (fingerprint == previous) "context unit phase changed its complete coverage"
    signature := some fingerprint
    samples := samples ++ [elapsed]
  IO.println ((Lean.Json.mkObj [("kind", .str "context_unit_preparation"),
    ("mode", .str mode), ("source_base_bytes", Lean.toJson text.utf8ByteSize),
    ("source_units", Lean.toJson (65537 : Nat)), ("forced_work_keys", Lean.toJson forcedKeys),
    ("signature", .str (signature.getD "")), ("samples", Lean.toJson samples),
    ("scope", .str "Four distinct fresh texts. Normalizer, canonical Pattern preparation and complete context coverage. Unit uses the full unit directory; current retains only demanded keys. Both use the byte preparation in this binary. Before forces full Work anchors. Includes resident input; no storage, model call or whole-hook claim.")]).compress)
  pure 0

def contextQueryTiming (mode : String) : IO UInt32 := do
  check (mode == "before" || mode == "current") "context query timing expects before or current"
  let text := String.intercalate " " ((List.range 1024).map fun i => s!"dependency_symbol_{i}")
  let fixture ← contextQueryFixture text
  let mut samples : List Nat := []
  let mut signature : Option (Nat × UInt64) := none
  for _ in [:8] do
    let begin ← IO.monoNanosNow
    let rows := (List.range 64).map fun _ =>
      if mode == "before" then contextRowBeforeReuse text fixture.candidate fixture.work else
        Matcher.PreparedMatch.make LogicalText.logicalNormalizer (.text text) text fixture.demand
          fixture.candidate fixture.work false
    let terms := if mode == "before" then contextTermsBeforeStreaming rows false else Matcher.contextTerms rows false
    let digest := rows.foldl (fun digest row => row.contextQuery.toList.foldl (fun digest pattern =>
      mixHash digest (mixHash pattern.locator (mixHash (hash pattern.logical.units.length)
        (mixHash (hash pattern.surface.size) (hash pattern.surfaces.size))))) digest) (0 : UInt64)
    let digest := terms.foldl (fun digest term => mixHash digest (hash term)) digest
    let observed := (terms.length, digest)
    if let some previous := signature then
      check (observed == previous) "context query phase changed its complete fingerprint"
    signature := some observed
    let elapsed := (← IO.monoNanosNow) - begin
    check (elapsed > 0) "context query clock was read before evaluating the result"
    samples := samples ++ [elapsed]
  let some (terms, fingerprint) := signature | throw (IO.userError "missing context query timing signature")
  IO.println ((Lean.Json.mkObj [("kind", .str "repeated_context_query_preparation"),
    ("mode", .str mode), ("query_bytes", Lean.toJson text.utf8ByteSize),
    ("query_units", Lean.toJson fixture.demand.pattern.logical.units.length),
    ("rows", Lean.toJson (64 : Nat)), ("unique_terms", Lean.toJson terms),
    ("fingerprint", Lean.toJson fingerprint.toNat), ("samples", Lean.toJson samples),
    ("scope", .str "Factory and frequency-term collection only, with 64 repetitions of one actual Work alignment. Includes resident fixture; no new model calls or whole hook/storage claim.")]).compress)
  pure 0

def testDemandFrequencies : IO Unit := do
  let known : Std.HashMap String Nat := ({} : Std.HashMap String Nat).insert "retained" 7
  let requests ← IO.mkRef ([] : List String)
  let read := fun terms => do
    requests.modify (· ++ terms)
    -- An overlapping returned key cannot replace the pinned Work weight.
    pure ((terms.foldl (fun table term => table.insert term 0) ({} : Std.HashMap String Nat)).insert "retained" 99)
  let response ← readDemandFrequencies read known ["retained", "missing_zero"]
  check ((← requests.get) == ["missing_zero"] && response.table.getD "retained" 0 == 7 &&
      response.table.contains "missing_zero" && response.table.getD "missing_zero" 1 == 0)
    "frequency completion overwrote Work weights, reread a known key or lost an explicit zero"
  let rejected ← try
      let _ ← readDemandFrequencies (fun _ => pure {}) known ["omitted"]
      pure false
    catch _ => pure true
  check rejected "an omitted demanded frequency was silently replaced with zero"
  let normalizer := LogicalText.logicalNormalizer
  let owner := OutcomeEdge.make (.text "investigate alpha parser")
    (.text "alpha parser confirmed\nresult_only_word reverse_evidence") [] (by simp) (by simp)
  let other := OutcomeEdge.make (.text "investigate beta parser")
    (.text "beta evidence corrected") [] (by simp) (by simp)
  let corpus := Matcher.Corpus.build normalizer {outcomes := [owner, other]}
  let source := fun terms => pure (terms.foldl
    (fun table term => table.insert term (corpus.frequency term)) ({} : Std.HashMap String Nat))
  let mut comparisons := 0
  for text in ["investigate alpha parser", "alpha parser", "parser", "new missing evidence"] do
    for native in [false, true] do
      for evidence in [none, some "result_only_word reverse_evidence", some "absent external evidence"] do
        for semantic in [{}, ({related := [owner.relation, other.relation]} : Matcher.SemanticNominations)] do
          let query := Matcher.CompiledDemand.make normalizer text native
          let workRead ← readDemandFrequencies source {} (Matcher.Corpus.workTerms corpus.candidates query)
          let workCorpus := {corpus with frequency := fun term => workRead.table.getD term 0}
          let prepared := Matcher.prepareInUsing normalizer Matcher.pairedCoverages Quotient.literal
            workCorpus (.text text) text native query semantic
          let terms := Matcher.contextTerms prepared evidence.isSome
          if evidence.isNone then
            check (!terms.contains "result_only_word")
              "forward context requested an unused Outcome query weight"
          let contextRead ← readDemandFrequencies source workRead.table terms
          let groundedCorpus := {corpus with frequency := fun term => contextRead.table.getD term 0}
          let actual := prepared.map (fun row => row.ground groundedCorpus native evidence)
          let expected := findInUsingBeforeWorkGate normalizer (Matcher.CompiledDemand.make normalizer)
            Matcher.pairedCoverages Quotient.literal corpus (.text text) text evidence semantic native
          let flags := fun (m : Matcher.Match) => [m.work.subwork, m.work.pastWholeWork,
            m.work.wholeWorkIdentity, m.work.fragmentIdentity, m.retrieved]
          let fragments := fun (m : Matcher.Match) => [m.demand, m.edge.relation,
            m.work.pastFragment, m.work.currentFragment]
          let context := fun (m : Matcher.Match) => m.context.map fun c =>
            (c.demandInOutcome, c.outcomeFragment, c.alreadyVisible)
          check (actual.length == expected.length && actual.map flags == expected.map flags &&
              actual.map fragments == expected.map fragments && actual.map context == expected.map context &&
              actual.map (fun m => m.work.alignment?.map (·.priorInDemand)) ==
                expected.map (fun m => m.work.alignment?.map (·.priorInDemand)) &&
              actual.map (fun m => m.work.alignment?.map (·.demandInPrior)) ==
                expected.map (fun m => m.work.alignment?.map (·.demandInPrior)) &&
              actual.map (fun m => m.work.alignment?.map (fun a => (a.pastSpan, a.currentSpan))) ==
                expected.map (fun m => m.work.alignment?.map (fun a => (a.pastSpan, a.currentSpan))))
            "two-phase demanded frequency reads changed the full ordered pre-change Match"
          comparisons := comparisons + 1
  IO.println s!"PASS demanded frequencies: {comparisons} full Match comparisons, forward/reverse, native, semantic, explicit zero, missing-key rejection and pinned-weight preservation"

def testStreamingSourceParts : IO Unit := do
  let sources := ["", "\n", "\\n", "alpha\nbeta\n", "alpha\\nbeta\\n",
    "α😀\n共有\n", "ababacabac", "\\\\n\\nend", "aaaaa", "line\r\nnext\r\n"]
  for source in sources do
    for separator in ["", "\n", "\\n", "aba", "aa", "😀", "\r\n"] do
      for start in [0, 1, source.utf8ByteSize / 2, source.utf8ByteSize,
          source.utf8ByteSize + 1] do
        let spans : List LogicalText.ByteSpan := [{start, stop := start + 2},
          {start := 0, stop := 0}, {start := start + 1, stop := start + 5}]
        check (Matcher.intersectingSourceParts spans separator source =
          sourcePartsBeforeStreaming spans separator source)
          "streamed source projection changed exact bytes, delimiter semantics or line order"
        let consume := fun rows part => rows ++ [part]
        check (TextParts.foldSplitOn consume ([] : List String) source separator = source.splitOn separator)
          "streamed splitter changed an empty, overlapping or multibyte part"
      for spans in [([] : List LogicalText.ByteSpan), [{start := 0, stop := 0}],
          [{start := 9, stop := 3}], [{start := 0, stop := 1}],
          [{start := 4, stop := 7}, {start := 0, stop := 2}],
          [{start := source.utf8ByteSize + 2, stop := source.utf8ByteSize + 4}]] do
        check (Matcher.intersectingSourceParts spans separator source =
          sourcePartsBeforeStreaming spans separator source)
          "demand stopping dropped an empty, reversed, unsorted or out-of-source span"
  let suffix := String.join (List.replicate 32768 "irrelevant trailing source α😀\n")
  for separator in ["\n", "\\n", "aba", "😀", ""] do
    let first := "requested exact evidence"
    let source := first ++ separator ++ suffix
    let spans : List LogicalText.ByteSpan := [{start := 0, stop := 3}]
    check (Matcher.intersectingSourceParts spans separator source =
      sourcePartsBeforeStreaming spans separator source)
      "demand projection changed exact evidence preceding a large irrelevant suffix"
  let giantLine := String.join (List.replicate 32768 "selected evidence ")
  check (Matcher.intersectingSourceParts [{start := 0, stop := 1}] "\n" giantLine = [giantLine])
    "demand stopping truncated a required complete source line"
  let text := String.join (List.replicate 2048 "alpha 😀\nbeta\\ngamma\n")
  let spans : List LogicalText.ByteSpan := [{start := 0, stop := text.utf8ByteSize}]
  check (Matcher.intersectingSourceParts spans "\n" text = sourcePartsBeforeStreaming spans "\n" text)
    "streamed projection changed a complete multi-line selection"
  for native in [false, true] do
    let logical := LogicalText.logical text
    let spans := logical.units.take 12 |>.map (·.logical)
    check (decide (Matcher.materializeContext logical spans native =
      materializeContextBeforeStreaming logical spans native))
      "streamed source parts changed native grounding or synthesis projection"
  IO.println "PASS demanded source-part fold, full delimiter/Unicode/empty/overlap oracle, irrelevant suffix exclusion and whole required native projections"

/-- Timing the connected projection phase only. Per-run source bytes differ
to prevent repeated pure evaluation from becoming a shared-result benchmark.
Both controls are full earlier implementations, not a fabricated slow path. -/
def sourcePartDemandTiming (mode : String) : IO UInt32 := do
  let select ← match mode with
    | "list" => pure sourcePartsBeforeStreaming
    | "whole-stream" => pure (fun spans separator source =>
        (TextParts.foldSplitOn (Matcher.sourcePartStep spans separator) (0, []) source separator).2.reverse)
    | "demand" => pure Matcher.intersectingSourceParts
    | _ => throw (IO.userError "source part demand timing expects list, whole-stream or demand")
  let firstLine := "src/test.cc:42 requested exact evidence 😀\n"
  let spans : List LogicalText.ByteSpan := [{start := 0, stop := 5}]
  let mut samples : List Lean.Json := []
  for n in [:5] do
    let line := s!"unrelated tail {n} α😀\n"
    let text := firstLine ++ String.join (List.replicate 262144 line)
    let started ← IO.monoNanosNow
    let selected := select spans "\n" text
    check (selected == [firstLine.dropEnd 1 |>.copy]) "source demand timing changed exact evidence"
    let fingerprint := hash selected
    let elapsed := (← IO.monoNanosNow) - started
    samples := samples ++ [Lean.Json.mkObj [
      ("run", Lean.toJson n), ("input_bytes", Lean.toJson text.utf8ByteSize),
      ("selected_parts", Lean.toJson selected.length),
      ("fingerprint", Lean.toJson fingerprint.toNat), ("elapsed_ns", Lean.toJson elapsed)]]
  IO.println ((Lean.Json.mkObj [("kind", .str "source_part_demand_projection"),
    ("mode", .str mode), ("samples", Lean.toJson samples)]).compress)
  pure 0

def sourcePartsTiming (mode : String) : IO UInt32 := do
  let line := "src/test.cc:42 alpha beta gamma 😀\n"
  let text := String.join (List.replicate 262144 line)
  let spans : List LogicalText.ByteSpan := (List.range 8).map fun n =>
    {start := n * 32768 * line.utf8ByteSize, stop := n * 32768 * line.utf8ByteSize + 5}
  let select ← match mode with
    | "list" => pure sourcePartsBeforeStreaming
    | "stream" => pure Matcher.intersectingSourceParts
    | _ => throw (IO.userError "source parts timing mode must be list or stream")
  let mut samples : List Nat := []
  let mut signature : Option (Nat × UInt64) := none
  for _ in [:8] do
    let start ← IO.monoNanosNow
    let selected := select spans "\n" text
    let actual := (selected.length, hash selected)
    check (actual.1 == 8) "source-parts timing failed to project eight exact source lines"
    if let some prior := signature then check (actual == prior) "source-parts timing changed selected bytes"
    let elapsed := (← IO.monoNanosNow) - start
    signature := some actual
    samples := elapsed :: samples
  let some (parts, fingerprint) := signature | throw (IO.userError "source parts timing did not run")
  IO.println ((Lean.Json.mkObj [("kind", .str "source_part_projection"), ("mode", .str mode),
    ("input_bytes", Lean.toJson text.utf8ByteSize), ("source_parts", Lean.toJson (262145 : Nat)),
    ("selected_parts", Lean.toJson parts), ("fingerprint", Lean.toJson fingerprint.toNat),
    ("samples", Lean.toJson samples.reverse)]).compress)
  pure 0

def testRootReachTraversal : IO Unit := do
  let empty : Value := .atom ByteArray.empty
  let unicode := Value.text "共有 α 😀 ./src/test.cc"
  let observed := Value.applyList .occurrence [.semantic unicode, .exact empty]
  let shared := Value.applyList .occurrence [.semantic observed, .exact observed]
  let exactOnly := Value.applyList .occurrence [.semantic (Value.text "private"), .exact unicode]
  for width in [:12] do
    let refs := List.replicate width (.semantic, shared) ++
      [(.exact, exactOnly), (.semantic, unicode), (.exact, empty)]
    let root := Value.applyList .occurrence refs
    let actual := Persistence.Store.RootReach.compile root
    check (decide (actual = rootReachBeforeFold root))
      "streamed reach changed first-occurrence order or Semantic/Exact membership"
    check (root.foldNodes (fun seen node => node :: seen) ([] : List Value) = root.nodes.reverse)
      "direct structural traversal changed complete preorder"
    check (root.foldSemanticNodes (fun seen node => node :: seen) ([] : List Value) =
      root.semanticNodes.reverse)
      "direct semantic traversal crossed an Exact reference or changed order"
  IO.println "PASS direct save-time root traversal equals frozen compiler: duplicate subtrees, empty/Unicode Atoms, first occurrence, mixed roles and Exact-only descendants"

def rootReachTiming (mode : String) : IO UInt32 := do
  let compile ← match mode with
    | "fold" => pure Persistence.Store.RootReach.compile
    | "list" => pure rootReachBeforeFold
    | _ => throw (IO.userError "root reach timing expects fold or list")
  let mut shared := Value.text "original evidence"
  for _ in [:5] do
    shared := Value.applyList .occurrence [.semantic shared, .exact shared]
  let root := Value.applyList .all
    (.semantic (Value.text "parent") :: List.replicate 16384 (.semantic, shared))
  let structural := root.foldNodes (fun count _ => count + 1) (0 : Nat)
  let semantic := root.foldSemanticNodes (fun count _ => count + 1) (0 : Nat)
  let mut samples : List Lean.Json := []
  let mut signature : Option (Nat × UInt64) := none
  for run in [:8] do
    let started ← IO.monoNanosNow
    let rows := compile root
    let fingerprint := rows.foldl (fun digest row => mixHash digest
      (mixHash (hash row.1) (hash row.2))) (0 : UInt64)
    let current := (rows.length, fingerprint)
    if let some previous := signature then
      check (current == previous) "root reach changed between identical evaluations"
    signature := some current
    samples := samples ++ [Lean.Json.mkObj [
      ("run", Lean.toJson run), ("elapsed_ns", Lean.toJson ((← IO.monoNanosNow) - started))]]
  let some (rows, fingerprint) := signature | throw (IO.userError "root reach timing did not run")
  IO.println ((Lean.Json.mkObj [("kind", .str "root_reach_traversal"), ("mode", .str mode),
    ("structural_occurrences", Lean.toJson structural), ("semantic_occurrences", Lean.toJson semantic),
    ("unique_rows", Lean.toJson rows), ("fingerprint", Lean.toJson fingerprint.toNat),
    ("samples", Lean.toJson samples)]).compress)
  pure 0

def testStreamingNormalizer : IO Unit := do
  for text in ["", "Alpha_beta ./src/old.cc. ../src/new.cc...",
      "日本語 Ελληνικά STRASSE Straße İ é 👩‍💻\n\t",
      "./ ./... a/b.cc... a.b .. /tmp/root\\file", "\x00a\r\nb",
      String.intercalate "" (List.replicate 256 "path/子.cc.\nα β 😀 "),
      String.intercalate "" (List.replicate 4096 "a"),
      String.intercalate "" (List.replicate 4096 ".")] do
    let actual := LogicalText.logicalNormalizer text
    let expected := logicalNormalizerBeforeStreaming text
    check (decide (actual = expected))
      "UTF-8 iteration changed normalization or exact source positions"
    check (LogicalText.build LogicalText.logicalNormalizer text ==
      LogicalText.build logicalNormalizerBeforeStreaming text)
      "direct character iteration changed units or their original-byte spans"
  IO.println "PASS direct UTF-8 normalization equals frozen list scanner: Unicode, paths, exact spans, empty text, control characters and long compounds"

def normalizerTiming (mode : String) : IO UInt32 := do
  let normalize ← match mode with
    | "stream" => pure LogicalText.logicalNormalizer
    | "list" => pure logicalNormalizerBeforeStreaming
    | _ => throw (IO.userError "normalizer timing expects stream or list")
  let text := String.intercalate "" (List.replicate 65536 "Alpha_beta ./src/old.cc. 日本語.\n")
  let mut samples : List Lean.Json := []
  let mut signature : Option (Nat × UInt64) := none
  for run in [:8] do
    let started ← IO.monoNanosNow
    let pieces := normalize text
    let fingerprint := pieces.foldl (fun digest piece => mixHash digest
      (mixHash (hash piece.text) (hash piece.source))) (0 : UInt64)
    let current := (pieces.length, fingerprint)
    if let some previous := signature then
      check (current == previous) "normalization changed between identical evaluations"
    signature := some current
    samples := samples ++ [Lean.Json.mkObj [
      ("run", Lean.toJson run), ("elapsed_ns", Lean.toJson ((← IO.monoNanosNow) - started))]]
  let some (pieces, fingerprint) := signature | throw (IO.userError "normalization timing did not run")
  IO.println ((Lean.Json.mkObj [("kind", .str "utf8_normalization"), ("mode", .str mode),
    ("input_bytes", Lean.toJson text.utf8ByteSize), ("pieces", Lean.toJson pieces),
    ("fingerprint", Lean.toJson fingerprint.toNat), ("samples", Lean.toJson samples)]).compress)
  pure 0

module
public import Eggshell.IndexedHandoff
public import tests.ResourceGuard
import Eggshell.ContractAudit
@[expose] public section

namespace FrequencyBatchTests
open Lean Eggshell Eggshell.Storage Eggshell.DB Eggshell.Plugin

def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

def rejects (action : IO α) (reason : String) : IO Unit := do
  let error ← try let _ ← action; pure none catch error => pure (some error.toString)
  check (error.any (·.contains reason)) s!"expected {reason}, got {error}"

structure Saved where
  edge : OutcomeEdge
  owner : ObjectRef
  body : ObjectRef

/-- The same publication entry point used by native observations and turn
results creates both source data and its searchable statistics. -/
def save (authority : System.FilePath) (session work result : String) : IO Saved :=
  IndexedAuthority.withChat authority session fun db => do
    let edge := OutcomeEdge.make (.text work) (.text result) [] (by simp)
      (by simp [maxOutcomeObservations])
    let store := db.objects.store
    let relation ← GraphCodec.writeValue store (← IO.mkRef {}) edge.relation
    let work ← putBytes store work.toUTF8
    let body ← putBytes store result.toUTF8
    let owner ← IO.mkRef (none : Option ObjectRef)
    let _ ← IndexedObservation.saveDocument db ("batch:" ++ session)
      (fun _ => pure {source := ⟨session, authority.toString, none⟩, work, body, relation})
      (fun job => owner.set (some job.builder.owner))
    let some owner ← owner.get | throw (IO.userError "save did not index an owner")
    let _ ← AuthorityRoute.publish authority session db [owner] []
    let _ ← IndexedAuthority.recordHead authority session (← db.head)
    pure ⟨edge, owner, body⟩

/-- Handoff admission needs the native occurrence that records the operation
context.  Build this fixture through the production preparation and document
publication path instead of manufacturing a bare Outcome relation. -/
def saveTool (authority : System.FilePath) (session cwd : String)
    (tool : ToolEvent) : IO Saved :=
  IndexedAuthority.withChat authority session fun db => do
    let value := (compileOperationOutcomes (.text session) (.text "turn") tool cwd).2
    let some edge := OutcomeEdge.fromValue? value |
      throw (IO.userError "native tool fixture did not compile to an Outcome")
    let ownerRef ← IO.mkRef (none : Option ObjectRef)
    let bodyRef ← IO.mkRef (none : Option ObjectRef)
    let _ ← IndexedObservation.saveDocument db ("handoff-tool:" ++ session) (fun store => do
      let prepared ← IndexedObservation.prepare store session "turn" cwd tool
      let owner ← prepared.write store
      let some envelope ← NativeFrame.load store owner |
        throw (IO.userError "native tool fixture has no Outcome envelope")
      let some work ← NativeFrame.loadAtom store envelope.work |
        throw (IO.userError "native tool fixture has no Work Atom")
      let some body ← NativeFrame.loadAtom store envelope.outcome |
        throw (IO.userError "native tool fixture has no Outcome Atom")
      bodyRef.set (some body)
      pure {source := ⟨session, cwd, none⟩, work, body, relation := owner})
      (fun job => ownerRef.set (some job.builder.owner))
    let some owner ← ownerRef.get |
      throw (IO.userError "native tool fixture did not index an owner")
    let some body ← bodyRef.get |
      throw (IO.userError "native tool fixture did not retain its Outcome body")
    let _ ← AuthorityRoute.publish authority session db [owner] []
    let _ ← IndexedAuthority.recordHead authority session (← db.head)
    pure ⟨edge, owner, body⟩

def corpus (saved : List Saved) : Matcher.Corpus :=
  Matcher.Corpus.fromCandidates
    (saved.filterMap fun item => Matcher.Corpus.compileCandidate LogicalText.logicalNormalizer item.edge) []

def capture (authority : System.FilePath) : IO IndexedHandoff.Inventory := do
  IndexedHandoff.captureInventory [authority] (← IO.mkRef ({} : IndexedHandoff.Budget))

def reference (saved : List Saved) (inventory : IndexedHandoff.Inventory)
    (terms : List String) : IO Unit := do
  let before ← inventory.sources.mapM (fun reader => Segment.readManifest reader.directory)
  let opened ← IO.mkRef ([] : List System.FilePath)
  let budget ← IO.mkRef ({
    observe := fun ref => check (!saved.any (·.body == ref)) "frequency query opened an Outcome body"
    observeSource := fun path => opened.modify (· ++ [path])
  } : IndexedHandoff.Budget)
  let cache ← IndexedHandoff.FrequencyCache.create inventory.sources
  let full := corpus saved
  check (cache.population == full.population) "captured population differs from complete corpus"
  let counts ← IndexedHandoff.frequencies terms budget cache
  for term in terms do
    check (counts[term]? == some (full.frequencies.getD term 0))
      s!"batched frequency differs from complete corpus: {term}"
  check ((← opened.get) == inventory.sources.map (·.directory))
    "statistics opened a source more than once in one missing-term batch"
  let pattern := Matcher.compile LogicalText.logicalNormalizer (" ".intercalate terms)
  let weights ← IndexedHandoff.patternWeights budget cache pattern false
  check (weights == full.informationWeights pattern false) "batched weights changed full-Matcher ranking inputs"
  let reads := (← budget.get).reads
  let warmed ← IndexedHandoff.frequencies terms budget cache
  check ((← budget.get).reads == reads &&
      (← opened.get) == inventory.sources.map (·.directory) &&
      terms.all (fun term => warmed[term]? == counts[term]?))
    "cached positive/negative frequencies reopened a source"
  check (!(← cache.counts.get).contains "unrequesteddormant") "dormant request was maintained"
  IndexedHandoff.validateSources inventory budget
  let after ← inventory.sources.mapM (fun reader => Segment.readManifest reader.directory)
  check (before == after) "statistics query changed a source manifest"

def persistentRouteMemo (directory : System.FilePath) : IO Unit := do
  let authority := directory / "memo-authority"
  let _ ← IndexedAuthority.create authority
  let _ ← save authority "memo-first" "clocks timer" "first memo result"
  let _ ← save authority "memo-second" "clocks socket" "second memo result"
  let memo := directory / "frequency-memo"
  let beforeRace ← AuthorityRoute.capture [authority]
  let path ← IO.ofExcept (IndexedAuthority.chatPath authority "memo-first")
  let some chat := path.fileName | throw (IO.userError "memo chat path has no key")
  let some route := beforeRace.readers.find? (fun reader =>
      reader.shard == AuthorityRoute.shardForChat chat) |
    throw (IO.userError "memo route shard was not captured")
  let some routed ← IndexedHandoff.routeChatHead route chat (← IO.mkRef {}) |
    throw (IO.userError "memo chat route was not captured")
  IndexedAuthority.withChat authority "memo-first" fun db => do
    let marker ← db.objects.store.put (.data "route-search-state-race".toUTF8)
    let tx ← (DB.Transaction.begin (← db.snapshot)).tableSet "owners" "route-head-race" (some marker)
    let _ ← tx.commit
    pure ()
  rejects (IndexedHandoff.routedHeadReader authority route.authority chat routed
      (← IO.mkRef {}) false) "routed chat search state changed"
  let currentHead ← DB.ReadView.withOpen path fun view => pure view.head
  check (routed.head.identity == currentHead.identity && routed.head != currentHead)
    "route race fixture did not preserve identity while changing the source search state"
  let _ ← IndexedAuthority.withChat authority "memo-first" fun db => do
    AuthorityRoute.publish authority "memo-first" db []
  let synchronized ← AuthorityRoute.capture [authority]
  let some synchronizedRoute := synchronized.readers.find? (fun reader =>
      reader.shard == AuthorityRoute.shardForChat chat) |
    throw (IO.userError "synchronized memo route shard was not captured")
  let some synchronizedHead ← IndexedHandoff.routeChatHead synchronizedRoute chat (← IO.mkRef {}) |
    throw (IO.userError "synchronized memo chat route was not captured")
  IndexedAuthority.withChat authority "memo-first" fun db => do
    let tx ← (DB.Transaction.begin (← db.snapshot)).setCount "route-unrelated-race" 1
    let _ ← tx.commit
    pure ()
  let unrelatedReader ← IndexedHandoff.routedHeadReader authority synchronizedRoute.authority chat
    synchronizedHead (← IO.mkRef {}) false
  check (unrelatedReader.head.identity == synchronizedHead.head.identity &&
      unrelatedReader.head.generation > synchronizedHead.head.generation)
    "unrelated source commit was not accepted through unchanged search Merkle roots"
  let inventory ← AuthorityRoute.capture [authority]
  let terms := ["clocks", "persistnewtoken"]
  let first ← IndexedHandoff.FrequencyCache.createRouted inventory (some memo)
  let firstCounts ← IndexedHandoff.frequencies terms (← IO.mkRef {}) first
  check (firstCounts["clocks"]? == some 2 && firstCounts["persistnewtoken"]? == some 0)
    "first routed frequency memo calculation differs from the published corpus"
  let binding := IndexedHandoff.frequencyMemoBinding inventory.readers "clocks"
  let some saved ← FrequencyMemo.read memo binding |
    throw (IO.userError "first routed frequency calculation was not checkpointed")
  let forbidden := saved.cells.filterMap (·.reference)
  let secondBudget ← IO.mkRef ({
    observe := fun ref => do
      check (!forbidden.contains ref) "persistent frequency hit reopened a saved count object"
  } : IndexedHandoff.Budget)
  let second ← IndexedHandoff.FrequencyCache.createRouted inventory (some memo)
  let secondCounts ← IndexedHandoff.frequencies terms secondBudget second
  check (secondCounts["clocks"]? == some 2 && secondCounts["persistnewtoken"]? == some 0 &&
      (← secondBudget.get).reads < 100000)
    "persistent positive/negative frequency reuse changed an exact result or skipped row validation"
  let some route := inventory.readers.head? | throw (IO.userError "missing route memo fixture")
  DB.Database.withOpen route.directory fun db => do
    let tx ← (DB.Transaction.begin (← db.snapshot)).setCount "unrelated-frequency-memo-test" 1
    let _ ← tx.commit
    pure ()
  let changedHead ← AuthorityRoute.capture [authority]
  check (changedHead.readers.map (·.head) != inventory.readers.map (·.head))
    "unrelated route edit did not advance a route head"
  let unchanged ← IndexedHandoff.FrequencyCache.createRouted changedHead (some memo)
  let unchangedCounts ← IndexedHandoff.frequencies terms (← IO.mkRef {
    observe := fun ref => check (!forbidden.contains ref)
      "unrelated route edit invalidated an unchanged frequency row" }) unchanged
  check (unchangedCounts["clocks"]? == some 2 && unchangedCounts["persistnewtoken"]? == some 0)
    "row-dependent memo changed after an unrelated route edit"
  let _ ← save authority "memo-added" "persistnewtoken" "memo invalidation proof"
  let enlarged ← AuthorityRoute.capture [authority]
  let invalidated ← IndexedHandoff.FrequencyCache.createRouted enlarged (some memo)
  let current ← IndexedHandoff.frequencies terms (← IO.mkRef {}) invalidated
  check (current["clocks"]? == some 2 && current["persistnewtoken"]? == some 1 &&
      invalidated.population == first.population + 1)
    "new matching route did not invalidate the persisted absent frequency"
  IO.println "PASS persistent routed frequencies: complete-key checkpoint, no count-object reread, unrelated-head reuse and new-match invalidation"

def persistentHandoffMemo (directory : System.FilePath) : IO Unit := do
  let authority := directory / "handoff-authority"
  let _ ← IndexedAuthority.create authority
  let cwd := authority.toString
  let firstTool : ToolEvent := {
    name := "shell", useId := "handoff-first",
    input := (Json.mkObj [("command", .str "inspect clocks timer")]).compress,
    response := (Json.mkObj [("output", .str "first handoff result")]).compress }
  let secondTool : ToolEvent := {
    name := "shell", useId := "handoff-second",
    input := (Json.mkObj [("command", .str "inspect clocks socket")]).compress,
    response := (Json.mkObj [("output", .str "second handoff result")]).compress }
  let first ← saveTool authority "handoff-first" cwd firstTool
  let second ← saveTool authority "handoff-second" cwd secondTool
  let malformedDependencies : HandoffMemo.Dependencies := {
    surfaces := ["clocks"]
    postings := []
    frequencies := [{term := "clocks", count := 1}, {term := "clocks", count := 2}]
    sources := [] }
  check (!malformedDependencies.valid)
    "handoff memo accepted two values for one logical frequency key"
  let selection : Config.Selection := {
    label := "handoff-memo"
    semanticMatcher := none
    read := [{name := "handoff", path := authority}]
    write := none
    handoffChars := 8192
    localUnion := true }
  let memo := directory / "handoff-query-memo"
  let query := canonicalToolWork firstTool
  let original ← IndexedHandoff.automatic selection cwd query
    [] false none true [] (comparisons := {directory := memo})
  check original.isSome "persistent handoff fixture produced no result"
  let forbidden := [first.owner, first.body, second.owner, second.body]
  let reused ← IndexedHandoff.automatic selection cwd query
    [] false none true []
    (observe := fun reference =>
      check (!forbidden.contains reference) "persistent handoff hit rediscovered a candidate owner or body")
    (comparisons := {directory := memo})
  check (toJson reused == toJson original)
    "persistent handoff hit changed the fresh discovery result"
  let inventory ← AuthorityRoute.capture [authority]
  let some route := inventory.readers.head? | throw (IO.userError "missing handoff memo route")
  DB.Database.withOpen route.directory fun db => do
    let tx ← (DB.Transaction.begin (← db.snapshot)).setCount "unrelated-handoff-memo-test" 1
    let _ ← tx.commit
    pure ()
  let afterUnrelated ← IndexedHandoff.automatic selection cwd query
    [] false none true []
    (observe := fun reference =>
      check (!forbidden.contains reference) "unrelated route row invalidated the handoff memo")
    (comparisons := {directory := memo})
  check (toJson afterUnrelated == toJson original)
    "unrelated route row changed the persisted handoff"
  let addedTool : ToolEvent := {
    name := firstTool.name
    useId := "handoff-added"
    input := firstTool.input
    response := (Json.mkObj [("output", .str "new matching handoff result")]).compress }
  let added ← saveTool authority "handoff-added" cwd addedTool
  let opened ← IO.mkRef false
  let refreshed ← IndexedHandoff.automatic selection cwd query
    [] false none true []
    (observe := fun reference => if reference == added.owner then opened.set true else pure ())
    (comparisons := {directory := memo})
  check ((← opened.get) && refreshed.isSome)
    "new matching posting did not invalidate and recompute the handoff memo"
  IO.println "PASS persistent handoff: exact full-result reuse skips candidate discovery/saturation/extraction, unrelated route rows retain the result and a new match invalidates it"

def run (directory : System.FilePath) : IO Unit := do
  let authority := directory / "authority"
  let _ ← IndexedAuthority.create authority
  let first ← save authority "first" "clocks timer" "clocks cache"
  let second ← save authority "second" "clocks socket" "socket cache cache"
  let third ← save authority "third" "storage timer" "storage latency"
  let fourth ← save authority "fourth" "memory socket" "memory cache"
  let saved := [first, second, third, fourth]
  persistentRouteMemo directory
  persistentHandoffMemo directory
  let inventory ← capture authority
  let terms := ["clocks", "cache", "socket", "neverindexedtoken", "clocks"]
  reference saved inventory terms
  IO.println "PASS batched statistics: four native-published chats, four unique requested terms, four source opens instead of sixteen; full-Matcher counts/weights, no payload reads or source writes and zero-read positive/negative reuse"

  -- A failure after an earlier source supplied its row cannot expose a
  -- partial total as the complete corpus statistic on retry.
  let visits ← IO.mkRef 0
  let cache ← IndexedHandoff.FrequencyCache.create inventory.sources
  let failing ← IO.mkRef ({observeSource := fun _ => do
    visits.modify (· + 1)
    if (← visits.get) == 2 then throw (IO.userError "injected source failure")
  } : IndexedHandoff.Budget)
  rejects (IndexedHandoff.frequencies terms failing cache) "injected source failure"
  check ((← cache.counts.get).isEmpty) "failed batch leaked partial or absent frequency conclusions"
  let healthy ← IO.mkRef ({} : IndexedHandoff.Budget)
  let recovered ← IndexedHandoff.frequencies terms healthy cache
  check (terms.all fun term => recovered[term]? == some ((corpus saved).frequencies.getD term 0))
    "retry reused an incomplete frequency total"

  let lateMismatch := inventory.sources.reverse
  let some final := lateMismatch.head? | throw (IO.userError "missing source")
  let changed := inventory.sources.map fun source => if source.directory == final.directory then
    {source with head := {source.head with generation := source.head.generation + 1}} else source
  let wrong ← IndexedHandoff.FrequencyCache.create changed
  rejects (IndexedHandoff.frequencies terms healthy wrong) "source snapshot advanced"
  check ((← wrong.counts.get).isEmpty) "late generation mismatch leaked partial statistics"
  IO.println "PASS batched failure atomicity: second-source failure and last-source generation mismatch publish no counts; retry recomputes complete totals"

  -- A previously missing term and an unrelated new document both affect the
  -- current corpus. They are not hidden by warm old-request entries.
  let added ← save authority "fifth" "neverindexedtoken clock" "newlyindexed proof"
  rejects (IndexedHandoff.validateSources inventory (← IO.mkRef {})) "source generation changed"
  let enlarged ← capture authority
  reference (saved ++ [added]) enlarged terms
  let newer ← IndexedHandoff.FrequencyCache.create enlarged.sources
  let counts ← IndexedHandoff.frequencies ["neverindexedtoken"] (← IO.mkRef {}) newer
  check (newer.population == 5 && counts["neverindexedtoken"]? == some 1)
    "new match did not replace the former checked zero"

  IndexedAuthority.withChat authority "second" fun db => do
    let tx ← MemoryIndex.retract (Transaction.begin (← db.snapshot)) second.owner
    let _ ← tx.commit
    pure ()
  rejects (IndexedHandoff.validateSources enlarged (← IO.mkRef {})) "source generation changed"
  reference [first, third, fourth, added] (← capture authority) terms
  IO.println "PASS statistics invalidation: new matching chat changes negative frequency/population; retraction changes counts and weights exactly as complete recomputation"

end FrequencyBatchTests

def main : IO Unit := do
  Eggshell.TestResources.requireFixture 8192 64
  let directory ← IO.FS.realPath (← IO.FS.createTempDir)
  try FrequencyBatchTests.run directory
  finally IO.FS.removeDirAll directory

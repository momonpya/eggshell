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

@[expose] public section

open Eggshell Eggshell.Plugin Eggshell.TestOracle

def check (condition : Bool) (message : String) : IO Unit :=
  if condition then pure () else throw (IO.userError message)

/-- Wait for the independent writer only in deterministic state fixtures. -/
def runHookFixture (input : Lean.Json) : IO String := do
  -- The native entrypoint captures a terminal receipt before dispatch. Keep
  -- this direct-dispatch fixture on that same durable provenance boundary.
  captureTerminal input
  let output ← dispatchHook input
  if let some session := optionalString input "session_id" then
    let _ ← acknowledge session "direct"
    flushDeferred session ((← IO.monoMsNow) + 3000)
    flushIndexes session ((← IO.monoMsNow) + 3000)
  pure output

def accessMode (path : System.FilePath) : IO String := do
  let bsd ← IO.Process.output { cmd := "stat", args := #["-f", "%Lp", path.toString] }
  if bsd.exitCode == 0 then pure bsd.stdout.trimAscii.copy
  else
    let gnu ← IO.Process.output { cmd := "stat", args := #["-c", "%a", path.toString] }
    if gnu.exitCode == 0 then pure gnu.stdout.trimAscii.copy
    else throw (IO.userError s!"cannot inspect access mode for {path}")

def testRoot : System.FilePath := ".lake" / "eggshell-tests"
def testEgg : System.FilePath := testRoot / "work.egg"
def operationBoundaryEgg : System.FilePath := testRoot / "operation-boundary.egg"
def concurrentEgg : System.FilePath := testRoot / "concurrent.egg"
def unionEgg : System.FilePath := testRoot / "union.egg"
def semanticEgg : System.FilePath := testRoot / "semantic.egg"
def naturalLanguageEgg : System.FilePath := testRoot / "natural-language.egg"
def dagEgg : System.FilePath := testRoot / "dag.egg"
def transportEgg : System.FilePath := testRoot / "transport.egg"

def hookTestRoot : IO System.FilePath := do
  pure (((← IO.currentDir) / testRoot / "hook-e2e").normalize)

def prepareTestProject (root : System.FilePath) : IO Unit := do
  if ← root.pathExists then IO.FS.removeDirAll root
  IO.FS.createDirAll root
  IO.FS.writeFile (root / ".eggshell.toml") r#"default = "work"

[eggs]
project = "work.egg"

[profiles.work]
read = ["project"]
write = "project"
"#

def clean : IO Unit := do
  if ← testRoot.pathExists then IO.FS.removeDirAll testRoot
  IO.FS.createDirAll testRoot

def testProjectInit : IO Unit := do
  let root := testRoot / "project-init"
  if ← root.pathExists then IO.FS.removeDirAll root
  IO.FS.createDirAll root
  let message ← Install.initProject root
  check (message.contains ".eggshell.toml")
    "project initialization did not report its config"
  let config := root / ".eggshell.toml"
  let ignore := root / ".eggs" / ".gitignore"
  check ((← IO.FS.readFile config) = Install.projectConfig)
    "project initialization changed the canonical config"
  check ((← IO.FS.readFile ignore) = "*\n!.gitignore\n")
    "project authority is not ignored by default"
  let parsed ← Config.parseFile config
  let work ← IO.ofExcept (Config.resolve parsed "work")
  check (work.read.length = 1 && work.write.isSome)
    "initialized work profile is not a single writable authority"
  try
    let _ ← Install.initProject root
    throw (IO.userError "project initialization overwrote an existing config")
  catch error =>
    check (toString error |>.contains "already exists")
      "repeated project initialization failed for the wrong reason"
  IO.println "PASS project init creates one ignored local authority"

def testNativeWorkUnits : IO Unit := do
  let atomic : ToolEvent := {
    name := "Bash"
    useId := "compound"
    input := r#"{"command":"sed -n '1,20p' src/a.c; sed -n '30,40p' src/b.c && rg 'a;b' src"}"#
    response := r#"{"output":"observed bundle"}"#
  }
  check (canonicalToolWork atomic =
      "Bash\n" ++ atomic.input)
    "native invocation identity lost canonical JSON structure"
  let batched : ToolEvent := { atomic with
    useId := "line-batch"
    input := r#"{"command":"rg update_vsyscall kernel/time\nsed -n '1,80p' kernel/time/vsyscall.c"}"#
  }
  check (canonicalToolWork batched =
      "Bash\n" ++ batched.input)
    "one native invocation was split into adapter-invented Work"
  let firstRead : ToolEvent := { atomic with
    name := "read_file"
    input := "{\"path\":\"src/a.c\",\"offset\":0,\"limit\":20}"
  }
  let secondRead : ToolEvent := { atomic with
    name := "read_file"
    input := "{\"path\":\"src/a.c\",\"offset\":20,\"limit\":20}"
  }
  check (canonicalToolWork firstRead != canonicalToolWork secondRead)
    "native input numbers disappeared from Work identity"
  let reorderedRead : ToolEvent := { firstRead with
    input := "{\"limit\":20,\"offset\":0,\"path\":\"src/a.c\"}"
  }
  check (canonicalToolWork firstRead = canonicalToolWork reorderedRead)
    "object-key order changed canonical native Work identity"
  let query : ToolEvent := { atomic with input := "{\"query\":\"x\"}" }
  let path : ToolEvent := { atomic with input := "{\"path\":\"x\"}" }
  check (canonicalToolWork query != canonicalToolWork path)
    "JSON object keys disappeared from Work identity"
  check (canonicalJson "{\"result\":{\"value\":\"x\"}}" !=
      canonicalJson "{\"result\":[\"x\"]}")
    "JSON containers disappeared from native identity"
  check (canonicalJson "{\"message\":\"true\"}" !=
      canonicalJson "{\"message\":true}")
    "JSON value types disappeared from native identity"
  check (canonicalJson "{\"output\":\"permission denied\"}" !=
      canonicalJson "{\"error\":\"permission denied\"}")
    "native result keys disappeared from Outcome identity"
  let pending : PendingTurn := {
    sessionId := "segment-session"
    turnId := "segment-turn"
    cwd := "/repo"
    prompt := "inspect both sources"
    profile := "work"
    semanticMatcher := none
    read := []
    write := none
    handoffChars := 120000
    projection := .automatic
    tools := [batched]
  }
  let staged ← IO.ofExcept (stagedGraphValues pending)
  let outcomes := staged.filterMap OutcomeEdge.fromValue?
  let decompositions := staged.filterMap AllEdge.fromValue?
  match outcomes, decompositions with
  | [operation], [decomposition] =>
      check (decomposition.children.head? == some operation.work)
        "turn decomposition lost its observed native invocation"
  | _, _ => throw (IO.userError
      "one native invocation did not compile to one Work Outcome and one turn decomposition")
  IO.println "PASS one native invocation is exactly one observed Work"

def testPersistenceDag : IO Unit := do
  let payload := "DAG_PAYLOAD_7f93a_shared_once"
  let pending : PendingTurn := {
    sessionId := "dag-session"
    turnId := "dag-turn"
    cwd := "/repo"
    prompt := "observe two operations"
    profile := "work"
    semanticMatcher := none
    read := [dagEgg.toString]
    write := some dagEgg.toString
    handoffChars := 120000
    projection := .automatic
    tools := [{
      name := "shell"
      useId := "dag-one"
      input := "{\"command\":\"printf first\"}"
      response := "{\"output\":\"" ++ payload ++ "\"}"
    }, {
      name := "shell"
      useId := "dag-two"
      input := "{\"command\":\"printf second\"}"
      response := "{\"output\":\"" ++ payload ++ "\"}"
    }]
    finalMessage := some "both observations completed"
  }
  let _ ← Persistence.create dagEgg
  let _ ← promote pending dagEgg
  let graph ← Persistence.load dagEgg
  let snapshot ← DB.PageMap.pin dagEgg
  let some first := pending.tools.head? | throw (IO.userError "missing shared atom fixture")
  let shared := Value.text (canonicalJson first.response)
  let ids ← Persistence.Store.getIds snapshot.get ("hash:" ++ toString (hash shared))
  let exact ← ids.filterM fun id => (Persistence.Store.readNode snapshot snapshot.get id).map (· == shared)
  check (exact.length == 1) "the DB duplicated a shared structural node"
  let roundTrip ← IO.ofExcept (Persistence.decode (← IO.ofExcept (Persistence.encode graph)))
  check (roundTrip.authority == graph.authority &&
      roundTrip.revision == graph.revision && roundTrip.values == graph.values &&
      roundTrip.unions.length == graph.unions.length)
    ".egg DAG round-trip changed graph authority"
  IO.println "PASS page DB stores one structural node once and round-trips its graph"

def testPrivateStorage : IO Unit := do
  let eggDirectory := testRoot / "private-authority"
  let egg := eggDirectory / "work.egg"
  let _ ← Persistence.create egg
  check ((← accessMode eggDirectory) = "700")
    ".egg directory is not private"
  check ((← accessMode egg) = "700")
    ".egg authority is not private"
  IO.setAccessRights egg {
    user := { read := true, write := true, execution := true }
    group := { read := true }
    other := { read := true }
  }
  let _ ← Persistence.load egg
  check ((← accessMode egg) = "744")
    "reading an existing .egg changed its configured access mode"
  let stateDirectory := testRoot / "private-state"
  let state := stateDirectory / "state.json"
  let pending := stateDirectory / "pending.json"
  writeJson state ({ profile := "work" } : ThreadState)
  writeJson pending ({
    sessionId := "private-session"
    turnId := "private-turn"
    cwd := "/repo"
    prompt := "private prompt"
    profile := "work"
    semanticMatcher := none
    read := []
    write := none
    handoffChars := 120000
    projection := .automatic
  } : PendingTurn)
  check ((← accessMode stateDirectory) = "700")
    "Plugin state directory is not private"
  check ((← accessMode state) = "600" && (← accessMode pending) = "600")
    "Plugin state or pending turn is not private"
  IO.println "PASS .egg and staged Plugin state use private access modes"

def testAuthorityPathBoundaries : IO Unit := do
  let root := testRoot / "authority-boundaries"
  IO.FS.createDirAll root
  let missing := root / "missing-read.egg"
  let composite ← Persistence.loadComposite [missing]
  check (composite.values.isEmpty && !(← missing.pathExists))
    "reading a missing authority created it"
  let executable := root / "not-an-egg"
  IO.FS.writeFile executable "not an Eggshell graph"
  IO.setAccessRights executable {
    user := { read := true, write := true, execution := true }
    group := { read := true, execution := true }
    other := { read := true, execution := true }
  }
  let malformedRejected ← try
      let _ ← Persistence.load executable
      pure false
    catch _ => pure true
  check malformedRejected "malformed authority was accepted"
  check ((← accessMode executable) = "755")
    "a malformed file was chmodded before it decoded as an authority"
  let directory := root / "not-a-file"
  IO.FS.createDirAll directory
  IO.setAccessRights directory {
    user := { read := true, write := true, execution := true }
    group := { read := true, execution := true }
    other := { read := true, execution := true }
  }
  let directoryRejected ← try
      let _ ← Persistence.load directory
      pure false
    catch _ => pure true
  check directoryRejected "directory was accepted as an authority"
  check ((← accessMode directory) = "755")
    "a directory was chmodded while probing an authority"
  let linked := root / "linked.egg"
  let link ← IO.Process.output {
    cmd := "ln"
    args := #["-s", executable.toString, linked.toString]
  }
  check (link.exitCode == 0) "test could not create an authority symlink"
  let linkRejected ← try
      let _ ← Persistence.load linked
      pure false
    catch _ => pure true
  check linkRejected "symbolic-link authority was accepted"
  check ((← accessMode executable) = "755")
    "authority loading followed a symbolic link and changed its target"
  let outside := root / "outside"
  IO.FS.createDirAll outside
  let linkedDirectory := root / "linked-directory"
  let directoryLink ← IO.Process.output {
    cmd := "ln"
    args := #["-s", outside.toString, linkedDirectory.toString]
  }
  check (directoryLink.exitCode == 0)
    "test could not create a parent-directory symlink"
  let escaped := linkedDirectory / "escaped.egg"
  let escapeRejected ← try
      let _ ← Persistence.loadComposite [escaped]
      pure false
    catch _ => pure true
  check (escapeRejected && !(← (outside / "escaped.egg").pathExists))
    "authority loading escaped through a symbolic-link parent"
  IO.println "PASS authority reads never create, follow links, or harden invalid paths"

def onlyWork (tool : ToolEvent) : IO String :=
  pure (canonicalToolWork tool)

def seed : PendingTurn := {
  sessionId := "seed-session"
  turnId := "seed-turn"
  cwd := "/linux"
  prompt := "Trace pvclock into Linux wallclock interfaces"
  profile := "work"
  semanticMatcher := none
  read := [testEgg.toString]
  write := some testEgg.toString
  handoffChars := 120000
  projection := .automatic
  tools := [{
    name := "shell"
    useId := "tool-1"
    input := "{\"command\":\"rg update_vsyscall kernel/time\"}"
    response := "{\"output\":\"opaque-before-marker\\nobserved native bytes\\nopaque-after-marker\"}"
  }, {
    name := "shell"
    useId := "tool-2"
    input := "{\"command\":\"rg pvclock_clocksource_read arch/x86/kernel/pvclock.c\"}"
    response := "{\"output\":\"opaque-before-marker\\nobserved native bytes\\nopaque-after-marker\"}"
  }]
  finalMessage := some "pvclock reaches generic timekeeping and the vDSO"
}

def testLocalUnion : IO Unit := do
  check (!Matcher.Corpus.identifyingUnit "rg" &&
      !Matcher.Corpus.identifyingUnit "nl" &&
      Matcher.Corpus.identifyingUnit "x86" &&
      Matcher.Corpus.identifyingUnit "時計")
    "transport scaffolding became an independent identity anchor"
  let _ ← Persistence.create testEgg
  let promotion ← promote {seed with cwd := (← IO.currentDir).toString} testEgg
  check (promotion.promotion.outcomeRelations.length = 3)
    "turn compiler did not persist native invocation and parent Outcomes"
  let graph ← Persistence.load testEgg
  let workGraph := WorkGraph.fromValues graph.values
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer workGraph
  let candidateWorks := corpus.candidates.map (·.edge.work)
  check (candidateWorks.length == 3 && candidateWorks.contains (.text seed.prompt) &&
      seed.tools.all fun tool => candidateWorks.contains (.text (canonicalToolWork tool)))
    "the candidate universe hid an Outcome owner based on its All position"
  check (corpus.candidates.length == seed.tools.length + 1 &&
      workGraph.subworks.length == seed.tools.length + 1)
    "the unified Outcome corpus lost the structural All boundary"
  check (graph.revision = 1) "promotion did not advance the .egg revision"
  check (graph.values.length = 5)
    "turn compiler duplicated structural closure instead of storing relation roots"
  let nodes := graph.values.flatMap Value.nodes
  let some firstTool := seed.tools.head? |
    throw (IO.userError "seed lost its first native operation")
  check (nodes.contains (.text (canonicalToolWork firstTool)) &&
      nodes.contains (.text firstTool.useId) &&
      !nodes.contains (.text "{\"command\":\"rg update_vsyscall kernel/time\"}"))
    "native occurrence did not keep one semantic Work plus compact exact identity"
  let selection : Config.Selection := {
    label := "work"
    semanticMatcher := none
    read := [{ name := "work", path := testEgg }]
    write := some { name := "work", path := testEgg }
    handoffChars := 120000
  }
  let query := canonicalToolWork firstTool
  let some handoff ← automaticHandoff selection query [] true |
    throw (IO.userError "stored operation was not selected")
  check (handoff.completed > 0 &&
      handoff.blocksCurrent &&
      !handoff.coveredFragments.isEmpty &&
      handoff.text.contains "opaque-before-marker")
    "structural Outcome ownership did not replan a complete historical Operation"
  let retrievalOnly ← automaticHandoff selection query [] false
    (some "new observed native result") [] true false
  check (!retrievalOnly.any fun candidate =>
      candidate.localUnions != 0 || candidate.completed != 0 ||
        candidate.blocksCurrent)
    "retrieval-only control performed equality or work erasure"
  let hidden ← automaticHandoff { selection with handoffChars := 1 } query [] true
  check hidden.isNone
    "an Outcome hidden by the transport budget still erased current work"
  let repeated ← automaticHandoff selection query handoff.deliveredGraphs true
  check repeated.isNone
    "an unchanged Outcome subtree interrupted the same operation twice"
  let rewritten ← onlyWork {
    name := "shell"
    useId := "tool-rewritten"
    input := "{\"command\":\"rg -n update_vsyscall kernel/time\"}"
    response := ""
  }
  let repeatedRewrite ← automaticHandoff selection rewritten
    handoff.deliveredGraphs true
  check repeatedRewrite.isNone
    "a surface rewrite re-delivered the same prior fragment and Outcome owner"
  let repeatedContext ← automaticHandoff selection query handoff.deliveredGraphs false
  check repeatedContext.isNone
    "an already delivered Outcome subtree was retransmitted as context"
  let nativeHistory := promotion.promotion.outcomeRelations.map nativeHistoryKey
  let ownContext ← automaticHandoff selection query nativeHistory false
  check ownContext.isNone
    "a promoted Outcome already present in native history was echoed through a projection"
  let ownRewrite ← automaticHandoff selection rewritten nativeHistory false
  check ownRewrite.isNone
    "a reworded projection echoed an Outcome already present in native history"
  check (handoff.deliveredGraphs.all fun key =>
      key.startsWith "g:" || key.startsWith "d:")
    "delivery state did not distinguish graph transport from graph control"
  let compound : ToolEvent := {
    name := "shell"
    useId := "tool-3"
    input := "{\"command\":\"rg update_vsyscall ./kernel/time; inspect new tsc calibration\"}"
    response := ""
  }
  let partialHandoff ← automaticHandoff selection (canonicalToolWork compound) [] true
  check (!partialHandoff.any (fun item => item.blocksCurrent || item.completed > 0))
    "a textual fragment granted authority over a changed compound operation"
  let stagedTool : ToolEvent := {
    name := "shell"
    useId := "staged-tool"
    input := "{\"command\":\"rg stage_unique_only\"}"
    response := "{\"output\":\"stage_unique_only.c\"}"
  }
  let stagedPending : PendingTurn := {
    seed with
    sessionId := "active-session"
    turnId := "active-turn"
    tools := [stagedTool]
    finalMessage := none
  }
  let staged ← IO.ofExcept (stagedGraphValues stagedPending)
  let beforeStageProbe ← Persistence.load testEgg
  let some activeHandoff ← automaticHandoff selection
      (← onlyWork {
        stagedTool with
        useId := "proposed-tool"
        input := "{\"command\":\"rg stage_unique_only\"}"
        response := ""
      })
      [] true none staged |
    throw (IO.userError "current-turn graph control lost a staged Outcome")
  check (activeHandoff.blocksCurrent && activeHandoff.text = "" &&
      !activeHandoff.text.contains "GRAPH DELTA")
    "current-chat staged Outcome was retransmitted instead of only stopping duplicate Work"
  let some restoredStage ← automaticHandoff selection
      (← onlyWork {
        stagedTool with
        useId := "post-compaction-tool"
        input := "{\"command\":\"rg stage_unique_only\"}"
        response := ""
      }) [] true none staged false |
    throw (IO.userError "compaction did not restore a staged Outcome graph")
  check (restoredStage.text.contains (canonicalJson stagedTool.response) &&
      !restoredStage.text.contains "already visible earlier")
    "compaction restoration lost the staged Outcome graph"
  let afterStageProbe ← Persistence.load testEgg
  check (afterStageProbe.revision = beforeStageProbe.revision)
    "run-local staged Work mutated persistent .egg authority"
  IO.println "PASS exact native Work reuse, changed calls, delivery claims and staged Outcome recovery"

def testSemanticProviderTransport : IO Unit := do
  let _ ← Persistence.create semanticEgg
  let priorTool : ToolEvent := {
    name := "shell"
    useId := "semantic-tool"
    input := r#"{"command":"trace the vDSO clock_gettime realtime path"}"#
    response := r#"{"output":"時刻保持層から利用者APIへ接続した"}"#
  }
  let prior : PendingTurn := {
    seed with
    sessionId := "semantic-seed"
    turnId := "semantic-turn"
    prompt := "inspect the Linux realtime fast path"
    read := [semanticEgg.toString]
    write := some semanticEgg.toString
    tools := [priorTool]
    finalMessage := some "壁時計経路を確認した"
  }
  let _ ← promote prior semanticEgg
  let base : Config.Selection := {
    label := "semantic"
    semanticMatcher := none
    read := [{ name := "semantic", path := semanticEgg }]
    write := some { name := "semantic", path := semanticEgg }
    handoffChars := 120000
  }
  let current := "利用者空間から現在時刻を高速取得する仕組みを調査"
  let executable ← IO.appPath
  let persisted ← Persistence.load semanticEgg
  let indexed := SemanticMatcher.outcomeWorkItems persisted.values
  check (indexed.length == 2 && indexed.head?.map (·.text) =
      some (prior.prompt ++ "\n" ++ prior.finalMessage.getD "") &&
      indexed.any (·.text == canonicalToolWork priorTool ++ "\n" ++
        canonicalJson priorTool.response))
    "a completed parent must retain summary priority and searchable child evidence"
  let disjoint := "Comment obtenir rapidement l'heure courante depuis un logiciel applicatif"
  let indexedTerms := indexed.flatMap (SearchRank.terms ·.text)
  check ((SearchRank.terms disjoint).all (!indexedTerms.contains ·))
    "cross-language fixture accidentally shares indexed keyword terms"
  let surface ← automaticHandoff base disjoint [] false
  check surface.isNone
    "keyword-only search unexpectedly bridged disjoint source languages"
  let lexical ← automaticHandoff base current [] false
  check (lexical.any fun handoff => handoff.completed == 0 && handoff.localUnions == 0 &&
      !handoff.blocksCurrent && handoff.text.contains "時刻保持層から利用者APIへ接続した")
    "keywords in original Outcome text were hidden or promoted to completed Work"
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer
    (WorkGraph.fromValues persisted.values)
  let eligible := SemanticMatcher.eligibleCandidates corpus
  let childNominations := SemanticMatcher.nominations eligible { related := [1, 1, 9999] }
  check (childNominations.related.length == 1 &&
      childNominations.related.all fun relation => corpus.candidates.any fun candidate =>
        candidate.edge.relation == relation &&
          candidate.edge.work == .text (canonicalToolWork priorTool))
    "duplicate or invalid provider indexes changed evidence authority"
  let retrievalCommand := [executable.toString, "semantic-provider-fixture", "retrieval"]
  let _ ← SemanticMatcher.indexWorks retrievalCommand [SemanticMatcher.item (.text prior.prompt) prior.prompt]
  let retrieval ← automaticHandoff {
    base with semanticMatcher := some retrievalCommand
  } current [] false
  let some retrieval := retrieval |
    throw (IO.userError "configured provider nominated no prior Work")
  check (retrieval.localUnions = 0 && retrieval.completed = 0 &&
      retrieval.advisory > 0 && !retrieval.blocksCurrent &&
      retrieval.text.contains "壁時計経路を確認した" &&
      retrieval.text.contains "時刻保持層から利用者APIへ接続した" &&
      retrieval.text.contains "SUPPORT OUTCOME" &&
      !(retrieval.text.splitOn "END SELECTED WORK GRAPH" |>.headD "").contains (canonicalToolWork priorTool) &&
      retrieval.sourceCheckpoints.isEmpty && retrieval.coveredFragments.isEmpty)
    "semantic parent did not deliver child evidence separately from current Work demands"
  let childCommand := [executable.toString, "semantic-provider-fixture", "child"]
  let _ ← SemanticMatcher.indexWorks childCommand [SemanticMatcher.item (.text prior.prompt) prior.prompt]
  let some childRetrieval ← automaticHandoff {
      base with semanticMatcher := some childCommand
    } current [] false |
    throw (IO.userError "a completed parent's child evidence was not retrievable")
  check (childRetrieval.localUnions = 0 && childRetrieval.completed = 0 &&
      childRetrieval.advisory > 0 && !childRetrieval.blocksCurrent &&
      childRetrieval.text.contains "時刻保持層から利用者APIへ接続した" &&
      !childRetrieval.deliveredGraphs.any (·.startsWith "d:"))
    "retrieving child evidence incorrectly completed or blocked the current work"
  let some operation ← automaticHandoff base
      (canonicalToolWork { priorTool with useId := "semantic-proposal" })
      retrieval.deliveredGraphs true |
    throw (IO.userError "a demanded child Operation did not reconnect its Outcome")
  check (operation.completed > 0 && operation.blocksCurrent &&
      operation.text.contains "EGGSHELL GRAPH DELTA" &&
      !operation.text.contains "時刻保持層から利用者APIへ接続した" &&
      !operation.deliveredGraphs.any (·.startsWith "g:") &&
      operation.deliveredGraphs.any (·.startsWith "d:"))
    s!"a demanded child did not transport and control its own completed Outcome: completed={operation.completed} blocks={operation.blocksCurrent} delta={operation.text.contains "EGGSHELL GRAPH DELTA"} repeated-body={operation.text.contains "時刻保持層から利用者APIへ接続した"} new-graph={operation.deliveredGraphs.any (·.startsWith "g:")} checkpoint={operation.deliveredGraphs.any (·.startsWith "d:")} reason={operation.reason}"
  let repeated ← automaticHandoff base
      (canonicalToolWork { priorTool with useId := "semantic-retry" })
      (retrieval.deliveredGraphs ++ operation.deliveredGraphs) true
  check repeated.isNone
    "a directly demanded child Operation interrupted the same context epoch twice"
  IO.println "PASS semantic parent stays advisory until a child Operation is demanded"

def testNaturalLanguageSessionTransport : IO Unit := do
  let _ ← Persistence.create naturalLanguageEgg
  let priorPrompt :=
    "読書支援アプリの方針を決める。登録を必須にせず、行動追跡をせず、連続記録で利用者を急かさない。"
  let priorResult :=
    "方針はローカル優先、アカウント任意、行動分析なし、連続日数やランキングなしとする。"
  let executable ← IO.appPath
  let command := [executable.toString, "semantic-provider-fixture", "retrieval"]
  let prior : PendingTurn := {
    seed with
    sessionId := "natural-language-seed"
    turnId := "natural-language-turn"
    prompt := priorPrompt
    semanticMatcher := some command
    read := [naturalLanguageEgg.toString]
    write := some naturalLanguageEgg.toString
    tools := []
    finalMessage := none
  }
  withSession prior.sessionId fun files => do
    writeJson files.state ({ profile := "natural-language" } : ThreadState)
    writeJson files.pending prior
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "Stop"), ("session_id", prior.sessionId),
    ("turn_id", prior.turnId), ("last_assistant_message", priorResult)])
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "SessionEnd"), ("session_id", prior.sessionId)])
  let persisted ← Persistence.load naturalLanguageEgg
  let indexed := SemanticMatcher.outcomeWorkItems persisted.values
  check (indexed.length == 1 && indexed.head?.map (·.text) =
      some (priorPrompt ++ "\n" ++ priorResult))
    "a tool-free turn's conclusions were not searchable"
  let selection : Config.Selection := {
    label := "natural-language"
    semanticMatcher := some command
    read := [{ name := "natural-language", path := naturalLanguageEgg }]
    write := some { name := "natural-language", path := naturalLanguageEgg }
    handoffChars := 120000
  }
  let current :=
    "以前決めた読書支援アプリのプライバシー方針に沿ってオンボーディングを設計する。"
  let some first ← automaticHandoff selection current [] false |
    throw (IO.userError "an independent session received no prior natural-language turn")
  check (first.completed = 0 && first.advisory > 0 && !first.blocksCurrent &&
      first.text.contains priorPrompt &&
      first.text.contains priorResult)
    "natural-language input and outcome were not transported as advisory graph"
  check (first.text.contains evidenceGapGuidance &&
      first.text.contains "Check only a fact needed to answer the current request" &&
      first.text.contains "Missing graph content and unresolved prior Work do not create requirements" &&
      first.text.contains "mark the conclusion UNRESOLVED, and stop" &&
      first.text.contains "Failed or unavailable checks are not passing checks")
    "advisory handoff omitted honest evidence-exhaustion and resumption conditions"
  let repeated ← automaticHandoff selection current first.deliveredGraphs false
  check repeated.isNone
    "one session received the same natural-language graph twice before compaction"
  let some independent ← automaticHandoff selection current [] false |
    throw (IO.userError "a second independent session could not receive the shared graph")
  check (independent.text.contains priorPrompt && independent.text.contains priorResult)
    "independent-session delivery lost the prior input or outcome"
  IO.println "PASS tool-free Japanese turn crosses independent sessions once per context epoch"

def testGroundedOutcomeTransport : IO Unit := do
  let irrelevant := String.ofList (List.replicate 20000 'x')
  let relevant := "generic timekeeping vdso clock_gettime syscall."
  let result := irrelevant ++ "\n" ++ relevant ++ "\n" ++ irrelevant
  let tool : ToolEvent := {
    name := "Bash"
    useId := "projection-tool"
    input := r#"{"command":"generic timekeeping vdso clock_gettime syscall"}"#
    response := Lean.Json.mkObj [("output", .str result)] |>.compress
  }
  let prior : PendingTurn := {
    seed with
    sessionId := "projection-seed"
    turnId := "projection-turn"
    prompt := "inspect one native result"
    read := [transportEgg.toString]
    write := some transportEgg.toString
    tools := [tool]
    finalMessage := some "native result recorded"
  }
  let _ ← Persistence.create transportEgg
  let _ ← promote prior transportEgg
  let persisted ← Persistence.load transportEgg
  let encoded ← IO.ofExcept (Persistence.encode persisted)
  check (encoded.contains irrelevant)
    "the durable .egg owner lost unprojected Outcome source"
  let owner ← match (WorkGraph.fromValues persisted.values).outcomes.find?
      (fun edge => edge.work == .text (canonicalToolWork tool)) with
    | some edge => pure edge
    | none => throw (IO.userError "Outcome owner was not persisted")
  let selection : Config.Selection := {
    label := "projection"
    semanticMatcher := none
    read := [{ name := "transport", path := transportEgg }]
    write := some { name := "transport", path := transportEgg }
    handoffChars := 120000
  }
  let some handoff ← automaticHandoff selection
      (canonicalToolWork tool) [] true |
    throw (IO.userError "grounded parent graph was not selected")
  check (handoff.text.contains relevant && handoff.text.contains irrelevant &&
      handoff.text.contains (relationKey owner.relation))
    "complete Work identity did not transport its complete Outcome"
  let advisoryTool : ToolEvent := {
    tool with
    useId := "projection-advisory"
    input := r#"{"command":"generic timekeeping vdso"}"#
    response := ""
  }
  let some advisory ← automaticHandoff selection
      (canonicalToolWork advisoryTool) [] true |
    throw (IO.userError "grounded advisory fragment was not selected")
  check (advisory.blocksCurrent && advisory.completed > 0 &&
      advisory.text.contains relevant &&
      !advisory.text.contains irrelevant &&
      advisory.text.contains "GROUNDED OUTCOME" &&
      advisory.text.contains (relationKey owner.relation))
    "a relevant fragment did not transport its provenance-bearing projection"
  IO.println "PASS matched fragments transport grounded Outcome projections"

def testOperationBoundaryLookup : IO Unit := do
  let _ ← Persistence.create operationBoundaryEgg
  let prior : PendingTurn := {
    seed with
    sessionId := "boundary-seed"
    turnId := "boundary-turn"
    read := [operationBoundaryEgg.toString]
    write := some operationBoundaryEgg.toString
    tools := [{
      name := "Bash"
      useId := "prior-read"
      input := r#"{"command":"sed -n '1,180p' arch/x86/kernel/kvm.c; rg clocksource_select kernel/time"}"#
      response := r#"{"output":"arch/x86/kernel/kvm.c lines 1-180 contain kvm_guest_init and kvmclock_init\nkernel/time contains clocksource_select"}"#
    }]
  }
  let _ ← promote prior operationBoundaryEgg
  let persisted ← Persistence.load operationBoundaryEgg
  check ((WorkGraph.fromValues persisted.values).outcomes.length = 2)
    "one observed native invocation did not become one persistent Work outcome"
  let selection : Config.Selection := {
    label := "work"
    semanticMatcher := none
    read := [{ name := "work", path := operationBoundaryEgg }]
    write := some { name := "work", path := operationBoundaryEgg }
    handoffChars := 120000
  }
  let proposed : ToolEvent := {
    name := "Bash"
    useId := "proposed-read"
    input := r#"{"command":"sed -n '840,1030p' arch/x86/kernel/kvm.c; sed -n '1,180p' arch/x86/include/asm/kvm_para.h; sed -n '1,180p' arch/x86/include/asm/hypervisor.h"}"#
    response := ""
  }
  let some handoff ← automaticHandoff selection
      (canonicalToolWork proposed) [] true |
    throw (IO.userError "a related prior observation was not delivered as advice")
  check (!handoff.blocksCurrent && handoff.completed = 0 &&
      handoff.advisory > 0 &&
      handoff.text.contains "OUTCOME")
    "a new advisory Local Union did not remain visible without erasing Work"
  let retry ← automaticHandoff selection (canonicalToolWork proposed)
    handoff.deliveredGraphs true
  check retry.isNone
    "the same advisory Outcome subtree was delivered more than once"
  let connectedPartial : ToolEvent := {
    name := "Bash"
    useId := "connected-partial"
    input := r#"{"command":"rg -n clocksource_select kernel/time; inspect new acpi_pm work"}"#
    response := ""
  }
  let some partialAdvice ← automaticHandoff selection
      (canonicalToolWork connectedPartial) [] true |
    throw (IO.userError "a distinctively anchored prior fragment was not delivered")
  check (partialAdvice.completed > 0 && partialAdvice.advisory = 0 &&
      partialAdvice.blocksCurrent && !partialAdvice.coveredFragments.isEmpty)
    "a complete grounded native clause did not erase only its matching Work"
  let repeatedPartial ← automaticHandoff selection
    (canonicalToolWork connectedPartial) partialAdvice.deliveredGraphs true
  check repeatedPartial.isNone
    "one advisory Outcome owner was delivered twice in one context epoch"
  let equivalent : ToolEvent := {
    name := "Bash"
    useId := "equivalent-read"
    input := r#"{"command":"rg clocksource_select ./kernel/time; sed -n '1,180p' ./arch/x86/kernel/kvm.c"}"#
    response := ""
  }
  let equivalentHandoff ← automaticHandoff selection
    (canonicalToolWork equivalent) [] true
  check (equivalentHandoff.any (·.blocksCurrent))
    "equivalent native invocation spelling did not reuse the prior Outcome"
  let differentRange ← onlyWork {
    name := "Bash"
    useId := "different-range"
    input := r#"{"command":"sed -n '181,260p' arch/x86/kernel/kvm.c"}"#
    response := ""
  }
  /-
  A different grounded result projection from the same durable owner is new
  graph progress. Advisory evidence is transported once but cannot checkpoint
  native Work.
  -/
  let some rangeAdvice ← automaticHandoff selection differentRange
    partialAdvice.deliveredGraphs true
    | throw (IO.userError "new grounded evidence from one owner was suppressed")
  check (!rangeAdvice.blocksCurrent &&
      rangeAdvice.text.contains "GROUNDED OUTCOME")
    "a new advisory Outcome projection was not transported without erasing Work"
  let repeatedRange ← automaticHandoff selection differentRange
    (partialAdvice.deliveredGraphs ++ rangeAdvice.deliveredGraphs) true
  check repeatedRange.isNone
    "the same grounded Outcome projection was transported twice"
  let sequencedClause ← onlyWork {
    name := "Bash"
    useId := "sequence-clause"
    input := r#"{"command":"kernel/time clocksource_select rg"}"#
    response := ""
  }
  let sequenceHandoff ← automaticHandoff selection sequencedClause [] false
    (some "new observed native result")
  check (sequenceHandoff.any (fun handoff =>
      !handoff.blocksCurrent && handoff.completed > 0 &&
        handoff.localUnions > 0 && handoff.text.contains "OUTCOME"))
    "an orderless equivalent Work failed to saturate without controlling a completed call"
  IO.println "PASS run-local fragments reuse one persistent native Work"

def testRetainedContextExtension : IO Unit := do
  let makeOwner := fun work result =>
    OutcomeEdge.make (.text work) (.text result) [] (by simp) (by decide)
  let nearby := makeOwner "background work" "nearby explanation"
  let chosen := makeOwner "current relevant work" "current interpretation"
  let observation := makeOwner "read actual data" "original observation"
  let sourceEdge ← if distinct : chosen.work ∉ [observation.work] then
      pure (AllEdge.make chosen.work [observation.work] (by simp) distinct)
    else throw (IO.userError "primary interpretation fixture has equal parent and child")
  let nominated := [observation.relation, chosen.relation]
  let some primary := primaryInterpretation [nearby, observation, chosen] nominated [sourceEdge] |
    throw (IO.userError "meaning-nominated primary explanation was lost")
  check (primary.val.relation == chosen.relation)
    "a neighboring explanation or a tool observation replaced the nominated primary"
  check ((primaryInterpretation [nearby] nominated []).isNone &&
      (primaryInterpretation [chosen] [] []).isNone)
    "context refinement promoted an explanation outside current meaning nominations"
  -- The diagnosed failure was a missing middle/end of a saved prose
  -- explanation. Enrich it without evicting another raw tool observation.
  let prosePrefix := "Prerequisite λ.\n"
  let fact := "Current fact 日本語.\n"
  let prose := prosePrefix ++ fact ++ "Conclusion and bounded rollout."
  let proseBase : ContextDelivery := {
    owner := "saved-prose", outcome := "original-result", sourceChars := prose.length
    cues := [(prosePrefix.length, prosePrefix.length + fact.length)]
    leading := "Original observation\n", trailing := "\nEnd observation"
    envelopeKey := "envelope", sourceNoticeKey := "checked-source"
    sourceNotice := "Dependencies unchanged\n"
    fragments := [{first := prosePrefix.length, original := fact}] }
  let complete : ContextDelivery := {proseBase with
    cues := [(0, prose.length), (prosePrefix.length, prosePrefix.length + fact.length)]
    fragments := [{first := 0, original := prose}] }
  check (complete.cueCoverage == prose.length &&
      (checkedContextExtension proseBase complete).isSome)
    "prose refinement lost the exact original middle or counted overlapping cue coverage twice"
  let missing : ContextDelivery := {complete with
    fragments := [{first := 0, original := prosePrefix ++ "Replacement fact.\n" ++ "Conclusion and bounded rollout."}] }
  check ((checkedContextExtension proseBase missing).isNone &&
      (checkedContextExtension proseBase {complete with owner := "other"}).isNone &&
      (checkedContextExtension proseBase {complete with sourceNotice := "Historical"}).isNone &&
      (checkedContextExtension proseBase {complete with fragments := [{first := 0, original := prose, decoded := true}]}).isNone)
    "a same-name altered observation, owner, freshness frame or encoding replaced immutable evidence"
  -- A transport edge and a vector window can describe the same stored bytes
  -- through different presentations, even across an escaped newline.
  let raw : DeliveryFragment := {first := 3, original := "\\n"}
  let decoded : DeliveryFragment := {first := 0, original := "abc\\ndef", decoded := true}
  let viewOf := fun fragment => {proseBase with sourceChars := 8, fragments := [fragment]}
  let containsViews := fun (result : Option ContextDelivery) => result.any fun context =>
    context.fragments.any (fun f => f.first == 0 && f.decoded && f.original == decoded.original) &&
    context.fragments.any (fun f => f.first == 3 && !f.decoded && f.original == raw.original)
  check (containsViews ((SharedRangeAdapter.joinSourceViews (viewOf raw) (viewOf decoded)).map Subtype.val) &&
      containsViews ((SharedRangeAdapter.joinSourceViews (viewOf decoded) (viewOf raw)).map Subtype.val))
    "overlapping presentations dropped selected original evidence"
  check ((SharedRangeAdapter.joinSourceViews (viewOf {raw with original := "xx"}) (viewOf decoded)).isNone &&
      (SharedRangeAdapter.joinSourceViews (viewOf raw) {(viewOf decoded) with outcome := "other"}).isNone)
    "mixed-presentation join accepted contradictory source bytes or a different outcome"
  let band := fun (a b : Nat) (d : Bool) => (⟨a,b,none,d,true,[]⟩ : FragmentRun)
  let source := "abc雪def"
  let index := IndexedCharacters.make source
  let propose := fun (prior : List DeliveryInterval) => InteriorEvidence.between index false prior 0
    (band 0 3 false) (band 4 7 false)
  let some o := propose [] | throw (IO.userError "missing bracketed Unicode excerpt")
  check (o.fragment.first == 3 && o.fragment.original == "雪" &&
      (propose [⟨3,4,by decide⟩]).isNone &&
      (InteriorEvidence.between index false [] 0 (band 0 2 false) (band 5 7 false)).isNone &&
      (InteriorEvidence.between index false [] 0 (band 0 3 true) (band 4 7 true)).isNone &&
      (InteriorEvidence.between index false [] 0 (band 0 3 false) (band 4 7 true)).isNone)
    "interior evidence lost Unicode, resent a receipt, or joined unsupported or differently encoded ranges"
  let chosen := InteriorEvidence.select #[o] 10 10
  let left : DeliveryFragment := {first := 0,original := "abc"}
  let right : DeliveryFragment := {first := 4,original := "def"}
  let alternate := {left with decoded := true}
  let stitched := InteriorEvidence.insertSelected chosen 0 [alternate,left,right,left,right]
  check (stitched.map (·.original) == ["abc","abc","雪","def","abc","def"] &&
      (InteriorEvidence.insertSelected chosen 1 [left,right]).length == 2)
    "a repeated endpoint or a different packet owner acquired another interval's receipt"
  let expensive := {o with chars := 1,bytes := 3}
  check ((InteriorEvidence.select #[expensive] 1 2).isEmpty &&
      (InteriorEvidence.select #[expensive] 0 3).isEmpty &&
      (InteriorEvidence.select #[expensive] 1 3).size == 1)
    "interior evidence failed the independent character or byte ceiling"
  let encodedRow : DeliveryFragment := {first := 100,original := "雪\\nnext\\nend",decoded := true}
  let offer := {o with fragment := encodedRow}
  check ((offer.prefixWithin 2 4).any (fun p =>
      p.val.fragment.original == "雪\\n" && p.val.fragment.presentation.1 == "雪\n") &&
      (offer.prefixWithin 2 3).isNone && (offer.prefixWithin 1 4).isNone)
    "partial bridge cut a source record, changed its JSON spelling, or exceeded its byte limit"
  let joined := {proseBase with
    compactCaptions := true, joinAdjacent := true, sourceChars := 7
    fragments := [{first := 0,original := "abc"},o.fragment,{first := 4,original := "def"}]}
  check (joined.render.contains "CHARS [0,7)\nabc雪def" &&
      joined.keys == ({joined with joinAdjacent := false} : ContextDelivery).keys)
    "joining captions changed the source or the individual interval receipts"
  let escaped := IndexedCharacters.make "aa\\qbb"
  check ((InteriorEvidence.between escaped true [] 0 (band 0 2 true) (band 4 6 true)).isNone &&
      (InteriorEvidence.between index false [] 0 (band 0 3 false)
        {(band 4 7 false) with path := some []}).isNone)
    "interior evidence crossed a broken escape or a JSON field boundary"
  let proseSlice := fun context : ContextDelivery => ({
    keys := context.keys, text := context.render, context := some context
    members := [], visibleKeys := [] } : TransportSlice)
  let plans : Array SharedRangeAdapter.UnitPlan :=
    #[{family := 0, slice := proseSlice (viewOf raw), ranges := [(3,5)]},
      {family := 0, slice := proseSlice (viewOf decoded), ranges := [(0,8)]}]
  check ((SharedRangeAdapter.materialize plans [0,1]).any fun slices =>
      slices.any fun slice => containsViews slice.context)
    "selected raw and decoded views cancelled the whole packet"
  let rawBefore : TransportSlice := {
    keys := ["first-tool"], text := "Observed tool result before"
    members := [], visibleKeys := []}
  let rawAfter : TransportSlice := {
    keys := ["last-tool"], text := "Observed tool result after"
    members := [], visibleKeys := []}
  let originalPacket := [rawBefore, proseSlice proseBase, rawAfter]
  let originalCost := fun items : List TransportSlice =>
    (20 + (items.map (·.text.length)).sum, 20 + (items.map (·.text.utf8ByteSize)).sum)
  let admitted? : Option {items : List TransportSlice //
      (originalCost items).1 ≤ 2048 ∧ (originalCost items).2 ≤ 4096} := if fits : (originalCost originalPacket).1 ≤ 2048 ∧
      (originalCost originalPacket).2 ≤ 4096 then some ⟨originalPacket, fits⟩ else none
  let some admitted := admitted? |
    throw (IO.userError "prose refinement fixture exceeds its original packet budget")
  let refinedPacket := extendPacketContext 2048 4096 originalCost admitted proseBase.owner
    [proseSlice missing, proseSlice complete]
  check (refinedPacket.val.length == 3 &&
      refinedPacket.val[0]?.map (·.text) == some rawBefore.text &&
      refinedPacket.val[2]?.map (·.text) == some rawAfter.text &&
      (refinedPacket.val[1]?.bind (·.context)).any (fun context =>
        context.cueCoverage == prose.length &&
        context.fragments.any (fun f => f.first == prosePrefix.length && f.original == fact) &&
        context.fragments.any (fun f => f.first == 0 && f.original == prosePrefix) &&
        context.fragments.any (fun f => f.original == "Conclusion and bounded rollout.")) &&
      refinedPacket.val.map (·.visibleKeys) == originalPacket.map (·.visibleKeys))
    "middle/end restoration evicted raw tool observations or altered native completion authority"
  let duplicate : ContextDelivery := {proseBase with cues := proseBase.cues ++ proseBase.cues}
  let duplicatePacket := extendPacketContext 2048 4096 originalCost admitted proseBase.owner [proseSlice duplicate]
  check (duplicatePacket.val.map (·.text) == originalPacket.map (·.text))
    "duplicate meaning nominations created additional packet demand"
  let compactPacket := originalPacket.map (·.compactContext)
  let compact? : Option {items : List TransportSlice //
      (originalCost items).1 ≤ 2048 ∧ (originalCost items).2 ≤ 4096} :=
    if fits : (originalCost compactPacket).1 ≤ 2048 ∧ (originalCost compactPacket).2 ≤ 4096 then
      some ⟨compactPacket, fits⟩ else none
  let some compact := compact? |
    throw (IO.userError "compact caption fixture exceeded the original allowance")
  let noGain := preferContextGain 2048 4096 originalCost proseBase.owner admitted compact
  check (noGain.val.map (·.text) == originalPacket.map (·.text) &&
      !(noGain.val[1]?.bind (·.context)).any (·.compactCaptions))
    "a formatting-only proposal changed a packet with no additional meaning coverage"
  let gained := preferContextGain 2048 4096 originalCost proseBase.owner admitted refinedPacket
  check (gained.val.map (·.text) == refinedPacket.val.map (·.text))
    "a verified original-context gain was discarded"
  let scattered : ContextDelivery := {proseBase with
    cues := [(0, 4)] ++ proseBase.cues
    fragments := {first := 0, original := "Prer"} :: proseBase.fragments}
  let scatteredPacket := extendPacketContext 2048 4096 originalCost admitted proseBase.owner [proseSlice scattered]
  check (complete.coherentSpan && proseBase.coherentSpan && !scattered.coherentSpan &&
      packetContextCoverage proseBase.owner admitted.val < packetContextCoverage proseBase.owner scatteredPacket.val)
    "an interior gap was hidden by cue coverage or required the whole source instead of its selected span"
  let incomplete := preferContextGain 2048 4096 originalCost proseBase.owner admitted scatteredPacket
  check (incomplete.val.map (·.text) == originalPacket.map (·.text))
    "scattered extra facts changed the original packet before an explanatory span was complete"
  let some compactSlice := compactPacket[1]? |
    throw (IO.userError "original context disappeared from compact proposal")
  let compactPart : DeliveryPart := {
    keys := compactSlice.keys, text := compactSlice.text
    context := compactSlice.context }
  check ((compactPart.remaining []).any (fun part => part.text == compactPart.text) &&
      (compactPart.remaining compactPart.keys).isNone)
    "receipt reconciliation lost selected caption presentation or resent accepted original data"
  -- A proposal's body estimate is insufficient when relation framing changes.
  -- The exact complete packet cost must still reject that proposal.
  let framedCost := fun items : List TransportSlice =>
    let extra := if items.any (fun item => item.context.any (·.cues.length > 1)) then 10000 else 0
    let body := originalCost items
    (body.1 + extra, body.2 + extra)
  let framed? : Option {items : List TransportSlice //
      (framedCost items).1 ≤ 2048 ∧ (framedCost items).2 ≤ 4096} := if fits : (framedCost originalPacket).1 ≤ 2048 ∧
      (framedCost originalPacket).2 ≤ 4096 then some ⟨originalPacket, fits⟩ else none
  let some framed := framed? |
    throw (IO.userError "framed refinement fixture exceeds its original packet budget")
  let rejected := extendPacketContext 2048 4096 framedCost framed proseBase.owner [proseSlice complete]
  check (rejected.val.map (·.text) == originalPacket.map (·.text))
    "body-only admission bypassed the final exact topology/UTF-8 cost certificate"

def testFlexibleContextAllocation : IO Unit := do
  testRetainedContextExtension
  -- The hook client has already reserved RPC/teardown time. Its remaining
  -- deadline must not be shortened by a second 20/26-second local ceiling.
  let now ← IO.monoMsNow
  let supplied := now + 27700
  let actual ← hookDeadline (Lean.Json.mkObj [("_eggshell_deadline", Lean.toJson supplied)])
  check (actual == supplied) "search shortened the native hook's remaining deadline"
  let short ← hookDeadline (Lean.Json.mkObj [("_eggshell_deadline", Lean.toJson (now + 800))])
  check (short == now + 800) "search extended a shorter upstream deadline"
  let source := String.ofList ((List.range 16000).map fun i => Char.ofNat (97 + i % 26))
  let work := String.ofList (List.replicate 233 'w')
  let owner := OutcomeEdge.make (.text work) (.text source) [] (by simp) (by simp)
  -- Independent coordinate oracle: serialize complete prefixes, rather than
  -- adding the cached character widths used by the production layout.
  let scalar := String.ofList ((List.range 32).map Char.ofNat) ++ "plain\\\"\n日本語🐣"
  let encodedScalar := (Lean.Json.str scalar).compress
  let some decodedScalar := decodedToolText? encodedScalar |
    throw (IO.userError "canonical scalar fixture did not decode")
  let layout := DecodedLayout.make decodedScalar
  let characters := scalar.toList
  let oracle := characters.zipIdx.map fun (_, index) =>
    let first := (Lean.Json.str (String.ofList (characters.take index))).compress.length - 1
    let last := (Lean.Json.str (String.ofList (characters.take (index + 1)))).compress.length - 1
    (index, first, last)
  for first in [:encodedScalar.length] do
    for width in [1, 2, 3, 7, 19, 31, 128] do
      let last := min encodedScalar.length (first + width)
      if valid : first < last ∧ last ≤ encodedScalar.length ∧ last - first ≤ 2048 then
        let requested : EvidenceRange encodedScalar := ⟨first, last, valid.1, valid.2.1, valid.2.2⟩
        let contained := oracle.filter fun (_, start, stop) => first ≤ start && stop ≤ last
        let expected := do
          let (start, rawStart, _) ← contained.head?
          let (stop, _, rawStop) ← contained.getLast?
          some (start, stop + 1, rawStart, rawStop)
        let observed := (decodedEvidenceUsing? layout requested).map fun view =>
          (view.content.start, view.content.stop, view.original.start, view.original.stop)
        check (observed == expected)
          "prepared scalar layout lost an encoded character, changed an occurrence, or admitted a partial escape"
  -- The real scattered-window pattern which formerly spent two wide ranges
  -- in the middle/end and omitted the first input-type evidence.
  let windows := [36, 21, 35, 37, 43, 1, 6, 40, 10, 32, 39, 5, 11, 27, 25, 2]
  let offered := contextRanges source (work.length + 1) windows 4096
  let selected := offered.foldl (fun selected range =>
    selected.offer owner [] (.original range))
    (ContextSelection.empty : ContextSelection source 4096)
  check (selected.views.length > 3 && selected.used ≤ 4096 &&
      selected.used == (selected.views.map fun v => v.range.stop - v.range.start).sum)
    "flexible allocation retained the obsolete range-count cap or exceeded the source budget"
  for point in [506, 920, 13846] do
    check (selected.views.any fun view => decide (view.range.covers point))
      "scattered context allocation omitted a high-priority independent source clue"
  let groups := meaningContextGroups source (work.length + 1) windows
  check (groups.map (·.priority) == (groups.map (·.priority)).mergeSort (· ≤ ·))
    "coalescing changed the best numerical meaning priority"
  for indices in [windows, windows.reverse, List.range 32, [1, 1, 2, 3], [0, 8, 9, 25, 26]] do
    let cues := indices.zipIdx.filterMap fun (index, rank) =>
      meaningContext? source (work.length + 1) index rank
    let groups := meaningContextGroups source (work.length + 1) indices
    let segments := groups.flatMap (·.span.ranges)
    -- Independent pointwise oracle for the whole source, including gaps,
    -- boundary adjacency, unsorted/duplicate nominations and >2048 clusters.
    for point in [:source.length + 1] do
      check ((cues.any fun cue => decide (cue.span.covers point)) ==
          (segments.any fun range => decide (range.covers point)))
        "source coalescing/splitting invented a gap or lost a nominated source position"
    for left in segments do
      check (left.text.length ≤ 2048 && left.text.toList ==
          (source.toList.drop left.start).take (left.stop - left.start))
        "a segmented context is not exact bounded original data"
      for right in segments do
        if left.start != right.start then
          check (left.stop ≤ right.start || right.stop ≤ left.start)
            "coalesced segments duplicate original source bytes"
  let dense := meaningContextGroups source (work.length + 1) (List.range 32)
  check (dense.length == 1 && (dense.flatMap (·.span.ranges)).length > 3)
    "a dense interval was truncated instead of split at transport boundaries"
  -- The transport segment size is not an owner/cue allowance. A single
  -- related source can use its actual available share, including >6144 chars.
  let expanded := contextRanges source (work.length + 1) [18] 8192
  check ((expanded.map fun range => range.stop - range.start).sum == 8192 &&
      expanded.length ≥ 4 && expanded.head?.any (fun range => decide (range.covers 6934)) &&
      expanded.any (fun range => decide (range.covers 3900)))
    "an isolated meaning cue still has a fixed 2048/6144-character context cap"
  -- Independent pointwise oracle for overlapping expansions. Increasing the
  -- allowance must not revert colliding cues to their original narrow spans.
  let overlapping := [8, 11]
  let overlapGroups := meaningContextGroups source (work.length + 1) overlapping
  let overlapRanges := contextRanges source (work.length + 1) overlapping 8000
  for point in [:source.length + 1] do
    let expected := overlapGroups.any fun group =>
      decide ((group.span.widen (8000 / overlapGroups.length)).covers point)
    check ((overlapRanges.any fun range => decide (range.covers point)) == expected)
      "overlapping context growth shrank a meaning cue, lost original bytes or invented unrelated gaps"
  for allowance in [512, 1024, 2048, 8000, 16000] do
    let central := coreContextRanges source (work.length + 1) overlapping
    check (((contextRanges source (work.length + 1) overlapping allowance).take central.length).map
      (fun range => (range.start, range.stop)) == central.map (fun range => (range.start, range.stop)))
      "increasing context allocation displaced the original ranked cues behind peripheral data"
  check (overlapRanges.any (fun range => decide (range.covers 1500)) &&
      (overlapRanges.map fun range => range.stop - range.start).sum < 8000)
    "context expansion reverted to narrow cues or charged overlapping source bytes twice"
  for left in overlapRanges do
    for right in overlapRanges do
      if left.start != right.start then
        check (left.stop ≤ right.start || right.stop ≤ left.start)
          "overlapping expansions duplicated original source positions"
  let slice : TransportSlice := {members := [], visibleKeys := [], keys := [], text := source}
  check ((entrySourceFocus [owner] [] [] []).map (·.owner) == [owner])
    "source-only delivery scoring excluded the primary search entry when no peripheral support existed"
  -- The best cue lies at the end of one dense overlapping cluster. Budget
  -- selection must follow meaning rank, not the cluster's source order.
  let denseWindows := [30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20]
  let reserved := minimumContextCost source (work.length + 1) denseWindows
  let fundedAllowances := ownerContextAllowances owner denseWindows 9000 16000
  check (fundedAllowances.head? == some reserved &&
      fundedAllowances.all (reserved ≤ ·) && 0 < reserved && reserved ≤ 4096 &&
      minimumContextCost source (work.length + 1) [30] ≤ reserved &&
      reserved == minimumContextCost source (work.length + 1) (denseWindows ++ List.range 100))
    "independent source coverage lost the best observation, grew without bound, or changed after its supporting region was funded"
  let some highest := meaningContext? source (work.length + 1) 30 0 |
    throw (IO.userError "dense cue fixture has no highest ranked window")
  check ((coreContextRanges source (work.length + 1) denseWindows).head?.any
    (fun range => range.stop ≤ highest.span.start))
    "dense cue regression fixture did not put the winner behind the first source segment"
  let some dense := prepareContextualOwnerPart [] denseWindows owner "original relation" [] slice [] 512 |
    throw (IO.userError "dense cluster displaced its highest-ranked original cue")
  let some denseContext := dense.context | throw (IO.userError "dense cluster lost typed original data")
  check ((denseContext.fragments.zip (denseContext.fragments.drop 1)).all
      (fun pair => pair.1.first ≤ pair.2.first))
    "meaning rank leaked into presentation and reversed the original observation order"
  check (denseContext.fragments.any fun fragment => fragment.first ≤ highest.span.start &&
    highest.span.stop ≤ fragment.first + fragment.original.length)
    "a source-ordered split displaced the best meaning cue within a dense cluster"
  -- A prose observation needs its recorded precondition, even when the
  -- precondition is outside the nominated 512-character search window.
  -- This is also the shape of input/expectation pairs in tool output.
  let preamble := String.ofList (List.replicate 4000 'a') ++ "\n"
  let condition := "Recorded input: staging, revision blue, authentication available.\n"
  let context := "\n".intercalate (List.replicate 8
    "Related context: the same service and request, with no changed input or external lookup.") ++ "\n"
  let observation := "Observed result: the request succeeded and returned the blue revision.\n"
  let document := preamble ++ condition ++ context ++ observation ++
    "\n".intercalate (List.replicate 40 "Remaining notes concern other observations in this original record.")
  let proseOwner := OutcomeEdge.make (.text work) (.text document) [] (by simp) (by simp)
  let cue := (work.length + 1 + preamble.length + condition.length + context.length) / 384
  let originalCue := coreContextRanges document (work.length + 1) [cue]
  check (!(originalCue.any (fun range => range.text.contains "Recorded input:")))
    "precondition regression fixture accidentally put the condition inside the numerical cue"
  let allowance := (ownerContextAllowances proseOwner [cue] 6000 6000).head?.getD 0
  let proseSlice : TransportSlice := {members := [], visibleKeys := [], keys := [], text := document}
  let inputCue := (work.length + 1 + preamble.length + condition.length / 2) / 384
  check (!(coreContextRanges document (work.length + 1) [inputCue]).any
      (fun range => range.text.contains observation.trimAscii.toString))
    "following-result fixture accidentally placed the result in the input window"
  let inputBudget := minimumContextCost document (work.length + 1) [inputCue]
  let some inputPair := prepareContextualOwnerPart [] [inputCue] proseOwner "original relation" []
      proseSlice [] inputBudget | throw (IO.userError "recorded input had no usable result context")
  check (inputPair.text.contains condition.trimAscii.toString &&
      inputPair.text.contains observation.trimAscii.toString && !inputPair.text.contains document)
    "lower-ranked excerpts displaced the following result of the best input observation"
  let pairedDocument := preamble ++ "\n" ++ condition ++ "\n" ++ observation ++ "\n" ++ context
  let pairedOwner := OutcomeEdge.make (.text work) (.text pairedDocument) [] (by simp) (by simp)
  let pairedWindow := (work.length + 1 + preamble.length + 1 + condition.length + 1) / 384
  let pairedSlice : TransportSlice := {members := [], visibleKeys := [], keys := [], text := pairedDocument}
  let pairedBudget := minimumContextCost pairedDocument (work.length + 1) [pairedWindow]
  let some paired := prepareContextualOwnerPart [] [pairedWindow] pairedOwner "original relation" []
      pairedSlice [] pairedBudget | throw (IO.userError "split-paragraph evidence was omitted")
  check (paired.text.contains condition.trimAscii.toString &&
      paired.text.contains observation.trimAscii.toString)
    "a blank record separated a delivered result from its recorded input"
  let irrelevantWindow := (work.length + 1 + 1024) / 384
  let refinedWindows := refineSourcePositions [irrelevantWindow] [pairedWindow]
  let refinedBudget := minimumContextCost pairedDocument (work.length + 1) refinedWindows
  let some refined := prepareContextualOwnerPart [] refinedWindows pairedOwner "original relation" []
      pairedSlice [] refinedBudget | throw (IO.userError "current-question evidence refinement was omitted")
  check (refined.text.contains condition.trimAscii.toString &&
      refined.text.contains observation.trimAscii.toString &&
      refinedWindows.contains irrelevantWindow && refinedWindows.head? == some pairedWindow)
    "retaining an old nomination froze irrelevant text ahead of the current question's observation"
  let some prose := prepareContextualOwnerPart [] [cue] proseOwner "original relation" [] proseSlice [] allowance |
    throw (IO.userError "coherent context refused a recorded prose observation")
  check (prose.text.contains condition.trimAscii.toString && prose.text.contains observation.trimAscii.toString &&
      !prose.text.contains document && (prose.remaining prose.keys).isNone)
    "condition/result pairing was lost, expanded to a whole body, or repeated accepted evidence"
  let some proseContext := prose.context | throw (IO.userError "missing typed original prose context")
  for part in proseContext.fragments do
    check (part.original.length ≤ 2048 && part.first + part.original.length ≤ document.length &&
      part.original == String.ofList ((document.toList.drop part.first).take part.original.length))
      "coherent context changed original evidence or exceeded source/fragment bounds"
  -- Nearby numbered source records from another file cannot be mistaken
  -- for a prerequisite of the selected file after a line-number reset.
  let old := preamble ++ "   1\tFOREIGN FILE RECORD\n   2\tOld unrelated evidence\n"
  let reset := old ++ "  80\tCurrent input and condition\n" ++
    "\n".intercalate ((List.range 18).map fun i => s!"  {81 + i}\tCurrent record {i}: original local context")
  let some decodedReset := decodedToolText? ((Lean.Json.str reset).compress) |
    throw (IO.userError "numbered context fixture failed to decode")
  let resetSource := (Lean.Json.str reset).compress
  let resetLayout := DecodedLayout.make decodedReset
  let newFile := (encodedTextBody old).length + 1
  if valid : newFile + 400 < newFile + 650 ∧ newFile + 650 ≤ resetSource.length then
    let originalRange : EvidenceRange resetSource := ⟨newFile + 400, newFile + 650,
      valid.1, valid.2, by omega⟩
    let paired := coherentRecordContext (contextRecordSpans resetSource (some resetLayout))
      (contextStructureHeads resetSource (some resetLayout)) originalRange
    check (paired.start ≥ newFile && paired.start ≤ originalRange.start &&
        originalRange.stop ≤ paired.stop && paired.text.length ≤ 2048)
      "coherent context crossed a recorded file discontinuity or lost its original cue"
  else throw (IO.userError "numbered context fixture has insufficient current-file data")
  let boundarySource := "Recorded condition: the current source and invocation.\n" ++
    "".intercalate (List.replicate 22 "Local context from the same observation, under the recorded conditions.\n") ++
    "Necessary consequence: the operation returned the selected configuration.\n" ++
    "".intercalate (List.replicate 40 "Additional notes from this original observation.\n")
  if valid : 80 ≤ boundarySource.length then
    let boundaryCue : EvidenceRange boundarySource := ⟨0, 80, by decide, valid, by decide⟩
    let nearby := coherentRecordContext (contextRecordSpans boundarySource none)
      (contextStructureHeads boundarySource none) boundaryCue
    check (nearby.text.contains "Necessary consequence:" && nearby.text.length ≤ 2048 &&
        !nearby.text.contains boundarySource)
      "unusable context before the source start displaced a necessary local consequence"
  else throw (IO.userError "near-boundary source fixture is unexpectedly short")
  let some (keys, text) := contextualOwnerData [] windows owner "  ORIGINAL ALL LINK" [] slice 4096 |
    throw (IO.userError "flexible production renderer omitted the original owner")
  check (keys.length > 3 && text.contains work && text.contains "ORIGINAL ALL LINK" && !text.contains source)
    "flexible production contexts lost graph binding or expanded a whole body"
  -- Extra nominations may still be undispatched after the first budgeted
  -- packet. Sending new ranges is allowed; repeating accepted ranges is not.
  if let some (nextKeys, _) := contextualOwnerData keys windows owner "  ORIGINAL ALL LINK" [] slice 4096 then
    check (!(nextKeys.any keys.contains)) "flexible production contexts repeated accepted ranges"
  have sourceLength : source.length = 16000 := by simp [source]
  let original : EvidenceRange source := ⟨0, 1800, by omega, by omega, by omega⟩
  let covered : List (EvidenceRange source) := [
    ⟨100, 300, by omega, by omega, by omega⟩,
    ⟨250, 700, by omega, by omega, by omega⟩,
    ⟨1100, 1500, by omega, by omega, by omega⟩]
  let acknowledged := covered.map (evidenceRangeKey owner)
  let foreign := OutcomeEdge.make (.text "different work") (.text source) [] (by simp) (by simp)
  let parsed := deliveredEvidenceRanges owner source
    (acknowledged ++ covered.map (evidenceRangeKey foreign) ++ ["e:invalid:receipt:0:17000"])
  check (parsed.map (fun range => (range.start, range.stop)) == [(100, 300), (250, 700), (1100, 1500)])
    "foreign or invalid receipts removed original evidence from this owner"
  let novel := original.subtractAll parsed
  for point in [:1801] do
    check ((novel.any fun part => decide (part.covers point)) ==
      (decide (original.covers point) && !(covered.any fun prior => decide (prior.covers point))))
      "flexible packet resizing repeated acknowledged positions or lost new original positions"
  for resizedBudget in [512, 1024, 2048, 9000, 16000] do
    if let some (newKeys, _) := contextualOwnerData keys windows owner "  ORIGINAL ALL LINK" [] slice resizedBudget then
      let fresh := deliveredEvidenceRanges owner source newKeys
      let old := deliveredEvidenceRanges owner source keys
      for part in fresh do
        check (old.all fun prior => part.stop ≤ prior.start || prior.stop ≤ part.start)
          "resizing a real source context retransmitted earlier original positions"
  for budget in [0, 511, 512, 1024, 4096, 6144, 16000] do
    let selected := (contextRanges source (work.length + 1) windows budget).foldl
      (fun selected range => selected.offer owner [] (.original range))
      (ContextSelection.empty : ContextSelection source budget)
    check (selected.used ≤ budget) "actual accepted contexts exceed their flexible budget"
  let allowances := ownerContextAllowances owner windows 9000 16000
  let central := minimumContextCost source (work.length + 1) windows
  check (allowances.head? == some central && allowances.getLast? == some 16000 &&
      allowances.contains 9000 && allowances.any (· > 6144) &&
      allowances == allowances.mergeSort (· ≤ ·))
    "context allocation kept a fixed owner cap, lost its original central span, or ignored actual packet share"
  check (adaptivePacketBudget (120000, 128000) (9000, 12000) == (9000, 12000) &&
      adaptivePacketBudget (120000, 128000) (64000, 72000) == (64000, 72000) &&
      adaptivePacketBudget (120000, 128000) (200000, 500000) == (120000, 128000) &&
      contextAllowanceLevels 9000 [512, 1024, 6144, 16000, 48000] == [512, 1024, 6144, 9000] &&
      ownerContextDemand owner [18] == 1024 && ownerContextDemand owner (List.range 32) > 6144)
    "packet demand was pinned to 48000 bytes, filled its ceiling for a small query or ignored a real ceiling"
  let packetCost := fun (items : List String) =>
    (2 + (items.map String.length).sum, 2 + (items.map String.utf8ByteSize).sum)
  let entryCost := fun (items : List String) =>
    (9000 + (items.map String.length).sum, 10000 + (items.map String.utf8ByteSize).sum)
  let entryData := [String.ofList (List.replicate 3500 'e')]
  let bestSupport := String.ofList (List.replicate 2500 's')
  let baseline := coherentEntryPacketBudget (120000, 128000) entryCost entryData [bestSupport]
  check (baseline == (25000, 27000) &&
      coherentPacketDemand (600, 800) (1300, 1700) == (1300, 1700) &&
      coherentPacketDemand (0, 0) (0, 0) == (0, 0))
    "small evidence demand was inflated by a fixed packet floor"
  for count in [0, 1, 10, 100, 1000] do
    let peripheral := (List.range count).map fun i => s!"unrelated earlier topic {i}: " ++
      String.ofList (List.replicate (i % 200 + 100) 'λ')
    check (coherentEntryPacketBudget (120000, 128000) entryCost entryData
        (bestSupport :: peripheral) == baseline)
      "lower-ranked graph growth enlarged the actual coherent packet allowance"
  check (coherentEntryPacketBudget (5000, 7000) entryCost entryData [bestSupport] == (5000, 7000))
    "coherent source demand bypassed the caller's character or UTF-8 ceiling"
  let plans := [("a", ["aaa", "aaaaaa"]), ("b", ["bbb", "bbbbbb"]),
    ("c", ["λλc", "cccccc"])]
  let some packet := boundedFlexiblePacketSlices 11 12 packetCost plans (fun _ => 0) (fun _ => 2) |
    throw (IO.userError "data-dependent packet refused its empty shell")
  check (packet.val == ["aaa", "bbb", "c"] &&
      packet.val.map (·.toList.head?) == [some 'a', some 'b', some 'c'])
    "a richer range displaced another owner or the complete UTF-8 packet bound was ignored"
  let some prioritized := boundedFlexiblePacketSlices 4 4 packetCost
      [("neighbor", []), ("a", ["aaaa"]), ("b", ["bbbb"])]
      (fun text => if text == "neighbor" then 1 else 0) |
    throw (IO.userError "entry coverage packet refused its empty shell")
  check (prioritized.val == ["a", "b"] &&
      (boundedFlexiblePacketSlices 1 1 packetCost plans (fun _ => 0)).isNone)
    "surrounding expansion hid a nominated entry or an oversized empty shell was accepted"
  let coherentPlans := [("a", ["aaa", "aaaaaa"]), ("b", ["bbb", "bbbbbb"]), ("nnn", [])]
  check (coherentPacketDemand (12000, 12000) (36000, 38000) == (36000, 38000) &&
      adaptivePacketBudget (120000, 128000)
        (coherentPacketDemand (12000, 12000) (36000, 38000)) == (36000, 38000))
    "minimum-entry cost underpriced the selected original contexts and their non-hit prerequisites"
  let some allCoherent := boundedFlexiblePacketSlices 14 14 packetCost coherentPlans
      (fun text => if text == "nnn" then 1 else 0) (fun text => if text == "nnn" then 0 else 2)
      (fun text => if text == "nnn" then 1 else 0) |
    throw (IO.userError "fully funded coherent entry packet refused its empty shell")
  check (allCoherent.val == ["aaaaaa", "bbbbbb"])
    "a peripheral owner displaced a fully funded original context"
  let some withSupport := boundedFlexiblePacketSlices 17 17 packetCost coherentPlans
      (fun text => if text == "nnn" then 1 else 0) (fun text => if text == "nnn" then 0 else 2) |
    throw (IO.userError "funded graph-support packet refused its empty shell")
  check (withSupport.val == ["aaaaaa", "bbbbbb", "nnn"])
    "a useful non-hit graph context was lost after coherent entry admission"
  let acrossFamilies := [("old", ["old explanation that fills the whole packet"]),
    ("new", ["new context"]), ("data", ["tool data"]), ("peripheral", [])]
  let some coveredFamilies := boundedFlexiblePacketSlices 15 15 packetCost acrossFamilies
      (fun text => evidenceAdmissionPriority 0 (text == "old" || text == "new"))
      (fun _ => 1) (fun text => if text == "peripheral" then 1 else 0) |
    throw (IO.userError "cross-family evidence packet refused its empty shell")
  check (coveredFamilies.val == ["old", "new", "data"])
    "one old explanation displaced another family's meaning entry or its priced non-hit tool context"
  let makeCoverageOwner := fun work data =>
    OutcomeEdge.make (.text work) (.text data) [] (by simp) (by decide)
  let interpretation := makeCoverageOwner "investigation" "first interpretation"
  let repeatedInterpretation := makeCoverageOwner "investigation" "another interpretation"
  let observation := makeCoverageOwner "read observation" "observed evidence"
  let nextObservation := makeCoverageOwner "read observation" "another actual observation"
  let sourceEdge ← if distinct : interpretation.work ∉ [observation.work] then
      pure (AllEdge.make interpretation.work [observation.work] (by simp) distinct)
    else throw (IO.userError "coverage fixture has identical parent/child Work")
  let sourceTopology := [sourceEdge]
  check (evidenceOwnerPriority [interpretation] sourceTopology repeatedInterpretation true == 2 &&
      evidenceOwnerPriority [observation] sourceTopology nextObservation false == 0 &&
      evidenceOwnerPriority [] sourceTopology interpretation true == 1)
    "redundant parent interpretations displaced original observations or distinct source data was demoted"
  let twoSources := [("answer", ["answer interpretation fills the whole allowance"]),
    ("source1", ["source1 expanded"]), ("source2", ["source2 expanded"])]
  let some observationCoverage := boundedFlexiblePacketSlices 22 22 packetCost twoSources
      (fun text => if text == "answer" then 0 else 1) (fun _ => 1) |
    throw (IO.userError "ranked observation coverage refused its empty shell")
  check (observationCoverage.val == ["answer", "source1", "source2"])
    "enlarging a historical explanation hid a second ranked original observation"
  let familyPlans := [("old-hit", []), ("current-hit", []), ("current-support", [])]
  let some familyPacket := boundedFlexiblePacketSlices 28 28 packetCost familyPlans
      (fun text => evidenceAdmissionPriority (if text == "old-hit" then 1 else 0)
        (text != "current-support")) |
    throw (IO.userError "source-family packet refused its empty shell")
  check (familyPacket.val == ["current-hit", "current-support"])
    "a later family's search hit displaced the first family's useful non-hit graph evidence"
  let some coherent := boundedFlexiblePacketSlices 8 8 packetCost coherentPlans
      (fun text => if text == "nnn" then 1 else 0) (fun text => if text == "nnn" then 0 else 1)
      (fun text => if text == "nnn" then 1 else 0) |
    throw (IO.userError "coherent entry packet refused its empty shell")
  check (coherent.val == ["aaa", "bbb"])
    "peripheral admission or a later lower level displaced the next important entry context"
  check (markPacketLevel [("owned", 4)] 0 1 == [("owned", 4)])
    "an admitted entry level was silently reduced by later enrichment"
  let some fallback := boundedFlexiblePacketSlices 4 4 packetCost coherentPlans
      (fun text => if text == "nnn" then 1 else 0) (fun _ => 999) |
    throw (IO.userError "coherent fallback refused its empty shell")
  check (fallback.val == ["a", "b"])
    "an oversized preferred context evicted an entry or invented an alternative"
  let some requested := boundedFlexiblePacketSlices 1000 1000 packetCost plans (fun _ => 0)
      (fun _ => 1) |
    throw (IO.userError "requested context packet refused its empty shell")
  check (requested.val == ["aaa", "bbb", "λλc"] &&
      requestedContextLevels 2 1 == [2] && requestedContextLevels 1 1 == [])
    "unused packet capacity silently created demand for lower-ranked original text"
  let some prerequisites := boundedFlexiblePacketSlices 9 9 packetCost
      [("a", ["aaaaaa"]), ("bbb", []), ("old", [])]
      (fun text => if text == "old" then 2 else if text == "bbb" then 1 else 0)
      (fun text => if text == "a" then 1 else 0)
      (fun text => if text == "old" then 1 else 0) |
    throw (IO.userError "source-family prerequisite packet refused its empty shell")
  check (prerequisites.val == ["a", "bbb", "old"])
    "entry enrichment displaced its original non-hit prerequisite"
  check (meaningPacketEntry [owner.relation] owner.relation slice &&
      !meaningPacketEntry [] owner.relation slice)
    "an advisory source owner lost its meaning-entry reservation or an unselected neighbor gained one"
  let semanticOrder := List.range 40
  let lexicalOrder := [30, 0, 1, 2, 3, 4, 5] ++ (List.range 40).filter (· > 5)
  let hybridOrder := SearchProvider.presentationRanking "hybrid" 40 semanticOrder lexicalOrder
  check (hybridOrder.take 2 == [0, 1] && hybridOrder.idxOf 30 < semanticOrder.idxOf 30 &&
      (List.range 40).all hybridOrder.contains && hybridOrder.length == 40 &&
      SearchProvider.presentationRanking "semantic" 40 semanticOrder lexicalOrder == semanticOrder &&
      SearchProvider.presentationRanking "hybrid" 2 [99, 0, 0, 8, 1] [9, 1] == [1, 0])
    "hybrid graph presentation discarded lexical evidence or invented/duplicated owners"
  let observedWindows := (List.range 16).map fun index =>
    if index == 10 then "Retry policy: stop at exhaustion; report the missing evidence."
    else s!"Observed context {index}: ordinary results remain reusable."
  let refined := focusedEvidenceWindows "retry policy exhaustion missing evidence"
    observedWindows (List.range 16)
  check (refined.head? == some 10 && refined.length == 16 &&
      refined.eraseDups == refined && refined.all (· < observedWindows.length) &&
      focusedEvidenceWindows "absentword" observedWindows (List.range 16) == List.range 16 &&
      (focusedEvidenceWindows "retry policy" observedWindows [99, 10, 10, 0]).all (· < 16))
    "within-owner excerpts reverted to meaning-only order, lost nonliteral evidence or changed original coordinates"
  -- A ranked branch needs its enclosing entry context even when the saved
  -- source is much longer than the packet. Prefix serialization is an
  -- independent oracle for offsets (including tabs, escapes and Unicode).
  let numberedLine := fun number body => s!"{number}\t{body}\n"
  let entry := numberedLine 100 "Result selectOwner(const Target &target) {" ++
    numberedLine 101 "  const auto &cached = owners[target.id()];"
  let padding := "".intercalate ((List.range 80).map fun index =>
    numberedLine (102 + index) "    // context 日本語🐣 literal \\n and \\; more original context without a new function header")
  let beforeBranch := entry ++ padding
  let branch := numberedLine 182 "    if (target.isSpecial()) return use(cached);"
  let originalText := beforeBranch ++ branch ++
    "".intercalate ((List.range 30).map fun index =>
      numberedLine (183 + index) "    // trailing original text")
  let structuredSource := (Lean.Json.str originalText).compress
  let some structuredDecoded := decodedToolText? structuredSource |
    throw (IO.userError "numbered structural fixture did not decode")
  let structuredLayout := DecodedLayout.make structuredDecoded
  let heads := contextStructureHeads structuredSource (some structuredLayout)
  let branchOffset := (Lean.Json.str beforeBranch).compress.length - 1
  let structuredWindows := [(work.length + 1 + branchOffset) / 384]
  let structural := structureContextRanges structuredSource (work.length + 1) structuredWindows heads
  check (structural.head?.any fun head => head.2.start == 1)
    "a ranked branch lost its original enclosing function entry or miscounted JSON escape positions"
  let structuredOwner := OutcomeEdge.make (.text work) (.text structuredSource) [] (by simp) (by simp)
  let structuredSlice : TransportSlice := {members := [], visibleKeys := [], keys := [], text := structuredSource}
  let some (structuredKeys, structuredText) := contextualOwnerData [] structuredWindows structuredOwner
      "  ORIGINAL ALL LINK" [] structuredSlice 1536 |
    throw (IO.userError "structured production context did not render")
  check (structuredText.contains "owners[target.id()]" && structuredText.contains "target.isSpecial()" &&
      structuredText.contains "日本語🐣" && !structuredText.contains originalText)
    "bounded branch delivery omitted the entry prerequisite, altered Unicode, or expanded the whole source"
  let structuredRanges := deliveredEvidenceRanges structuredOwner structuredSource structuredKeys
  let demand := ownerContextDemand structuredOwner structuredWindows
  let some (demandKeys, _) := contextualOwnerData [] structuredWindows structuredOwner
      "  ORIGINAL ALL LINK" [] structuredSlice demand |
    throw (IO.userError "coherent entry demand did not render")
  let demandRanges := deliveredEvidenceRanges structuredOwner structuredSource demandKeys
  let required := coreContextRanges structuredSource (work.length + 1) structuredWindows ++ structural.map Prod.snd
  for range in required do
    let some view := decodedEvidenceUsing? structuredLayout range |
      throw (IO.userError "required structural fixture range did not decode")
    for point in [view.original.start, view.original.stop - 1] do
      check (demandRanges.any fun delivered => decide (delivered.covers point))
        "source-driven demand omitted the structural prerequisite or a meaning-nominated original cue"
  for range in structuredRanges do
    for other in structuredRanges do
      if range.start != other.start then
        check (range.stop ≤ other.start || other.stop ≤ range.start)
          "structural context retransmitted an accepted source position"
  -- A disjoint numbered read must not inherit the previous file/range's
  -- entry, even if its text looks like another branch in the same function.
  let gapPrefix := entry ++ numberedLine 500 "    // new disjoint read"
  let gapText := gapPrefix ++ "".intercalate ((List.range 100).map fun index =>
    numberedLine (501 + index) "    // independent source context")
  let gapSource := (Lean.Json.str gapText).compress
  let some gapDecoded := decodedToolText? gapSource |
    throw (IO.userError "disjoint structural fixture did not decode")
  let gapHeads := contextStructureHeads gapSource (some (DecodedLayout.make gapDecoded))
  let gapOffset := (Lean.Json.str gapPrefix).compress.length - 1
  check (((gapHeads.takeWhile (fun row => row.1 ≤ gapOffset)).getLast?).any (fun row => row.2.isNone) &&
      (structureContextRanges gapSource (work.length + 1) [8] gapHeads).isEmpty)
    "a numbered gap borrowed an unrelated earlier source header"
  let mixedRead := entry ++ "102:  independently recorded grep result\n105:  another sparse hit\n"
  let mixedSource := (Lean.Json.str mixedRead).compress
  let some mixedDecoded := decodedToolText? mixedSource |
    throw (IO.userError "mixed numbered read did not decode")
  let mixedHeads := contextStructureHeads mixedSource (some (DecodedLayout.make mixedDecoded))
  let mixedOffset := (Lean.Json.str entry).compress.length - 1
  check (mixedHeads.any (fun row => row.1 == mixedOffset && row.2.isNone) &&
      ((mixedHeads.takeWhile (fun row => row.1 ≤ mixedSource.length - 2)).getLast?).any
        (fun row => row.2.isNone))
    "tab-numbered file context crossed into colon-numbered or sparse grep observations"
  -- The same production path must preserve ordinary MCP prose, without a
  -- function, Markdown heading, numbered lines, path suffix or query word.
  let proseStart := "別案件にのみ適用する記録。\n\n" ++
    "本記録の観測範囲は顧客ごとに独立しており、別の顧客には適用しません。\n"
  let prosePrefix := proseStart ++ "".intercalate ((List.range 220).map fun _ =>
    "同じ記録に含まれる経緯と観測結果の説明です。\n")
  let prose := prosePrefix ++ "今回の確認では再送しても請求は一回だけでした。\n" ++
    "".intercalate ((List.range 50).map fun _ => "この観測は記録時点の条件に限られます。\n")
  let proseSource := (Lean.Json.str prose).compress
  let proseWork := "mcp__records__read\n{\"record\":\"42\"}"
  let proseOwner := OutcomeEdge.make (.text proseWork) (.text proseSource) [] (by simp) (by simp)
  let proseSlice : TransportSlice := {members := [], visibleKeys := [], keys := [], text := proseSource}
  let proseOffset := (Lean.Json.str prosePrefix).compress.length - 1
  let proseWindows := [(proseWork.length + 1 + proseOffset) / 384]
  let some (_, proseContext) := contextualOwnerData [] proseWindows proseOwner "  ORIGINAL ALL LINK"
      [{workspace := "customer-records", files := [], uris := ["https://example.com/records/42"],
        complete := false}] proseSlice
      (ownerContextDemand proseOwner proseWindows) |
    throw (IO.userError "ordinary MCP prose context did not render")
  check (proseContext.contains "本記録の観測範囲" && proseContext.contains "請求は一回だけ" &&
      proseContext.contains "https://example.com/records/42" &&
      !proseContext.contains "別案件にのみ適用" && !proseContext.contains prose)
    "generic prose delivery omitted its scope, changed its URI or borrowed an unrelated paragraph"
  -- Overlap is handled against actually accepted ranges, not against
  -- merely planned ranges. The new tail of an overlapping context survives.
  let overlapHeads : List (Nat × EvidenceRange source) := [(0, original)]
  let overlapPlan := contextRangesWithStructure source (work.length + 1) [1] 16000 overlapHeads
  let structuredCore := coreContextRanges source (work.length + 1) [1]
  check ((overlapPlan.take structuredCore.length).map (fun range => (range.start, range.stop)) ==
      structuredCore.map (fun range => (range.start, range.stop)))
    "a heuristic source header displaced an already meaning-nominated original cue"
  let overlapSelected := overlapPlan.foldl (fun accepted range =>
    (range.subtractAll (accepted.views.map EvidenceView.range)).foldl
      (fun state novel => state.offer owner [] (.original novel)) accepted)
    (ContextSelection.empty : ContextSelection source 16000)
  for point in [:source.length + 1] do
    check ((overlapSelected.views.any fun view => decide (view.range.covers point)) ==
        (overlapPlan.any fun range => decide (range.covers point)))
      "accepted context subtraction discarded an overlapping range's new original tail"
  -- A loose paragraph header used to consume space before the next ranked
  -- observation. Exercise the actual production context renderer on prose,
  -- independently of code syntax, source file names or matching keywords.
  let prose := String.ofList (List.replicate 6000 'p')
  have proseLength : prose.length = 6000 := by
    change (String.ofList (List.replicate 6000 'p')).length = 6000
    rw [String.length_ofList, List.length_replicate]
  let proseOwner := OutcomeEdge.make (.text "") (.text prose) [] (by simp) (by simp)
  let firstHeader : EvidenceRange prose := ⟨0, 512, by omega, by omega, by omega⟩
  let windows := [1, 9]
  let offered := contextRangesWithStructure prose 1 windows 1024 [(0, firstHeader)]
  let selected := offered.foldl (fun state range => state.offer proseOwner [] (.original range))
    (ContextSelection.empty : ContextSelection prose 1024)
  let cues := coreContextRanges prose 1 windows
  check (selected.used == 1024 && cues.length == 2 &&
      cues.all fun cue => selected.views.any fun view =>
        view.range.start == cue.start && view.range.stop == cue.stop)
    "an optional paragraph header displaced a later meaning-ranked observation"
  let record := "Condition 日本語🐣: " ++ String.ofList (List.replicate 900 'q') ++
    " complete expected result; literal \\n retained.\n"
  let recorded := (Lean.Json.str ("".intercalate (List.replicate 12 record))).compress
  let recordOwner := OutcomeEdge.make (.text "read notes") (.text recorded) [] (by simp) (by simp)
  let recordSlice : TransportSlice := {members := [], visibleKeys := [], keys := [], text := recorded}
  let some (_, recordText) := contextualOwnerData [] [1] recordOwner "original relation" [] recordSlice 1800 |
    throw (IO.userError "number-free natural-language record lost its original context")
  check (recordText.contains record && !recordText.contains ("".intercalate (List.replicate 12 record)))
    "a meaning window cut off the end of an expected result or expanded the whole observed body"
  -- Two independent facts from one result need their own conditions before
  -- the first fact is enlarged. This is ordinary prose, not a language-
  -- specific branch rule or an identifier that the provider must match.
  let lines := fun count => "".intercalate (List.replicate count
    ("Recorded surrounding detail " ++ String.ofList (List.replicate 48 'p') ++ ".\n"))
  let firstPrefix := lines 12
  let firstCondition := "This observation applies only to account A under the recorded settings.\n"
  let firstFact := "The first operation produced one invoice.\n"
  let boundaryCondition := "This condition stays with its recorded result: " ++
    String.ofList (List.replicate 140 'b') ++ ".\n"
  let boundaryPrefix := lines 3 ++ boundaryCondition ++ lines 3
  let boundarySource := boundaryPrefix ++ firstFact ++ lines 20
  let boundaryFirst := boundaryPrefix.length
  let boundaryStop := boundaryFirst + 512
  let boundaryCue ← if valid : boundaryFirst < boundaryStop ∧ boundaryStop ≤ boundarySource.length ∧
      boundaryStop - boundaryFirst ≤ 2048 then
      pure (⟨boundaryFirst, boundaryStop, valid.1, valid.2.1, valid.2.2⟩ : EvidenceRange boundarySource)
    else throw (IO.userError "record boundary cue was out of bounds")
  let boundaryContext := coherentRecordContext (contextRecordSpans boundarySource none) [] boundaryCue 1024
  check (boundaryContext.text.contains boundaryCondition && boundaryContext.text.contains firstFact &&
      boundaryContext.stop - boundaryContext.start ≤ 1024)
    "rounding a context boundary dropped its complete condition record or enlarged the allowance"
  let secondPrefix := firstPrefix ++ firstCondition ++ firstFact ++ lines 35
  let secondCondition := "This observation applies only to account B after changing its settings.\n"
  let secondFact := "The second operation produced no invoice.\n"
  let paired := secondPrefix ++ secondCondition ++ secondFact ++ lines 25
  let cue := fun first =>
    let stop := first + 512
    if valid : first < stop ∧ stop ≤ paired.length ∧ stop - first ≤ 2048 then
      some (⟨first, stop, valid.1, valid.2.1, valid.2.2⟩ : EvidenceRange paired)
    else none
  let some firstCue := cue (firstPrefix.length + firstCondition.length) |
    throw (IO.userError "first independent prose cue was out of bounds")
  let some secondCue := cue (secondPrefix.length + secondCondition.length) |
    throw (IO.userError "second independent prose cue was out of bounds")
  let pairedOwner := OutcomeEdge.make (.text "recorded operations") (.text paired) [] (by simp) (by simp)
  let pairedRecords := contextRecordSpans paired none
  let pairedViews := prepareCueViews pairedRecords [] none [firstCue, secondCue]
  let pairedSelection := pairedViews.foldl
    (fun selected view => offerContextView selected pairedOwner none view)
    (ContextSelection.empty : ContextSelection paired 2048)
  let pairedText := "".intercalate (pairedSelection.views.map (·.render))
  check (pairedText.contains firstCondition && pairedText.contains firstFact &&
      pairedText.contains secondCondition && pairedText.contains secondFact && pairedSelection.used ≤ 2048)
    "one enlarged observation displaced another fact or separated it from its original conditions"
  IO.println "PASS flexible context allocation: original coverage, cue-before-header priority, dense splitting, scattered clues, budgets, graph binding and non-repetition"

def testSemanticEvidenceDelivery : IO Unit := do
  let path := testRoot / "semantic-body.egg"
  let _ ← Persistence.create path
  let tool : ToolEvent := {
    name := "Bash", useId := "semantic-body-observation"
    input := r#"{"command":"cat src/driver.cc"}"#
    response := r#"{"output":"target\nselectPlatform(Architecture::A);\nforwardArguments(configuration);\nreturn Result::Accepted;"}"#
  }
  let unrelatedTool : ToolEvent := {tool with
    useId := "unrelated-body-observation"
    input := r#"{"command":"target"}"#
    response := r#"{"output":"target UNRELATED-TOOL-CACHE-INVENTORY"}"#}
  let supportingTool : ToolEvent := {tool with
    useId := "supporting-body-observation"
    input := r#"{"command":"cat src/arguments.cc"}"#
    response := r#"{"output":"RELATED-GRAPH-TOOL-DATA\ncheckArguments(configuration);\nobservedDecision(Platform::A);"}"#}
  let queryNeighborTool : ToolEvent := {tool with
    useId := "query-neighbor-observation"
    input := r#"{"command":"cat target"}"#
    response := r#"{"output":"target QUERY-HIT-NEIGHBOR\nrecordedSupportingDecision(configuration);"}"#}
  let prior : PendingTurn := {seed with
    sessionId := "semantic-body", turnId := "semantic-body-turn"
    prompt := "historical investigation", tools := [tool, supportingTool, queryNeighborTool]
    finalMessage := some "The prior investigation established platform selection."
    write := some path.toString, read := [path.toString]}
  let _ ← promote prior path
  let _ ← promote {prior with
    turnId := "unrelated-body-turn", prompt := "cache inventory maintenance"
    tools := [unrelatedTool], finalMessage := some "Separate cache inventory."} path
  let executable ← IO.appPath
  let selection : Config.Selection := {
    label := "semantic-body"
    semanticMatcher := some [executable.toString, "semantic-provider-fixture", "child-after-two-parents"]
    read := [{name := "body", path}], write := none, handoffChars := 24000}
  let some handoff ← automaticHandoff selection "target" [] false |
    throw (IO.userError "semantic child nomination was dropped by lexical matching")
  check (handoff.text.contains (canonicalJson tool.response) &&
    handoff.text.contains "forwardArguments(configuration)" &&
    handoff.completed == 0 && !handoff.blocksCurrent && handoff.coveredFragments.isEmpty &&
    handoff.sourceCheckpoints.isEmpty && handoff.localUnions == 0)
    s!"semantic evidence invalid: full={handoff.text.contains (canonicalJson tool.response)} content={handoff.text.contains "forwardArguments(configuration)"} blocks={handoff.blocksCurrent} completed={handoff.completed} unions={handoff.localUnions} reason={handoff.reason}"
  -- The proposed operation has no native surface match. Meaning search must
  -- still deliver original tool data, without certifying that operation.
  let proposed : ToolEvent := {tool with input := r#"{"command":"inspect another-source"}"#}
  let some nativeAdvice ← automaticHandoff selection (canonicalToolWork proposed) [] true |
    throw (IO.userError "PreToolUse bypassed semantic evidence without a native Work match")
  check (nativeAdvice.text.contains "forwardArguments(configuration)" &&
      nativeAdvice.text.contains "RELATED SOURCE GRAPH" && !nativeAdvice.blocksCurrent &&
      nativeAdvice.completed == 0 && nativeAdvice.coveredFragments.isEmpty &&
      nativeAdvice.sourceCheckpoints.isEmpty && nativeAdvice.localUnions == 0 &&
      !nativeAdvice.text.contains "OPEN HANDOFF" && !nativeAdvice.text.contains "\nOPEN WORK\n" &&
      !nativeAdvice.text.contains "mark it OPEN")
    "native semantic advice lost original evidence or gained native completion authority"
  let repeatedAdvice ← automaticHandoff selection (canonicalToolWork proposed)
    nativeAdvice.deliveredGraphs true
  check (repeatedAdvice.all fun reply => !reply.text.contains "forwardArguments(configuration)" &&
      !reply.blocksCurrent && reply.sourceCheckpoints.isEmpty)
    "PreToolUse semantic advice resent acknowledged original data or acquired control"
  -- The primary response stays identical while an independently observed
  -- source-focus response changes. A packet memo must see both observations.
  IO.FS.withTempDir fun root => do
    IO.FS.writeFile (root / "primary-query") prior.prompt
    let full ← Persistence.load path
    IO.FS.writeFile (root / "primary-document-count")
      (toString (WorkGraph.fromValues full.values).outcomes.length)
    let focused := {selection with semanticMatcher := some [executable.toString,
      "observed-focus-provider", root.toString]}
    let some first ← automaticHandoff focused prior.prompt [] false |
      throw (IO.userError "first observed source focus lost its handoff")
    IO.FS.writeFile (root / "reverse") "reverse only the focus order"
    let some second ← automaticHandoff focused prior.prompt [] false |
      throw (IO.userError "changed source focus lost its handoff")
    let some third ← automaticHandoff focused prior.prompt [] false |
      throw (IO.userError "unchanged source focus could not reuse its handoff")
    check (first.text != second.text && second.text == third.text)
      "packet reuse ignored a changed independent source-focus observation"
    check ((← IO.FS.readFile (root / "focus-query")) == prior.prompt)
      "an old answer replaced the current request when ranking graph support"
    check ((← IO.FS.readFile (root / "focus-calls")) == "3")
      "packet reuse skipped a fresh focus observation or repeated provider work"
    for result in [first, second, third] do
      check (result.text.contains (canonicalJson supportingTool.response) &&
        result.text.contains (canonicalJson queryNeighborTool.response) &&
        !result.text.contains "UNRELATED-TOOL-CACHE-INVENTORY" &&
        !result.blocksCurrent && result.completed == 0)
        "a focus-order change dropped non-hit graph data, mixed source families or gained control"
  let intrinsic ← automaticHandoff {selection with semanticMatcher := none} "target" [] false
  check (intrinsic.any (·.text.contains "UNRELATED-TOOL-CACHE-INVENTORY"))
    "the unrelated fixture does not reproduce intrinsic overlap transport"
  check (!handoff.text.contains "UNRELATED-TOOL-CACHE-INVENTORY" &&
      !handoff.text.contains (canonicalToolWork unrelatedTool))
    "shared query words admitted an owner in an unrelated source graph"
  check (handoff.text.contains (canonicalJson supportingTool.response) &&
      handoff.text.contains (canonicalToolWork supportingTool) &&
      handoff.text.contains "RELATED SOURCE GRAPH" && handoff.text.contains "STORED ALL" &&
      handoff.text.contains "SHOWN CHILD LINK WORK" && handoff.text.contains "SUPPORT OUTCOME")
    "semantic entry lost surrounding source graph or its complete non-nominated tool data"
  let negative := {selection with
    semanticMatcher := some [executable.toString, "semantic-provider-fixture", "empty"]}
  let some negativeHandoff ← automaticHandoff negative prior.prompt [] false |
    throw (IO.userError "empty semantic nominations vetoed an admitted original Work")
  check (negativeHandoff.text.contains prior.finalMessage.get! &&
      negativeHandoff.text.contains (canonicalJson tool.response) &&
      negativeHandoff.text.contains (canonicalJson supportingTool.response) &&
      negativeHandoff.text.contains (canonicalJson queryNeighborTool.response) &&
      negativeHandoff.text.contains "RELATED SOURCE GRAPH" &&
      !negativeHandoff.text.contains "UNRELATED-TOOL-CACHE-INVENTORY" &&
      !negativeHandoff.blocksCurrent)
    "negative semantic nominations lost intrinsic evidence, its original neighborhood, or source isolation"
  let positive := {selection with
    semanticMatcher := some [executable.toString, "semantic-provider-fixture", "retrieval"]}
  let some answered ← automaticHandoff positive prior.prompt [] false |
    throw (IO.userError "a nominated known answer disappeared in a repeated request")
  check (answered.text.contains prior.finalMessage.get! &&
      answered.text.contains (canonicalJson tool.response) &&
      answered.text.contains "STORED ALL" && !answered.blocksCurrent &&
      answered.sourceCheckpoints.isEmpty)
    "a kernel-unselected nominated answer was excluded from both data lanes or acquired control"
  let graph ← Persistence.load path
  let originalGraph := WorkGraph.fromValues graph.values
  let some queryNeighbor := originalGraph.outcomes.find? (fun owner =>
      owner.work == .text (canonicalToolWork queryNeighborTool)) |
    throw (IO.userError "query-hit neighbor lost its original graph owner")
  let common := String.ofList (List.replicate 160 'a') ++ "\n\n" ++
    "Use only recorded evidence. 日本語の条件も保持します。\n\n"
  let oldTask := common ++ "Investigate the previous independent question in this source snapshot."
  let newTask := common ++ "Explain the public interface and configuration precedence in this source snapshot."
  check (evidenceFocusQuestion newTask [oldTask, newTask] ==
      "Explain the public interface and configuration precedence in this source snapshot." &&
      evidenceFocusQuestion "Short same-domain question" ["Short previous-domain question"] == "Short same-domain question" &&
      evidenceFocusQuestion newTask [newTask] == newTask)
    "shared carrier paragraphs displaced actual evidence facets or the human question was rewritten"
  let focusEntries := [queryNeighbor]
  let primaryFocus := entrySourceFocus focusEntries originalGraph.all [] []
  let distinctFocus := focusSourceDomain focusEntries originalGraph.all [] []
    (primaryFocus ++ primaryFocus)
  check (distinctFocus.length == 1 &&
      distinctFocus.head?.map (·.owner.relation) == some queryNeighbor.relation)
    "the same original entry gained extra numerical votes through repeated source routes"
  check (handoff.text.contains (canonicalJson queryNeighborTool.response) &&
      handoff.text.contains ("SUPPORT OUTCOME " ++ displayKey queryNeighbor.relation) &&
      !handoff.text.contains ("COVERED OUTCOME " ++ displayKey queryNeighbor.relation))
    "incidental query-word overlap bypassed the surrounding evidence lane"
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer originalGraph
  let nominated := corpus.candidates.filter (fun candidate =>
    candidate.edge.work == .text prior.prompt || candidate.edge.work == .text (canonicalToolWork tool))
    |>.map (·.edge.relation) |>.reverse
  let rows := Matcher.findIn LogicalText.logicalNormalizer Quotient.literal corpus
    (.text "target") "target" none {related := nominated} false
  let selected := rows.filter (·.retrieved) |>.map fun matched =>
    ({applicability := matched.applicability, matched} : Selected)
  check (selected.length == 2 && selected.all fun item =>
    item.handoffOutcome == item.matched.edge.outcome && item.applicability == .advisory)
    "meaning-based nominations did not keep both original observed results"
  let ordered := transportOrder false nominated selected
  let allSelected := rows.filter (·.automatic) |>.map fun matched =>
    ({applicability := matched.applicability, matched} : Selected)
  let admitted := transportSelection true nominated allSelected originalGraph.all []
  check (!(rows.any (fun item => item.edge.work == .text (canonicalToolWork supportingTool))) &&
      rows.any (fun item => item.edge.work == .text (canonicalToolWork queryNeighborTool)) &&
      !(admitted.any (fun item => readable item.matched.edge.outcome == canonicalJson unrelatedTool.response)) &&
      selected.all (fun item => admitted.any (fun kept => graphKey kept == graphKey item)) &&
      (transportSelection false nominated allSelected).map graphKey == allSelected.map graphKey)
    "neighbor fixture acquired lexical admission, admitted a disconnected hit, or changed native control"
  check (ordered.head?.map (·.matched.edge.relation) == nominated.head? &&
      (transportOrder true nominated selected).map graphKey == (supportFirst selected).map graphKey)
    "budgeting ignored semantic nomination order or changed native control order"
  let slices := transportSlices [] ordered
  let some first := slices.head? | throw (IO.userError "semantic evidence has no graph slice")
  let fitted := fitWholeSlices first.text.length (·.text) slices
  check (fitted.head?.map (·.text) == some first.text)
    "the first nominated result was dropped although its whole body fit"
  let alternatives := [("ORIGINAL-COMPLETE-BODY", "original-context"), ("next", "n")]
  let entry := Value.text "nominated-entry"
  let neighbor := Value.text "connected-neighbor"
  let other := Value.text "unranked-admitted-owner"
  let choices := [(entry, ("entry-body", "entry-context")),
    (neighbor, ("neighbor-body", "neighbor-context")), (other, ("other-body", "other-context"))]
  check ((rankEvidenceChoices [neighbor, entry] choices).map Prod.fst == [neighbor, entry, other] &&
      (rankEvidenceChoices [entry, neighbor] choices).map Prod.fst == [entry, neighbor, other] &&
      rankEvidenceChoices [] choices == choices)
    "fixed entry/neighbor allocation overrode numerical rank, lost an owner or changed stable unranked order"
  let familyRoots := [Value.text prior.prompt, Value.text "cache inventory maintenance"]
  let supportingWork := Value.text (canonicalToolWork supportingTool)
  let unrelatedWork := Value.text (canonicalToolWork unrelatedTool)
  check (sourceFamilyPriority familyRoots originalGraph.all supportingWork == 0 &&
      sourceFamilyPriority familyRoots originalGraph.all unrelatedWork == 1 &&
      sourceFamilyPriority familyRoots originalGraph.all (.text "never observed") == 2 &&
      (rankEvidenceChoices [other, entry, neighbor] choices
        [(neighbor, 0), (entry, 1), (other, 2)]).map Prod.fst == [neighbor, entry, other] &&
      (rankEvidenceChoices [entry, other, neighbor] choices
        [(entry, 0), (neighbor, 0), (other, 1)]).map Prod.fst == [entry, neighbor, other])
    "an original task's tool evidence lost its family priority or numerical order, or an unrelated owner acquired that priority"
  let framingFile : SourceEvidence.File := {relative := "source", content := none}
  let framingRecord : SourceEvidence.Record := {workspace := "test", files := [framingFile], complete := true}
  let framing : Handoff := {pendingSearch with
    sourceRecords := [framingRecord]
    sourceUses := [{owner := String.ofList (List.replicate 80 '源'), references := [0], completed := false},
      {owner := "v1", references := [0], completed := false}]}
  let status := renderOwnerSourceStatus framing (({} : SourceEvidence.Ledger).insert "source" (some framingFile)) 1024 360
  check (status.text.utf8ByteSize ≤ 360 && status.text.length ≤ 1024 &&
      status.text.contains "GRAPH v1" && !status.text.contains (String.ofList (List.replicate 80 '源')) &&
      (sourceFrame? 32 16 "SOURCE\n日本").any (fun frame => frame.text == "SOURCE\n日本") &&
      (sourceFrame? 32 8 "SOURCE\n日本").isNone)
    "source status framing exceeded the UTF-8 budget, clipped a row, lost the smaller row, or accepted character-only bounds"
  check (fitPreferredSlices 23 id alternatives == ["ORIGINAL-COMPLETE-BODY", "n"] &&
      fitPreferredSlices 16 id alternatives == ["original-context"] &&
      fitPreferredSlices 3 id alternatives == ["n"])
    "complete-owner preference, bounded fallback or continued fitting regressed"
  let some selectedFirst := selected.head? | throw (IO.userError "semantic evidence has no selected owner")
  let association := Selection.residual (.text "target") [selectedFirst.matched.projectedEdge]
  check ((renderSelectionTree association [selectedFirst.matched.projectedEdge.relation]).contains "OPEN target" &&
      (renderSelectionTree association [selectedFirst.matched.projectedEdge.relation] true).contains "RELATED WORK target" &&
      !(renderSelectionTree association [selectedFirst.matched.projectedEdge.relation] true).contains "OPEN target" &&
      handoff.text.contains "Graph Work/All nodes describe associations, not extra requirements" &&
      handoff.text.contains "do not investigate additional undelivered examples unless requested" &&
      handoff.text.contains "retain material conditions, exceptions and contrasting results relevant to the current request" &&
      handoff.text.contains "A simpler recorded example does not make a delivered exception irrelevant" &&
      handoff.text.contains "Do not turn conditional observations into unconditional rules" &&
      !handoff.text.contains "Unverified" &&
      handoff.text.contains "A separate explanation cannot revoke a verified file observation" &&
      handoff.text.contains "reread delivered file ranges whose source status is matched merely for confirmation" &&
      !handoff.text.contains "Never repeat freshness checks" &&
      (sourceStatusText true).contains "Reuse the supplied lines" &&
      !(sourceStatusText false).contains "Reuse the supplied lines" &&
      mixedSourceStatusText.contains "only printed lines marked unchanged" &&
      handoff.text.contains "Follow each observation's newest source status; superseded contents remain history" &&
      handoff.text.contains "an evidence gap to report, not a reason to retry")
    "a memory association was presented as another required investigation"
  let ab : UnionEdge := ⟨.text "entry-a", .text "alias-b", .run (.text "request"), by intro _; rfl⟩
  let bc : UnionEdge := ⟨ab.right, .text "support-c", ab.scope, by intro _; rfl⟩
  let cycle := [ab, bc, bc.swap, ab.swap]
  let reached := sourceNeighborhood [ab.left] [] cycle
  check (reached.map (·.work) == [ab.left, ab.right, bc.right] &&
      (sourceNeighborhood [] originalGraph.all cycle).isEmpty &&
      !(reached.any fun row => row.work == .text "disconnected"))
    "source graph walk lost transitive Union support, repeated a cycle, or invented a root"
  for slice in slices do
    for item in slice.members do
      check (slice.text.contains ("OUTCOME " ++ displayKey item.matched.projectedEdge.relation ++
        " -> EVIDENCE " ++ displayKey (transportEvidenceFor item.matched.edge slice.members item)))
        "a selected graph relation did not bind to its delivered evidence body"
  -- The neighborhood must cross original All frames even when neither the
  -- intermediate Work nor the final tool is a lexical/semantic search hit.
  let nestedTool : ToolEvent := {supportingTool with
    useId := "nested-body-observation"
    input := r#"{"command":"cat src/recorded-policy.cc"}"#
    response := r#"{"output":"NESTED-GRAPH-TOOL-DATA\nrecordedPolicy(configuration);\nrecordedDecision(Platform::A);"}"#}
  let bridge := Value.text "recorded source association connector"
  let parent := Value.text (canonicalToolWork supportingTool)
  let leaf := Value.text (canonicalToolWork nestedTool)
  let firstLink ← if valid : [bridge] ≠ [] ∧ parent ∉ [bridge] then
      pure (AllEdge.make parent [bridge] valid.1 valid.2)
    else throw (IO.userError "invalid nested source connector")
  let secondLink ← if valid : [leaf] ≠ [] ∧ bridge ∉ [leaf] then
      pure (AllEdge.make bridge [leaf] valid.1 valid.2)
    else throw (IO.userError "invalid nested source leaf")
  let nestedOwner := OutcomeEdge.make leaf (.text (canonicalJson nestedTool.response)) [] (by simp) (by simp)
  let _ ← DB.PageMap.withWriter (← DB.PageMap.pin path) fun writer => do
    let intern : Persistence.Store.Intern := ⟨writer, ← IO.mkRef {}⟩
    let ids ← [firstLink.relation, secondLink.relation, nestedOwner.relation].mapM intern.root
    Persistence.Store.writeChange writer ⟨ids, [], false⟩
  runtimeCache.set {}
  let nestedSelection := {selection with
    semanticMatcher := some [executable.toString, "semantic-provider-fixture", "retrieval"]}
  let some nestedHandoff ← automaticHandoff nestedSelection "target" [] false |
    throw (IO.userError "nested source entry disappeared")
  IO.FS.writeFile (testRoot / "nested-source-handoff.txt") nestedHandoff.text
  check (nestedHandoff.text.contains (canonicalJson nestedTool.response) &&
      nestedHandoff.text.contains (canonicalToolWork nestedTool) &&
      nestedHandoff.text.contains ("SUPPORT OUTCOME " ++ displayKey nestedOwner.relation) &&
      !nestedHandoff.text.contains ("SEARCH ENTRY OUTCOME " ++ displayKey nestedOwner.relation) &&
      nestedHandoff.text.contains ("STORED ALL " ++ displayKey firstLink.relation) &&
      nestedHandoff.text.contains ("STORED ALL " ++ displayKey secondLink.relation) &&
      nestedHandoff.text.contains ("SHOWN CHILD LINK WORK " ++ displayKey bridge) &&
      !nestedHandoff.text.contains "UNRELATED-TOOL-CACHE-INVENTORY" &&
      !nestedHandoff.blocksCurrent)
    "nested graph traversal lost complete original tool data, its path or source isolation"
  IO.println "PASS semantic tool payload, relevance order, whole-owner budget, and graph-to-body bindings"
  IO.println "PASS semantic entry delivers surrounding All graph and original tool evidence, excludes disconnected overlap"

  -- Reproduce the actual failure: a nominated tool is fully saved, but its
  -- complete original output cannot fit the smaller experiment allowance.
  let largePath := testRoot / "semantic-large-body.egg"
  let _ ← Persistence.create largePath
  let output := "target\n" ++ "\n".intercalate ((List.range 800).map fun line =>
    s!"{line}: 選択済み引数とツールチェーンの根拠🐣 selectPlatform(configuration); forwardArguments(configuration);")
  let largeTool : ToolEvent := {tool with
    useId := "semantic-large-observation"
    response := (Lean.Json.mkObj [("output", .str output)]).compress}
  let largeTurn : PendingTurn := {prior with
    sessionId := "semantic-large", turnId := "semantic-large-turn", tools := [largeTool],
    read := [largePath.toString], write := some largePath.toString}
  let _ ← promote largeTurn largePath
  let base := {selection with
    read := [{name := "large", path := largePath}]
    semanticMatcher := some [executable.toString, "semantic-provider-fixture", "child"]}
  let small ← automaticHandoff base "target" [] false
  check (!(small.any fun message => message.text.contains (canonicalJson largeTool.response)))
    "large-body fixture no longer reproduces whole-owner exclusion at 24000 characters"
  let some large ← automaticHandoff {base with handoffChars := 160000} "target" [] false |
    throw (IO.userError "expanded delivery dropped a nominated large tool")
  check (large.text.contains (canonicalToolWork largeTool) &&
    large.text.contains (canonicalJson largeTool.response) &&
    large.text.length ≤ 160000 && large.text.utf8ByteSize > 48000 &&
    large.text.utf8ByteSize ≤ 640000 &&
    !large.blocksCurrent && large.completed == 0 && large.localUnions == 0)
    "expanded delivery truncated tool evidence, exceeded transport bounds, or invented authority"
  check ((← automaticHandoff {base with handoffChars := 160000} "target"
      large.deliveredGraphs false).isNone)
    "a fully delivered large tool was sent again in the same context epoch"
  let contextual := {base with
    handoffChars := 24000
    semanticMatcher := some [executable.toString, "semantic-provider-fixture", "child-context"]}
  let some completeContext ← automaticHandoff {contextual with handoffChars := 160000}
      "target" [] false |
    throw (IO.userError "needed meaning-ranked context was omitted")
  check (!completeContext.text.contains (canonicalJson largeTool.response) &&
      completeContext.text.contains (canonicalToolWork largeTool) &&
      completeContext.deliveredGraphs.countP (·.startsWith "e:") ≥ 3 &&
      !completeContext.blocksCurrent && completeContext.completed == 0 &&
      (← automaticHandoff {contextual with handoffChars := 160000} "target"
        completeContext.deliveredGraphs false).isNone)
    "spare capacity expanded needed contexts to a whole body, gained authority, or redelivered evidence"
  let some context ← automaticHandoff contextual "target" [] false |
    throw (IO.userError "meaning-ranked result context was omitted")
  let stored := canonicalJson largeTool.response
  let workChars := (canonicalToolWork largeTool).length + 1
  let originalOwner := OutcomeEdge.make (.text (canonicalToolWork largeTool)) (.text stored)
    [nativeOccurrence (.text largeTurn.sessionId) (.text largeTurn.turnId) largeTool]
    (by simp) (by simp [maxOutcomeObservations])
  let ranges := deliveredEvidenceRanges originalOwner stored context.deliveredGraphs
  check (!ranges.isEmpty) "context receipts have no exact original source owner"
  for index in [3, 13, 27] do
    let center := index * 384 + 256 - workChars
    for point in [center - 128, center, center + 128] do
      check (ranges.any fun range => decide (range.covers point))
        "flexible context omitted the middle of an original nominated meaning cue"
  check (context.text.contains "forwardArguments(configuration)" &&
      context.text.contains (canonicalToolWork largeTool) &&
      context.text.contains "ORIGINAL CHARS" &&
      context.text.contains "-> EVIDENCE")
    "partial contexts lost source neighbors, the command or the graph binding"
  check (context.text.contains largeTurn.finalMessage.get!)
    "a nominated answer was shortened by tool-context rendering"
  check (
      !context.text.contains stored &&
      context.text.length ≤ contextual.handoffChars)
    "partial contexts included an entire oversized original result"
  check (!context.blocksCurrent && context.completed == 0 && context.localUnions == 0)
    "partial tool contexts invented native completion or Union authority"
  check (context.deliveredGraphs.countP (·.startsWith "e:") ≥ 3)
    "partial contexts lost distinct source-range receipts"
  -- A flexible subsequent packet may fit another original interval. It must
  -- add fresh positions and retain its advisory status, never repeat bytes.
  if let some next ← automaticHandoff contextual "target" context.deliveredGraphs false then
    let fresh := deliveredEvidenceRanges originalOwner stored next.deliveredGraphs
    check (!fresh.isEmpty && !next.blocksCurrent && next.completed == 0 && next.localUnions == 0 &&
      next.text.length ≤ contextual.handoffChars)
      "another flexible packet had no original progress, exceeded its bound or gained authority"
    for part in fresh do
      check (ranges.all fun prior => part.stop ≤ prior.start || prior.stop ≤ part.start)
        "a flexible subsequent packet repeated previously delivered source positions"
  -- Every returned position must have a typed owner in this request. A bad
  -- final response is rejected even when it never asked to read source bytes.
  let document : Persistence.Store.SearchDocument := {
    owner := 3, work := 2, windows := ["zero", "one"]}
  let valid := SemanticMatcher.indexedNominations [document]
    {related := [0], ranked := [0], evidence := [⟨0, [1, 0]⟩]}
  check (valid.toOption.any fun choices => choices.map (·.indices) == [[1, 0]])
    "typed nomination reordered meaning-ranked positions"
  for indices in [[2], [0, 0], List.range 33] do
    check ((SemanticMatcher.indexedNominations [document]
      {related := [0], ranked := [0], evidence := [⟨0, indices⟩]}).toOption.isNone)
      "foreign, repeated or unbounded evidence positions acquired a graph owner"
  let directory := [document, {document with owner := 4}, {document with owner := 5}]
  check ((SemanticMatcher.IndexedOrder.check? directory [2, 0, 1]).isSome)
    "a complete numerical neighborhood order was rejected"
  for indices in [[0, 1], [0, 1, 3], [0, 0, 2], [0, 1, 2, 2]] do
    check ((SemanticMatcher.IndexedOrder.check? directory indices).isNone)
      "a missing, foreign, repeated or oversized ranking acquired corpus ownership"
  check ((Persistence.Store.rankSupportDocuments directory [5, 3, 4]).map (·.owner) == [5, 3, 4])
    "neighbor bodies were read in save order instead of the current evidence order"
  let mixedDirectory := [document, {document with owner := 4, work := 40},
    {document with owner := 5, work := 50}]
  let invertedFamilies := Std.HashMap.ofList [(document.work, 0), (40, 1), (50, 2)]
  check ((Persistence.Store.rankSupportDocuments mixedDirectory [5, 3, 4] invertedFamilies).map
      (·.owner) == [5, 3, 4])
    "an old source family consumed hydration before a more relevant original observation"
  let prior : IndexedSemanticNominations := {durable := [3], durableRanking := [3, 4, 5]}
  check (prior.memoIdentity != {prior with durableRanking := [3, 5, 4]}.memoIdentity)
    "changed peripheral ranking reused an old handoff dependency identity"
  IO.println "PASS typed meaning-ranked original contexts, adjacent evidence, graph ownership and non-repetition"
  let manifest ← IO.ofExcept (Lean.Json.parse Eggshell.Install.hooksManifest)
  let hooks := manifest.getObjValD "hooks"
  for event in ["UserPromptSubmit", "PreToolUse", "PostToolUse"] do
    let entries ← IO.ofExcept (Lean.fromJson? (hooks.getObjValD event) : Except String (List Lean.Json))
    for entry in entries do
      let commands ← IO.ofExcept (entry.getObjValAs? (List Lean.Json) "hooks")
      for command in commands do
        check (command.getObjValD "additionalContextLimit" == Lean.toJson Config.nativeHandoffBytes)
          "installed hook limit differs from the public transport bound"
  check (({name := "default"} : Config.Profile).handoffChars == 120000)
    "default handoff budget differs from the public configuration"
  check (Config.nativeHandoffBytes == 128000)
    "native fitting budget differs from the installed transport limit"
  let some byteLimited ← automaticHandoff
      {contextual with handoffChars := 120000, handoffBytes := some Config.nativeHandoffBytes}
      "target" [] false |
    throw (IO.userError "UTF-8 transport fitting discarded all owned contexts")
  for part in byteLimited.packet.toList.flatMap (·.parts) do
    if let some context := part.context then
      check ((context.fragments.zip (context.fragments.drop 1)).all
          (fun pair => pair.1.first ≤ pair.2.first))
        "the actual graph handoff shuffled original code/prose observations after selection"
  check (byteLimited.text.utf8ByteSize ≤ Config.nativeHandoffBytes &&
      byteLimited.text.contains (canonicalToolWork largeTool) &&
      byteLimited.text.contains "ORIGINAL CHARS" &&
      byteLimited.deliveredGraphs.any (·.startsWith "e:") &&
      !byteLimited.blocksCurrent && byteLimited.completed == 0)
    "native byte fitting truncated an original tool, lost its ownership or invented authority"
  check ((byteLimited.text.splitOn "ORIGINAL CHARS [").length ≥ 4 &&
      !byteLimited.text.contains (canonicalJson largeTool.response))
    "flexible native allowance lost a nominated context or expanded to the whole original tool body"
  let peripheral := {contextual with
    handoffChars := 160000
    semanticMatcher := some [executable.toString, "semantic-provider-fixture", "parent-context"]}
  let some peripheralContext ← automaticHandoff peripheral "target" [] false |
    throw (IO.userError "a non-entry source owner lost its needed context")
  check (peripheralContext.text.contains "SUPPORT OUTCOME" &&
      peripheralContext.text.contains (canonicalToolWork largeTool) &&
      peripheralContext.text.contains "STORED ALL" &&
      peripheralContext.text.contains "ORIGINAL CHARS" &&
      peripheralContext.deliveredGraphs.countP (·.startsWith "e:") ≥ 3 &&
      !peripheralContext.text.contains (canonicalJson largeTool.response) &&
      !peripheralContext.blocksCurrent && peripheralContext.completed == 0 &&
      peripheralContext.sourceCheckpoints.isEmpty &&
      (← automaticHandoff peripheral "target" peripheralContext.deliveredGraphs false).isNone)
    "surrounding context lost original graph paths, expanded to a whole body, gained authority or repeated"
  let some peripheralExpanded ← automaticHandoff {peripheral with handoffChars := 320000}
      "target" [] false | throw (IO.userError "expanded graph context vanished")
  let expandedRanges := deliveredEvidenceRanges originalOwner stored peripheralExpanded.deliveredGraphs
  for index in [3, 13, 27] do
    let center := index * 384 + 256 - workChars
    check (expandedRanges.any fun range => decide (range.covers center))
      "a larger graph-neighbor allowance lost an original meaning-selected cue"
  check (!peripheralExpanded.text.contains stored && !peripheralExpanded.blocksCurrent &&
      peripheralExpanded.completed == 0 && peripheralExpanded.sourceCheckpoints.isEmpty)
    "expanding a neighbor's context included the whole body or changed advisory evidence into control"
  IO.println "PASS public delivery limits, Unicode tool data, advisory authority, and non-repetition"

  let plain := "target\n" ++ "\n".intercalate ((List.range 350).map fun index =>
    s!"{index}\tconst char *s = \"\\n literal, 日本語🐣\"; forwardArguments(configuration);")
  let encoded := (Lean.Json.str plain).compress
  let some decoded := decodedToolText? encoded |
    throw (IO.userError "canonical native string could not be decoded")
  check (decoded.text == plain && (Lean.Json.str decoded.text).compress == encoded &&
      (decodedToolText? r#""\u0061""#).isNone &&
      (decodedToolText? largeTool.response).isNone)
    "string display accepted a changed encoding or erased object fields"
  for center in [0, 1030, 6147, 16385, encoded.length] do
    let some requested := EvidenceRange.around? encoded center |
      throw (IO.userError "readable evidence fixture has no original range")
    let .decoded evidence := EvidenceView.fromRange (some decoded) requested |
      throw (IO.userError "canonical JSON token boundaries failed context decoding")
    check (requested.start ≤ evidence.original.start && evidence.original.stop ≤ requested.stop &&
        evidence.content.text.contains "\\n literal" && evidence.content.text.contains "日本語🐣" &&
        evidence.content.text.contains "\n" &&
        encodedTextBody evidence.content.text == evidence.original.text)
      "readable context changed literal escapes, Unicode, source bytes, or selected range"
  let readablePath := testRoot / "semantic-readable-body.egg"
  let _ ← Persistence.create readablePath
  let readableTurn := {largeTurn with
    sessionId := "semantic-readable", turnId := "semantic-readable-turn"
    write := some readablePath.toString, read := [readablePath.toString]
    tools := [{tool with response := encoded, useId := "readable-body-observation"}]}
  let _ ← promote readableTurn readablePath
  let readableSelection := {contextual with read := [{name := "readable", path := readablePath}]}
  let some readableContext ← automaticHandoff readableSelection "target" [] false |
    throw (IO.userError "readable tool context was omitted")
  let readableAgain ← automaticHandoff readableSelection "target" readableContext.deliveredGraphs false
  check (readableContext.text.contains "DECODED JSON STRING DATA" &&
      readableContext.text.contains "\\n literal" &&
      readableContext.text.contains "日本語🐣" &&
      readableContext.deliveredGraphs.countP (·.startsWith "e:") ≥ 3 &&
      readableAgain.isNone)
    s!"decoded context lost data, claimed whole delivery, or was redelivered: decoded={readableContext.text.contains "DECODED JSON STRING DATA"} literal={readableContext.text.contains "\\n literal"} unicode={readableContext.text.contains "日本語🐣"} ranges={readableContext.deliveredGraphs.countP (·.startsWith "e:")}"
  let some readableFull ← automaticHandoff
      {readableSelection with
        handoffChars := 160000
        semanticMatcher := base.semanticMatcher} "target" [] false |
    throw (IO.userError "readable complete tool was omitted")
  check (readableFull.text.contains plain && !readableFull.text.contains encoded &&
      !readableFull.blocksCurrent && readableFull.completed == 0)
    "a full native string retained JSON escapes or gained completion authority"
  IO.println "PASS decoded original tool data, exact reencoding, occurrence ownership and non-repetition"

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
public import tests.unit.EngineTests

@[expose] public section

open Eggshell Eggshell.Plugin Eggshell.TestOracle

def runTests : IO UInt32 := do
  try
    let some dataRoot ← IO.getEnv "EGGSHELL_DATA_ROOT" |
      throw (IO.userError "tests require an isolated EGGSHELL_DATA_ROOT")
    let home := (← IO.getEnv "HOME").getD ""
    let root := System.FilePath.mk dataRoot
    check (root.isAbsolute)
      "tests require an absolute EGGSHELL_DATA_ROOT"
    check (root.normalize != System.FilePath.mk home /
        ".local" / "share" / "eggshell" / "plugin")
      "tests refuse to use the default Eggshell data directory"
    clean
    -- Native process, keyed retrieval, and original delivery checks run in
    -- their dedicated release suites against the installed protocol.
    testStreamingNormalizer
    Eggshell.Blake3Fixtures.run
    Eggshell.MemoReplayTests.run (testRoot / "memo-replay")
    Eggshell.EqualityDependencyTests.run
    Eggshell.SourceEvidenceTests.run
    Eggshell.SourceObservationTests.run
    testRootReachTraversal
    testStreamingSourceParts
    testDemandFrequencies
    Eggshell.PageDBTests.workFirst
    testContextQueryReuse
    testContextUnitIndex
    testNativeWorkUnits
    testIncrementalSearch
    testSignatureDependencies
    testGeneralCongruenceMemo
    testGeneratedCongruence
    testFrequencyDelta
    testLexicalFrequencyDelta
    testIndexedNumericalWindows
    testDatabaseVectorCaches
    testIndependentProviderBoundary
    testIndexedEvidenceFocus
    testObservedRefocus
    testRankingDelta
    testPersistenceDag
    testPrivateStorage
    testAuthorityPathBoundaries
    testLocalUnion
    testSearchAdmission
    testParallelSearchAdmission
    IO.FS.withTempDir Eggshell.TimeoutRecoveryTests.coldEncoder
    IO.FS.withTempDir Eggshell.WarmTests.concurrentPreparation
    Eggshell.ReadOnlyCacheTests.run
    testConcurrentPromotion
    testUnionSuppression
    testUnionDeltaIO
    testConfig
    testProjectInit
    testMiniLMDefault
    testMatcherScale
    testPluginBundle
    testInstallerOwnership
    testDaemonConcurrency
    testLifecycle
    Worker.shutdown
    pure 0
  catch error =>
    Worker.shutdown
    IO.eprintln s!"FAIL {error}"
    pure 1

def main (arguments : List String) : IO UInt32 :=
  match arguments with
  | ["readonly-cache-tests"] => do
      Eggshell.ReadOnlyCacheTests.run
      Worker.shutdown
      pure 0
  | ["source-evidence-tests"] => do
      Eggshell.SourceEvidenceTests.run
      pure 0
  | ["source-observation-tests"] => do
      Eggshell.SourceObservationTests.run
      pure 0
  | ["normalizer-tests"] => do
      testStreamingNormalizer
      pure 0
  | ["database-cache-tests"] => do
      testDatabaseVectorCaches
      Worker.shutdown
      pure 0
  | ["database-index-tests"] => do
      Eggshell.DatabaseIndexTests.run
      Worker.shutdown
      pure 0
  | ["queued-publication-load", rows] => do
      let some count := rows.toNat? | throw (IO.userError "expected rows per publication")
      IO.FS.withTempDir (Eggshell.TimeoutRecoveryTests.preparedTickets count)
      pure 0
  | ["cold-encoder-test"] => IO.FS.withTempDir Eggshell.TimeoutRecoveryTests.coldEncoder *> pure 0
  | ["timeout-recovery-tests"] => do
      Eggshell.TimeoutRecoveryTests.expiredExitedWorker
      IO.FS.withTempDir Eggshell.TimeoutRecoveryTests.publication
      IO.FS.withTempDir (Eggshell.TimeoutRecoveryTests.preparedTickets 96)
      IO.FS.withTempDir Eggshell.TimeoutRecoveryTests.parallelScores
      pure 0
  | ["warm-tests"] => do
      Eggshell.WarmTests.run
      pure 0
  | ["concurrent-preparation-tests"] =>
      IO.FS.withTempDir Eggshell.WarmTests.concurrentPreparation *> pure 0
  | ["semantic-deadline-tests"] => do
      Eggshell.SemanticDeadlineTests.run
      Worker.shutdown
      pure 0
  | ["keyed-search-provider", "test-deadline", mode, root] => Eggshell.SemanticDeadlineTests.provider mode (.mk root)
  | ["semantic-deadline-provider", mode, root] =>
      Eggshell.SemanticDeadlineTests.provider mode (.mk root)
  | ["database-index-provider", root] => Eggshell.DatabaseIndexTests.provider (.mk root)
  | ["normalizer-timing", mode] => normalizerTiming mode
  | ["root-reach-tests"] => do
      testRootReachTraversal
      pure 0
  | ["root-reach-timing", mode] => rootReachTiming mode
  | ["source-parts-tests"] => do
      testStreamingSourceParts
      pure 0
  | ["demand-frequency-tests"] => do
      testDemandFrequencies
      Eggshell.PageDBTests.workFirst
      pure 0
  | ["context-query-tests"] => do
      testContextQueryReuse
      testDemandFrequencies
      pure 0
  | ["lazy-normalization-tests"] => do
      testLazyNormalization
      pure 0
  | ["context-query-timing", mode] => contextQueryTiming mode
  | ["context-unit-tests"] => do
      testContextUnitIndex
      pure 0
  | ["context-cold-process", mode, path] => contextColdProcess mode path
  | ["context-replay-timing"] => contextReplayTiming
  | ["context-replay-tests"] => do
      testContextReplay
      pure 0
  | ["context-queue-tests"] => do
      testContextQueue
      pure 0
  | ["context-unit-timing", mode] => contextUnitTiming mode
  | ["source-parts-timing", mode] => sourcePartsTiming mode
  | ["source-part-demand-timing", mode] => sourcePartDemandTiming mode
  | "search-provider" :: args => SearchProvider.run args
  | "keyed-search-provider" :: args => KeyedSearchProvider.run args
  | "independent-search-provider" :: args => SearchProvider.run args
  | ["indexed-pull-provider-fixture", mode] => indexedPullProviderFixture mode
  | ["indexed-evidence-provider-fixture"] => indexedEvidenceProviderFixture
  | ["indexed-evidence-focus-tests"] => do
      testIndexedEvidenceFocus
      testObservedRefocus
      pure 0
  | ["refocus-provider-fixture"] => refocusProviderFixture
  | ["codex-worker", role] => Worker.run role
  | ["codex-publication-daemon"] => Plugin.Publication.Service.run
  | ["codex-numerical-daemon", model, models, python] =>
      Numerical.serve ⟨model, .mk models, .mk python, .encoder⟩
  | ["codex-projection-daemon", model, models, python] =>
      Numerical.serve ⟨model, .mk models, .mk python, .projections⟩
  | ["codex-numerical-client", model, models, python] =>
      Numerical.proxy ⟨model, .mk models, .mk python, .encoder⟩
  | ["codex-daemon", session] => Plugin.Daemon.run session
  | ["codex-rpc", kind] =>
      if kind.startsWith "stalled-rpc:" then
        stalledPipePeer (.mk (kind.drop "stalled-rpc:".length).copy)
      else Plugin.Daemon.rpcClient kind
  | ["codex-hook"] => Plugin.Daemon.hookClient
  | ["codex-hook", "fast"] => Plugin.Daemon.hookClient true
  | ["codex-hook-child", deadline, receipt] => do
      let some deadline := deadline.toNat? | return 1
      Plugin.Daemon.hookProcess deadline receipt
  | ["semantic-provider-fixture", "retrieval"] => semanticProviderFixture
  | ["semantic-provider-fixture", "empty"] => semanticProviderFixture 0 none none [] false
  | ["semantic-provider-fixture", "child"] => semanticProviderFixture 1
  | ["semantic-provider-fixture", "child-after-two-parents"] => semanticProviderFixture 2
  | ["semantic-provider-fixture", "child-context"] => semanticProviderFixture 1 none none [3, 13, 27]
  | ["semantic-provider-fixture", "parent-context"] => semanticProviderFixture 1 none none [3, 13, 27] true (some [0])
  | ["semantic-provider-fixture", "retry-index", marker] =>
      semanticProviderFixture 0 (some (.mk marker))
  | ["semantic-provider-fixture", "batch-index", log] =>
      semanticProviderFixture 0 none (some (.mk log))
  | ["semantic-provider-fixture", "batch-index", log, release] =>
      semanticProviderFixture 0 none (some (.mk log)) (indexRelease := some (.mk release))
  | ["semantic-lane-holder", "search", ready, release] =>
      semanticLaneHolder .search (.mk ready) (.mk release)
  | ["semantic-lane-holder", "index", ready, release] =>
      semanticLaneHolder .index (.mk ready) (.mk release)
  | ["delivery-reconciliation-tests"] => do
      testRetainedContextExtension
      testDeliveryReconciliation
      pure 0
  | ["rpc-deadline-tests"] => do
      testNativeRpcDeadline
      pure 0
  | ["handoff-delivery-tests"] => do
      clean
      testSemanticEvidenceDelivery
      Worker.shutdown
      pure 0
  | ["flexible-context-tests"] => do
      testFlexibleContextAllocation
      pure 0
  | ["search-admission-tests"] => do
      testSearchAdmission
      testParallelSearchAdmission
      pure 0
  | ["page-db-tests"] => do
      Eggshell.PageDBTests.outcomeCompilation
      Eggshell.PageDBTests.pinnedNodeReader
      Eggshell.PageDBTests.topologyNodeReader
      Eggshell.PageDBTests.indexedSelection
      Eggshell.PageDBTests.rows
      Eggshell.PageDBTests.directories
      Eggshell.PageDBTests.frames
      Eggshell.PageDBTests.terms
      Eggshell.PageDBTests.workSurfaces
      Eggshell.PageDBTests.workFirst
      Eggshell.PageDBTests.indexedGeneral
      Eggshell.PageDBTests.semanticCatalogue
      Eggshell.PageDBTests.federatedSearch
      Eggshell.PageDBTests.canonicalFederation
      Eggshell.PageDBTests.rankDirectory
      Eggshell.PageDBTests.selectionReplay
      Eggshell.PageDBTests.rankMemo
      Eggshell.PageDBTests.saturationMemo
      Eggshell.PageDBTests.demandMemo
      Eggshell.PageDBTests.semanticDemandMemo
      Eggshell.PageDBTests.readDependencies
      Eggshell.PageDBTests.publicationSeal
      Eggshell.PageDBTests.chunkDelta
      Eggshell.PageDBTests.retractions
      pure 0
  | ["pinned-node-reader-tests"] => do
      Eggshell.PageDBTests.pinnedNodeReader
      pure 0
  | ["rank-directory-tests"] => do
      Eggshell.PageDBTests.rankDirectory
      pure 0
  | ["selection-replay-tests"] => do
      Eggshell.PageDBTests.selectionReplay
      pure 0
  | ["topology-reader-tests"] => do
      Eggshell.PageDBTests.topologyNodeReader
      pure 0
  | ["outcome-compilation-tests"] => do
      Eggshell.PageDBTests.outcomeCompilation
      pure 0
  | ["outcome-compilation-timing", mode] => Eggshell.PageDBTests.outcomeCompileTiming mode
  | ["indexed-selection-tests"] => do
      Eggshell.PageDBTests.indexedSelection
      pure 0
  | ["semantic-catalogue-tests"] => do
      Eggshell.PageDBTests.semanticCatalogue
      pure 0
  | ["federated-search-tests"] => do
      Eggshell.PageDBTests.federatedSearch
      pure 0
  | ["canonical-federation-tests"] => do
      Eggshell.PageDBTests.canonicalFederation
      pure 0
  | ["saturation-memo-tests"] => do
      Eggshell.PageDBTests.saturationMemo
      pure 0
  | ["discovery-checkpoint-tests"] => do
      Eggshell.PageDBTests.discoveryCheckpoint
      pure 0
  | ["indexed-numerical-tests"] => do
      testIndexedNumericalWindows
      pure 0
  | ["cache-reclaim-tests"] => do
      Eggshell.ReadOnlyCacheTests.reclaimTests
      pure 0
  | ["independent-provider-tests"] => do
      testIndependentProviderBoundary
      Eggshell.PageDBTests.semanticCatalogue
      pure 0
  | ["indexed-query-timing", path, cache, input] => do
      indexedQueryTiming (.mk path) (.mk cache) (.mk input)
      pure 0
  | ["hook-lifecycle-tests"] => do
      testHooks
      testDaemonConcurrency
      testLifecycle
      pure 0
  | ["work-first-tests"] => do
      Eggshell.PageDBTests.workFirst
      pure 0
  | ["work-surface-tests"] => do
      Eggshell.PageDBTests.workSurfaces
      pure 0
  | ["support-work-index-tests"] => do
      Eggshell.PageDBTests.supportWorkIndex
      pure 0
  | ["all-parent-index-tests"] => do
      Eggshell.PageDBTests.allParentIndex
      pure 0
  | ["quotient-child-role-tests"] => do
      Eggshell.PageDBTests.quotientChildRole
      pure 0
  | ["demand-topology-tests"] => do
      Eggshell.PageDBTests.demandTopology
      pure 0
  | ["indexed-general-tests"] => do
      Eggshell.PageDBTests.indexedGeneral
      pure 0
  | ["read-dependency-tests"] => do
      Eggshell.PageDBTests.readDependencies
      pure 0
  | ["payload-dependency-tests"] => do
      Eggshell.PageDBTests.payloadDependencies
      pure 0
  | ["body-prefix-tests"] => do
      Eggshell.PageDBTests.bodyPrefixDependencies
      pure 0
  | ["read-trace-index-tests"] => do
      Eggshell.PageDBTests.readTraceIndex
      IO.println "PASS indexed complete dependency capture, collisions, corrections, negative ranges and permanent overflow"
      pure 0
  | ["immutable-dependency-tests"] => do
      Eggshell.PageDBTests.immutableDependencies
      IO.println "PASS compact persisted body dependencies, foreign identity, append/recovery, corruption and truncation"
      pure 0
  | ["semantic-demand-tests"] => do
      Eggshell.PageDBTests.semanticDemandMemo
      pure 0
  | ["llvm-db-tests", seed, target] => do
      Eggshell.PageDBTests.llvm (.mk seed) (.mk target)
      pure 0
  | ["frequency-delta-tests"] => do
      testFrequencyDelta
      testLexicalFrequencyDelta
      testRankingDelta
      pure 0
  | ["general-congruence-tests"] => do
      testSignatureDependencies
      testGeneralCongruenceMemo
      testGeneratedCongruence
      testGeneralCongruencePerformance
      pure 0
  | ["signature-dependency-tests"] => do
      testSignatureDependencies
      testGeneralCongruenceMemo
      pure 0
  | ["signature-dependency-timing"] => do
      testSignatureDependencyPerformance
      pure 0
  | ["generated-congruence-tests"] => do
      testGeneratedCongruence
      pure 0
  | ["frequency-performance"] => do
      testFrequencyPerformance
      pure 0
  | ["ranking-performance"] => do
      testRankingPerformance
      pure 0
  | ["adaptive-ranking-performance"] => do
      Eggshell.PageDBTests.rankPerformance
      pure 0
  | ["stalled-semantic-provider", ready] => stalledPipePeer (.mk ready)
  | ["controlled-search-provider", root] => controlledSearchProvider (.mk root)
  | ["observed-search-provider", root] => observedSearchProvider (.mk root)
  | ["observed-focus-provider", root] => observedFocusProvider (.mk root)
  | _ => runTests

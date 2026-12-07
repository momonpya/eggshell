import Lake

open Lake DSL

package eggshell where
  leanOptions := #[⟨`warningAsError, true⟩]

target storageSyncObject pkg : System.FilePath := do
  let src ← inputFile (pkg.dir / "Eggshell" / "Storage" / "sync.c") true
  buildO (pkg.buildDir / "storage-sync.o") src #[] #["-fPIC", "-I", (← getLeanIncludeDir).toString] "cc"

extern_lib storage_sync pkg := do
  buildStaticLib (pkg.staticLibDir / nameToStaticLib "storage_sync") #[← storageSyncObject.fetch]

-- Lean embeds this boundary in MiniLM. Track its bytes so a normal incremental
-- build cannot silently keep an older numerical implementation.
target embeddingSource pkg : System.FilePath :=
  inputFile (pkg.dir / "runtime" / "embedding.py") true

target blockScoreSource pkg : System.FilePath :=
  inputFile (pkg.dir / "runtime" / "block_score.py") true

-- The index embeds its producer's bytes without importing that producer.
-- Track the file explicitly so a normal build cannot retain an old key.
target synapseBuildSource pkg : System.FilePath :=
  inputFile (pkg.dir / "Eggshell" / "SynapseBuild.lean") true

target synapseLiveSource pkg : System.FilePath :=
  inputFile (pkg.dir / "Eggshell" / "SynapseLive.lean") true

lean_lib Eggshell where
  extraDepTargets := #[`embeddingSource, `blockScoreSource, `synapseBuildSource, `synapseLiveSource]

lean_lib RetrievalSupport where
  roots := #[`BoundedSample, `PartitionBuild, `PartitionDelta,
    `ProjectionCache, `ProjectionCursor, `ProjectionRetention,
    `SourceCatalogue, `VectorPartition, `tools.BudgetPlan,
    `tools.BoundedRowSearch, `tools.ClosedCoverage, `tools.DeferredCoverage, `tools.DirectoryReads,
    `tools.ExactLazyMemo, `tools.ExactMemo, `tools.FirstIndex,
    `tools.FocusWindows, `tools.IdentifierParts, `tools.IndexedCharacters,
    `tools.KeyedOverride, `tools.OwnedRows, `tools.OwnerProjection,
    `tools.PairDecisions, `tools.PreparedIdentity, `tools.QueryLiterals, `tools.RetrievalGrams,
    `tools.RetrievalIndex, `tools.ScalarWidthIndex, `tools.SharedCoverage, `tools.SourceWindow,
    `tools.KeyPostings, `tools.SelectionBudget, `tools.SelectionRating, `tools.StableWinnerIndex,
    `tools.StableWinnerLaws, `tools.VerifiedWinnerCoverage, `tools.WinnerCache, `tools.WinnerEntries,
    `tools.WinnerRatings, `tools.WinnerSearch, `tools.WinnerUpdates,
    `tools.WindowCentroid]

lean_lib PageDBTestSupport where
  roots := #[`tests.PageDBTests, `tests.FullSearchOracle, `tests.SearchMemo, `tests.CorpusCache,
    `tests.SourceEvidenceTests, `tests.SourceObservationTests, `tests.EqualityDependencyTests,
    `tests.DatabaseIndexTests, `tests.WarmTests, `tests.SemanticDeadlineTests, `tests.ReadOnlyCacheTests,
    `tests.KernelFixtures, `tests.MatcherFixtures, `tests.Blake3Fixtures, `tests.ProofBoundaryAudit,
    `tests.MemoReplayTests]

@[default_target]
lean_exe eggshell where
  root := `Main

lean_exe eggshell_tests where
  root := `TestMain

lean_exe eggshell_package where
  root := `tools.Package

lean_exe search_tests where
  root := `tests.SearchTests

lean_exe setup_package_tests where
  root := `tests.SetupPackageTests

lean_exe lifecycle_tests where
  root := `tests.LifecycleTests

lean_exe equality_dependency_tests where
  root := `tests.EqualityDependencyMain

lean_exe eggshell_render where
  root := `tools.Render

lean_exe semantic_latency where
  root := `tools.SemanticLatency

lean_exe proof_fixture_tests where
  root := `tests.ProofFixtureMain

lean_exe memo_replay_tests where
  root := `tests.MemoReplayMain

lean_exe synapse_tests where
  root := `tests.SynapseTests

lean_exe project_read_trial where
  root := `tests.ProjectReadTrial

lean_lib StudyModules where
  roots := #[`tools.research.ArtifactHash, `tools.research.ResourceGuard, `tools.research.StudyEnvironment,
    `tools.research.StudyTransport, `tools.research.StudyAccounting, `tools.research.FederationOrderReference,
    `tools.research.StudyHistory, `tools.research.StudyRuntime]

lean_exe llvm_study where
  root := `tools.research.LLVMStudy

lean_exe llvm_seed_evidence where
  root := `tools.research.LLVMSeedEvidence

lean_exe study_history where
  root := `tools.research.StudyHistoryMain

lean_exe prepare_consumed_windows where
  root := `tools.research.PrepareConsumedWindows

lean_exe prepare_consumer_aliases where
  root := `tools.research.PrepareConsumerAliases

lean_exe prepare_observed_line_bindings where
  root := `tools.research.PrepareObservedLineBindings

lean_exe observed_line_delivery_audit where
  root := `tools.research.ObservedLineDeliveryAudit

lean_exe recorded_citation_audit where
  root := `tools.research.RecordedCitationAudit

lean_exe alternative_entry_comparison where
  root := `tools.research.AlternativeEntryComparison

lean_exe observed_call_study where
  root := `tools.research.ObservedCallStudy

lean_exe evidence_corridor where
  root := `tools.research.EvidenceCorridor

lean_exe inquiry_call_checks where
  root := `tools.research.InquiryCallChecks

lean_exe project_operation_checks where
  root := `tools.research.ProjectOperationChecks

lean_exe preserved_first_packet where
  root := `tools.research.PreservedFirstPacket

lean_exe llvm_first_hook where
  root := `tools.research.LLVMFirstHook

lean_exe source_holdout where
  root := `tools.research.SourceHoldout

lean_exe native_output_holdout where
  root := `tools.research.NativeOutputHoldout

lean_exe local_judgment_probe where
  root := `tools.research.LocalJudgmentProbe

lean_exe paired_judgment where
  root := `tools.research.PairedJudgment

lean_exe local_causal_judgment where
  root := `tools.research.LocalCausalJudgment

lean_exe packet_answer_trial where
  root := `tools.research.PacketAnswerTrial

lean_exe inquiry_routing where
  root := `tools.research.InquiryRouting

lean_exe federation_order_checks where
  root := `tools.research.FederationOrderChecks

lean_exe keyed_source_delta_tests where
  root := `tests.KeyedSourceDeltaTests

lean_exe synapse_extraction_tests where
  root := `tests.SynapseExtractionTests

lean_exe synapse_extract where
  root := `tools.SynapseExtract

lean_exe synapse_replay where
  root := `tools.SynapseReplay

lean_exe synapse_index_tests where
  root := `tests.SynapseIndexTests

lean_exe synapse_index_probe where
  root := `tools.SynapseIndexProbe

lean_exe synapse_build_tests where
  root := `tests.SynapseBuildTests

lean_exe synapse_warm where
  root := `tools.SynapseWarm

lean_exe synapse_journal_tests where
  root := `tests.SynapseJournalTests

lean_exe journal_replay_audit where
  root := `tools.research.JournalReplayAudit

lean_exe synapse_journal_concurrency_tests where
  root := `tests.SynapseJournalConcurrencyTests

lean_exe service_stdio_tests where
  root := `tests.ServiceStdioTests

lean_exe synapse_provenance_tests where
  root := `tests.SynapseProvenanceTests

lean_exe synapse_recommend_tests where
  root := `tests.SynapseRecommendTests

lean_lib ForwardEvidenceSupport where
  roots := #[`tools.RetrievalCategories, `tools.research.CitationRows, `tools.research.ForwardEvidence,
    `tools.research.RequiredDelivery, `tools.research.OriginalEvidence, `tools.research.RepeatedSourceRuns,
    `tools.research.EvidenceGaps,
    `tools.research.EdgeSourceIntersection, `tools.research.ConsumerResultPassages,
    `tools.research.RawPacketFit, `tools.research.ObservedControlEvidence,
    `tools.research.RegionSimilarity, `tools.research.WitnessedFileCover,
    `tools.research.ObservedOptionInventory, `tools.research.InvestigationTransitions]

lean_exe forward_evidence_check where
  root := `tools.research.ForwardEvidenceCheck

lean_exe frozen_synaptic_evidence where
  root := `tools.research.FrozenSynapticEvidence

lean_exe shared_claim_evidence where
  root := `tools.research.SharedClaimEvidence

lean_exe synapse_output_delivery_tests where
  root := `tests.SynapseOutputDeliveryTests

lean_exe source_block_completion where
  root := `tools.research.SourceBlockCompletion

lean_exe direct_frame_coverage where
  root := `tools.research.DirectFrameCoverage

lean_exe source_block_publication_tests where
  root := `tests.SourceBlockPublicationTests

lean_exe source_name_index_tests where
  root := `tests.SourceNameIndexTests

lean_exe turn_publication_checks where
  root := `tools.research.TurnPublicationChecks

lean_exe compare_shared_packets where
  root := `tools.research.CompareSharedPackets

lean_exe pinned_journal_warm where
  root := `tools.research.PinnedJournalWarm

lean_exe producer_use_index where
  root := `tools.research.ProducerUseIndex

lean_exe source_class_paths where
  root := `tools.research.SourceClassPaths

lean_exe checked_work_class_control where
  srcDir := "tools/research/work-class-lookup/tools/research"
  root := `WorkClassAudit

lean_exe checked_subject_control where
  root := `tests.SynapseSubjectTests

lean_exe prepare_middle_ranges where
  root := `tools.research.PrepareMiddleRanges

lean_exe observed_contrast_trial where
  root := `tools.research.ObservedContrastTrial

lean_exe contrast_reach where
  root := `tools.research.ContrastReach

lean_exe observed_read_refinements where
  root := `tools.research.ObservedReadRefinements

lean_exe prepare_observed_option_state where
  root := `tools.research.PrepareObservedOptionState

lean_exe observed_option_reach where
  root := `tools.research.ObservedOptionReach

lean_exe observed_spelling_bridge where
  root := `tools.research.ObservedSpellingBridge

lean_exe printed_spelling_offers where
  root := `tools.research.PrintedSpellingOffers

lean_exe prepare_spelling_bridge where
  root := `tools.research.PrepareSpellingBridge

lean_exe prepare_operation_sites where
  root := `tools.research.PrepareOperationSites

lean_exe semantic_operation_rank where
  root := `tools.research.SemanticOperationRank

lean_exe receiver_uses where
  root := `tools.research.ReceiverUses

lean_exe numerical_lifecycle_checks where
  root := `tools.research.NumericalLifecycleChecks

lean_exe pinned_root_read_checks where
  root := `tools.research.PinnedRootReadChecks

lean_exe first_packet_timeline where
  root := `tools.research.FirstPacketTimeline

lean_exe read_only_preparation_checks where
  root := `tools.research.ReadOnlyPreparationChecks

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

target embeddingRequirements pkg : System.FilePath :=
  inputFile (pkg.dir / "runtime" / "requirements.lock") true

target blockScoreSource pkg : System.FilePath :=
  inputFile (pkg.dir / "runtime" / "block_score.py") true

-- The index embeds its producer's bytes without importing that producer.
-- Track the file explicitly so a normal build cannot retain an old key.
target synapseBuildSource pkg : System.FilePath :=
  inputFile (pkg.dir / "Eggshell/Retrieval/Synapses/SynapseBuild.lean") true

target synapseLiveSource pkg : System.FilePath :=
  inputFile (pkg.dir / "Eggshell/Retrieval/Synapses/SynapseLive.lean") true

target pluginManifestSource pkg : System.FilePath :=
  inputFile (pkg.dir / "plugins/eggshell/.codex-plugin/plugin.json") true

target hooksManifestSource pkg : System.FilePath :=
  inputFile (pkg.dir / "plugins/eggshell/hooks/hooks.json") true

target openCodeHostSource pkg : System.FilePath :=
  inputFile (pkg.dir / "hosts/opencode/eggshell.mjs") true

target piHostSource pkg : System.FilePath :=
  inputFile (pkg.dir / "hosts/pi/eggshell.ts") true

lean_lib Eggshell where
  extraDepTargets := #[`embeddingSource, `embeddingRequirements, `blockScoreSource, `synapseBuildSource, `synapseLiveSource,
    `pluginManifestSource, `hooksManifestSource, `openCodeHostSource, `piHostSource]

lean_lib EggshellTests where
  globs := #[.submodules `tests]

lean_lib BenchmarkSupport where
  globs := #[.submodules `benchmarks.Runner]

@[default_target]
lean_exe eggshell where
  root := `Main

lean_exe eggshell_tests where
  root := `tests.Main

lean_exe eggshell_package where
  root := `tools.Package

lean_exe search_tests where
  root := `tests.unit.SearchTests

lean_exe setup_package_tests where
  root := `tests.integration.SetupPackageTests

lean_exe lifecycle_tests where
  root := `tests.integration.LifecycleTests

lean_exe host_adapter_tests where
  root := `tests.integration.HostAdapterTests

lean_exe equality_dependency_tests where
  root := `tests.proofs.EqualityDependencyMain

lean_exe semantic_latency where
  root := `benchmarks.Runner.SemanticLatency

lean_exe proof_fixture_tests where
  root := `tests.proofs.ProofFixtureMain

lean_exe memo_replay_tests where
  root := `tests.proofs.MemoReplayMain

lean_exe synapse_tests where
  root := `tests.unit.SynapseTests

lean_exe project_read_trial where
  root := `benchmarks.Runner.ProjectReadTrial

lean_exe llvm_study where
  root := `benchmarks.Runner.LLVMStudy

lean_exe llvm_seed_evidence where
  root := `benchmarks.Runner.LLVMSeedEvidence

lean_exe llvm_first_hook where
  root := `benchmarks.Runner.LLVMFirstHook

lean_exe source_holdout where
  root := `benchmarks.Runner.SourceHoldout

lean_exe native_output_holdout where
  root := `benchmarks.Runner.NativeOutputHoldout

lean_exe keyed_source_delta_tests where
  root := `tests.unit.KeyedSourceDeltaTests

lean_exe synapse_extraction_tests where
  root := `tests.unit.SynapseExtractionTests

lean_exe synapse_index_tests where
  root := `tests.unit.SynapseIndexTests

lean_exe synapse_build_tests where
  root := `tests.unit.SynapseBuildTests

lean_exe synapse_journal_tests where
  root := `tests.unit.SynapseJournalTests

lean_exe synapse_journal_concurrency_tests where
  root := `tests.integration.SynapseJournalConcurrencyTests

lean_exe service_stdio_tests where
  root := `tests.integration.ServiceStdioTests

lean_exe synapse_provenance_tests where
  root := `tests.unit.SynapseProvenanceTests

lean_exe synapse_recommend_tests where
  root := `tests.unit.SynapseRecommendTests

lean_exe synapse_output_delivery_tests where
  root := `tests.integration.SynapseOutputDeliveryTests

lean_exe source_block_publication_tests where
  root := `tests.integration.SourceBlockPublicationTests

lean_exe source_name_index_tests where
  root := `tests.unit.SourceNameIndexTests

lean_exe checked_subject_control where
  root := `tests.unit.SynapseSubjectTests

lean_exe json_scalar_tests where
  root := `tests.unit.JsonScalarTests

lean_exe freshness_deadline_tests where
  root := `tests.unit.FreshnessDeadlineTests

lean_exe observation_age_tests where
  root := `tests.unit.ObservationAgeTests

lean_exe synapse_import_tests where
  root := `tests.unit.SynapseImportTests

lean_exe synapse_invocation_tests where
  root := `tests.unit.SynapseInvocationTests

lean_exe synapse_observation_tests where
  root := `tests.unit.SynapseObservationTests

lean_exe synapse_native_rebuild_tests where
  root := `tests.integration.SynapseNativeRebuildTests

lean_exe synapse_native_usage_tests where
  root := `tests.integration.SynapseNativeUsageTests

lean_exe benchmark_guard where
  root := `benchmarks.Runner.ResourceGuard

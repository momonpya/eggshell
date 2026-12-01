import Lake

open Lake DSL

package eggshell where
  leanOptions := #[⟨`warningAsError, true⟩]

target storageSyncObject pkg : System.FilePath := do
  let src ← inputFile (pkg.dir / "Eggshell" / "Storage" / "sync.c") true
  buildO (pkg.buildDir / "storage-sync.o") src #[] #["-fPIC", "-I", (← getLeanIncludeDir).toString] "cc"

extern_lib storage_sync pkg := do
  buildStaticLib (pkg.staticLibDir / nameToStaticLib "storage_sync") #[← storageSyncObject.fetch]

lean_lib Eggshell

lean_lib EggshellTestSupport where
  roots := #[`tests.ResourceGuard, `tests.PackedOracle, `tests.IndexMeaning, `tests.IndexedSaturationTests, `tests.IndexedTextTests,
    `tests.IndexedDemandTests, `tests.RadixPageTests]

@[default_target]
lean_exe eggshell where
  root := `Main

lean_exe eggshell_package where
  root := `tools.Package

lean_exe search_tests where
  root := `tests.SearchTests

lean_exe setup_package_tests where
  root := `tests.SetupPackageTests

lean_exe lifecycle_tests where
  root := `tests.LifecycleTests
  -- The lifecycle executable launches the shipped CLI as a subprocess.
  -- Keep both binaries on the same storage format even for a focused local build.
  extraDepTargets := #[`eggshell]

lean_exe native_size_index_tests where
  root := `tests.NativeSizeIndexTests

lean_exe native_display_tests where
  root := `tests.NativeDisplayTests

lean_exe storage_tests where
  root := `tests.StorageTests

lean_exe segment_tests where
  root := `tests.SegmentTests

lean_exe sorted_run_tests where
  root := `tests.SortedRunTests

lean_exe reclamation_tests where
  root := `tests.ReclamationTests

lean_exe compaction_tests where
  root := `tests.CompactionTests

lean_exe maintenance_tests where
  root := `tests.MaintenanceTests

lean_exe observation_tests where
  root := `tests.ObservationTests

lean_exe indexed_turn_tests where
  root := `tests.IndexedTurnTests

lean_exe memory_tests where
  root := `tests.MemoryTests

lean_exe source_boundary_tests where
  root := `tests.SourceBoundaryTests

lean_exe freshness_tests where
  root := `tests.FreshnessTests

lean_exe source_verification_tests where
  root := `tests.SourceVerificationTests

lean_exe incremental_search_tests where
  root := `tests.IncrementalSearchTests

lean_exe indexed_db_tests where
  root := `tests.IndexedDBTests

lean_exe indexed_text_tests where
  root := `tests.IndexedTextMain

lean_exe db_lifecycle_tests where
  root := `tests.DBLifecycleTests

lean_exe staging_tests where
  root := `tests.StagingTests

lean_exe indexed_evidence_tests where
  root := `tests.IndexedEvidenceTests

lean_exe indexed_work_tests where
  root := `tests.IndexedWorkTests

lean_exe reverse_context_tests where
  root := `tests.ReverseContextTests

lean_exe core_regression_tests where
  root := `tests.CoreRegressionTests

lean_exe native_orientation_tests where
  root := `tests.NativeOrientationTests

lean_exe native_source_tests where
  root := `tests.NativeSourceTests

lean_exe native_equality_tests where
  root := `tests.NativeEqualityTests

lean_exe paired_equality_tests where
  root := `tests.PairedEqualityTests

lean_exe read_only_search_tests where
  root := `tests.ReadOnlySearchTests

lean_exe frequency_batch_tests where
  root := `tests.FrequencyBatchTests

lean_exe native_children_tests where
  root := `tests.NativeChildrenTests

lean_exe native_all_tests where
  root := `tests.NativeAllTests

lean_exe paged_saturation_tests where
  root := `tests.PagedSaturationTests

lean_exe rule_update_tests where
  root := `tests.RuleUpdateTests

lean_exe union_find_tests where
  root := `tests.UnionFindTests

lean_exe congruence_index_tests where
  root := `tests.CongruenceIndexTests

lean_exe eggshell_db where
  root := `tools.Database

lean_exe native_index_tests where
  root := `tests.NativeIndexTests

lean_exe demand_solver_tests where
  root := `tests.DemandSolverTests

lean_exe ingress_tests where
  root := `tests.IngressTests

lean_exe json_stream_tests where
  root := `tests.JsonStreamTests

lean_exe eggshell_render where
  root := `tools.Render

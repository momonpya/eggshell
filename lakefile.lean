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

lean_lib Eggshell where
  extraDepTargets := #[`embeddingSource]

lean_lib PageDBTestSupport where
  roots := #[`tests.PageDBTests, `tests.FullSearchOracle, `tests.SearchMemo, `tests.CorpusCache,
    `tests.SourceEvidenceTests, `tests.SourceObservationTests]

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

lean_exe eggshell_render where
  root := `tools.Render

-- Research targets remain separate from the installed plugin and release.
lean_lib SemanticUnionResearch where
  roots := #[`research.WeightedUnion, `research.AllUnion, `research.Completeness, `research.FrontierOrder,
    `research.ScoreContract, `research.Totality]

lean_exe semantic_union_provider where
  root := `research.Provider

lean_exe semantic_union_tests where
  root := `research.Tests

lean_exe semantic_union_hook where
  root := `research.Hook

lean_exe semantic_union_trial where
  root := `research.Trial

lean_exe semantic_union_study where
  root := `research.Study

lean_exe semantic_union_graph_probe where
  root := `research.GraphProbe

lean_exe semantic_union_resource_tests where
  root := `research.ResourceTests

lean_exe semantic_union_integration_tests where
  root := `research.IntegrationTests

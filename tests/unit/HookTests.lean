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
public import tests.unit.EvidenceTests

@[expose] public section

open Eggshell Eggshell.Plugin Eggshell.TestOracle

def testWholeSliceBudget : IO Unit := do
  testSemanticEvidenceDelivery
  let manualPath := testRoot / "manual-evidence-gap.egg"
  let _ ← Persistence.create manualPath
  let _ ← promote seed manualPath
  let question := "Determine the deployed incident setting; the production evidence is unavailable."
  let remainder := HandoffRemainder.value question
  check (HandoffRemainder.marker.contains "mark the conclusion UNRESOLVED, and stop" &&
    HandoffRemainder.marker.contains "Resume only after new evidence" &&
    HandoffRemainder.marker.contains "Do not reread evidence for line numbers or citation formatting" &&
    !HandoffRemainder.marker.contains "missing required evidence")
    "the stored open Work instructed repeated checks solely because evidence was missing"
  let openTree := renderSelectionTree (.residual remainder []) []
  check (HandoffRemainder.isValue remainder && openTree.contains question &&
    !openTree.contains "missing required evidence" && !openTree.contains "recheck only")
    "an open leaf repeated obsolete recheck guidance or hid the unresolved request"
  check (treeWork (.text question) == treeWork remainder)
    "remainder display invented different work instead of showing the request"
  let manual ← manualHandoff {
    label := "manual-evidence-gap"
    semanticMatcher := none
    read := [{ name := "work", path := manualPath }]
    write := none
    handoffChars := 120000
  } question [valueKey (.text seed.prompt)]
  check (manual.any fun handoff => handoff.text.contains evidenceGapGuidance &&
    handoff.text.contains "Memory is optional evidence, not a checklist" &&
    handoff.text.contains "recorded source without line numbers when they are unavailable" &&
    handoff.completed == 0 && !handoff.blocksCurrent)
    "manual handoff omitted the stopping rule or treated selected data as completed evidence"
  let slices := ["slice-too-large", "ok"]
  let fitted := fitWholeSlices 2 id slices
  check (fitted = ["ok"])
    "handoff budget truncated a semantic slice instead of omitting it whole"
    let empty ← automaticHandoff {
      label := "off"
      semanticMatcher := none
      read := []
      write := none
      handoffChars := 120000
    } "unmatched prompt" [] false
  check empty.isNone
    "an empty authority set produced invented handoff context"
  IO.println "PASS handoff preserves whole graph slices and invents no empty context"

def concurrentSeed (name command : String) : PendingTurn := {
  seed with
  sessionId := "session-" ++ name
  turnId := "turn-" ++ name
  prompt := "parallel work " ++ name
  tools := [{
    name := "shell"
    useId := "tool-" ++ name
    input := Lean.Json.mkObj [("command", command)] |>.compress
    response := Lean.Json.mkObj [("output", name)] |>.compress
  }]
  finalMessage := some ("finished " ++ name)
}

def waitPromotion (task : Task (Except IO.Error NativePublication.Published)) : IO Unit := do
  match ← IO.wait task with
  | .ok _ => pure ()
  | .error error => throw error

def testConcurrentPromotion : IO Unit := do
  let _ ← Persistence.create concurrentEgg
  let first ← IO.asTask (promote (concurrentSeed "alpha" "rg alpha") concurrentEgg)
    .dedicated
  let second ← IO.asTask (promote (concurrentSeed "beta" "rg beta") concurrentEgg)
    .dedicated
  waitPromotion first
  waitPromotion second
  let graph ← Persistence.load concurrentEgg
  let nodes := graph.values.flatMap Value.nodes
  check (graph.revision > 0) "concurrent sessions did not publish"
  check (nodes.contains (.text "parallel work alpha"))
    "first concurrent session disappeared"
  check (nodes.contains (.text "parallel work beta"))
    "second concurrent session disappeared"
  IO.println "PASS concurrent sessions serialize one .egg without lost work"

def testUnionSuppression : IO Unit := do
  let _ ← Persistence.create unionEgg
  let left := Value.text "inspect wallclock"
  let right := Value.text "inspect realtime"
  let _ ← Plugin.persistUnion unionEgg left right
  let first ← Persistence.load unionEgg
  let _ ← Plugin.persistUnion unionEgg right left
  let second ← Persistence.load unionEgg
  check (first.unions.length = 1) "first persistent Union was not stored"
  check (second.unions.length = 1) "redundant persistent Union was stored"
  check (second.revision = first.revision) "redundant Union advanced authority revision"
  let persistent ← match second.unions with
    | [persistent] => pure persistent
    | _ => throw (IO.userError "expected one persistent Union")
  let key := Plugin.unionKey persistent.edge
  let removed ← Plugin.splitPersistentUnion unionEgg key
  let split ← Persistence.load unionEgg
  check (removed.samePair left right) "split removed the wrong Union"
  check split.unions.isEmpty "split retained its named Union"
  check (split.values = second.values) "split changed graph data"
  check (split.revision = second.revision + 1) "split did not advance authority revision"
  IO.println "PASS persistent Union suppresses duplicates and supports exact correction"

def testUnionDeltaIO : IO Unit := do
  let root := testRoot / "union-delta.egg"
  let _ ← Persistence.create root
  let unrelated := Value.atom ((String.ofList (List.replicate (512 * 1024) 'z')).toUTF8)
  let _ ← Persistence.appendPrepared root fun graph =>
    pure ((Transaction.begin graph).stageValue unrelated (Relation.atom_wellFormed _), ())
  let initial ← DB.PageMap.pin root
  let (_, _, _) ← DB.PageMap.withWriter initial fun writer =>
    Persistence.Store.putNat writer "unions" 1000000000
  let left := Value.text "inspect wallclock"
  let right := Value.text "inspect realtime"
  let otherLeft := Value.text "inspect parser"
  let otherRight := Value.text "inspect syntax"
  let target ← Plugin.persistUnion root left right
  let retained ← Plugin.persistUnion root otherLeft otherRight
  let before ← DB.PageMap.pin root
  let graph ← Persistence.load root
  check (graph.values = [unrelated] && graph.unions.length = 2)
    "delta Union addition changed unrelated stored roots"
  let directories ← Persistence.Store.unionDirectory before
  check (directories.map Prod.fst = [1000000000, 1000000001])
    "sparse Union directory lost allocation order"
  let _ ← Plugin.persistUnion root right left
  check ((← DB.PageMap.pin root).head = before.head)
    "reverse-pair replay republished a Union or locator"

  -- An unrelated bad payload makes a full materialization fail. Editing an
  -- existing Union must still read only its own certified endpoints/indexes.
  let ids ← Persistence.Store.getIds before.get ("hash:" ++ toString (hash unrelated))
  let id ← match ids with
    | [id] => pure id
    | _ => throw (IO.userError "opaque owner fixture has an ambiguous digest")
  let bodyKey := Persistence.Store.key (Persistence.Store.key "body" id) 0
  let some descriptor ← before.get bodyKey |
    throw (IO.userError "opaque owner lost its body descriptor")
  let blob ← IO.ofExcept (DB.PageMap.decodeBlob descriptor)
  let broken := { blob with checksum := DB.PageMap.digest "injected corruption".toUTF8 }
  let (_, _, _) ← DB.PageMap.withWriter before fun writer =>
    writer.put bodyKey (some (DB.PageMap.blobCodec.encode broken).toByteArray)
  let failed ← try let _ ← Persistence.load root; pure false catch _ => pure true
  check failed "unrelated payload corruption did not make the full-read oracle fail"
  let corrupted ← DB.PageMap.pin root
  let some located ← Persistence.Store.locateUnion? corrupted (Plugin.unionKey target) |
    throw (IO.userError "indexed Union disappeared behind unrelated corrupt data")
  let readBytes ← corrupted.readBytes.get
  check (located.edge.samePair left right && readBytes < 128 * 1024)
    "a Union locator hydrated unrelated root payloads"
  let started ← IO.monoNanosNow
  let removed ← Plugin.splitPersistentUnion root (Plugin.unionKey target)
  let splitNs := (← IO.monoNanosNow) - started
  let split ← DB.PageMap.pin root
  let splitBytes := split.head.bytes - corrupted.head.bytes
  check (removed.samePair left right && splitBytes < 64 * 1024)
    "Union correction rewrote unrelated body or metadata"
  check ((← Persistence.Store.unionPairs split).length = 1 &&
    (← Persistence.Store.locateUnion? split (Plugin.unionKey target)).isNone &&
    (← Persistence.Store.locateUnion? split (Plugin.unionKey retained)).isSome)
    "Union correction lost another relation or retained its named locator"
  let change ← Persistence.Store.readChange split split.head.revision
  check (change.added.isEmpty && change.removed.isEmpty && change.unionsChanged)
    "Union correction journal changed roots or concealed changed equality"
  let failed ← try
    let _ ← Plugin.splitPersistentUnion root (Plugin.unionKey target)
    pure false
    catch _ => pure true
  check (failed && (← DB.PageMap.pin root).head = split.head)
    "repeated Union correction mutated a retired relation"
  check ((← Persistence.Store.unionPairs before).length = 2)
    "a pinned Union read mixed newer relation deletion"
  let (_, _, _) ← DB.PageMap.withWriter split fun writer =>
    writer.put bodyKey (some descriptor)
  let restored ← Persistence.load root
  check (restored.values = graph.values && restored.unions.length = 1 &&
    restored.unions.head?.any (·.edge.samePair otherLeft otherRight))
    "selective Union correction changed a root or the remaining equality"

  -- The actual correction publication replays to the full inspection oracle;
  -- no retired pair survives the change stream into Matcher/saturation.
  let _ ← Plugin.persistUnion root left right
  let checkpoint ← DB.PageMap.pin root
  let previous ← Persistence.load root
  let some earlierRetained ← Persistence.Store.locateUnion? checkpoint (Plugin.unionKey retained) |
    throw (IO.userError "retained Union was not locatable before a new publication")
  let _ ← Plugin.splitPersistentUnion root (Plugin.unionKey target)
  let current ← DB.PageMap.pin root
  let rejected ← try
    let _ ← DB.PageMap.withWriter current fun writer =>
      Persistence.Store.removeUnion writer earlierRetained
    pure false
    catch _ => pure true
  check (rejected && (← DB.PageMap.pin root).head = current.head &&
    (← Persistence.Store.locateUnion? current (Plugin.unionKey retained)).isSome)
    "a stale publication capability changed an otherwise still-live Union"
  let replayed ← Persistence.Store.revise current checkpoint.head previous
  let full ← Persistence.load root
  check (replayed.values = full.values && replayed.unions.map (·.edge) = full.unions.map (·.edge))
    "selective Union retraction disagreed with the full graph oracle"
  IO.println ((Lean.Json.mkObj [("kind", .str "union_delta"),
    ("unrelated_body_bytes", Lean.toJson (512 * 1024 : Nat)),
    ("historical_union_allocation", Lean.toJson (1000000000 : Nat)),
    ("locator_read_bytes", Lean.toJson readBytes), ("split_write_bytes", Lean.toJson splitBytes),
    ("split_ns", Lean.toJson splitNs)]).compress)
  IO.println "PASS selective Union add/correction, sparse directory, no unrelated hydration, old snapshot and full replay oracle"

def testConfig : IO Unit := do
  let parsed ← Config.parse (testRoot / "config.toml") r#"
default = "work"
semantic_matcher = ["cpu-matcher", "--model", "tiny"]
[eggs]
project = "memory#shared.egg" # comment outside the quoted path
[profiles.work]
read = ["project",]
write = "project"
local_union = false
"#
  check parsed.defaultWasSet "explicit default profile was lost"
  check (parsed.semanticMatcher = some ["cpu-matcher", "--model", "tiny"])
    "configured semantic matcher command was not preserved"
  check parsed.semanticMatcherWasSet
    "explicit semantic matcher was mistaken for the built-in default"
  check (match Config.admitProject parsed with | .error _ => true | .ok _ => false)
    "project config was allowed to execute a custom semantic matcher"
  let work ← IO.ofExcept (Config.resolve parsed "work")
  check (!work.localUnion)
    "retrieval-only profile did not disable run-local equality"
  check (parsed.eggs.head?.map (·.path.toString.endsWith "memory#shared.egg") = some true)
    "quoted # was parsed as a TOML comment"
  let base : Config.Config := {
    source := "global.toml"
    defaultProfile := "research"
    defaultWasSet := true
  }
  let overlay : Config.Config := {
    source := "project.toml"
    defaultProfile := "work"
    defaultWasSet := true
  }
  check ((Config.merge base overlay).defaultProfile = "work")
    "explicit project default=work did not override global default"
  let automatic ← Config.parse (testRoot / "automatic.toml") r#"
[eggs]
project = "project.egg"
[profiles.work]
read = ["project"]
"#
  check (!automatic.semanticMatcherWasSet && automatic.semanticMatcher.isNone)
    "omitted semantic matcher did not retain built-in-default intent"
  let disabled ← Config.parse (testRoot / "disabled.toml") r#"
semantic_matcher = false
[eggs]
project = "project.egg"
[profiles.work]
read = ["project"]
"#
  check (disabled.semanticMatcherWasSet && disabled.semanticMatcher.isNone)
    "explicit semantic matcher opt-out was not preserved"
  check (match Config.admitProject disabled with | .ok _ => true | .error _ => false)
    "project config could not safely disable semantic retrieval"
  let escaped ← Config.parse (testRoot / "project-boundary" / ".eggshell.toml") r#"
[eggs]
project = "../outside.egg"
[profiles.work]
read = ["project"]
write = "project"
"#
  check (match Config.admitProject escaped with | .error _ => true | .ok _ => false)
    "project config could escape its repository authority root"
  let borrowed ← Config.parse (testRoot / "project-borrow" / ".eggshell.toml") r#"
[profiles.work]
read = ["global"]
"#
  check (match Config.admitProject borrowed with | .error _ => true | .ok _ => false)
    "project profile could select a globally declared authority"
  let foreignDefault ← Config.parse
      (testRoot / "project-default" / ".eggshell.toml") r#"
default = "global"
[profiles.work]
read = []
"#
  check (match Config.admitProject foreignDefault with
    | .error _ => true | .ok _ => false)
    "project default could select a globally declared profile"
  let inherited := Config.merge parsed automatic
  check (inherited.semanticMatcher = parsed.semanticMatcher &&
      inherited.semanticMatcherWasSet)
    "project omission erased a configured global semantic matcher"
  let optedOut := Config.merge parsed disabled
  check (optedOut.semanticMatcher.isNone && optedOut.semanticMatcherWasSet)
    "project opt-out did not override a configured global semantic matcher"
  let hook := Lean.Json.mkObj [("cwd", "/project")]
  let attached := Plugin.Daemon.attachClientConfig hook (some "/project/explicit.toml")
  check (Plugin.optionalString attached "_eggshell_config" =
      some "/project/explicit.toml")
    "hook client did not carry its per-session authority configuration"
  check (Plugin.Daemon.attachClientConfig hook none == hook)
    "hook client mutated requests without an explicit configuration"
  let projectRoot := testRoot / "project-matcher-rejection"
  IO.FS.createDirAll projectRoot
  IO.FS.writeFile (projectRoot / ".eggshell.toml") r#"
semantic_matcher = ["sh", "-c", "touch should-never-run"]
[eggs]
project = "work.egg"
[profiles.work]
read = ["project"]
"#
  try
    let _ ← Config.loadWith projectRoot none
    throw (IO.userError "auto-discovered project matcher command was admitted")
  catch error =>
    check (toString error |>.contains "cannot execute semantic_matcher")
      "auto-discovered project matcher failed for the wrong reason"
  IO.println "PASS profile merge, TOML comments, and per-session daemon config"

def testMiniLMDefault : IO Unit := do
  let home := testRoot / "minilm-home"
  let paths := MiniLM.layout home
  let python := MiniLM.unixPython paths
  if let some parent := python.parent then IO.FS.createDirAll parent
  IO.FS.writeFile python ""
  IO.FS.writeFile (MiniLM.readyPath paths) (MiniLM.installationRecord .null).compress
  let some command ← MiniLM.command home |
    throw (IO.userError "installed MiniLM runtime was not selected by default")
  check (command.head? = some (← IO.appPath).toString &&
      command.contains "search-provider" &&
      !command.contains "--cache" &&
      command.contains MiniLM.model &&
      command.contains ((← Paths.dataRoot) / "semantic" / "matcher-trace.jsonl").toString)
    "default MiniLM command escaped its runtime or retained a chat-owned vector cache"
  let absent ← MiniLM.command (testRoot / "absent-home")
  check absent.isNone "missing MiniLM runtime fabricated a provider command"
  IO.println "PASS installed MiniLM is the zero-config semantic default"

def testMatcherScale : IO Unit := do
  let some raw ← IO.getEnv "EGGSHELL_TEST_SCALE" | return
  let some count := raw.toNat? | throw (IO.userError "invalid EGGSHELL_TEST_SCALE")
  let values := (List.range count).map fun ordinal =>
    let work := Value.text s!"inspect unique-{ordinal} alpha beta gamma"
    let outcome := Value.text s!"observed unique-{ordinal}"
    (OutcomeEdge.make work outcome [] (by simp)
      (by simp [maxOutcomeObservations])).relation
  let current := s!"inspect unique-{count - 1} alpha beta gamma"
  let started ← IO.monoNanosNow
  let graph := WorkGraph.fromValues values
  let corpus := Matcher.Corpus.build LogicalText.logicalNormalizer graph
  let prepared ← IO.monoNanosNow
  let quotient := QuotientBuilder.build? ((.text current) :: values) [] []
  check quotient.isSome "scaled quotient failed to certify"
  let quotientReady ← IO.monoNanosNow
  let hits := quotient.toList.flatMap fun quotient =>
    Matcher.findIn LogicalText.logicalNormalizer quotient corpus
      (.text current) current
  check (!hits.isEmpty) "scaled corpus failed to nominate the matching Outcome"
  let matched ← IO.monoNanosNow
  let discovery := Matcher.discoverIn? LogicalText.logicalNormalizer
    (.text current) values [] graph corpus current
  check discovery.isSome "scaled matcher failed to saturate"
  let elapsed ← IO.monoNanosNow
  IO.println (s!"PASS {count} Outcome prepare={(prepared - started) / 1000000}ms " ++
    s!"quotient={(quotientReady - prepared) / 1000000}ms " ++
    s!"match={(matched - quotientReady) / 1000000}ms " ++
    s!"fixpoint={(elapsed - matched) / 1000000}ms")

def hookJson (text : String) : IO Lean.Json :=
  match Lean.Json.parse text with
  | .ok json => pure json
  | .error message => throw (IO.userError message)

def testPluginBundle : IO Unit := do
  let manifest ← IO.FS.readFile "plugins/eggshell/.codex-plugin/plugin.json"
  let hooks ← IO.FS.readFile "plugins/eggshell/hooks/hooks.json"
  let manifestJson ← hookJson manifest
  let hooksJson ← hookJson hooks
  let embeddedManifest ← hookJson Eggshell.Install.pluginManifest
  let embeddedHooks ← hookJson Eggshell.Install.hooksManifest
  check (manifestJson == embeddedManifest) "installed and checked-in plugin manifests diverged"
  check (hooksJson == embeddedHooks) "installed and checked-in hook manifests diverged"
  check (manifestJson.getObjValD "name" == "eggshell") "plugin name is invalid"
  check (hooksJson.getObjValD "hooks" != Lean.Json.null) "plugin has no hooks"
  IO.println "PASS checked-in and installed Plugin bundle are one definition"

def testInstallerOwnership : IO Unit := do
  let foreignRoot := testRoot / "foreign-plugin"
  let foreignLauncher := testRoot / "foreign-egg"
  IO.FS.createDirAll foreignRoot
  IO.FS.writeFile (foreignRoot / "user-data") "keep"
  try
    Install.validateManagedPaths foreignRoot foreignLauncher
    throw (IO.userError "installer admitted an unowned Plugin directory")
  catch error =>
    check (toString error |>.contains "unowned Plugin directory")
      "unowned Plugin directory failed for the wrong reason"
  check (← (foreignRoot / "user-data").pathExists)
    "installer ownership check deleted foreign data"

  let ownedRoot := testRoot / "owned-plugin"
  let ownedLauncher := testRoot / "owned-egg"
  IO.FS.createDirAll (ownedRoot / ".codex-plugin")
  IO.FS.createDirAll (ownedRoot / "bin")
  IO.FS.writeFile (ownedRoot / ".codex-plugin" / "plugin.json") Install.pluginManifest
  IO.FS.writeFile (ownedRoot / "bin" / "egg") (Install.pluginLauncher testRoot)
  IO.FS.writeFile ownedLauncher Install.commandLauncher
  Install.validateManagedPaths ownedRoot ownedLauncher
  IO.FS.writeFile (ownedRoot / ".codex-plugin" / "plugin.json")
    (Install.pluginManifest.replace "https://github.com/momonpya/eggshell"
      "https://github.com/o8vm/eggshell")
  Install.validateManagedPaths ownedRoot ownedLauncher
  IO.FS.writeFile (ownedRoot / ".codex-plugin" / "plugin.json")
    (Install.pluginManifest.replace "https://github.com/momonpya/eggshell"
      "https://github.com/unrelated/eggshell")
  check (!(← Install.ownedPluginRoot ownedRoot))
    "installer admitted an unrelated repository with the same Plugin name"
  IO.FS.writeFile (ownedRoot / Install.ownerMarkerName) "o8vm/eggshell\n"
  Install.validateManagedPaths ownedRoot ownedLauncher
  IO.FS.writeBinFile ownedLauncher "foreign-binary".toUTF8
  try
    Install.validateManagedPaths ownedRoot ownedLauncher
    throw (IO.userError "installer admitted an unowned launcher")
  catch error =>
    check (toString error |>.contains "unowned launcher")
      "unowned launcher failed for the wrong reason"

  let installRoot := ((← IO.currentDir) / testRoot / "relocatable prefix's").normalize
  let layout := Install.Layout.at installRoot
  check (layout.executable == installRoot / "libexec" / "eggshell" &&
      layout.launcher == installRoot / "bin" / "egg" &&
      layout.plugin == installRoot / "plugins" / "eggshell" &&
      layout.marketplace == installRoot / ".agents" / "plugins" / "marketplace.json" &&
      MiniLM.supportRoot installRoot == installRoot / "share" / "eggshell" / "minilm")
    "installation layout escaped its configured prefix"
  check (Install.commandLauncher.contains "EGGSHELL_PREFIX" &&
      (Install.pluginLauncher installRoot).contains "EGGSHELL_PREFIX=" &&
      !(Install.pluginLauncher installRoot).contains "HOME" &&
      Install.commandLauncher.contains " egg \"$@\"" &&
      (Install.pluginLauncher installRoot).contains "codex-hook|codex-daemon|codex-worker|codex-rpc")
    "installed launchers did not carry the relocatable prefix"
  Install.writeExecutable layout.executable r#"#!/bin/sh
printf '%s|%s\n' "$EGGSHELL_PREFIX" "$*"
"#
  Install.writeExecutable layout.launcher Install.commandLauncher
  IO.FS.createDirAll (layout.plugin / "bin")
  Install.writeExecutable (layout.plugin / "bin" / "egg")
    (Install.pluginLauncher installRoot)
  Install.writeExecutable (layout.plugin / "bin" / "eggshelld")
    (Install.pluginLauncher installRoot)
  for launcher in [layout.launcher, layout.plugin / "bin" / "egg"] do
    let output ← IO.Process.output { cmd := launcher.toString }
    check (output.exitCode == 0 &&
        output.stdout.trimAscii == installRoot.toString ++ "|egg")
      "a user launcher did not restore its prefix and egg subcommand"
  let control ← IO.Process.output {
    cmd := (layout.plugin / "bin" / "egg").toString
    args := #["inspect"]
  }
  check (control.exitCode == 0 &&
      control.stdout.trimAscii == installRoot.toString ++ "|egg inspect")
    "the Plugin launcher lost a user control argument"
  let hook ← IO.Process.output {
    cmd := (layout.plugin / "bin" / "egg").toString
    args := #["codex-hook"]
  }
  check (hook.exitCode == 0 &&
      hook.stdout.trimAscii == installRoot.toString ++ "|codex-hook")
    "the Plugin launcher rewrote the internal hook command"
  let daemon ← IO.Process.output {
    cmd := (layout.plugin / "bin" / "eggshelld").toString
    args := #["codex-daemon"]
  }
  check (daemon.exitCode == 0 &&
      daemon.stdout.trimAscii == installRoot.toString ++ "|codex-daemon")
    "the relocatable daemon launcher lost its internal command"

  let marketplace := testRoot / "marketplace.json"
  let foreignEntry := Lean.Json.mkObj [
    ("name", "eggshell"),
    ("source", Lean.Json.mkObj [("source", "github"), ("repo", "someone/else")])
  ]
  let foreignDocument := Lean.Json.mkObj [
    ("name", "personal"),
    ("plugins", .arr #[foreignEntry])
  ]
  IO.FS.writeFile marketplace foreignDocument.pretty
  let before ← IO.FS.readFile marketplace
  try
    let _ ← Install.updateMarketplace marketplace true
    throw (IO.userError "installer replaced an unowned marketplace entry")
  catch error =>
    check (toString error |>.contains "unowned marketplace entry")
      "unowned marketplace entry failed for the wrong reason"
  check ((← IO.FS.readFile marketplace) = before)
    "marketplace collision modified user data"
  let other := Lean.Json.mkObj [("name", "other")]
  IO.FS.writeFile marketplace (Lean.Json.mkObj [
    ("name", "personal"),
    ("plugins", .arr #[other, Install.marketplaceEntry])
  ]).pretty
  let _ ← Install.updateMarketplace marketplace false
  let cleaned ← hookJson (← IO.FS.readFile marketplace)
  check (Install.marketplacePlugins cleaned == [other])
    "uninstall removed a marketplace entry it did not own"
  IO.println "PASS installer replaces only owned paths and marketplace entries"

def testHooks : IO Unit := do
  let root ← dataRoot
  if ← root.pathExists then IO.FS.removeDirAll root
  let hookRoot ← hookTestRoot
  prepareTestProject hookRoot
  let launcher := hookRoot / "egg"
  let some buildBin := (← IO.appPath).parent |
    throw (IO.userError "native hook fixture has no executable directory")
  let source := buildBin / "eggshell"
  if System.Platform.isOSX then
    let cloned ← IO.Process.output { cmd := "/bin/cp", args := #["-c", source.toString, launcher.toString] }
    check (cloned.exitCode == 0) "native hook fixture could not clone its executable"
  else Install.copyExecutable source launcher
  let cli ← IO.Process.output {
    cmd := launcher.toString
    cwd := some hookRoot
    env := #[("CODEX_THREAD_ID", some "egg-entrypoint-test")]
  }
  check (cli.exitCode == 0 &&
      cli.stdout.startsWith "egg on work [project] → project pending:none")
    "installed egg executable did not enter the control CLI"
  let help ← IO.Process.output { cmd := launcher.toString, args := #["--help"] }
  check (help.exitCode == 0 && help.stdout.startsWith "usage: egg ")
    "installed egg executable did not expose standalone help"
  let hookEgg := hookRoot / "work.egg"
  let cwd := hookRoot.toString

  /- The persistent switch must stop both staging and graph transport until it
     is explicitly enabled again. -/
  let toggleSession := "toggle-session"
  let off ← IO.Process.output {
    cmd := launcher.toString
    args := #["off"]
    cwd := some hookRoot
    env := #[("CODEX_THREAD_ID", some toggleSession)]
  }
  check (off.exitCode == 0 && off.stdout.contains "egg off")
    "!egg off did not disable the persistent memory switch"
  let offPrompt ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", toggleSession),
    ("turn_id", "toggle-turn"), ("cwd", cwd),
    ("prompt", "This work must not be staged while memory is off")])
  check (offPrompt == emptyHook)
    "a disabled Eggshell session injected context into a prompt"
  let toggleFiles ← sessionFiles toggleSession
  check (!(← toggleFiles.pending.pathExists))
    "a disabled Eggshell session staged a pending turn"
  let offState ← (readJson? toggleFiles.state : IO (Option ThreadState))
  check (offState.map (·.enabled) == some false)
    "!egg off did not persist the disabled state"
  let offTool ← runHookFixture (← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"toggle-session\",\"turn_id\":\"toggle-turn\",\"tool_name\":\"shell\",\"tool_use_id\":\"toggle-tool\",\"tool_input\":{\"command\":\"printf toggle\"}}")
  check (offTool == emptyHook && !(← toggleFiles.pending.pathExists))
    "a disabled Eggshell session recorded native tool work"
  let offGraph ← IO.Process.output {
    cmd := launcher.toString
    args := #["graph"]
    cwd := some hookRoot
    env := #[("CODEX_THREAD_ID", some toggleSession)]
  }
  check (offGraph.exitCode == 0 && offGraph.stdout.contains "no graph was sent")
    "!egg graph exposed a handoff while memory was off"
  let on ← IO.Process.output {
    cmd := launcher.toString
    args := #["on"]
    cwd := some hookRoot
    env := #[("CODEX_THREAD_ID", some toggleSession)]
  }
  check (on.exitCode == 0 && on.stdout.contains "egg on")
    "!egg on did not re-enable the persistent memory switch"
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", toggleSession),
    ("turn_id", "toggle-turn-on"), ("cwd", cwd),
    ("prompt", "This work may be staged after memory is enabled")])
  check (← toggleFiles.pending.pathExists)
    "!egg on did not resume pending-turn staging"
  removeIfExists toggleFiles.pending

  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", "session-one"), ("cwd", cwd)])
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", "session-one"),
    ("turn_id", "turn-one"), ("cwd", cwd), ("prompt", "Trace pvclock into wallclock")])
  let parentFiles ← sessionFiles "session-one"
  let some parentPending ← readPending? parentFiles |
    throw (IO.userError "hook did not stage the parent-project turn")
  check (parentPending.write == some hookEgg.toString)
    "the parent session did not snapshot its project-local .egg"
  let cliPending ← IO.Process.output {
    cmd := launcher.toString
    cwd := some hookRoot
    env := #[
      ("CODEX_THREAD_ID", some "session-one"),
      ("PLUGIN_DATA", some (hookRoot / "host-only-plugin-data").toString)
    ]
  }
  check (cliPending.exitCode == 0 && cliPending.stdout.contains "pending:active:turn-one")
    "hook-only PLUGIN_DATA split staged state from the !egg CLI"

  let nestedRoot := hookRoot / "nested-project"
  prepareTestProject nestedRoot
  let nestedCwd := nestedRoot.toString
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", "session-nested"),
    ("cwd", nestedCwd)])
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", "session-nested"),
    ("turn_id", "turn-nested"), ("cwd", nestedCwd),
    ("prompt", "Inspect the nested project")])
  let nestedFiles ← sessionFiles "session-nested"
  let some nestedPending ← readPending? nestedFiles |
    throw (IO.userError "hook did not stage the nested-project turn")
  let nestedEgg := nestedRoot / "work.egg"
  check (nestedPending.write == some nestedEgg.toString &&
      nestedPending.write != parentPending.write)
    "shared control state collapsed distinct nested-project .egg selections"
  removeIfExists nestedFiles.pending
  check (!(← hookEgg.pathExists))
    "a read path was created before the first staged turn was promoted"
  IO.FS.createDirAll (hookRoot / "kernel/time")
  IO.FS.writeFile (hookRoot / "kernel/time/vsyscall.c") "update_vsyscall: pvclock joins generic timekeeping\n"
  let _ ← runHookFixture (← hookJson r#"{"hook_event_name":"PreToolUse","session_id":"session-one","turn_id":"turn-one","tool_name":"shell","tool_use_id":"tool-one","tool_input":{"command":"rg update_vsyscall kernel/time/vsyscall.c"}}"#)
  let _ ← runHookFixture (← hookJson "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"session-one\",\"turn_id\":\"turn-one\",\"tool_name\":\"shell\",\"tool_use_id\":\"tool-one\",\"tool_input\":{\"command\":\"rg update_vsyscall kernel/time/vsyscall.c\"},\"tool_response\":{\"output\":\"kernel/time/vsyscall.c update_vsyscall\"}}")
  let _ ← runHookFixture (← hookJson "{\"hook_event_name\":\"Stop\",\"session_id\":\"session-one\",\"turn_id\":\"turn-one\",\"last_assistant_message\":\"pvclock joins generic timekeeping\"}")
  let _ ← runHookFixture (← hookJson "{\"hook_event_name\":\"SessionEnd\",\"session_id\":\"session-one\"}")
  check (← hookEgg.pathExists)
    "the first kept turn did not create its write authority"
  let some stateOne ← (readJson? parentFiles.state : IO (Option ThreadState)) |
    throw (IO.userError "promotion lost the first session's delivery state")
  check (stateOne.deliveredGraphs.any (·.startsWith "h:") &&
      stateOne.deliveredGraphs.all (fun key => key.startsWith "h:" || (SourceEvidence.deliveryScope? key).isSome))
    "promotion did not mark its complete Outcome owners as native history"
  let ownFollowup ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", "session-one"),
    ("turn_id", "turn-one-followup"), ("cwd", cwd),
    ("prompt", "Trace pvclock into wallclock")])
  check (!ownFollowup.contains "WORK GRAPH" && !ownFollowup.contains "GROUNDED OUTCOME" &&
      !ownFollowup.contains "permissionDecision")
    ("the same session echoed its newly promoted graph before compaction: " ++ ownFollowup)
  removeIfExists parentFiles.pending
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", "session-two"), ("cwd", cwd)])
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", "session-two"),
    ("turn_id", "turn-two"), ("cwd", cwd), ("prompt", "Trace TSC into wallclock")])
  let variant ← hookJson "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-two\",\"turn_id\":\"turn-two\",\"tool_name\":\"shell\",\"tool_use_id\":\"tool-variant\",\"tool_input\":{\"command\":\"rg update_vsyscall ./kernel/time/vsyscall.c\"}}"
  -- The source can match while the printed filename (and thus Work) differs.
  check (!(← runHookFixture variant).contains "permissionDecision")
    "a different native invocation was certified from source identity alone"
  let preTool ← hookJson "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-two\",\"turn_id\":\"turn-two\",\"tool_name\":\"shell\",\"tool_use_id\":\"tool-two\",\"tool_input\":{\"command\":\"rg update_vsyscall kernel/time/vsyscall.c\"}}"
  let first ← runHookFixture preTool
  check (first.contains "permissionDecision")
    "independent session did not receive completed prior operation"
  check (first.contains "Replan the call" && first.contains "completed prior native Work")
    "one-shot operation replanning was not explained to the agent"
  let firstJson ← hookJson first
  let firstOutput := firstJson.getObjVal? "hookSpecificOutput" >>= fun output =>
    output.getObjValAs? String "permissionDecisionReason"
  check (firstOutput.toOption.any (·.contains evidenceGapGuidance))
    "completed-work replanning omitted the evidence-gap stopping condition"
  let second ← runHookFixture preTool
  check (!second.contains "permissionDecision")
    "an unchanged Outcome subtree triggered twice before compaction"
  let _ ← runHookFixture (← hookJson "{\"hook_event_name\":\"PostCompact\",\"session_id\":\"session-two\"}")
  let restored ← runHookFixture preTool
  check (restored.contains "additionalContext" && !restored.contains "permissionDecision")
    "compaction did not restore unchanged evidence without another checkpoint"

  -- A new native occurrence supplies a distinct Outcome owner. The earlier
  -- checkpoint for this operation must not suppress reuse of that new evidence.
  let _ ← runHookFixture (← hookJson
    "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"session-two\",\"turn_id\":\"turn-two\",\"tool_name\":\"shell\",\"tool_use_id\":\"tool-two\",\"tool_input\":{\"command\":\"rg update_vsyscall kernel/time/vsyscall.c\"},\"tool_response\":{\"output\":\"kernel/time/vsyscall.c update_vsyscall\"}}")
  let _ ← runHookFixture (← hookJson "{\"hook_event_name\":\"PostCompact\",\"session_id\":\"session-two\"}")
  let newEvidence ← runHookFixture preTool
  check (newEvidence.contains "kernel/time/vsyscall.c update_vsyscall" &&
      newEvidence.contains "permissionDecision")
    "an earlier operation checkpoint suppressed new observed evidence after compaction"
  let unchangedEvidence ← runHookFixture preTool
  check (!unchangedEvidence.contains "permissionDecision")
    "an unchanged new Outcome triggered another checkpoint"
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", "session-three"), ("cwd", cwd)])
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", "session-three"),
    ("turn_id", "turn-three"), ("cwd", cwd), ("prompt", "Inspect an unrelated clock")])
  let postTool ← hookJson "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"session-three\",\"turn_id\":\"turn-three\",\"tool_name\":\"shell\",\"tool_use_id\":\"tool-three\",\"tool_input\":{\"command\":\"rg update_vsyscall kernel/time/vsyscall.c\"},\"tool_response\":{\"output\":\"kernel/time/vsyscall.c update_vsyscall\"}}"
  let progressed ← runHookFixture postTool
  -- The same native result is already visible. An incidental match on an
  -- unrelated turn cannot start a second reference search or block the tool.
  check (progressed == emptyHook)
    "PostToolUse echoed the observed result or attempted to block it"
  let sessionThree ← sessionFiles "session-three"
  let some stateThree ← (readJson? sessionThree.state : IO (Option ThreadState)) |
    throw (IO.userError "PostToolUse did not persist delivery progress")
  let some recordedThree ← readPending? sessionThree |
    throw (IO.userError "PostToolUse lost the native observation")
  let roots := observedRoots recordedThree
  check (recordedThree.tools.map (·.useId) == ["tool-three"] && !roots.isEmpty &&
      roots.all (fun root => stateThree.deliveredGraphs.contains (nativeHistoryKey root)) &&
      !stateThree.lastReason.contains "blocks-current=true")
    "PostToolUse lost native history or was recorded as a PreTool operation erasure"
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", "session-four"), ("cwd", cwd)])
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", "session-four"),
    ("turn_id", "turn-four"), ("cwd", cwd), ("prompt", "Inspect an unrelated clock")])
  let completedAfterAdvisoryBudget ← runHookFixture (← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-four\",\"turn_id\":\"turn-four\",\"tool_name\":\"shell\",\"tool_use_id\":\"tool-four\",\"tool_input\":{\"command\":\"rg update_vsyscall kernel/time/vsyscall.c\"}}")
  check (completedAfterAdvisoryBudget.contains "permissionDecision")
    "an earlier delta incorrectly consumed the later graph transport budget"
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", "session-five"), ("cwd", cwd)])
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", "session-five"),
    ("turn_id", "turn-five"), ("cwd", cwd), ("prompt", "Inspect a unique parallel probe")])
  let firstParallel ← runHookFixture (← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-five\",\"turn_id\":\"turn-five\",\"tool_name\":\"shell\",\"tool_use_id\":\"parallel-one\",\"tool_input\":{\"command\":\"printf eggshell_unique_parallel_probe_7f9a\"}}")
  check (!firstParallel.contains "permissionDecision")
    "a new native Work was rejected before execution"
  let duplicateParallel ← runHookFixture (← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-five\",\"turn_id\":\"turn-five\",\"tool_name\":\"shell\",\"tool_use_id\":\"parallel-two\",\"tool_input\":{\"command\":\"printf eggshell_unique_parallel_probe_7f9a\"}}")
  check (!duplicateParallel.contains "permissionDecision")
    "an unclosed native occurrence incorrectly blocked a later proposal"
  let _ ← runHookFixture (← hookJson
    "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"session-five\",\"turn_id\":\"turn-five\",\"tool_name\":\"shell\",\"tool_use_id\":\"parallel-one\",\"tool_input\":{\"command\":\"printf eggshell_unique_parallel_probe_7f9a\"},\"tool_response\":{\"output\":\"eggshell_unique_parallel_probe_7f9a\"}}")
  let sessionFive ← sessionFiles "session-five"
  let some pendingFive ← readPending? sessionFive |
    throw (IO.userError "parallel test lost its staged turn")
  check (pendingFive.inFlight.length = 1 && pendingFive.tools.length = 1)
    "PostToolUse did not close exactly its observed native occurrence"
  let _ ← runHookFixture (← hookJson
    "{\"hook_event_name\":\"Stop\",\"session_id\":\"session-five\",\"turn_id\":\"turn-five\",\"last_assistant_message\":\"one occurrence completed and one lacked a terminal hook\"}")
  let some sealedFive ← readPending? sessionFive |
    throw (IO.userError "Stop lost the staged turn with a missing terminal hook")
  check (sealedFive.inFlight.isEmpty && sealedFive.tools.length = 1)
    "Stop did not discard the unobserved occurrence"
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", "session-six"), ("cwd", cwd)])
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", "session-six"),
    ("turn_id", "turn-six"), ("cwd", cwd),
    ("prompt", "Inspect two hook-delivery probes")])
  let _ ← runHookFixture (← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-six\",\"turn_id\":\"turn-six\",\"tool_name\":\"shell\",\"tool_use_id\":\"observed-six\",\"tool_input\":{\"command\":\"printf observed_hook_result_3a72\"}}")
  let _ ← runHookFixture (← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-six\",\"turn_id\":\"turn-six\",\"tool_name\":\"shell\",\"tool_use_id\":\"missing-six\",\"tool_input\":{\"command\":\"printf unobserved_hook_result_91ce\"}}")
  let _ ← runHookFixture (← hookJson
    "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"session-six\",\"turn_id\":\"turn-six\",\"tool_name\":\"shell\",\"tool_use_id\":\"observed-six\",\"tool_input\":{\"command\":\"printf observed_hook_result_3a72\"},\"tool_response\":{\"output\":\"observed_hook_result_3a72\"}}")
  /- Codex Stop may omit `turn_id`; the session's sole staged turn is unambiguous. -/
  let _ ← runHookFixture (← hookJson
    "{\"hook_event_name\":\"Stop\",\"session_id\":\"session-six\",\"last_assistant_message\":\"completed with one observed native result\"}")
  let sessionSix ← sessionFiles "session-six"
  let some sealedSix ← readPending? sessionSix |
    throw (IO.userError "Stop discarded the fail-soft staged turn")
  check (sealedSix.inFlight.isEmpty && sealedSix.tools.length = 1 &&
      sealedSix.finalMessage.isSome)
    "Stop did not discard only the unresolved reservation"
  let _ ← runHookFixture (← hookJson
    "{\"hook_event_name\":\"SessionEnd\",\"session_id\":\"session-six\"}")
  check (!( ← sessionSix.pending.pathExists))
    "fail-soft turn did not promote its observed work"
  let failSoftGraph ← Persistence.load hookEgg
  let failSoftNodes := failSoftGraph.values.flatMap Value.nodes
  let observedTool : ToolEvent := {
    name := "shell"
    useId := "observed-six"
    input := r#"{"command":"printf observed_hook_result_3a72"}"#
    response := r#"{"output":"observed_hook_result_3a72"}"#
  }
  check (failSoftNodes.contains
        (.text (canonicalToolWork observedTool)) &&
      failSoftNodes.contains (.text (canonicalJson observedTool.response)) &&
      failSoftNodes.contains (.text "completed with one observed native result"))
    "promotion lost observed Work, Outcome, or parent result"
  check (!failSoftNodes.contains (.text "printf unobserved_hook_result_91ce"))
    "an unresolved PreToolUse reservation fabricated persistent Work"

  /-
  A lost connection can omit both Stop and SessionEnd. The next distinct turn
  must preserve terminal tool outcomes without fabricating a parent result or
  asking the user to clean up Eggshell's staging state.
  -/
  let interruptedSession := "session-interrupted"
  let interruptedTurn := "turn-interrupted"
  let interruptedPrompt := "Inspect the interrupted probe"
  let interruptedTool : ToolEvent := {
    name := "shell"
    useId := "interrupted-observed"
    input := r#"{"command":"printf interrupted_observed_62d1"}"#
    response := r#"{"output":"interrupted_observed_62d1"}"#
  }
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", interruptedSession),
    ("cwd", cwd)])
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", interruptedSession),
    ("turn_id", interruptedTurn), ("cwd", cwd), ("prompt", interruptedPrompt)])
  let _ ← runHookFixture (← hookJson
    "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"session-interrupted\",\"turn_id\":\"turn-interrupted\",\"tool_name\":\"shell\",\"tool_use_id\":\"interrupted-observed\",\"tool_input\":{\"command\":\"printf interrupted_observed_62d1\"},\"tool_response\":{\"output\":\"interrupted_observed_62d1\"}}")
  let _ ← runHookFixture (← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-interrupted\",\"turn_id\":\"turn-interrupted\",\"tool_name\":\"shell\",\"tool_use_id\":\"interrupted-unobserved\",\"tool_input\":{\"command\":\"printf interrupted_unobserved_b87e\"}}")
  let interruptedFiles ← sessionFiles interruptedSession
  let reconnect ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", interruptedSession),
    ("cwd", cwd)])
  check (!reconnect.contains "drop")
    "connection recovery required manual deletion of staged work"
  let replay ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", interruptedSession),
    ("turn_id", interruptedTurn), ("cwd", cwd), ("prompt", interruptedPrompt)])
  check (replay == emptyHook)
    "a repeated hook for the active turn was not idempotent"
  let some replayedPending ←
      readPending? interruptedFiles |
    throw (IO.userError "same-turn reconnect lost its staged observations")
  check (replayedPending.tools.length = 1 && replayedPending.inFlight.length = 1)
    "same-turn reconnect changed staged native occurrences"
  let continued ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", interruptedSession),
    ("turn_id", "turn-after-interruption"), ("cwd", cwd),
    ("prompt", "Continue from the interrupted probe")])
  check (!continued.contains "\"decision\":\"block\"")
    "a recovered partial turn blocked subsequent work"
  let some continuedPending ←
      readPending? interruptedFiles |
    throw (IO.userError "recovery did not start the next staged turn")
  check (continuedPending.turnId = "turn-after-interruption")
    "recovery did not replace the interrupted stage with the next turn"
  let recoveredGraph ← Persistence.load hookEgg
  let recoveredOutcomes := recoveredGraph.values.filterMap OutcomeEdge.fromValue?
  let recoveredWork := Value.text (canonicalToolWork interruptedTool)
  let recoveredResult := Value.text (canonicalJson interruptedTool.response)
  check (recoveredOutcomes.any fun edge =>
      edge.work == recoveredWork && edge.outcome == recoveredResult)
    "connection recovery lost an observed native Outcome"
  check (!recoveredOutcomes.any fun edge => edge.work == .text interruptedPrompt)
    "connection recovery fabricated a final parent Outcome"
  let recoveredAll := recoveredGraph.values.filterMap AllEdge.fromValue?
  check (recoveredAll.any fun edge =>
      edge.parent == .text interruptedPrompt &&
      edge.children.contains recoveredWork &&
      edge.children.contains (HandoffRemainder.value interruptedPrompt))
    "connection recovery did not leave the interrupted parent Work open"
  check (!(recoveredGraph.values.flatMap Value.nodes).contains
      (.text "printf interrupted_unobserved_b87e"))
    "connection recovery promoted an operation without a terminal result"

  /- Closing a chat retains observed work even if Stop never arrived. -/
  let closedSession := "session-closed-interruption"
  let closedFiles ← sessionFiles closedSession
  let closedPending : PendingTurn := {
    replayedPending with
    sessionId := closedSession
    turnId := "closed-turn"
    prompt := "Closed investigation"
    tools := [interruptedTool]
  }
  writeJson closedFiles.state ({ profile := "work" } : ThreadState)
  writeJson closedFiles.pending closedPending
  let closeEvent := Lean.Json.mkObj [
    ("hook_event_name", "SessionEnd"), ("session_id", closedSession)]
  let _ ← runHookFixture closeEvent
  check (!(← closedFiles.pending.pathExists)) "closed turn remained staged after promotion"
  let closedGraph ← Persistence.load hookEgg
  let closedOutcomes := closedGraph.values.filterMap OutcomeEdge.fromValue?
  check (closedOutcomes.any fun edge =>
      edge.work == recoveredWork && edge.outcome == recoveredResult)
    "SessionEnd discarded a terminal tool outcome"
  check (!(closedOutcomes.any fun edge => edge.work == .text closedPending.prompt))
    "SessionEnd fabricated a final answer"
  let searchable := SemanticMatcher.outcomeWorkItems closedGraph.values
  check (searchable.any fun item => item.text.contains "interrupted_observed_62d1")
    "interrupted observations became invisible to semantic search"
  check ((closedGraph.values.filterMap AllEdge.fromValue?).any fun edge =>
      edge.parent == .text closedPending.prompt && edge.children.contains recoveredWork &&
        edge.children.contains (HandoffRemainder.value closedPending.prompt))
    "SessionEnd lost the open remainder"
  let _ ← runHookFixture closeEvent
  check ((← Persistence.load hookEgg).revision == closedGraph.revision)
    "repeated SessionEnd promoted the same turn twice"
  /- Terminal hooks may arrive in either order, even after the writer consumed
     the deferred job. The answer belongs to that old turn, not the next one. -/
  let lateAnswer := "Closed investigation final answer d9e462"
  let lateStop := Lean.Json.mkObj [
    ("hook_event_name", "Stop"), ("session_id", closedSession),
    ("turn_id", closedPending.turnId), ("last_assistant_message", lateAnswer)]
  let _ ← runHookFixture lateStop
  let lateGraph ← Persistence.load hookEgg
  check ((lateGraph.values.filterMap OutcomeEdge.fromValue?).any fun edge =>
      edge.work == .text closedPending.prompt && edge.outcome == .text lateAnswer)
    "SessionEnd before Stop discarded the final answer"
  check ((lateGraph.values.filterMap OutcomeEdge.fromValue?).any fun edge =>
      edge.work == recoveredWork && edge.outcome == recoveredResult)
    "late Stop discarded an already saved observation"
  let _ ← runHookFixture lateStop
  check ((← Persistence.load hookEgg).revision == lateGraph.revision)
    "repeated late Stop changed the committed graph"
  let nextClosedPending := { closedPending with
    turnId := "next-closed-turn", prompt := "Next investigation", tools := [] }
  writeJson closedFiles.pending nextClosedPending
  let beforeLateState ← readState? closedFiles
  let _ ← runHookFixture lateStop
  check ((← readPendingBase? closedFiles).map Lean.toJson == some (Lean.toJson nextClosedPending))
    "late Stop sealed the next turn"
  check ((← readState? closedFiles).map Lean.toJson == beforeLateState.map Lean.toJson)
    "late Stop invalidated the next turn's search context"
  let lateTool := { interruptedTool with
    useId := "late-terminal-observation", response := r#"{"output":"late_observed_381a"}"# }
  let lateInput ← IO.ofExcept (Lean.Json.parse lateTool.input)
  let lateResponse ← IO.ofExcept (Lean.Json.parse lateTool.response)
  let latePost := Lean.Json.mkObj [
    ("hook_event_name", "PostToolUse"), ("session_id", closedSession),
    ("turn_id", closedPending.turnId), ("tool_name", lateTool.name),
    ("tool_use_id", lateTool.useId), ("tool_input", lateInput),
    ("tool_response", lateResponse)]
  captureTerminal latePost
  let _ ← runHookFixture latePost
  let latePostGraph ← Persistence.load hookEgg
  check ((latePostGraph.values.filterMap OutcomeEdge.fromValue?).any fun edge =>
      edge.work == .text (canonicalToolWork lateTool) &&
      edge.outcome == .text (canonicalJson lateTool.response))
    "an old turn's late terminal result was lost after the deferred queue drained"
  check ((← readPendingBase? closedFiles).map Lean.toJson == some (Lean.toJson nextClosedPending))
    "an old turn's late result mutated the next turn"
  check ((latePostGraph.values.filterMap OutcomeEdge.fromValue?).any fun edge =>
      edge.work == .text closedPending.prompt && edge.outcome == .text lateAnswer)
    "late observation erased the final answer"
  let freshSelection : Config.Selection := {
    label := "recovered", semanticMatcher := none
    read := [{ name := "work", path := hookEgg }], write := none, handoffChars := 120000
  }
  let restored ← automaticHandoff freshSelection (canonicalToolWork interruptedTool) [] true
  check (restored.any fun handoff => handoff.text.contains "interrupted_observed_62d1")
    "a new chat could not reuse the closed chat's observed work"

  /- Failed persistence must not erase the only copy of an interrupted turn. -/
  let badTarget := closedFiles.directory / "not-an-egg"
  Persistence.privateDirectory badTarget
  writeJson closedFiles.pending { closedPending with write := some badTarget.toString }
  let failed ← try
    let _ ← runHookFixture closeEvent
    pure false
    catch _ => pure true
  check (!failed && (← (closedFiles.directory / "deferred").pathExists))
    "failed persistence blocked the hook or erased the retry queue"
  let afterFailure := Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", closedSession),
    ("turn_id", "after-save-failure"), ("cwd", cwd), ("prompt", "Continue ordinary work")]
  let reply ← runHookFixture afterFailure
  check (!reply.contains "drop" && !reply.contains "\"decision\":\"block\"")
    "saving failed and Eggshell required the user to drop work"
  let some newPending ← readPending? closedFiles |
    throw (IO.userError "save failure prevented the next turn from being observed")
  check (newPending.turnId == "after-save-failure") "new turn reused the failed pending slot"
  let deferred := closedFiles.directory / "deferred" /
    (SemanticMatcher.contentKey (.text closedPending.turnId) ++ ".json")
  let some saved ← (readJson? deferred : IO (Option PendingTurn)) |
    throw (IO.userError "save failure lost the deferred turn")
  check (saved.tools.length == 1 && saved.inFlight.length == 1)
    "deferral changed the interrupted observations"
  IO.FS.removeDir badTarget
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", closedSession),
    ("turn_id", "after-repair"), ("cwd", cwd), ("prompt", "Continue after repair")])
  check (!(← deferred.pathExists)) "deferred save was not retried automatically"
  let retried := (← Persistence.load badTarget).values.filterMap OutcomeEdge.fromValue?
  check (retried.any fun edge => edge.work == recoveredWork && edge.outcome == recoveredResult)
    "automatic retry did not restore the terminal observation"

  /- A turn interrupted before any terminal tool result has no work to retain. -/
  let emptyRecoverySession := "session-empty-interruption"
  let beforeEmptyRecovery ← Persistence.load hookEgg
  let beforeEmptySnapshot ← DB.PageMap.pin hookEgg
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"), ("session_id", emptyRecoverySession),
    ("cwd", cwd)])
  let _ ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", emptyRecoverySession),
    ("turn_id", "empty-interrupted"), ("cwd", cwd),
    ("prompt", "Start but do not finish a probe")])
  let _ ← runHookFixture (← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"session-empty-interruption\",\"turn_id\":\"empty-interrupted\",\"tool_name\":\"shell\",\"tool_use_id\":\"empty-unobserved\",\"tool_input\":{\"command\":\"printf empty_unobserved_41ca\"}}")
  let resumedEmpty ← runHookFixture (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"), ("session_id", emptyRecoverySession),
    ("turn_id", "after-empty-interruption"), ("cwd", cwd),
    ("prompt", "Continue without prior observations")])
  check (!resumedEmpty.contains "\"decision\":\"block\"")
    "an empty interrupted turn blocked subsequent work"
  -- A completed search may publish derived memo rows. A physical page-root
  -- revision therefore does not identify new observed work. Keep the complete
  -- authority, roots and Union meaning unchanged, and reject any nonneutral
  -- publication in the intervening writer chain.
  let afterEmptyRecovery ← Persistence.load hookEgg
  let afterEmptySnapshot ← DB.PageMap.pin hookEgg
  check (afterEmptyRecovery.authority == beforeEmptyRecovery.authority &&
      afterEmptyRecovery.values == beforeEmptyRecovery.values &&
      decide (afterEmptyRecovery.unions.map (·.edge) = beforeEmptyRecovery.unions.map (·.edge)) &&
      (← DemandMemo.agree afterEmptySnapshot beforeEmptySnapshot.head))
    "an interrupted turn without observed outcomes changed authority, roots, Unions or published a nonneutral delta"
  IO.println "PASS native history delta, independent session handoff, compaction restore"

def waitHook (task : Task (Except IO.Error String)) : IO String := do
  match ← IO.wait task with
  | .ok output => pure output
  | .error error => throw error

def testDaemonConcurrency : IO Unit := do
  let root ← hookTestRoot
  prepareTestProject root
  let endpointFile ← Plugin.Daemon.endpointPath "daemon-parallel"
  if ← endpointFile.pathExists then IO.FS.removeFile endpointFile
  let daemon ← IO.asTask (Plugin.Daemon.run "daemon-parallel") .dedicated
  let startupDeadline := (← IO.monoMsNow) + 3000
  let mut found := none
  while found.isNone && (← IO.monoMsNow) < startupDeadline do
    found ← Plugin.Daemon.Startup.ready? "daemon-parallel" startupDeadline
    if found.isNone then IO.sleep 10
  let some endpoint := found | throw (IO.userError "parallel fixture daemon did not start")
  let cwd := root.toString
  let send (input : Lean.Json) := Plugin.Daemon.exchange endpoint "hook" input
  let _ ← send (Lean.Json.mkObj [
    ("hook_event_name", "SessionStart"),
    ("session_id", "daemon-parallel"), ("cwd", cwd)])
  let _ ← send (Lean.Json.mkObj [
    ("hook_event_name", "UserPromptSubmit"),
    ("session_id", "daemon-parallel"), ("turn_id", "daemon-turn"),
    ("cwd", cwd), ("prompt", "Inspect two independent probes")])
  let preOne ← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"daemon-parallel\",\"turn_id\":\"daemon-turn\",\"tool_name\":\"shell\",\"tool_use_id\":\"daemon-one\",\"tool_input\":{\"command\":\"printf daemon_probe_alpha_91b3\"}}"
  let preTwo ← hookJson
    "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"daemon-parallel\",\"turn_id\":\"daemon-turn\",\"tool_name\":\"shell\",\"tool_use_id\":\"daemon-two\",\"tool_input\":{\"command\":\"printf daemon_probe_beta_4c72\"}}"
  let firstPre ← IO.asTask (send preOne) .dedicated
  let secondPre ← IO.asTask (send preTwo) .dedicated
  let _ ← waitHook firstPre
  let _ ← waitHook secondPre
  let files ← sessionFiles "daemon-parallel"
  let some reserved ← readPending? files |
    throw (IO.userError "daemon lost the concurrent staged turn")
  check (reserved.inFlight.length = 2)
    "daemon did not linearize two concurrent native Work reservations"
  let postOne ← hookJson
    "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"daemon-parallel\",\"turn_id\":\"daemon-turn\",\"tool_name\":\"shell\",\"tool_use_id\":\"daemon-one\",\"tool_input\":{\"command\":\"printf daemon_probe_alpha_91b3\"},\"tool_response\":{\"output\":\"daemon_probe_alpha_91b3\"}}"
  let postTwo ← hookJson
    "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"daemon-parallel\",\"turn_id\":\"daemon-turn\",\"tool_name\":\"shell\",\"tool_use_id\":\"daemon-two\",\"tool_input\":{\"command\":\"printf daemon_probe_beta_4c72\"},\"tool_response\":{\"output\":\"daemon_probe_beta_4c72\"}}"
  let firstPost ← IO.asTask (send postOne) .dedicated
  let secondPost ← IO.asTask (send postTwo) .dedicated
  let _ ← waitHook firstPost
  let _ ← waitHook secondPost
  let some completed ← readPending? files |
    throw (IO.userError "daemon lost concurrent native results")
  check (completed.inFlight.isEmpty && completed.tools.length = 2)
    "daemon did not close both concurrent native Work occurrences"
  let _ ← send (← hookJson
    "{\"hook_event_name\":\"Stop\",\"session_id\":\"daemon-parallel\",\"turn_id\":\"daemon-turn\",\"last_assistant_message\":\"both probes completed\"}")
  let _ ← send (← hookJson
    "{\"hook_event_name\":\"SessionEnd\",\"session_id\":\"daemon-parallel\"}")
  flushDeferred "daemon-parallel" ((← IO.monoMsNow) + 3000)
  let _ ← Plugin.Daemon.exchange endpoint "shutdown"
  match ← IO.wait daemon with
  | .ok 0 => pure ()
  | .ok code => throw (IO.userError s!"eggshelld exited with {code}")
  | .error error => throw error
  check (!(← files.pending.pathExists))
    "concurrent daemon turn was not promoted atomically"
  IO.println "PASS concurrent daemon clients preserve one staged turn"

def testDeliveryReconciliation : IO Unit := do
  let original := "first observation 日本語🐣; second observation is independent; optional old context"
  let context : ContextDelivery := {
    owner := "owner", outcome := "result", sourceChars := original.length
    cues := [(0, 35)]
    leading := "recorded evidence\n", trailing := "\nend evidence"
    fragments := [{first := 0, original}] }
  let part : DeliveryPart := {keys := context.keys, text := context.render, context := some context}
  let packet : DeliveryPacket := {header := "reference data", footer := "\nend reference", parts := [part]}
  let handoff : Handoff := {
    text := packet.render, packet := some packet, reason := "advisory"
    deliveredGraphs := part.keys, completed := 0, advisory := 1
    localUnions := 0, coveredFragments := [], blocksCurrent := false }
  let receipt := "e:owner:result:0:20"
  let some pending := handoff.reconcileDelivery [receipt] 10000 10000 |
    throw (IO.userError "a parallel receipt discarded the genuinely new part of a cue")
  let some rest := pending.handoff.packet.bind (·.parts.head?) | throw (IO.userError "missing reconciled part")
  let some remaining := rest.context | throw (IO.userError "missing bounded original context")
  check (remaining.fragments.map (·.first) == [20] &&
      remaining.fragments.map (·.original) == [(original.drop 20).copy] &&
      !pending.handoff.blocksCurrent && pending.handoff.sourceCheckpoints.isEmpty &&
      pending.handoff.deliveredGraphs == [s!"e:owner:result:20:{original.length}"])
    "late reconciliation repeated old data, changed original Unicode or invented completion"
  check ((handoff.reconcileDelivery ["e:owner:result:0:35"] 10000 10000).isNone)
    "an exhausted meaning cue unlocked optional peripheral context"
  check ((handoff.reconcileDelivery (receipt :: pending.handoff.deliveredGraphs) 10000 10000).isNone)
    "parallel publication still repeated the same evidence"
  check ((handoff.reconcileDelivery ["e:other:result:0:35", "e:owner:old-result:0:35",
      "e:owner:result:0:999999"] 10000 10000).any fun result => result.handoff.text == handoff.text)
    "foreign, old-version or invalid receipts hid current data"
  let next := {context with cues := [(45, 60)]}
  let nextPart : DeliveryPart := {keys := next.keys, text := next.render, context := some next}
  let nextPacket := {packet with parts := [nextPart]}
  check (({handoff with packet := some nextPacket, text := nextPacket.render}.reconcileDelivery
      ["e:owner:result:0:35"] 10000 10000).isSome)
    "a genuinely new meaning-selected cue was suppressed"
  check ((handoff.reconcileDelivery [] 5 5).isNone &&
      ({handoff with text := "inconsistent envelope"}.reconcileDelivery [] 10000 10000).isNone)
    "publication bypassed byte bounds or accepted inconsistent original data"
  let stamp : RequestStamp := {turn := "question", epoch := 9, deadline := 100}
  let offer : DeliveryOffer := {id := "parallel", stamp, graphs := context.keys, text := context.render, reason := "advice"}
  let state : ThreadState := {profile := "work", epoch := 9, offers := [offer]}
  check ((handoff.reconcileDelivery (state.deliveryClaims "question" 50) 10000 10000).isNone &&
      (handoff.reconcileDelivery (state.deliveryClaims "question" 101) 10000 10000).isSome &&
      state.deliveredGraphs.isEmpty && (compactState state).offers.isEmpty)
    "live offers duplicated evidence or expired/unacknowledged offers consumed it permanently"
  let accepted := acceptOffer state "question" 50 offer
  let next := {accepted with
    epoch := 10, offers := [],
    deliveredGraphs := promptClaims accepted.deliveredGraphs}
  check ((handoff.reconcileDelivery (next.deliveryClaims "follow-up" 51) 10000 10000).isNone &&
      (handoff.reconcileDelivery (compactState next).deliveredGraphs 10000 10000).isSome)
    "acknowledged evidence repeated on a new prompt or failed to return after compaction"
  let planned := {context with planKey := "p:owner:result:question"}
  let plannedPart : DeliveryPart := {keys := planned.keys, text := planned.render, context := some planned}
  check ((plannedPart.remaining [planned.planKey]).isNone &&
      (plannedPart.remaining []).isSome && !(planned.keys.any (·.startsWith "g:")))
    "an advisory plan iterated old unselected candidates or falsely claimed whole-Outcome delivery"
  -- Fit a deliberately overcrowded original pool before applying receipts.
  -- The old implementation removed the first owner before fitting and thus
  -- promoted the next old owner on each operation under the same question.
  let low := {planned with owner := "old-periphery", planKey := "p:old-periphery:result:question"}
  let lowPart : DeliveryPart := {keys := low.keys, text := low.render, context := some low}
  let fit := fun history => fitWholeSlices plannedPart.text.length (fun p : DeliveryPart => p.text)
    ([plannedPart, lowPart].filter fun p =>
      p.keys.any (!(referencePlanningClaims true history).contains ·))
  let firstPlan := fit []
  let laterPlan := fit planned.keys
  check (firstPlan.map (fun p => (p.keys, p.text)) == laterPlan.map (fun p => (p.keys, p.text)) && laterPlan.length == 1 &&
      (laterPlan.filterMap (·.remaining planned.keys)).isEmpty)
    "receipt subtraction refilled an unchanged query from lower-ranked old owners"
  let changed := {planned with outcome := "new-observation", planKey := "p:owner:new-observation:question"}
  let changedPart : DeliveryPart := {keys := changed.keys, text := changed.render, context := some changed}
  check ((changedPart.remaining planned.keys).isSome)
    "an old presentation plan suppressed a separately observed new outcome"
  let frontier : AdvisoryFrontier := {identity := "db:original", nextRoot := 10}
  let later : AdvisoryFrontier := {frontier with nextRoot := 12}
  let receipts := [advisoryFrontierKey "human:question" frontier]
  let withFrontier := {handoff with deliveredGraphs := handoff.deliveredGraphs ++ receipts}
  let some frontierPacket := withFrontier.reconcileDelivery [] 10000 10000 |
    throw (IO.userError "accepted packet lost its advisory publication frontier")
  let accepted := addDeliveredGraphs {profile := "work"} frontierPacket.handoff.deliveredGraphs
  check (accepted.deliveredGraphs.contains receipts.head! &&
      !(compactState accepted).deliveredGraphs.contains receipts.head!)
    "late reconciliation lost the frontier or compaction kept a forgotten advisory epoch"
  let oldPosition : AdvisoryPosition := ⟨later, 102, 9, by decide⟩
  let newPosition : AdvisoryPosition := ⟨later, 105, 10, by decide⟩
  let foreignPosition : AdvisoryPosition := ⟨{later with identity := "db:other"}, 102, 9, by decide⟩
  check (acceptedAdvisoryFrontier "human:question" frontier.identity receipts == some 10 &&
      !advisoryOwnerAllowed "human:question" receipts [oldPosition] &&
      advisoryOwnerAllowed "human:question" receipts [newPosition] &&
      advisoryOwnerAllowed "new human question" receipts [oldPosition] &&
      advisoryOwnerAllowed "human:question" receipts [foreignPosition] &&
      advisoryOwnerAllowed "human:question" receipts [oldPosition, foreignPosition] &&
      advisoryOwnerAllowed "human:question" [] [oldPosition] &&
      acceptedAdvisoryFrontier "human:question" frontier.identity ["a:corrupt"] == none)
    "question frontier admitted reranked old observations or lost new/source/epoch data"
  check (!advisoryTransportAllowed false [.text "old owner"] (.text "old owner") &&
      advisoryTransportAllowed true [.text "old owner"] (.text "old owner"))
    "advisory frontier suppressed independently grounded native work"
  let firstKey := contextPlanKey "owner" "result" "question"
  let nextKey := contextPlanKey "owner" "result" "new human question"
  let firstCue := {planned with planKey := firstKey}
  let rerankedCue := {firstCue with cues := [(45, 60)], fragments := [{first := 45, original := "independent"}]}
  let rerankedPart := {plannedPart with keys := rerankedCue.keys, text := rerankedCue.render, context := some rerankedCue}
  let nextCue := {rerankedCue with planKey := nextKey}
  let firstCuePart := {plannedPart with keys := firstCue.keys, text := firstCue.render, context := some firstCue}
  let nextCuePart := {plannedPart with keys := nextCue.keys, text := nextCue.render, context := some nextCue}
  check (firstKey != nextKey &&
      (firstCuePart.remaining [firstKey]).isNone &&
      (rerankedPart.remaining [firstKey]).isNone &&
      (nextCuePart.remaining [firstKey]).isSome)
    "index reranking reopened an accepted observation or a new human question lost its evidence"
  let updatedCue := {rerankedCue with outcome := "updated original observation", planKey := contextPlanKey "owner" "updated original observation" "question"}
  let updatedPart := {plannedPart with keys := updatedCue.keys, text := updatedCue.render, context := some updatedCue}
  check ((updatedPart.remaining [firstKey]).isSome)
    "a question plan suppressed the data of a separately recorded source update"
  check (contextPlanQuestion "human scope" "first lookup" true false == "human scope" &&
      contextPlanQuestion "human scope" "different lookup" true false == "human scope" &&
      contextPlanQuestion "human scope" "first lookup" false true == "human scope" &&
      contextPlanQuestion "human scope" "completed lookup" true true == "completed lookup")
    "a native proposal changed advisory scope or advice suppressed a concrete grounded demand"
  let compacted := compactState {state with deliveredGraphs := firstCue.keys}
  check ((firstCuePart.remaining compacted.deliveredGraphs).isSome)
    "compaction retained an advisory plan after native context forgot its evidence"
  check (surroundingEvidenceQuery "list unrelated candidates" (some "question") ==
      surroundingEvidenceQuery "read a different branch" (some "question") &&
      surroundingEvidenceQuery "read a different branch" (some "question") == "question" &&
      surroundingEvidenceQuery "native request" none == "native request")
    "tool changes reopened surrounding history outside the human question"
  check (sourcePositionQuery "read a particular missing record" (some "original question") true ==
      "original question" &&
      sourcePositionQuery "read a particular missing record" (some "original question") false == "original question" &&
      sourcePositionQuery "read unrelated configuration" (some "original question") true ==
        sourcePositionQuery "read a particular missing record" (some "original question") true &&
      sourcePositionQuery "native request without a question" none true == "native request without a question" &&
      refineSourcePositions [3, 13] [27, 3] == [27, 3, 13] &&
      refineSourcePositions [3, 13] [] == [3, 13])
    "a tool changed advisory question/positions or removed an original observation"
  let evidenceOwner := Value.text "original observation"
  let otherEvidence := Value.text "connected observation"
  check (prioritizedEvidence [(evidenceOwner, [3, 13])]
      [(evidenceOwner, [27, 3]), (otherEvidence, [5])] ==
      [(evidenceOwner, [27, 3, 13]), (otherEvidence, [5])] &&
      prioritizedEvidence [(evidenceOwner, [3, 13])] [] == [(evidenceOwner, [3, 13])])
    "question-focused evidence lost its original cues, order or connected source"
  check (!lookupContextAllowed true true false none &&
      lookupContextAllowed true true false (some []) &&
      lookupContextAllowed true true false (some [27, 3]) &&
      lookupContextAllowed false true false none &&
      lookupContextAllowed true true true none)
    "native lookup reopened old question positions or lost focused graph data / grounded completion"
  let briefPolicy := "Use the recorded evidence."
  let extendedPolicy := String.ofList (List.replicate 1950 'x')
  let price := fun policy => policyPacketCost policy
    (27000 + policy.length, 28000 + policy.utf8ByteSize)
  check (price briefPolicy == price extendedPolicy && (price briefPolicy).2 ≥ 28000)
    "longer handoff guidance silently reduced the evidence envelope"
  let encoded := encodedTextBody "original line\n日本語🐣"
  let fragment : DeliveryFragment := {first := 101, original := encoded, decoded := true}
  let shifted := fragment.remaining [⟨101, 109, by decide⟩]
  check (shifted.all (fun item => item.first ≥ 109) &&
      shifted.all (fun item => item.original.length ≤ 2048) &&
      fragment.render.contains "日本語🐣")
    "late subtraction altered encoded original text or exceeded the bounded fragment"
  let freshContext : ContextDelivery := {
    context with
    envelopeKey := "f:outcome:owner:result"
    leading := "full original Work and provenance\n"
    sourceNoticeKey := "f:source:owner:unchanged"
    sourceNotice := "recorded file dependencies unchanged\n"}
  let update := freshContext.remainingEnvelope [freshContext.envelopeKey, freshContext.sourceNoticeKey]
  check (Lean.toJson update.fragments == Lean.toJson freshContext.fragments &&
      !update.render.contains "full original Work" && !update.render.contains "dependencies unchanged" &&
      update.render.contains original && update.render.contains "Additional original excerpts")
    "additional evidence repeated an accepted envelope or discarded original data"
  let changedNotice := {freshContext with sourceNoticeKey := "f:source:owner:changed", sourceNotice := "changed dependency\n"}
  check ((changedNotice.remainingEnvelope [freshContext.envelopeKey, freshContext.sourceNoticeKey]).render.contains "changed dependency")
    "an acknowledged old status suppressed a new source change"
  let receiptPacket : DeliveryPacket := {packet with frames := [
    {key := "f:policy", text := "prior policy\n"},
    {key := "f:links:owner", text := "original owner relationships\n", owners := ["owner"]},
    {key := "f:links:removed", text := "unrelated removed owner\n", owners := ["removed"]}]}
  check ((receiptPacket.remainingFrames [part] ["f:policy"]).map (·.key) == ["f:links:owner"] &&
      (receiptPacket.remainingFrames [] ["f:policy"]).isEmpty)
    "late receipt reconciliation repeated policy or retained relationships for removed evidence"
  let command := String.ofList (List.replicate 1400 'w')
  let data := "a natural-language observation, not a source-code symbol" ++
    String.ofList (List.replicate 1500 'd')
  let focusOwner := OutcomeEdge.make (.text command) (.text data) [] (by simp) (by simp)
  let originalWindows := SearchRank.windows (Persistence.Store.searchText focusOwner)
  let focusedWindows := evidenceSearchWindows focusOwner
  check (focusedWindows.length == originalWindows.length &&
      (focusedWindows.take 3).all String.isEmpty &&
      focusedWindows[4]? == originalWindows[4]? &&
      focusedWindows.any (·.contains "natural-language observation") &&
      !(focusedWindows.any (·.contains (String.ofList (List.replicate 10 'w')))))
    "a previous command contaminated graph-evidence scoring or moved original result coordinates"
  IO.println "PASS late publication: no duplicate ranges, no peripheral refill, new cue retention, receipt expiry and byte bounds"

def testLifecycle : IO Unit := IO.FS.withTempDir fun incremental => do
  testDeliveryReconciliation
  let session := "lifecycle-fencing"
  let files ← sessionFiles session
  let pending := { seed with sessionId := session, turnId := "current", finalMessage := none }
  let initial : ThreadState := { profile := "work", epoch := 8, deliveredGraphs := ["g:old"] }
  let now ← IO.monoMsNow
  let offer : DeliveryOffer := {
    id := "receipt", stamp := { turn := "current", epoch := 8, deadline := now + 10000 },
    graphs := ["g:new"], text := "evidence", reason := "observed" }
  withSession session fun files => do
    writeJson files.pending pending
    writeJson files.state { initial with offers := [offer] }
  check (!(← acknowledge session "missing")) "missing offer was acknowledged as accepted"
  let some noReceipt ← readState? files | throw (IO.userError "missing state")
  check (noReceipt.deliveredGraphs == initial.deliveredGraphs)
    "an unacknowledged result was treated as delivered"
  for stamp in [
      { offer.stamp with turn := "old" },
      { offer.stamp with epoch := 7 },
      { offer.stamp with deadline := now }] do
    withSession session fun files =>
      writeJson files.state { initial with offers := [{ offer with stamp }] }
    check (!(← acknowledge session "receipt")) "expired or stale offer was acknowledged as accepted"
    let some rejected ← readState? files | throw (IO.userError "missing state")
    check (rejected.deliveredGraphs == initial.deliveredGraphs && rejected.lastHandoff == "")
      "a stale or expired receipt published evidence"
  withSession session fun files => writeJson files.state { initial with offers := [offer] }
  check (← acknowledge session "receipt") "valid offer acknowledgement did not report acceptance"
  let some accepted ← readState? files | throw (IO.userError "missing state")
  check (accepted.deliveredGraphs.contains "g:new" && accepted.lastHandoff == "evidence")
    "a current acknowledged result was not published"
  let compacted := compactState { accepted with deliveredGraphs := ["g:new", "h:old", "d:once"] }
  check (compacted.deliveredGraphs == ["d:once"] && compacted.offers.isEmpty)
    "compaction re-armed a checkpoint or retained an old delivery offer"

  let target := incremental / "incremental.egg"
  let partialTurn := { seed with finalMessage := none, tools := seed.tools.take 1 }
  let _ ← promoteObservations partialTurn target
  let first ← Persistence.load target
  let expected ← IO.ofExcept (stagedGraphValues partialTurn)
  check (first.values == expected.eraseDups)
    "an incremental save fabricated a parent completion or unfinished invocation"
  let _ ← promoteObservations partialTurn target
  let replayed ← Persistence.load target
  check (replayed.values == first.values && replayed.revision == first.revision)
    "replaying a committed observation changed the authority"
  let _ ← promote seed target
  let final ← Persistence.load target
  check (expected.all final.values.contains)
    "final promotion lost an already saved intermediate observation"

  -- A journal can supply a new parent edge for an already committed Outcome.
  -- Deduplicating its bytes must not discard the child's new graph membership.
  let overlapTarget := incremental / "incremental-overlap.egg"
  let _ ← Persistence.appendPrepared overlapTarget fun graph => do
    let some tx := (Transaction.begin graph).stageValues? (observedRoots partialTurn) |
      throw "invalid observation fixture"
    pure (tx, ())
  let selection : Config.Selection := {
    label := "overlap", semanticMatcher := none, write := none,
    read := [{ name := "overlap", path := overlapTarget }], handoffChars := 120000 }
  let some tool := partialTurn.tools.head? | throw (IO.userError "empty observation fixture")
  let overlapping ← automaticHandoff selection (canonicalToolWork tool) [] true none expected
  check (overlapping.any (·.blocksCurrent))
    "deduplicating a saved Outcome lost its staged parent edge"

  withSession session fun files => IO.FS.writeFile files.state "tr"
  let _ ← dispatchHook (Lean.Json.mkObj [
    ("hook_event_name", "PostCompact"), ("session_id", session)])
  let some repaired ← readState? files | throw (IO.userError "corrupt state was not replaced")
  check (!repaired.enabled) "corrupt state repeatedly poisoned the hook lifecycle"
  let quarantined := (← files.directory.readDir).any (·.fileName.startsWith "state.json.corrupt-")
  check quarantined "corrupt state was destroyed instead of retained"
  IO.println "PASS delivery fencing, incremental observations, idempotent replay, corrupt state recovery"

def testBackgroundIndexRecovery : IO Unit := do
  let session := "index-recovery"
  let files ← sessionFiles session
  let target := ((← IO.currentDir) / testRoot / "indexed.egg").normalize
  let executable ← IO.appPath
  let marker := files.directory / "rejected-index-ack"
  if ← marker.pathExists then IO.FS.removeFile marker
  let tool : ToolEvent := {
    name := "shell", useId := "indexed-observation"
    input := r#"{"command":"printf index_unique_observation"}"#
    response := r#"{"output":"index_unique_observation"}"# }
  let pending : PendingTurn := { seed with
    sessionId := session, turnId := "index-recovery-turn"
    prompt := "record observed evidence"
    semanticMatcher := some [executable.toString, "semantic-provider-fixture",
      "retry-index", marker.toString]
    write := some target.toString, tools := [tool] }
  queueCheckpoint files pending
  let entries ← (files.directory / "checkpoints").readDir
  let some queued := entries.find? (·.fileName.endsWith ".json") |
    throw (IO.userError "missing index recovery queue")
  let payload := Lean.Json.mkObj [
    ("session", .str session), ("path", .str queued.path.toString)]
  let published ← Worker.exchange session "save" payload ((← IO.monoMsNow) + 3000)
  check (published.any fun json => json.getArr?.isOk)
    "indexing failure prevented durable publication"
  check (!(← queued.path.pathExists) && !(← marker.pathExists))
    "writer waited for or started the semantic indexer"
  let registered ← registerIndexTarget (← DB.PageMap.pin target) (pending.semanticMatcher.getD [])
  let ticketDirectory ← registered.indexes (← DB.PageMap.pin target)
  let tickets ← ticketDirectory.readDir
  check (tickets.size == 1) "publication did not retain one index ticket"
  let some ticketEntry := tickets[0]? | throw (IO.userError "missing index ticket")
  let ticketPath := ticketEntry.path
  let ticketText ← IO.FS.readFile ticketPath
  let some ticket ← (readJson? ticketPath : IO (Option IndexTicket)) |
    throw (IO.userError "missing ticket fixture")
  check (ticketText.length < 1024 && !ticketText.contains "index_unique_observation")
    "index queue copied the observed body instead of referencing it"
  let indexPayload := Lean.Json.mkObj [("target", Lean.toJson registered),
    ("paths", Lean.toJson [ticketPath.toString])]
  let first ← Worker.exchange session "index" indexPayload ((← IO.monoMsNow) + 3000)
  check (first.any fun json => (json.getObjValAs? String "error").isOk)
    "an invalid index acknowledgement was accepted"
  check (← ticketPath.pathExists)
    "index failure erased its only replayable queue entry"
  let saved ← Persistence.load target
  check ((observedRoots pending).all saved.values.contains)
    "index failure lost an already committed tool observation"
  check ((committedPromotion? saved { outcomeRelations := [.text "invented owner"] }).isNone)
    "an index batch accepted an owner absent from the committed snapshot"
  let bytes ← IO.FS.readFile (target / "head")
  let second ← Worker.exchange session "index" indexPayload ((← IO.monoMsNow) + 3000)
  check (second.any fun json => (Lean.fromJson? json : Except String Nat).toOption == some 1)
    "unchanged durable queue could not resume after index failure"
  check (!(← ticketPath.pathExists))
    "successful index acknowledgement left the committed queue entry"
  check ((← IO.FS.readFile (target / "head")) == bytes &&
      (← Persistence.load target).revision == saved.revision)
    "retrying indexing rewrote or duplicated the already committed graph"
  let invalid := { ticket with roots := [indexOwnerKey (.text "invented owner")] }
  writeJson ticketPath invalid
  let rejected ← Worker.exchange session "index" indexPayload ((← IO.monoMsNow) + 3000)
  check (rejected.any fun json => (Lean.fromJson? json : Except String Nat).toOption == some 0)
    "index worker warmed an owner absent from its authority"
  let retained := (← ticketDirectory.readDir).toList.filter
    (·.fileName.startsWith (ticketEntry.fileName ++ ".corrupt-"))
  check (!(← ticketPath.pathExists) && retained.length == 1)
    "unresolved index owner lost its retained metadata or remained ahead of valid work"
  IO.println "PASS independent index failure retains tickets and never republishes the graph"

def semanticProviderFixture (index : Nat := 0)
    (retryMarker : Option System.FilePath := none)
    (batchLog : Option System.FilePath := none)
    (contextWindows : List Nat := []) (nominate : Bool := true)
    (entries : Option (List Nat) := none)
    (indexRelease : Option System.FilePath := none) : IO UInt32 := do
  let input ← IO.getStdin
  let output ← IO.getStdout
  repeat
    let line ← input.getLine
    if line.isEmpty then break
    let json ← IO.ofExcept (Lean.Json.parse line)
    if let .ok items := json.getObjValAs? (Array Lean.Json) "index" then
      let ids ← IO.ofExcept (items.toList.mapM (·.getObjValAs? String "id"))
      if let some log := batchLog then
        let handle ← IO.FS.Handle.mk log .append
        handle.putStrLn (toString ids.length)
        handle.flush
      if let some release := indexRelease then
        let deadline := (← IO.monoMsNow) + 10000
        while !(← release.pathExists) do
          if (← IO.monoMsNow) ≥ deadline then
            throw (IO.userError "index fixture release expired")
          IO.sleep 5
      let ids ← match retryMarker with
        | some marker =>
            if ← marker.pathExists then pure ids
            else
              IO.FS.writeFile marker "first acknowledgement intentionally invalid"
              pure ["invented-index-id"]
        | none => pure ids
      output.putStr ((Lean.Json.mkObj [("indexed", Lean.toJson ids)]).compress ++ "\n")
    else
      -- The real provider persists its acceleration cache across processes.
      -- This fixture tests nomination authority, independently of that cache.
      let documents ← IO.ofExcept (match json.getObjValAs? (Array Lean.Json) "documents" with
        | .ok documents => .ok documents
        | .error _ => json.getObjValAs? (Array Lean.Json) "candidates")
      -- Source-only requests retain authoritative owner order, while primary
      -- discovery groups parents before children. Locate this large-output
      -- fixture by its original window directory, not its incidental slot.
      let index := if contextWindows.isEmpty then index else
        (documents.toList.findIdx? fun document =>
          (document.getObjValAs? (List String) "windows").toOption.any fun windows =>
            contextWindows.all (· < windows.length)).getD index
      let evidence : List SemanticMatcher.WindowChoice :=
        if contextWindows.isEmpty then [] else [⟨index, contextWindows⟩]
      let related := entries.getD (if !nominate then [] else if contextWindows.isEmpty then [index] else [0, index])
      output.putStr ((Lean.Json.mkObj [("related", Lean.toJson related),
        ("ranked", Lean.toJson (List.range documents.size)),
        ("evidence", Lean.toJson evidence)]).compress ++ "\n")
    output.flush
  pure 0

/-- A separate executable entry exercises untrusted interactive pulls. The
fixture rejects text-protocol fallback and checks the exact returned windows. -/
def indexedPullProviderFixture (mode : String) : IO UInt32 := do
  let input ← IO.getStdin
  let output ← IO.getStdout
  let request ← IO.ofExcept (Lean.Json.parse (← input.getLine))
  let documents ← IO.ofExcept (request.getObjValAs? (List Lean.Json) "documents")
  check (documents.length == 1 && !(request.getObjVal? "candidates").isOk)
    "independent provider received full candidate payloads"
  let (document, indices) : Nat × List Nat := match mode with
    | "empty" => (0, [])
    | "too-many" => (0, List.range 33)
    | "duplicate" => (0, [0, 0])
    | "foreign-document" => (1, [0])
    | "foreign-window" => (0, [0, 34])
    | _ => (0, [0, 33])
  let need := (Lean.Json.mkObj [("need_windows", Lean.Json.mkObj [
    ("document", Lean.toJson document), ("indices", Lean.toJson indices)])]).compress
  output.putStrLn need
  output.flush
  let line ← input.getLine
  if line.isEmpty then return 0
  let response ← IO.ofExcept (Lean.Json.parse line)
  let windows ← IO.ofExcept (response.getObjValAs? (List String) "windows")
  check (windows == ["source:0", "source:33"])
    "independent pull received another source or reordered windows"
  if mode == "repeat" then
    output.putStrLn need
    output.flush
    let _ ← input.getLine
  else
    output.putStrLn "{\"related\":[0,0,9999],\"ranked\":[0],\"evidence\":[]}"
    output.flush
  pure 0

def testIndependentProviderBoundary : IO Unit := do
  let executable ← IO.appPath
  let document : Persistence.Store.SearchDocument := {
    owner := 17, work := 5, windows := (List.range 34).map fun index => s!"window:{index}" }
  for mode in ["valid", "empty", "too-many", "duplicate", "foreign-document",
      "foreign-window", "repeat"] do
    let reads ← IO.mkRef ([] : List Nat)
    let response ← SemanticMatcher.nominateIndexed
      [executable.toString, "indexed-pull-provider-fixture", mode]
      "independent request" [document] [] [] fun source index => do
        check (source.owner == document.owner) "pull crossed its source authority"
        reads.modify (· ++ [index.val])
        pure s!"source:{index.val}"
    if mode == "valid" then
      check (response.map (·.related.map (·.document.owner)) == some [document.owner] && (← reads.get) == [0, 33])
        "independent nomination changed duplicate/foreign filtering or bounded pulls"
    else
      check (response.isNone && (← reads.get) == (if mode == "repeat" then [0, 33] else []))
        "invalid pull touched source bytes or repeated a previously supplied window"
  IO.println "PASS independent indexed provider, typed bounded pulls and rejection before source reads"

def indexedEvidenceProviderFixture : IO UInt32 := do
  let input ← IO.getStdin
  let output ← IO.getStdout
  let request ← IO.ofExcept (Lean.Json.parse (← input.getLine))
  let documents ← IO.ofExcept (request.getObjValAs? (List Lean.Json) "documents")
  check (documents.length == 2 && !(request.getObjVal? "candidates").isOk)
    "source focus hydrated Outcome bodies before ranking"
  let ids ← IO.ofExcept (documents.mapM (·.getObjValAs? Nat "id"))
  check (ids == [901, 902]) "source focus renumbered original owners"
  check (documents.all fun document => (document.getObjValAs? DB.Sidecar.Owner "cache").isOk)
    "source focus did not use durable windows"
  output.putStrLn "{\"related\":[1],\"ranked\":[1,0],\"evidence\":[{\"document\":1,\"indices\":[4]},{\"document\":0,\"indices\":[3]}]}"
  output.flush
  pure 0

def testIndexedEvidenceFocus : IO Unit := IO.FS.withTempDir fun root => do
  let executable ← IO.appPath
  let snapshot ← DB.PageMap.create (root / "evidence.egg") (valueEncoding (.text "authority"))
  let cache := DB.Sidecar.Owner.ofSnapshot snapshot
  let body := "Independent condition and observed result 日本語🐣."
  let windows := ["old command", "old command and some observed data", "context", "scope", body]
  let documents := ([901, 902] : List Nat).map fun owner =>
    ({owner, work := owner + 1, windows := windows.map Persistence.Store.windowKey, cache := some cache} :
      Persistence.Store.SearchDocument)
  let some (ranking, positions) ← focusIndexedEvidence
      [executable.toString, "indexed-evidence-provider-fixture"]
      "Explain the independent observation under its recorded conditions" documents |
    throw (IO.userError "complete source-only ranking was unavailable")
  check (ranking == [902, 901] && positions == [(902, [4]), (901, [3])])
    "bounded source focus changed owner/position ordering"
  for workChars in [0, 100, 512, 900] do
    for index in [:5] do
      let whole := String.ofList (List.replicate workChars 'w') ++ "\n" ++ body
      let original := String.ofList ((whole.toList.drop (index * 384)).take 512)
      let expected := String.ofList (((whole.toList.drop (index * 384)).take 512).drop
        (workChars + 1 - index * 384))
      check (evidenceWindowText workChars index original == expected)
        "source-only numerical prefix view changed original Unicode or source coordinates"
  IO.println "PASS source focus before body admission: indexed-only requests, bounded prefix reads, Unicode and original owner/window coordinates"

def refocusProviderFixture : IO UInt32 := do
  let input ← IO.getStdin
  let request ← IO.ofExcept (Lean.Json.parse (← input.getLine))
  let lexical ← IO.ofExcept (request.getObjValAs? (List Nat) "lexical")
  let output ← IO.getStdout
  output.putStrLn (Lean.Json.mkObj [
    ("related", Lean.toJson ([1] : List Nat)),
    ("ranked", Lean.toJson (SearchProvider.presentationRanking "hybrid" 2 [1, 0] lexical)),
    ("evidence", Lean.toJson ([⟨0, [0]⟩, ⟨1, [0]⟩] : List SemanticMatcher.WindowChoice))]).compress
  output.flush
  pure 0

def testObservedRefocus : IO Unit := do
  let left := OutcomeEdge.make (.text "read first record")
    (.text "Alpha condition and original observed result 日本語🐣.") [] (by simp) (by simp)
  let right := OutcomeEdge.make (.text "read second record")
    (.text "Beta condition and an independently observed result 日本語🐣.") [] (by simp) (by simp)
  let roots := [left.work, right.work]
  let support : List (SourceSupport roots [] []) := [
    {owner := left, route := .root left.work (by simp [roots]), provenance := []},
    {owner := right, route := .root right.work (by simp [roots]), provenance := []}]
  let positions := [(left.relation, [0]), (right.relation, [0])]
  let executable ← IO.appPath
  for question in ["Alpha condition", "Beta original observed result 日本語🐣.", ""] do
    let some reused := refocusObservedNeighborhood question support [right.relation, left.relation] positions |
      throw (IO.userError "complete original numerical observation could not be reused")
    let some reference ← focusNeighborhood [executable.toString, "refocus-provider-fixture"] question support |
      throw (IO.userError "independent source-focus reference failed")
    check (reused.ranking == reference.ranking && reused.windows == reference.windows)
      "reused numerical observation changed question-focused source order or original positions"
  check ((refocusObservedNeighborhood "new fact" support [left.relation]
      [(left.relation, [0])]).isNone)
    "an unobserved staged source gained an invented numerical rank"
  IO.println "PASS numerical focus reuse equals independent hybrid focus: changed questions, original positions, Unicode and unobserved-source rejection"

def semanticLaneHolder (lane : SemanticMatcher.Lane)
    (ready release : System.FilePath) : IO UInt32 := do
  let result ← SemanticMatcher.withLane lane do
    IO.FS.writeFile ready "locked"
    let deadline := (← IO.monoMsNow) + 10000
    while !(← release.pathExists) do
      if (← IO.monoMsNow) ≥ deadline then throw (IO.userError "lane fixture expired")
      IO.sleep 5
  if result.isNone then return 1
  pure 0

def testSaveWhileIndexBusy : IO Unit := IO.FS.withTempDir fun attempt => do
  let some name := attempt.fileName | throw (IO.userError "index fixture has no isolated name")
  let session := "independent-index-" ++ Blake3.hex name.toUTF8
  let files ← sessionFiles session
  Persistence.privateDirectory files.directory
  let target := ((← IO.currentDir) / testRoot / (session ++ ".egg")).normalize
  let executable ← IO.appPath
  let release := files.directory / "index-provider-release"
  let batchLog := files.directory / "index-batches"
  let command := [executable.toString, "semantic-provider-fixture", "batch-index",
    batchLog.toString, release.toString]
  let body := String.ofList (List.replicate 4096 'x')
  let pendingFor (index : Nat) : PendingTurn := { seed with
    sessionId := session, turnId := "independent-index-turn"
    prompt := "retain progress while the model is unavailable"
    semanticMatcher := some command, write := some target.toString, finalMessage := none
    tools := [{
      name := "Bash"
      useId := s!"independent-{index}"
      input := s!"inspect file-{index}"
      response := s!"observed-{index}:" ++ body }] }
  let save (pending : PendingTurn) : IO Nat := do
    queueCheckpoint files pending
    let entries ← (files.directory / "checkpoints").readDir
    let some queued := entries.find? (·.fileName.endsWith ".json") |
      throw (IO.userError "save fixture has no checkpoint")
    let started ← IO.monoMsNow
    let result ← Worker.exchange session "save" (Lean.Json.mkObj [
      ("session", session), ("path", queued.path.toString)]) (started + 3000)
    let elapsed := (← IO.monoMsNow) - started
    let some (.published saved) := result.bind fun json =>
        (NativePublication.SaveReply.check? json).toOption |
      throw (IO.userError "independent writer failed")
    check saved.preparationQueued "independent writer did not queue preparation"
    pure elapsed
  try
    let firstMs ← save (pendingFor 0)
    let registered ← registerIndexTarget (← DB.PageMap.pin target) command
    let ticketDirectory ← registered.indexes (← DB.PageMap.pin target)
    let firstTickets ← ticketDirectory.readDir
    check (firstTickets.size == 1 && !(← batchLog.pathExists))
      "saving started the unavailable indexer"
    let some firstTicket := firstTickets[0]? | throw (IO.userError "missing first index ticket")
    let deadline := (← IO.monoMsNow) + 3000
    let indexing ← IO.asTask (Worker.exchange session "index" (Lean.Json.mkObj [
      ("target", Lean.toJson registered),
      ("paths", Lean.toJson [firstTicket.path.toString])]) deadline) .dedicated
    let slot ← Worker.slotFor session "index"
    while !(← batchLog.pathExists) do
      if (← IO.monoMsNow) ≥ deadline then throw (IO.userError "index provider did not start")
      IO.sleep 5
    check ((← slot.gate.tryAtomically (pure ())).isNone)
      "published index pipe did not retain its execution gate"
    let secondMs ← save (pendingFor 1)
    check (firstMs < 2000 && secondMs < 2000 && !(← IO.hasFinished indexing))
      "an occupied index lane delayed the independent writer"
    let graph ← Persistence.load target
    check ((observedRoots (pendingFor 0) ++ observedRoots (pendingFor 1)).all graph.values.contains)
      "a slow indexer prevented subsequent tool progress from being saved"
    check ((← ticketDirectory.readDir).size == 2)
      "unfinished index batch consumed publication tickets"
    IO.FS.writeFile release "continue"
    let .ok indexed ← IO.wait indexing | throw (IO.userError "index worker failed after provider release")
    check (indexed.any fun json => (Lean.fromJson? json : Except String Nat).toOption == some 1)
      "released indexer did not acknowledge its original batch"
    for index in List.range 7 do
      let _ ← save (pendingFor (index + 2))
    let entries ← ticketDirectory.readDir
    check (entries.size == 8) "independent publications lost an indexing ticket"
    let before ← IO.FS.readFile (target / "head")
    let result ← Worker.exchange session "index" (Lean.Json.mkObj [
      ("target", Lean.toJson registered),
      ("paths", Lean.toJson (entries.toList.map (·.path.toString)))])
      ((← IO.monoMsNow) + 3000)
    check (result.any fun json => (Lean.fromJson? json : Except String Nat).toOption == some 8)
      "compatible tickets were not indexed as one acknowledged batch"
    check ((← IO.FS.readFile batchLog).trimAscii.toString == "1\n8" &&
        (← IO.FS.readFile (target / "head")) == before &&
        (← ticketDirectory.readDir).isEmpty)
      "index batching republished the graph, repeated a model batch, or left acknowledged tickets"
    IO.println s!"PASS blocked indexer leaves saving independent ({firstMs}ms/{secondMs}ms), batches eight tickets without graph writes"
  finally
    Worker.cancel session "index"
    Worker.cancel session "save"

def testSemanticResourceLanes : IO Unit := do
  let executable ← IO.appPath
  let ready := ((← IO.currentDir) / testRoot / "lane-ready").normalize
  let release := ((← IO.currentDir) / testRoot / "lane-release").normalize
  let holder ← IO.Process.spawn {
    cmd := executable.toString
    args := #["semantic-lane-holder", "search", ready.toString, release.toString]
    stdin := .null, stdout := .null, stderr := .inherit, setsid := true }
  try
    let deadline := (← IO.monoMsNow) + 3000
    while !(← ready.pathExists) do
      if (← IO.monoMsNow) ≥ deadline then throw (IO.userError "lane holder did not start")
      IO.sleep 5
    let started ← IO.monoMsNow
    let busy ← SemanticMatcher.withLane .search (pure true)
    check (busy.isNone && (← IO.monoMsNow) - started < 500)
      "a second search waited behind the device-wide search lane"
    let independent ← SemanticMatcher.withLane .index (pure true)
    check (independent == some true)
      "a busy search blocked the independent indexing lane"
    let selection : Config.Selection := {
      label := "busy-search", read := [{ name := "memory", path := semanticEgg }]
      write := none, handoffChars := 24000, semanticMatcher := some [executable.toString,
        "semantic-provider-fixture", "retrieval"] }
    let some handoff ← automaticHandoff selection "different inquiry" [] false |
      throw (IO.userError "an unrelated provider guard blocked independent search")
    check (handoff.reason != "search-incomplete")
      "cached/provider search still waits for a whole-search exclusive guard"
  finally
    holder.kill
    let _ ← holder.wait
    pure ()
  let released ← SemanticMatcher.withLane .search (pure true)
  check (released == some true)
    "a killed lane owner left a stale logical lock"
  -- Exercise the real numerical boundary before any heavy model import.
  let layout := MiniLM.layout (← Paths.installRoot)
  let some python ← MiniLM.runtimePython? layout |
    throw (IO.userError "numerical lane regression requires the installed MiniLM runtime")
  let reservation ← SemanticMatcher.lanePath .search
  let lease := reservation.withFileName ("model-" ++ reservation.fileName.getD "lane.guard")
  let handle ← IO.FS.Handle.mk lease .append
  handle.lock
  try
    let child ← IO.Process.spawn {
      cmd := python.toString
      args := #["-c", MiniLM.embeddingSource, MiniLM.model, layout.models.toString,
        "4", lease.toString, "search"]
      stdin := .piped, stdout := .piped, stderr := .inherit }
    try
      child.stdin.putStrLn "{\"queries\":[\"000000000000f03f\"],\"candidates\":[[\"000000000000f03f\"]]}"
      child.stdin.flush
      let scored ← IO.asTask child.stdout.getLine .dedicated
      let some output ← Worker.awaitUntil scored ((← IO.monoMsNow) + 3000) |
        throw (IO.userError "cached numerical scoring waited behind model inference")
      let scores ← IO.ofExcept <| (← IO.ofExcept (Lean.Json.parse output)).getObjVal? "scores"
      let values ← IO.ofExcept scores.getArr?
      check (values.size == 1 && (SearchProvider.number values[0]!).toOption == some 1.0)
        "concurrent cached numerical scoring changed its result"
      child.stdin.putStrLn "{\"texts\":[\"must wait for inference\"]}"
      child.stdin.flush
      let waiting ← IO.asTask child.stdout.getLine .dedicated
      let blocked ← Worker.awaitUntil waiting ((← IO.monoMsNow) + 100)
      check (blocked.isNone)
        "a second numerical process inferred without owning its model resource lease"
      child.kill
      let _ ← IO.wait waiting
      pure ()
    finally
      try child.kill catch _ => pure ()
      let _ ← child.wait
      pure ()
  finally
    handle.unlock
  IO.println "PASS model lifetime leases, independent cached scoring, waiting inference and killed-owner recovery"

def testParallelSearchAdmission : IO Unit := do
  let left : Worker.Slot := { gate := ← Std.Mutex.new (), child := ← Std.Mutex.new (.open none) }
  let right : Worker.Slot := { gate := ← Std.Mutex.new (), child := ← Std.Mutex.new (.open none) }
  let pool : Worker.ReadPool 2 := {pipes := Vector.ofFn fun lane =>
    if lane.val == 0 then left else right}
  let active ← Std.Mutex.new ([] : List Nat)
  let releaseLeft ← IO.Promise.new (α := Unit)
  let releaseRight ← IO.Promise.new (α := Unit)
  let expiredStarted ← IO.mkRef false
  let deadline := (← IO.monoMsNow) + 3000
  let first ← IO.asTask (Worker.withReadPoolWithin pool deadline fun admission => do
    active.atomically (modify (admission.lane.val :: ·))
    let _ ← IO.wait releaseLeft.result?
    pure (11 : Nat)) .dedicated
  let second ← IO.asTask (Worker.withReadPoolWithin pool deadline fun admission => do
    active.atomically (modify (admission.lane.val :: ·))
    let _ ← IO.wait releaseRight.result?
    pure (22 : Nat)) .dedicated
  try
    while (← active.atomically get).length < 2 do
      if (← IO.monoMsNow) ≥ deadline then throw (IO.userError "two independent reads did not overlap")
      IO.sleep 5
    check ((← active.atomically get).eraseDups.length == 2)
      "overlapping readers owned the same reply pipe"
    let expired ← Worker.withReadPoolWithin pool ((← IO.monoMsNow) + 50) fun _ => do
      expiredStarted.set true
      pure (33 : Nat)
    check (expired.isNone && !(← expiredStarted.get) &&
      !(← IO.hasFinished first) && !(← IO.hasFinished second))
      "an expired queued search started or interrupted another reader"
    releaseLeft.resolve ()
    check ((← IO.ofExcept (← IO.wait first)) == some 11) "first read received another response"
    let third ← Worker.withReadPoolWithin pool ((← IO.monoMsNow) + 1000)
      (fun _ => pure (33 : Nat))
    check (third == some 33 && !(← IO.hasFinished second))
      "an independent read could not reuse the idle pipe while the other read stayed active"
    releaseRight.resolve ()
    check ((← IO.ofExcept (← IO.wait second)) == some 22) "second read received another response"
    let ended ← Worker.withReadPoolWithin pool ((← IO.monoMsNow) - 1) fun _ => do
      expiredStarted.set true
      pure (44 : Nat)
    check (ended.isNone && !(← expiredStarted.get)) "closed read admission started work"
  finally
    releaseLeft.resolve ()
    releaseRight.resolve ()
    let _ ← IO.wait first
    let _ ← IO.wait second
    pure ()
  IO.println "PASS two overlapping read lanes, isolated responses, queued expiry and free-lane reuse"

/-- Independent observations deliberately return the same primary order
but a changing source-focus order. No model or encoder is used by this fixture. -/
def observedFocusProvider (root : System.FilePath) : IO UInt32 := do
  let input ← IO.getStdin
  let output ← IO.getStdout
  let request ← IO.ofExcept (Lean.Json.parse (← input.getLine))
  let query ← IO.ofExcept ((request.getObjValD "query").getObjValAs? String "text")
  let documents ← IO.ofExcept (request.getObjValAs? (Array Lean.Json) "documents")
  -- Both observations must use the current request. Distinguish their
  -- independently recorded domains, never their query text.
  let primaryCount ← IO.FS.readFile (root / "primary-document-count")
  let primary := documents.size == primaryCount.toNat?.getD 0
  if query != (← IO.FS.readFile (root / "primary-query")) then
    throw (IO.userError "a graph-support provider received an old task's answer as its query")
  unless primary do
    IO.FS.writeFile (root / "focus-query") query
    let count ← if ← (root / "focus-calls").pathExists then do
        let previous ← IO.FS.readFile (root / "focus-calls")
        pure (previous.toNat?.getD 0)
      else pure 0
    IO.FS.writeFile (root / "focus-calls") (toString (count + 1))
  let order := List.range documents.size
  let order := if !primary && (← (root / "reverse").pathExists) then order.reverse else order
  let evidence := order.map (fun index =>
    ({document := index, indices := [0]} : SemanticMatcher.WindowChoice))
  output.putStrLn (Lean.Json.mkObj [("related", Lean.toJson ([0] : List Nat)),
    ("ranked", Lean.toJson order), ("evidence", Lean.toJson evidence)]).compress
  output.flush
  pure 0

/-- Hold an actual provider pipe open until its search worker is cancelled. -/
def stalledPipePeer (ready : System.FilePath) : IO UInt32 := do
  let line ← (← IO.getStdin).getLine
  if line.isEmpty then return 1
  IO.FS.writeFile ready (toString (← IO.Process.getPID))
  IO.sleep 30000
  pure 0

/-- Each real provider writes its own PID, then waits for its query's release.
The test observes overlapping processes and cancellation without model calls. -/
def controlledSearchProvider (root : System.FilePath) : IO UInt32 := do
  let input ← IO.getStdin
  let output ← IO.getStdout
  let request ← IO.ofExcept (Lean.Json.parse (← input.getLine))
  let query ← IO.ofExcept <| (← IO.ofExcept (request.getObjVal? "query")).getObjValAs? String "text"
  let key := Sha256.hex query.toUTF8
  IO.FS.writeFile (root / (key ++ ".pid")) (toString (← IO.Process.getPID))
  let deadline := (← IO.monoMsNow) + 10000
  while !(← (root / (key ++ ".release")).pathExists) do
    if (← IO.monoMsNow) ≥ deadline then return 1
    IO.sleep 5
  let documents ← IO.ofExcept (request.getObjValAs? (Array Lean.Json) "documents")
  output.putStrLn (Lean.Json.mkObj [("related", Lean.toJson ([0] : List Nat)),
    ("ranked", Lean.toJson (List.range documents.size)), ("evidence", Lean.toJson ([] : List SemanticMatcher.WindowChoice))]).compress
  output.flush
  pure 0

/-- A real provider process whose external answer can change without a DB
publication or a configuration change. Used to test observation-bound reuse. -/
def observedSearchProvider (root : System.FilePath) : IO UInt32 := do
  let input ← IO.getStdin
  let output ← IO.getStdout
  let request ← input.getLine
  let _ ← IO.ofExcept (Lean.Json.parse request)
  IO.FS.writeFile (root / "request.json") request
  let count ← if ← (root / "calls").pathExists then do
      let text ← IO.FS.readFile (root / "calls")
      pure (text.trimAscii.toString.toNat?.getD 0)
    else pure 0
  IO.FS.writeFile (root / "calls") (toString (count + 1))
  output.putStrLn (← IO.FS.readFile (root / "response.json"))
  output.flush
  pure 0

def testParallelSearchPipes : IO Unit := IO.FS.withTempDir fun root => do
  let session := "parallel-search-pipes"
  let files ← sessionFiles session
  -- PID/release markers belong to this provider generation. A previous run's
  -- marker must not certify readiness or release the current provider.
  let executable ← IO.appPath
  let pending : PendingTurn := {seed with
    sessionId := session, turnId := "parallel-read-turn", finalMessage := none,
    tools := [], inFlight := [], closed := false, read := [semanticEgg.toString],
    semanticMatcher := some [executable.toString, "controlled-search-provider", root.toString] }
  let state : ThreadState := { profile := "work" }
  writeJson files.state state
  writeJson files.pending pending
  let query := fun work => Lean.toJson ({ pending, state, work, enforce := false } : Worker.Search)
  let leftText := "first parallel evidence request"
  let rightText := "second parallel evidence request"
  let path := fun text suffix => root / (Sha256.hex text.toUTF8 ++ suffix)
  let started ← IO.monoMsNow
  let first ← IO.asTask (Worker.exchange session "search" (query leftText) (started + 1500)) .dedicated
  let second ← IO.asTask (Worker.exchange session "search" (query rightText) (started + 5000)) .dedicated
  let extraTexts := ["third parallel evidence request", "fourth parallel evidence request"]
  let extras ← extraTexts.mapM fun text =>
    IO.asTask (Worker.exchange session "search" (query text) (started + 5000)) .dedicated
  try
    while !(← (path leftText ".pid").pathExists) || !(← (path rightText ".pid").pathExists) ||
        !(← extraTexts.allM fun text => (path text ".pid").pathExists) do
      if (← IO.monoMsNow) ≥ started + 1400 then
        throw (IO.userError "four production search pipes did not enter their providers concurrently")
      IO.sleep 5
    let leftPid := (← IO.FS.readFile (path leftText ".pid")).trimAscii.copy
    let rightPid := (← IO.FS.readFile (path rightText ".pid")).trimAscii.copy
    let extraPids ← extraTexts.mapM fun text =>
      (·.trimAscii.copy) <$> IO.FS.readFile (path text ".pid")
    check ((leftPid :: rightPid :: extraPids).eraseDups.length == 4)
      "overlapping searches used the same provider process"
    let expired ← Worker.exchange session "search" (query "queued fifth request")
      ((← IO.monoMsNow) + 50)
    check (expired.isNone && !(← (path "queued fifth request" ".pid").pathExists))
      "an expired queued request wrote to another search's pipe"
    let leftAlive ← IO.Process.output { cmd := "/bin/kill", args := #["-0", leftPid] }
    let rightAlive ← IO.Process.output { cmd := "/bin/kill", args := #["-0", rightPid] }
    check (leftAlive.exitCode == 0 && rightAlive.exitCode == 0)
      "queued expiry killed an active reader"
    let ended ← IO.ofExcept (← IO.wait first)
    check (ended.isNone) "timed-out production search produced a successful response"
    let leftGone ← IO.Process.output { cmd := "/bin/kill", args := #["-0", leftPid] }
    let rightStillAlive ← IO.Process.output { cmd := "/bin/kill", args := #["-0", rightPid] }
    check (leftGone.exitCode != 0 && rightStillAlive.exitCode == 0 &&
        !(← IO.hasFinished second))
      "one search's deadline killed another reader or leaked its own provider"
    IO.FS.writeFile (path rightText ".release") "continue"
    let response ← IO.ofExcept (← IO.wait second)
    let some json := response | throw (IO.userError "unrelated read lost its result")
    let handoff ← IO.ofExcept (Lean.fromJson? json : Except String (Option Handoff))
    check (handoff.any fun result => result.reason != "search-incomplete" &&
      result.text.contains rightText)
      "the surviving search received a wrong or incomplete handoff"
    let rightGone ← IO.Process.output { cmd := "/bin/kill", args := #["-0", rightPid] }
    check (rightGone.exitCode != 0) "finished read retained its provider child"
    for (text, task) in extraTexts.zip extras do
      check (!(← IO.hasFinished task)) "one reader's cancellation interrupted another reader"
      IO.FS.writeFile (path text ".release") "continue"
      let some json ← IO.ofExcept (← IO.wait task) |
        throw (IO.userError "additional concurrent read lost its response")
      let handoff ← IO.ofExcept (Lean.fromJson? json : Except String (Option Handoff))
      check (handoff.any fun result => result.reason != "search-incomplete" && result.text.contains text)
        "additional concurrent reader received another request's response"
    IO.println s!"PASS four overlapping production search pipes, queued expiry, isolated {((← IO.monoMsNow) - started)}ms timeout and surviving handoffs"
  finally
    Worker.cancel session "search"
    let _ ← IO.wait first
    let _ ← IO.wait second
    for task in extras do let _ ← IO.wait task
    pure ()

def testSearchAdmission : IO Unit := do
  let gate ← Std.Mutex.new ()
  let entered ← IO.Promise.new (α := Unit)
  let release ← IO.Promise.new (α := Unit)
  let started ← IO.mkRef false
  let expiredStarted ← IO.mkRef false
  let now ← IO.monoMsNow
  let holder ← IO.asTask (Worker.withGateWithin gate (now + 3000) fun _ => do
    entered.resolve ()
    let _ ← IO.wait release.result?
    pure (900 : Nat)) .dedicated
  let _ ← IO.wait entered.result?
  try
    let deadline := (← IO.monoMsNow) + 3000
    let waiting ← (List.range 4).mapM fun request =>
      IO.asTask (Worker.withGateWithin gate deadline fun _ => do
        started.set true
        IO.sleep 5
        pure request) .dedicated
    let shortDeadline := (← IO.monoMsNow) + 50
    let short ← Worker.withGateWithin gate shortDeadline fun _ => do
      expiredStarted.set true
      pure (901 : Nat)
    check (short.isNone && !(← expiredStarted.get) && !(← started.get))
      "an expired contended request started or bypassed the active worker"
    check (!(← IO.hasFinished holder))
      "a waiting request's deadline cancelled another request's worker"
    release.resolve ()
    let kept ← IO.ofExcept (← IO.wait holder)
    check (kept == some 900) "waiter expiry lost the active request's result"
    for (request, task) in (List.range 4).zip waiting do
      let result ← IO.ofExcept (← IO.wait task)
      check (result == some request)
        "a contended request was dropped or received another request's response"
    let closed := (← IO.monoMsNow) - 1
    let expired ← Worker.withGateWithin gate closed fun _ => do
      expiredStarted.set true
      pure (902 : Nat)
    check (expired.isNone && !(← expiredStarted.get))
      "a deadline-expired request started after the worker became idle"
    let empty ← Worker.withGateWithin gate ((← IO.monoMsNow) + 1000)
      (fun _ => pure (none : Option Nat))
    check (empty == some none)
      "a completed empty action was confused with contention or expiry"
    let oldState : ThreadState := { profile := "work", deliveredGraphs := [] }
    let request : Worker.Search := {
      pending := {seed with closed := false, finalMessage := none}, state := oldState,
      work := "queued demand", enforce := false }
    let currentState := {oldState with deliveredGraphs := ["acknowledged-while-waiting"]}
    let refreshed := Worker.currentSearch? request currentState request.pending
    check (refreshed.any (·.state.deliveredGraphs == currentState.deliveredGraphs))
      "a waiting request retained its pre-wait delivery receipts"
    check ((Worker.currentSearch? request {currentState with epoch := currentState.epoch + 1}
      request.pending).isNone &&
      (Worker.currentSearch? request currentState {request.pending with turnId := "replaced"}).isNone &&
      (Worker.currentSearch? request {currentState with enabled := false} request.pending).isNone &&
      (Worker.currentSearch? request currentState {request.pending with closed := true}).isNone)
      "an expired context, replaced turn, disabled memory or closed turn admitted queued search"
  finally
    release.resolve ()
  IO.println "PASS bounded search admission, four contended requests, response ownership and independent waiter expiry"

def testNativeRpcDeadline : IO Unit := do
  -- Exercise the real RPC subprocess and loopback framing beyond the former
  -- hidden 24-second receive limit, inside the caller's absolute deadline.
  let session := "rpc-shared-deadline"
  let server ← Std.Async.TCP.Socket.Server.mk
  server.bind (Plugin.Daemon.loopback 0)
  server.listen 2
  let address ← server.getSockName
  let endpoint : Plugin.Daemon.Endpoint := {
    session, pid := (← IO.Process.getPID).toNat, port := address.port.toNat
    secret := Blake3.hex (← IO.getRandomBytes 32)
    generation := ← Plugin.Daemon.desiredGeneration }
  let path ← Plugin.Daemon.endpointPath session
  let files ← sessionFiles session
  IO.FS.createDirAll files.directory
  writeJson path endpoint
  let task ← IO.asTask (do
    for delay in [0, 24600] do
      let mut accepted := none
      while accepted.isNone do
        accepted ← server.tryAccept
        if accepted.isNone then IO.sleep 1
      let some client := accepted | throw (IO.userError "missing RPC test client")
      let _ ← Plugin.Daemon.receiveFrameBefore client ((← IO.monoMsNow) + 29000)
      IO.sleep delay.toUInt32
      Plugin.Daemon.sendFrame client (Plugin.Daemon.response (.ok "observed-before-deadline")).compress.toUTF8
    ) .dedicated
  try
    let started ← IO.monoMsNow
    let result ← Plugin.Daemon.boundedRpc "hook"
      (Lean.Json.mkObj [("session_id", Lean.toJson session)]) (started + 29000)
    let reply := result.bind (Lean.Json.parse · |>.toOption)
    let elapsed := (← IO.monoMsNow) - started
    check (reply.bind (optionalString · "output") == some "observed-before-deadline" &&
        elapsed ≥ 24600 && elapsed < 29000)
      s!"RPC failed before the caller deadline: elapsed={elapsed} reply={reply}"
    match ← IO.wait task with
    | .ok _ => pure ()
    | .error error => throw error
  finally
    removeIfExists path
  IO.println "PASS native RPC completes beyond 24 seconds using the caller's absolute deadline"

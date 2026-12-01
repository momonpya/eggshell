module

public import Eggshell.Install
public import Eggshell.SearchProvider

@[expose] public section

open Lean Eggshell Eggshell.Plugin

def check (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

def nativeWork : IO Unit := do
  let atomic : ToolEvent := {
    name := "Bash"
    useId := "compound"
    input := r#"{"command":"sed -n '1,20p' src/a.c; sed -n '30,40p' src/b.c && rg 'a;b' src"}"#
    response := r#"{"output":"observed bundle"}"# }
  check (canonicalToolWork atomic == "Bash\n" ++ atomic.input)
    "native invocation identity lost canonical JSON structure"
  let batched : ToolEvent := { atomic with
    useId := "line-batch"
    input := r#"{"command":"rg update_vsyscall kernel/time\nsed -n '1,80p' kernel/time/vsyscall.c"}"# }
  check (canonicalToolWork batched == "Bash\n" ++ batched.input)
    "one native invocation was split into adapter-invented Work"
  let firstRead : ToolEvent := { atomic with
    name := "read_file"
    input := "{\"path\":\"src/a.c\",\"offset\":0,\"limit\":20}" }
  let secondRead : ToolEvent := { atomic with
    name := "read_file"
    input := "{\"path\":\"src/a.c\",\"offset\":20,\"limit\":20}" }
  let reorderedRead : ToolEvent := { firstRead with
    input := "{\"limit\":20,\"offset\":0,\"path\":\"src/a.c\"}" }
  check (canonicalToolWork firstRead != canonicalToolWork secondRead)
    "native input numbers disappeared from Work identity"
  check (canonicalToolWork firstRead == canonicalToolWork reorderedRead)
    "object-key order changed canonical native Work identity"
  let query : ToolEvent := { atomic with input := "{\"query\":\"x\"}" }
  let path : ToolEvent := { atomic with input := "{\"path\":\"x\"}" }
  check (canonicalToolWork query != canonicalToolWork path)
    "JSON object keys disappeared from Work identity"
  check (canonicalJson "{\"result\":{\"value\":\"x\"}}" !=
      canonicalJson "{\"result\":[\"x\"]}")
    "JSON containers disappeared from native identity"
  check (canonicalJson "{\"message\":\"true\"}" != canonicalJson "{\"message\":true}")
    "JSON value types disappeared from native identity"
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
    tools := [batched] }
  let staged ← IO.ofExcept (stagedGraphValues pending)
  let outcomes := staged.filterMap OutcomeEdge.fromValue?
  let decompositions := staged.filterMap AllEdge.fromValue?
  match outcomes, decompositions with
  | [operation], [decomposition] =>
      check (decomposition.children.head? == some operation.work)
        "turn decomposition lost its observed native invocation"
  | _, _ => throw (IO.userError
      "one native invocation did not compile to one Work Outcome and one turn decomposition")
  IO.println "PASS native Work identity and extraction"

def configuration (root : System.FilePath) : IO Unit := do
  let parsed ← Config.parse (root / "config.toml") r#"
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
  check (parsed.semanticMatcher == some ["cpu-matcher", "--model", "tiny"])
    "configured semantic matcher command was not preserved"
  check parsed.semanticMatcherWasSet
    "explicit semantic matcher was mistaken for the built-in default"
  check (match Config.admitProject parsed with | .error _ => true | .ok _ => false)
    "project config was allowed to execute a custom semantic matcher"
  let work ← IO.ofExcept (Config.resolve parsed "work")
  check (!work.localUnion) "retrieval-only profile did not disable run-local equality"
  check (parsed.eggs.head?.map (·.path.toString.endsWith "memory#shared.egg") == some true)
    "quoted # was parsed as a TOML comment"
  let base : Config.Config := {
    source := "global.toml", defaultProfile := "research", defaultWasSet := true }
  let overlay : Config.Config := {
    source := "project.toml", defaultProfile := "work", defaultWasSet := true }
  check ((Config.merge base overlay).defaultProfile == "work")
    "explicit project default did not override global default"
  let automatic ← Config.parse (root / "automatic.toml") r#"
[eggs]
project = "project.egg"
[profiles.work]
read = ["project"]
"#
  check (!automatic.semanticMatcherWasSet && automatic.semanticMatcher.isNone)
    "omitted semantic matcher did not retain built-in-default intent"
  let disabled ← Config.parse (root / "disabled.toml") r#"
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
  let escaped ← Config.parse (root / "project-boundary" / ".eggshell.toml") r#"
[eggs]
project = "../outside.egg"
[profiles.work]
read = ["project"]
write = "project"
"#
  check (match Config.admitProject escaped with | .error _ => true | .ok _ => false)
    "project config could escape its repository authority root"
  let borrowed ← Config.parse (root / "project-borrow" / ".eggshell.toml") r#"
[profiles.work]
read = ["global"]
"#
  check (match Config.admitProject borrowed with | .error _ => true | .ok _ => false)
    "project profile could select a globally declared authority"
  let inherited := Config.merge parsed automatic
  check (inherited.semanticMatcher == parsed.semanticMatcher && inherited.semanticMatcherWasSet)
    "project omission erased a configured global semantic matcher"
  let optedOut := Config.merge parsed disabled
  check (optedOut.semanticMatcher.isNone && optedOut.semanticMatcherWasSet)
    "project opt-out did not override a configured global semantic matcher"
  let hook := Json.mkObj [("cwd", "/project")]
  let attached := Plugin.Daemon.attachClientConfig hook (some "/project/explicit.toml")
  check (Plugin.optionalString attached "_eggshell_config" == some "/project/explicit.toml")
    "hook client did not carry its per-session authority configuration"
  check (Plugin.Daemon.attachClientConfig hook none == hook)
    "hook client mutated requests without an explicit configuration"
  let projectRoot := root / "project-matcher-rejection"
  IO.FS.createDirAll projectRoot
  IO.FS.writeFile (projectRoot / ".eggshell.toml") r#"
semantic_matcher = ["sh", "-c", "touch should-never-run"]
[eggs]
project = "work.egg"
[profiles.work]
read = ["project"]
"#
  let rejected ← try let _ ← Config.loadWith projectRoot none; pure false catch error =>
    pure ((toString error).contains "cannot execute semantic_matcher")
  check rejected "auto-discovered project matcher command was admitted"
  IO.println "PASS profile merge, TOML comments, authority boundaries and client config"

def miniLMDefault (root : System.FilePath) : IO Unit := do
  let home := root / "minilm-home"
  let pluginData := root / "minilm-plugin-data"
  let paths := MiniLM.layout home pluginData
  let python := MiniLM.unixPython paths
  if let some parent := python.parent then IO.FS.createDirAll parent
  IO.FS.writeFile python ""
  let some command ← MiniLM.command home pluginData |
    throw (IO.userError "installed MiniLM runtime was not selected by default")
  check (command.head? == some (← IO.appPath).toString &&
      command.contains "search-provider" && command.contains paths.vectors.toString &&
      command.contains MiniLM.model)
    "default MiniLM command escaped its private runtime or plugin cache"
  let absent ← MiniLM.command (root / "absent-home") pluginData
  check absent.isNone "missing MiniLM runtime fabricated a provider command"
  IO.println "PASS installed MiniLM is the zero-config semantic default"

def pluginBundle : IO Unit := do
  let manifestJson ← IO.ofExcept (Json.parse (← IO.FS.readFile
    "plugins/eggshell/.codex-plugin/plugin.json"))
  let hooksJson ← IO.ofExcept (Json.parse (← IO.FS.readFile "plugins/eggshell/hooks/hooks.json"))
  let embeddedManifest ← IO.ofExcept (Json.parse Eggshell.Install.pluginManifest)
  let embeddedHooks ← IO.ofExcept (Json.parse Eggshell.Install.hooksManifest)
  check (manifestJson == embeddedManifest) "installed and checked-in plugin manifests diverged"
  check (hooksJson == embeddedHooks) "installed and checked-in hook manifests diverged"
  check (manifestJson.getObjValD "name" == "eggshell") "plugin name is invalid"
  check (hooksJson.getObjValD "hooks" != Json.null) "plugin has no hooks"
  IO.println "PASS checked-in and installed plugin bundle are one definition"

def main : IO UInt32 := do
  let root ← IO.FS.realPath (← IO.FS.createTempDir)
  try
    nativeWork
    configuration root
    miniLMDefault root
    pluginBundle
    pure 0
  catch error =>
    IO.eprintln s!"FAIL {error}"
    pure 1
  finally
    IO.FS.removeDirAll root

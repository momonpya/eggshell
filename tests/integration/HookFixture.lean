module

public import Eggshell.Codex.Daemon

@[expose] public section

open Lean Eggshell Eggshell.Plugin

def require (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

def awaitCondition (condition : IO Bool) (label : String) : IO Unit := do
  for _ in [0:400] do
    if ← condition then return
    IO.sleep 25
  throw (IO.userError ("condition did not complete: " ++ label))

def readObject (path : System.FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile path))

structure Fixture where
  root : System.FilePath
  binary : System.FilePath
  helper : System.FilePath

def Fixture.files (f : Fixture) (session := "chat") := f.root / "data" / "sessions" / session
def Fixture.config (f : Fixture) := f.root / "global.toml"
def Fixture.env (f : Fixture) : Array (String × Option String) := #[
  ("EGGSHELL_DATA_ROOT", some (f.root / "data").toString),
  ("EGGSHELL_CONFIG", some f.config.toString),
  ("EGGSHELL_PREFIX", some (f.root / "runtime").toString), ("PLUGIN_ROOT", none), ("CODEX_THREAD_ID", none)]

def Fixture.input (f : Fixture) (event : String) (session := "chat") (extra : List (String × Json) := []) :=
  Json.mkObj ([("hook_event_name", .str event), ("session_id", .str session),
    ("cwd", .str f.root.toString)] ++ (if event == "SessionStart" then [] else [("turn_id", .str "turn")]) ++ extra)

def Fixture.runHook (f : Fixture) (input : Json) (fast := false)
    (config : Option System.FilePath := none) : IO IO.Process.Output := do
  let request := f.root / ("hook-" ++ Blake3.hex (← IO.getRandomBytes 16))
  IO.FS.createDir request
  let stdin := request / "input.json"
  let stdout := request / "output.json"
  let stderr := request / "error.txt"
  IO.FS.writeFile stdin input.compress
  let env := config.map (fun path => f.env.push ("EGGSHELL_CONFIG", some path.toString)) |>.getD f.env
  -- Open the descriptors in this child. Overlapping test calls must not
  -- inherit each other's pipe ends while the intentionally slow hook runs.
  let child ← IO.Process.spawn {
    cmd := "/bin/sh"
    args := #["-c",
      "exec < \"$2\" > \"$3\" 2> \"$4\"; if [ -n \"$5\" ]; then exec \"$1\" codex-hook fast; fi; exec \"$1\" codex-hook",
      "fixture-hook", f.binary.toString, stdin.toString, stdout.toString, stderr.toString, if fast then "fast" else ""]
    cwd := some f.root
    env, stdin := .null, stdout := .null, stderr := .null }
  return ⟨← child.wait, ← IO.FS.readFile stdout, ← IO.FS.readFile stderr⟩

def Fixture.hook (f : Fixture) (event : String) (session := "chat") (extra : List (String × Json) := []) : IO Json := do
  let fast := ["Stop", "Interrupt", "PostCompact", "SessionEnd"].contains event
  let result ← f.runHook (f.input event session extra) fast
  require (result.exitCode == 0) result.stderr
  IO.ofExcept (Json.parse result.stdout)

def Fixture.start (f : Fixture) (session := "chat") : IO Json := do
  let _ ← f.hook "SessionStart" session
  f.hook "UserPromptSubmit" session [("prompt", .str "Inspect the clock implementation")]

def Fixture.post (f : Fixture) (marker : String) (session := "chat") (id := "probe") : IO Unit := do
  let _ ← f.hook "PostToolUse" session [("tool_name", .str "shell"), ("tool_use_id", .str id),
    ("tool_input", Json.mkObj [("command", .str "cat clock.c")]),
    ("tool_response", Json.mkObj [("output", .str marker)])]

def Fixture.egg (f : Fixture) : IO String := do
  -- Inspect the committed DB through the same decoder as the engine. Raw page
  -- bytes also contain abandoned/unpublished data and cannot prove a saved result.
  match ← Persistence.loadExisting? (f.root / "work.egg") with
  | none => pure ""
  | some graph => IO.ofExcept (Persistence.encode graph)

def Fixture.contains (f : Fixture) (marker : String) : IO Bool := do
  pure (((← f.egg).splitOn marker).length > 1)

def Fixture.saved (f : Fixture) (marker : String) : IO Unit := awaitCondition (f.contains marker) marker

def Fixture.queue (f : Fixture) (session := "chat") : IO (Array System.FilePath) := do
  let root := f.files session / "checkpoints"
  if !(← root.isDir) then return #[]
  return (← root.readDir).filterMap fun entry => if entry.fileName.endsWith ".json" then some entry.path else none

def Fixture.endpoint (f : Fixture) (session := "chat") : IO Daemon.Endpoint := do
  IO.ofExcept (fromJson? (← readObject (f.files session / "daemon.json")))

def Fixture.control (f : Fixture) (command : String) : IO UInt32 := do
  let result ← IO.Process.output {
    cmd := f.binary.toString
    args := #["egg", command]
    cwd := some f.root
    env := f.env.push ("CODEX_THREAD_ID", some "chat") }
  pure result.exitCode


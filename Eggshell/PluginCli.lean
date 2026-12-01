module

public import Eggshell.PluginHooks

@[expose] public section

namespace Eggshell.Plugin

def controlUsage : String :=
  "usage: egg [init|on|off|use P|next P|next graph auto|none|VALUES|drop|" ++
  "graph|why|inspect|doctor]"

inductive ControlCommand where
  | status
  | help
  | on
  | off
  | use (profile : String)
  | nextProfile (profile : String)
  | nextGraphNone
  | nextGraphAuto
  | nextGraphRoots (roots : List String)
  | drop
  | graph
  | why
  | inspect
  deriving DecidableEq

/-- The public control language contains no operation that can bypass the
native authority writer by loading or mutating a legacy graph snapshot. -/
def parseControl : List String → Option ControlCommand
  | [] => some .status
  | ["--help"] | ["-h"] => some .help
  | ["on"] => some .on
  | ["off"] => some .off
  | ["use", profile] => some (.use profile)
  | ["next", "graph", "none"] => some .nextGraphNone
  | ["next", "graph", "auto"] => some .nextGraphAuto
  | "next" :: "graph" :: roots => if roots.isEmpty then none else some (.nextGraphRoots roots)
  | ["next", profile] => some (.nextProfile profile)
  | ["drop"] => some .drop
  | ["graph"] => some .graph
  | ["why"] => some .why
  | ["inspect"] => some .inspect
  | _ => none

theorem parse_keep_rejected : parseControl ["keep"] = none := rfl
theorem parse_find_rejected : parseControl ["find", "text"] = none := rfl
theorem parse_class_rejected : parseControl ["class", "value"] = none := rfl
theorem parse_union_rejected : parseControl ["union", "a", "b"] = none := rfl
theorem parse_split_rejected : parseControl ["split", "u"] = none := rfl
theorem parse_diff_rejected : parseControl ["diff"] = none := rfl
theorem parse_legacy_graph_roots_rejected : parseControl ["graph", "value"] = none := rfl

/-- Inspect configuration without creating session state, writing memory, or
    starting search. Installed/configured is not proof that native hooks ran. -/
def doctor : IO String := do
  let config ← Config.load (← IO.currentDir)
  let session ← IO.getEnv "CODEX_THREAD_ID"
  let state : Option ThreadState ← match session with
    | none => pure none
    | some id => do
        let files ← sessionFiles id
        readJson? files.state stateJsonDefaults
  let mut fields := [("runtime", Lean.toJson "installed"),
    ("hook_trust", Lean.toJson "review /hooks in Codex"),
    ("session_state_present", Lean.toJson state.isSome),
    ("handoff_observed", Lean.toJson (state.any (! ·.lastHandoff.isEmpty)))]
  match config with
  | none => fields := fields ++ [("configuration", Lean.toJson "missing"),
      ("next_step", Lean.toJson "Set up Eggshell for this project.")]
  | some config =>
      let profile := state.map (·.profile) |>.getD config.defaultProfile
      let selection ← IO.ofExcept (Config.resolve config profile)
      let mode := if state.any (! ·.enabled) ||
          (selection.read.isEmpty && selection.write.isNone) then "off"
        else if selection.write.isNone then "read-only" else "read/write"
      fields := fields ++ [("configuration", Lean.toJson "ready"),
        ("config", Lean.toJson config.source.toString),
        ("profile", Lean.toJson profile), ("memory", Lean.toJson mode),
        ("next_step", Lean.toJson
          "Review /hooks and start a new chat. Verify saving and delivery with the two-chat example.")]
  pure (Lean.Json.mkObj fields |>.compress)

def controlSession : IO String := do
  match ← IO.getEnv "CODEX_THREAD_ID" with
  | some session => pure session
  | none => throw (IO.userError "run egg through Codex ! shell UI")

def currentConfig : IO Config.Config := do
  let cwd ← IO.currentDir
  let some config ← Config.load cwd |
    throw (IO.userError "no .eggshell.toml or global Eggshell config")
  pure config

def currentSelection (config : Config.Config) (state : ThreadState) : IO Config.Selection :=
  match Config.resolve config state.profile with
  | .ok selection => pure selection
  | .error message => throw (IO.userError message)

def statusLine (selection : Config.Selection) (state : ThreadState)
    (pending : Option PendingTurn) : String :=
  let enabled := if state.enabled then "on" else "off"
  let reads := " ".intercalate (selection.read.map (·.name))
  let write := selection.write.map (·.name) |>.getD "read-only"
  let pendingText := match pending with
    | none => "none"
    | some pending =>
        let phase := if pending.closed || pending.finalMessage.isSome then "sealed" else "active"
        s!"{phase}:{pending.turnId.take 8}"
  s!"egg {enabled} {state.profile} [{reads}] → {write} pending:{pendingText}"

def control (arguments : List String) : IO String := do
  let some command := parseControl arguments | throw (IO.userError controlUsage)
  let session ← controlSession
  withSession session fun files => do
    if command == .off then
      let state := (← readState? files).getD { profile := "work" }
      quarantine files.pending
      writeJson files.state { state with
        enabled := false, epoch := state.epoch + 1, offers := [],
        nextProfile := none, nextProjection := none }
      return "egg off (memory disabled; no graph will be stored or sent)"
    let config ← currentConfig
    let mut state := (← readState? files).getD
      (defaultState config)
    if arguments == ["on"] &&
        state.lastReason.startsWith "memory disabled after invalid session state:" then
      state := { state with profile := config.defaultProfile }
    let pending ← readPending? files
    let selection ← currentSelection config state
    match command with
    | .status => pure (statusLine selection state pending)
    | .help => pure controlUsage
    | .on =>
        state := { state with enabled := true }
        writeJson files.state state
        pure "egg on (memory enabled)"
    | .off => pure "egg off (memory disabled; no graph will be stored or sent)"
    | .use profile =>
        let _ ← match Config.resolve config profile with
          | .ok selection => pure selection
          | .error message => throw (IO.userError message)
        state := { state with profile }
        writeJson files.state state
        pure s!"egg {profile} selected"
    | .nextProfile profile =>
        let _ ← match Config.resolve config profile with
          | .ok selection => pure selection
          | .error message => throw (IO.userError message)
        state := { state with nextProfile := some profile }
        writeJson files.state state
        pure s!"egg next {profile}"
    | .nextGraphNone =>
        state := { state with nextProjection := some .none }
        writeJson files.state state
        pure "egg next graph none"
    | .nextGraphAuto =>
        state := { state with nextProjection := some .automatic }
        writeJson files.state state
        pure "egg next graph auto"
    | .nextGraphRoots roots =>
        state := { state with nextProjection := some (.roots roots) }
        writeJson files.state state
        pure s!"egg next graph roots:{roots.length}"
    | .drop =>
        removeIfExists files.pending
        pure "egg cleared the active turn; saved observations and queued commits are retained"
    | .graph =>
        pure <| if !state.enabled then "egg off; no graph was sent"
          else if state.lastHandoff = "" then "no graph was sent" else state.lastHandoff
    | .why =>
        pure <| if !state.enabled then "egg off; no graph selection has run"
          else if state.lastReason = "" then "no graph selection has run" else state.lastReason
    | .inspect =>
        let reads := ", ".intercalate (selection.read.map fun egg =>
          s!"{egg.name}={egg.path}")
        let heads ← selection.read.mapM fun egg => do
          let manifest ← IndexedAuthority.require egg.path
          pure (s!"{egg.name}:format={manifest.format}," ++
            s!"identity={manifest.identity.take 16}")
        pure (statusLine selection state pending ++ s!"\nread=[{reads}]\n" ++
          "authorities=[" ++ "; ".intercalate heads ++ s!"]\nconfig={config.source}")

def eggControl (arguments : List String) : IO UInt32 := do
  if arguments = ["--help"] || arguments = ["-h"] then
    IO.println controlUsage
    return 0
  try
    IO.println (← if arguments == ["doctor"] then doctor else control arguments)
    pure 0
  catch error =>
    IO.eprintln s!"egg: {error}"
    pure 1

end Eggshell.Plugin

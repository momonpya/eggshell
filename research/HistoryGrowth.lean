module

public import Eggshell.Daemon
public import Eggshell.Sha256

@[expose] public section

open Lean Eggshell Eggshell.Plugin

namespace HistoryGrowth

def question := "Why does the gateway retry clamp the wait in release Orion, and when is the clamp bypassed?"

def witnesses := [
  "return min(wait_ms, 4000);",
  "GATEWAY retry: admin override bypasses the normal wait",
  "Orion shipped with the bounded default and a separate administrator path"
]

def observed (work body : String) : Value :=
  (OutcomeEdge.make (.text work) (.text body) [] (by simp) (by simp)).relation

def initial : List Value :=
  let source := "inspect the gateway retry clamp source in release Orion"
  let log := "inspect the override in the captured gateway retry log"
  let ticket := "read the release acceptance ticket for Orion"
  let children := [source, log, ticket].map Value.text
  let parent := Value.text "investigate the gateway retry wait and override in release Orion"
  let topology := if valid : parent ∉ children then
    [(AllEdge.make parent children (by simp [children]) valid).relation] else []
  topology ++ [observed source
      ("// gateway retry clamp in release Orion\n" ++ witnesses[0]!),
    observed log ("2026-01-15: release Orion\n" ++ witnesses[1]!),
    observed ticket witnesses[2]!,
    observed "investigate the gateway retry wait and override in release Orion"
      "The investigation followed the implementation, a traced event, and the release decision."]

def unrelated (count : Nat) : List Value :=
  (List.range count).map fun i =>
    observed s!"audit photovoltaic telemetry collector instrument-{i}"
      s!"Photodiode readout calibration event {i}: dark current measurement recorded."

def neighboring (count : Nat) : List Value :=
  (List.range count).map fun i =>
    observed s!"investigate the gateway retry clamp and override in legacy release Mira profile {i}"
      s!"Mira retry profile {i}: gateway clamps the default wait; the override follows the archived compatibility path."

def publish (database : System.FilePath) (values : List Value) : IO Unit := do
  let _ ← Persistence.appendPrepared database fun base => do
    let transaction ← values.foldlM (fun transaction value =>
      if valid : Relation.wellFormed value then pure (transaction.stageValue value valid)
      else throw "invalid history probe relation") (Transaction.begin base)
    pure (transaction, ())
  pure ()

structure Fixture where
  root : System.FilePath
  binary : System.FilePath
  runtimeRoot : System.FilePath

def Fixture.hook (f : Fixture) (session event : String) : IO Json := do
  let trace := f.root / s!"{session}.trace"
  let input := Json.mkObj [
    ("hook_event_name", toJson event), ("session_id", toJson session), ("turn_id", toJson "one"),
    ("cwd", toJson f.root.toString), ("prompt", toJson question)]
  let result ← IO.Process.output {
    cmd := f.binary.toString, args := #["codex-hook"], cwd := some f.root
    env := #[
      ("EGGSHELL_DATA_ROOT", some (f.root / "data").toString),
      ("EGGSHELL_CONFIG", some (f.root / "config.toml").toString),
      ("EGGSHELL_PREFIX", some f.runtimeRoot.toString),
      ("EGGSHELL_HANDOFF_TRACE", some trace.toString),
      ("PLUGIN_ROOT", none), ("CODEX_THREAD_ID", none)] } (some input.compress)
  unless result.exitCode == 0 do throw (IO.userError result.stderr)
  IO.ofExcept (Json.parse result.stdout)

def Fixture.stop (f : Fixture) (session : String) : IO Unit := do
  let endpoint := f.root / "data" / "sessions" / session / "daemon.json"
  if ← endpoint.pathExists then
    let payload ← IO.ofExcept (Json.parse (← IO.FS.readFile endpoint))
    let worker ← IO.ofExcept (fromJson? payload : Except String Daemon.Endpoint)
    let _ ← Daemon.exchange worker "shutdown" .null
    Daemon.awaitStopped worker

def Fixture.probe (f : Fixture) (stage arm : String) (index : Nat) : IO Unit := do
  let session := s!"{stage}-{arm}-{index}"
  try
    let _ ← f.hook session "SessionStart"
    let start ← IO.monoMsNow
    let response ← f.hook session "UserPromptSubmit"
    let elapsed := (← IO.monoMsNow) - start
    let context := ((response.getObjValD "hookSpecificOutput").getObjValAs? String "additionalContext").toOption.getD ""
    let output := Json.mkObj [
      ("stage", toJson stage), ("arm", toJson arm), ("repeat", toJson index), ("elapsed_ms", toJson elapsed),
      ("completed", toJson (!context.isEmpty && context != Plugin.pendingSearch.text)),
      ("head_sha256", toJson (Sha256.hex (← IO.FS.readBinFile (f.root / "work.egg" / "head")))),
      ("delivered", toJson (witnesses.map (fun witness => context.contains witness))),
      ("sha256", toJson (Sha256.hex context.toUTF8)), ("bytes", toJson context.utf8ByteSize)]
    IO.FS.writeFile (f.root / s!"{session}.txt") context
    IO.println output.compress
  finally f.stop session

def Fixture.configure (f : Fixture) (mode : String) (models : System.FilePath) (budget : Nat)
    (arm : String) : IO Unit := do
  let command := [f.binary.toString, "search-provider", "--mode", mode,
    "--cache", (f.root / "vectors").toString, "--model-cache", models.toString,
    "--trace", (f.root / s!"{arm}-provider.jsonl").toString]
  IO.FS.writeFile (f.root / "config.toml") <|
    "semantic_matcher = " ++ (toJson command).compress ++
      "\ndefault = \"probe\"\n[eggs]\nwork = \"work.egg\"\n[profiles.probe]\nread = [\"work\"]\n" ++ s!"handoff_chars = {budget}\n"

def run (f : Fixture) (mode : String) (models : System.FilePath) (budget : Nat)
    (control : System.FilePath) : IO Unit := do
  let database := f.root / "work.egg"
  let arms := [("control", { f with binary := control }), ("candidate", f)]
  for (stage, additions) in [("initial", initial), ("unrelated", unrelated 128),
      ("neighboring", neighboring 24)] do
    publish database additions
    let head ← IO.FS.readBinFile (database / "head")
    let snapshot ← DB.PageMap.pin database
    for value in initial do
      unless (← Persistence.Store.liveRoot? snapshot value).isSome do
        throw (IO.userError "original evidence is missing from the committed snapshot")
    let count ← Persistence.Store.getNat snapshot.get "liveOutcomes"
    unless (← Persistence.Store.getNat snapshot.get "indexedSearchWorks") == count do
      throw (IO.userError "search index does not cover the entire published fixture")
    IO.println (Json.mkObj [("stage", toJson stage), ("outcomes", toJson count)]).compress
    -- Separate preparation from the two queries measured with a populated cache.
    let warm := { f with binary := control }
    warm.configure mode models budget "control"
    warm.probe stage "control" 0
    for index in [1, 2] do
      for (arm, fixture) in (if index == 1 then arms else arms.reverse) do
        fixture.configure mode models budget arm
        fixture.probe stage arm index
    unless head == (← IO.FS.readBinFile (database / "head")) do
      throw (IO.userError "read-only probe modified the published graph")

end HistoryGrowth

def main (args : List String) : IO UInt32 := do
  let [path, mode, runtimeRoot, models, allowance, controlPath] := args |
    throw (IO.userError "expected new work directory, search mode, runtime root, models path, character budget and control binary")
  let work := System.FilePath.mk path
  if !work.isAbsolute || (← work.pathExists) then throw (IO.userError "expected a new, absolute work directory")
  unless ["lexical", "hybrid"].contains mode do throw (IO.userError "expected lexical or hybrid")
  IO.FS.createDir work
  let binary ← IO.FS.realPath ".lake/build/bin/eggshell"
  let some budget := allowance.toNat? | throw (IO.userError "invalid character budget")
  let control ← IO.FS.realPath (.mk controlPath)
  HistoryGrowth.run ⟨work, binary, .mk runtimeRoot⟩ mode (.mk models) budget control
  pure 0

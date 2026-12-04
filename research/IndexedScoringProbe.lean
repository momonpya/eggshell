module

public import Eggshell.Daemon
public import Eggshell.Sha256

@[expose] public section

open Lean Eggshell Eggshell.Plugin

namespace IndexedScoringProbe

def question := "How does Orion clamp the gateway retry delay, and what is the effect of an administrator override?"

def expected := [
  "return min(delay_ms, 4000);",
  "GATEWAY retry: admin override bypasses the normal wait",
  "Orion accepted a bounded default and a separate administrator path"
]

def observation (work body : String) : Value :=
  (OutcomeEdge.make (.text work) (.text body) [] (by simp) (by simp)).relation

def base : List Value :=
  let source := "Inspect the gateway retry clamp in release Orion"
  let trace := "Open the Orion gateway retry event trace"
  let ticket := "Read the Orion release acceptance ticket"
  let parent := "Investigate the gateway retry wait and override in release Orion"
  let children := [source, trace, ticket].map Value.text
  let relation := if valid : Value.text parent ∉ children then
    [(AllEdge.make (.text parent) children (by simp [children]) valid).relation] else []
  relation ++ [
    observation parent "The original investigation consulted implementation, trace and release evidence.",
    observation source ("// Clamp the retry delay in Orion\n" ++ expected[0]!),
    observation trace (expected[1]! ++ "\n" ++ String.join ((List.range 410).map fun i =>
      s!"archived gateway retry event {i}: recorded request timestamp\n")),
    observation ticket expected[2]!]

def history (start count : Nat) : List Value :=
  (List.range count).map fun i =>
    let entry := start + i
    observation s!"Read vibration sensor calibration {entry}"
      s!"Bearing vibration trace {entry}: monitor recorded harmonic and thermal calibration readings."

def publish (database : System.FilePath) (values : List Value) : IO Unit := do
  let _ ← Persistence.appendPrepared database fun base => do
    let transaction ← values.foldlM (fun transaction value =>
      if valid : Relation.wellFormed value then pure (transaction.stageValue value valid)
      else throw "invalid scoring fixture relation") (Transaction.begin base)
    pure (transaction, ())
  pure ()

structure Fixture where
  root : System.FilePath
  control : System.FilePath
  candidate : System.FilePath
  runtimeRoot : System.FilePath
  models : System.FilePath

def Fixture.provider (f : Fixture) (binary : System.FilePath) : List String :=
  [binary.toString, "search-provider", "--mode", "hybrid", "--cache", (f.root / "vectors").toString,
    "--model-cache", f.models.toString]

def Fixture.prepare (f : Fixture) (snapshot : Persistence.Store.Snapshot)
    (documents : List Persistence.Store.SearchDocument) : IO Nat := do
  let mut items : Array SemanticMatcher.Item := #[⟨"query", question⟩]
  let mut count : Nat := 0
  for document in documents do
    for index in List.finRange document.windows.length do
      let text ← Persistence.Store.readSearchWindow snapshot document index.val
      items := items.push ⟨document.windows[index.val], text⟩
      count := count + 1
      if items.size == 256 then
        let _ ← SemanticMatcher.indexWorks (f.provider f.control) items.toList
        items := #[]
  let _ ← SemanticMatcher.indexWorks (f.provider f.control) items.toList
  pure count

def Fixture.hook (f : Fixture) (binary : System.FilePath) (session event : String) : IO Json := do
  let input := Json.mkObj [
    ("hook_event_name", toJson event), ("session_id", toJson session), ("turn_id", toJson "one"),
    ("cwd", toJson f.root.toString), ("prompt", toJson question)]
  let result ← IO.Process.output {
    cmd := binary.toString, args := #["codex-hook"], cwd := some f.root
    env := #[
      ("EGGSHELL_DATA_ROOT", some (f.root / "data").toString),
      ("EGGSHELL_CONFIG", some (f.root / s!"{session}.toml").toString),
      ("EGGSHELL_PREFIX", some f.runtimeRoot.toString),
      ("EGGSHELL_HANDOFF_TRACE", some (f.root / s!"{session}.trace").toString),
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

def Fixture.probe (f : Fixture) (size clients : Nat) (arm : String) (binary : System.FilePath)
    (repeatNo client : Nat) : IO Json := do
  let session := s!"{size}-{clients}-{arm}-{repeatNo}-{client}"
  let trace := f.root / s!"{session}.jsonl"
  let command := f.provider binary ++ ["--trace", trace.toString]
  IO.FS.writeFile (f.root / s!"{session}.toml") <|
    "semantic_matcher = " ++ (toJson command).compress ++
    "\ndefault = \"probe\"\n[eggs]\nwork = \"work.egg\"\n[profiles.probe]\nread = [\"work\"]\nhandoff_chars = 120000\n"
  try
    let _ ← f.hook binary session "SessionStart"
    let start ← IO.monoMsNow
    let response ← f.hook binary session "UserPromptSubmit"
    let elapsed := (← IO.monoMsNow) - start
    let context := ((response.getObjValD "hookSpecificOutput").getObjValAs? String "additionalContext").toOption.getD ""
    IO.FS.writeFile (f.root / s!"{session}.txt") context
    let rows ← if ← trace.pathExists then
        IO.ofExcept (((← IO.FS.readFile trace).splitOn "\n").filter (!·.isEmpty) |>.mapM Json.parse)
      else pure []
    let observations := rows.filter fun row =>
      (row.getObjVal? "selected").isOk || (row.getObjVal? "evidence_windows").isOk
    let exchanges := rows.filterMap (fun row => (row.getObjValAs? Nat "scoring_exchanges").toOption)
    let windows := rows.filterMap (fun row => (row.getObjValAs? Nat "scored_windows").toOption)
    let complete := !context.isEmpty && context != pendingSearch.text && !observations.isEmpty
    return Json.mkObj [
      ("size", toJson size), ("clients", toJson clients), ("arm", toJson arm),
      ("repeat", toJson repeatNo), ("client", toJson client), ("elapsed_ms", toJson elapsed),
      ("complete", toJson complete), ("delivered", toJson (expected.map (context.contains ·))),
      ("body_sha256", toJson (Sha256.hex context.toUTF8)),
      ("rank_and_position_sha256", toJson (Sha256.hex (toJson observations).compress.toUTF8)),
      ("scoring_exchanges", toJson exchanges), ("scored_windows", toJson windows)]
  finally f.stop session

def Fixture.wave (f : Fixture) (size clients : Nat) (arm : String) (binary : System.FilePath)
    (repeatNo : Nat) : IO Unit := do
  let start ← IO.monoMsNow
  let pending ← (List.range clients).mapM fun index =>
    IO.asTask (f.probe size clients arm binary repeatNo index) .dedicated
  let results ← pending.mapM (m := BaseIO) IO.wait
  let elapsed := (← IO.monoMsNow) - start
  for result in results do
    let row ← IO.ofExcept result
    IO.println row.compress
  IO.println (Json.mkObj [("size", toJson size), ("clients", toJson clients), ("arm", toJson arm),
    ("repeat", toJson repeatNo), ("wave_ms", toJson elapsed)]).compress

def run (f : Fixture) (clients : Nat) : IO Unit := do
  let database := f.root / "work.egg"
  let arms := [("control", f.control), ("candidate", f.candidate)]
  for additions in [base, history 0 384, history 384 1152] do
    publish database additions
    let head := database / "head"
    let before ← IO.FS.readBinFile head
    let snapshot ← DB.PageMap.pin database
    let documents ← Persistence.Store.searchDocuments snapshot
    for value in base do
      unless (← Persistence.Store.liveRoot? snapshot value).isSome do
        throw (IO.userError "original graph is missing from the committed snapshot")
    let count ← f.prepare snapshot documents
    IO.println (Json.mkObj [("size", toJson documents.length), ("windows", toJson count),
      ("baseline_exchanges", toJson (documents.map (fun row => (row.windows.length + 31) / 32)).sum),
      ("head_sha256", toJson (Sha256.hex before))]).compress
    let concurrent := if documents.length == 388 then clients else 1
    for repeatNo in [1, 2] do
      for (arm, binary) in (if repeatNo == 1 then arms else arms.reverse) do
        f.wave documents.length concurrent arm binary repeatNo
    unless before == (← IO.FS.readBinFile head) do
      throw (IO.userError "read-only probes updated the authoritative graph")

end IndexedScoringProbe

def main (args : List String) : IO UInt32 := do
  let [root, controlPath, candidatePath, models, parallelism] := args |
    throw (IO.userError "expected a new directory, control binary, candidate binary, model cache and client count")
  let root := System.FilePath.mk root
  if !root.isAbsolute || (← root.pathExists) then throw (IO.userError "expected a new absolute directory")
  let some clients := parallelism.toNat? | throw (IO.userError "invalid client count")
  unless 0 < clients && clients ≤ 16 do throw (IO.userError "client count must be between 1 and 16")
  IO.FS.createDir root
  IndexedScoringProbe.run ⟨root, ← IO.FS.realPath (.mk controlPath), ← IO.FS.realPath (.mk candidatePath),
    ← Paths.installRoot, .mk models⟩ clients
  pure 0

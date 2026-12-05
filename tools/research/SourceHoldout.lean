import tools.research.OriginalEvidence
import Eggshell.SynapseIndex
import Eggshell.SynapseProvenance

open Lean System Eggshell DB Synapses

private structure ReadSpec where
  path : String
  first : Nat
  last : Nat
  anchor : Option String := none
  deriving FromJson

private structure Capture where
  topic : String
  reads : Array ReadSpec
  deriving FromJson

private structure Question where
  prompt : String
  paraphrase : String
  required : Array Research.OriginalEvidence.Reference
  deriving FromJson

private def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

private def load (file : FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile file))

private def checked (process : IO.Process.SpawnArgs) (input : Option String := none) : IO String := do
  let reply ← IO.Process.output process input
  check (reply.exitCode == 0) s!"{process.cmd} {process.args} failed: {reply.stderr} {reply.stdout}"
  return reply.stdout

private def capture (workspace root executable : FilePath) (plan : Array Capture) : IO Unit := do
  check (!plan.isEmpty && plan.all fun session => !session.topic.trimAscii.isEmpty && !session.reads.isEmpty)
    "capture needs nonempty sessions and reads"
  let config := root / "config.toml"
  let database := root / "work.egg"
  check (!(← database.pathExists) && !(← config.pathExists)) "capture needs a fresh trial directory"
  discard <| PageMap.create database (Persistence.valueToJson (.text "source survey")).compress
  let state := root / "writer"
  IO.FS.createDirAll state
  IO.FS.writeFile config
    ("default = \"work\"\n[eggs]\nproject = " ++ (toJson database.toString).compress ++
      "\n[profiles.work]\nread = [\"project\"]\nwrite = \"project\"\n")
  let process : IO.Process.SpawnArgs := {
    cmd := executable.toString, cwd := some workspace,
    env := #[("EGGSHELL_PREFIX", some executable.parent.get!.parent.get!.toString),
      ("EGGSHELL_CONFIG", some config.toString), ("EGGSHELL_DATA_ROOT", some state.toString),
      ("EGGSHELL_PROFILE", some "work"), ("CODEX_THREAD_ID", none), ("CODEX_TURN_ID", none)] }
  let mut occurrences : Array Occurrence := #[]
  try
    for (session, index) in plan.zipIdx do
      let chat := s!"capture-{index}"
      let turn := "source-survey"
      let event := fun name fields => do
        let request := Json.mkObj ([("cwd", toJson workspace.toString), ("session_id", toJson chat),
          ("turn_id", toJson turn), ("hook_event_name", toJson name)] ++ fields)
        let response ← checked {process with args := #["codex-hook"]} (some request.compress)
        IO.ofExcept (Json.parse response)
      discard <| event "SessionStart" []
      discard <| event "UserPromptSubmit" [("prompt", toJson session.topic)]
      let observe := fun id command => do
        let fields := [("tool_name", toJson "functions.exec_command"), ("tool_use_id", toJson (id : String)),
          ("tool_input", Json.mkObj [("cmd", toJson command)])]
        let before ← event "PreToolUse" fields
        check ((before.getObjValD "hookSpecificOutput").getObjValD "permissionDecision" != toJson "deny")
          "capture unexpectedly tried to reuse the exact operation"
        let output ← checked {cmd := "/bin/sh", args := #["-c", command], cwd := some workspace}
        discard <| event "PostToolUse" (fields ++ [("tool_response", Json.mkObj
          [("output", toJson output), ("exit_code", toJson (0 : Nat))])])
        return output
      for (spec, tool) in session.reads.zipIdx do
        let {path, first, last, anchor} := spec
        check (safeRelative path && !path.startsWith "-" && path.toList.all (fun c =>
          c.isAlphanum || "/_.-".contains c) && first > 0 && first ≤ last) "invalid read declaration"
        let start ← match anchor with
          | none => pure first
          | some line => do
            check (!line.isEmpty && line.toList.all fun c => c.isAlphanum || " _.-".contains c)
              "invalid literal locator"
            let id := s!"locate-{tool}"
            let found ← observe id s!"rg -nH --no-config -Fx -e '{line}' -- {path}"
            let [file, row, content] := found.trimAsciiEnd.toString.splitOn ":"
              | throw (IO.userError s!"locator did not return a unique original for {path}")
            let some start := row.toNat? | throw (IO.userError s!"invalid locator position for {path}")
            check (file == path && start == first && content == line)
              s!"locator changed after freezing {path}:{first}"
            occurrences := occurrences.push ⟨chat, turn, id⟩
            pure start
        let id := s!"read-{tool}"
        let output ← observe id s!"nl -ba {path} | sed -n '{start},{last}p'"
        check (!output.isEmpty && (output.splitOn "\n").length == last - first + 2)
          s!"read did not capture every declared line of {path}:{first}-{last}"
        occurrences := occurrences.push ⟨chat, turn, id⟩
      discard <| event "Stop" []
      discard <| event "SessionEnd" []
  finally
    try discard <| checked {process with args := #["codex-daemon", "shutdown"]}
    finally discard <| checked {process with args := #["publication-control", "shutdown"]}
  let snapshot ← PageMap.pin database
  let stored ← Provenance.records snapshot
  let published := Std.HashSet.ofArray (stored.map (·.origin.occurrence))
  check (occurrences.all published.contains) "native capture is missing a portable source observation"
  IO.println ((Json.mkObj [("captured", toJson occurrences.size), ("head", toJson snapshot.head)]).compress)

private def freeze (workspace root file : FilePath) : IO Unit := do
  let database := root / "work.egg"
  let source ← PageMap.pin database
  let questions ← IO.ofExcept ((← load file).getObjValAs? (Array Question) "questions")
  check (questions.size == 3) "the burst runner expects three question groups"
  let (documents, reads) ← Research.OriginalEvidence.loadEvidence source
  let output := root / "questions"
  check (!(← output.pathExists) && !(← (root / "freeze.json").pathExists) &&
    !(← (root / "paraphrases.json").pathExists)) "the trial already has frozen questions"
  let mut topics := #[]
  let mut prompts := #[]
  let mut coverage := #[]
  for (question,index) in questions.zipIdx do
    let resolved ← Research.OriginalEvidence.resolve workspace source.head.identity documents reads question.required
    let stored ← IO.ofExcept (Research.RequiredDelivery.freeze resolved.requirements (resolved.reads.map (·.source)))
    check (stored.initiallyUnavailable.isEmpty && stored.units.size == question.required.size &&
      !stored.units.isEmpty && !question.prompt.trimAscii.isEmpty && !question.paraphrase.trimAscii.isEmpty &&
      question.prompt != question.paraphrase)
      s!"question {index+1} does not have all its declared originals"
    let base := Sha256.hex question.prompt.toUTF8
    topics := topics.push (Json.mkObj [("topic", toJson (index+1)), ("items", toJson stored),
      ("bindings", toJson resolved.bindings)])
    prompts := prompts.push (Json.mkObj [("baseSha256", toJson base), ("prompt", toJson question.paraphrase)])
    coverage := coverage.push stored.units.size
  check ((← PageMap.pin database).head == source.head) "coverage audit changed the source publication"
  IO.FS.createDir output
  for (question,index) in questions.zipIdx do
    IO.FS.writeFile (output / s!"{index+1}.txt") question.prompt
  IO.FS.writeFile (root / "freeze.json") (Json.mkObj [
    ("storedOriginals", Json.mkObj [("head", toJson source.head), ("topics", toJson topics)]),
    ("followupPromptSha256", toJson (questions.map fun question => Sha256.hex question.prompt.toUTF8))]).compress
  IO.FS.writeFile (root / "paraphrases.json") (Json.mkObj [
    ("sourceRoot", toJson (source.head.root.map (·.checksum))), ("prompts", toJson prompts)]).compress
  IO.println ((Json.mkObj [("documents", toJson documents.size), ("verifiedOriginals", toJson coverage)]).compress)

private def auditLocators (root : FilePath) (plan : Array Capture) : IO Unit := do
  let source ← PageMap.pin (root / "work.egg")
  let some index ← Synapses.Index.openShared? source
    | throw (IO.userError "missing checked graph for the frozen publication")
  let recorded := Std.HashSet.ofArray ((← Provenance.records source).map (·.origin.occurrence))
  let mut pairs := #[]
  for (session, indexNumber) in plan.zipIdx do
    for (spec, tool) in session.reads.zipIdx do
      unless spec.anchor.isSome do continue
      let start := s!"capture-{indexNumber}"
      let producer : Occurrence := ⟨start, "source-survey", s!"locate-{tool}"⟩
      let consumer : Occurrence := ⟨start, "source-survey", s!"read-{tool}"⟩
      check (recorded.contains producer && recorded.contains consumer)
        "either side of the locator is missing in the publication"
      let facts ← index.maintenanceFacts (.consumer consumer)
      let edges := facts.filterMap fun fact => match fact with
        | .consumed edge => some edge
        | _ => none
      let intended := edges.filter (·.producer == producer)
      pairs := pairs.push (Json.mkObj [("read", toJson consumer),
        ("path", toJson spec.path), ("first", toJson spec.first),
        ("matched", toJson (intended.map (·.kind))),
        ("competing", toJson ((edges.filter (·.producer != producer)).map (·.kind))),
        ("matchedFileRows", toJson (intended.flatMap fun edge =>
          edge.rows.filter fun row => row.file?.any (·.relative == spec.path) &&
            row.first ≤ spec.first && spec.first ≤ row.last))])
  check ((← PageMap.pin source.directory).head == source.head) "the source publication changed"
  IO.println ((Json.mkObj [("source", toJson source.head), ("pairs", toJson pairs)]).compress)

def main (arguments : List String) : IO Unit := do
  match arguments with
  | ["capture", workspace, trial, executable, plan] =>
    capture (.mk workspace) (.mk trial) (.mk executable)
      (← IO.ofExcept ((← load (.mk plan)).getObjValAs? (Array Capture) "sessions"))
  | ["freeze", workspace, trial, questions] => freeze (.mk workspace) (.mk trial) (.mk questions)
  | ["audit-locators", trial, plan] =>
    auditLocators (.mk trial) (← IO.ofExcept ((← load (.mk plan)).getObjValAs? (Array Capture) "sessions"))
  | _ => throw (IO.userError
    "capture WORKSPACE TRIAL EXECUTABLE PLAN, freeze WORKSPACE TRIAL QUESTIONS, or audit-locators TRIAL PLAN")

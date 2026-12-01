import Lean
import Eggshell.SynapseDecision

open Lean System

/-! Two new chats ask about different relationships in the same published Work.
The new site's terminology differs from the recorded maintenance trace.
Freeze both originals and both distractors before running either arm. -/
private def operations : List (String × Json × Json) := [
  ("sample_supply_spike",Json.mkObj [("station","North")],Json.mkObj [("trace_id","BRK-274")]),
  ("isolate_power_feed",Json.mkObj [("trace_id","BRK-274")],Json.mkObj [("ack","accepted")]),
  ("sample_stable_voltage",Json.mkObj [("station","North")],Json.mkObj [("trace_id","RUN-671")]),
  ("resume_power_feed",Json.mkObj [("trace_id","RUN-671")],Json.mkObj [("ack","accepted")])]

private def questions : List (String × String × String) := [
  ("別の設備で、異常時に給電を遮断した経緯をたどりたい。以前の設備でその操作に渡した計測記録の番号は？","BRK-274","RUN-671"),
  ("別の設備で、安全に運転を再開できた経緯をたどりたい。以前の設備でその操作に渡した計測記録の番号は？","RUN-671","BRK-274")]

private structure Trial where
  exe : String
  root : FilePath
  arm : String
  prefixPath : String
  port : Option String

private def Trial.call (t : Trial) (args : Array String) (payload := "") : IO String := do
  let result ← IO.Process.output {
    cmd := t.exe,args,cwd := some (t.root / "site"),
    env := #[("EGGSHELL_PREFIX",some t.prefixPath),("HF_HUB_OFFLINE",some "1"),
      ("EGGSHELL_DATA_ROOT",some (t.root / t.arm / "private").toString),
      ("EGGSHELL_CONFIG",some (t.root / t.arm / "config.toml").toString),
      ("EGGSHELL_SYNAPSE_DECISION_PORT",t.port),("CODEX_THREAD_ID",none)]} (some payload)
  if result.exitCode != 0 then throw (IO.userError s!"{args}: {result.stderr}")
  return result.stdout

private def Trial.hook (t : Trial) (session event : String) (fields : List (String × Json) := []) : IO Json := do
  let input := Json.mkObj ([("session_id",toJson session),("turn_id","1"),("hook_event_name",toJson event),
    ("cwd",toJson (t.root / "site").toString)] ++ fields)
  IO.ofExcept (Json.parse (← t.call #["codex-hook"] input.compress))

private def Trial.warm (t : Trial) : IO Unit := do
  let warm ← t.call #["egg","warm","project"]
  IO.FS.writeFile (t.root / t.arm / "warm.json") warm
  let dbs ← IO.ofExcept (Json.parse warm >>= (·.getObjVal? "databases") >>= Json.getArr?)
  unless dbs.size == 1 do throw (IO.userError "expected one warm database")
  let after ← IO.ofExcept (dbs[0]!.getObjVal? "after")
  for key in ["discovery","focus"] do
    let catalogue ← IO.ofExcept (after.getObjVal? key)
    let total ← IO.ofExcept (catalogue.getObjValAs? Nat "windows")
    let valid ← IO.ofExcept (catalogue.getObjValAs? Nat "valid")
    unless total > 0 && valid == total do throw (IO.userError s!"incomplete {key} index")

private def Trial.seed (t : Trial) : IO Unit := do
  let session := "capture"
  discard <| t.hook session "SessionStart"
  discard <| t.hook session "UserPromptSubmit" [("prompt","Record both maintenance operations at station North.")]
  for (name,input,response) in operations do
    let fields := [("tool_name",toJson ("mcp__station__" ++ name)),("tool_use_id",toJson name),("tool_input",input)]
    discard <| t.hook session "PreToolUse" fields
    discard <| t.hook session "PostToolUse" (fields ++ [("tool_response",response)])
  discard <| t.hook session "Stop" [("last_assistant_message","The station maintenance traces were recorded.")]
  discard <| t.hook session "SessionEnd"
  discard <| t.call #["codex-daemon","shutdown"]
  let db := t.root / "site" / "project.egg"
  let deadline := (← IO.monoMsNow)+30000
  repeat
    if ← (db / "head").pathExists then
      let saved ← t.call #["inspect-graph",db.toString]
      if operations.all (fun (name,_,_) => saved.contains name) && questions.all (fun (_,gold,_) => saved.contains gold) then break
    if (← IO.monoMsNow) ≥ deadline then throw (IO.userError "fixture originals were not published")
    IO.sleep 100
  t.warm

private def Trial.read (t : Trial) : IO Unit := do
  t.warm
  for ((question,gold,other),i) in questions.zipIdx do
    let session := s!"{t.arm}-{i}"
    discard <| t.hook session "SessionStart"
    let start ← IO.monoMsNow
    let reply ← t.hook session "UserPromptSubmit" [("prompt",toJson question)]
    let elapsed := (← IO.monoMsNow)-start
    let body := (reply.getObjVal? "hookSpecificOutput" >>= (·.getObjValAs? String "additionalContext")).toOption.getD ""
    IO.FS.writeFile (t.root / t.arm / s!"{i}.txt") body
    IO.println (Json.mkObj [("question",toJson i),("required",toJson (body.contains gold)),
      ("distractor",toJson (body.contains other)),("elapsedMs",toJson elapsed),("bytes",toJson body.utf8ByteSize),
      ("sha256",toJson (Eggshell.Sha256.hex body.toUTF8))]).compress
    discard <| t.hook session "SessionEnd"

/-- On this five-owner synthetic DB, separate the classifier's error from the
hook's admission boundary. Every consumer comes from the saved snapshot. -/
private def auditEdges (t : Trial) (port : Nat) : IO Unit := do
  let source ← Eggshell.DB.PageMap.pin (t.root / "site" / "project.egg")
  let graph ← Eggshell.Persistence.Store.materialize source
  let owners := graph.values.filterMap Eggshell.OutcomeEdge.fromValue?
  unless owners.length == 5 do throw (IO.userError "expected only the five fixture Outcomes")
  let indexed ← Eggshell.Synapses.Recommend.prepare source true
  let occurrences := owners.toArray.flatMap Eggshell.Synapses.Provenance.identities
  let found ← indexed.collect #[] "" ((← IO.monoMsNow)+5000) {} (occurrences.map (·,0))
  unless found.complete && found.available do throw (IO.userError "incomplete diagnostic walk")
  let db := source.head.identity
  let context := fun () => owners.foldl (fun (ctx : Eggshell.Synapses.Decision.Context) owner =>
    ctx.insert db owner) {}
  for ((question,_,_),i) in questions.zipIdx do
    let (ranked,review) ← Eggshell.Synapses.Decision.rerank #[(db,found)] question context
      (Eggshell.Synapses.Decision.localScores port)
    let rows := ranked.flatMap (·.admitted) |>.filterMap fun offer => match offer.fact with
      | .consumed edge => some (edge.term,offer.priority)
      | _ => none
    IO.println (Json.mkObj [("scope","all recorded fixture consumers"),("question",toJson i),
      ("review",toJson review),("witnessPriorities",toJson rows)]).compress

def main (args : List String) : IO Unit := do
  let [exe,dir,prefixPath,arm,port] := args |
    throw (IO.userError "BINARY NEW-TRIAL-ROOT PREFIX seed|baseline|graph|decision|edges PORT")
  unless ["seed","baseline","graph","decision","edges"].contains arm do throw (IO.userError "unknown arm")
  let root := FilePath.mk dir
  if ← (root / arm).pathExists then throw (IO.userError "trial arm already exists")
  if arm == "seed" && (← (root / "site").pathExists) then throw (IO.userError "new site required")
  IO.FS.createDirAll (root / arm)
  IO.FS.createDirAll (root / "site")
  let t : Trial := ⟨exe,root,arm,prefixPath,if ["decision","graph"].contains arm then some port else none⟩
  if arm == "edges" then
    let some number := port.toNat? | throw (IO.userError "expected local port")
    auditEdges t number
    return
  let config := "default = \"trial\"\n[eggs]\nproject = " ++ (toJson (root / "site" / "project.egg").toString).compress ++
    "\n[profiles.trial]\nread = [\"project\"]\n" ++ (if arm == "seed" then "write = \"project\"\n" else "") ++
    "handoff_chars = 6500\n"
  IO.FS.writeFile (root / arm / "config.toml") config
  try
    if arm == "seed" then t.seed else t.read
  finally
    try discard <| t.call #["codex-daemon","shutdown"]
    finally discard <| t.call #["publication-control","shutdown"]

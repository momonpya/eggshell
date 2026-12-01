import Eggshell.SynapseBuild
import Eggshell.SynapseUsage
import Eggshell.ObservedInputContrast
import Eggshell.CrossCaseContrast
import Eggshell.Persistence

open Lean System Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction

namespace ContrastTrial

private def require (ok : Bool) (msg : String) : IO Unit := unless ok do throw (IO.userError msg)

private def jsonFile (path : FilePath) : IO Json := do IO.ofExcept (Json.parse (← IO.FS.readFile path))

private def packages := ["libpng16","libtiff-4","freetype2","liblzma","libwebp","libusb-1.0","libjpeg","libgcrypt","glib-2.0"]

structure Operation where
  args : Array String
  stdout : String
  deriving FromJson, ToJson, Inhabited

def Operation.command (op : Operation) := "pkg-config " ++ " ".intercalate op.args.toList

private def ask (pkg : String) : String :=
  s!"For {pkg}, what changed in the link libraries when switching from shared to static linking? Include both original link lines and identify dependencies added in the second run."

private def runPkg (args : Array String) (cwd : FilePath) : IO String := do
  let proc ← IO.Process.output {cmd := "pkg-config", args, cwd := some cwd}
  require (proc.exitCode == 0 && !proc.stdout.trimAscii.isEmpty) s!"pkg-config failed {args}: {proc.stderr}"
  return proc.stdout

private def freeze (root : FilePath) : IO Unit := do
  let mut args := #[#["--list-package-names"]]
  for mode in ["--shared","--static"] do
    for pkg in packages do args := args.push #[mode,"--libs-only-l",pkg]
  let ops ← args.mapM fun a => return ({args := a, stdout := ← runPkg a (root / "site")} : Operation)
  IO.FS.writeFile (root / "frozen.json") (Json.mkObj [
    ("operations",toJson ops),("questions",toJson ((packages.take 3).map ask)),
    ("pkgConfigVersion",toJson (← runPkg #["--version"] (root / "site")).trimAscii.toString)]).compress

structure Trial where
  root : FilePath
  arm : String
  chars : Nat
  deriving Inhabited

def Trial.db (t : Trial) := t.root / "site" / "project.egg"
def Trial.localDir (t : Trial) := t.root / t.arm
def Trial.dataDir (t : Trial) := t.localDir / "private"

def Trial.configure (t : Trial) : IO Unit := do
  IO.FS.createDirAll t.localDir
  IO.FS.writeFile (t.localDir / "config.toml")
    ("default = \"trial\"\n[eggs]\nproject = " ++ (toJson t.db.toString).compress ++
      "\n[profiles.trial]\nread = [\"project\"]\n" ++ (if t.arm == "seed" then "write = \"project\"\n" else "") ++
      s!"handoff_chars = {t.chars}\n")

def Trial.call (t : Trial) (args : Array String) (payload := "") : IO String := do
  let install := t.root / "prefix"
  let proc ← IO.Process.output {
    cmd := (install / "libexec/eggshell").toString, args, cwd := some (t.root / "site"),
    env := #[("EGGSHELL_PREFIX",some install.toString),("EGGSHELL_PROFILE",some "trial"),
      ("EGGSHELL_CONFIG",some (t.localDir / "config.toml").toString),("EGGSHELL_DATA_ROOT",some t.dataDir.toString),
      ("HF_HUB_OFFLINE",some "1"),("CODEX_THREAD_ID",none),("CODEX_TURN_ID",none),("PLUGIN_ROOT",none),
      ("EGGSHELL_CROSS_CASE",some (if t.arm.startsWith "transfer" then "1" else "0")),
      ("EGGSHELL_OBSERVED_INPUT_CONTRASTS",some (if t.arm.startsWith "contrast" || t.arm.startsWith "transfer" then "1" else "0"))]} (some payload)
  require (proc.exitCode == 0) s!"{args}: {proc.stderr}"
  return proc.stdout

def Trial.hook (t : Trial) (session event : String) (fields : List (String × Json) := []) : IO Json := do
  let input := Json.mkObj ([("session_id",toJson session),("turn_id","first"),("hook_event_name",toJson event),
    ("cwd",toJson (t.root / "site").toString)] ++ fields)
  IO.ofExcept (Json.parse (← t.call #["codex-hook"] input.compress))

def Trial.stop (t : Trial) : IO Unit := do
  discard <| t.call #["codex-daemon","shutdown"]
  discard <| t.call #["publication-control","shutdown"]

def Trial.captureTurn (t : Trial) (session prompt : String) (ops : Array Operation) : IO Unit := do
  discard <| t.hook session "SessionStart"
  discard <| t.hook session "UserPromptSubmit" [("prompt",toJson prompt)]
  for (op,i) in ops.zipIdx do
    let fields := [("tool_name",toJson "functions.exec_command"),("tool_use_id",toJson s!"pkg-{i}"),
      ("tool_input",Json.mkObj [("cmd",toJson op.command),("workdir",toJson (t.root / "site").toString)])]
    discard <| t.hook session "PreToolUse" fields
    let actual ← runPkg op.args (t.root / "site")
    require (actual == op.stdout) "command output changed after freezing"
    discard <| t.hook session "PostToolUse" (fields ++ [("tool_response",Json.mkObj [("output",toJson actual)])])
  discard <| t.hook session "Stop" [("last_assistant_message","The requested inspections were recorded.")]
  discard <| t.hook session "SessionEnd"

def Trial.verifyWarm (t : Trial) : IO Unit := do
  let warm ← t.call #["egg","warm","project"]
  IO.FS.writeFile (t.localDir / "warm.json") warm
  let doctor ← t.call #["egg","doctor"]
  IO.FS.writeFile (t.localDir / "doctor.json") doctor
  let #[row] ← IO.ofExcept (Json.parse doctor >>= (·.getObjValAs? (Array Json) "databases"))
    | throw (IO.userError "expected exactly one database in doctor")
  let snap ← DB.PageMap.pin t.db
  let coverage := row.getObjValD "coverage"
  require (row.getObjValD "state" == toJson "warm" && row.getObjValD "path" == toJson t.db.toString &&
    coverage.getObjValD "revision" == toJson snap.head.revision &&
    (coverage.getObjValD "database").getObjValD "database" == toJson snap.head.identity) "different or cold snapshot"
  for k in ["discovery","focus"] do
    let proj := coverage.getObjValD k
    let n ← IO.ofExcept (proj.getObjValAs? Nat "valid")
    require (n > 0 && proj.getObjValD "windows" == toJson n) s!"missing {k} vectors"

structure Original where
  op : Operation
  doc : Document
  first : Nat
  limit : Nat

private def originals (db : FilePath) (ops : Array Operation) : IO (Array Original) := do
  let snap ← DB.PageMap.pin db
  let reader ← Persistence.Store.NodeReader.new snap
  let docs ← (← Build.entries snap).mapM (fun e => Build.document reader e.id)
  ops.mapM fun op => do
    let #[doc] := docs.filter (fun d => d.native && !d.occurrences.isEmpty &&
      (d.workText.bind (fun text => (workCommand text).toOption)) == some op.command)
      | throw (IO.userError s!"no unique witnessed native operation for {op.command}")
    let raw := doc.source.getD ""
    let response ← IO.ofExcept (Json.parse raw)
    require (response.getObjValD "output" == toJson op.stdout) s!"incorrect stored stdout for {op.command}"
    let spelling := (toJson op.stdout).compress
    let [before,_] := raw.splitOn spelling | throw (IO.userError "expected a unique serialized output string")
    return {op, doc, first := before.length+1, limit := before.length+spelling.length-1}

def Trial.receipt (t : Trial) (session : String) (reply : Json) : IO Json := do
  let mut result := #[]
  for entry in ← (t.dataDir / "receipts").readDir do
    let req := (← jsonFile (entry.path / "request.json")).getObjValD "data"
    if req.getObjValD "session" != toJson session || req.getObjValD "event" != toJson "UserPromptSubmit" then continue
    let receipt := (← jsonFile (entry.path / "published.json")).getObjValD "data"
    let raw ← IO.ofExcept (receipt.getObjValAs? String "output")
    require (receipt.getObjValD "sha256" == toJson (Sha256.hex raw.toUTF8) && (Json.parse raw).toOption == some reply)
      "published receipt differs from stdout"
    result := result.push ((← jsonFile (entry.path / "search.json")).getObjValD "data")
  let #[trace] := result | throw (IO.userError "expected one receipt per first prompt")
  return trace

def Trial.measure (t : Trial) (saved : Array Original) (qs : Array String) : IO Unit := do
  let snap ← DB.PageMap.pin t.db
  require ((← jsonFile (t.root / "head.json")) == toJson snap.head) "snapshot changed"
  for (question,i) in qs.zipIdx do
    let pkg := packages[i]!
    let session := s!"{t.arm}-{i}"
    discard <| t.hook session "SessionStart"
    let start ← IO.monoMsNow
    let reply ← t.hook session "UserPromptSubmit" [("prompt",toJson question)]
    let elapsed := (← IO.monoMsNow)-start
    let trace ← t.receipt session reply
    let body := ((reply.getObjValD "hookSpecificOutput").getObjValAs? String "additionalContext").toOption.getD ""
    let packet := presented body (saved.map (·.doc)) #[]
    let shown := saved.filter fun orig => !packet.uncertainOwners.contains orig.doc.owner &&
      packet.bindings.any (fun (id,lo,hi) => id == orig.doc.owner && lo ≤ orig.first && orig.limit ≤ hi)
    let required := saved.filter (fun o => o.op.args.back? == some pkg)
    require (required.size == 2) "expected two independently verified observations"
    let delivered := required.filter (fun o => shown.any (·.doc.owner == o.doc.owner))
    let report := Json.mkObj [("arm",toJson t.arm),("budget",toJson t.chars),("package",toJson pkg),
      ("required",toJson (required.map (·.op.command))),("delivered",toJson (delivered.map (·.op.command))),
      ("allDelivered",toJson (shown.map (·.op.command))),("hookMs",toJson elapsed),("bytes",toJson body.utf8ByteSize),
      ("bodySha256",toJson (Sha256.hex body.toUTF8)),("questionSha256",toJson (Sha256.hex question.toUTF8)),
      ("sourceRoot",toJson (snap.head.root.map (·.checksum))),("trace",trace.getObjValD "trace")]
    IO.FS.writeFile (t.localDir / s!"{i}.json") report.compress
    IO.FS.writeFile (t.localDir / s!"{i}.txt") body
    IO.println s!"{pkg}: {delivered.size}/2 ({elapsed} ms)"
    discard <| t.hook session "SessionEnd"
  require ((← DB.PageMap.pin t.db).head == snap.head) "reader changed the source"

structure Question where
  pkg : String
  symptom : String
  prompt : String
  needed : List String
  competing : List String
  deriving FromJson, ToJson, Inhabited

def siteQuestions : Array Question := Id.run do
  let mut qs := #[]
  for pkg in ["libpng16","libtiff-4","freetype2"] do
    let links := ["--shared","--static"].map fun flag => s!"pkg-config {flag} --libs-only-l {pkg}"
    let paths := ["--cflags-only-I","--libs-only-L"].map fun flag => s!"pkg-config {flag} {pkg}"
    qs := qs.push ⟨pkg,"dependencies",s!"For {pkg}, deployment failed. The executable has undefined references on an offline system although it builds on the workstation. What observations in our investigation would distinguish missing dependencies?",links,paths⟩
    qs := qs.push ⟨pkg,"directories",s!"For {pkg}, deployment failed. The SDK was relocated and its headers cannot be found on the target although it builds on the workstation. What observations would show where the build searched?",paths,links⟩
    qs := qs.push ⟨pkg,"unspecified",s!"For {pkg}, deployment failed after a successful workstation build. What evidence do we have?",[],links++paths⟩
  return qs

private def historyA := "Deployment failed for libwebp. An offline executable reports undefined references. Inspect the transitive dependencies requested by our build."
private def historyB := "Deployment failed for libgcrypt. The target toolchain was relocated and headers disappeared. Inspect the directories used to find compilation inputs and library files."

private def caseOps (pkg : String) (dependencies : Bool) : Array (Array String) :=
  if dependencies then #[#["--shared","--libs-only-l",pkg],#["--static","--libs-only-l",pkg]]
  else #[#["--cflags-only-I",pkg],#["--libs-only-L",pkg]]

private def freezeCases (root : FilePath) : IO Json := do
  let mut args := caseOps "libwebp" true ++ caseOps "libgcrypt" false
  for pkg in ["libpng16","libtiff-4","freetype2"] do args := args ++ caseOps pkg true ++ caseOps pkg false
  let ops ← args.mapM fun a => return ({args := a, stdout := ← runPkg a (root / "site")} : Operation)
  return Json.mkObj [("operations",toJson ops),("questions",toJson siteQuestions),
    ("historicalPrompts",toJson [historyA,historyB]),
    ("pkgConfigVersion",toJson (← runPkg #["--version"] (root / "site")).trimAscii.toString)]

def Trial.caseMeasure (t : Trial) (saved : Array Original) (qs : Array Question) : IO Unit := do
  let snap ← DB.PageMap.pin t.db
  require ((← jsonFile (t.root / "head.json")) == toJson snap.head) "different publication"
  for (q,i) in qs.zipIdx do
    let session := s!"{t.arm}-{i}"
    discard <| t.hook session "SessionStart"
    let start ← IO.monoMsNow
    let reply ← t.hook session "UserPromptSubmit" [("prompt",toJson q.prompt)]
    let elapsed := (← IO.monoMsNow)-start
    let trace ← t.receipt session reply
    let body := ((reply.getObjValD "hookSpecificOutput").getObjValAs? String "additionalContext").toOption.getD ""
    let packet := presented body (saved.map (·.doc)) #[]
    let shown := saved.filter fun orig => !packet.uncertainOwners.contains orig.doc.owner &&
      packet.bindings.any (fun (id,lo,hi) => id == orig.doc.owner && lo ≤ orig.first && orig.limit ≤ hi)
    let commands := shown.map (·.op.command)
    for item in q.needed ++ q.competing do
      require ((saved.filter (·.op.command == item)).size == 1) "missing required or competing source"
    let report := Json.mkObj [("arm",toJson t.arm),("package",toJson q.pkg),("symptom",toJson q.symptom),
      ("promptDigest",toJson (Sha256.hex q.prompt.toUTF8)),("root",toJson (snap.head.root.map (·.checksum))),
      ("required",toJson (q.needed.filter commands.contains)),("competing",toJson (q.competing.filter commands.contains)),
      ("other",toJson (commands.filter fun cmd => !(q.needed ++ q.competing).contains cmd)),
      ("ms",toJson elapsed),("bytes",toJson body.utf8ByteSize),("bodyDigest",toJson (Sha256.hex body.toUTF8)),
      ("search",trace.getObjValD "trace"),("completed",trace.getObjValD "completed")]
    IO.FS.writeFile (t.localDir / s!"{i}.json") report.compress
    IO.FS.writeFile (t.localDir / s!"{i}.txt") body
    IO.println s!"{q.pkg} {q.symptom} {q.needed.filter commands.contains |>.length}/{q.needed.length} competing={q.competing.filter commands.contains |>.length}, {elapsed} ms"
    discard <| t.hook session "SessionEnd"
  require ((← DB.PageMap.pin t.db).head == snap.head) "reader modified the source"

private def sessions := ["previous-a","previous-b","target-inventory"]
private def inventoryPrompt := "Record the installed package metadata requested for the component inventory."

def Trial.queued (t : Trial) (session : String) : IO Nat := do
  let mut count := 0
  for kind in ["deferred","checkpoints"] do
    let path := t.dataDir / "sessions" / session / kind
    if ← path.pathExists then count := count + ((← path.readDir).filter (·.fileName.endsWith ".json")).size
  return count

def Trial.drainCases (t : Trial) : IO Unit := do
  for session in sessions do
    if (← t.queued session) > 0 then discard <| t.hook session "SessionEnd"
  let deadline := (← IO.monoMsNow)+60000
  repeat
    if (← sessions.mapM t.queued).sum == 0 then break
    require ((← IO.monoMsNow) < deadline) "native publisher has outstanding source checkpoints"
    IO.sleep 100
  t.stop
  require ((← sessions.mapM t.queued).sum == 0) "shutdown left queued source data"
  let snap ← DB.PageMap.pin t.db
  let reader ← Persistence.Store.NodeReader.new snap
  let mut closed := #[]
  for entry in ← Build.entries snap do
    let edge ← reader.outcome (← reader.locateOutcome entry.id)
    for ((session,turn),p) in CrossCaseContrast.originalEpisode edge entry.work do
      if turn == "first" then closed := closed.push (session,p.prompt)
  for item in sessions.zip [historyA,historyB,inventoryPrompt] do
    require (closed.contains item) s!"missing closing outcome for {item.1}"
  IO.println s!"verified {sessions.length} closed Work outcomes and empty publication queues"

private def paraphrase (q : Question) : Question :=
  {q with prompt := match q.symptom with
    | "dependencies" => s!"For {q.pkg}, deployment failed. The build works locally. On an isolated machine the final binary cannot resolve symbols. Where did the additional libraries come from?"
    | "directories" => s!"For {q.pkg}, deployment failed. The build works locally. Moving the developer kit made include files vanish. Where was the compiler looking?"
    | _ => q.prompt}

def caseTrial (args : List String) : IO Unit := do
  let [dir,arm,chars] := args | throw (IO.userError "cases TRIAL-DIRECTORY ARM BUDGET")
  let root := FilePath.mk dir
  let some budget := chars.toNat? | throw (IO.userError "invalid budget")
  let t : Trial := ⟨root,if arm == "recover" then "seed" else arm,budget⟩
  let file := root / "frozen.json"
  if arm == "seed" then
    require (!(← file.pathExists)) "previous capture exists"
    IO.FS.createDirAll (root / "site")
    IO.FS.writeFile file (← freezeCases root).compress
  if arm == "prepare" then
    let snapshot ← DB.PageMap.pin t.db
    require ((← jsonFile (root / "head.json")) == toJson snapshot.head) "different publication"
    IO.println (← ObservedInputContrast.prepare snapshot)
    IO.println (← CrossCaseContrast.prepare snapshot).compress
    return
  t.configure
  let frozen ← jsonFile file
  let ops ← IO.ofExcept (frozen.getObjValAs? (Array Operation) "operations")
  try
    if arm == "seed" then
      discard <| Persistence.ensureSnapshot t.db
      t.captureTurn "previous-a" historyA (ops.extract 0 2)
      t.captureTurn "previous-b" historyB (ops.extract 2 4)
      t.captureTurn "target-inventory" inventoryPrompt (ops.extract 4 ops.size)
    if arm == "seed" || arm == "recover" then t.drainCases
    t.verifyWarm
    let saved ← originals t.db ops
    if arm == "seed" || arm == "recover" then
      IO.FS.writeFile (root / "head.json") (toJson (← DB.PageMap.pin t.db).head).compress
      IO.println s!"verified {saved.size} original operations"
    else
      let original ← IO.ofExcept (frozen.getObjValAs? (Array Question) "questions")
      let questions := if arm.endsWith "-paraphrase" then
        (original.filter (·.symptom != "unspecified")).map paraphrase else original
      t.caseMeasure saved questions
  finally t.stop

end ContrastTrial

open ContrastTrial in
def main (args : List String) : IO Unit := do
  if let "cases" :: rest := args then return ← caseTrial rest
  let [dir,arm,chars] := args | throw (IO.userError "observed_contrast_trial TRIAL-DIRECTORY seed|control...|contrast... CHAR-BUDGET")
  let root := FilePath.mk dir
  let some chars := chars.toNat? | throw (IO.userError "invalid budget")
  let t : Trial := ⟨root,arm,chars⟩
  if arm == "seed" then
    if ← (root / "frozen.json").pathExists then throw (IO.userError "seed already frozen")
    IO.FS.createDirAll (root / "site")
    freeze root
  if arm == "prepare" then
    let snap ← DB.PageMap.pin t.db
    require ((← jsonFile (root / "head.json")) == toJson snap.head) "different snapshot"
    IO.println s!"prepared {← ObservedInputContrast.prepare snap} observed contrasts"
    return
  t.configure
  let frozen ← jsonFile (root / "frozen.json")
  let ops ← IO.ofExcept (frozen.getObjValAs? (Array Operation) "operations")
  let primary ← IO.ofExcept (frozen.getObjValAs? (Array String) "questions")
  let questions := if arm.endsWith "-implicit" then ((packages.take 3).map fun pkg =>
    s!"For {pkg}, our application builds on the workstation but needs more libraries for a standalone deployment. Which two recorded link lines would help explain the difference?").toArray else primary
  try
    if arm == "seed" then
      discard <| Persistence.ensureSnapshot t.db
      t.captureTurn "pkg-capture" "Record both library configurations for the installed packages." ops
      t.stop
    t.verifyWarm
    let saved ← originals t.db ops
    if arm == "seed" then
      IO.FS.writeFile (root / "head.json") (toJson (← DB.PageMap.pin t.db).head).compress
      IO.println s!"verified {saved.size} witnessed native tool outputs"
    else
      t.measure saved questions
  finally t.stop

import Eggshell.Daemon
import Eggshell.SynapseBuild
import tools.research.ArtifactHash

open Lean Eggshell

namespace Eggshell.Research.StudyAdmission

structure Artifact where
  path : String
  sha256 : String
  deriving FromJson, ToJson

def readJson (path : String) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile (.mk path)))

/-- The opened file's identity/version and its resolved path must remain stable
across hashing. Credentials are not experiment artifacts. -/
def verifyArtifact (artifact : Artifact) : IO Unit := do
  let path := System.FilePath.mk artifact.path
  unless path.isAbsolute && path.fileName != some "auth.json" do
    throw (IO.userError "invalid experiment artifact path")
  unless (← ArtifactHash.hex path) == artifact.sha256 do
    throw (IO.userError s!"sealed artifact changed: {path}")

partial def tree (root : System.FilePath) (relative : String := "") : IO (Array (String × String)) := do
  let mut result := #[]
  for entry in ← (root / relative).readDir do
    let name := if relative.isEmpty then entry.fileName else relative ++ "/" ++ entry.fileName
    let metadata ← entry.path.symlinkMetadata
    if metadata.type == .dir then result := result ++ (← tree root name)
    else
      unless metadata.type == .file && entry.fileName != "daemon.json" do
        throw (IO.userError "private preparation has a symlink or live daemon")
      result := result.push (name,← ArtifactHash.hex entry.path)
  return result.qsort (fun a b => a.1 < b.1)

end Eggshell.Research.StudyAdmission

namespace Eggshell.Research.StudyRuntime

private def check (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

private def readJson (path : System.FilePath) : IO Json := do
  IO.ofExcept (Json.parse (← IO.FS.readFile path))

private def writeJson (path : System.FilePath) (value : Json) : IO Unit := do
  check (!(← path.pathExists)) "keep the existing experiment evidence"
  IO.FS.writeFile path (value.compress ++ "\n")

/-- Only root publication files are copied. Derived directories and private
query/session state cannot enter a checkpoint through this function. -/
def files (directory : System.FilePath) : IO (Array (String × String)) := do
  let mut result := #[]
  for entry in ← directory.readDir do
    let metadata ← entry.path.symlinkMetadata
    if metadata.type == .dir then continue
    check (metadata.type == .file) "a publication file must be a regular file"
    result := result.push (entry.fileName,← ArtifactHash.hex entry.path)
  return result.qsort (fun a b => a.1 < b.1)

def inside (parent child : System.FilePath) : Bool :=
  let parent := parent.normalize.toString
  let child := child.normalize.toString
  child == parent || child.startsWith (parent ++ "/")

def checkpoint (source target : System.FilePath) : IO (Array (String × String)) := do
  check (source.isAbsolute && target.isAbsolute) "checkpoint needs absolute paths"
  Persistence.rejectSymlinkAncestors source
  Persistence.rejectSymlinkAncestors target
  check (!(inside source target)) "checkpoint must be outside its source database"
  check (!(← target.pathExists)) "keep the existing checkpoint"
  let snapshot ← DB.PageMap.pin source
  let original ← files source
  IO.FS.createDirAll target
  for (name,_) in original do
    -- APFS shares unchanged page extents. No recursive directory copy occurs.
    let copied ← IO.Process.output {cmd := "/bin/cp", args := #["-c", (source / name).toString, (target / name).toString]}
    check (copied.exitCode == 0) "publication file copy failed"
  let retained ← DB.PageMap.pin source
  let saved ← DB.PageMap.pin target
  check (snapshot.head == retained.head && snapshot.head == saved.head &&
      original == (← files source) && original == (← files target)) "publication changed during checkpoint"
  return original

def restore (source target : System.FilePath) : IO Unit := do
  check (source.isAbsolute && target.isAbsolute) "restore needs absolute paths"
  Persistence.rejectSymlinkAncestors source
  Persistence.rejectSymlinkAncestors target
  check (!(inside target source)) "restoring must not remove the protected seed"
  if ← target.pathExists then
    check ((← target.symlinkMetadata).type == .dir) "active database must be a directory"
    let _ ← DB.PageMap.pin target
    pure ()
  let pending := System.FilePath.mk (target.toString ++ ".restoring")
  let _ ← checkpoint source pending
  if ← target.pathExists then IO.FS.removeDirAll target
  IO.FS.rename pending target

private abbrev Child := IO.Process.Child {stdin := .null, stdout := .inherit, stderr := .inherit}

private def poll (child : Child) (exit : IO.Ref (Option UInt32)) : IO (Option UInt32) := do
  if let some code ← exit.get then return some code
  let code ← child.tryWait
  exit.set code
  return code

private partial def ready (child : Child) (session : String) (path : System.FilePath)
    (exit : IO.Ref (Option UInt32)) (deadline : Nat) : IO Plugin.Daemon.Endpoint := do
  check ((← poll child exit).isNone) "owned daemon exited before readiness"
  if ← path.pathExists then
    let endpoint ← IO.ofExcept (fromJson? (α := Plugin.Daemon.Endpoint) (← readJson path))
    check (endpoint.pid == child.pid.toNat && endpoint.session == session) "session belongs to another daemon"
    return endpoint
  check ((← IO.monoMsNow) < deadline) "owned daemon did not become ready"
  IO.sleep 5
  ready child session path exit deadline

private partial def stopped (child : Child) (exit : IO.Ref (Option UInt32)) (deadline : Nat) : IO UInt32 := do
  if let some code ← poll child exit then return code
  check ((← IO.monoMsNow) < deadline) "owned daemon did not exit before the cleanup deadline"
  IO.sleep 5
  stopped child exit deadline

structure Managed where
  private child : Child
  private exit : IO.Ref (Option UInt32)
  private endpoint : Plugin.Daemon.Endpoint
  private path : System.FilePath
  private expectedShutdown : String := ""

/-- A comparison arm fixes the runtime and its independently compiled
publication contract before launching it. Never infer this from its endpoint. -/
structure PublisherRuntime where
  binary : String
  sha256 : String
  generation : String
  deriving ToJson, FromJson

def startManaged (binary plugin : System.FilePath) (session : String) (path : System.FilePath)
    (environment : Array (String × Option String)) : IO Managed := do
  let _ ← IO.ofExcept (Plugin.safeSession session)
  let configured := environment.filter (·.1 == "EGGSHELL_DATA_ROOT")
  let data ← match configured.toList with
    | [] => Plugin.dataRoot
    | [(_,some value)] => pure (System.FilePath.mk value)
    | _ => throw (IO.userError "one explicit frontend data root required")
  check (path.normalize == (data/"sessions"/session/"daemon.json").normalize)
    "study frontend endpoint must belong to its session"
  check (← (plugin / "bin/eggshelld").pathExists) "missing reviewed plugin launcher"
  check (!(← path.pathExists)) "a daemon already owns this session"
  let child ← IO.Process.spawn {
    cmd := binary.toString, args := #["codex-daemon",session]
    env := environment.push ("PLUGIN_ROOT",some plugin.toString)
    stdin := .null, stdout := .inherit, stderr := .inherit, setsid := true}
  let exit ← IO.mkRef none
  try
    let endpoint ← ready child session path exit ((← IO.monoMsNow) + 10000)
    return {child,exit,endpoint,path}
  catch error =>
    if (← poll child exit).isNone then
      Plugin.Worker.killGroup child
      let _ ← child.wait
      pure ()
    throw error

/-- The study owns this child directly, before any model turn starts. It does
not infer ownership from a shared endpoint or terminate another chat's service.
Publication startup prepares no source DB, vectors or answering context. -/
def startPublisher (binary dataRoot : System.FilePath)
    (environment : Array (String × Option String)) (recoverDead : Bool := false)
    (expectedRuntime : Option PublisherRuntime := none) : IO Managed := do
  let expected ← match expectedRuntime with
    | none => Plugin.Publication.generation
    | some runtime => do
      let valid := fun text : String => text.length == 64 && text.toList.all (fun c =>
        ('0' ≤ c && c ≤ '9') || ('a' ≤ c && c ≤ 'f'))
      check (valid runtime.sha256 && valid runtime.generation &&
        (← ArtifactHash.hex binary) == runtime.sha256) "publisher runtime differs from its frozen descriptor"
      pure runtime.generation
  let dataRoot := dataRoot.normalize
  check (binary.isAbsolute && dataRoot.isAbsolute && dataRoot.toString != "/")
    "absolute isolated publisher paths required"
  check ((environment.filter (·.1 == "EGGSHELL_DATA_ROOT")) ==
    #[("EGGSHELL_DATA_ROOT",some dataRoot.toString)]) "publisher environment differs from its isolated scope"
  FileSystem.rejectSymlinkAncestors dataRoot
  let path := dataRoot / "publisher/endpoint.json"
  if recoverDead then
    Persistence.withLockWithin (dataRoot / "publisher/starting") 10000 do
      if let some metadata ← FileSystem.symlinkMetadata? path then
        check (metadata.type == .file) "stale publisher endpoint is not a regular file"
        let endpoint ← IO.ofExcept (fromJson? (α := Plugin.Daemon.Endpoint) (← readJson path))
        check (endpoint.session == "publisher" && !(← Numerical.alive endpoint.pid))
          "cannot recover an endpoint whose publisher is still alive"
        IO.FS.removeFile path
        IO.println (Json.mkObj [("recoveredDeadStudyPublisherPid",toJson endpoint.pid)]).compress
  check ((← FileSystem.symlinkMetadata? path).isNone) "a publisher already owns this study scope"
  let child ← IO.Process.spawn {
    cmd := binary.toString,args := #["codex-publication-daemon"],env := environment
    stdin := .null,stdout := .inherit,stderr := .inherit,setsid := true }
  let exit ← IO.mkRef none
  try
    let endpoint ← ready child "publisher" path exit ((← IO.monoMsNow)+10000)
    check (endpoint.compatible expected)
      "publisher implementation differs from the frozen protocol"
    let pong ← Plugin.Daemon.exchange endpoint "ping" (budget := 1000)
    check (pong == "true") "owned publisher rejected readiness"
    return {child,exit,endpoint,path,expectedShutdown := "true"}
  catch error =>
    if (← poll child exit).isNone then
      Plugin.Worker.killGroup child
      let _ ← child.wait
      pure ()
    throw error

def abort (managed : Managed) : IO Unit := do
  if (← poll managed.child managed.exit).isNone then
    Plugin.Worker.killGroup managed.child
    let code ← managed.child.wait
    managed.exit.set (some code)

def pid (managed : Managed) : Nat := managed.endpoint.pid

/-- Acknowledgement and actual owned-child exit are separate conditions. -/
def stopManaged (managed : Managed) (report : System.FilePath) : IO Unit := do
  check (!(← report.pathExists)) "keep the existing supervisor result"
  try
    let current ← IO.ofExcept (fromJson? (α := Plugin.Daemon.Endpoint) (← readJson managed.path))
    check (current.pid == managed.endpoint.pid && current.secret == managed.endpoint.secret) "owned daemon was replaced"
    let acknowledged ← Plugin.Daemon.exchange managed.endpoint "shutdown"
      (budget := if managed.expectedShutdown.isEmpty then 500 else 5000)
    check (acknowledged == managed.expectedShutdown) "owned process rejected shutdown"
    let stopStarted ← IO.monoMsNow
    let code ← stopped managed.child managed.exit (stopStarted + 15000)
    let removed := !(← managed.path.pathExists)
    let result := Json.mkObj [("phase",toJson "stopped"),("pid",toJson managed.endpoint.pid),
      ("daemonExitCode",toJson code.toNat),("endpointRemoved",toJson removed),
      ("processExited",toJson true),
      ("stopElapsedMs",toJson ((← IO.monoMsNow)-stopStarted)),("acknowledged",toJson true),
      ("service",toJson (if managed.expectedShutdown.isEmpty then "frontend" else "publication"))]
    writeJson report result
    check (code == 0 && removed) "owned daemon did not stop cleanly"
  catch error =>
    if !(← report.pathExists) then
      writeJson report (Json.mkObj [("phase",toJson "failed"),("error",toJson error.toString)])
    throw error
  finally
    abort managed

def supervise (binary plugin : System.FilePath) (session : String) (report : System.FilePath) : IO UInt32 := do
  check (!(← report.pathExists)) "keep the existing supervisor result"
  let path ← Plugin.Daemon.endpointPath session
  let managed ← startManaged binary plugin session path #[]
  try
    let stdout ← IO.getStdout
    stdout.putStr ((Json.mkObj [("phase",toJson "ready"),("pid",toJson (pid managed))]).compress ++ "\n")
    stdout.flush
    let command ← IO.ofExcept (Json.parse (← (← IO.getStdin).getLine))
    check ((command.getObjValAs? String "command").toOption == some "shutdown") "expected supervisor shutdown"
    stopManaged managed report
    return 0
  finally abort managed

def cliMain (args : List String) : IO UInt32 := do
  try
    match args with
    | ["checkpoint",source,target,report] =>
        if ← (System.FilePath.mk report).pathExists then throw (IO.userError "keep the existing checkpoint report")
        let files ← Eggshell.Research.StudyRuntime.checkpoint (.mk source) (.mk target)
        IO.FS.writeFile (.mk report) ((toJson files).compress ++ "\n")
        return 0
    | ["restore",source,target] =>
        Eggshell.Research.StudyRuntime.restore (.mk source) (.mk target)
        return 0
    | ["supervise",binary,plugin,session,report] =>
        Eggshell.Research.StudyRuntime.supervise (.mk binary) (.mk plugin) session (.mk report)
    | _ => throw (IO.userError "StudyRuntime checkpoint SOURCE TARGET REPORT | restore SOURCE TARGET | supervise BINARY PLUGIN SESSION REPORT")
  catch error =>
    IO.eprintln error.toString
    return 1

end Eggshell.Research.StudyRuntime

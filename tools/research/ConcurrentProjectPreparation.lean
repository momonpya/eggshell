import Eggshell.Install

open Lean Eggshell Eggshell.Plugin

private def require (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

private def await (label : String) (ready : IO Bool) : IO Nat := do
  let deadline := (← IO.monoMsNow) + 10000
  while !(← ready) do
    require ((← IO.monoMsNow) < deadline) s!"timed out waiting for {label}"
    IO.sleep 10
  IO.monoMsNow

private structure Project where
  name : String
  root : System.FilePath
  database : System.FilePath
  command : List String

private def project (root : System.FilePath) (name : String) : IO Project := do
  let root := root / name
  IO.FS.createDirAll root
  let database := root / "work.egg"
  let _ ← Persistence.create database
  return ⟨name, root, database, [(← IO.appPath).toString, "search-provider", "--mode",
    "lexical", "--model", root.toString]⟩

private def pending (scope : Project) (session : String) : PendingTurn := {
  sessionId := session
  turnId := "investigation"
  cwd := scope.root.toString
  prompt := s!"Record the original observation in project {scope.name}"
  profile := "work"
  semanticMatcher := some scope.command
  read := [scope.database.toString]
  write := some scope.database.toString
  handoffChars := 24000
  projection := .automatic
}

private def configure (scope : Project) (session : String) (save : Bool) : IO Unit := do
  let files ← sessionFiles session
  let turn := pending scope session
  writeJson files.state ({profile := "work"} : ThreadState)
  writeJson files.pending turn
  if save then
    queueCheckpoint files {turn with
      finalMessage := some s!"Original result from project {scope.name}"
      tools := [{
        name := "shell", useId := "reading"
        input := (Json.mkObj [("command", toJson s!"printf observation-{scope.name}")]).compress
        response := (Json.mkObj [("output", toJson s!"observed-{scope.name}")]).compress }] }

private def published (scope : Project) : IO Bool := do
  let source ← DB.PageMap.pin scope.database
  return source.head.revision > 0 && (← Persistence.Store.getNat source.get "candidates") > 0

private def prepared (scope : Project) : IO Bool := do
  let source ← DB.PageMap.pin scope.database
  return (← RetrievalResearch.Index.ready source .database) &&
    (← WindowOwners.openShared? source).isSome

private def ticketCount (scope : Project) : IO Nat := do
  let source ← DB.PageMap.pin scope.database
  let target : IndexTarget := ⟨DB.Sidecar.Owner.ofSnapshot source, scope.command, .database⟩
  let lane ← target.indexes source
  if !(← lane.pathExists) then return 0
  return (← lane.readDir).countP (·.fileName.endsWith ".json")

private def calls (scope : Project) : IO Nat := do
  let log := scope.root / "calls.jsonl"
  if !(← log.pathExists) then return 0
  return ((← IO.FS.readFile log).splitOn "\n").countP (! ·.isEmpty)

private def hold (scope : Project) : IO Unit :=
  IO.FS.writeFile (scope.root / "hold") ""

private def release (scope : Project) : IO Unit :=
  removeIfExists (scope.root / "hold")

private def provider (root : System.FilePath) : IO Unit := do
  let request ← IO.ofExcept (Json.parse (← (← IO.getStdin).getLine))
  let cache ← IO.ofExcept (request.getObjValAs? DB.Sidecar.Owner "cache")
  require (cache.directory == (root / "work.egg").toString) "index request crossed project boundaries"
  let log ← IO.FS.Handle.mk (root / "calls.jsonl") .append
  log.putStrLn request.compress
  log.flush
  while ← (root / "hold").pathExists do IO.sleep 10
  let items ← IO.ofExcept (request.getObjValAs? (List Json) "index")
  let ids ← IO.ofExcept (items.mapM (·.getObjValAs? String "id"))
  IO.println (Json.mkObj [("indexed", toJson ids)]).compress

private abbrev Child := IO.Process.Child {stdin := .null, stdout := .null, stderr := .inherit}

private def launch (executable : String) (children : IO.Ref (List (String × Child)))
    (scope : Project) (session : String) (save := true) : IO Unit := do
  configure scope session save
  let child ← IO.Process.spawn {
    cmd := executable, args := #["codex-daemon", session],
    stdin := .null, stdout := .null, stderr := .inherit, setsid := true}
  children.modify ((session,child) :: ·)

private def stop (session : String) (child : Child) : IO Unit := do
  try
    let endpoint ← Daemon.loadEndpoint session
    require (endpoint.pid == child.pid.toNat) "foreign manager endpoint"
    discard <| Daemon.exchange endpoint "shutdown" (budget := 1500)
  catch _ => Worker.killGroup child
  let task ← IO.asTask child.wait .dedicated
  if (← Worker.awaitUntil task ((← IO.monoMsNow) + 2500)).isNone then
    Worker.killGroup child
    discard <| IO.wait task
    throw (IO.userError "manager did not shut down")

private def trial (executable : String) (root : System.FilePath) (candidate : Bool) : IO Unit := do
  require (root.isAbsolute && !(← root.pathExists)) "use a new absolute fixture path"
  let some data ← IO.getEnv "EGGSHELL_DATA_ROOT" | throw (IO.userError "fixture requires a private data root")
  require ((System.FilePath.mk data).parent == root.parent && !(← (System.FilePath.mk data).pathExists))
    "fixture requires a new data root next to the fixture"
  let a ← project root "a"
  let b ← project root "b"
  let c ← project root "c"
  let children ← IO.mkRef []
  try
    hold a
    launch executable children a "writer-a"
    let startedA ← await "project A's index provider" ((0 < ·) <$> calls a)
    launch executable children a "duplicate-a" false
    if candidate then hold b
    launch executable children b "writer-b"
    let publishedB ← await "project B's durable original" (published b)
    let (startedB, startedC, publishedC) ← if candidate then do
      let entered ← await "project B's index while A is held" ((0 < ·) <$> calls b)
      launch executable children c "writer-c"
      let saved ← await "project C's durable original" (published c)
      let _ ← await "project C's pending index ticket" ((0 < ·) <$> ticketCount c)
      IO.sleep 1250
      require ((← calls a) == 1 && (← calls b) == 1 && (← calls c) == 0)
        "a duplicate or third index worker started before a permit was released"
      release b
      let enteredC ← await "project C's index after B releases its permit" ((0 < ·) <$> calls c)
      require ((← ticketCount a) == 1) "project A no longer held its original ticket"
      release a
      pure (entered, enteredC, saved)
    else do
      IO.sleep 1250
      require ((← calls a) == 1 && (← calls b) == 0 && (← ticketCount b) == 1)
        "expected the baseline's installation-wide block"
      release a
      pure (← await "baseline project B's delayed index" ((0 < ·) <$> calls b), 0, 0)
    let _ ← await "acknowledged tickets" do
      return (← ticketCount a) == 0 && (← ticketCount b) == 0 && (← ticketCount c) == 0
    let _ ← await "prepared publications" do
      return (← prepared a) && (← prepared b) && (!candidate || (← prepared c))
    let calls ← [a,b,c].mapM calls
    require (calls == if candidate then [1,1,1] else [1,1,0]) "an index ticket was processed more than once"
    IO.println (Json.mkObj [
      ("candidate", toJson candidate), ("indexCalls", toJson calls),
      ("bDurableAfterAIndexMs", toJson (publishedB - startedA)),
      ("bIndexAfterAIndexMs", toJson (startedB - startedA)),
      ("cDurableAfterAIndexMs", toJson (publishedC - startedA)),
      ("cIndexAfterAIndexMs", toJson (startedC - startedA))]).compress
  finally
    for scope in [a,b,c] do release scope
    for (session,child) in ← children.get do stop session child
    discard <| Publication.Client.control "shutdown"

def main (args : List String) : IO Unit := do
  match args with
  | ["search-provider", "--mode", "lexical", "--model", root, "--lane", "index"] =>
    provider (.mk root)
  | [arm, executable, root] =>
    require (arm == "baseline" || arm == "candidate") "use baseline or candidate"
    trial executable (.mk root) (arm == "candidate")
  | _ => throw (IO.userError "expected baseline|candidate RUNTIME FIXTURE")

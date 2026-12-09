import Eggshell.DB.PublicationService
import Eggshell.DB.PublicationClient
import Eggshell.Retrieval.Vector.Numerical

open Lean Eggshell Eggshell.Plugin.Publication

private def waitUntil (deadline : Nat) (ready : IO Bool) : IO Bool := do
  repeat
    if ← ready then return true
    if (← IO.monoMsNow) ≥ deadline then return false
    IO.sleep 5
  return false

private def checkLauncher (service : String) (checkReady : IO Unit) : IO Unit := do
  let launcher ← IO.Process.spawn {
    cmd := (← IO.appPath).toString, args := #["launch", service]
    stdin := .null, stdout := .piped, stderr := .piped }
  let output ← IO.asTask launcher.stdout.readToEnd .dedicated
  let errors ← IO.asTask launcher.stderr.readToEnd .dedicated
  let exit ← IO.asTask launcher.wait .dedicated
  try
    unless ← waitUntil ((← IO.monoMsNow)+15000) (IO.hasFinished exit) do
      throw (IO.userError s!"{service} launcher failed to exit")
    unless (← IO.ofExcept (← IO.wait exit)) == 0 do
      throw (IO.userError s!"{service} launcher failed")
    unless ← waitUntil ((← IO.monoMsNow)+1500)
        (return (← IO.hasFinished output) && (← IO.hasFinished errors)) do
      throw (IO.userError s!"{service} retained a launcher output pipe")
    let _ ← IO.ofExcept (← IO.wait output)
    let _ ← IO.ofExcept (← IO.wait errors)
    checkReady
    IO.println s!"{service}: launcher exited, stdout and stderr reached EOF, service still responds"
  finally
    unless ← IO.hasFinished exit do launcher.kill
    let _ ← IO.wait exit
    pure ()

private def publisher : IO Unit := do
  let initial ← IO.mkRef (none : Option Plugin.Daemon.Endpoint)
  try
    checkLauncher "publisher" do
      let some endpoint ← Client.endpoint? | throw (IO.userError "publisher is absent")
      Client.ready endpoint
      initial.set (some endpoint)
    let some endpoint ← initial.get | throw (IO.userError "publisher was never advertised")
    let service := ← directory
    let path := service / "endpoint.json"
    let database := service.parent.getD service / "source.egg"
    let source ← Persistence.ensureSnapshot database
    let fixture : Capsule := {
      session := "publisher-lifetime", turn := "initial", cwd := "/fixture", work := "inspect a native observation",
      tools := #[⟨"shell","read","{\"command\":\"cat sample.txt\"}","{\"output\":\"original evidence\"}",none⟩],
      finalMessage := none, checkpoint := true,
      timing := #[.interval ⟨Sha256.hex "publisher-lifetime".toUTF8,10,20,some 1000⟩] }
    let project ← Client.register endpoint database source.head.identity
    let acknowledged ← Client.submit endpoint project fixture
    unless acknowledged.complete do throw (IO.userError "initial source publication was not acknowledged")
    -- Process-table information can be unavailable without affecting the
    -- listening socket or the publisher's kernel lease.
    Plugin.writeJson path {endpoint with pid := 0}
    checkLauncher "publisher" do
      let some current ← Client.endpoint? | throw (IO.userError "live publisher lost its advertisement")
      unless current.port == endpoint.port && current.secret == endpoint.secret do
        throw (IO.userError "launcher did not reuse the existing publisher")
      Client.ready current
    IO.FS.removeFile path
    checkLauncher "publisher" do
      let some fresh ← Client.endpoint? | throw (IO.userError "publisher did not restart after losing its advertisement")
      initial.set (some fresh)
      unless fresh.secret != endpoint.secret && fresh.pid != endpoint.pid do
        throw (IO.userError "missing advertisement retained the old publisher")
      let stillResponds ← try
        let _ ← Plugin.Daemon.exchange endpoint "ping" (budget := 500)
        pure true
        catch _ => pure false
      if stillResponds then throw (IO.userError "unadvertised publisher survived its replacement")
      Client.ready fresh
      let saved ← DB.PageMap.pin database
      unless saved.head == acknowledged.head && (← Synapses.Provenance.records saved).size == 1 do
        throw (IO.userError "publisher retirement lost the acknowledged source")
      let newProject ← Client.register fresh database source.head.identity
      let replay ← Client.submit fresh newProject fixture
      unless replay.complete && replay.head == saved.head do
        throw (IO.userError "publisher recovery duplicated a native observation")
      IO.println "publisher: unadvertised owner exited and a new owner became ready"
  finally
    let endpoint ← initial.get
    if let some endpoint := endpoint then
      try
        let _ ← Plugin.Daemon.exchange endpoint "shutdown" (budget := 5000)
        pure ()
      catch _ => pure ()
    let lease ← serviceLease (← directory)
    unless ← waitUntil ((← IO.monoMsNow)+5000) (do
      if (← Client.endpoint?).isSome then return false
      unless ← FileSystem.tryReadLock lease false do return false
      FileSystem.unlockRead lease
      return true) do
      throw (IO.userError "test publisher failed to stop")

private def numericalConfig : Numerical.Config :=
  ⟨"stdio-test", "/unused-test-models", "/usr/bin/false", .encoder⟩

private def readerConfig : Numerical.Config :=
  {numericalConfig with service := .projections}

private def scopedEndpoints : IO (Nat × Nat) :=
  Numerical.withKeeper numericalConfig <| Numerical.withKeeper readerConfig do
    let encoder ← Numerical.resolve numericalConfig
    let reader ← Numerical.resolve readerConfig
    return (encoder.pid, reader.pid)

private def verifyScopes (root : System.FilePath) : IO Unit :=
  Numerical.withKeeper numericalConfig <| Numerical.withKeeper readerConfig do
    let (encoder, reader) ← scopedEndpoints
    for (dir, same) in [(root, true), (root / "another-private-root", false)] do
      let child ← IO.Process.output {
        cmd := (← IO.appPath).toString, args := #["scoped-endpoints"],
        env := #[("EGGSHELL_DATA_ROOT", some dir.toString)] }
      unless child.exitCode == 0 do throw (IO.userError child.stderr)
      let (childEncoder, childReader) ← IO.ofExcept (Json.parse child.stdout >>= fromJson? (α := Nat × Nat))
      unless encoder == childEncoder && reader != encoder && (reader == childReader) == same do
        throw (IO.userError "unexpected numerical service sharing across private roots")

private def numerical : IO Unit := do
  Numerical.withKeeper numericalConfig do
    checkLauncher "numerical" do
      let some endpoint ← Numerical.endpoint? numericalConfig |
        throw (IO.userError "numerical service is absent")
      let _ ← Plugin.Daemon.exchange endpoint "ping" (budget := 500)
      pure ()
  unless (← Numerical.endpoint? numericalConfig).isNone do
    throw (IO.userError "test numerical service failed to stop")

def main : List String → IO UInt32
  | ["scoped-endpoints"] => do IO.println (toJson (← scopedEndpoints)).compress; return 0
  | ["codex-publication-daemon"] => Service.run
  | ["codex-numerical-daemon", model, models, executable] =>
      Numerical.serve ⟨model, .mk models, .mk executable, .encoder⟩
  | ["codex-projection-daemon", model, models, executable] =>
      Numerical.serve ⟨model, .mk models, .mk executable, .projections⟩
  | ["launch", "publisher"] => do
      let _ ← Client.resolve
      return 0
  | ["launch", "numerical"] => do
      let _ ← Numerical.resolve numericalConfig
      return 0
  | [] => do
      let some root ← IO.getEnv "EGGSHELL_DATA_ROOT" |
        throw (IO.userError "set a new private test data root")
      let path : System.FilePath := .mk root
      unless path.isAbsolute && !(← path.pathExists) do
        throw (IO.userError "a new absolute test directory is required")
      publisher
      numerical
      verifyScopes path
      return 0
  | _ => throw (IO.userError "unexpected service stdio test argument")

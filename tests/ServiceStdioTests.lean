import Eggshell.PublicationService
import Eggshell.PublicationClient

open Eggshell Eggshell.Plugin.Publication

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
  try
    checkLauncher "publisher" do
      let some endpoint ← Client.endpoint? | throw (IO.userError "publisher is absent")
      Client.ready endpoint
  finally
    let endpoint ← Client.endpoint?
    let _ ← Client.control "shutdown"
    unless ← waitUntil ((← IO.monoMsNow)+5000) (do
      if (← Client.endpoint?).isSome then return false
      let some endpoint := endpoint | return true
      return !(← Numerical.alive endpoint.pid)) do
      throw (IO.userError "test publisher failed to stop")

private def numericalConfig : Numerical.Config :=
  ⟨"stdio-test", "/unused-test-models", "/usr/bin/false"⟩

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
  | ["codex-publication-daemon"] => Service.run
  | ["codex-numerical-daemon", model, models, executable] =>
      Numerical.serve ⟨model, .mk models, .mk executable⟩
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
      return 0
  | _ => throw (IO.userError "unexpected service stdio test argument")

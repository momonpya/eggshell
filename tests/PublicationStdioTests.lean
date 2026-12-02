import Eggshell.PublicationService
import Eggshell.PublicationClient

open Eggshell Eggshell.Plugin.Publication

private def waitUntil (deadline : Nat) (ready : IO Bool) : IO Bool := do
  repeat
    if ← ready then return true
    if (← IO.monoMsNow) ≥ deadline then return false
    IO.sleep 5
  return false

private def test : IO Unit := do
  let some root ← IO.getEnv "EGGSHELL_DATA_ROOT" |
    throw (IO.userError "set a new private test data root")
  let path : System.FilePath := .mk root
  unless path.isAbsolute && !(← path.pathExists) do
    throw (IO.userError "a new absolute test directory is required")
  let launcher ← IO.Process.spawn {
    cmd := (← IO.appPath).toString, args := #["launch-publisher"]
    stdin := .null, stdout := .null, stderr := .piped }
  let errors ← IO.asTask launcher.stderr.readToEnd .dedicated
  let exit ← IO.asTask launcher.wait .dedicated
  try
    unless ← waitUntil ((← IO.monoMsNow)+15000) (IO.hasFinished exit) do
      throw (IO.userError "publisher launcher failed to exit")
    unless (← IO.ofExcept (← IO.wait exit)) == 0 do
      throw (IO.userError "publisher launcher failed")
    let some endpoint ← Client.endpoint? | throw (IO.userError "publisher is absent")
    unless ← waitUntil ((← IO.monoMsNow)+1500) (IO.hasFinished errors) do
      throw (IO.userError "detached publisher retained the launcher's stderr pipe")
    let _ ← IO.ofExcept (← IO.wait errors)
    Client.ready endpoint
    IO.println "launcher exited, stderr reached EOF, publisher still responds"
  finally
    unless ← IO.hasFinished exit do launcher.kill
    let _ ← Client.control "shutdown"
    unless ← waitUntil ((← IO.monoMsNow)+5000) (return (← Client.endpoint?).isNone) do
      throw (IO.userError "test publisher failed to stop")

def main : List String → IO UInt32
  | ["codex-publication-daemon"] => Service.run
  | ["launch-publisher"] => do
      let _ ← Client.resolve
      return 0
  | [] => do
      test
      return 0
  | _ => throw (IO.userError "unexpected publisher stdio test argument")

module

public import Eggshell.Codex.Install
public import Eggshell.Retrieval.SearchProvider
public import Eggshell.Retrieval.Vector.KeyedSearchProvider
public import Eggshell.Retrieval.Vector.Numerical
public import Eggshell.Codex.Setup
public import Eggshell.DB.PublicationService
public import Eggshell.Hosts.Runtime
public import Eggshell.Hosts.Install

@[expose] public section

def usage : String :=
  "usage: eggshell install runtime\n" ++
  "       eggshell install <codex|claude|gemini|cursor|opencode|pi|agy> [--project PATH] [--prefix PATH]\n" ++
  "       eggshell uninstall <codex|claude|gemini|cursor|opencode|pi|agy> [--project PATH] [--prefix PATH]\n" ++
  "       eggshell hook <claude|gemini|cursor|opencode|pi|agy>\n" ++
  "       eggshell ack <claude|gemini|cursor|opencode|pi|agy>\n" ++
  "       eggshell control <claude|gemini|cursor|opencode|pi|agy> --session ID COMMAND...\n" ++
  "       eggshell setup [--project PATH] [--check]\n" ++
  "       egg init\n" ++
  "       egg [COMMAND]"

def dispatchHostInstall (host : String) (options : List String) (uninstall : Bool) : IO UInt32 := do
  if host == "codex" then
    if !options.isEmpty then
      IO.eprintln "eggshell: codex install/uninstall takes no flags (use EGGSHELL_PREFIX to select a prefix)"
      return 1
    Eggshell.Install.command (!uninstall)
  else
    match Eggshell.Hosts.Host.parse host with
    | .ok parsed => Eggshell.Hosts.Install.command parsed options uninstall
    | .error message =>
        IO.eprintln s!"eggshell: {message} (or codex)"
        pure 1

def dispatchHostControl (host session : String) (commands : List String) : IO UInt32 := do
  match Eggshell.Hosts.Host.parse host with
  | .ok parsed => Eggshell.Hosts.control parsed session commands
  | .error message => IO.eprintln s!"eggshell: {message}"; pure 1

/-- Shared CLI dispatcher for both `eggshell <cmd>` and `egg <cmd>`. -/
def dispatchCommon? : List String → Option (IO UInt32)
  | ["init"] => some Eggshell.Install.initCommand
  | ["install", "runtime"] => some (Eggshell.Install.runCommand Eggshell.Install.installRuntime)
  | "install" :: host :: options => some (dispatchHostInstall host options false)
  | "uninstall" :: host :: options => some (dispatchHostInstall host options true)
  | "control" :: host :: "--session" :: session :: commands => some (dispatchHostControl host session commands)
  | _ => none

def dispatchHostSubprocess (arguments : List String) (run : Eggshell.Hosts.Host → IO UInt32)
    (host : String) : IO UInt32 := do
  if (← IO.getEnv "PLUGIN_ROOT").isSome then
    let child ← IO.Process.spawn {
      cmd := (← IO.appPath).toString
      args := arguments.toArray
      env := #[("PLUGIN_ROOT", none)] }
    return ← child.wait
  match Eggshell.Hosts.Host.parse host with
  | .ok parsed => run parsed
  | .error message => IO.eprintln s!"eggshell: {message}"; pure 1

def main (arguments : List String) : IO UInt32 := do
  match arguments with
  | ["hook", host] => dispatchHostSubprocess arguments Eggshell.Hosts.hook host
  | ["ack", host] => dispatchHostSubprocess arguments Eggshell.Hosts.acknowledge host
  | "control" :: host :: "--session" :: session :: commands => dispatchHostControl host session commands
  | ["codex-publication-daemon"] => Eggshell.Plugin.Publication.Service.run
  | ["publication-host", settings] => do
      let host ← Eggshell.Plugin.readBoundedJson (α := Eggshell.Plugin.Publication.Host) (.mk settings) 262144
      Eggshell.Plugin.Publication.Service.run (some host)
  | ["publication-attach", database, grant] =>
      Eggshell.Install.runCommand (Eggshell.Plugin.Publication.Client.attach (.mk database) (.mk grant))
  | ["publication-control", kind] => Eggshell.Install.runCommand (Eggshell.Plugin.Publication.Client.control kind)
  | ["codex-numerical-daemon", model, models, python] =>
      Eggshell.Numerical.serve ⟨model, .mk models, .mk python, .encoder⟩
  | ["codex-projection-daemon", model, models, python] =>
      Eggshell.Numerical.serve ⟨model, .mk models, .mk python, .projections⟩
  | ["codex-numerical-client", model, models, python] =>
      Eggshell.Numerical.proxy ⟨model, .mk models, .mk python, .encoder⟩
  | ["codex-hook"] => Eggshell.Plugin.Daemon.hookClient
  | ["codex-hook", "fast"] => Eggshell.Plugin.Daemon.hookClient true
  | ["codex-hook-child", deadline, receipt] => do
      let some deadline := deadline.toNat? | return 1
      Eggshell.Plugin.Daemon.hookProcess deadline receipt
  | _ => Eggshell.Numerical.withDefaultKeeper (drainMs := if arguments.head? == some "codex-daemon" ||
      arguments.head? == some "daemon" || arguments.take 2 == ["egg", "warm"] then 1000 else 0) do
      match arguments with
      | ["inspect-equality", receipt] =>
          Eggshell.Install.runCommand do
            pure ((← Eggshell.SelectionAudit.inspectHook receipt).compress)
      | ["import-graph", source, destination] =>
          Eggshell.Install.runCommand do
            Eggshell.Persistence.importGraphFile (.mk source) (.mk destination)
            pure "Imported graph into the page DB."
      | ["inspect-graph", source] =>
          Eggshell.Install.runCommand do
            let graph ← Eggshell.Persistence.load (.mk source)
            IO.ofExcept (Eggshell.Persistence.encode graph)
      | "search-provider" :: options => Eggshell.SearchProvider.run options
      | "keyed-search-provider" :: options => Eggshell.KeyedSearchProvider.run options
      | "setup" :: options => Eggshell.Setup.command options
      | ["codex-daemon", "shutdown"] | ["daemon", "shutdown"] => do
          Eggshell.Plugin.Daemon.shutdown
          pure 0
      | ["codex-daemon", session] | ["daemon", session] => Eggshell.Plugin.Daemon.run session
      | ["codex-worker", role] | ["worker", role] => Eggshell.Plugin.Worker.run role
      | ["codex-rpc", kind] | ["rpc", kind] => Eggshell.Plugin.Daemon.rpcClient kind
      | "egg" :: rest =>
          match dispatchCommon? rest with
          | some action => action
          | none => Eggshell.Plugin.eggControl rest
      | _ =>
          match dispatchCommon? arguments with
          | some action => action
          | none =>
              if (← IO.appPath).fileName = some "egg" then
                Eggshell.Plugin.eggControl arguments
              else if arguments.isEmpty || arguments = ["--help"] || arguments = ["-h"] then
                IO.println usage
                pure 0
              else
                IO.eprintln usage
                pure 1

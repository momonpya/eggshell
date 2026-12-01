module

public import Sharing.Native

@[expose] public section
open Lean Eggshell Eggshell.Sharing.Native

def usage : String :=
  "eggshell_share create-exchange EXCHANGE\n" ++
  "eggshell_share init STATE PROJECT REPLICA SOURCE_AUTHORITY EXCHANGE PEERS_CSV\n" ++
  "eggshell_share add-member|remove-member STATE PEER\n" ++
  "eggshell_share sync|status|config STATE\n" ++
  "All paths are absolute. Source, exchange, and received views are native indexed databases."

def main (args : List String) : IO UInt32 := do
  try
    match args with
    | ["create-exchange", exchange] => IO.println (← createExchange (.mk exchange))
    | ["init", state, project, replica, source, exchange, peers] =>
        let exchangeId ← readExchange (.mk exchange)
        initReplica (.mk state) {project, replica, source, exchange, exchangeId}
          (peers.splitOn ",")
        IO.println "Native sharing initialized. Run config to review the Eggshell profile."
    | ["add-member", state, peer] =>
        let path := System.FilePath.mk state
        withState path fun _ => addMember path peer
    | ["remove-member", state, peer] =>
        let path := System.FilePath.mk state
        withState path fun settings => do
          if peer == settings.replica then
            throw (IO.userError "cannot remove this replica from its own membership")
          removeMember path peer
    | ["sync", state] =>
        let result ← sync (.mk state)
        IO.println (toJson result).compress
        if result.failed > 0 then return 1
    | ["status", state] => IO.println (← status (.mk state)).compress
    | ["config", state] =>
        let path := System.FilePath.mk state
        IO.print (← engineConfig path (← loadSettings path))
    | [] | ["--help"] => IO.println usage
    | _ => IO.eprintln usage; return 1
    pure 0
  catch error =>
    IO.eprintln s!"sharing: {error}"
    pure 1

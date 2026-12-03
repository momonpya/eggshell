module

public import Eggshell.PublicationWire

@[expose] public section

namespace Eggshell.Plugin.Publication.Client
open Lean DB

def endpoint? : IO (Option Daemon.Endpoint) := do
  endpointAt? (← directory)

def compatible (endpoint : Daemon.Endpoint) (expected : String) : Bool :=
  endpoint.session == "publisher" && endpoint.compatible expected

def connect (endpoint : Daemon.Endpoint) : IO Daemon.Endpoint := do
  let _ ← Daemon.exchange endpoint "ping" (budget := 500)
  return endpoint

def ready (endpoint : Daemon.Endpoint) : IO Unit := do
  unless compatible endpoint (← generation) do
    throw (IO.userError "publisher executable identity differs from this caller")
  discard <| connect endpoint

def resolve : IO Daemon.Endpoint := do
  let root ← directory
  let owner ← serviceLease root
  let expected ← generation
  let readEndpoint := do try endpointAt? root catch _ => pure none
  if let some endpoint ← readEndpoint then
    if compatible endpoint expected then
      if ← FileSystem.tryReadLock owner false then
        FileSystem.unlockRead owner
      else
        if let some connected ← try some <$> connect endpoint catch _ => pure none then return connected
  let deadline := (← IO.monoMsNow)+10000
  Persistence.withLockUntil (root / "starting") deadline do
    let mut child : Option Daemon.DetachedChild := none
    let mut retiring := none
    repeat
      unless (← IO.monoMsNow) < deadline do throw (IO.userError "publisher readiness expired")
      if ← FileSystem.tryReadLock owner false then
        try
          -- Keep the lease while removing the file so a concurrently
          -- launching server cannot publish a new endpoint under this check.
          if child.isNone then removeIfExists (root / "endpoint.json")
        finally FileSystem.unlockRead owner
        if child.isNone then
          child ← some <$> Daemon.spawnDetached (← IO.appPath).toString #["codex-publication-daemon"]
        else if let some running := child then
          if (← running.tryWait).isSome && (← readEndpoint).isNone then
            throw (IO.userError "publisher exited before advertising its endpoint")
      else if let some endpoint ← readEndpoint then
        if compatible endpoint expected then return ← connect endpoint
        unless endpoint.session == "publisher" do throw (IO.userError "foreign publisher endpoint")
        if retiring != some endpoint.secret then
          let _ ← Daemon.exchange endpoint "shutdown" (budget := 500)
          retiring := some endpoint.secret
      IO.sleep 5
    throw (IO.userError "unreachable publisher startup")

def register (endpoint : Daemon.Endpoint) (path : System.FilePath) (identity : String) : IO Project := do
  let response ← Daemon.exchange endpoint "register" (Json.mkObj [
    ("directory",toJson path.toString),("database",toJson identity)]) (budget := 5000)
  let project ← IO.ofExcept (Json.parse response >>= fromJson? (α := Project))
  unless project.database == identity && Synapses.digest project.capability do
    throw (IO.userError "publisher granted another database")
  return project

def submit (endpoint : Daemon.Endpoint) (project : Project) (capsule : Capsule) : IO NativePublication.SourceReceipt := do
  let peer := {endpoint with secret := project.capability}
  let response ← Daemon.exchange peer "publish" (Json.mkObj [
    ("database",toJson project.database),("capsule",toJson capsule)]) (budget := maxBudgetMs)
  let receipt ← IO.ofExcept (Json.parse response >>= fromJson? (α := NativePublication.SourceReceipt))
  unless receipt.accounted && receipt.head.identity == project.database do
    throw (IO.userError "publisher returned an unrelated source ACK")
  return receipt

/-- Reconstruct only the submitted view from the authenticated durable ACK.
The service does not send the whole DB or duplicate every graph Value. -/
def restore (request : NativePublication.Prepared) (receipt : NativePublication.SourceReceipt) : IO NativePublication.Published := do
  let expected := NativePublication.receipt request.items receipt.head
  unless (toJson expected).compress == (toJson receipt).compress do
    throw (IO.userError "publisher source coverage differs from the native request")
  let authority ← IO.ofExcept (Json.parse receipt.head.authority >>=
    Persistence.valueFromJson (receipt.head.authority.length+1))
  let header := {Graph.empty authority with revision := receipt.head.revision}
  let (transaction,promotion) ← IO.ofExcept (NativePublication.compilePrepared header request.target request)
  let submitted : Graph := {
    authority,revision := receipt.head.revision,values := transaction.stagedValues,unions := []
    values_wellFormed := transaction.stagedValues_wellFormed }
  return ⟨← prepareCommitted submitted promotion,receipt⟩

def preparationCommand (pending : PendingTurn) : IO (List String) := do
  return pending.semanticMatcher.getD [(← IO.appPath).toString, "search-provider", "--mode", "lexical"]

def run (pending : PendingTurn) (target : System.FilePath) (checkpoint : Bool) : IO NativePublication.Published := do
  let target ← PageMap.absolute target
  let source ← match ← PageMap.open? target with
    | some source => pure source
    | none => Persistence.withLock target (Persistence.ensureSnapshot target)
  let request ← NativePublication.prepare pending target checkpoint
  -- Register trusted local configuration before handing the durable commit to
  -- the publisher, so recovery does not depend on the writer getting its ACK.
  try
    let index ← registerIndexTarget source (← preparationCommand pending)
    rememberIndexWorkspace index (.mk pending.cwd)
  catch error => IO.eprintln s!"Eggshell could not register shared preparation: {error}"
  let endpoint ← resolve
  let project ← register endpoint target source.head.identity
  let receipt ← submit endpoint project (Capsule.ofPrepared request)
  restore request receipt

def control (kind : String) : IO String := do
  unless #["stats","shutdown"].contains kind do throw (IO.userError "unknown publication control operation")
  let some endpoint ← endpoint? | return "null"
  Daemon.exchange endpoint kind (budget := 5000)

end Eggshell.Plugin.Publication.Client

namespace Eggshell.Plugin

def promote (pending : PendingTurn) (target : System.FilePath) : IO NativePublication.Published :=
  Publication.Client.run pending target false

def promoteObservations (pending : PendingTurn) (target : System.FilePath) : IO NativePublication.Published :=
  Publication.Client.run pending target true

end Eggshell.Plugin

module

public import Eggshell.DB.PublicationWire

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

def submit (endpoint : Daemon.Endpoint) (project : Project) (capsule : Capsule)
    (transfer : Transfer := .direct) : IO NativePublication.SourceReceipt := do
  let peer := {endpoint with secret := project.capability}
  let response ← Daemon.exchange peer transfer.kind (transfer.payload project.database capsule) (budget := maxBudgetMs)
  let receipt ← IO.ofExcept (Json.parse response >>= fromJson? (α := NativePublication.SourceReceipt))
  unless receipt.accounted && receipt.head.identity == project.database do
    throw (IO.userError "publisher returned an unrelated source ACK")
  return receipt

def routePath (target : System.FilePath) : IO System.FilePath := do
  let name := Sha256.hex target.toString.toUTF8
  return (← Paths.dataRoot) / "publication-routes" / (name ++ ".json")

def route? (target : System.FilePath) (database : String) : IO (Option Route) := do
  let path ← routePath target
  unless (← FileSystem.regularMetadata? path).isSome do return none
  let route ← readBoundedJson (α := Route) path 4096
  unless route.matches database do throw (IO.userError "publication route names a different database or invalid grant")
  return some route

def attach (database grant : System.FilePath) : IO String := do
  let source ← PageMap.pin database
  let route ← readBoundedJson (α := Route) grant 4096
  unless route.matches source.head.identity do
    throw (IO.userError "publication grant does not match this database")
  let path ← routePath source.directory
  FileSystem.rejectSymlinkAncestors path
  writeJson path route
  return "Attached the project's publication route."

def receiveJson (client : Std.Async.TCP.Socket.Client) (deadline : Nat) : IO Json := do
  let bytes ← Daemon.receiveFrameBefore client deadline
  let some text := String.fromUTF8? bytes | throw (IO.userError "publisher response is not UTF-8")
  IO.ofExcept (Json.parse text)

def openRoute (route : Route) (deadline : Nat) :
    IO (Std.Async.TCP.Socket.Client × String × String) := do
  let client ← Daemon.connect {port := route.port, secret := "", generation := ""}
  let nonce := Blake3.hex (← IO.getRandomBytes 32)
  let hello := Json.mkObj [("database",toJson route.project.database),("nonce",toJson nonce)]
  Daemon.sendFrame client (Daemon.request "" "project-channel" hello).compress.toUTF8
  let reply ← receiveJson client deadline
  let challenge ← IO.ofExcept (fromJson? (α := Challenge) reply)
  unless Synapses.digest challenge.nonce &&
      checkProof (projectProof route.project "server" nonce challenge.nonce "") challenge.proof do
    throw (IO.userError "shared publisher did not authenticate the project")
  return (client,nonce,challenge.nonce)

def submitRoute (route : Route) (capsule : Capsule)
    (transfer : Transfer := .direct) : IO NativePublication.SourceReceipt := do
  let deadline := (← IO.monoMsNow) + maxBudgetMs
  let (client,nonce,peer) ← openRoute route deadline
  let payload := transfer.payload route.project.database capsule
  let proof := projectProof route.project "request" nonce peer payload.compress
  Daemon.sendFrame client (Daemon.request proof transfer.kind payload).compress.toUTF8
  let reply ← receiveJson client deadline
  let output ← IO.ofExcept (reply.getObjValAs? String "output")
  let proof ← IO.ofExcept (reply.getObjValAs? String "proof")
  unless checkProof (projectProof route.project "reply" nonce peer output) proof do
    throw (IO.userError "shared publisher reply failed authentication")
  let response ← IO.ofExcept (Json.parse output)
  unless response.getObjValD "ok" == toJson true do
    throw (IO.userError ((response.getObjValAs? String "error").toOption.getD "shared publisher rejected the save"))
  let raw ← IO.ofExcept (response.getObjValAs? String "output")
  let receipt ← IO.ofExcept (Json.parse raw >>= fromJson? (α := NativePublication.SourceReceipt))
  unless receipt.accounted && receipt.head.identity == route.project.database do
    throw (IO.userError "shared publisher returned an unrelated source ACK")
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

/-- Retrying after a lost reply reuses the same content-bound ACK. The
completion contains exactly the original ordered metadata and response hashes.
Each original and each completion must independently fit the transport. -/
def publishBounded (request : NativePublication.Prepared) (database : String)
    (send : Capsule → Transfer → IO NativePublication.SourceReceipt) :
    IO NativePublication.Published := do
  let capsule := Capsule.ofPrepared request
  let limit := min Daemon.maxFrameBytes NativePublication.maxBatchBytes - 4096
  let overhead := (toJson {capsule with tools := #[], timing := #[]}).compress.utf8ByteSize
  let sizes := (capsule.tools.zip capsule.timing).map fun (tool,timing) =>
    (toJson tool).compress.utf8ByteSize + (toJson timing).compress.utf8ByteSize + 2
  if overhead + sizes.foldl (· + ·) 0 ≤ limit then
    return ← restore request (← send capsule .direct)
  unless !capsule.tools.isEmpty && !capsule.checkpoint do
    throw (IO.userError "one observation exceeds the publication bound")
  let references := capsule.references
  let mut parts := #[]
  let mut first := 0
  let mut used := overhead
  for i in [:sizes.size] do
    let size := sizes[i]!
    unless overhead+size ≤ limit do throw (IO.userError "one observation exceeds the publication bound")
    if used+size > limit then
      parts := parts.push (capsule.range first i)
      first := i
      used := overhead
    used := used+size
  parts := parts.push (capsule.range first sizes.size)
  let acks := parts.map fun part => (Transfer.fragment.key database part, part.tools.size)
  let completion := Transfer.completion acks
  unless (completion.payload database references).compress.utf8ByteSize ≤ limit do
    throw (IO.userError "turn metadata exceeds the publication bound")
  for part in parts do
    let receipt ← send part .fragment
    let prepared ← IO.ofExcept (part.prepare request.target database)
    unless receipt.head.identity == database &&
        toJson (NativePublication.receipt prepared.items receipt.head) == toJson receipt do
      throw (IO.userError "unrelated original fragment acknowledgement")
  restore request (← send references completion)

def run (pending : PendingTurn) (target : System.FilePath) (checkpoint : Bool) : IO NativePublication.Published := do
  let target ← PageMap.absolute target
  let source ← match ← PageMap.open? target with
    | some source => pure source
    | none => Persistence.withLock target (Persistence.ensureSnapshot target)
  let request ← NativePublication.prepare pending target checkpoint
  if let some route ← route? source.directory source.head.identity then
    return ← publishBounded request source.head.identity (fun c mode => submitRoute route c mode)
  -- Register trusted local configuration before handing the durable commit to
  -- the publisher, so recovery does not depend on the writer getting its ACK.
  try
    let index ← registerIndexTarget source (← preparationCommand pending)
    rememberIndexWorkspace index (.mk pending.cwd)
  catch error => IO.eprintln s!"Eggshell could not register shared preparation: {error}"
  let endpoint ← resolve
  let project ← register endpoint target source.head.identity
  publishBounded request source.head.identity (fun c mode => submit endpoint project c mode)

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

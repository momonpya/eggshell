module

public import Eggshell.Codex.DaemonWire
public import Eggshell.Retrieval.Vector.MiniLM
public import Eggshell.Retrieval.Vector.BlockScore
public import Eggshell.Util.Sha256
public import Std.Sync.Mutex

@[expose] public section

namespace Eggshell.Numerical
open Lean Std Async TCP Plugin.Daemon

structure Config where
  model : String
  models : System.FilePath
  python : System.FilePath

def Config.key (config : Config) : String :=
  Sha256.hex ((toJson (config.model,config.models.normalize.toString,config.python.normalize.toString,
    MiniLM.embeddingSource,BlockScore.implementation,include_str "Numerical.lean",include_str "../../Codex/DaemonWire.lean")).compress.toUTF8)

def directory (config : Config) : IO System.FilePath := do
  let root := (← Paths.installRoot) / "share" / "eggshell" / "numerical"
  FileSystem.rejectSymlinkAncestors root
  FileSystem.privateDirectory root
  let path := root / config.key
  FileSystem.rejectSymlinkAncestors path
  FileSystem.privateDirectory path
  return path

def lockFile (path : System.FilePath) : IO FileSystem.ReadHandle := do
  FileSystem.immutableExistingBytes path ByteArray.empty
  FileSystem.openRead path.toString

def claim (handle : FileSystem.ReadHandle) (exclusive : Bool) (deadline : Nat) : IO Unit := do
  repeat
    unless (← IO.monoMsNow) < deadline do throw (IO.userError "numerical ownership deadline expired")
    if ← FileSystem.tryReadLock handle exclusive then return
    IO.sleep 5

structure Keeper where
  config : Config
  handle : FileSystem.ReadHandle

def keep (config : Config) : IO Keeper := do
  let handle ← lockFile ((← directory config) / "owners.guard")
  claim handle false ((← IO.monoMsNow)+10000)
  return ⟨config,handle⟩

abbrev Kernel := IO.Process.Child {stdin := .piped,stdout := .piped,stderr := .inherit}

initialize ownedServices : IO.Ref (Array DetachedChild) ← IO.mkRef #[]

/-- A process that has exited may remain visible until its parent reaps it.
Such a process cannot own a live service or model. -/
def processStateLive (state : String) : Bool :=
  match state.toList with
  | [] => false
  | 'Z' :: _ => false
  | 'X' :: _ => false
  | _ => true

theorem defunct_process_is_not_live (suffix : String) :
    processStateLive ("Z" ++ suffix) = false := by
  simp [processStateLive, String.toList_append]

def alive (pid : Nat) : IO Bool := do
  for child in ← ownedServices.get do
    if child.pid.toNat == pid then
      if (← child.tryWait).isSome then
        ownedServices.modify (·.filter (·.pid.toNat != pid))
        return false
  let status ← IO.Process.output {cmd := "/bin/ps",args := #["-o","stat=","-p",toString pid],stdin := .null}
  return status.exitCode == 0 && processStateLive status.stdout.trimAscii.copy

def endpoint? (config : Config) : IO (Option Endpoint) := do
  Plugin.readJson? ((← directory config) / "endpoint.json") endpointJsonDefaults

/-- Only the serving process holds this descriptor exclusively, from before it
publishes its endpoint until after it joins its children. The kernel releases
it on process exit, even when process-table inspection is unavailable. -/
def serving (lifetime : FileSystem.ReadHandle) : IO Bool := do
  if ← FileSystem.tryReadLock lifetime false then
    FileSystem.unlockRead lifetime
    return false
  return true

def reapService (pid : Nat) : IO Unit := do
  let child ← ownedServices.modifyGet fun services =>
    (services.find? (·.pid.toNat == pid),services.filter (·.pid.toNat != pid))
  if let some child := child then
    let _ ← child.wait

def resolve (config : Config) : IO Endpoint := do
  let root ← directory config
  let starting ← lockFile (root / "starting.guard")
  claim starting true ((← IO.monoMsNow)+10000)
  try
    let generation := config.key
    if let some endpoint ← endpoint? config then
      if ← serving (← lockFile (root / "service.guard")) then
        unless endpoint.session == config.key && endpoint.compatible generation do
          throw (IO.userError "numerical endpoint belongs to another executable or model")
        let _ ← exchange endpoint "ping" (budget := 500)
        return endpoint
      reapService endpoint.pid
      IO.FS.removeFile (root / "endpoint.json")
    let child ← spawnDetached (← IO.appPath).toString
      #["codex-numerical-daemon",config.model,config.models.toString,config.python.toString]
    ownedServices.modify (·.push child)
    let deadline := (← IO.monoMsNow)+10000
    repeat
      unless (← child.tryWait).isNone do throw (IO.userError "numerical daemon exited during startup")
      if let some endpoint ← endpoint? config then
        unless endpoint.pid == child.pid.toNat && endpoint.session == config.key && endpoint.compatible generation do
          throw (IO.userError "numerical startup returned another owner")
        let _ ← exchange endpoint "ping" (budget := 500)
        return endpoint
      unless (← IO.monoMsNow) < deadline do throw (IO.userError "numerical daemon startup expired")
      IO.sleep 5
  finally FileSystem.unlockRead starting

/-- The last live caller prevents new owners from entering until the model
and service really exit. Another chat's live claim is never cancelled. -/
def release (keeper : Keeper) (drainMs : Nat := 0) : IO Unit := do
  FileSystem.unlockRead keeper.handle
  let deadline := (← IO.monoMsNow)+drainMs
  repeat
    if ← FileSystem.tryReadLock keeper.handle true then break
    if (← IO.monoMsNow) ≥ deadline then return
    IO.sleep 5
  try
    if let some endpoint ← endpoint? keeper.config then
      let lifetime ← lockFile ((← directory keeper.config) / "service.guard")
      if ← serving lifetime then
        let generation := keeper.config.key
        unless endpoint.session == keeper.config.key && endpoint.compatible generation do
          throw (IO.userError "cannot stop a foreign numerical owner")
        try
          let _ ← exchange endpoint "shutdown" (budget := 500)
        catch error =>
          if (← endpoint? keeper.config).isSome && (← serving lifetime) then throw error
        let deadline := (← IO.monoMsNow)+10000
        while ← serving lifetime do
          unless (← IO.monoMsNow) < deadline do throw (IO.userError "numerical model did not exit after shutdown")
          IO.sleep 5
      reapService endpoint.pid
  finally FileSystem.unlockRead keeper.handle

def withKeeper (config : Config) (action : IO α) : IO α := do
  let keeper ← keep config
  try action finally release keeper

def defaultConfig? : IO (Option Config) := do
  let layout := MiniLM.layout (← Paths.installRoot)
  return (← MiniLM.runtimePython? layout).map fun python => ⟨MiniLM.model,layout.models,python⟩

def withDefaultKeeper (action : IO α) (drainMs : Nat := 0) : IO α := do
  let some config ← defaultConfig? | action
  let keeper ← keep config
  try action finally release keeper drainMs

def spawnKernel (config : Config) (lease : System.FilePath) : IO Kernel := do
  let _ ← lockFile lease
  IO.Process.spawn {
    cmd := config.python.toString
    args := #["-c",MiniLM.embeddingSource,config.model,config.models.toString,"4",lease.toString,"shared"]
    stdin := .piped,stdout := .piped,stderr := .inherit}

def stopKernel (child : Kernel) : IO Unit := do
  child.kill
  let _ ← child.wait
  pure ()

def awaitLine (child : Kernel) (deadline : Nat) (cancelled : IO Bool := pure false) : IO String := do
  let reading ← IO.asTask child.stdout.getLine .dedicated
  repeat
    if ← cancelled then
      child.kill
      throw (IO.userError "numerical kernel request cancelled during shutdown")
    if ← IO.hasFinished reading then
      let result ← IO.ofExcept ((← IO.wait reading).mapError IO.Error.toString)
      unless !result.isEmpty do throw (IO.userError "numerical kernel closed its response")
      return result
    unless (← IO.monoMsNow) < deadline do
      child.kill
      throw (IO.userError "numerical kernel response expired")
    IO.sleep 5

/-- A disconnected request waiting for the numerical gate cannot start work.
No mutex action is queued for later execution after this check returns. -/
def peerWaiting (client : Socket.Client) : IO Bool :=
  (do
    let timer ← Selector.sleep (.ofNat 5)
    Selectable.one #[.case (client.recvSelector 1) (fun _ => pure false),
      .case timer (fun _ => pure true)]).block

structure EncodingQueue where
  questions : Nat := 0
  warm : Nat := 0
  consecutiveQuestions : Nat := 0

def encodingBatchWindows : Nat := 32

def EncodingQueue.admits (queue : EncodingQueue) (background : Bool) : Bool :=
  if background then queue.questions == 0 || queue.consecutiveQuestions ≥ 8
  else queue.warm == 0 || queue.consecutiveQuestions < 8

structure Backend where
  encodeGate : Std.Mutex EncodingQueue
  encodePipe : Std.Mutex Unit
  scorePipe : Std.Mutex Unit
  child : IO.Ref (Option Kernel)
  rawChild : IO.Ref (Option Kernel)
  rawStarts : IO.Ref Nat
  projections : ProjectionCache.Cache
  pages : IO.Ref DB.PageMap.PageCache
  starts : IO.Ref Nat
  stopping : IO.Ref Bool

/-- Preserve partially received bytes while polling the service lifetime.
An unfinished client frame cannot keep shutdown waiting for its request budget. -/
partial def receiveLive (backend : Backend) (client : Socket.Client)
    (remaining deadline : Nat) (received : ByteArray := ByteArray.empty) : IO ByteArray := do
  if remaining == 0 then return received
  let now ← IO.monoMsNow
  unless !(← backend.stopping.get) && now < deadline do
    throw (IO.userError "numerical frame is no longer live")
  let chunk : Option (Option ByteArray) ← (do
    let timer ← Selector.sleep (.ofNat (min 5 (deadline-now)))
    Selectable.one #[
      .case (client.recvSelector remaining.toUInt64) (fun bytes => pure (some bytes)),
      .case timer (fun _ => pure none)]).block
  match chunk with
  | none => receiveLive backend client remaining deadline received
  | some none => throw (IO.userError "numerical client closed an incomplete frame")
  | some (some bytes) =>
      unless !bytes.isEmpty do throw (IO.userError "numerical client returned an empty frame")
      receiveLive backend client (remaining-bytes.size) deadline (received.append bytes)

def Backend.encode (backend : Backend) (config : Config) (client : Socket.Client)
    (body : String) (deadline : Nat) (background : Bool) : IO String := do
  unless body.toUTF8.size ≤ maxFrameBytes/2 do throw (IO.userError "numerical text request exceeds its bound")
  let request ← IO.ofExcept (Json.parse body)
  let texts ← IO.ofExcept (request.getObjValAs? (Array String) "texts")
  if background then
    unless texts.size ≤ encodingBatchWindows && texts.all (fun value => value.length ≤ 512) do
      throw (IO.userError "background embedding exceeds the window allowance")
  backend.encodeGate.atomically do
    modify fun queue => if background then {queue with warm := queue.warm+1}
      else {queue with questions := queue.questions+1}
  try
    repeat
      unless !(← backend.stopping.get) && (← IO.monoMsNow) < deadline do
        throw (IO.userError "numerical request is no longer live")
      let result ← backend.encodePipe.tryAtomically do
        let now ← IO.monoMsNow
        unless !(← backend.stopping.get) && now < deadline do
          throw (IO.userError "numerical gate admission expired")
        let admitted ← backend.encodeGate.atomically do
          let queue ← get
          unless queue.admits background do return false
          set {queue with consecutiveQuestions :=
            if background then 0 else min 8 (queue.consecutiveQuestions+1)}
          return true
        unless admitted do return none
        let child ← match ← backend.child.get with
          | some child => pure child
          | none => do
              let child ← spawnKernel config ((← directory config) / "model.guard")
              backend.child.set (some child)
              backend.starts.modify (·+1)
              pure child
        try
          child.stdin.putStr body
          child.stdin.flush
          let cutoff := if background then min deadline (now+4000) else deadline
          some <$> awaitLine child cutoff backend.stopping.get
        catch error =>
          backend.child.set none
          if (← child.tryWait).isNone then stopKernel child
          throw error
      if let some (some reply) := result then return reply
      unless ← peerWaiting client do throw (IO.userError "numerical requester disconnected before admission")
  finally
    backend.encodeGate.atomically do
      modify fun queue => if background then {queue with warm := queue.warm-1}
        else {queue with questions := queue.questions-1}

def stopRaw (child : Kernel) : IO Unit := do
  if (← child.tryWait).isNone then stopKernel child

def exchangeRaw (child : Kernel) (frame : BlockScore.Frame) (deadline : Nat)
    (cancelled : IO Bool) : IO String := do
  -- Deadline/cancellation cover pipe writes as well as response reads.
  let running ← IO.asTask (do
    child.stdin.putStrLn frame.header.compress
    child.stdin.write frame.raw
    child.stdin.flush
    child.stdout.getLine) .dedicated
  repeat
    if (← cancelled) || (← IO.monoMsNow) ≥ deadline then
      stopRaw child
      let _ ← IO.wait running
      throw (IO.userError "raw numerical frame expired or was cancelled")
    if ← IO.hasFinished running then
      let result ← IO.ofExcept ((← IO.wait running).mapError IO.Error.toString)
      unless !result.isEmpty do throw (IO.userError "raw numerical kernel closed its response")
      return result
    IO.sleep 5

def Backend.scoreBlocks (backend : Backend) (config : Config) (client : Socket.Client)
    (body : String) (deadline : Nat) : IO String := do
  repeat
    unless !(← backend.stopping.get) && (← IO.monoMsNow) < deadline do
      throw (IO.userError "block-score request is no longer live")
    let result ← backend.scorePipe.tryAtomically do
      unless !(← backend.stopping.get) && (← IO.monoMsNow) < deadline do
        throw (IO.userError "block-score gate admission expired")
      try
        let frame ← BlockScore.prepare config.model backend.projections backend.pages body deadline backend.stopping.get
        let child ← match ← backend.rawChild.get with
          | some child => pure child
          | none => do
              let child ← IO.Process.spawn {
                cmd := config.python.toString
                args := #["-c",BlockScore.kernelSource]
                stdin := .piped, stdout := .piped, stderr := .inherit}
              backend.rawChild.set (some child)
              backend.rawStarts.modify (·+1)
              pure child
        let result ← IO.ofExcept (Json.parse (← exchangeRaw child frame deadline backend.stopping.get))
        if let .ok error := result.getObjValAs? String "error" then throw (IO.userError error)
        let fields := [("coverage",toJson frame.coverage),("sourceReadMs",toJson frame.sourceReadMs),
          ("projectionHits",toJson frame.projectionHits),("projectionMisses",toJson frame.projectionMisses),
          ("retainedBytes",toJson frame.retainedBytes)]
        let result := fields.foldl (fun value (name,field) => value.setObjVal! name field) result
        return result.compress++"\n"
      catch error =>
        -- Failed storage validation is request-local; it cannot grant authority.
        -- An exited or cancelled numerical child is reaped before another request.
        if let some child ← backend.rawChild.get then
          stopRaw child
          backend.rawChild.set none
        throw error
    if let some result := result then return result
    unless ← peerWaiting client do throw (IO.userError "block-score requester disconnected before admission")

def serveClient (backend : Backend) (config : Config) (secret : String) (client : Socket.Client) : IO Unit := do
  let deadline := (← IO.monoMsNow)+24000
  let reply ← try
    let header ← receiveLive backend client 4 deadline
    let length := decodeLength header
    unless length ≤ maxFrameBytes do throw (IO.userError "numerical frame exceeds the transport bound")
    let bytes ← receiveLive backend client length deadline
    let some text := String.fromUTF8? bytes | throw (IO.userError "invalid numerical frame encoding")
    let request ← IO.ofExcept (Json.parse text)
    unless (request.getObjValAs? String "secret").toOption == some secret do
      throw (IO.userError "unauthorized numerical request")
    let kind ← IO.ofExcept (request.getObjValAs? String "kind")
    let output ← match kind with
      | "ping" => pure ""
      | "stats" => pure ((Json.mkObj [("modelStarts",toJson (← backend.starts.get)),
          ("modelPid",toJson ((← backend.child.get).map (·.pid.toNat))),
          ("rawStarts",toJson (← backend.rawStarts.get)),("rawPid",toJson ((← backend.rawChild.get).map (·.pid.toNat))),
          ("projectionCacheBytes",toJson (← backend.projections.state.get).bytes),
          ("projectionCacheRows",toJson (← backend.projections.state.get).entries.size)]).compress)
      | "shutdown" => backend.stopping.set true; pure ""
      | "blocks" =>
          backend.scoreBlocks config client (← IO.ofExcept (request.getObjValAs? String "payload")) deadline
      | "encode" | "warm" =>
          backend.encode config client (← IO.ofExcept (request.getObjValAs? String "payload")) deadline (kind == "warm")
      | _ => throw (IO.userError "unsupported numerical operation")
    pure (response (.ok output))
  catch error => pure (response (.error error.toString))
  sendFrame client reply.compress.toUTF8

def serveOwned (config : Config) : IO UInt32 := do
  let root ← directory config
  let owners ← lockFile (root / "owners.guard")
  let server ← Socket.Server.mk
  server.bind (loopback 0)
  server.listen 32
  server.noDelay
  let address ← server.getSockName
  let endpoint : Endpoint := {
    session := config.key,pid := (← IO.Process.getPID).toNat,port := address.port.toNat
    secret := Blake3.hex (← IO.getRandomBytes 32),generation := config.key}
  let backend : Backend := {
    encodeGate := ← Std.Mutex.new {}, encodePipe := ← Std.Mutex.new (), scorePipe := ← Std.Mutex.new ()
    child := ← IO.mkRef none, rawChild := ← IO.mkRef none, rawStarts := ← IO.mkRef 0
    projections := ← ProjectionCache.Cache.make, pages := ← IO.mkRef {}
    starts := ← IO.mkRef 0, stopping := ← IO.mkRef false }
  FileSystem.atomicExistingBytes (root / "endpoint.json") (toJson endpoint).compress.toUTF8
  FileSystem.privateFile (root / "endpoint.json")
  -- `finally` captures the pre-try value of a mutable local. Keep ownership
  -- in references so cleanup waits for the handlers accepted by the loop.
  let clients ← IO.mkRef ([] : List (Task (Except IO.Error Unit)))
  let exclusive ← IO.mkRef false
  try
    while !(← backend.stopping.get) do
      if ← FileSystem.tryReadLock owners true then
        exclusive.set true
        backend.stopping.set true
        break
      if (← clients.get).length < 32 then
        if let some client ← server.tryAccept then
          let task ← IO.asTask (serveClient backend config endpoint.secret client) .dedicated
          clients.modify (task :: ·)
      let mut running := []
      for task in ← clients.get do
        if ← IO.hasFinished task then let _ ← IO.wait task; pure ()
        else running := task :: running
      clients.set running
      IO.sleep 1
    return 0
  finally
    backend.stopping.set true
    backend.encodePipe.atomically do
      if let some child ← backend.child.get then stopKernel child
    backend.scorePipe.atomically do
      if let some child ← backend.rawChild.get then stopRaw child
    for task in ← clients.get do let _ ← IO.wait task; pure ()
    if let some current ← endpoint? config then
      if current.pid == endpoint.pid && current.secret == endpoint.secret then IO.FS.removeFile (root / "endpoint.json")
    if ← exclusive.get then FileSystem.unlockRead owners

def serve (config : Config) : IO UInt32 := do
  let lifetime ← lockFile ((← directory config) / "service.guard")
  unless ← FileSystem.tryReadLock lifetime true do
    throw (IO.userError "numerical service already owns this model")
  try serveOwned config finally FileSystem.unlockRead lifetime

/-- A provider handles one request at a time and owns one numerical session.
The large unindexed scoring request stays on its local pipe. -/
structure Client where
  keeper : Keeper
  shared : IO.Ref (Option Endpoint)
  scores : IO.Ref (Option Kernel)

def Client.open (config : Config) : IO Client := do
  let shared ← IO.mkRef none
  let scores ← IO.mkRef none
  return ⟨← keep config, shared, scores⟩

def Client.close (client : Client) : IO Unit := do
  try
    if let some child ← client.scores.get then stopKernel child
  finally release client.keeper

inductive Operation where
  | encode | warm | blocks | score
  deriving DecidableEq

def Operation.marker : Operation → UInt8
  | .encode => 69 | .warm => 87 | .blocks => 66 | .score => 83

def Operation.ofMarker? : UInt8 → Option Operation
  | 69 => some .encode | 87 => some .warm | 66 => some .blocks | 83 => some .score | _ => none

theorem Operation.marker_roundtrip (op : Operation) : ofMarker? op.marker = some op := by
  cases op <;> rfl

def Client.request (client : Client) (op : Operation) (line : String) : IO String := do
  let config := client.keeper.config
  match op with
  | .encode | .warm | .blocks =>
    let endpoint ← match ← client.shared.get with
      | some endpoint => pure endpoint
      | none => do
        let endpoint ← resolve config
        client.shared.set (some endpoint)
        pure endpoint
    let kind := if op == .encode then "encode" else if op == .warm then "warm" else "blocks"
    try exchange endpoint kind (toJson line)
    catch error =>
      client.shared.set none
      throw error
  | .score =>
    let child ← match ← client.scores.get with
      | some child => pure child
      | none => do
        let child ← spawnKernel config ((← directory config) / "score-unused.guard")
        client.scores.set (some child)
        pure child
    child.stdin.putStr line
    child.stdin.flush
    awaitLine child ((← IO.monoMsNow)+24000)

def proxy (config : Config) : IO UInt32 := do
  let client ← Client.open config
  try
    let input ← IO.getStdin
    let output ← IO.getStdout
    repeat
      let marker ← input.read 1
      if marker.isEmpty then break
      let body ← input.getLine
      if marker[0]! == 67 then break
      let reply ← try
        let some op := Operation.ofMarker? marker[0]! |
          throw (IO.userError "invalid numerical pipe operation")
        client.request op body
      catch error => pure ((Json.mkObj [("error",toJson error.toString)]).compress ++ "\n")
      output.putStr reply
      output.flush
    return 0
  finally client.close

end Eggshell.Numerical

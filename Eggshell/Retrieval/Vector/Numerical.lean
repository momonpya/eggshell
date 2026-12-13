module

public import Eggshell.Codex.DaemonWire
public import Eggshell.Retrieval.Vector.MiniLM
public import Eggshell.Retrieval.Vector.BlockScore
public import Eggshell.Util.Sha256
public import Eggshell.Util.RequestDeadline
public import Eggshell.Util.OwnedProcess
public import Std.Sync.CancellationToken
public import Std.Sync.Mutex

@[expose] public section

namespace Eggshell.Numerical
open Lean Std Async TCP Plugin.Daemon

inductive Service where
  | encoder | projections
  deriving DecidableEq

def Service.command : Service → String
  | .encoder => "codex-numerical-daemon"
  | .projections => "codex-projection-daemon"

structure Config where
  model : String
  models : System.FilePath
  python : System.FilePath
  service : Service := .encoder

def Config.key (config : Config) : String :=
  Sha256.hex ((toJson (config.model,config.models.normalize.toString,config.python.normalize.toString,
    config.service.command,MiniLM.localEncoder,BlockScore.implementation,include_str "Numerical.lean",include_str "../../Codex/DaemonWire.lean")).compress.toUTF8)

def directory (config : Config) : IO System.FilePath := do
  -- Encoding depends on the installed model. Resolving an indexed vector also
  -- depends on the caller's private sidecar. Its owner must inherit that root.
  let root ← match config.service with
    | .encoder => pure ((← Paths.installRoot) / "share" / "eggshell" / "numerical")
    | .projections => pure ((← Paths.dataRoot) / "projection-service")
  FileSystem.rejectSymlinkAncestors root
  FileSystem.privateDirectory root
  let path := root / config.key
  FileSystem.rejectSymlinkAncestors path
  FileSystem.privateDirectory path
  return path

def lockFile (path : System.FilePath) : IO FileSystem.ReadHandle := do
  FileSystem.openEmptyLock path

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
  claim handle false (← RequestDeadline.after 10000)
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

def resolve (config : Config) (endMs : Option Nat := none) : IO Endpoint := do
  let root ← directory config
  let starting ← lockFile (root / "starting.guard")
  let deadline := RequestDeadline.limit endMs (← IO.monoMsNow) 10000
  claim starting true deadline
  try
    let generation := config.key
    if let some endpoint ← endpoint? config then
      if ← serving (← lockFile (root / "service.guard")) then
        unless endpoint.session == config.key && endpoint.compatible generation do
          throw (IO.userError "numerical endpoint belongs to another executable or model")
        let _ ← exchangeBefore endpoint "ping" .null (min deadline ((← IO.monoMsNow)+500))
        return endpoint
      reapService endpoint.pid
      IO.FS.removeFile (root / "endpoint.json")
    let child ← spawnDetached (← IO.appPath).toString
      #[config.service.command,config.model,config.models.toString,config.python.toString]
    ownedServices.modify (·.push child)
    repeat
      if (← child.tryWait).isSome then
        ownedServices.modify (·.filter (·.pid != child.pid))
        throw (IO.userError "numerical daemon exited during startup")
      if let some endpoint ← endpoint? config then
        unless endpoint.pid == child.pid.toNat && endpoint.session == config.key && endpoint.compatible generation do
          throw (IO.userError "numerical startup returned another owner")
        let _ ← exchangeBefore endpoint "ping" .null (min deadline ((← IO.monoMsNow)+500))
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
  return (← MiniLM.runtimePython? layout).map fun python => ⟨MiniLM.model,layout.models,python,.encoder⟩

def withDefaultKeeper (action : IO α) (drainMs : Nat := 0) : IO α := do
  let some config ← defaultConfig? | action
  let keeper ← keep config
  try
    let reader ← keep {config with service := .projections}
    try action finally release reader drainMs
  finally release keeper drainMs

def spawnKernel (config : Config) (lease : System.FilePath) : IO Kernel := do
  let _ ← lockFile lease
  IO.Process.spawn {
    cmd := config.python.toString
    env := MiniLM.offlineEnvironment
    args := #["-c",MiniLM.localEncoder,config.model,config.models.toString,"4",lease.toString,"shared"]
    stdin := .piped,stdout := .piped,stderr := .inherit}

def stopKernel (child : Kernel) : IO Unit := do
  OwnedProcess.interrupt child
  let _ ← child.wait
  pure ()

def awaitLine (child : Kernel) (deadline : Nat) (cancelled : IO Bool := pure false) : IO String := do
  let reading ← IO.asTask child.stdout.getLine .dedicated
  repeat
    if ← cancelled then
      OwnedProcess.interrupt child
      throw (IO.userError "numerical kernel request cancelled during shutdown")
    if ← IO.hasFinished reading then
      let result ← IO.ofExcept ((← IO.wait reading).mapError IO.Error.toString)
      unless !result.isEmpty do throw (IO.userError "numerical kernel closed its response")
      return result
    unless (← IO.monoMsNow) < deadline do
      OwnedProcess.interrupt child
      throw (IO.userError "numerical kernel response expired")
    IO.sleep 5

structure EncodingQueue where
  questions : Nat := 0
  warm : Nat := 0
  consecutiveQuestions : Nat := 0

def encodingBatchWindows : Nat := 32

def EncodingQueue.admits (queue : EncodingQueue) (background : Bool) : Bool :=
  if background then queue.questions == 0 || queue.consecutiveQuestions ≥ 8
  else queue.warm == 0 || queue.consecutiveQuestions < 8

structure ScoreLane where
  gate : Std.Mutex Unit
  child : IO.Ref (Option Kernel)
  pages : IO.Ref DB.PageMap.PageCache

def ScoreLane.make : IO ScoreLane := return ⟨← Std.Mutex.new (), ← IO.mkRef none, ← IO.mkRef {}⟩

abbrev EncoderReply := IO.Promise (Except String String)

structure Backend where
  inFlight : Std.Mutex (Std.HashMap (Bool × String) EncoderReply)
  dataClients : Std.Mutex Nat
  encodeGate : Std.Mutex EncodingQueue
  encodePipe : Std.Mutex Unit
  lanes : Array ScoreLane
  child : IO.Ref (Option Kernel)
  rawStarts : Std.Mutex Nat
  projections : ProjectionCache.Cache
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

def exchangeText (child : Kernel) (body : String) (cutoff : Nat) (cancelled : IO Bool) : IO String := do
  let writing ← IO.asTask (do child.stdin.putStr body; child.stdin.flush) .dedicated
  while !(← IO.hasFinished writing) do
    unless (← IO.monoMsNow) < cutoff && !(← cancelled) do
      OwnedProcess.interrupt child
      discard <| IO.wait writing
      throw (IO.userError "numerical input pipe expired")
    IO.sleep 5
  IO.ofExcept ((← IO.wait writing).mapError IO.Error.toString)
  awaitLine child cutoff cancelled

def Backend.infer (backend : Backend) (config : Config)
    (body : String) (background : Bool) : IO String := do
  let deadline := (← IO.monoMsNow)+24000
  let cancelled := backend.stopping.get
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
      unless !(← cancelled) && (← IO.monoMsNow) < deadline do
        throw (IO.userError "numerical request is no longer live")
      let result ← backend.encodePipe.tryAtomically do
        let now ← IO.monoMsNow
        unless !(← cancelled) && now < deadline do
          throw (IO.userError "numerical gate admission expired")
        let admitted ← backend.encodeGate.atomically do
          let queue ← get
          unless queue.admits background do return false
          set {queue with consecutiveQuestions :=
            if background then 0 else min 8 (queue.consecutiveQuestions+1)}
          return true
        unless admitted do return none
        let previous ← backend.child.get
        let child ← match previous with
          | some child => pure child
          | none => do
              let child ← spawnKernel config ((← directory config) / "model.guard")
              backend.child.set (some child)
              backend.starts.modify (·+1)
              pure child
        try
          if background && previous.isNone then
            -- A zero-window request loads and verifies the encoder without embedding a
            -- document. Let queued questions compete before the first real warm batch.
            let ready ← IO.ofExcept (Json.parse (← exchangeText child "{\"texts\":[]}\n" deadline cancelled))
            unless ready.getObjValD "vectors" == Json.arr #[] do
              throw (IO.userError "numerical encoder did not acknowledge initialization")
            return none
          let cutoff := now + (if background then 4000 else 24000)
          some <$> exchangeText child body cutoff cancelled
        catch error =>
          backend.child.set none
          if (← child.tryWait).isNone then stopKernel child
          throw error
      if let some (some reply) := result then return reply
      IO.sleep 5
  finally
    backend.encodeGate.atomically do
      modify fun queue => if background then {queue with warm := queue.warm-1}
        else {queue with questions := queue.questions-1}

/-- One service-owned inference per exact in-flight input and scheduling lane.
The caller owns only its wait. The entry vanishes when inference completes. -/
def Backend.encode (backend : Backend) (config : Config) (cancelled : IO Bool)
    (body : String) (deadline : Nat) (background : Bool) : IO String := do
  unless (← IO.monoMsNow) < deadline && !(← cancelled) do
    throw (IO.userError "numerical caller expired before admission")
  let key := (background,body)
  let (reply,owner) ← backend.inFlight.atomically do
    let active ← get
    if let some pending := active[key]? then return (pending,false)
    if active.size ≥ 32 then throw (IO.userError "encoder queue full")
    let pending ← IO.Promise.new
    set (active.insert key pending)
    return (pending,true)
  if owner then
    let run := do
      try
        reply.resolve (.ok (← backend.infer config body background))
      catch error => reply.resolve (.error error.toString)
      finally backend.inFlight.atomically (modify (·.erase key))
    try discard <| IO.asTask run .dedicated
    catch error =>
      backend.inFlight.atomically (modify (·.erase key))
      reply.resolve (.error error.toString)
  repeat
    if ← reply.isResolved then
      let some value := reply.result?.get | throw (IO.userError "encoder dropped reply")
      return ← IO.ofExcept value
    unless (← IO.monoMsNow) < deadline && !(← cancelled) do
      throw (IO.userError "numerical caller left before encoder reply")
    IO.sleep 2
  throw (IO.userError "unreachable numerical wait")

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
      OwnedProcess.interrupt child
      let _ ← IO.wait running
      throw (IO.userError "raw numerical frame expired or was cancelled")
    if ← IO.hasFinished running then
      let result ← IO.ofExcept ((← IO.wait running).mapError IO.Error.toString)
      unless !result.isEmpty do throw (IO.userError "raw numerical kernel closed its response")
      return result
    IO.sleep 5

def Backend.scoreBlocks (backend : Backend) (config : Config) (cancelled : IO Bool)
    (body : String) (deadline : Nat) : IO String := do
  let queued ← IO.monoMsNow
  repeat
    unless !(← cancelled) && (← IO.monoMsNow) < deadline do
      throw (IO.userError "block-score request is no longer live")
    for lane in backend.lanes do
      let result ← lane.gate.tryAtomically do
        unless !(← cancelled) && (← IO.monoMsNow) < deadline do
          throw (IO.userError "block-score gate admission expired")
        try
          let admitted ← IO.monoMsNow
          let frame ← BlockScore.prepare config.model backend.projections lane.pages body deadline cancelled
          let child ← match ← lane.child.get with
            | some child => pure child
            | none => do
                let child ← IO.Process.spawn {
                  cmd := config.python.toString
                  env := MiniLM.offlineEnvironment
                  args := #["-c",BlockScore.kernelSource]
                  stdin := .piped, stdout := .piped, stderr := .inherit}
                lane.child.set (some child)
                backend.rawStarts.atomically (modify (·+1))
                pure child
          let result ← IO.ofExcept (Json.parse (← exchangeRaw child frame deadline cancelled))
          if let .ok error := result.getObjValAs? String "error" then throw (IO.userError error)
          let fields := [("scoreQueueMs",toJson (admitted-queued)),("coverage",toJson frame.coverage),("sourceReadMs",toJson frame.sourceReadMs),
            ("projectionHits",toJson frame.projectionHits),("projectionMisses",toJson frame.projectionMisses),
            ("retainedBytes",toJson frame.retainedBytes)]
          let result := fields.foldl (fun value (name,field) => value.setObjVal! name field) result
          return result.compress++"\n"
        catch error =>
          -- Failed storage validation is request-local; it cannot grant authority.
          -- An exited or cancelled numerical child is reaped before another request.
          if let some child ← lane.child.get then
            lane.child.set none
            stopRaw child
          throw error
      if let some result := result then return result
    IO.sleep 5

/-- One request per socket. The monitor cannot consume data from another request.
    A disconnected caller only cancels the child exclusively serving its request. -/
def withPeer (client : Socket.Client) (backend : Backend) (action : IO Bool → IO α) : IO α := do
  let ended ← Std.CancellationToken.new
  let disconnected ← IO.mkRef false
  let watcher ← IO.asTask (do
    try
      let lost ← (Selectable.one #[
        .case (client.recvSelector 1) (fun _ => pure true),
        .case ended.selector (fun _ => pure false)]).block
      if lost then disconnected.set true
    catch _ => disconnected.set true) .dedicated
  try action (do return (← disconnected.get) || (← backend.stopping.get))
  finally
    ended.cancel
    discard <| IO.wait watcher

def withDataClient (backend : Backend) (action : IO α) : IO α := do
  let admitted ← backend.dataClients.atomically do
    if (← get) ≥ 32 then return false
    modify (·+1)
    return true
  unless admitted do throw (IO.userError "numerical service at capacity")
  try action
  finally backend.dataClients.atomically (modify (·-1))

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
    let deadline := min deadline ((request.getObjValAs? Nat "deadlineMs").toOption.getD deadline)
    let kind ← IO.ofExcept (request.getObjValAs? String "kind")
    let output ← match kind with
      | "ping" => pure ""
      | "stats" => pure ((Json.mkObj [("modelStarts",toJson (← backend.starts.get)),
          ("modelPid",toJson ((← backend.child.get).map (·.pid.toNat))),
          ("rawStarts",toJson (← backend.rawStarts.atomically get)),("rawPids",toJson (← backend.lanes.filterMapM fun lane => (·.map (·.pid.toNat)) <$> lane.child.get)),
          ("busyScorePids",toJson (← backend.lanes.filterMapM fun lane => do
            if (← lane.gate.tryAtomically (pure ())).isSome then return none
            return (← lane.child.get).map (·.pid.toNat))),
          ("projectionCacheBytes",toJson (← backend.projections.state.get).bytes),
          ("projectionCacheRows",toJson (← backend.projections.state.get).entries.size)]).compress)
      | "shutdown" => backend.stopping.set true; pure ""
      | "blocks" =>
          unless config.service == .projections do throw (IO.userError "indexed scoring requires the data-root service")
          withDataClient backend <| withPeer client backend fun cancelled => do
            backend.scoreBlocks config cancelled (← IO.ofExcept (request.getObjValAs? String "payload")) deadline
      | "encode" | "warm" =>
          unless config.service == .encoder do throw (IO.userError "encoding requires the installation service")
          withDataClient backend <| withPeer client backend fun cancelled => do
            backend.encode config cancelled (← IO.ofExcept (request.getObjValAs? String "payload")) deadline (kind == "warm")
      | _ => throw (IO.userError "unsupported numerical operation")
    pure (response (.ok output))
  catch error => pure (response (.error error.toString))
  sendFrame client reply.compress.toUTF8

def serveOwned (config : Config) : IO UInt32 := do
  let root ← directory config
  let owners ← lockFile (root / "owners.guard")
  let server ← Socket.Server.mk
  server.bind (loopback 0)
  server.listen 36
  server.noDelay
  let address ← server.getSockName
  let endpoint : Endpoint := {
    session := config.key,pid := (← IO.Process.getPID).toNat,port := address.port.toNat
    secret := Blake3.hex (← IO.getRandomBytes 32),generation := config.key}
  let backend : Backend := {
    inFlight := ← Std.Mutex.new {}, dataClients := ← Std.Mutex.new 0
    encodeGate := ← Std.Mutex.new {}, encodePipe := ← Std.Mutex.new (), lanes := #[← ScoreLane.make, ← ScoreLane.make]
    child := ← IO.mkRef none, rawStarts := ← Std.Mutex.new 0
    projections := ← ProjectionCache.Cache.make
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
      if (← clients.get).length < 36 then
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
    for lane in backend.lanes do
      lane.gate.atomically do
        if let some child ← lane.child.get then stopRaw child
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
  reader : Keeper
  indexed : IO.Ref (Option Endpoint)
  scores : IO.Ref (Option Kernel)
  warmLimit : IO.Ref Nat

def Client.open (config : Config) : IO Client := do
  let shared ← IO.mkRef none
  let scores ← IO.mkRef none
  let keeper ← keep config
  try
    let reader ← keep {config with service := .projections}
    return ⟨keeper, shared, reader, ← IO.mkRef none, scores, ← IO.mkRef 1⟩
  catch err =>
    release keeper
    throw err

def Client.close (client : Client) : IO Unit := do
  try
    try
      if let some child ← client.scores.get then stopKernel child
    finally release client.reader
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
  let deadline ← RequestDeadline.after 24000
  unless (← IO.monoMsNow) < deadline do throw (IO.userError "numerical caller expired")
  match op with
  | .encode | .warm | .blocks =>
    let (owner, cached) := if op == .blocks then (client.reader, client.indexed) else (client.keeper, client.shared)
    let endpoint ← match ← cached.get with
      | some endpoint => pure endpoint
      | none => do
        let endpoint ← resolve owner.config (some deadline)
        cached.set (some endpoint)
        pure endpoint
    let kind := if op == .encode then "encode" else if op == .warm then "warm" else "blocks"
    try exchangeBefore endpoint kind (toJson line) deadline
    catch error =>
      cached.set none
      throw error
  | .score =>
    let child ← match ← client.scores.get with
      | some child => pure child
      | none => do
        let child ← spawnKernel config ((← directory config) / "score-unused.guard")
        client.scores.set (some child)
        pure child
    try
      let write ← IO.asTask (do child.stdin.putStr line; child.stdin.flush) .dedicated
      while !(← IO.hasFinished write) do
        unless (← IO.monoMsNow) < deadline do throw (IO.userError "score input expired")
        IO.sleep 5
      IO.ofExcept ((← IO.wait write).mapError IO.Error.toString)
      awaitLine child deadline
    catch error =>
      client.scores.set none
      if (← child.tryWait).isNone then stopKernel child
      throw error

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

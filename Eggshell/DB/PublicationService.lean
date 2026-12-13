module

public import Eggshell.DB.PublicationWire
public import Eggshell.Codex.PluginHooks
public import Std.Sync.Mutex
public import Init.System.Promise

@[expose] public section

namespace Eggshell.Plugin.Publication.Service
open Lean DB Synapses Std Async TCP

structure Job where
  request : NativePublication.Prepared
  digest : String
  bytes : Nat
  admitted : Nat
  deadline : Nat
  cancelled : IO.Ref Bool
  reply : IO.Promise (Except String Json)

structure ProjectState where
  directory : System.FilePath
  identity : String
  capability : String
  lease : FileSystem.ReadHandle
  requiresProof : Bool := false
  queue : Array Job := #[]
  active : Bool := false
  preparing : Bool := false
  nextPreparation : Nat := 0

structure State where
  projects : Array ProjectState := #[]
  closed : Bool := false
  publishedGroups : Nat := 0
  publishedReplies : Nat := 0
  admittedBytes : Nat := 0

structure Server where
  state : Std.Mutex State
  resident : Std.Mutex Nat
  stopping : IO.Ref Bool

def lease (path : System.FilePath) : IO FileSystem.ReadHandle := do
  let handle ← FileSystem.openEmptyLock path
  unless ← FileSystem.tryReadLock handle true do throw (IO.userError "another publisher owns this database")
  return handle

/-- Registration is local administrator authority. Project capabilities grant
only scoped publication; they cannot register paths or control the service. -/
def registerProject (server : Server) (directory : System.FilePath) (identity : String)
    (configured : Option Project := none) : IO Project := do
  let path ← PageMap.absolute directory
  let source ← PageMap.pin path
  unless source.head.identity == identity do throw (IO.userError "registered database identity changed")
  server.state.atomically do
    let state ← get
    unless !state.closed do throw (IO.userError "publisher is closed")
    if let some project := state.projects.find? (·.identity == identity) then
      unless project.directory == path do throw (IO.userError "database already has another registered location")
      unless configured.all (·.capability == project.capability) do
        throw (IO.userError "hosted project cannot have two grants")
      return ⟨identity,project.capability⟩
    let owned ← lease (path / "publisher.guard")
    let capability ← match configured with
      | some project => pure project.capability
      | none => Blake3.hex <$> IO.getRandomBytes 32
    unless state.projects.all (·.capability != capability) do
      throw (IO.userError "a publication grant cannot authorize two databases")
    let entry : ProjectState := {
      directory := path, identity, capability, lease := owned, requiresProof := configured.isSome }
    set {state with projects := state.projects.push entry}
    return ⟨identity,capability⟩

def register (server : Server) (payload : Json) : IO Project := do
  let raw ← IO.ofExcept (payload.getObjValAs? String "directory")
  let identity ← IO.ofExcept (payload.getObjValAs? String "database")
  registerProject server (.mk raw) identity

def ProjectState.accepts (project : ProjectState) (capability : String) (authenticated : Bool) : Bool :=
  checkProof project.capability capability && (!project.requiresProof || authenticated)

theorem hosted_rejects_unproved (project : ProjectState) (secret : String)
    (hosted : project.requiresProof = true) : project.accepts secret false = false := by
  simp [ProjectState.accepts, hosted]

def submit (server : Server) (secret : String) (payload : Json) (deadline : Nat)
    (cancelled : IO.Ref Bool) (authenticated : Bool := false) (kind : String := "publish") : IO (IO.Promise (Except String Json)) := do
  let database ← IO.ofExcept (payload.getObjValAs? String "database")
  let capsule ← IO.ofExcept (payload.getObjVal? "capsule" >>= fromJson? (α := Capsule))
  let promise ← IO.Promise.new
  let directory ← server.state.atomically do
    let state ← get
    let some project := state.projects.find? (·.identity == database) | throw (IO.userError "unknown project capability")
    unless !state.closed && project.accepts secret authenticated do throw (IO.userError "unauthorized project publication")
    return project.directory
  let transfer ← if let .ok raw := payload.getObjVal? "transfer" then
      IO.ofExcept (fromJson? (α := Transfer) raw) else pure Transfer.direct
  unless kind == transfer.kind do throw (IO.userError "wrong publication operation")
  let prepared ← IO.ofExcept (capsule.prepare directory database)
  let bytes := (toJson prepared.pending).compress.utf8ByteSize
  unless bytes ≤ NativePublication.maxBatchBytes && !(← cancelled.get) && (← IO.monoMsNow) < deadline do
    throw (IO.userError "publication request exceeds its live bounds")
  let digest := transfer.key database capsule
  let snapshot ← PageMap.pin directory
  unless snapshot.head.identity == database do throw (IO.userError "publication target was replaced")
  let mode ← transfer.check capsule snapshot
  let prepared := {prepared with transfer := mode}
  let stamp := match mode with | .fragment bytes => bytes | _ => ByteArray.mk #[1]
  if (← snapshot.get (NativePublication.acknowledgementKey digest)) == some stamp then
    promise.resolve (.ok (toJson (NativePublication.receipt prepared.items snapshot.head)))
    return promise
  server.state.atomically do
    let state ← get
    unless !state.closed do throw (IO.userError "publisher is closed")
    let some index := state.projects.findIdx? (·.identity == database) |
      throw (IO.userError "unknown project capability")
    let some project := state.projects[index]? | throw (IO.userError "missing project")
    unless project.accepts secret authenticated do throw (IO.userError "unauthorized project publication")
    unless bytes ≤ NativePublication.maxBatchBytes && (← IO.monoMsNow) < deadline do
      throw (IO.userError "publication request exceeds its live bounds")
    let queued := state.projects.foldl (fun count project => count+project.queue.size) 0
    unless queued < maxClients && state.admittedBytes+bytes ≤ maxResidentBytes do
      throw (IO.userError "publisher admission is full")
    let job : Job := ⟨prepared,digest,bytes,← IO.monoMsNow,deadline,cancelled,promise⟩
    set {state with
      admittedBytes := state.admittedBytes+bytes
      projects := state.projects.modify index fun project => {project with queue := project.queue.push job}}
    return promise

def takeGroup (server : Server) : IO (Option (System.FilePath × String × Array Job)) :=
  server.state.atomically do
    let state ← get
    if state.closed then return none
    let now ← IO.monoMsNow
    for index in [:state.projects.size] do
      let some project := state.projects[index]? | continue
      if project.active || project.queue.isEmpty then continue
      let some oldest := project.queue[0]? | continue
      if now < oldest.admitted+2 then continue
      let mut jobs := #[]
      let mut remaining := #[]
      let mut bytes := 0
      let mut dropped := 0
      for job in project.queue do
        if (← job.cancelled.get) || now ≥ job.deadline then
          job.reply.resolve (.error "publication expired before commit admission")
          dropped := dropped+job.bytes
        else if jobs.size < NativePublication.maxBatchRequests && bytes+job.bytes ≤ NativePublication.maxBatchBytes then
          jobs := jobs.push job
          bytes := bytes+job.bytes
        else remaining := remaining.push job
      let updated := {project with queue := remaining,active := !jobs.isEmpty}
      -- Rotate the chosen DB so a continuous producer cannot starve siblings.
      set {state with
        admittedBytes := state.admittedBytes-dropped
        projects := (state.projects.extract 0 index ++
        state.projects.extract (index+1) state.projects.size).push updated}
      if jobs.isEmpty then return none
      return some (project.directory,project.identity,jobs)
    return none

/-- Failed atomic groups have published nothing. Split only those groups, so
a conflicting immutable observation cannot discard unrelated originals.
Fuel and the original request/byte bounds limit fault-isolation work. -/
def commitJobs (server : Server) (path : System.FilePath) : Nat → Array Job → IO (Nat × Nat)
  | 0, jobs => do
      for job in jobs do job.reply.resolve (.error "publisher fault-isolation bound reached")
      return (0,0)
  | fuel+1, jobs => do
      let now ← IO.monoMsNow
      let live ← jobs.filterM fun job => do
        if (← server.stopping.get) || (← job.cancelled.get) || now ≥ job.deadline then
          job.reply.resolve (.error "publication left before commit admission")
          return false
        return true
      if live.isEmpty then return (0,0)
      let result ← try
        let publications ← NativePublication.runPrepared path (live.map (·.request)) (live.map (·.digest))
        unless publications.size == live.size do throw (IO.userError "publisher changed its admitted group")
        pure (.ok publications : Except String (Array NativePublication.Published))
      catch error => pure (.error error.toString)
      match result with
      | .ok publications =>
          for (job,published) in live.zip publications do job.reply.resolve (.ok (toJson published.source))
          return (1,live.size)
      | .error error =>
          if live.size == 1 then
            for job in live do job.reply.resolve (.error error)
            return (0,0)
          let middle := live.size/2
          let left ← commitJobs server path fuel (live.extract 0 middle)
          let right ← commitJobs server path fuel (live.extract middle live.size)
          return (left.1+right.1,left.2+right.2)

def publish (server : Server) (path : System.FilePath) (identity : String) (jobs : Array Job) : IO Unit := do
  let committed ← IO.mkRef (0,0)
  try
    committed.set (← commitJobs server path (jobs.size+1) jobs)
  catch error =>
    for job in jobs do job.reply.resolve (.error error.toString)
  finally
    let committed ← committed.get
    let now ← IO.monoMsNow
    server.state.atomically do
      modify fun state => {state with
        projects := state.projects.map (fun project =>
          if project.identity == identity then
            {project with
              active := false
              nextPreparation := if committed.1 > 0 then min now project.nextPreparation else project.nextPreparation}
          else project)
        publishedGroups := state.publishedGroups+committed.1
        publishedReplies := state.publishedReplies+committed.2
        admittedBytes := state.admittedBytes-(jobs.foldl (fun total job => total+job.bytes) 0)}

/-- Each project has one preparation pass. The due time also gives older
projects priority when several are waiting for the same two worker slots. -/
def takePreparation (server : Server) (now : Nat) : IO (Option ProjectState) := server.state.atomically do
  let state ← get
  if state.closed then return none
  let mut choice : Option (Nat × ProjectState) := none
  for (project,index) in state.projects.zipIdx do
    if !project.preparing && project.nextPreparation ≤ now &&
        choice.all (fun (_,previous) => project.nextPreparation < previous.nextPreparation) then
      choice := some (index,project)
  let some (index,project) := choice | return none
  set {state with projects := state.projects.set! index {project with preparing := true, nextPreparation := now+1000}}
  return some project

def prepareProject (server : Server) (project : ProjectState) : IO Unit := do
  try
    let snapshot ← PageMap.pin project.directory
    let owner := Sidecar.Owner.ofSnapshot snapshot
    unless owner.database == project.identity do throw (IO.userError "publisher's preparation owner changed")
    let directory ← indexDrainDirectory
    let deadline := (← IO.monoMsNow)+indexDrainBudgetMs
    for (_,target) in ← registeredIndexTargets do
      if (← server.stopping.get) || (← IO.monoMsNow) ≥ deadline then break
      if target.storage == .database && target.owner == owner then
        drainIndexSnapshot directory project.identity deadline target snapshot
  finally
    -- A commit during this pass can move the due time earlier. Retiring the
    -- pass releases its slot without overwriting that publication's wakeup.
    server.state.atomically do
      modify fun state => {state with projects := state.projects.map fun active =>
        if active.identity == project.identity then {active with preparing := false} else active}

def stats (server : Server) : IO Json := server.state.atomically do
  let state ← get
  return Json.mkObj [("projects",toJson state.projects.size),
    ("queued",toJson (state.projects.foldl (fun count project => count+project.queue.size) 0)),
    ("active",toJson (state.projects.filter (·.active)).size),("closed",toJson state.closed),
    ("admittedBytes",toJson state.admittedBytes),
    ("publishedGroups",toJson state.publishedGroups),("publishedReplies",toJson state.publishedReplies)]

partial def receiveLive (server : Server) (client : Socket.Client) (remaining deadline : Nat)
    (received : ByteArray := ByteArray.empty) : IO ByteArray := do
  if remaining == 0 then return received
  let now ← IO.monoMsNow
  unless !(← server.stopping.get) && now < deadline do throw (IO.userError "publisher frame expired")
  let chunk : Option (Option ByteArray) ← (do
    let timer ← Selector.sleep (.ofNat (min 5 (deadline-now)))
    Selectable.one #[.case (client.recvSelector remaining.toUInt64) (fun value => pure (some value)),
      .case timer (fun _ => pure none)]).block
  match chunk with
  | none => receiveLive server client remaining deadline received
  | some none => throw (IO.userError "publisher peer closed an incomplete frame")
  | some (some bytes) =>
      unless !bytes.isEmpty do throw (IO.userError "publisher received an empty frame")
      receiveLive server client (remaining-bytes.size) deadline (received.append bytes)

def peerWaiting (client : Socket.Client) : IO Bool := (do
  let timer ← Selector.sleep (.ofNat 5)
  Selectable.one #[.case (client.recvSelector 1) (fun _ => pure false),
    .case timer (fun _ => pure true)]).block

def awaitReply (server : Server) (client : Socket.Client) (cancelled : IO.Ref Bool)
    (promise : IO.Promise (Except String Json)) (deadline : Nat) : IO Json := do
  repeat
    if ← promise.isResolved then
      let some result := promise.result?.get | throw (IO.userError "publisher dropped its reply")
      return ← IO.ofExcept result
    unless !(← server.stopping.get) && (← IO.monoMsNow) < deadline && (← peerWaiting client) do
      cancelled.set true
      throw (IO.userError "publisher requester left before its reply")
  throw (IO.userError "unreachable publication wait")

def readRequest (server : Server) (client : Socket.Client) (deadline : Nat)
    (reserved : IO.Ref Nat) : IO Json := do
  let header ← receiveLive server client 4 deadline
  let size := Daemon.decodeLength header
  unless size ≤ Daemon.maxFrameBytes do throw (IO.userError "publisher frame exceeds its bound")
  let admitted ← server.resident.atomically do
    let bytes ← get
    if bytes+size > maxResidentBytes then return false
    set (bytes+size)
    return true
  unless admitted do throw (IO.userError "publisher resident byte budget is full")
  reserved.modify (· + size)
  let bytes ← receiveLive server client size deadline
  let some text := String.fromUTF8? bytes | throw (IO.userError "publisher frame is not UTF-8")
  IO.ofExcept (Json.parse text)

def serveProject (server : Server) (client : Socket.Client) (hello : Json) (deadline : Nat)
    (reserved : IO.Ref Nat) (cancelled : IO.Ref Bool) : IO Json := do
  let database ← IO.ofExcept (hello.getObjValAs? String "database")
  let nonce ← IO.ofExcept (hello.getObjValAs? String "nonce")
  unless Synapses.digest nonce do throw (IO.userError "invalid project challenge")
  let grant ← server.state.atomically do
    let project := (← get).projects.find? (fun p => p.requiresProof && p.identity == database)
    let some project := project | throw (IO.userError "shared project is unavailable")
    return ({database, capability := project.capability} : Project)
  let peer := Blake3.hex (← IO.getRandomBytes 32)
  let challenge : Challenge := ⟨peer, projectProof grant "server" nonce peer ""⟩
  Daemon.sendFrame client (toJson challenge).compress.toUTF8
  let output ← try
    let request ← readRequest server client deadline reserved
    let payload ← IO.ofExcept (request.getObjVal? "payload")
    let proof ← IO.ofExcept (request.getObjValAs? String "secret")
    let kind ← IO.ofExcept (request.getObjValAs? String "kind")
    unless ["publish","publish-originals","publish-completion"].contains kind &&
        payload.getObjValD "database" == toJson database &&
        checkProof (projectProof grant "request" nonce peer payload.compress) proof do
      throw (IO.userError "unauthorized project publication")
    let promise ← submit server grant.capability payload deadline cancelled true kind
    let value ← awaitReply server client cancelled promise deadline
    pure (Daemon.response (.ok value.compress)).compress
  catch error => pure (Daemon.response (.error error.toString)).compress
  return Json.mkObj [("output",toJson output),
    ("proof",toJson (projectProof grant "reply" nonce peer output))]

def serveClient (server : Server) (admin : String) (client : Socket.Client) : IO Unit := do
  let reserved ← IO.mkRef (0 : Nat)
  let cancelled ← IO.mkRef false
  let reply ← try
    let deadline := (← IO.monoMsNow)+maxBudgetMs
    let json ← readRequest server client deadline reserved
    let secret ← IO.ofExcept (json.getObjValAs? String "secret")
    let kind ← IO.ofExcept (json.getObjValAs? String "kind")
    let payload := json.getObjValD "payload"
    if kind == "project-channel" then
      serveProject server client payload deadline reserved cancelled
    else
      let value ← if ["publish","publish-originals","publish-completion"].contains kind then do
        let promise ← submit server secret payload deadline cancelled false kind
        awaitReply server client cancelled promise deadline
      else do
        unless secret == admin do throw (IO.userError "unauthorized publisher administration")
        match kind with
        | "register" => toJson <$> register server payload
        | "ping" => pure (toJson true)
        | "stats" => stats server
        | "shutdown" => server.stopping.set true; pure (toJson true)
        | _ => throw (IO.userError "unknown publication operation")
      pure (Daemon.response (.ok value.compress))
    catch error => pure (Daemon.response (.error error.toString))
  try Daemon.sendFrame client reply.compress.toUTF8
  finally
    cancelled.set true
    let bytes ← reserved.get
    server.resident.atomically (modify (·-bytes))

def retain (tasks : List (Task (Except IO.Error Unit))) : IO (List (Task (Except IO.Error Unit))) := do
  let mut live := []
  for task in tasks do
    if ← IO.hasFinished task then
      if let .error error ← IO.wait task then IO.eprintln s!"publisher operation stopped: {error}"
    else live := task::live
  return live

def close (server : Server) : IO (Array ProjectState) := server.state.atomically do
  let state : State ← get
  set {state with closed := true,projects := state.projects.map (fun (project : ProjectState) => {project with queue := #[]})}
  for project in state.projects do
    for job in project.queue do job.reply.resolve (.error "publisher closed before commit admission")
  return state.projects

/-- A local data-side service. Loopback administration is private to its OS
owner; project capabilities are distinct. Network deployment/auth is separate. -/
def run (host : Option Host := none) : IO UInt32 := do
  let root ← directory
  let owner ← serviceLease root
  unless ← FileSystem.tryReadLock owner true do throw (IO.userError "another process owns publication")
  let server : Server := ⟨← Std.Mutex.new ({} : State),← Std.Mutex.new 0,← IO.mkRef false⟩
  let port := host.map (·.port) |>.getD 0
  unless port ≤ 65535 do throw (IO.userError "invalid host publication port")
  let socket ← Socket.Server.mk
  socket.bind (Daemon.loopback port.toUInt16)
  socket.listen maxClients.toUInt32
  socket.noDelay
  if let some host := host then
    let command ← MiniLM.command (← Paths.installRoot)
    let command := command.getD [(← IO.appPath).toString,"search-provider","--mode","lexical"]
    for project in host.projects do
      unless project.grant.valid do throw (IO.userError "invalid hosted project grant")
      let source ← PageMap.pin (.mk project.directory)
      discard <| registerProject server source.directory project.grant.database (some project.grant)
      let target ← registerIndexTarget source command
      rememberIndexWorkspace target (.mk project.workspace)
  let address ← socket.getSockName
  let endpoint : Daemon.Endpoint := {
    session := "publisher",pid := (← IO.Process.getPID).toNat,port := address.port.toNat
    secret := Blake3.hex (← IO.getRandomBytes 32),generation := ← generation }
  writeJson (root / "endpoint.json") endpoint
  -- `finally` must read the live owners, rather than a mutable local captured
  -- when its cleanup closure was constructed.
  let clients ← IO.mkRef ([] : List (Task (Except IO.Error Unit)))
  let publications ← IO.mkRef ([] : List (Task (Except IO.Error Unit)))
  let preparation ← IO.mkRef ([] : List (Task (Except IO.Error Unit)))
  let mut activity ← IO.monoMsNow
  let mut nextAdvertisement := activity+1000
  let mut nextPreparation := activity
  try
    while !(← server.stopping.get) do
      let now ← IO.monoMsNow
      if now ≥ nextAdvertisement then
        nextAdvertisement := now+1000
        let current ← try endpointAt? root catch _ => pure none
        unless current.any (·.secret == endpoint.secret) do break
      match ← socket.tryAccept with
      | none => pure ()
      | some client =>
          activity := now
          if (← clients.get).length < maxClients then
            let task ← IO.asTask (serveClient server endpoint.secret client) .dedicated
            clients.modify (task :: ·)
      clients.set (← retain (← clients.get))
      publications.set (← retain (← publications.get))
      while (← publications.get).length < 2 do
        let some (path,identity,jobs) ← takeGroup server | break
        let task ← IO.asTask (publish server path identity jobs) .dedicated
        publications.modify (task :: ·)
      if now ≥ nextPreparation then
        nextPreparation := now+50
        preparation.set (← retain (← preparation.get))
        while (← preparation.get).length < 2 do
          let some project ← takePreparation server now | break
          let task ← IO.asTask (prepareProject server project) .dedicated
          preparation.modify (task :: ·)
      if host.isNone && (← clients.get).isEmpty && (← publications.get).isEmpty && now > activity+300000 then
        server.stopping.set true
      IO.sleep 1
    return 0
  finally
    server.stopping.set true
    let projects ← close server
    let publications ← publications.get
    let clients ← clients.get
    -- Retire preparation workers and release their claims before releasing
    -- the project leases. Unfinished derived work can be rebuilt from source.
    Worker.shutdown
    for task in ← preparation.get do let _ ← IO.wait task; pure ()
    -- Active source commits finish their bounded group. Queued requests
    -- receive no source ACK.
    for task in publications do let _ ← IO.wait task; pure ()
    -- receiveLive/awaitReply poll `stopping` every five milliseconds. Do not
    -- cancel tasks parked in async socket selectors: cancelling a selector's
    -- waiter does not guarantee that its blocking task completes.
    for task in clients do let _ ← IO.wait task; pure ()
    for project in projects do FileSystem.unlockRead project.lease
    if let some current ← try endpointAt? root catch _ => pure none then
      if current.secret == endpoint.secret then removeIfExists (root / "endpoint.json")
    FileSystem.unlockRead owner

end Eggshell.Plugin.Publication.Service

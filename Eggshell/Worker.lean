module

public import Eggshell.Handoff
public import Eggshell.ObservationJournal
public import Eggshell.IndexedAuthority
public import Eggshell.AuthorityRoute
public import Eggshell.SourceVerification
public import Eggshell.IndexedHandoff
public import Eggshell.Maintenance
public import Eggshell.WorkerControl
public import Eggshell.ObservationRequest
public import Std.Sync.Mutex

@[expose] public section

namespace Eggshell.Plugin.Worker

open Lean

abbrev Child := IO.Process.Child { stdin := .piped, stdout := .piped, stderr := .null }

structure Running where
  process : Child
  stopped : Std.Mutex (Option WorkerControl.Stop)

structure Slot where
  gate : Std.Mutex Unit
  control : Std.Mutex (WorkerControl.State Running)
  maintenance : Maintenance.Cursor

def Slot.create : IO Slot := do
  pure {
    gate := ← Std.Mutex.new ()
    control := ← Std.Mutex.new {}
    maintenance := ← Maintenance.Cursor.create }

structure Registry where
  closed : Bool := false
  entries : List (String × Slot) := []
  deriving Inhabited

initialize slots : Std.Mutex Registry ← Std.Mutex.new {}

def slotFor (session role : String) : IO (Option Slot) := slots.atomically do
  let current ← get
  if current.closed then return none
  let key := session ++ ":" ++ role
  if let some (_, slot) := current.entries.find? (·.1 == key) then return some slot
  let slot ← Slot.create
  set {current with entries := (key, slot) :: current.entries}
  pure (some slot)

/-- Only children created by this module with setsid are process-group leaders. -/
def killGroup (child : Child) : IO Unit := do
  let killer ← IO.Process.spawn {
    cmd := "/bin/kill", args := #["-KILL", "--", "-" ++ toString child.pid]
    stdin := .null, stdout := .null, stderr := .null }
  let _ ← killer.wait
  try child.kill catch _ => pure ()

/-- The deadline path also writes here without owning `slot.control`.
Serialize the first-stop transition rather than racing separate ref updates. -/
def Running.stop (running : Running) (reason : WorkerControl.Stop) : IO Unit :=
  running.stopped.atomically (modify (WorkerControl.recordStop · reason))

/-- Cancellation also invalidates a request still in admission/spawn, before
it has a child handle to signal. Foreground callers do not wait for job exit. -/
def cancelSlot (slot : Slot) : IO Unit := slot.control.atomically do
  let current ← get
  set current.cancel
  if let some running := current.active then
    running.stop .superseded
    killGroup running.process

def cancel (session role : String) : IO Unit := do
  let some slot ← slotFor session role | return
  cancelSlot slot

def retire (slot : Slot) (running : Running) : IO Unit := slot.control.atomically do
  let current ← get
  if let some active := current.active then
    if active.process.pid == running.process.pid then
      killGroup running.process
      let _ ← running.process.wait
      set current.forget

def beginClose (slot : Slot) : IO Unit := slot.control.atomically do
  let current ← get
  set current.close
  if let some running := current.active then running.stop .shutdown

/-- Only manager shutdown waits for its owned gate. Closing comes first, so
a child spawned concurrently cannot publish, receive a job or outlive this
barrier. Maintenance handles are closed after their last consumer exits. -/
def finishClose (slot : Slot) : IO Unit := do
  let running ← slot.control.atomically do
    let current ← get
    pure current.active
  if let some running := running then retire slot running
  slot.gate.atomically (Maintenance.close slot.maintenance)

def closeSlot (slot : Slot) : IO Unit := do
  beginClose slot
  finishClose slot

def captureLaunch (slot : Slot) : IO (Option Nat) := slot.control.atomically do
  let current ← get
  pure (if current.permits current.epoch then some current.epoch else none)

/-- Foreground intent is registered before touching the execution gate. An
already running source collector is the only job preempted here. Its process
owner reaps it before releasing the gate, so the next writer cannot race a
signalled-but-still-live collector. No authority save is in this slot. -/
def requestForeground (slot : Slot) : IO (Option Nat) := slot.control.atomically do
  let current ← get
  let some next := current.admitForeground | return none
  set next
  try
    if current.maintenance && current.foreground == 0 then
      if let some running := current.active then
        running.stop .superseded
        killGroup running.process
  catch error =>
    modify (·.releaseForeground)
    throw error
  pure (some next.epoch)

/-- Cooperatively await this chat's preempted collector cleanup, under the
caller's original deadline. Foreground admission excludes a queue behind any
other foreground request. No worker is spawned while waiting. Epoch checks cover requests
cancelled during cleanup; they cannot recapture a newer launch epoch. -/
partial def awaitForeground (slot : Slot) (epoch deadline : Nat)
    (action : Nat → IO α) : IO (Option α) := do
  let current ← slot.control.atomically get
  if current.closed || current.epoch != epoch || (← IO.monoMsNow) ≥ deadline then return none
  if let some result ← slot.gate.tryAtomically (action epoch) then return some result
  IO.sleep 5
  awaitForeground slot epoch deadline action

def withForeground (slot : Slot) (deadline : Nat) (action : Nat → IO α) : IO (Option α) := do
  let some epoch ← requestForeground slot | return none
  try awaitForeground slot epoch deadline action
  finally slot.control.atomically (modify (·.releaseForeground))

/-- Source-cache maintenance and search share one execution owner. Waiting
foreground intent closes the admission/spawn race; busy admission retains the
maintenance target for its next tick. Authority maintenance remains separate. -/
def withSourceMaintenance (slot : Slot) (action : IO α) : IO (Option α) := do
  let result ← slot.gate.tryAtomically do
    let admitted ← slot.control.atomically do
      let current ← get
      match current.beginMaintenance with
      | none => pure false
      | some next => set next *> pure true
    unless admitted do return none
    try some <$> action
    finally slot.control.atomically (modify (·.endMaintenance))
  pure (result.bind id)

partial def awaitUntil (task : Task (Except IO.Error α)) (deadline : Nat) : IO (Option α) := do
  if ← IO.hasFinished task then
    match ← IO.wait task with
    | .ok value => return some value
    | .error error => throw error
  if (← IO.monoMsNow) ≥ deadline then return none
  IO.sleep 5
  awaitUntil task deadline

def rejectedLaunch (state : WorkerControl.State Running) : WorkerControl.Stop :=
  if state.closed then .shutdown else .superseded

/-- Shared production process/protocol path; spawn is a capability supplied
only after machine admission. A reply is distinct from intentional interruption
and unexpected EOF/invalid JSON. A stopped request cannot publish a reply. -/
def exchangeChild (slot : Slot) (epoch : Nat) (role : WorkAdmission.Role)
    (payload : Json) (deadline : Nat) (spawn : IO Child) : IO (WorkerControl.Result Json) := do
  let before ← slot.control.atomically get
  unless before.permits epoch do return .interrupted (rejectedLaunch before)
  if (← IO.monoMsNow) ≥ deadline then return .interrupted .deadline
  let child ← spawn
  let running : Running := ⟨child, ← Std.Mutex.new none⟩
  let rejection ← slot.control.atomically do
    let current ← get
    match current.publish epoch running with
    | some next => set next *> pure none
    | none => pure (some (rejectedLaunch current))
  if let some reason := rejection then
    running.stop reason
    killGroup child
    let _ ← child.wait
    return .interrupted reason
  try
    let task ← IO.asTask (do
      child.stdin.putStr (payload.compress ++ "\n")
      child.stdin.flush
      let line ← child.stdout.getLine
      if line.isEmpty then throw (IO.userError "reply stream ended before a JSON response")
      IO.ofExcept (Json.parse line)) .dedicated
    let answer ← try
      let response ← if role == .save then do
        match ← IO.wait task with
        | .ok json => pure (some json)
        | .error error => throw error
        else awaitUntil task deadline
      match response with
      | some json => pure (.ok json)
      | none =>
        running.stop .deadline
        pure (.error "request deadline")
      catch error => pure (.error error.toString)
    -- Linearize response classification with cancellation/closing. Cleanup
    -- must not erase the active handle before checking the captured epoch.
    let result ← slot.control.atomically do
      let current ← get
      let stopped ← running.stopped.atomically get
      pure (current.classify epoch stopped answer)
    -- A deadline can leave the reader blocked on the child's pipe. Reap the
    -- child before joining that task; its stop intent was already recorded.
    retire slot running
    let _ ← IO.wait task
    pure result
  finally retire slot running

/-- Admission precedes spawn. Cancellation checks surround OS creation,
without keeping a mutex locked across spawn or resetting a closed registry. -/
def exchangeJob (slot : Slot) (role : String) (payload : Json) (deadline : Nat)
    (requestedEpoch : Option Nat := none) : IO (Option Json) := do
  let parsed ← IO.ofExcept (WorkAdmission.Role.parse role)
  let reserved ← match requestedEpoch with
    | some epoch => pure (some epoch)
    | none => captureLaunch slot
  let some epoch := reserved | return none
  let result ← WorkAdmission.withLaunch (← WorkAdmission.root) parsed fun ticket => do
    let result ← exchangeChild slot epoch parsed payload deadline (IO.Process.spawn {
      cmd := (← IO.appPath).toString, args := #["codex-worker", role, toString ticket.slot.val]
      stdin := .piped, stdout := .piped, stderr := .null, setsid := true })
    if let .failed message := result then
      IO.eprintln s!"Eggshell {role} worker failed unexpectedly: {message}"
    pure result.value?
  pure (result.bind id)

def decodeMaintenanceReply (json : Json) : Except String Maintenance.Slice := do
  match json.getObjValAs? String "error" with
  | .ok message => .error message
  | .error _ =>
    let reply : Maintenance.SliceReply ← fromJson? json
    reply.checked

theorem decode_maintenance_error (json : Json) (message : String)
    (failed : json.getObjValAs? String "error" = .ok message) :
    decodeMaintenanceReply json = .error message := by
  simp [decodeMaintenanceReply, failed]

/-- Foreground requests preempt this chat's source-cache collector. Save jobs
keep their independent non-waiting lane. Maintenance traversal stays in the
manager across short-lived workers and does not repeatedly restart at entry 0. -/
def exchange (session role : String) (payload : Json) (deadline : Nat) : IO (Option Json) := do
  let some slot ← slotFor session role | return none
  if role == "search" then
    return (← withForeground slot deadline fun epoch =>
      exchangeJob slot role payload deadline (some epoch)).bind id
  let result ← slot.gate.tryAtomically do
    if (← IO.monoMsNow) ≥ deadline then return none
    if role == "save" && payload.getObjValD "kind" == .str "maintain" then
      let run := fun target => do
        let request := Json.mkObj [("kind", .str "maintenance-slice"), ("target", toJson target)]
        let reply ← match target with
          | .authority _ => exchangeJob slot role request deadline
          | .source _ => do
            let some source ← slotFor session "search" | return none
            pure ((← withSourceMaintenance source
              (exchangeJob source role request deadline)).bind id)
        let some reply := reply | return none
        some <$> IO.ofExcept (decodeMaintenanceReply reply)
      let pulse ← match payload.getObjValAs? String "lane" with
        | .ok "authority" => Maintenance.tickAuthorityOnly session slot.maintenance run
        | .ok "source" => Maintenance.tickSourceOnly session run
        | _ => Maintenance.tickWith session slot.maintenance run
      pure (some (toJson pulse))
    else exchangeJob slot role payload deadline
  pure (result.bind id)

/-- Source-cache collection owns the search slot directly.  It does not enter
the save slot gate, so a slow collector cannot serialize graph saves or
authority maintenance.  Foreground search can still preempt this collector. -/
def exchangeSourceMaintenance (session : String) (deadline : Nat) : IO (Option Json) := do
  let some slot ← slotFor session "search" | return none
  let run := fun target => do
    let request := Json.mkObj [("kind", .str "maintenance-slice"), ("target", toJson target)]
    let reply ← withSourceMaintenance slot (exchangeJob slot "save" request deadline)
    let some reply := reply.bind id | return none
    some <$> IO.ofExcept (decodeMaintenanceReply reply)
  let pulse ← Maintenance.tickSourceOnly session run
  pure (some (toJson pulse))

def shutdown : IO Unit := do
  let current ← slots.atomically do
    let current ← get
    set ({closed := true, entries := []} : Registry)
    pure current.entries
  -- Stop every slot's admission before waiting for any process or gate.
  for (_, slot) in current do beginClose slot
  for (_, slot) in current do finishClose slot

structure Search where
  pending : PendingTurn
  state : ThreadState
  work : String
  enforce : Bool
  evidence : Option String := none
  staged : Bool := false
  deadline : Option Nat := none
  observation : Option ToolReceipt := none
  deriving ToJson, FromJson

/-- A completed empty search is JSON null. Worker failures and malformed
responses must reach the hook's error path, never its no-match branch. -/
def decodeSearchReply (json : Json) : Except String (Option Handoff) :=
  match json.getObjValAs? String "error" with
  | .ok message => .error message
  | .error _ => fromJson? json

theorem decode_search_error (json : Json) (message : String)
    (failed : json.getObjValAs? String "error" = .ok message) :
    decodeSearchReply json = .error message := by
  simp [decodeSearchReply, failed]

theorem decode_search_success (json : Json) (handoff : Option Handoff)
    (accepted : decodeSearchReply json = .ok handoff) :
    (json.getObjValAs? String "error").isOk = false ∧ fromJson? json = .ok handoff := by
  cases found : json.getObjValAs? String "error" with
  | ok message => simp [decodeSearchReply, found] at accepted
  | error message =>
    exact ⟨rfl, by simpa [decodeSearchReply, found] using accepted⟩

/-- Source checking is part of the caller's bounded search, not an unrelated
fixed timeout.  A direct worker call receives a small standalone budget; a
hook call spends at most one quarter of its remaining time, capped at five
seconds, leaving the rest for indexed discovery, rendering and delivery. -/
def sourceVerificationBudget (deadline : Option Nat) (now : Nat) : Nat :=
  match deadline with
  | none => 2000
  | some stop => min 5000 ((stop - now) / 4)

theorem source_verification_budget_bounded (deadline : Option Nat) (now : Nat) :
    sourceVerificationBudget deadline now ≤ 5000 := by
  cases deadline with
  | none => simp [sourceVerificationBudget]
  | some stop => simpa [sourceVerificationBudget] using
      (Nat.min_le_left 5000 ((stop - now) / 4))

theorem source_verification_budget_within_deadline (stop now : Nat) :
    sourceVerificationBudget (some stop) now ≤ stop - now := by
  simp [sourceVerificationBudget]
  exact Nat.le_trans (Nat.min_le_right ..) (Nat.div_le_self ..)

theorem source_verification_budget_expired (stop now : Nat) (expired : stop ≤ now) :
    sourceVerificationBudget (some stop) now = 0 := by
  simp [sourceVerificationBudget, Nat.sub_eq_zero_of_le expired]

/-- Read each turn's journal once and compile each distinct observed graph once.
Multiple pending checkpoints often resolve to precisely the same active turn.
Deduplication compares their full metadata, never a lossy fingerprint. -/
def stagedPlans (files : SessionFiles) (request : Search) : IO (List ObservationJournal.Plan) := do
  let mut bases := []
  for name in ["deferred", "checkpoints"] do
    let directory := files.directory / name
    if ← directory.pathExists then
      for entry in ← directory.readDir do
        if !entry.fileName.endsWith ".json" then continue
        try
          if let some base ← (readJson? entry.path pendingJsonDefaults : IO (Option PendingTurn)) then
            if base.write.any request.pending.read.contains then bases := base :: bases
        catch error => IO.eprintln s!"Eggshell retained an unreadable staged turn: {error}"
  bases := bases.reverse
  if request.staged then
    let pending ← readPendingBase? files
    bases := bases ++ [(pending.filter (·.turnId == request.pending.turnId)).getD request.pending]
  let mut journals : List (String × List ObservationJournal.Source) := []
  let mut plans : List ObservationJournal.Plan := []
  for base in bases do
    let journal ← match journals.find? (·.1 == base.turnId) with
      | some (_, journal) => pure journal
      | none =>
        let journal ← ObservationJournal.read files base.turnId
        journals := (base.turnId, journal) :: journals
        pure journal
    let plan := ObservationJournal.plan base journal
    if !plans.any (fun previous => decide (previous = plan)) then plans := plans ++ [plan]
  pure plans

def search (request : Search) : IO (Option Handoff) := do
  let selection := pendingSelection request.pending
  if request.pending.projection == .none then return none
  let prepared ← request.observation.mapM fun receipt => do
    ObservationRequest.prepare (← sessionFiles request.pending.sessionId) receipt
  let request ← match prepared with
    | none => pure request
    | some prepared => pure {request with work := ← prepared.work ()}
  let evidenceSource := prepared.bind (·.evidence)
  let evidenceBinding := prepared.bind (·.evidenceBinding)
  match request.pending.projection with
  | .none => pure none
  | .roots keys =>
      for item in selection.read do let _ ← IndexedAuthority.require item.path
      IndexedHandoff.manual selection request.work keys request.deadline
  | .automatic =>
      let files ← sessionFiles request.pending.sessionId
      for item in selection.read do let _ ← IndexedAuthority.require item.path
      let native := request.enforce || request.evidence.isSome || evidenceSource.isSome
      let sourceCheck ← if native then
        let budget := sourceVerificationBudget request.deadline (← IO.monoMsNow)
        if budget > 0 then
          SourceVerification.inspectCurrent (SourceVerification.directory files)
            request.pending.cwd request.work budget
        else pure none
      else pure none
      let verification := sourceCheck.bind (·.certificate)
      let plans ← stagedPlans files request
      let makeHandoff := fun checked => IndexedHandoff.automatic selection request.pending.cwd
        request.work request.state.deliveredGraphs request.enforce request.evidence
        request.pending.localUnion request.state.validity request.deadline plans
        (!request.state.afterCompaction) (verification := checked)
        (evidenceSource := evidenceSource)
        (evidenceBinding := evidenceBinding)
        (comparisons := {directory := SourceVerification.directory files})
      let handoff ← makeHandoff verification
      if handoff.any (fun value => value.completed > 0 || value.blocksCurrent) then
        let finalCheck ← match sourceCheck with
          | some checked => checked.recheck
          | none => pure none
        if !Freshness.agrees verification finalCheck then return ← makeHandoff none
      return handoff

def save (json : Json) : IO Json := do
  let session ← IO.ofExcept (json.getObjValAs? String "session")
  let path := System.FilePath.mk (← IO.ofExcept (json.getObjValAs? String "path"))
  let files ← sessionFiles session
  let some base ← (readJson? path pendingJsonDefaults : IO (Option PendingTurn)) |
    throw (IO.userError "queued turn disappeared")
  -- An existing queue is also the recovery source if its client died before
  -- publishing the completion witness. Old open queues consult that witness
  -- before deciding whether to emit an interrupted or completed receipt.
  recordFinalWitness files base
  let base ← reconcileFinal files base
  let checkpoint := path.parent.bind (·.fileName) == some "checkpoints"
  let keys ← if let some target := base.write then do
    let target := System.FilePath.mk target
    let _ ← IndexedAuthority.ensure target
    let keys ← IndexedAuthority.withChat target session fun db => do
      let result ← IndexedTurn.save db files base target.toString
        (if checkpoint && !base.hasFinal then .checkpoint else .completed)
      let _ ← AuthorityRoute.publish target session db result.documents result.parent.toList
      let _ ← IndexedAuthority.recordHead target session (← db.head)
      pure ((result.observations ++ result.outcome.toList).map ("n:" ++ ·.id))
    Maintenance.register files target session
    pure keys
    else pure []
  removeIfExists path
  pure (toJson keys)

def runWith (role : String) : IO UInt32 := do
  let input ← IO.getStdin
  let output ← IO.getStdout
  let line ← input.getLine
  if line.isEmpty then return 0
  let result ← try
    let json ← IO.ofExcept (Json.parse line)
    if role == "search" then
      let request ← IO.ofExcept (fromJson? json : Except String Search)
      pure (toJson (← search request))
    else if role == "save" then
      if json.getObjValD "kind" == .str "maintenance-slice" then
        let target ← IO.ofExcept (fromJson? (json.getObjValD "target") : Except String Maintenance.Target)
        pure (toJson (← Maintenance.execute target).reply)
      else save json
    else throw (IO.userError "unknown worker role")
    catch error => pure (Json.mkObj [("error", error.toString)])
  output.putStr (result.compress ++ "\n")
  output.flush
  pure 0

def run (role : String) (slot : Option Nat := none) : IO UInt32 := do
  let parsed ← IO.ofExcept (WorkAdmission.Role.parse role)
  let slot ← slot.mapM fun value => do
    if bounded : value < 2 then pure (⟨value, bounded⟩ : Fin 2)
    else throw (IO.userError "invalid worker execution slot")
  if let some result ← WorkAdmission.withWorker parsed slot do
    -- Keep the execution guard until the OS terminates this process. Returning
    -- through withGuard would admit another heap before ours is released.
    let code ← try runWith role catch _ => pure 1
    IO.Process.exit code.toUInt8
    then return result
  IO.println (Json.mkObj [("error", .str "worker capacity busy; durable work remains pending")]).compress
  pure 75

end Eggshell.Plugin.Worker

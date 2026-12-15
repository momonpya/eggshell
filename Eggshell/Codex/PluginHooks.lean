module

public import Eggshell.DB.CacheReclaim

public import Eggshell.Codex.Worker
public import Eggshell.Retrieval.Vector.MiniLM
public import Eggshell.Retrieval.Synapses.SynapseLive
public import Eggshell.Util.HashDistinct

@[expose] public section

namespace Eggshell.Plugin

open Lean
def deferredTurnPath (files : SessionFiles) (turn : String) : System.FilePath :=
  files.directory / "deferred" / (SemanticMatcher.contentKey (.text turn) ++ ".json")


def requiredString (json : Json) (name : String) : Except String String := do
  (json.getObjVal? name).bind Json.getStr?

def optionalString (json : Json) (name : String) : Option String :=
  (json.getObjVal? name).toOption.bind (Json.getStr? · |>.toOption)

def jsonField (json : Json) (name : String) : String :=
  json.getObjValD name |>.compress

def emptyHook : String := "{}"

def systemMessage (message : String) : String :=
  Json.mkObj [("systemMessage", message)] |>.compress

def withSearchNotice (handoff : Option Handoff) (output : String) : String :=
  match handoff.bind (·.search) with
  | some trace =>
      if trace.route == .lexical && trace.semantic != .notRequested then
        let status := match trace.semantic with
          | .timedOut => "timed out"
          | .pending => "is pending"
          | .failed => "is unavailable"
          | .completed => "completed"
          | .notRequested => "was not requested"
        let delivery := if handoff.any (fun result =>
            result.reason != "search-incomplete" && !result.text.isEmpty) then
          "keyword search supplied saved-memory evidence."
          else "no new saved-memory body was delivered."
        match Json.parse output with
        | .ok json => (json.setObjVal! "systemMessage" (toJson
            s!"Eggshell semantic search {status}; {delivery}")).compress
        | .error _ => output
      else output
  | none => output

def defaultState (config : Config.Config) : ThreadState :=
  { profile := config.defaultProfile }

def withDefaultMatcher (config : Config.Config) : IO Config.Config := do
  if config.semanticMatcherWasSet then pure config
  else pure {config with semanticMatcher := ← MiniLM.command (← Paths.installRoot)}

def configFromHook (input : Json) (cwd : System.FilePath) : IO (Option Config.Config) := do
  let config? ← Config.loadWith cwd (optionalString input "_eggshell_config")
  config?.mapM withDefaultMatcher

def replaceSourceStatus (keys : List String) (key : String) : List String :=
  match SourceEvidence.deliveryScope? key with
  | none => (keys ++ [key]).eraseDups
  | some scope =>
      (keys.filter (fun old => SourceEvidence.deliveryScope? old != some scope) ++ [key]).eraseDups

/-- Preserve the ordered delivery ledger while avoiding a quadratic scan for
every prefix of a large source packet. Hashes nominate; full strings decide. -/
def replaceSourceStatusFast (keys : List String) (key : String) : List String :=
  match SourceEvidence.deliveryScope? key with
  | none => hashDistinct (keys ++ [key])
  | some scope =>
      hashDistinct (keys.filter (fun old => SourceEvidence.deliveryScope? old != some scope) ++ [key])

@[csimp] theorem replace_source_status_compiled :
    replaceSourceStatus = replaceSourceStatusFast := by
  funext keys key
  simp only [replaceSourceStatus, replaceSourceStatusFast, HashDistinct.reference]

theorem replace_source_status_preserves_other_keys (keys : List String) (key previous : String)
    (present : previous ∈ keys) (ordinary : SourceEvidence.deliveryScope? previous = none) :
    previous ∈ replaceSourceStatus keys key := by
  unfold replaceSourceStatus
  split
  · simp [present]
  · simp [present, ordinary]

def addDeliveredGraphs (state : ThreadState) (keys : List String) : ThreadState :=
  { state with deliveredGraphs := keys.foldl replaceSourceStatus state.deliveredGraphs }

theorem add_delivered_preserves_other_keys (state : ThreadState) (keys : List String)
    (previous : String) (present : previous ∈ state.deliveredGraphs)
    (ordinary : SourceEvidence.deliveryScope? previous = none) :
    previous ∈ (addDeliveredGraphs state keys).deliveredGraphs := by
  have preserved : ∀ incoming : List String, ∀ prior : List String,
      previous ∈ prior → previous ∈ incoming.foldl replaceSourceStatus prior := by
    intro incoming
    induction incoming with
    | nil => intro prior member; exact member
    | cons key tail ih =>
        intro prior member
        exact ih _ (replace_source_status_preserves_other_keys prior key previous member ordinary)
  exact preserved keys state.deliveredGraphs present

/-- Compaction forgets context delivery but retains evidence-specific checkpoints. -/
def compactState (state : ThreadState) : ThreadState := {
  state with
      epoch := state.epoch + 1
      offers := []
      deliveredGraphs := state.deliveredGraphs.filter (·.startsWith "d:")
      afterCompaction := true
      compactionContinuation := none
      lastHandoff := ""
      lastSearch := none
      lastReason := "compacted; graph may be resent without repeating a checkpoint" }

theorem compaction_preserves_checkpoint (state : ThreadState) (key : String)
    (present : key ∈ state.deliveredGraphs) (checkpoint : key.startsWith "d:" = true) :
    key ∈ (compactState state).deliveredGraphs := by
  simp [compactState, present, checkpoint]

def clearContext (state : ThreadState) : ThreadState := {
  state with
    epoch := state.epoch + 1
    offers := []
    deliveredGraphs := []
    afterCompaction := false
    compactionContinuation := none
    lastHandoff := ""
    lastSearch := none
    searchStarted := false
    lastReason := "context cleared" }

def acceptsCompactionContinuation (state : ThreadState) (pending : PendingTurn)
    (turn : Option String) : Bool :=
  state.enabled && !pending.closed && pending.finalMessage.isNone && matchesHookTurn pending turn &&
    state.compactionContinuation == some (pending.turnId, state.epoch)

theorem compaction_continuation_requires_current_epoch (state : ThreadState) (pending : PendingTurn)
    (turn : Option String) (accepted : acceptsCompactionContinuation state pending turn = true) :
    state.compactionContinuation = some (pending.turnId, state.epoch) := by
  simp only [acceptsCompactionContinuation, Bool.and_eq_true, beq_iff_eq] at accepted
  exact accepted.2

def boundedHookDeadline (now budget : Nat) (upstream : Option Nat) : Nat :=
  min (now + budget) (upstream.getD (now + budget))

theorem hook_deadline_preserves_upstream (now budget deadline : Nat)
    (within : deadline ≤ now + budget) :
    boundedHookDeadline now budget (some deadline) = deadline := by
  simp [boundedHookDeadline, Nat.min_eq_right within]

theorem hook_deadline_never_extends_upstream (now budget deadline : Nat) :
    boundedHookDeadline now budget (some deadline) ≤ deadline := by
  exact Nat.min_le_right _ _

/-- The native client reserves teardown/RPC time inside the 30-second hook.
Search consumes that shared deadline rather than imposing a second 20-second
cutoff. Direct callers retain the client's ordinary 29-second ceiling. -/
def hookDeadline (input : Json) (budget : Nat := 29000) : IO Nat := do
  let now ← IO.monoMsNow
  pure <| boundedHookDeadline now budget
    (input.getObjValAs? Nat "_eggshell_deadline").toOption

/-- Native ingress and delivery publication share the hook's absolute deadline.
Background polling retains its short, independently retryable admission. -/
def withHookSession (input : Json) (session : String)
    (action : SessionFiles → IO α) : IO α := do
  let files ← sessionFiles session
  Persistence.privateDirectory files.directory
  Persistence.withLockUntil files.lock (← hookDeadline input) (action files)

/-- Closing with no message cannot erase a final answer already received. -/
def sealPending (pending : PendingTurn) (message : Option String) : PendingTurn :=
  { pending with finalMessage := message.or pending.finalMessage, closed := true, inFlight := [] }

theorem terminal_order_preserves_answer (pending : PendingTurn) (message : String) :
    sealPending (sealPending pending none) (some message) =
      sealPending (sealPending pending (some message)) none := by
  simp [sealPending]

theorem terminal_seal_preserves_observations (pending : PendingTurn) (message : Option String) :
    observedRoots (sealPending pending message) = observedRoots pending := by rfl

theorem terminal_close_never_reopens (pending : PendingTurn) (message : Option String) :
    (sealPending pending message).closed = true ∧
      (sealPending pending message).inFlight = [] := ⟨rfl, rfl⟩

/-- Archive only metadata while holding the session lock. Receipts stay in place.
Retain the original turn capability before removing its active slot: SessionEnd
may arrive before Stop, or an already running result may finish after closure. -/
def deferPending (files : SessionFiles) (pending : PendingTurn) : IO Unit := do
  -- Keep unresolved reservations as diagnostic/recovery state. They never
  -- become observed roots; Stop separately clears them when sealing an answer.
  let pending := { pending with closed := true }
  writeJson (closedTurnPath files pending.turnId) pending
  if let some target := pending.write then
    let job := deferredTurnPath files pending.turnId
    writeJson job pending
    -- A concurrent save may already have consumed the job. A hint is never
    -- used as the source of a publication and can be safely collected later.
    try
      let hint ← closingPath target pending.sessionId pending.turnId
      writeJson hint (pending.sessionId,pending.turnId)
      if !(← job.pathExists) then removeIfExists hint
    catch err => IO.eprintln s!"Eggshell retained a closed turn without a lookup hint: {err}"
  removeIfExists files.pending

/-- A crash between receipt commit and checkpoint admission must still be
discoverable when the original chat has ended. Only identifiers are queued. -/
def capturePath (files : SessionFiles) (turn useId : String) : System.FilePath :=
  files.directory / "captures" / (Synapses.Index.contentKey (turn,useId) ++ ".json")

def recoverCapture (files : SessionFiles) (session : String) (path : System.FilePath) : IO Unit := do
  let some (turn,useId) ← (readJson? path : IO (Option (String × String))) | return
  unless path == capturePath files turn useId do throw (IO.userError "receipt intent identity mismatch")
  let active ← (readJson? files.pending pendingJsonDefaults : IO (Option PendingTurn))
  let some owner ← (if active.any (·.turnId == turn) then pure active else readClosedTurn? files turn)
    | throw (IO.userError "receipt intent has no owner")
  unless owner.sessionId == session && owner.write.isSome do throw (IO.userError "invalid receipt destination")
  let some (native,version) ← readNativeTool? (toolReceiptPath files turn useId) | return
  unless native.useId == useId do throw (IO.userError "receipt intent and native result differ")
  let tool ← attachCertificate files turn native version
  let paths := (Json.parse tool.input).toOption.map
    (SourceObservation.targets (System.FilePath.mk owner.cwd) tool.name) |>.getD []
  queueCheckpoint files {owner with tools := [tool], inFlight := [], finalMessage := none, closed := false, sources := paths.map (fun name => ⟨name,none⟩)}
  removeIfExists path

/-- The journal is authoritative for observed events even if the native hook
    exits between recording a receipt and registering its save. This cursor is
    only an optimization: restarting a manager safely replays all receipts. -/
def reconcileToolReceipts (session : String) (files : SessionFiles)
    (cursor : IO.Ref (String × Std.HashSet String)) : IO Unit := do
  let pending ← withSession session fun files => do
    let some state ← readState? files | return none
    if !state.enabled then return none
    readPendingBase? files
  let some pending := pending | return
  unless pending.write.isSome do return
  let (turn, seen) ← cursor.get
  let mut seen := if turn == pending.turnId then seen else {}
  let directory := toolDirectory files pending.turnId
  if ← directory.pathExists then
    for entry in ← directory.readDir do
      if !entry.fileName.endsWith ".json" || seen.contains entry.fileName then continue
      try
        if let some (native, version) ← readNativeTool? entry.path then
          let tool ← attachCertificate files pending.turnId native version
          let paths := (Json.parse tool.input).toOption.map
            (SourceObservation.targets (System.FilePath.mk pending.cwd) tool.name) |>.getD []
          queueCheckpoint files {pending with tools := [tool], sources := paths.map (fun relative => ⟨relative, none⟩), inFlight := [], finalMessage := none, closed := false}
          seen := seen.insert entry.fileName
          cursor.set (pending.turnId, seen)
      catch error => IO.eprintln s!"Eggshell retained an unqueued tool receipt: {error}"

/-- An attempted entry, including one whose worker timed out, goes to the
back of the next sweep. This hint never acknowledges a queued record. -/
def rotateFiles (entries : List IO.FS.DirEntry) (cursor : System.FilePath) :
    IO (List IO.FS.DirEntry) := do
  let after ← try readBoundedJson cursor 4096 (α := String) catch _ => pure ""
  let ordered := entries.mergeSort (fun a b => a.path.toString ≤ b.path.toString)
  let (front,back) := ordered.partition (fun e => after < e.path.toString)
  return front ++ back

/-- Saving is isolated from search and never holds the session state lock. -/
def flushDeferred (session : String) (deadline : Nat)
    (cursor : Option (IO.Ref (String × Std.HashSet String)) := none) : IO Unit := do
  let files ← sessionFiles session
  try Persistence.withLockWithin (files.directory / "save") 0 do
    try
      if let some cursor := cursor then reconcileToolReceipts session files cursor
      let mut entries := []
      for name in ["deferred", "checkpoints", "captures"] do
        let directory := files.directory / name
        if ← directory.pathExists then entries := entries ++ (← directory.readDir).toList
      let position := files.directory / "save.position"
      entries := entries.filter (·.fileName.endsWith ".json")
      if entries.isEmpty then return
      for entry in (← rotateFiles entries position).take 8 do
        if (← IO.monoMsNow) ≥ deadline then return
        let state ← withSession session fun files => readState? files
        if state.any (! ·.enabled) then return
        if entries.length > 1 then writeJson position entry.path.toString
        if entry.path.parent == some (files.directory / "captures") then
          try recoverCapture files session entry.path
          catch error => IO.eprintln s!"Eggshell retained an interrupted native result: {error}"
          continue
        let payload := Json.mkObj [("session", session), ("path", entry.path.toString)]
        let some result ← Worker.exchange session "save" payload deadline | return
        let .ok _saved := NativePublication.SaveReply.check? result |
          IO.eprintln s!"Eggshell retained uncommitted work in {session} from {entry.path}: {result.compress}"
          continue
        -- Source persistence acknowledges no delivery to a model context.
        -- Only native observation or a separate delivery ACK may add such claims.
    finally Worker.retireIdle session "save"
  catch error => IO.eprintln s!"Eggshell retained queued work: {error}"

/-- An automatic reader may borrow the checked project views used by search.
Native journal targets are drained independently of the numerical index, so a
private journal checkpoint does not decide whether a project view is reusable.
Pending index tickets and repair debt still require their own maintenance. -/
def readerPrepared (snapshot : DB.PageMap.Snapshot) (target : IndexTarget) (hasTickets : Bool) : IO Bool := do
  if hasTickets || target.storage != .user || target.owner != DB.Sidecar.Owner.ofSnapshot snapshot then return false
  try
    if ← Synapses.Build.required snapshot .database then return false
    if (← indexWorkspace? target).isSome && (← Synapses.ObservedOperationCache.shared? snapshot).isNone then
      return false
    return !(← Warm.required {target with storage := .database} snapshot)
  catch _ => return false

def indexDrainBudgetMs : Nat := 60000

def withIndexDrainClaim (path : System.FilePath) (action : IO α) : IO (Option α) :=
  DB.Sidecar.claim? path action

def indexDrainDirectory : IO System.FilePath := do
  let root ← dataRoot
  Persistence.rejectSymlinkAncestors root
  Persistence.privateDirectory root
  DB.Sidecar.childDirectory root "index-drain"

theorem index_drain_storage_disjoint (database : String) :
    indexDrainName database .database ≠ indexDrainName database .user := by
  intro equal
  have first := congrArg (fun name : String => name.toList.take 3) equal
  simp only [indexDrainName, String.toList_append] at first
  rw [List.take_append_of_le_length (by decide : 3 ≤ ("project-" : String).toList.length),
      List.take_append_of_le_length (by decide : 3 ≤ ("private-" : String).toList.length)] at first
  exact (by decide : ("project-" : String).toList.take 3 ≠ ("private-" : String).toList.take 3) first

/-- Admission belongs to background preparation. A busy project does not
prevent another chat from preparing a different project. Two installation
permits bound resident index heaps, including while a worker is reaped. -/
def runIndexJob (directory : System.FilePath) (session : String)
    (deadline : Nat) (payload : Json) : IO (Option Json) := do
  for permit in List.finRange 2 do
    if (← IO.monoMsNow) ≥ deadline then return none
    let reply ← withIndexDrainClaim (directory / s!"worker-{permit.val}") do
      try Worker.exchange session "index" payload deadline
      finally Worker.retireIdle session "index"
    if let some reply := reply then return reply
  return none

def recentIndexWork (now : Option Nat) (modified : IO.FS.SystemTime) : Bool :=
  let millis := modified.sec * 1000 + Int.ofNat (modified.nsec.toNat / 1000000)
  (ObservationAge.assess now (some millis.toNat) indexDrainBudgetMs).status == .recent

def publisherOwns (snapshot : DB.PageMap.Snapshot) : IO Bool := do
  let path := snapshot.directory / "publisher.guard"
  if (← FileSystem.regularMetadata? path).isNone then return false
  let owner ← FileSystem.openRead path.toString
  if !(← FileSystem.tryReadLock owner false) then return true
  FileSystem.unlockRead owner
  return false

/-- A live publisher with recent preparation keeps serving the shared lane
even with older tickets queued. When progress expires, the reader can use
its own lane. A released publisher lease permits immediate recovery. -/
def sharedPreparationInProgress (snapshot : DB.PageMap.Snapshot) (target : IndexTarget) : IO Bool := do
  if target.storage != .user then return false
  let _ :: "search-provider" :: _ := target.command | return false
  let shared := {target with storage := .database}
  let reference := (← indexRegistry) / (shared.key ++ ".json")
  let some metadata ← FileSystem.regularMetadata? (snapshot.directory / "head") | return false
  let now ← ObservationAge.now
  unless ← reference.pathExists do return false
  unless (← readBoundedJson reference 65536 : IndexTarget) == shared do return false
  unless ← publisherOwns snapshot do return false
  let checkpoint ← Warm.checkpointPath shared snapshot
  if let some ready ← FileSystem.regularMetadata? checkpoint then
    if recentIndexWork now ready.modified then return true
  unless recentIndexWork now metadata.modified do return false
  let directory ← shared.indexes snapshot
  if !(← directory.pathExists) then return true
  for entry in ← directory.readDir do
    if !entry.fileName.endsWith ".json" then continue
    let some ticket ← FileSystem.regularMetadata? entry.path | continue
    if !recentIndexWork now ticket.modified then return false
  return true

def drainIndexSnapshot (directory : System.FilePath) (worker : String) (deadline : Nat)
    (target : IndexTarget) (snapshot : DB.PageMap.Snapshot) : IO Unit := do
  -- Publisher and managers may have distinct private data roots. Coordinate
  -- shared preparation beside the writable DB, independent of the source writer.
  let sidecar ← DB.Sidecar.prepare target.owner target.storage
  discard <| withIndexDrainClaim (sidecar.directory / indexDrainName snapshot.head.identity target.storage) do
    -- This file is shared by all background drainers for this DB and provider.
    let retry := sidecar.directory / (target.key ++ ".retry")
    let pause ← try readBoundedJson retry 256 (α := Nat × Nat) catch _ => pure (0,0)
    let clock := (← ObservationAge.now).getD 0
    if clock < pause.2 && pause.2 ≤ clock+60000 then return
    let lane ← target.indexes snapshot
    let entries ← if ← lane.pathExists then lane.readDir else pure #[]
    let position := sidecar.directory / (target.key ++ ".position")
    let entries ← rotateFiles (entries.toList.filter (·.fileName.endsWith ".json")) position
    if ← readerPrepared snapshot target (!entries.isEmpty) then return
    if entries.isEmpty && (← try sharedPreparationInProgress snapshot target catch _ => pure false) then return
    let warm ← Warm.required target snapshot
    let synapses := (← Synapses.Build.required snapshot target.storage) || (← Synapses.Journal.required snapshot target.storage)
    if entries.isEmpty && !warm && !synapses then return
    if let some last := entries[7]? then
      if entries.length > 8 then writeJson position last.path.toString
    let payload := Json.mkObj [("target", toJson target), ("warm", toJson warm),
      ("paths", toJson (entries.take 8 |>.map (·.path.toString)))]
    if let some result ← runIndexJob directory worker deadline payload then
      if result.getObjValD "serviceUnavailable" == toJson true then
        let delay := min 60000 (max 1000 (pause.1*2))
        writeJson retry (delay,(← ObservationAge.now).getD clock + delay)
      else removeIfExists retry
      unless (fromJson? result : Except String Nat).isOk do
        IO.eprintln s!"Eggshell retained unindexed published work: {result.compress}"

def drainIndexTarget (directory : System.FilePath) (session : String) (deadline : Nat)
    (reference : System.FilePath) (target : IndexTarget) : IO Unit := do
  let snapshot ← DB.PageMap.open? (.mk target.owner.directory)
  let some snapshot := snapshot | do
    removeIfExists reference
    return
  if snapshot.head.identity != target.owner.database then
    removeIfExists reference
    return
  DB.Sidecar.observe snapshot
  if target.storage == .database then
    let files ← sessionFiles session
    if let some pending ← readPendingBase? files then
      unless pending.write.any (fun path =>
          (System.FilePath.mk path).normalize == (System.FilePath.mk target.owner.directory).normalize) do
        return
  drainIndexSnapshot directory session deadline target snapshot

def drainRegisteredIndexes (directory : System.FilePath) (session : String) (deadline : Nat)
    (targets : List (System.FilePath × IndexTarget)) : IO Unit := do
  let (shared, readers) := targets.partition (fun entry => entry.2.storage == .database)
  for (reference, target) in shared ++ readers do
    if (← IO.monoMsNow) ≥ deadline then return
    try drainIndexTarget directory session deadline reference target
    catch error => IO.eprintln s!"Eggshell retained DB index work: {error}"

def drainSynapticTargets (directory : System.FilePath) (session : String) (deadline : Nat)
    (projectIndexes : Std.HashSet DB.Sidecar.Owner) : IO Unit := do
  for (reference, target) in ← Synapses.Journal.targets do
    if (← IO.monoMsNow) ≥ deadline then return
    try
      let some source ← DB.PageMap.open? (.mk target.owner.directory) | do
        removeIfExists reference
        continue
      if source.head.identity != target.owner.database then
        removeIfExists reference
        continue
      if target.storage == .database then
        -- The publisher's ordinary index pass includes replay for this lane.
        -- Separate session jobs can otherwise keep it from preparing its cut.
        if projectIndexes.contains target.owner && (← publisherOwns source) then continue
        let files ← sessionFiles session
        if let some pending ← readPendingBase? files then
          unless pending.write.any (fun path => (System.FilePath.mk path).normalize ==
              (System.FilePath.mk target.owner.directory).normalize) do continue
      let sidecar ← DB.Sidecar.prepare target.owner target.storage
      discard <| withIndexDrainClaim (sidecar.directory / indexDrainName source.head.identity target.storage) do
        unless ← Synapses.Journal.required source target.storage do return
        let payload := Json.mkObj [("kind", toJson "synapses"), ("target", toJson target)]
        let reply ← runIndexJob directory session deadline payload
        if reply.any (fun json => !(fromJson? json : Except String Synapses.Journal.Result).isOk) then
          IO.eprintln "Eggshell retained native synaptic index work"
    catch error => IO.eprintln s!"Eggshell retained native synaptic index work: {error}"

def flushIndexWork (session : String) (deadline : Nat) : IO Unit := do
  -- Current configuration discovers portable work at a new DB location.
  -- This optional discovery cannot prevent draining already registered DBs.
  let files ← sessionFiles session
  try
    if let some pending ← (readJson? files.pending pendingJsonDefaults : IO (Option PendingTurn)) then
      if let some command := pending.semanticMatcher then
        for path in (pending.read ++ pending.write.toList).eraseDups do
          if let some snapshot ← DB.PageMap.open? (.mk path) then
            let _ ← registerIndexTarget snapshot command (pending.write == some path)
            pure ()
  catch error => IO.eprintln s!"Eggshell retained undiscovered DB work: {error}"
  let directory ← indexDrainDirectory
  try
    discard <| withIndexDrainClaim (directory / "collect")
      (DB.Sidecar.collect (min deadline ((← IO.monoMsNow) + 50)))
  catch error => IO.eprintln s!"Eggshell retained private caches: {error}"
  let targets ← registeredIndexTargets
  drainRegisteredIndexes directory session deadline targets
  let projectIndexes := targets.foldl (fun owners (_, target) =>
    if target.storage == .database then owners.insert target.owner else owners)
    ({} : Std.HashSet DB.Sidecar.Owner)
  drainSynapticTargets directory session deadline projectIndexes

/-- Installation-wide discovery survives chats. Admission never acquires the
graph writer or a session state lock. -/
def flushIndexes (session : String) (deadline : Nat) : IO Unit := do
  try flushIndexWork session deadline
  catch error => IO.eprintln s!"Eggshell retained index tickets: {error}"

def acceptOffer (state : ThreadState) (turn : String) (now : Nat)
    (offer : DeliveryOffer) : ThreadState :=
  if state.enabled && offer.stamp.accepts turn state.epoch now then
    { (addDeliveredGraphs state offer.graphs) with
      lastHandoff := offer.text, lastReason := offer.reason, lastSearch := offer.search }
  else state

theorem rejected_offer_changes_nothing (state : ThreadState) (turn : String)
    (now : Nat) (offer : DeliveryOffer)
    (rejected : offer.stamp.accepts turn state.epoch now = false) :
    acceptOffer state turn now offer = state := by
  simp [acceptOffer, rejected]

theorem disabled_memory_rejects_delivery (state : ThreadState) (turn : String)
    (now : Nat) (offer : DeliveryOffer) (disabled : state.enabled = false) :
    acceptOffer state turn now offer = state := by
  simp [acceptOffer, disabled]

def acknowledge (session id : String) : IO Bool := withSession session fun files => do
  let some state ← readState? files | return false
  let some pending ← readPendingBase? files | return false
  let now ← IO.monoMsNow
  let some offer := state.offers.find? (·.id == id) | return false
  if !(state.enabled && offer.stamp.accepts pending.turnId state.epoch now) then
    Synapses.Live.unconfirmed files
  let state := { state with offers := state.offers.filter (·.id != id) }
  writeJson files.state (acceptOffer state pending.turnId now offer)
  pure (state.enabled && offer.stamp.accepts pending.turnId state.epoch now)

/-- Semantic discovery gets the first window; DB delivery retains the rest. -/
def semanticSearchBudgetMs : Nat := 15000

def semanticSearchDeadline (now deadline : Nat) : Nat :=
  min deadline (now + min semanticSearchBudgetMs ((deadline - now) / 2))

theorem semantic_deadline_preserves_upstream (now deadline : Nat) :
    semanticSearchDeadline now deadline ≤ deadline := Nat.min_le_left _ _

theorem semantic_deadline_reserves_fallback (now deadline : Nat) :
    semanticSearchDeadline now deadline ≤ now + (deadline - now) / 2 := by
  exact Nat.le_trans (Nat.min_le_right _ _) (Nat.add_le_add_left (Nat.min_le_right _ _) _)


/-- Once checked nominations are ready, status uses the same overall deadline
as the transport. A later pending result is not a discovery timeout. -/
def configuredSearchDeadline (finishReady ready : Bool) (phaseDeadline deadline : Nat) : Nat :=
  if finishReady && ready then deadline else min phaseDeadline deadline

theorem configured_deadline_preserves_upstream (finishReady ready : Bool)
    (phaseDeadline deadline : Nat) :
    configuredSearchDeadline finishReady ready phaseDeadline deadline ≤ deadline := by
  unfold configuredSearchDeadline
  split
  · exact Nat.le_refl _
  · exact Nat.min_le_right _ _

def searchIncomplete (reply : Option Json) : Bool :=
  match reply with
  | none => true
  | some json => match (fromJson? json : Except String (Option Handoff)) with
    | .error _ => true
    | .ok none => false
    | .ok (some handoff) => handoff.reason == "search-incomplete"

def incompleteSemanticStatus (reply : Option Json) (now deadline : Nat) : SemanticSearchStatus :=
  if now ≥ deadline then .timedOut else
    match reply with
    | none => .failed
    | some json => match (fromJson? json : Except String (Option Handoff)) with
      | .ok (some handoff) => if handoff.reason == "search-incomplete" then .pending else .failed
      | _ => .failed

/-- A valid empty worker reply adds no memory or completion authority. Retain
the observed search status even when its fallback has no new body to publish. -/
def emptySearchResult (trace : SearchTrace) : Handoff := {
  text := "", reason := "no-new-memory"
  deliveredGraphs := [], completed := 0, advisory := 0, localUnions := 0
  coveredFragments := [], blocksCurrent := false, search := some trace }

theorem empty_search_has_no_authority (trace : SearchTrace) :
    (emptySearchResult trace).text = "" ∧
    (emptySearchResult trace).deliveredGraphs = [] ∧
    (emptySearchResult trace).completed = 0 ∧
    (emptySearchResult trace).localUnions = 0 ∧
    (emptySearchResult trace).coveredFragments = [] ∧
    (emptySearchResult trace).blocksCurrent = false := by
  exact ⟨rfl,rfl,rfl,rfl,rfl,rfl⟩

theorem empty_search_preserves_status (trace : SearchTrace) :
    (emptySearchResult trace).search = some trace := rfl

/-- Constant metadata per DB, never a scan or embedding job in the hook.
The registry retains unavailable indexes. Actual numerical cache observations
persist typed private repair debt; a deadline never invalidates a checkpoint. -/
def requestBackgroundWarm (pending : PendingTurn) (deadline : Nat) : IO Nat := do
  let some command := pending.semanticMatcher | return 0
  let _ :: "search-provider" :: _ := command | return 0
  let mut count := 0
  for path in pending.read.eraseDups do
    if (← IO.monoMsNow) ≥ deadline then break
    try
      if let some snapshot ← DB.PageMap.open? (.mk path) then
        let _ ← registerIndexTarget snapshot command (pending.write == some path)
        -- Retain a background re-evaluation request. Do not inspect complete
        -- prepared domains or invalidate a checkpoint on the foreground path.
        count := count + 1
    catch error => IO.eprintln s!"Eggshell retained an unavailable warm target: {error}"
  pure count

namespace FinalAdvisoryLayout

open Synapses

def remainingLocations (offered printed : Array Range) : Array Range :=
  offered.filter fun range => !printed.any (·.contains range)

theorem omitted_location_is_printed (offered printed : Array Range) (range : Range)
    (offeredRange : range ∈ offered) (omitted : range ∉ remainingLocations offered printed) :
    ∃ displayed ∈ printed, displayed.contains range = true := by
  cases found : printed.any (·.contains range) with
  | true => exact Array.any_eq_true'.mp found
  | false =>
    exact (omitted (Array.mem_filter.mpr ⟨offeredRange, by simp [found]⟩)).elim

def catalogHeader := "\nSAVED SOURCE POSITIONS\nPositions alone are not delivered code; CODE blocks contain the delivered rows.\n"
def catalogFooter := "\nEND SAVED SOURCE POSITIONS\n"

/-- Only canonical position records covered by a complete displayed run can
be omitted. The other locator section and all evidence parts stay intact. -/
def compactLocations (printed : Array Range) (text : String) : String := Id.run do
  let [leading,catalog] := text.splitOn catalogHeader | return text
  let [records,suffix] := catalog.splitOn catalogFooter | return text
  let .ok groups := (records.splitOn "\n").mapM (fun row =>
    Json.parse row >>= fromJson? (α := CanonicalSource.Delivery.Locations.Group)) | return text
  let ranges := (CanonicalSource.Delivery.Locations.expand groups).toArray
  unless ranges.all (·.valid) &&
      CanonicalSource.Delivery.renderLocators ranges true == catalogHeader ++ catalog do return text
  return leading ++ CanonicalSource.Delivery.renderLocators (remainingLocations ranges printed) true ++ suffix

def compactStatusLine (line : String) : Option String := do
  let raw ← line.dropPrefix? "  GRAPH "
  let [owner,_] := raw.toString.splitOn ": " | none
  let original := line ++ "\n"
  if original == ownerStatusDescription owner true false then some (ownerStatusDescription owner true false .table)
  else if original == ownerStatusDescription owner false true then some (ownerStatusDescription owner false true .table)
  else none

/-- Shorten only a complete, already bounded table of source verdicts. -/
def compactStatuses (header : String) : String := Id.run do
  let [leading,rest] := header.splitOn ownerStatusHeader | return header
  let [rows,suffix] := rest.splitOn ownerStatusFooter | return header
  unless rows.endsWith "\n" do return header
  let some compact := ((rows.splitOn "\n").dropLast).mapM compactStatusLine | return header
  return leading ++ OwnerStatusFormat.header .table ++ String.join compact ++ ownerStatusFooter ++ suffix

def compact (packet : DeliveryPacket) : DeliveryPacket :=
  let printed := CanonicalSource.Delivery.locatorRanges packet.sharedRows
  {packet with
    header := compactStatuses packet.header
    frames := if printed.isEmpty then packet.frames else
      packet.frames.map fun frame => {frame with text := compactLocations printed frame.text}
    continueRows := packet.joinShared || packet.continueRows
    groupReads := packet.joinShared || packet.groupReads}

theorem compact_keeps_selected_parts (packet : DeliveryPacket) :
    (compact packet).parts = packet.parts := rfl

def apply (handoff : Handoff) : Handoff := Id.run do
  let some packet := handoff.packet | return handoff
  if handoff.blocksCurrent || handoff.completed != 0 || handoff.controlDeltaChars != 0 then return handoff
  let packet := compact packet
  let text := packet.render
  if text.length < handoff.text.length && text.utf8ByteSize < handoff.text.utf8ByteSize then
    return {handoff with text, packet := some packet}
  return handoff

end FinalAdvisoryLayout

/-- Search results become offers only after checking the current turn and epoch. -/
def deliverForWork (input : Json) (pending : PendingTurn) (work : String)
    (enforce : Bool) (evidenceText : Option String := none) (staged : Bool := false)
    (expectedEpoch : Option Nat := none) :
    IO (Option Handoff) := do
  let session := pending.sessionId
  let deadline ← hookDeadline input
  let snapshot ← withHookSession input session fun files => do
    let some state ← readState? files | return none
    let some current ← readPendingBase? files | return none
    if !state.enabled || current.turnId != pending.turnId || (current.closed || current.finalMessage.isSome) then
      return none
    if expectedEpoch.any (· != state.epoch) then return none
    if pending.projection == .none || pending.read.isEmpty then return none
    writeJson files.state {state with searchStarted := true}
    pure (some state)
  let some initial := snapshot | return none
  let stamp : RequestStamp := { turn := pending.turnId, epoch := initial.epoch, deadline }
  let route : SearchRoute := if enforce && evidenceText.isNone then .operation else .configured
  let query : Worker.Search := {
    pending, state := initial, work, enforce, evidence := evidenceText, staged, deadline, route
    receipt := optionalString input "_eggshell_receipt" }
  let semantic := route == .configured && pending.projection == .automatic &&
    pending.semanticMatcher.isSome && evidenceText.isNone
  let started ← IO.monoMsNow
  let searchEnd := if semantic then deadline - min 750 ((deadline-started)/8) else deadline
  let query := {query with deadline := searchEnd}
  let firstDeadline := if semantic then semanticSearchDeadline started searchEnd else deadline
  let standby ← IO.mkRef (none : Option Handoff)
  let readyAt ← IO.mkRef (none : Option Nat)
  let policy : Worker.SearchPolicy := {
    identity := query.identity
    finishReady := semantic
    onStandby := fun h => standby.set (some h)
    onReady := fun now => do
      if (← readyAt.get).isNone then readyAt.set (some now) }
  let first ← Worker.exchange session "search" (toJson query) firstDeadline (some policy)
  let observed ← IO.monoMsNow
  let finishDeadline := configuredSearchDeadline policy.finishReady (← readyAt.get).isSome firstDeadline searchEnd
  let (result, trace) ← if semantic && searchIncomplete first then do
      let backup ← standby.get
      -- Wake durable background repair without spending the fallback window on indexing.
      let warmRequests ← requestBackgroundWarm pending
        (min searchEnd (observed + min 50 ((searchEnd-observed)/8)))
      let lexicalStarted ← IO.monoMsNow
      let result ← match backup with
        | some h => pure (some (toJson (some h)))
        | none =>
          let lexical := {query with route := .lexical}
          Worker.exchange session "search" (toJson lexical) searchEnd (some {identity := lexical.identity})
      let trace : SearchTrace := {
        semantic := incompleteSemanticStatus first observed finishDeadline, route := .lexical
        semanticMs := observed - started, lexicalMs := (← IO.monoMsNow) - lexicalStarted
        warmMs := lexicalStarted - observed, warmRequests }
      pure (result, trace)
    else do
      let trace : SearchTrace := {
        semantic := if semantic then .completed else .notRequested, route
        semanticMs := if semantic then observed - started else 0
        lexicalMs := if semantic || route == .operation then 0 else observed - started }
      pure (first, trace)
  let compactAdvisory := !enforce && (optionalString input "hook_event_name") == some "UserPromptSubmit"
  let (handoff, disposition) ← withHookSession input session fun files => do
    let some state ← readState? files | return (none, "missing-state")
    let some current ← readPendingBase? files | return (none, "missing-turn")
    let now ← IO.monoMsNow
    if !state.enabled then return (none, "disabled")
    if current.closed || current.finalMessage.isSome then return (none, "closed-turn")
    match Worker.SearchDelivery.ofReply stamp current.turnId state.epoch now
        pending.handoffChars result with
    | .obsolete => return (none, "obsolete")
    | .empty _ => return (some (emptySearchResult trace), "empty")
    | .incomplete _ _ => return (some {pendingSearch with search := some trace}, "incomplete")
    | .found _ handoff _ _ => do
        -- Linearize only publication, never the search or semantic matcher.
        -- Concurrent offers subtract the same original ranges under this short lock.
        let some reconciled := handoff.reconcileDelivery
            (state.deliveryClaims current.turnId now) pending.handoffChars Config.nativeHandoffBytes |
          return (none, "reconciled-empty")
        let handoff := if compactAdvisory then FinalAdvisoryLayout.apply reconciled.handoff else reconciled.handoff
        let handoff := {handoff with search := some trace}
        let checkpoints := handoff.sourceCheckpoints.map (·.key)
        let id := (optionalString input "_eggshell_receipt").getD "direct"
        let offer : DeliveryOffer := {
          id, stamp, graphs := handoff.deliveredGraphs, text := handoff.text
          reason := handoff.reason, search := handoff.search }
        if state.offers.any (fun previous => previous.id == id ||
            !previous.stamp.accepts current.turnId state.epoch now) || state.offers.length ≥ 15 then
          Synapses.Live.unconfirmed files
        writeJson files.state {
          (addDeliveredGraphs state checkpoints) with
          offers := offer :: (state.offers.filter fun (offer : DeliveryOffer) =>
            offer.id != id && offer.stamp.accepts current.turnId state.epoch now).take 15 }
        pure (some handoff, "offered")
  Receipt.observe (optionalString input "_eggshell_receipt") "search" (Json.mkObj [
    ("turn", toJson pending.turnId), ("epoch", toJson initial.epoch),
    ("deadlineMs", toJson deadline), ("initialSearch", toJson (!initial.searchStarted)),
    ("semanticDeadlineMs", toJson firstDeadline), ("searchStartedMs", toJson started),
    ("semanticReadyMs", toJson (← readyAt.get)),
    ("semanticFinishDeadlineMs", toJson finishDeadline), ("standbyPrepared", toJson (← standby.get).isSome),
    ("finishReadyWithinHook", toJson policy.finishReady),
    ("trace", toJson trace), ("disposition", toJson disposition),
    ("reason", toJson (handoff.map (·.reason))),
    ("completed", toJson (handoff.map (·.completed))),
    ("localUnions", toJson (handoff.map (·.localUnions))),
    ("equalityOrigin", if handoff.any (fun h => h.completed > 0 || h.blocksCurrent) then
      Json.mkObj [("status", toJson (if handoff.any (·.equalitySelection.isSome) then "partial" else "untracked")),
        ("selection", toJson (handoff.bind (·.equalitySelection))),
        ("deliveryAncestry", toJson "untracked")]
      else Json.null)])
  pure handoff

def registerSession (input : Json) (session : String) : IO String := do
  let cwd := System.FilePath.mk ((optionalString input "cwd").getD ".")
  let config ← configFromHook input cwd
  let state ← withHookSession input session fun files => do
    let state ← readState? files
    if state.isNone then
      if let some config := config then
        let state := defaultState config
        writeJson files.state state
        return some state
    pure state
  let some config := config |
    return systemMessage "Eggshell memory is not configured for this project. Ask Codex: Set up Eggshell for this project."
  let some state := state | return emptyHook
  if !state.enabled then
    return systemMessage "Eggshell memory is off for this chat. Use !egg on only if you want to enable it."
  let selection ← IO.ofExcept (Config.resolve config state.profile)
  let mode := if selection.read.isEmpty && selection.write.isNone then "off"
    else if selection.write.isNone then "read-only" else "read/write"
  return systemMessage (s!"Eggshell session hook connected: memory {mode}, profile {state.profile}. " ++
    "Use !egg doctor to check setup; !egg graph shows context actually delivered.")

def sessionStart (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  let source := optionalString input "source"
  if source == some "compact" then
    let continuation ← withHookSession input session fun files => do
      let some state ← readState? files | return none
      if !state.enabled then return none
      let pending ← readPendingBase? files
      let resumed := pending.filter fun turn =>
        acceptsCompactionContinuation state turn (optionalString input "turn_id")
      let compacted := compactState state
      writeJson files.state compacted
      Synapses.Live.reset files
      return resumed.map (·, compacted.epoch)
    Worker.cancel session "search"
    let some (pending,epoch) := continuation | return emptyHook
    let handoff ← deliverForWork input pending pending.prompt false
      (staged := true) (expectedEpoch := some epoch)
    let text := handoff.map (·.text) |>.getD ""
    return withSearchNotice handoff (if text.isEmpty then emptyHook else hookContext "SessionStart" text)
  if source == some "clear" then
    withHookSession input session fun files => do
      if let some pending ← readPendingBase? files then deferPending files pending
      if let some state ← readState? files then writeJson files.state (clearContext state)
      Synapses.Live.reset files
    Worker.cancel session "search"
  registerSession input session

/-- Planning frontiers and operation checkpoints belong to one request.
Acknowledged content remains visible until the context is compacted. -/
def promptClaims (delivered : List String) : List String :=
  delivered.filter fun key => !key.startsWith "a:" && !key.startsWith "p:" && !key.startsWith "d:"

theorem prompt_preserves_claim (delivered : List String) (key : String)
    (visible : key ∈ delivered)
    (persistent : (!key.startsWith "a:" && !key.startsWith "p:" && !key.startsWith "d:") = true) :
    key ∈ promptClaims delivered := by
  exact List.mem_filter.mpr ⟨visible, persistent⟩

def isClosingTurn (pending : PendingTurn) (target session turn : String) : Bool :=
  pending.closed && pending.write == some target && pending.sessionId == session && pending.turnId == turn

theorem closing_turn_matches_authority (pending : PendingTurn) (target session turn : String)
    (h : isClosingTurn pending target session turn = true) :
    pending.closed = true ∧ pending.write = some target ∧ pending.sessionId = session ∧ pending.turnId = turn := by
  simpa [isClosingTurn, Bool.and_eq_true, and_assoc] using h

/-- Join only the writer of a specific sealed turn. Never take a reader's
    state lock or wait for derived indexes. A late reply still belongs to
    the save worker. It must not be cancelled by a caller's time budget. -/
def publishClosing (target session turn : String) (deadline : Nat) : IO Unit := do
  let files ← sessionFiles session
  let job := deferredTurnPath files turn
  let hint ← closingPath target session turn
  if !(← job.pathExists) then
    removeIfExists hint
    return
  Persistence.withLockUntil (files.directory / "save") deadline do
    let some pending ← (readJson? job pendingJsonDefaults : IO (Option PendingTurn)) | return
    unless isClosingTurn pending target session turn do return
    let state ← (readJson? files.state stateJsonDefaults : IO (Option ThreadState))
    unless state.any (·.enabled) do return
    if (← IO.monoMsNow) ≥ deadline then return
    let payload := Json.mkObj [("session", toJson session), ("path", toJson job.toString)]
    try
      discard <| Worker.exchange session "save" payload deadline
    finally Worker.retireIdle session "save"

/-- The queue only exists for unfinished publications in this user's data
    root. One shared deadline covers all selected DBs, even on a busy host. -/
def finishClosing (input : Json) (targets : List String)
    (own : Option (String × String) := none) : IO Unit := do
  if targets.isEmpty then return
  let deadline := (← hookDeadline input 1500) - 100
  let mut jobs := #[]
  for target in targets do
    if (← IO.monoMsNow) ≥ deadline then break
    if let some (session,turn) := own then
      jobs := jobs.push (target,session,turn)
    else
      let directory ← closingDirectory target
      unless ← directory.pathExists do continue
      let entries ← try
        Persistence.rejectSymlinkAncestors directory
        directory.readDir
        catch _ => pure #[]
      for entry in entries do
        if (← IO.monoMsNow) ≥ deadline then break
        if !entry.fileName.endsWith ".json" then continue
        let some (session,turn) ← (try
          Persistence.rejectSymlinkAncestors entry.path
          some <$> readBoundedJson entry.path 4096 (α := String × String)
          catch _ => pure none) | continue
        unless entry.path == (← closingPath target session turn) do continue
        jobs := jobs.push (target,session,turn)
  if jobs.isEmpty then return
  let task ← IO.asTask (do
    for (target,session,turn) in jobs do
      if (← IO.monoMsNow) ≥ deadline then break
      try publishClosing target session turn deadline
      catch err => IO.eprintln s!"Eggshell retained pending publication: {err}") .dedicated
  let completed ← Worker.awaitUntil task deadline
  Receipt.observe (optionalString input "_eggshell_receipt") "closing" (Json.mkObj [
    ("visits", toJson jobs.size), ("finishedVisit", toJson completed.isSome)])

def userPromptSubmit (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  let turn ← IO.ofExcept (requiredString input "turn_id")
  let cwd := System.FilePath.mk (← IO.ofExcept (requiredString input "cwd"))
  let prompt ← IO.ofExcept (requiredString input "prompt")
  let some config ← configFromHook input cwd | return emptyHook
  let prepared ← withHookSession input session fun files => do
    let mut state := (← readState? files).getD (defaultState config)
    if !state.enabled then return none
    let skip := files.directory / "ignored" / ((toolDirectory files turn).fileName.getD "")
    if ← skip.pathExists then return none
    if let some pending ← readPendingBase? files then
      if pending.turnId == turn then return none
      deferPending files pending
    let selection ← IO.ofExcept (Config.resolve config (state.nextProfile.getD state.profile))
    let pending : PendingTurn := {
      sessionId := session, turnId := turn, cwd := cwd.toString, prompt,
      profile := selection.label, semanticMatcher := selection.semanticMatcher,
      read := selection.read.map (·.path.toString), write := selection.write.map (·.path.toString),
      handoffChars := selection.handoffChars, localUnion := selection.localUnion,
      projection := state.nextProjection.getD .automatic }
    state := { state with
      epoch := state.epoch + 1
      offers := []
      deliveredGraphs := promptClaims state.deliveredGraphs,
      nextProfile := none, nextProjection := none }
    -- Retain only an opaque turn identifier so repeated hooks cannot start
    -- capturing after consuming a single-turn opt-out.
    if selection.read.isEmpty && selection.write.isNone then
      FileSystem.immutableBytes skip ByteArray.empty
      writeJson files.state state
      return none
    writeJson files.state state
    writeJson files.pending pending
    pure (some pending)
  let some pending := prepared | return emptyHook
  Worker.cancel session "search"
  if pending.projection != .none then finishClosing input pending.read
  let handoff ← deliverForWork input pending prompt false
  let context := handoff.map (·.text) |>.getD ""
  pure <| withSearchNotice handoff (if context == "" then emptyHook else hookContext "UserPromptSubmit" context)

def toolFromHook (input : Json) (withResponse : Bool) : Except String ToolEvent := do
  pure {
    name := ← requiredString input "tool_name"
    useId := ← requiredString input "tool_use_id"
    input := jsonField input "tool_input"
    response := if withResponse then jsonField input "tool_response" else ""
  }

inductive PreToolState where
  | ignore
  | reserved (pending : PendingTurn)

inductive PostToolState where
  | ignore
  | completed (pending : PendingTurn)

def localSourceTool (name : String) : Bool :=
  Matcher.localShellTool name

/-- A path argument of an arbitrary MCP/provider does not establish that the
provider read a local file. Only literal local read/search commands supply
this adapter's dependency capture. Preserve directory fields for validation,
but obtain every file from the actual command, never unrelated extra fields. -/
def nativeSourceInput? (tool : ToolEvent) : Option Json := do
  if !localSourceTool tool.name then return ← none
  let input ← (Json.parse tool.input).toOption
  let command ← ((input.getObjValAs? String "cmd").toOption).orElse
    (fun _ => (input.getObjValAs? String "command").toOption)
  if (SourceEvidence.observedCommandFiles command).isEmpty then return ← none
  let directories := ["workdir", "cwd"].filterMap fun key =>
    (input.getObjVal? key).toOption.map (fun value => (key, value))
  pure (Json.mkObj (("command", toJson command) :: directories))

theorem unknown_native_source_input_rejected (tool : ToolEvent)
    (unknown : localSourceTool tool.name = false) : nativeSourceInput? tool = none := by
  simp [nativeSourceInput?, unknown]

def preToolUse (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  let turn ← IO.ofExcept (requiredString input "turn_id")
  let initial ← IO.ofExcept (toolFromHook input false)
  let files ← sessionFiles session
  -- Probe outside the session lock. This optional observation spends at most
  -- a small part of the native hook window; incomplete provenance has no
  -- authority and never prevents the requested operation from proceeding.
  let captured ← try
      let base ← (readJson? files.pending pendingJsonDefaults : IO (Option PendingTurn))
      match base with
      | some pending =>
          if pending.turnId != turn then pure none else do
            let some sourceInput := nativeSourceInput? initial | pure none
            let deadline ← hookDeadline input
            let capture ← SourceEvidence.capture (System.FilePath.mk pending.cwd)
              sourceInput (min deadline ((← IO.monoMsNow) + 250))
            pure (some (pending.cwd, capture))
      | none => pure none
    catch _ => pure none
  let tool := {initial with source := captured.map (·.2)}
  let preflight ← withHookSession input session fun files => do
    let some state ← readState? files |
      pure PreToolState.ignore
    if !state.enabled then
      do
        removeIfExists files.pending
        pure PreToolState.ignore
    else
      let some pending ← readPendingBase? files |
        pure PreToolState.ignore
      if pending.turnId != turn || (pending.closed || pending.finalMessage.isSome) then
        pure PreToolState.ignore
      else
        let tool := if captured.any (fun previous => previous.1 != pending.cwd) then
          {tool with source := none} else tool
        let reserved := reserveTool pending tool
        writeJson files.pending reserved
        Synapses.Live.start input files reserved state tool
        pure (.reserved reserved)
  match preflight with
  | .ignore => pure emptyHook
  | .reserved pending =>
      try
        let handoff ← deliverForWork input pending
          (canonicalToolWork tool) true none true
        if handoff.any (·.blocksCurrent) then
          withHookSession input session fun files => do
            if let some current ← readPendingBase? files then
              if current.turnId = turn then
                writeJson files.pending (cancelTool current tool.useId)
          let text := handoff.map (·.text) |>.getD ""
          let fragments := handoff.map (fun candidate =>
            candidate.coveredFragments)
            |>.getD [] |>.map fun fragment =>
            "- " ++ treeWork (.text fragment)
          let matched := if fragments.isEmpty then "" else
            "\n\nREMOVE ONLY THESE COMPLETED FRAGMENTS:\n" ++
              "\n".intercalate fragments ++
              "\nEVERY OTHER SUBCOMMAND, PATH, SYMBOL, RANGE, AND REQUESTED FACT REMAINS OPEN."
          let instruction :=
            "Eggshell found completed prior native Work before this operation ran. Replan " ++
            "the call to omit only the covered Work and issue any genuinely uncovered " ++
            "remainder. Do not repeat covered Work merely to verify, cite, narrow, " ++
            "reformat, or reconstruct it.\n\n" ++ evidenceGapGuidance
          pure <| withSearchNotice handoff (hookDeny (instruction ++ matched ++ "\n\n" ++
            (if text = "" then
              "The Outcome is already present in this native context; Eggshell did not resend it."
            else "Newly connected prior graph:\n\n" ++ text)))
        else
          let text := handoff.map (·.text) |>.getD ""
          pure <| withSearchNotice handoff (if text = "" then emptyHook else hookContext "PreToolUse" text)
      catch error =>
        withHookSession input session fun files => do
          if let some current ← readPendingBase? files then
            if current.turnId = turn then
              writeJson files.pending (cancelTool current tool.useId)
        throw error

/-- Retain the original read's certificate in both active and archived turns.
An existing companion is immutable; a new companion is sealed against the
pre-tool capture, never inferred from the command's output or a later hash. -/
def sealRecordedRead (pending : PendingTurn) (tool : ToolEvent) : IO ToolEvent := do
  if tool.source.isSome then return tool
  let previous := pending.inFlight.find? fun previous =>
    previous.useId == tool.useId && previous.name == tool.name &&
      canonicalJson previous.input == canonicalJson tool.input
  let source ← (previous.bind (·.source)).mapM fun capture => do
    let record ← SourceEvidence.sealCapture (System.FilePath.mk pending.cwd) capture ((← IO.monoMsNow) + 250)
    pure {capture with record}
  pure {tool with source}

theorem existing_read_certificate_retained (pending : PendingTurn) (tool : ToolEvent)
    (capture : SourceEvidence.Capture) (hasCertificate : tool.source = some capture) :
    sealRecordedRead pending tool = pure tool := by
  simp [sealRecordedRead, hasCertificate]

/-- Journal native results before contacting the manager or doing any search. -/
def captureTerminal (input : Json) : IO Unit := do
  if optionalString input "hook_event_name" != some "PostToolUse" then return
  let session ← IO.ofExcept (requiredString input "session_id")
  let turn ← IO.ofExcept (requiredString input "turn_id")
  let tool ← IO.ofExcept (toolFromHook input true)
  let files ← sessionFiles session
  let active ← (readJson? files.pending pendingJsonDefaults : IO (Option PendingTurn))
  let current := active.filter (·.turnId == turn)
  let some owner ← (if current.isSome then pure current else readClosedTurn? files turn) | return
  unless owner.sessionId == session && owner.profile != "off" do return
  let state ← try
    (readJson? files.state stateJsonDefaults : IO (Option ThreadState))
    catch error =>
      recordTool files turn tool
      throw error
  if state.any (! ·.enabled) then return
  let tool := (← recordedTool? files turn tool).getD tool
  let intent := capturePath files turn tool.useId
  if owner.write.isSome then writeJson intent (turn,tool.useId)
  recordTool files turn tool
  let tool ← sealRecordedRead owner tool
  if tool.source.isSome then recordTool files turn tool
  let paths := (Json.parse tool.input).toOption.map
    (SourceObservation.targets (System.FilePath.mk owner.cwd) tool.name) |>.getD []
  Worker.queueWritableCheckpoint files
    {owner with tools := [tool], inFlight := [], sources := paths.map (fun relative => ⟨relative, none⟩), finalMessage := none, closed := false}
  if owner.write.isSome then removeIfExists intent

def postToolUse (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  let turn ← IO.ofExcept (requiredString input "turn_id")
  let initial ← IO.ofExcept (toolFromHook input true)
  let files ← sessionFiles session
  let tool := (← recordedTool? files turn initial).getD initial
  let postflight ← withHookSession input session fun files => do
    let some state ← readState? files |
      pure PostToolState.ignore
    if state.enabled then
      let active ← readPendingBase? files
      let recorded ← if active.any (·.turnId == turn) then pure active else readClosedTurn? files turn
      if let some pending := recorded then
        Synapses.Live.finish input pending tool
    if !state.enabled then
      do
        removeIfExists files.pending
        pure PostToolState.ignore
    else
      let some pending ← readPendingBase? files |
        pure PostToolState.ignore
      if pending.turnId != turn || (pending.closed || pending.finalMessage.isSome) then
        pure PostToolState.ignore
      else
        recordTool files turn tool
        Worker.queueWritableCheckpoint files { pending with tools := [tool], inFlight := [] }
        let pending := cancelTool pending tool.useId
        writeJson files.pending pending
        let roots := observedRoots { pending with tools := [tool] }
        writeJson files.state (addDeliveredGraphs state (roots.map nativeHistoryKey))
        pure (.completed pending)
  match postflight with
  | .ignore => pure emptyHook
  | .completed pending =>
      try
        let handoff ← deliverForWork input pending
          (canonicalToolWork tool) false
          (if tool.response.trimAscii.isEmpty then none else some (canonicalJson tool.response))
        let text := handoff.map (·.text) |>.getD ""
        pure <| withSearchNotice handoff (if text = "" then emptyHook else hookContext "PostToolUse" text)
      catch error =>
        IO.eprintln s!"Eggshell recorded the native result but omitted its handoff: {error}"
        pure (hookContext "PostToolUse" pendingSearch.text)

def postCompact (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  withHookSession input session fun files => do
    if let some state ← readState? files then
      if state.enabled then
        let compacted := compactState state
        let active ← if optionalString input "trigger" == some "auto" then readPendingBase? files else pure none
        let continuation := active.bind fun pending => do
          let turn ← optionalString input "turn_id"
          guard (pending.turnId == turn && !pending.closed && pending.finalMessage.isNone)
          return (turn,compacted.epoch)
        writeJson files.state {compacted with compactionContinuation := continuation}
        Synapses.Live.reset files
  Worker.cancel session "search"
  pure emptyHook

def stop (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  let turn := optionalString input "turn_id"
  let finalMessage := optionalString input "last_assistant_message"
  let current ← withHookSession input session fun files => do
    let some state ← readState? files | return false
    if !state.enabled then return false
    let active ← readPendingBase? files
    let current := active.any (matchesHookTurn · turn)
    let pending ← if current then pure active else do
      pure ((← turn.mapM (readClosedTurn? files)).join)
    let some pending := pending | return false
    unless pending.sessionId == session do throw (IO.userError "terminal receipt belongs to another chat")
    let sealed := sealPending pending finalMessage
    -- Queue first. A crash while updating lifecycle metadata cannot discard
    -- the already durable final answer, and replay is idempotent in the DB.
    Worker.queueWritableCheckpoint files sealed
    Synapses.Live.answer input files sealed state
    if current then
      let visible := (finalMessage.bind (fun message => (finalOutcome pending message).toOption)).toList
      writeJson files.pending sealed
      writeJson files.state {
        (addDeliveredGraphs state (visible.map nativeHistoryKey)) with
        epoch := state.epoch + 1, offers := [] }
    else writeJson (closedTurnPath files pending.turnId) sealed
    pure current
  if current then Worker.cancel session "search"
  pure emptyHook

def interrupt (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  withHookSession input session fun files => do
    if let some state ← readState? files then
      writeJson files.state { state with epoch := state.epoch + 1, offers := [] }
  Worker.cancel session "search"
  pure emptyHook

def sessionEnd (input : Json) : IO String := do
  let session ← IO.ofExcept (requiredString input "session_id")
  let closing ← withHookSession input session fun files => do
    let active ← readPendingBase? files
    if let some pending := active then deferPending files pending
    if let some state ← readState? files then
      writeJson files.state { state with epoch := state.epoch + 1, offers := [] }
    return active
  Worker.cancel session "search"
  if let some pending := closing then
    finishClosing input pending.write.toList (some (session,pending.turnId))
  pure emptyHook

def dispatchHook (input : Json) : IO String := do
  let event ← IO.ofExcept (requiredString input "hook_event_name")
  match event with
  | "SessionStart" => sessionStart input
  | "UserPromptSubmit" => userPromptSubmit input
  | "PreToolUse" => preToolUse input
  | "PostToolUse" => postToolUse input
  | "PostCompact" => postCompact input
  | "Stop" => stop input
  | "Interrupt" => interrupt input
  | "SessionEnd" => sessionEnd input
  | other => throw (IO.userError s!"unsupported Codex hook {other}")

end Eggshell.Plugin

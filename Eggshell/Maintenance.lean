module
public import Eggshell.IndexedAuthority
public import Eggshell.SourceVerification
public import Eggshell.WorkAdmission
@[expose] public section

namespace Eggshell.Plugin.Maintenance
open Lean

inductive Pulse where
  | idle | progress | deferred
  deriving BEq, DecidableEq, Repr, ToJson, FromJson

def Pulse.pending (pulse : Pulse) : Bool := pulse != .idle
def Pulse.delay (pulse : Pulse) : Nat := if pulse == .progress then 10 else 1000

theorem progress_rescheduled : Pulse.progress.delay = 10 := rfl
theorem deferred_remains_pending : Pulse.deferred.pending = true := rfl

structure Job where
  format : String := "eggshell.maintenance.v1"
  authority : String
  session : String
  identity : String
  deriving ToJson, FromJson, BEq

def directory (files : SessionFiles) := files.directory / "maintenance"
def registryGuard (files : SessionFiles) := files.directory / "maintenance.guard"
def Job.name (job : Job) : String :=
  Blake3.hex (Blake3.digest "eggshell.maintenance-key.v1".toUTF8
    [job.authority.toUTF8, job.session.toUTF8, job.identity.toUTF8]) ++ ".json"

/-- Registered after DB commit and BEFORE removing the durable save request.
A crash before registration leaves the save request for idempotent replay; a
crash afterwards leaves this marker. Paths route local IO, not source identity. -/
def register (files : SessionFiles) (authority : System.FilePath) (session : String) : IO Unit := do
  let manifest ← IndexedAuthority.read authority
  let job : Job := {authority := authority.toString, session, identity := manifest.identity}
  let bytes := (toJson job).compress.toUTF8
  unless bytes.size ≤ 16384 do throw (IO.userError "maintenance metadata exceeds path budget")
  let result ← WorkAdmission.withGuard (registryGuard files) do
    let path := directory files / job.name
    if (← FileSystem.symlinkMetadata? path).isSome then
      unless (← FileSystem.boundedBytes path 16384) == bytes do
        throw (IO.userError "maintenance routing collision")
    else FileSystem.immutableBytes path bytes
  unless result.isSome do
    throw (IO.userError "maintenance registration busy; retain save request")

inductive Lane where
  | authority | source
  deriving BEq, DecidableEq, Repr

def Lane.other : Lane → Lane
  | .authority => .source
  | .source => .authority

theorem two_turns_cover (first target : Lane) : target = first ∨ target = first.other := by
  cases first <;> cases target <;> simp [Lane.other]

theorem two_turns_restart (first : Lane) : first.other.other = first := by
  cases first <;> rfl

/-- An idle lane did no collection. Only then may the same permit try the
other lane. A deferred lane retains its work and gets another turn next cycle. -/
def dispatch [Monad m] (first : Lane) (run : Lane → m Pulse) : m Pulse := do
  let pulse ← run first
  if pulse = .idle then run first.other else pure pulse

theorem dispatch_idle (first : Lane) (run : Lane → Pulse)
    (idle : dispatch (m := Id) first run = .idle) :
    run first = .idle ∧ run first.other = .idle := by
  change (if run first = .idle then run first.other else run first) = .idle at idle
  cases state : run first with
  | idle => exact ⟨rfl, by simpa [state] using idle⟩
  | progress => simp [state] at idle
  | deferred => simp [state] at idle

structure Cursor where
  entries : IO.Ref (Option (System.FilePath × FileSystem.DirectoryHandle))
  lane : IO.Ref Lane

def Cursor.create : IO Cursor := do
  pure ⟨← IO.mkRef none, ← IO.mkRef .source⟩

def close (cursor : Cursor) : IO Unit := do
  let current ← cursor.entries.get
  cursor.entries.set none
  for (_, handle) in current do FileSystem.closeDirectory handle

inductive Entry where
  | idle | cleaned | job (path : System.FilePath)

/-- One directory entry per call; reaching EOF permits one bounded rewind.
Durable markers, not the in-memory directory cursor, are authoritative.
New entries missed during a racing traversal are seen on the next pass. -/
def next (files : SessionFiles) (cursor : Cursor) : IO Entry := do
  if (← cursor.entries.get).any (·.1 != directory files) then close cursor
  for _ in [:2] do
    let handle ← match ← cursor.entries.get with
      | some (_, handle) => pure handle
      | none =>
        if (← FileSystem.symlinkMetadata? (directory files)).isNone then return .idle
        let handle ← FileSystem.openDirectory (directory files).toString
        cursor.entries.set (some (directory files, handle))
        pure handle
    match ← FileSystem.nextDirectory handle with
    | none => close cursor
    | some name =>
      if name.startsWith ".egg-object-" then
        -- immutableBytes may die before linking or unlinking its temporary
        -- name. The registry guard excludes live registrars, including an
        -- orphaned save worker whose manager died. An unlinked registration
        -- still has its durable save request for replay.
        let _ ← FileSystem.removeRegular (directory files / name).toString
        return .cleaned
      unless name.endsWith ".json" && name.length == 69 &&
          (name.take 64).toString.toList.all (fun c => ('0' ≤ c && c ≤ '9') || ('a' ≤ c && c ≤ 'f')) do
        throw (IO.userError "unrecognized maintenance registry entry")
      return .job (directory files / name)
  pure .idle

/-- A machine user's installations share this admission domain even when
projects have different data roots. The override is useful for isolated tests.
This limits active collectors, not clients, data size, or all worker memory. -/
def resourceRoot : IO System.FilePath := do
  WorkAdmission.root

/-- The guard is never unlinked or replaced. OS descriptor lifetime releases
it after normal return, exceptions and process death; callers never wait. -/
def withPermit (root : System.FilePath) (action : IO α) : IO (Option α) := do
  let path := root / "maintenance.lock"
  if (← FileSystem.symlinkMetadata? path).isNone then FileSystem.immutableBytes path ByteArray.empty
  let guard ← FileSystem.openRead path.toString
  unless ← FileSystem.tryReadLock guard true do return none
  try pure (some (← action))
  finally FileSystem.unlockRead guard

def withLanePermit (root : System.FilePath) (lane : Lane)
    (action : IO α) : IO (Option α) := do
  let name := match lane with
    | .authority => "maintenance-authority.lock"
    | .source => "maintenance-source.lock"
  let path := root / name
  if (← FileSystem.symlinkMetadata? path).isNone then FileSystem.immutableBytes path ByteArray.empty
  let guard ← FileSystem.openRead path.toString
  unless ← FileSystem.tryReadLock guard true do return none
  try pure (some (← action))
  finally FileSystem.unlockRead guard

structure Slice where
  steps : Nat
  bounded : steps ≤ 256
  deferred : Bool
  /-- Active or budget-admitted physical work. A below-budget dirty range stays
  recorded in the manifest and is reconsidered after future writes. -/
  remaining : Bool

def Slice.finished (slice : Slice) : Bool :=
  slice.steps == 0 && !slice.deferred && !slice.remaining

theorem slice_bounded (slice : Slice) : slice.steps ≤ 256 := slice.bounded
theorem deferred_not_finished (slice : Slice) (held : slice.deferred = true) :
    slice.finished = false := by simp [Slice.finished, held]
theorem finished_has_no_pending (slice : Slice) (done : slice.finished = true) :
    slice.steps = 0 ∧ slice.deferred = false ∧ slice.remaining = false := by
  simpa [Slice.finished, and_assoc] using done

/-- A bounded page that changed durable state is progress even when the
remaining queue is nonempty. Backoff is reserved for a page that could not
advance at all; `remaining` independently keeps unfinished work scheduled. -/
def blocked (examined : Nat) (deferred : Bool) : Bool :=
  examined == 0 && deferred

theorem positive_progress_not_blocked (examined : Nat) (progress : 0 < examined)
    (deferred : Bool) : blocked examined deferred = false := by
  simp [blocked, Nat.ne_of_gt progress]

theorem zero_deferred_is_blocked : blocked 0 true = true := rfl

structure SliceReply where
  steps : Nat
  deferred : Bool
  remaining : Bool
  deriving ToJson, FromJson

def Slice.reply (slice : Slice) : SliceReply := ⟨slice.steps, slice.deferred, slice.remaining⟩

def SliceReply.checked (reply : SliceReply) : Except String Slice :=
  if bounded : reply.steps ≤ 256 then .ok ⟨reply.steps, bounded, reply.deferred, reply.remaining⟩
  else .error "maintenance response exceeds its page bound"

theorem checked_reply (slice : Slice) : slice.reply.checked = .ok slice := by
  simp [Slice.reply, SliceReply.checked, slice.bounded]

inductive Target where
  | authority (job : Job)
  | source (session : String)
  deriving ToJson, FromJson

/-- No worker admission/result is never a completed collection. In particular,
the manager retains the durable registry entry when the execution pool is full. -/
def authorityDecision : Option Slice → Bool × Pulse
  | none => (false, .deferred)
  | some slice => (slice.finished, if slice.deferred then .deferred else .progress)

theorem absent_slice_retained : (authorityDecision none).1 = false ∧
    (authorityDecision none).2 = .deferred := ⟨rfl, rfl⟩

/-- The actual collection results carry their Lean bounds. No wall-clock SLA
is inferred from a step bound. One physical frame may still need disk IO. -/
def runSlice (db : DB.Database) : IO Slice := do
  db.session.checkDurable
  try
    -- A maintenance worker is a fresh process.  A 16-frame physical slice made
    -- process startup dominate a large segment evacuation.  Both halves remain
    -- bounded and stream one frame at a time; the larger page changes neither
    -- the hook critical path nor resident memory as a function of database
    -- size, while requiring at most 256 total steps before the process exits.
    let result ← db.session.maintain 128 128 (automatic := true)
    pure ⟨result.examined, result.bounded, blocked result.examined result.deferred,
      ← db.session.maintenanceDue⟩
  catch error => db.session.alive.set false; throw error

def hasTargets (files : SessionFiles) : IO Bool := do
  if (← FileSystem.symlinkMetadata? (directory files)).isSome then return true
  pure (← FileSystem.symlinkMetadata? (SourceVerification.directory files)).isSome

def hasAuthorityTargets (files : SessionFiles) : IO Bool :=
  (·.isSome) <$> FileSystem.symlinkMetadata? (directory files)

def hasSourceTarget (files : SessionFiles) : IO Bool :=
  (·.isSome) <$> FileSystem.symlinkMetadata? (SourceVerification.directory files)

/-- The short-lived worker executes one bounded target. The directory/lane
scheduling cursor remains in the chat manager, not in this heavy process. -/
def execute : Target → IO Slice
  | .authority job => do
      unless job.format == "eggshell.maintenance.v1" do
        throw (IO.userError "invalid maintenance target format")
      IndexedAuthority.withExistingChat (.mk job.authority) job.session job.identity runSlice
  | .source session => do
      let path := SourceVerification.directory (← sessionFiles session)
      if (← FileSystem.symlinkMetadata? path).isNone then return ⟨0, by decide, false, false⟩
      DB.Database.withOpenOr path (pure ⟨0, by decide, true, false⟩) runSlice

def tickAuthority (session : String) (files : SessionFiles) (cursor : Cursor)
    (run : Target → IO (Option Slice)) : IO Pulse := do
  -- The manager's save gate alone does not exclude a surviving child of a
  -- previous manager. Both registration and traversal own this OS guard.
  let result ← WorkAdmission.withGuard (registryGuard files) do
    let path ← match ← next files cursor with
      | .idle => return .idle
      | .cleaned => return .progress
      | .job path => pure path
    let bytes ← FileSystem.boundedBytes path 16384
    let some text := String.fromUTF8? bytes | throw (IO.userError "invalid maintenance metadata encoding")
    let job : Job ← IO.ofExcept (Json.parse text >>= fromJson?)
    unless job.format == "eggshell.maintenance.v1" && job.session == session &&
        path.fileName == some job.name do throw (IO.userError "maintenance job binding differs")
    let (remove, pulse) := authorityDecision (← run (.authority job))
    if remove then
      let _ ← FileSystem.removeRegular path.toString
      pure ()
    pure pulse
  pure (result.getD .deferred)

/-- The known per-chat cache is its own durable work record: collection reads
its garbage index and evacuation cursor under its existing writer guard. No
search-worker registration can race a save worker deleting a separate marker.
Opening an idle cache validates directly without retaining objects or writing. -/
def tickSource (session : String) (files : SessionFiles)
    (run : Target → IO (Option Slice)) : IO Pulse := do
  let path := SourceVerification.directory files
  if (← FileSystem.symlinkMetadata? path).isNone then return .idle
  let some slice ← run (.source session) | return .deferred
  pure (if slice.finished then .idle else if slice.deferred then .deferred else .progress)

/-- No extra collector process or graph/registry inventory. Each admitted tick
runs at most one nonempty slice. Two turns attempt both lanes even when source
verification is busy or the authority registry is continuously replenished. -/
def tickWith (session : String) (cursor : Cursor) (run : Target → IO (Option Slice)) : IO Pulse := do
  let files ← sessionFiles session
  unless ← hasTargets files do return .idle
  let result ← withPermit (← resourceRoot) do
    let first ← cursor.lane.get
    cursor.lane.set first.other
    dispatch first fun
      | .authority => tickAuthority session files cursor run
      | .source => tickSource session files run
  pure (result.getD .deferred)

/-- Authority and source maintenance have independent manager tasks.  A slow
source-cache collector therefore cannot delay a durable graph save or its
authority route publication.  Both lanes still share the machine admission
guard and retain their own durable cursors. -/
def tickAuthorityOnly (session : String) (cursor : Cursor)
    (run : Target → IO (Option Slice)) : IO Pulse := do
  let files ← sessionFiles session
  unless ← hasAuthorityTargets files do return .idle
  let result ← withLanePermit (← resourceRoot) .authority do tickAuthority session files cursor run
  pure (result.getD .deferred)

def tickSourceOnly (session : String) (run : Target → IO (Option Slice)) : IO Pulse := do
  let files ← sessionFiles session
  unless ← hasSourceTarget files do return .idle
  let result ← withLanePermit (← resourceRoot) .source do tickSource session files run
  pure (result.getD .deferred)

def tick (session : String) (cursor : Cursor) : IO Pulse :=
  tickWith session cursor (fun target => some <$> execute target)

end Eggshell.Plugin.Maintenance

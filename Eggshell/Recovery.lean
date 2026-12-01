module

public import Eggshell.PluginModel
public import Eggshell.Blake3
public import Eggshell.Usage
public import Std.Async.Process
public import Std.Async.TCP
public import Std.Sync.Mutex

@[expose] public section

namespace Eggshell.Plugin.Recovery

open Lean Std Async TCP

def continuationPrefix : String :=
  "Continue the interrupted request from the preserved Eggshell work graph. " ++
  "Reuse completed outcomes, do not repeat finished operations, and complete the remaining work.\n\n" ++
  "ORIGINAL REQUEST:\n"

def continuationPrompt (original : String) : String :=
  continuationPrefix ++ original

def originalPrompt (prompt : String) : String :=
  (prompt.dropPrefix? continuationPrefix).map (·.copy) |>.getD prompt

private theorem dropPrefix_append_copy (pre original : String) :
    ((pre ++ original).dropPrefix? pre).map (·.copy) = some original := by
  let pos : (pre ++ original).Pos := String.Pos.ofEqAppend rfl
  have split : pos.Splits pre original := String.Pos.splits_ofEqAppend rfl
  have skipped : (pre ++ original).toSlice.skipPrefix? pre = some pos.toSlice :=
    String.Slice.skipPrefix?_string_eq_some_iff.2 ⟨original, split.toSlice⟩
  rw [String.dropPrefix?_eq_dropPrefix?_toSlice,
    String.Slice.dropPrefix?_eq_map_skipPrefix?, skipped]
  simp only [Option.map_some]
  exact congrArg some (String.Pos.Splits.copy_sliceFrom_eq split)

/-- Recovery's transport envelope never changes the semantic Work identity. -/
@[simp] theorem originalPrompt_continuationPrompt (original : String) :
    originalPrompt (continuationPrompt original) = original := by
  unfold originalPrompt continuationPrompt
  rw [dropPrefix_append_copy]
  rfl

inductive FailureKind where
  | contextLimit
  | sessionLimit
  | usageLimit
  | transient
  | terminal
  deriving Repr, DecidableEq, ToJson, FromJson

namespace FailureKind

def isLimit : FailureKind → Bool
  | .contextLimit | .sessionLimit | .usageLimit => true
  | .transient | .terminal => false

def label : FailureKind → String
  | .contextLimit => "context-limit"
  | .sessionLimit => "session-limit"
  | .usageLimit => "usage-limit"
  | .transient => "transient"
  | .terminal => "terminal"

end FailureKind

inductive RetryPlan where
  | stop
  | after (milliseconds : Nat)
  deriving Repr, DecidableEq

/--
Limit failures remain retryable by default for as long as the user leaves the
thread in automatic mode. The increasing delay prevents a depleted quota from
becoming a request loop. Transient transport failures are bounded because an
unavailable App Server cannot itself report a later reset boundary.
-/
def plan (enabled : Bool) (kind : FailureKind) (attempt : Nat) : RetryPlan :=
  if !enabled then .stop else
    match kind with
    | .contextLimit =>
        .after <| match attempt with
          | 0 => 1000
          | 1 => 5 * 1000
          | 2 => 15 * 1000
          | 3 => 60 * 1000
          | 4 => 5 * 60 * 1000
          | 5 => 15 * 60 * 1000
          | _ => 60 * 60 * 1000
    | .sessionLimit | .usageLimit =>
        .after <| match attempt with
          | 0 => 60 * 1000
          | 1 => 5 * 60 * 1000
          | 2 => 15 * 60 * 1000
          | _ => 60 * 60 * 1000
    | .transient =>
        if attempt < 8 then
          .after <| match attempt with
            | 0 => 1000
            | 1 => 2000
            | 2 => 5000
            | 3 => 15 * 1000
            | _ => 60 * 1000
        else .stop
    | .terminal => .stop

@[simp] theorem disabled_never_retries (kind : FailureKind) (attempt : Nat) :
    plan false kind attempt = .stop := by
  simp [plan]

theorem limit_always_retries_when_enabled {kind : FailureKind}
    (limit : kind.isLimit = true) (attempt : Nat) :
    ∃ delay, plan true kind attempt = .after delay := by
  cases kind <;> simp_all [FailureKind.isLimit, plan]

@[simp] theorem terminal_never_retries (enabled : Bool) (attempt : Nat) :
    plan enabled .terminal attempt = .stop := by
  cases enabled <;> simp [plan]

theorem scheduled_delay_positive {enabled kind attempt delay}
    (scheduled : plan enabled kind attempt = .after delay) : 0 < delay := by
  cases enabled <;> cases kind
  case false.contextLimit | false.sessionLimit | false.usageLimit |
      false.transient | false.terminal => simp [plan] at scheduled
  case true.contextLimit =>
    cases attempt with
    | zero => simp [plan] at scheduled; omega
    | succ attempt =>
      cases attempt with
      | zero => simp [plan] at scheduled; omega
      | succ attempt =>
        cases attempt with
        | zero => simp [plan] at scheduled; omega
        | succ attempt =>
          cases attempt with
          | zero => simp [plan] at scheduled; omega
          | succ attempt =>
            cases attempt with
            | zero => simp [plan] at scheduled; omega
            | succ attempt =>
              cases attempt with
              | zero => simp [plan] at scheduled; omega
              | succ attempt => simp [plan] at scheduled; omega
  case true.sessionLimit | true.usageLimit =>
    cases attempt with
    | zero => simp [plan] at scheduled; omega
    | succ attempt =>
      cases attempt with
      | zero => simp [plan] at scheduled; omega
      | succ attempt =>
        cases attempt with
        | zero => simp [plan] at scheduled; omega
        | succ attempt => simp [plan] at scheduled; omega
  case true.transient =>
    simp only [plan, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at scheduled
    split at scheduled
    · cases attempt with
      | zero => simp at scheduled; omega
      | succ attempt =>
        cases attempt with
        | zero => simp at scheduled; omega
        | succ attempt =>
          cases attempt with
          | zero => simp at scheduled; omega
          | succ attempt =>
            cases attempt with
            | zero => simp at scheduled; omega
            | succ attempt => simp at scheduled; omega
    · simp at scheduled
  case true.terminal => simp [plan] at scheduled

def leaseValid (enabled : Bool) (expectedGeneration currentGeneration : Nat)
    (expectedTurn currentTurn : String) : Bool :=
  enabled && expectedGeneration == currentGeneration && expectedTurn == currentTurn

@[simp] theorem changed_generation_invalid (enabled : Bool)
    {expectedGeneration currentGeneration : Nat}
    (changed : expectedGeneration ≠ currentGeneration)
    (expectedTurn currentTurn : String) :
    leaseValid enabled expectedGeneration currentGeneration expectedTurn currentTurn = false := by
  simp [leaseValid, changed]

@[simp] theorem changed_turn_invalid (enabled : Bool) (expectedGeneration : Nat)
    {expectedTurn currentTurn : String} (changed : expectedTurn ≠ currentTurn) :
    leaseValid enabled expectedGeneration expectedGeneration expectedTurn currentTurn = false := by
  simp [leaseValid, changed]

inductive Phase where
  | waiting
  | compacting
  | submitting
  | running
  | stopped
  deriving Repr, DecidableEq, ToJson, FromJson

namespace Phase

def label : Phase → String
  | .waiting => "waiting"
  | .compacting => "compacting"
  | .submitting => "submitting"
  | .running => "running"
  | .stopped => "stopped"

def isWaiting : Phase → Bool
  | .waiting => true
  | _ => false

def isInFlight : Phase → Bool
  | .compacting | .submitting | .running => true
  | .waiting | .stopped => false

end Phase

structure Ticket where
  /-- Stable user turn whose staged work must survive every retry. -/
  sourceTurn : String
  /-- Codex-assigned continuation turn, once `turn/start` is accepted. -/
  activeTurn : Option String := none
  kind : FailureKind
  generation : Nat
  attempt : Nat
  scheduledAt : Nat
  dueAt : Nat
  key : String
  compacted : Bool := false
  phase : Phase := .waiting
  deriving Repr, DecidableEq, ToJson, FromJson

/-- A recovery envelope is accepted only for the staged root owned by an
    in-flight ticket. Text that merely resembles the envelope is ordinary user
    work and invalidates the old lease. -/
def Ticket.acceptsContinuation (ticket : Ticket) (pending : PendingTurn)
    (prompt : String) : Bool :=
  ticket.phase.isInFlight && ticket.sourceTurn == pending.turnId &&
    prompt == continuationPrompt pending.prompt

theorem Ticket.accepted_continuation_has_root_work {ticket : Ticket}
    {pending : PendingTurn} {prompt : String}
    (accepted : ticket.acceptsContinuation pending prompt = true) :
    originalPrompt prompt = pending.prompt := by
  simp only [Ticket.acceptsContinuation, Bool.and_eq_true,
    beq_iff_eq] at accepted
  rw [accepted.2, originalPrompt_continuationPrompt]

@[simp] theorem Ticket.waiting_never_accepts_continuation (ticket : Ticket)
    (pending : PendingTurn) (prompt : String)
    (waiting : ticket.phase = .waiting) :
    ticket.acceptsContinuation pending prompt = false := by
  simp [Ticket.acceptsContinuation, waiting, Phase.isInFlight]

@[simp] theorem Ticket.different_root_never_accepts_continuation
    (ticket : Ticket) (pending : PendingTurn) (prompt : String)
    (different : ticket.sourceTurn ≠ pending.turnId) :
    ticket.acceptsContinuation pending prompt = false := by
  simp [Ticket.acceptsContinuation, different]

/-- Starting a correlated continuation changes lifecycle state, never its
    retry identity or root Work. -/
def Ticket.started (ticket : Ticket) (turn : String) : Ticket :=
  { ticket with activeTurn := some turn, phase := .running }

@[simp] theorem Ticket.started_preserves_identity (ticket : Ticket)
    (turn : String) :
    (ticket.started turn).sourceTurn = ticket.sourceTurn ∧
      (ticket.started turn).key = ticket.key := by
  simp [Ticket.started]

inductive Dispatch where
  | compact (key : String)
  | continue (key : String)
  deriving Repr, DecidableEq

def retryKey (thread sourceTurn : String) (generation attempt : Nat) : String :=
  "eggshell-recovery-" ++ Blake3.hex (Blake3.digest
    "eggshell.recovery.dispatch".toUTF8
    [thread.toUTF8, sourceTurn.toUTF8,
      toString generation |>.toUTF8, toString attempt |>.toUTF8])

def due (now scheduledAt dueAt : Nat) : Bool :=
  /- A monotonic clock may restart after reboot. Treat that as an expired lease,
     never as a delay stretching into an unrelated boot. -/
  now < scheduledAt || dueAt ≤ now

def Ticket.nextDispatch (ticket : Ticket) (enabled : Bool)
    (currentGeneration : Nat) (currentTurn : String) (now : Nat)
    (forceNow threadActive : Bool) : Option Dispatch :=
  if ticket.phase != .waiting || threadActive ||
      !leaseValid enabled ticket.generation currentGeneration
        ticket.sourceTurn currentTurn ||
      !(forceNow || due now ticket.scheduledAt ticket.dueAt) then
    none
  else if ticket.kind = .contextLimit && !ticket.compacted then
    some (.compact ticket.key)
  else
    some (.continue ticket.key)

@[simp] theorem Ticket.changed_generation_never_dispatches (ticket : Ticket)
    (enabled : Bool) {currentGeneration : Nat}
    (changed : ticket.generation ≠ currentGeneration)
    (currentTurn : String) (now : Nat) (forceNow threadActive : Bool) :
    ticket.nextDispatch enabled currentGeneration currentTurn now
      forceNow threadActive = none := by
  simp [Ticket.nextDispatch, leaseValid, changed]

@[simp] theorem Ticket.changed_turn_never_dispatches (ticket : Ticket)
    (enabled : Bool) (currentGeneration : Nat) {currentTurn : String}
    (changed : ticket.sourceTurn ≠ currentTurn)
    (now : Nat) (forceNow threadActive : Bool) :
    ticket.nextDispatch enabled currentGeneration currentTurn now
      forceNow threadActive = none := by
  simp [Ticket.nextDispatch, leaseValid, changed]

@[simp] theorem Ticket.active_thread_never_dispatches (ticket : Ticket)
    (enabled : Bool) (generation : Nat) (turn : String) (now : Nat)
    (forceNow : Bool) :
    ticket.nextDispatch enabled generation turn now forceNow true = none := by
  simp [Ticket.nextDispatch]

theorem Ticket.context_requires_compaction {ticket : Ticket}
    (kind : ticket.kind = .contextLimit) (notCompacted : ticket.compacted = false)
    {enabled generation turn now forceNow active key}
    (dispatch : ticket.nextDispatch enabled generation turn now forceNow active =
      some (.continue key)) : False := by
  simp [Ticket.nextDispatch, kind, notCompacted] at dispatch

theorem Ticket.dispatch_preserves_key {ticket : Ticket}
    {enabled generation turn now forceNow active action}
    (dispatch : ticket.nextDispatch enabled generation turn now forceNow active =
      some action) :
    action = .compact ticket.key || action = .continue ticket.key := by
  simp only [Ticket.nextDispatch] at dispatch
  split at dispatch
  · contradiction
  · split at dispatch <;> simp_all

structure Status where
  connection : String := "unavailable"
  endpoint : Option String := none
  threadId : Option String := none
  /-- Private process ownership; never enters `.egg` authority. -/
  owner : Option String := none
  ownerPid : Option Nat := none
  ownerStartedAt : Option Nat := none
  ownerHeartbeat : Option Nat := none
  /-- App Server thread activity is independent of recovery request state. -/
  threadActive : Bool := false
  handledFailure : Option String := none
  ticket : Option Ticket := none
  forceNow : Bool := false
  message : String := "App Server is not connected"
  deriving Repr, ToJson, FromJson

def Status.failure (status : Status) : Option FailureKind :=
  status.ticket.map (·.kind)

def Status.attempt (status : Status) : Nat :=
  status.ticket.map (·.attempt) |>.getD 0

def Status.waiting (status : Status) : Bool :=
  status.ticket.any fun ticket => ticket.phase.isWaiting

def Status.requestInFlight (status : Status) : Bool :=
  status.ticket.any fun ticket => ticket.phase.isInFlight

def Status.failedTurn (status : Status) : Option String :=
  status.ticket.map (·.sourceTurn)

def ownerLeaseMilliseconds : Nat := 15 * 1000

def ownerLeaseFresh (now : Nat) (status : Status) : Bool :=
  let reference := status.ownerHeartbeat.orElse fun _ => status.ownerStartedAt
  status.owner.isSome && reference.any fun observed =>
    observed ≤ now && now ≤ observed + ownerLeaseMilliseconds

theorem expired_owner_not_fresh {now observed : Nat}
    (expired : observed + ownerLeaseMilliseconds < now) :
    ownerLeaseFresh now {
      owner := some "owner"
      ownerStartedAt := some observed
    } = false := by
  simp [ownerLeaseFresh, expired]

def statusPath (files : SessionFiles) : System.FilePath :=
  files.directory / "recovery.json"

def readStatus (files : SessionFiles) : IO Status := do
  let status ← (readJson? (statusPath files) : IO (Option Status))
  pure <| match status with
    | some status => status
    | none => {}

def writeStatus (files : SessionFiles) (status : Status) : IO Unit :=
  writeJson (statusPath files) status

def readUsage (files : SessionFiles) : IO Usage.State := do
  let usage ← (readJson? files.usage : IO (Option Usage.State))
  pure (usage.getD ({} : Usage.State))

/-- Usage observations remain in private session telemetry and never enter `.egg`. -/
def recordUsage (files : SessionFiles) (notification : Usage.Notification) : IO Unit := do
  let now ← IO.monoMsNow
  let current ← readUsage files
  writeJson files.usage (Usage.update now notification current)

def cancelWaiting (files : SessionFiles) (reason : String) : IO Unit := do
  let status ← readStatus files
  if status.waiting then
    writeStatus files {
      status with ticket := none, forceNow := false, message := reason
    }

/-- Revoke the observer token before changing retry policy. A process already
    blocked in WebSocket receive may linger, but it cannot dispatch again. -/
def invalidateObserver (files : SessionFiles) (reason : String) : IO Unit := do
  let status ← readStatus files
  writeStatus files {
    status with
    connection := "disabled"
    owner := none
    ownerPid := none
    ownerStartedAt := none
    ownerHeartbeat := none
    ticket := none
    threadActive := false
    forceNow := false
    message := reason
  }

def noteUserWork (files : SessionFiles) : IO Unit := do
  let status ← readStatus files
  writeStatus files {
    status with
    handledFailure := none
    ticket := none
    threadActive := false
    forceNow := false
    message := if status.connection = "ready" then
      "automatic retry is available" else status.message
  }

def noteContinuationStarted (files : SessionFiles) (turn : String) : IO Unit := do
  let status ← readStatus files
  writeStatus files {
    status with
    ticket := status.ticket.map (·.started turn)
    threadActive := true
    message := "recovery turn is running"
  }

def optionalString (json : Json) (name : String) : Option String :=
  (json.getObjVal? name).toOption.bind (Json.getStr? · |>.toOption)

def optionalNat (json : Json) (name : String) : Option Nat :=
  (json.getObjVal? name).toOption.bind fun value =>
    value.getNat?.toOption

def httpStatus? (info : Json) : Option Nat :=
  ["httpConnectionFailed", "responseStreamConnectionFailed",
    "responseStreamDisconnected", "responseTooManyFailedAttempts"].findSome? fun key =>
      optionalNat (info.getObjValD key) "httpStatusCode"

def classifyInfo (info : Json) : FailureKind :=
  match info with
  | .str "contextWindowExceeded" => .contextLimit
  | .str "sessionBudgetExceeded" => .sessionLimit
  | .str "usageLimitExceeded" => .usageLimit
  | .str "serverOverloaded" | .str "internalServerError" => .transient
  | .str _ => .terminal
  | .obj _ =>
      if httpStatus? info = some 429 then .usageLimit
      else if (info.getObjVal? "httpConnectionFailed").isOk ||
          (info.getObjVal? "responseStreamConnectionFailed").isOk ||
          (info.getObjVal? "responseStreamDisconnected").isOk ||
          (info.getObjVal? "responseTooManyFailedAttempts").isOk then .transient
      else .terminal
  | _ => .terminal

structure FailedTurn where
  threadId : String
  turnId : String
  kind : FailureKind
  deriving Repr, DecidableEq

def failedTurn? (message : Json) : Option FailedTurn := do
  guard (optionalString message "method" = some "turn/completed")
  let params := message.getObjValD "params"
  let threadId ← optionalString params "threadId"
  let turn := params.getObjValD "turn"
  guard (optionalString turn "status" = some "failed")
  let turnId ← optionalString turn "id"
  let error := turn.getObjValD "error"
  let info := error.getObjValD "codexErrorInfo"
  pure { threadId, turnId, kind := classifyInfo info }

def completedThread? (message : Json) : Option String := do
  guard (optionalString message "method" = some "turn/completed")
  let params := message.getObjValD "params"
  let threadId ← optionalString params "threadId"
  let turn := params.getObjValD "turn"
  guard (optionalString turn "status" = some "completed")
  pure threadId

def completedTurn? (message : Json) : Option (String × String) := do
  let threadId ← completedThread? message
  let turnId ← optionalString (message.getObjValD "params" |>.getObjValD "turn") "id"
  pure (threadId, turnId)

def startedTurn? (message : Json) : Option (String × String × List String) := do
  guard (optionalString message "method" = some "turn/started")
  let params := message.getObjValD "params"
  let threadId ← optionalString params "threadId"
  let turn := params.getObjValD "turn"
  let turnId ← optionalString turn "id"
  let items := match turn.getObjVal? "items" with
    | .ok (.arr items) => items.toList
    | _ => []
  let clients := items.filterMap fun item => do
    guard (optionalString item "type" = some "userMessage")
    optionalString item "clientId"
  pure (threadId, turnId, clients)

def responseTurnId? (message : Json) : Option String :=
  optionalString (message.getObjValD "result" |>.getObjValD "turn") "id"

def legacyCompactedThread? (message : Json) : Option String := do
  let method ← optionalString message "method"
  let params := message.getObjValD "params"
  let threadId ← optionalString params "threadId"
  guard (method = "thread/compacted")
  pure threadId

structure Endpoint where
  host : String
  port : Nat
  path : String := "/"
  deriving Repr, DecidableEq

/-- Recovery connects only to an explicitly selected loopback App Server. -/
def parseEndpoint (raw : String) : Except String Endpoint := do
  let rest ← match raw.dropPrefix? "ws://" with
    | some rest => pure rest.toString
    | none => throw "recovery App Server must use ws://"
  let authority :: pathParts := rest.splitOn "/" |
    throw "invalid recovery App Server URL"
  let hostParts := authority.splitOn ":"
  let (host, portText) ← match hostParts with
    | [host, port] => pure (host, port)
    | _ => throw "recovery App Server must name one loopback host and port"
  if host != "127.0.0.1" && host != "localhost" then
    throw "recovery App Server must be loopback"
  let some port := portText.toNat? |
    throw "recovery App Server port is invalid"
  if port = 0 || port > 65535 then throw "recovery App Server port is invalid"
  pure { host, port, path := if pathParts.isEmpty then "/" else "/" ++ "/".intercalate pathParts }

def base64Alphabet : List Char :=
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".toList

def base64Char (index : Nat) : Char := base64Alphabet[index]!

def base64 (bytes : ByteArray) : String :=
  let rec loop : List UInt8 → List Char
    | [] => []
    | [a] =>
        let x := a.toNat
        [base64Char (x >>> 2), base64Char ((x &&& 3) <<< 4), '=', '=']
    | [a, b] =>
        let x := a.toNat
        let y := b.toNat
        [base64Char (x >>> 2),
          base64Char (((x &&& 3) <<< 4) ||| (y >>> 4)),
          base64Char ((y &&& 15) <<< 2), '=']
    | a :: b :: c :: tail =>
        let x := a.toNat
        let y := b.toNat
        let z := c.toNat
        [base64Char (x >>> 2),
          base64Char (((x &&& 3) <<< 4) ||| (y >>> 4)),
          base64Char (((y &&& 15) <<< 2) ||| (z >>> 6)),
          base64Char (z &&& 63)] ++ loop tail
  String.ofList (loop bytes.toList)

structure Frame where
  final : Bool
  opcode : UInt8
  payload : ByteArray

structure Connection where
  endpoint : Endpoint
  socket : Socket.Client
  writeLock : Std.Mutex Unit

def connection (endpoint : Endpoint) (socket : Socket.Client) : IO Connection := do
  pure { endpoint, socket, writeLock := ← Std.Mutex.new () }

partial def receiveUntilHeader (client : Socket.Client)
    (buffer : ByteArray := {}) : IO ByteArray := do
  if buffer.size > 64 * 1024 then
    throw (IO.userError "App Server WebSocket handshake is too large")
  if let some text := String.fromUTF8? buffer then
    if text.contains "\r\n\r\n" then return buffer
  /- Stop exactly at the HTTP header boundary. `Socket.Client` has no push-back
     buffer, so a larger read could silently consume the first WebSocket frame. -/
  let some chunk ← (client.recv? 1).block |
    throw (IO.userError "App Server closed during WebSocket handshake")
  receiveUntilHeader client (buffer.append chunk)

def connect (endpoint : Endpoint) : IO Connection := do
  let client ← Socket.Client.mk
  (client.connect (.v4 ⟨.ofParts 127 0 0 1, endpoint.port.toUInt16⟩)).block
  let key := base64 (← IO.getRandomBytes 16)
  let request := "GET " ++ endpoint.path ++ " HTTP/1.1\r\n" ++
    "Host: " ++ endpoint.host ++ ":" ++ toString endpoint.port ++ "\r\n" ++
    "Upgrade: websocket\r\nConnection: Upgrade\r\n" ++
    "Sec-WebSocket-Key: " ++ key ++ "\r\nSec-WebSocket-Version: 13\r\n\r\n"
  (client.send request.toUTF8).block
  let response ← receiveUntilHeader client
  let some text := String.fromUTF8? response |
    throw (IO.userError "App Server returned a non-UTF-8 handshake")
  if !text.startsWith "HTTP/1.1 101" then
    throw (IO.userError "App Server rejected the WebSocket handshake")
  connection endpoint client

def length64 (length : Nat) : ByteArray :=
  .mk <| (List.range 8).map (fun index =>
    ((length.toUInt64 >>> ((7 - index) * 8).toUInt64) &&& 0xff).toUInt8) |>.toArray

def sendFrame (connection : Connection) (opcode : UInt8)
    (payload : ByteArray) : IO Unit := do
  connection.writeLock.atomically fun _ => do
    let mask ← IO.getRandomBytes 4
    let length := payload.size
    let header := if length < 126 then
        ByteArray.mk #[0x80 ||| opcode, 0x80 ||| length.toUInt8]
      else if length ≤ 65535 then
        ByteArray.mk #[0x80 ||| opcode, 0x80 ||| 126,
          (length >>> 8).toUInt8, length.toUInt8]
      else
        ByteArray.mk #[0x80 ||| opcode, 0x80 ||| 127] |>.append (length64 length)
    let encoded := ByteArray.mk <| payload.toList.mapIdx (fun index byte =>
        byte ^^^ mask.get! (index % 4)) |>.toArray
    (connection.socket.sendAll #[header, mask, encoded]).block

def sendJson (connection : Connection) (json : Json) : IO Unit :=
  sendFrame connection 1 json.compress.toUTF8

partial def receiveExactly (connection : Connection) (remaining : Nat)
    (received : ByteArray := {}) : IO ByteArray := do
  if remaining = 0 then return received
  let some chunk ← (connection.socket.recv? remaining.toUInt64).block |
    throw (IO.userError "App Server WebSocket closed")
  if chunk.isEmpty then throw (IO.userError "App Server WebSocket returned no bytes")
  receiveExactly connection (remaining - chunk.size) (received.append chunk)

def decode64 (bytes : ByteArray) : Nat :=
  (List.range 8).foldl (fun value index =>
    (value <<< 8) ||| (bytes.get! index).toNat) 0

def receiveFrame (connection : Connection) : IO Frame := do
  let header ← receiveExactly connection 2
  let first := header.get! 0
  let second := header.get! 1
  let final := (first &&& 0x80) != 0
  let opcode := first &&& 0x0f
  let masked := (second &&& 0x80) != 0
  let short := (second &&& 0x7f).toNat
  let length ← if short < 126 then pure short
    else if short = 126 then
      let bytes ← receiveExactly connection 2
      pure (((bytes.get! 0).toNat <<< 8) ||| (bytes.get! 1).toNat)
    else decode64 <$> receiveExactly connection 8
  -- `thread/resume` returns persisted turns and has no history-free mode.
  -- Long-lived Codex threads can therefore exceed the hook-context budget.
  if length > 64 * 1024 * 1024 then
    throw (IO.userError "App Server WebSocket frame exceeds 64 MiB")
  let mask ← if masked then receiveExactly connection 4 else pure {}
  let payload ← receiveExactly connection length
  let payload := if masked then ByteArray.mk <| payload.toList.mapIdx (fun index byte =>
      byte ^^^ mask.get! (index % 4)) |>.toArray
    else payload
  pure { final, opcode, payload }

partial def receiveText (connection : Connection) (accumulated : ByteArray := {}) : IO String := do
  let frame ← receiveFrame connection
  match frame.opcode.toNat with
  | 8 => throw (IO.userError "App Server closed the WebSocket")
  | 9 =>
      sendFrame connection 10 frame.payload
      receiveText connection accumulated
  | 1 | 0 =>
      let bytes := accumulated.append frame.payload
      if frame.final then
        match String.fromUTF8? bytes with
        | some text => pure text
        | none => throw (IO.userError "App Server sent non-UTF-8 JSON")
      else receiveText connection bytes
  | _ => receiveText connection accumulated

def request (id : Nat) (method : String) (params : Json) : Json :=
  Json.mkObj [("id", id), ("method", method), ("params", params)]

def notification (method : String) (params : Json := Json.mkObj []) : Json :=
  Json.mkObj [("method", method), ("params", params)]

def noisyNotificationMethods : Array Json := #[
  "item/started", "item/completed",
  "item/agentMessage/delta", "item/plan/delta",
  "item/reasoning/textDelta", "item/reasoning/summaryTextDelta",
  "item/reasoning/summaryPartAdded", "item/commandExecution/outputDelta",
  "item/commandExecution/terminalInteraction", "item/fileChange/outputDelta",
  "item/fileChange/patchUpdated", "item/mcpToolCall/progress",
  "item/autoApprovalReview/started", "item/autoApprovalReview/completed",
  "command/exec/outputDelta", "process/outputDelta",
  "thread/realtime/outputAudio/delta", "thread/realtime/transcript/delta"
]

def responseId? (json : Json) : Option Nat := optionalNat json "id"

partial def awaitResponse (connection : Connection) (id : Nat)
    (deferred : List Json := []) : IO (Json × List Json) := do
  let text ← receiveText connection
  let json ← match Json.parse text with
    | .ok json => pure json
    | .error message => throw (IO.userError s!"App Server JSON: {message}")
  if responseId? json = some id then
    if json.getObjVal? "error" |>.isOk then
      throw (IO.userError s!"App Server rejected request {id}: {json.compress}")
    pure (json, deferred.reverse)
  else awaitResponse connection id (json :: deferred)

inductive ResumeTurnState where
  | completed
  | interrupted
  | failed (kind : FailureKind)
  | inProgress
  deriving Repr, DecidableEq

structure ResumeTurn where
  id : String
  state : ResumeTurnState
  clientIds : List String
  deriving Repr, DecidableEq

structure ResumeSnapshot where
  active : Bool
  turns : List ResumeTurn
  deriving Repr, DecidableEq

def jsonArray (json : Json) (name : String) : Array Json :=
  match json.getObjValD name with
  | .arr values => values
  | _ => #[]

def resumeTurn (json : Json) : Except String ResumeTurn := do
  let id ← match optionalString json "id" with
    | some id => pure id
    | none => throw "thread/resume turn omitted id"
  let state ← match optionalString json "status" with
    | some "completed" => pure .completed
    | some "interrupted" => pure .interrupted
    | some "inProgress" => pure .inProgress
    | some "failed" =>
        let error := json.getObjValD "error"
        pure (.failed (classifyInfo (error.getObjValD "codexErrorInfo")))
    | some other => throw s!"thread/resume returned unknown turn status {other}"
    | none => throw "thread/resume turn omitted status"
  let items := jsonArray json "items" |>.toList
  let clientIds := items.filterMap fun item =>
    if optionalString item "type" = some "userMessage" then
      optionalString item "clientId"
    else none
  pure { id, state, clientIds }

def resumeSnapshot (response : Json) (expectedThread : String) : Except String ResumeSnapshot := do
  let result := response.getObjValD "result"
  let thread := result.getObjValD "thread"
  let id ← match optionalString thread "id" with
    | some id => pure id
    | none => throw "thread/resume omitted thread.id"
  if id != expectedThread then
    throw s!"thread/resume returned {id}, expected {expectedThread}"
  let status := thread.getObjValD "status"
  let active ← match optionalString status "type" with
  | some "active" => pure true
  | some "idle" => pure false
  | some other => throw s!"thread/resume returned non-runnable status {other}"
  | none => throw "thread/resume omitted thread.status.type"
  let page : Json ← match result.getObjVal? "initialTurnsPage" with
    | Except.ok (Json.obj fields) => pure (Json.obj fields)
    | Except.ok _ => throw "thread/resume initialTurnsPage is not an object"
    | Except.error _ => throw "thread/resume omitted bounded initialTurnsPage"
  let turnJson ← match page.getObjVal? "data" with
    | Except.ok (Json.arr turns) => pure turns
    | Except.ok _ => throw "thread/resume initialTurnsPage.data is not an array"
    | Except.error _ => throw "thread/resume initialTurnsPage omitted data"
  let mut turns := []
  for turn in turnJson do
    turns := (turns.concat (← resumeTurn turn))
  pure { active, turns }

def ResumeSnapshot.turnForClient (snapshot : ResumeSnapshot) (key : String) :
    Option ResumeTurn :=
  snapshot.turns.find? fun turn => turn.clientIds.contains key

def ResumeSnapshot.turnById (snapshot : ResumeSnapshot) (id : String) :
    Option ResumeTurn :=
  snapshot.turns.find? fun turn => turn.id = id

def ResumeTurn.failure? (turn : ResumeTurn) (thread : String) : Option FailedTurn :=
  match turn.state with
  | .failed kind => some { threadId := thread, turnId := turn.id, kind }
  | _ => none

def ResumeSnapshot.failureForTurn (snapshot : ResumeSnapshot)
    (thread turnId : String) : Option FailedTurn := do
  let turn ← snapshot.turnById turnId
  match turn.state with
  | .failed kind => some { threadId := thread, turnId, kind }
  | _ => none

theorem ResumeSnapshot.failure_is_exact {snapshot : ResumeSnapshot}
    {thread turnId : String} {failure : FailedTurn}
    (found : snapshot.failureForTurn thread turnId = some failure) :
    failure.threadId = thread ∧ failure.turnId = turnId := by
  unfold ResumeSnapshot.failureForTurn at found
  cases observed : snapshot.turnById turnId with
  | none => simp [observed] at found
  | some turn =>
      rw [observed] at found
      cases state : turn.state with
      | completed => simp [state] at found
      | interrupted => simp [state] at found
      | inProgress => simp [state] at found
      | failed kind =>
          simp [state] at found
          subst failure
          simp

inductive ReconnectDecision where
  | clear
  | keep (ticket : Ticket)
  deriving Repr, DecidableEq

/-- Reconnect reconciliation is a pure state transition. A persisted client
    key decides whether Codex accepted the continuation. If no such turn exists,
    a disconnected request returns to `waiting` with the same correlation key. -/
def Ticket.afterReconnect (ticket : Ticket) (observed : Option ResumeTurnState)
    (threadActive : Bool) : ReconnectDecision :=
  match observed with
  | some .completed => .clear
  | some .interrupted => .keep { ticket with phase := .stopped }
  | some .inProgress => .keep { ticket with phase := .running }
  | some (.failed _) => .keep { ticket with phase := .stopped }
  | none =>
      if threadActive then .keep ticket
      else if ticket.phase = .compacting || ticket.phase = .submitting ||
          ticket.phase = .running then
        .keep { ticket with phase := .waiting }
      else .keep ticket

@[simp] theorem Ticket.completed_reconnect_clears (ticket : Ticket) (active : Bool) :
    ticket.afterReconnect (some .completed) active = .clear := by
  simp [Ticket.afterReconnect]

@[simp] theorem Ticket.active_unobserved_reconnect_does_not_replay
    (ticket : Ticket) : ticket.afterReconnect none true = .keep ticket := by
  simp [Ticket.afterReconnect]

@[simp] theorem Ticket.accepted_reconnect_is_not_waiting
    (ticket : Ticket) (active : Bool) :
    ticket.afterReconnect (some .inProgress) active =
      .keep { ticket with phase := .running } := by
  simp [Ticket.afterReconnect]

theorem Ticket.reconnect_preserves_key {ticket next : Ticket} {observed active}
    (reconciled : ticket.afterReconnect observed active = .keep next) :
    next.key = ticket.key := by
  cases observed with
  | none =>
      simp only [Ticket.afterReconnect] at reconciled
      split at reconciled
      · cases reconciled; rfl
      · split at reconciled <;> cases reconciled <;> rfl
  | some state =>
      cases state <;> simp [Ticket.afterReconnect] at reconciled
      all_goals cases reconciled; rfl

/-- If resume reported an active turn without Eggshell's client key, wait for
    that turn to finish before returning an unacknowledged request to dispatch.
    The correlation key is retained across this at-least-once boundary. -/
def Ticket.afterUnidentifiedCompletion (ticket : Ticket) : Ticket :=
  if ticket.activeTurn.isNone &&
      (ticket.phase = .submitting || ticket.phase = .running) then
    { ticket with phase := .waiting }
  else ticket

@[simp] theorem Ticket.unidentified_completion_preserves_key (ticket : Ticket) :
    ticket.afterUnidentifiedCompletion.key = ticket.key := by
  unfold Ticket.afterUnidentifiedCompletion
  split <;> rfl

/-- Resume the thread and report whether Codex already has an active turn.
    Reconnect must not replay an unacknowledged `turn/start` while that turn is
    still running. -/
def initializeConnection (connection : Connection) (thread : String) :
    IO (ResumeSnapshot × List Json) := do
  sendJson connection <| request 1 "initialize" <| Json.mkObj [
    ("clientInfo", Json.mkObj [
      ("name", "eggshell-recovery"), ("version", "0.1.0")]),
    ("capabilities", Json.mkObj [
      ("optOutNotificationMethods", Json.arr noisyNotificationMethods)])]
  let (_, beforeInitialized) ← awaitResponse connection 1
  sendJson connection (notification "initialized")
  sendJson connection <| request 2 "thread/resume" <|
    Json.mkObj [
      ("threadId", thread),
      ("excludeTurns", true),
      ("initialTurnsPage", Json.mkObj [
        ("limit", 16), ("sortDirection", "desc"), ("itemsView", "summary")])]
  let (response, beforeResume) ← awaitResponse connection 2
  pure (← IO.ofExcept (resumeSnapshot response thread),
    beforeInitialized ++ beforeResume)

def retryRequestWithKey (id : Nat) (thread original key : String) : Json :=
  request id "turn/start" <| Json.mkObj [
    ("threadId", thread),
    ("clientUserMessageId", key),
    ("input", Json.arr #[Json.mkObj [
      ("type", "text"), ("text", continuationPrompt original)]])]

def compactRequest (id : Nat) (thread : String) : Json :=
  request id "thread/compact/start" <| Json.mkObj [("threadId", thread)]

def Status.ownedBy (status : Status) (owner : String) : Bool :=
  status.owner == some owner

@[simp] theorem Status.different_owner_rejected {status : Status} {owner : String}
    (different : status.owner ≠ some owner) : status.ownedBy owner = false := by
  simp [Status.ownedBy, different]

def ownerCurrent (session owner : String) : IO Bool :=
  withSession session fun files => do
    let status ← readStatus files
    pure (status.ownedBy owner)

def processAlive (pid : Nat) : IO Bool := do
  try
    let _ ← IO.Process.getPriority ⟨pid.toUInt64⟩
    pure true
  catch _ => pure false

def reconnectDelay (attempt : Nat) : Nat :=
  match attempt with
  | 0 => 1000
  | 1 => 2000
  | 2 => 5000
  | 3 => 15 * 1000
  | _ => 60 * 1000

theorem reconnect_delay_positive (attempt : Nat) : 0 < reconnectDelay attempt := by
  cases attempt with
  | zero => simp [reconnectDelay]
  | succ attempt =>
    cases attempt with
    | zero => simp [reconnectDelay]
    | succ attempt =>
      cases attempt with
      | zero => simp [reconnectDelay]
      | succ attempt =>
        cases attempt <;> simp [reconnectDelay]

def makeTicket (thread rootTurn : String) (kind : FailureKind)
    (generation attempt now : Nat)
    (phase : Phase) (delay : Nat := 0) : Ticket := {
  sourceTurn := rootTurn
  kind
  generation
  attempt
  scheduledAt := now
  dueAt := now + delay
  key := retryKey thread rootTurn generation attempt
  phase
}

def admitFailure (session owner : String) (failure : FailedTurn) : IO Bool :=
  withSession session fun files => do
    let status ← readStatus files
    if !status.ownedBy owner || status.handledFailure = some failure.turnId then
      return false
    let some state ← (readJson? files.state : IO (Option ThreadState)) | return false
    let some pending ← (readJson? files.pending : IO (Option PendingTurn)) | return false
    let related := pending.turnId == failure.turnId ||
      status.ticket.any fun ticket => ticket.activeTurn == some failure.turnId
    if !related then return false
    let rootTurn := status.ticket.map (fun ticket => ticket.sourceTurn)
      |>.getD pending.turnId
    let attempt := status.ticket.map (fun ticket => ticket.attempt + 1) |>.getD 0
    let now ← IO.monoMsNow
    match plan state.retryAutomatically failure.kind attempt with
    | .stop =>
        writeStatus files {
          status with
          handledFailure := some failure.turnId
          ticket := some (makeTicket failure.threadId rootTurn failure.kind state.retryGeneration
            attempt now .stopped)
          forceNow := false
          message := "failure is not retryable"
        }
        pure false
    | .after delay =>
        writeStatus files {
          status with
          handledFailure := some failure.turnId
          ticket := some (makeTicket failure.threadId rootTurn failure.kind state.retryGeneration
            attempt now .waiting delay)
          forceNow := false
          message := s!"retry scheduled after {delay} ms"
        }
        pure true

/- The lock orders dispatch before or after a newer user prompt; never between. -/
def dispatchDue (connection : Connection) (session thread owner : String)
    (requestId : Nat) : IO Nat :=
  withSession session fun files => do
    let status ← readStatus files
    if !status.ownedBy owner then return requestId
    let some ticket := status.ticket | return requestId
    let some state ← (readJson? files.state : IO (Option ThreadState)) | return requestId
    let some pending ← (readJson? files.pending : IO (Option PendingTurn)) | return requestId
    let now ← IO.monoMsNow
    match ticket.nextDispatch state.retryAutomatically state.retryGeneration
        pending.turnId now status.forceNow status.threadActive with
    | none =>
      if !leaseValid state.retryAutomatically ticket.generation state.retryGeneration
          ticket.sourceTurn pending.turnId then
        writeStatus files {
          status with
          ticket := none
          forceNow := false
          message := "retry cancelled by newer user work or !egg"
        }
      pure requestId
    | some (.compact _) =>
      let ticket := { ticket with phase := .compacting }
      writeStatus files {
        status with
        ticket := some ticket
        forceNow := false
        message := "compacting Codex history before context recovery"
      }
      sendJson connection (compactRequest requestId thread)
      pure (requestId + 1)
    | some (.continue key) =>
      let ticket := { ticket with phase := .submitting }
      writeStatus files {
        status with
        ticket := some ticket
        forceNow := false
        message := "starting recovery turn"
      }
      sendJson connection (retryRequestWithKey requestId thread
        (originalPrompt pending.prompt) key)
      pure (requestId + 1)

def rescheduleRequest (session owner : String) (failureId : Option String := none) : IO Unit := do
  withSession session fun files => do
    let status ← readStatus files
    if !status.ownedBy owner then return
    if failureId.isSome && status.handledFailure = failureId then return
    let some ticket := status.ticket | return
    let some state ← (readJson? files.state : IO (Option ThreadState)) | return
    let attempt := ticket.attempt + 1
    let now ← IO.monoMsNow
    match plan state.retryAutomatically ticket.kind attempt with
    | .stop =>
      writeStatus files {
        status with
        ticket := some {
          ticket with
          attempt
          phase := .stopped
        }
        handledFailure := failureId.orElse fun _ => status.handledFailure
        forceNow := false
        message := "recovery request is not retryable"
      }
    | .after delay =>
      writeStatus files {
        status with
        ticket := some {
          ticket with
          attempt
          scheduledAt := now
          dueAt := now + delay
          phase := .waiting
        }
        handledFailure := failureId.orElse fun _ => status.handledFailure
        forceNow := false
        message := s!"recovery request retry scheduled after {delay} ms"
      }

def markCompactionCompleted (session owner : String) : IO Unit := do
  withSession session fun files => do
    let status ← readStatus files
    if !status.ownedBy owner then return
    let some ticket := status.ticket | return
    if ticket.phase != .compacting then return
    let now ← IO.monoMsNow
    writeStatus files {
      status with
      ticket := some {
        ticket with
        compacted := true
        phase := .waiting
        scheduledAt := now
        dueAt := now
      }
      threadActive := false
      message := "context compacted; continuation is ready"
    }

def noteTurnStarted (session owner turnId : String) (clientIds : List String) : IO Unit := do
  withSession session fun files => do
    let status ← readStatus files
    if !status.ownedBy owner then return
    let ticket := status.ticket.map fun ticket =>
      if clientIds.contains ticket.key then
        { ticket with activeTurn := some turnId, phase := .running }
      else ticket
    writeStatus files {
      status with
      ticket
      threadActive := true
      message := if ticket.any fun current => current.activeTurn == some turnId then
        "recovery turn is running" else "Codex turn is active"
    }

def noteRequestAccepted (session owner : String) (turnId : Option String) : IO Unit := do
  withSession session fun files => do
    let status ← readStatus files
    if !status.ownedBy owner then return
    let some ticket := status.ticket | return
    if ticket.phase = .submitting then
      writeStatus files {
        status with
        ticket := some { ticket with activeTurn := turnId, phase := .running }
        threadActive := true
        message := "recovery turn accepted"
      }
    else if ticket.phase = .compacting then
      writeStatus files { status with message := "context compaction accepted" }

def noteCompletedTurn (session owner turnId : String) : IO Unit := do
  withSession session fun files => do
    let status ← readStatus files
    if !status.ownedBy owner then return
    match status.ticket with
    | some ticket =>
        if ticket.phase = .compacting then
          let now ← IO.monoMsNow
          writeStatus files {
            status with
            ticket := some {
              ticket with
              compacted := true
              phase := .waiting
              scheduledAt := now
              dueAt := now
            }
            threadActive := false
            message := "context compacted; continuation is ready"
          }
        else if ticket.activeTurn = some turnId then
          noteUserWork files
        else
          let next := ticket.afterUnidentifiedCompletion
          writeStatus files {
            status with
            ticket := some next
            threadActive := false
            message := if next.phase = .waiting then
              "unacknowledged recovery may be retried" else status.message
          }
    | none => writeStatus files { status with threadActive := false }

inductive ReconcileEffect where
  | none
  | completed
  | failed (failure : FailedTurn)

def reconcileSnapshot (session thread owner : String)
    (snapshot : ResumeSnapshot) : IO Unit := do
  let effect : ReconcileEffect ← withSession session fun files => do
    let status ← readStatus files
    if !status.ownedBy owner then return ReconcileEffect.none
    let some pending ← (readJson? files.pending : IO (Option PendingTurn)) |
      return ReconcileEffect.none
    let status := { status with threadActive := snapshot.active }
    if let some ticket := status.ticket then
      let observed := snapshot.turnForClient ticket.key
      match ticket.afterReconnect (observed.map (fun turn => turn.state)) snapshot.active with
      | .clear =>
          writeStatus files {
            status with
            ticket := none
            handledFailure := none
            forceNow := false
            message := "recovery turn completed while reconnecting"
          }
          return ReconcileEffect.completed
      | .keep next =>
          let next := match observed with
            | some turn => { next with activeTurn := some turn.id }
            | none => next
          let message := match observed.map (fun turn => turn.state) with
            | some .interrupted => "recovery turn was interrupted"
            | some .inProgress => "recovery turn is already active"
            | some (.failed _) => "recovery failure recovered from App Server"
            | some .completed => "recovery turn completed while reconnecting"
            | none => if snapshot.active then "another Codex turn is active"
              else "disconnected request reconciled; retry remains pending"
          writeStatus files { status with ticket := some next, message := message }
          if let some observed := observed then
            if let some failure := observed.failure? thread then
              return ReconcileEffect.failed failure
          return ReconcileEffect.none
    writeStatus files status
    if let some failure := snapshot.failureForTurn thread pending.turnId then
      return ReconcileEffect.failed failure
    if let some observed := snapshot.turnById pending.turnId then
      if observed.state = .completed then return ReconcileEffect.completed
    pure ReconcileEffect.none
  match effect with
  | .none => pure ()
  | .completed =>
      withSession session fun files => do
        let status ← readStatus files
        if status.ownedBy owner then noteUserWork files
  | .failed failure =>
      let _ ← admitFailure session owner failure
      pure ()

def processMessage (_connection : Connection) (session thread owner : String)
    (requestId : Nat) (json : Json) : IO Nat := do
  if let some usage := Usage.notification? json then
    if usage.threadId = thread then
      withSession session fun files => recordUsage files usage
    pure requestId
  else if let some failure := failedTurn? json then
    if failure.threadId = thread then
      let compacting ← withSession session fun files => do
        let status ← readStatus files
        if status.ownedBy owner then
          writeStatus files { status with threadActive := false }
        pure (status.ownedBy owner && status.ticket.any fun ticket =>
          ticket.phase = .compacting)
      if compacting then
        rescheduleRequest session owner (some failure.turnId)
      else
        let _ ← admitFailure session owner failure
      pure requestId
    else pure requestId
  else if legacyCompactedThread? json = some thread then
    markCompactionCompleted session owner
    pure requestId
  else if let some (startedThread, turnId, clientIds) := startedTurn? json then
    if startedThread = thread then noteTurnStarted session owner turnId clientIds
    pure requestId
  else if let some (completedThread, turnId) := completedTurn? json then
    if completedThread = thread then noteCompletedTurn session owner turnId
    pure requestId
  else if optionalString json "method" |>.isSome then
    /- Approval and user-input requests are broadcast to every client attached
       to the thread. The interactive Codex client remains their reviewer; this
       observer neither accepts nor rejects them. -/
    pure requestId
  else if let some id := responseId? json then
    if id ≥ 100 && (json.getObjVal? "error").isOk then
      rescheduleRequest session owner
      pure requestId
    else
      if id ≥ 100 then
        noteRequestAccepted session owner (responseTurnId? json)
      pure requestId
  else pure requestId

inductive LoopEvent where
  | message (json : Json)
  | tick

def receiveEvent (connection : Connection) : IO LoopEvent := do
  let text ← receiveText connection
  let json ← match Json.parse text with
    | .ok json => pure json
    | .error message => throw (IO.userError s!"App Server JSON: {message}")
  pure (.message json)

def touchOwner (session owner : String) : IO Unit := do
  withSession session fun files => do
    let status ← readStatus files
    if !status.ownedBy owner then return
    let now ← IO.monoMsNow
    if status.ownerHeartbeat.any fun previous => now - previous < 2000 then return
    writeStatus files { status with ownerHeartbeat := some now }

/- `receiveEvent` remains live while the timer wins, so ping/pong and App Server
   notifications continue during arbitrarily long quota delays. -/
partial def observe (connection : Connection) (session thread owner : String)
    (requestId : Nat := 100) (receiving : Option (Task (Except IO.Error LoopEvent)) := none) :
    IO Unit := do
  if !(← ownerCurrent session owner) then IO.Process.exit 0
  let receiveTask ← match receiving with
    | some task => pure task
    | none => IO.asTask (receiveEvent connection) .dedicated
  let timerTask ← IO.asTask (do IO.sleep 1000; pure .tick) .dedicated
  let (result, remaining) ← IO.waitAny' [receiveTask, timerTask]
  match result with
  | .error error => throw error
  | .ok (.message json) =>
      let requestId ← processMessage connection session thread owner requestId json
      observe connection session thread owner requestId none
  | .ok .tick =>
      touchOwner session owner
      let requestId ← dispatchDue connection session thread owner requestId
      let receiving := remaining.head?
      observe connection session thread owner requestId receiving

def markConnection (session owner state message : String) : IO Unit :=
  withSession session fun files => do
    let status ← readStatus files
    if status.ownedBy owner then do
      let now ← IO.monoMsNow
      writeStatus files {
        status with
        connection := state
        ownerHeartbeat := some now
        message
      }

partial def waitForOwner (session owner : String) (milliseconds : Nat) : IO Bool := do
  if !(← ownerCurrent session owner) then return false
  if milliseconds = 0 then return true
  IO.sleep (min 1000 milliseconds).toUInt32
  waitForOwner session owner (milliseconds - min 1000 milliseconds)

partial def supervise (session thread owner : String)
    (endpoint : Endpoint) (reconnectAttempt : Nat := 0) : IO UInt32 := do
  if !(← ownerCurrent session owner) then return 0
  try
    markConnection session owner "connecting" "connecting to Codex App Server"
    let connection ← connect endpoint
    let (snapshot, deferred) ← initializeConnection connection thread
    markConnection session owner "ready"
      (if snapshot.active then "Codex turn is already active" else
        "automatic retry is available")
    let mut requestId := 100
    for message in deferred do
      requestId ← processMessage connection session thread owner requestId message
    reconcileSnapshot session thread owner snapshot
    observe connection session thread owner requestId
    pure 0
  catch error =>
    if !(← ownerCurrent session owner) then return 0
    markConnection session owner "reconnecting" error.toString
    let delay := reconnectDelay reconnectAttempt
    if ← waitForOwner session owner delay then
      supervise session thread owner endpoint (reconnectAttempt + 1)
    else pure 0

def observer (session thread rawEndpoint owner : String) : IO UInt32 := do
  let endpoint ← match parseEndpoint rawEndpoint with
    | .ok endpoint => pure endpoint
    | .error message =>
        markConnection session owner "unavailable" message
        return 1
  let claimed ← withSession session fun files => do
    let status ← readStatus files
    if !status.ownedBy owner then return false
    let pid := (← IO.Process.getId).toUInt64.toNat
    let now ← IO.monoMsNow
    writeStatus files {
      status with
      ownerPid := some pid
      ownerHeartbeat := some now
      threadId := some thread
      connection := "connecting"
      message := "connecting to Codex App Server"
    }
    pure true
  if !claimed then return 0
  supervise session thread owner endpoint

def endpointFromHook (input : Json) : Option String :=
  optionalString input "_eggshell_app_server_url"

def threadFromHook (input : Json) (fallback : String) : String :=
  (optionalString input "_eggshell_thread_id").getD fallback

def compatibleIdentity (session thread : String) : Bool := session == thread

@[simp] theorem different_identity_rejected {session thread : String}
    (different : session ≠ thread) : compatibleIdentity session thread = false := by
  simp [compatibleIdentity, different]

def startObserverLocked (files : SessionFiles) (session thread endpoint : String)
    (force : Bool := false) : IO Bool := do
  let status ← readStatus files
  let now ← IO.monoMsNow
  let alive ← match status.ownerPid with
    | some pid => processAlive pid
    | none => pure false
  let fresh := ownerLeaseFresh now status
  let starting := fresh && status.ownerPid.isNone &&
    status.connection = "connecting"
  let same := status.endpoint = some endpoint && status.threadId = some thread
  if !force && same && fresh && (alive || starting) then return false
  let owner := Blake3.hex (← IO.getRandomBytes 32)
  writeStatus files {
    status with
    connection := "connecting"
    endpoint := some endpoint
    threadId := some thread
    owner := some owner
    ownerPid := none
    ownerStartedAt := some now
    ownerHeartbeat := none
    message := "starting App Server observer"
  }
  try
    let _ ← IO.Process.spawn {
      cmd := (← IO.appPath).toString
      args := #["codex-recovery", session, thread, endpoint, owner]
      stdin := .null
      stdout := .null
      stderr := .null
      setsid := true
    }
    pure true
  catch error =>
    let current ← readStatus files
    if current.ownedBy owner then
      writeStatus files {
        current with
        owner := none
        ownerPid := none
        ownerStartedAt := none
        ownerHeartbeat := none
        connection := "unavailable"
        message := error.toString
      }
    throw error

def register (session : String) (input : Json) : IO Unit := do
  withSession session fun files => do
    let some state ← (readJson? files.state : IO (Option ThreadState)) | return
    if !state.retryAutomatically then
      invalidateObserver files "automatic retry disabled"
      return
    match endpointFromHook input with
    | some endpoint =>
      let thread := threadFromHook input session
      if !compatibleIdentity session thread then
        invalidateObserver files "Codex hook session/thread identity mismatch"
        return
      let _ ← startObserverLocked files session thread endpoint
      pure ()
    | none =>
      let status ← readStatus files
      writeStatus files {
        status with
        connection := "unavailable"
        endpoint := none
        threadId := none
        owner := none
        ownerPid := none
        ownerStartedAt := none
        ownerHeartbeat := none
        threadActive := false
        message := "automatic retry needs Codex --remote plus EGGSHELL_APP_SERVER_URL"
      }

end Eggshell.Plugin.Recovery

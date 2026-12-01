module

public import Std

@[expose] public section
namespace Eggshell.Plugin.WorkerControl

inductive Stop where
  | superseded | deadline | shutdown
  deriving Repr, BEq, DecidableEq

/-- Stop intent is published before signaling the owned process. Keep the
first reason so later cleanup cannot relabel a cancellation as another cause. -/
def recordStop (before : Option Stop) (reason : Stop) : Option Stop :=
  before.or (some reason)

theorem record_first (before next : Stop) : recordStop (some before) next = some before := rfl
theorem record_initial (reason : Stop) : recordStop none reason = some reason := rfl

inductive Result (α : Type) where
  | reply (value : α)
  | interrupted (reason : Stop)
  | failed (message : String)
  deriving BEq

def finish (stopped : Option Stop) (answer : Except String α) : Result α :=
  match stopped with
  | some reason => .interrupted reason
  | none => match answer with
    | .ok value => .reply value
    | .error message => .failed message

def Result.value? : Result α → Option α
  | .reply value => some value
  | _ => none

theorem unrequested_error (message : String) :
    finish (α := α) none (.error message) = .failed message := rfl

theorem requested_stop (reason : Stop) (answer : Except String α) :
    finish (some reason) answer = .interrupted reason := rfl

theorem reply_requires_unstopped_success (stopped : Option Stop) (answer : Except String α)
    (value : α) (accepted : (finish stopped answer).value? = some value) :
    stopped = none ∧ answer = .ok value := by
  cases stopped <;> cases answer <;> simp_all [finish, Result.value?]

/-- The request captures an epoch before admission/spawn. Publication checks
the same epoch under the slot mutex, closing the launch/cancel race without
holding a mutex while the OS creates a process. `closed` never reopens. -/
structure State (α : Type) where
  closed : Bool := false
  epoch : Nat := 0
  active : Option α := none
  /-- Foreground requests include requests waiting for a preempted collector
  to release its owned process and gate. This is not a client quota. -/
  foreground : Nat := 0
  maintenance : Bool := false

def State.permits (state : State α) (epoch : Nat) : Bool :=
  !state.closed && state.epoch == epoch && state.active.isNone &&
    (!state.maintenance || state.foreground == 0)

def State.publish (state : State α) (epoch : Nat) (child : α) : Option (State α) :=
  if state.permits epoch then some {state with active := some child} else none

def State.cancel (state : State α) : State α := {state with epoch := state.epoch + 1}
def State.close (state : State α) : State α := {state.cancel with closed := true}
def State.forget (state : State α) : State α := {state with active := none}

/-- Only the first waiting foreground request invalidates the collector's
launch. Further requests do not invalidate foreground work already waiting. -/
def State.requestForeground (state : State α) : State α :=
  { (if state.maintenance && state.foreground == 0 then state.cancel else state) with
    foreground := state.foreground + 1 }

def State.releaseForeground (state : State α) : State α :=
  {state with foreground := state.foreground - 1}

/-- One foreground owner per chat. A subsequent hook must remain free to
persist its observation; it cannot queue behind a hung model/tool search. -/
def State.admitForeground (state : State α) : Option (State α) :=
  if !state.closed && state.foreground == 0 then some state.requestForeground else none

def State.beginMaintenance (state : State α) : Option (State α) :=
  if !state.closed && state.foreground == 0 && !state.maintenance && state.active.isNone then
    some {state with maintenance := true}
  else none

def State.endMaintenance (state : State α) : State α := {state with maintenance := false}

theorem foreground_counted (state : State α) :
    state.requestForeground.foreground = state.foreground + 1 := rfl

theorem foreground_released (state : State α) :
    state.requestForeground.releaseForeground.foreground = state.foreground := by
  simp [State.requestForeground, State.releaseForeground]

theorem foreground_not_queued (state : State α) (owned : state.foreground > 0) :
    state.admitForeground = none := by
  simp [State.admitForeground, Nat.ne_of_gt owned]

theorem foreground_admitted (state next : State α)
    (accepted : state.admitForeground = some next) :
    state.closed = false ∧ state.foreground = 0 ∧ next.foreground = 1 ∧
      next = state.requestForeground := by
  unfold State.admitForeground at accepted
  split at accepted
  · rename_i allowed
    have conditions : state.closed = false ∧ state.foreground = 0 := by
      simpa using allowed
    have same := (Option.some.inj accepted).symm
    exact ⟨conditions.1, conditions.2, by simp [same, foreground_counted, conditions.2], same⟩
  · contradiction

theorem foreground_preempts_first (state : State α)
    (background : state.maintenance = true) (first : state.foreground = 0) :
    state.requestForeground.epoch = state.epoch + 1 := by
  simp [State.requestForeground, background, first, State.cancel]

theorem waiting_foreground_preserves_epoch (state : State α)
    (waiting : state.foreground > 0) :
    state.requestForeground.epoch = state.epoch := by
  simp [State.requestForeground, Nat.ne_of_gt waiting]

theorem maintenance_rejects_foreground (state : State α)
    (waiting : state.foreground > 0) : state.beginMaintenance = none := by
  simp [State.beginMaintenance, Nat.ne_of_gt waiting]

theorem maintenance_launch_rejects_foreground (state : State α) (epoch : Nat)
    (background : state.maintenance = true) (waiting : state.foreground > 0) :
    state.permits epoch = false := by
  simp [State.permits, background, Nat.ne_of_gt waiting]

theorem maintenance_admitted (state next : State α)
    (accepted : state.beginMaintenance = some next) :
    state.closed = false ∧ state.foreground = 0 ∧ state.active = none ∧
      next = {state with maintenance := true} := by
  unfold State.beginMaintenance at accepted
  split at accepted
  · rename_i allowed
    have conditions : state.closed = false ∧ state.foreground = 0 ∧
        state.maintenance = false ∧ state.active = none := by
      simpa [and_assoc] using allowed
    exact ⟨conditions.1, conditions.2.1, conditions.2.2.2,
      (Option.some.inj accepted).symm⟩
  · contradiction

theorem maintenance_cleanup_preserves_requests (state : State α) :
    state.endMaintenance.foreground = state.foreground ∧
      state.endMaintenance.epoch = state.epoch ∧
      state.endMaintenance.closed = state.closed := ⟨rfl, rfl, rfl⟩

/-- This is the response decision executed under the same mutex as publication,
cancellation and closing. An otherwise valid reply from an obsolete request
cannot become an acknowledgment. A previously recorded stop keeps its cause. -/
def State.classify (state : State α) (epoch : Nat) (stopped : Option Stop)
    (answer : Except String β) : Result β :=
  let intent := if state.closed then recordStop stopped .shutdown
    else if state.epoch != epoch then recordStop stopped .superseded
    else stopped
  finish intent answer

theorem classified_reply_is_current (state : State α) (epoch : Nat)
    (stopped : Option Stop) (answer : Except String β) (value : β)
    (accepted : (state.classify epoch stopped answer).value? = some value) :
    state.closed = false ∧ state.epoch = epoch ∧ stopped = none ∧ answer = .ok value := by
  cases closed : state.closed with
  | false =>
    by_cases current : state.epoch = epoch
    · have valid := reply_requires_unstopped_success stopped answer value
        (by simpa [State.classify, closed, current] using accepted)
      exact ⟨rfl, current, valid⟩
    · cases stopped <;>
        simp [State.classify, closed, current, recordStop, finish, Result.value?] at accepted
  | true =>
    cases stopped <;> simp [State.classify, closed, recordStop, finish, Result.value?] at accepted

theorem closed_never_acknowledges (state : State α) (epoch : Nat)
    (stopped : Option Stop) (answer : Except String β) (closed : state.closed = true) :
    (state.classify epoch stopped answer).value? = none := by
  cases stopped <;> simp [State.classify, closed, recordStop, finish, Result.value?]

theorem obsolete_never_acknowledges (state : State α) (epoch : Nat)
    (stopped : Option Stop) (answer : Except String β) (obsolete : state.epoch ≠ epoch) :
    (state.classify epoch stopped answer).value? = none := by
  cases closed : state.closed <;> cases stopped <;>
    simp [State.classify, closed, obsolete, recordStop, finish, Result.value?]

theorem classified_stop_is_sticky (state : State α) (epoch : Nat)
    (reason : Stop) (answer : Except String β) :
    state.classify epoch (some reason) answer = .interrupted reason := by
  cases closed : state.closed <;>
    simp [State.classify, closed, recordStop, finish]

theorem publication_requires_current_request (state : State α) (epoch : Nat)
    (child : α) (after : State α) (published : state.publish epoch child = some after) :
    state.closed = false ∧ state.epoch = epoch ∧ state.active = none ∧
      after = {state with active := some child} := by
  unfold State.publish at published
  split at published
  · rename_i allowed
    have conditions : state.closed = false ∧ state.epoch = epoch ∧ state.active = none ∧
        (state.maintenance = false ∨ state.foreground = 0) := by
      simpa [State.permits, and_assoc] using allowed
    exact ⟨conditions.1, conditions.2.1, conditions.2.2.1, (Option.some.inj published).symm⟩
  · contradiction

theorem closed_never_publishes (state : State α) (epoch : Nat) (child : α)
    (closed : state.closed = true) : state.publish epoch child = none := by
  simp [State.publish, State.permits, closed]

theorem close_rejects_every_launch (state : State α) (epoch : Nat) (child : α) :
    state.close.publish epoch child = none := closed_never_publishes _ _ _ rfl

theorem cancellation_rejects_old_launch (state : State α) (epoch : Nat) (child : α)
    (older : epoch ≤ state.epoch) : state.cancel.publish epoch child = none := by
  have different : state.epoch + 1 ≠ epoch := by omega
  simp [State.publish, State.permits, State.cancel, different]

theorem active_not_overwritten (state : State α) (epoch : Nat) (old child : α)
    (active : state.active = some old) : state.publish epoch child = none := by
  simp [State.publish, State.permits, active]

theorem cleanup_does_not_reopen (state : State α) (closed : state.closed = true)
    (epoch : Nat) (child : α) : state.forget.publish epoch child = none :=
  closed_never_publishes _ _ _ closed

theorem cancel_does_not_reopen (state : State α) (closed : state.closed = true) :
    state.cancel.closed = true := closed

end Eggshell.Plugin.WorkerControl

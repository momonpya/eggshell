module

public import Eggshell.Continuation
public import Eggshell.Usage

@[expose] public section

namespace Eggshell.Plugin.Episode

open Lean

inductive Mode where
  | off
  | observe
  | controller
  deriving Repr, DecidableEq

def Mode.parse : String → Mode
  | "off" => .off
  | "controller" => .controller
  | _ => .observe

structure Pressure where
  rollingTokens : Nat
  rollingModelSteps : Nat
  episodeTokens : Nat
  episodeModelSteps : Nat
  deriving Repr, DecidableEq

def pressure (usage : Usage.State) : Pressure := {
  rollingTokens := Usage.rollingTokens usage
  rollingModelSteps := Usage.rollingUpdates usage
  episodeTokens := usage.episodeTokens
  episodeModelSteps := usage.episodeModelSteps
}

def softCap (limit percent : Nat) : Nat := limit * Nat.min percent 100 / 100

def reaches (value limit percent : Nat) : Bool :=
  limit != 0 && softCap limit percent ≤ value

/-- Optimization pressure grows after every verified transport, preventing a
    finite investigation from being interrupted at the same boundary forever. -/
def episodeLimit (limit generation : Nat) : Nat := limit * 2 ^ generation

def pressured (pending : PendingTurn) (usage : Usage.State) : Bool :=
  let observed := pressure usage
  reaches observed.rollingTokens pending.rollingTpmLimit pending.softLimitPercent ||
    reaches observed.rollingModelSteps pending.rollingRpmLimit pending.softLimitPercent ||
    reaches observed.episodeTokens
      (episodeLimit pending.maxEpisodeTokens pending.episodeGeneration)
      pending.softLimitPercent ||
    reaches observed.episodeModelSteps
      (episodeLimit pending.maxEpisodeModelSteps pending.episodeGeneration)
      pending.softLimitPercent

inductive Recommendation where
  | continue
  | prepareFresh
  deriving Repr, DecidableEq

def recommend (pending : PendingTurn) (usage : Usage.State) : Recommendation :=
  if Mode.parse pending.episodeMode = .off || !pressured pending usage then
    .continue
  else .prepareFresh

theorem under_every_limit_continues {pending : PendingTurn} {usage : Usage.State}
    (safe : pressured pending usage = false) : recommend pending usage = .continue := by
  simp [recommend, safe]

/-- The controller may start a physical episode only after one atomic promotion. -/
structure StartGate where
  terminalToolBoundary : Bool
  interruptedConfirmed : Bool
  promotionCommitted : Bool
  head : Continuation.Head
  budget : Nat

def StartGate.ready (gate : StartGate) : Bool :=
  gate.terminalToolBoundary && gate.interruptedConfirmed && gate.promotionCommitted &&
    gate.head.resolved && gate.head.fits gate.budget

theorem ready_requires_promotion_and_resolved_head {gate : StartGate}
    (ready : gate.ready = true) :
    gate.promotionCommitted = true ∧ gate.head.resolved = true ∧
      gate.head.fits gate.budget = true := by
  simp [StartGate.ready] at ready
  exact ⟨ready.1.1.2, ready.1.2, ready.2⟩

theorem ready_requires_terminal_interruption {gate : StartGate}
    (ready : gate.ready = true) :
    gate.terminalToolBoundary = true ∧ gate.interruptedConfirmed = true := by
  simp [StartGate.ready] at ready
  exact ⟨ready.1.1.1.1, ready.1.1.1.2⟩

theorem unresolved_head_never_starts {gate : StartGate}
    (unresolved : gate.head.resolved = false) : gate.ready = false := by
  simp [StartGate.ready, unresolved]

theorem unpromoted_work_never_starts {gate : StartGate}
    (unpromoted : gate.promotionCommitted = false) : gate.ready = false := by
  simp [StartGate.ready, unpromoted]

/-- A fresh episode is an optimization only when transport plus restart is cheaper. -/
def worthwhile (nativeHistoryTokens continuationTokens restartTokens : Nat) : Bool :=
  continuationTokens + restartTokens < nativeHistoryTokens

/-!
The runtime controller is a typed protocol.  Only `Promoted` carries the data
needed to create a new physical thread, so no transition can skip interruption,
atomic promotion, or construction of a resolved continuation head.
-/

structure Source where
  sessionId : String
  threadId : String
  turnId : String
  investigationId : String
  episodeGeneration : Nat := 0
  cwd : String
  prompt : String
  profile : String
  retryAutomatically : Bool
  deriving Repr, DecidableEq, ToJson, FromJson

structure Promoted where
  source : Source
  head : Continuation.Head
  frame : String
  deriving Repr, DecidableEq, ToJson, FromJson

inductive Control where
  | interrupting (source : Source) (requestId : Nat)
  | cooling (promoted : Promoted) (dueAtMs : Nat)
  | startingThread (promoted : Promoted) (requestId : Nat)
  | startingTurn (promoted : Promoted) (sessionId threadId : String) (requestId : Nat)
  | paused (promoted : Promoted) (reason : String)
  deriving Repr, DecidableEq, ToJson, FromJson

def Control.requestId? : Control → Option Nat
  | .interrupting _ requestId
  | .startingThread _ requestId
  | .startingTurn _ _ _ requestId => some requestId
  | .cooling _ _ | .paused _ _ => none

def Control.promoted? : Control → Option Promoted
  | .interrupting _ _ => none
  | .cooling promoted _
  | .startingThread promoted _
  | .startingTurn promoted _ _ _
  | .paused promoted _ => some promoted

def Control.source : Control → Source
  | .interrupting source _ => source
  | .cooling promoted _
  | .startingThread promoted _
  | .startingTurn promoted _ _ _
  | .paused promoted _ => promoted.source

def Control.beginThread (control : Control) (now requestId : Nat) : Option Control :=
  match control with
  | .cooling promoted dueAt =>
      if dueAt ≤ now then some (.startingThread promoted requestId) else none
  | _ => none

def Control.beginTurn (control : Control) (sessionId threadId : String)
    (requestId : Nat) : Option Control :=
  match control with
  | .startingThread promoted _ =>
      some (.startingTurn promoted sessionId threadId requestId)
  | _ => none

theorem beginThread_requires_promoted {control next : Control} {now requestId : Nat}
    (started : control.beginThread now requestId = some next) :
    ∃ promoted, control.promoted? = some promoted ∧
      next = .startingThread promoted requestId := by
  cases control with
  | cooling promoted dueAt =>
      simp [Control.beginThread] at started
      exact ⟨promoted, rfl, started.2.symm⟩
  | interrupting _ _ | startingThread _ _ | startingTurn _ _ _ _ | paused _ _ =>
      simp [Control.beginThread] at started

theorem beginTurn_preserves_promoted {control next : Control} {sessionId threadId : String}
    {requestId : Nat}
    (started : control.beginTurn sessionId threadId requestId = some next) :
    ∃ promoted, control.promoted? = some promoted ∧
      next = .startingTurn promoted sessionId threadId requestId := by
  cases control <;> simp [Control.beginTurn, Control.promoted?] at started ⊢
  all_goals simp_all

def rollingPressured (pending : PendingTurn) (usage : Usage.State) : Bool :=
  reaches (Usage.rollingTokens usage) pending.rollingTpmLimit pending.softLimitPercent ||
    reaches (Usage.rollingUpdates usage) pending.rollingRpmLimit pending.softLimitPercent

def episodePressured (pending : PendingTurn) (usage : Usage.State) : Bool :=
  reaches usage.episodeTokens
      (episodeLimit pending.maxEpisodeTokens pending.episodeGeneration)
      pending.softLimitPercent ||
    reaches usage.episodeModelSteps
      (episodeLimit pending.maxEpisodeModelSteps pending.episodeGeneration)
      pending.softLimitPercent

theorem next_generation_doubles_positive_limit {limit generation : Nat}
    (positive : 0 < limit) :
    episodeLimit limit generation < episodeLimit limit (generation + 1) := by
  simp only [episodeLimit]
  rw [Nat.pow_succ]
  apply Nat.mul_lt_mul_of_pos_left _ positive
  have powerPositive : 0 < 2 ^ generation := Nat.pow_pos (by omega)
  omega

/-- Conservative token estimate used only to decide whether transport is cheaper. -/
def continuationTokens (characters : Nat) : Nat := (characters + 3) / 4

def efficientTransport (usage : Usage.State) (frameCharacters : Nat) : Bool :=
  usage.episodeBaseInputTokens.any fun restartTokens =>
    worthwhile usage.episodeLastInputTokens (continuationTokens frameCharacters) restartTokens

/-- Rolling quota pressure is mandatory; an efficiency rollover must be cheaper. -/
def shouldRollover (pending : PendingTurn) (usage : Usage.State)
    (frameCharacters : Nat) : Bool :=
  rollingPressured pending usage ||
    (episodePressured pending usage && efficientTransport usage frameCharacters)

theorem inefficient_episode_pressure_does_not_roll {pending : PendingTurn}
    {usage : Usage.State} {frameCharacters : Nat}
    (rollingSafe : rollingPressured pending usage = false)
    (inefficient : efficientTransport usage frameCharacters = false) :
    shouldRollover pending usage frameCharacters = false := by
  simp [shouldRollover, rollingSafe, inefficient]

/-- Wait only for the rolling window.  Per-episode counters reset with the new thread. -/
def cooldownDueAt (now : Nat) (pending : PendingTurn) (usage : Usage.State) : Nat :=
  if rollingPressured pending usage then
    usage.recent.foldl (fun due event =>
      Nat.max due (event.observedAtMs + Usage.windowMilliseconds)) now
  else now

theorem cooldown_not_before_now (now : Nat) (pending : PendingTurn)
    (usage : Usage.State) : now ≤ cooldownDueAt now pending usage := by
  have fold_ge (events : List Usage.Event) (base : Nat) :
      base ≤ events.foldl (fun due event =>
        Nat.max due (event.observedAtMs + Usage.windowMilliseconds)) base := by
    induction events generalizing base with
    | nil => exact Nat.le_refl _
    | cons event rest induction =>
        simp only [List.foldl_cons]
        exact Nat.le_trans (Nat.le_max_left _ _) (induction _)
  unfold cooldownDueAt
  split
  · exact fold_ge usage.recent now
  · exact Nat.le_refl _

end Eggshell.Plugin.Episode

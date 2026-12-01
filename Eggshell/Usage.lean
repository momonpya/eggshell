module

public import Lean.Data.Json.FromToJson

@[expose] public section

namespace Eggshell.Usage

open Lean

/-- The six counters exposed by Codex `thread/tokenUsage/updated`. -/
structure Counts where
  totalTokens : Nat
  inputTokens : Nat
  cachedInputTokens : Nat
  cacheWriteInputTokens : Nat
  outputTokens : Nat
  reasoningOutputTokens : Nat
  deriving Repr, DecidableEq, ToJson, FromJson

namespace Counts

def zero : Counts := {
  totalTokens := 0
  inputTokens := 0
  cachedInputTokens := 0
  cacheWriteInputTokens := 0
  outputTokens := 0
  reasoningOutputTokens := 0
}

def componentwiseLE (older newer : Counts) : Bool :=
  older.totalTokens ≤ newer.totalTokens &&
  older.inputTokens ≤ newer.inputTokens &&
  older.cachedInputTokens ≤ newer.cachedInputTokens &&
  older.cacheWriteInputTokens ≤ newer.cacheWriteInputTokens &&
  older.outputTokens ≤ newer.outputTokens &&
  older.reasoningOutputTokens ≤ newer.reasoningOutputTokens

def subtract (newer older : Counts) : Counts := {
  totalTokens := newer.totalTokens - older.totalTokens
  inputTokens := newer.inputTokens - older.inputTokens
  cachedInputTokens := newer.cachedInputTokens - older.cachedInputTokens
  cacheWriteInputTokens := newer.cacheWriteInputTokens - older.cacheWriteInputTokens
  outputTokens := newer.outputTokens - older.outputTokens
  reasoningOutputTokens := newer.reasoningOutputTokens - older.reasoningOutputTokens
}

def isZero (usage : Counts) : Bool := usage = zero

@[simp] theorem subtract_self (usage : Counts) : usage.subtract usage = zero := by
  cases usage
  simp [subtract, zero]

theorem subtract_nonnegative (newer older : Counts) :
    0 ≤ (newer.subtract older).totalTokens ∧
    0 ≤ (newer.subtract older).inputTokens ∧
    0 ≤ (newer.subtract older).cachedInputTokens ∧
    0 ≤ (newer.subtract older).cacheWriteInputTokens ∧
    0 ≤ (newer.subtract older).outputTokens ∧
    0 ≤ (newer.subtract older).reasoningOutputTokens := by
  omega

end Counts

structure Notification where
  threadId : String
  turnId : String
  total : Counts
  last : Counts
  modelContextWindow : Option Nat
  deriving Repr, DecidableEq

structure Baseline where
  threadId : String
  turnId : String
  total : Counts
  deriving Repr, DecidableEq, ToJson, FromJson

/-- One positive change of Codex's cumulative thread counters. -/
structure Event where
  observedAtMs : Nat
  threadId : String
  turnId : String
  delta : Counts
  last : Counts
  deriving Repr, DecidableEq, ToJson, FromJson

structure State where
  baseline : Option Baseline := none
  recent : List Event := []
  /-- Positive usage observed since this physical episode was attached. -/
  episodeTokens : Nat := 0
  episodeModelSteps : Nat := 0
  /-- Input cost of the first observed request in this physical episode. -/
  episodeBaseInputTokens : Option Nat := none
  /-- Input cost of the most recently observed request. -/
  episodeLastInputTokens : Nat := 0
  counterResets : Nat := 0
  deriving Repr, DecidableEq, ToJson, FromJson

def windowMilliseconds : Nat := 60 * 1000

def withinWindow (now : Nat) (event : Event) : Bool :=
  event.observedAtMs ≤ now && now < event.observedAtMs + windowMilliseconds

def prune (now : Nat) (events : List Event) : List Event :=
  events.filter (withinWindow now)

theorem mem_prune {now : Nat} {events : List Event} {event : Event}
    (member : event ∈ prune now events) :
    event.observedAtMs ≤ now ∧
      now < event.observedAtMs + windowMilliseconds := by
  simp [prune, withinWindow] at member
  exact member.2

def update (now : Nat) (notification : Notification) (state : State) : State :=
  let recent := prune now state.recent
  let nextBaseline : Baseline := {
    threadId := notification.threadId
    turnId := notification.turnId
    total := notification.total
  }
  match state.baseline with
  | none => { state with
      baseline := some nextBaseline
      recent
      episodeBaseInputTokens := some notification.last.inputTokens
      episodeLastInputTokens := notification.last.inputTokens
    }
  | some baseline =>
      if baseline.threadId != notification.threadId then
        { state with
          baseline := some nextBaseline
          recent
          episodeTokens := 0
          episodeModelSteps := 0
          episodeBaseInputTokens := some notification.last.inputTokens
          episodeLastInputTokens := notification.last.inputTokens
        }
      else if !baseline.total.componentwiseLE notification.total then
        { state with
          baseline := some nextBaseline
          recent
          episodeTokens := 0
          episodeModelSteps := 0
          episodeBaseInputTokens := some notification.last.inputTokens
          episodeLastInputTokens := notification.last.inputTokens
          counterResets := state.counterResets + 1
        }
      else
        let delta := notification.total.subtract baseline.total
        if delta.isZero then
          { state with baseline := some nextBaseline, recent }
        else
          { state with
            baseline := some nextBaseline
            recent := recent ++ [{
              observedAtMs := now
              threadId := notification.threadId
              turnId := notification.turnId
              delta
              last := notification.last
            }]
            episodeTokens := state.episodeTokens + delta.totalTokens
            episodeModelSteps := state.episodeModelSteps + 1
            episodeBaseInputTokens := state.episodeBaseInputTokens.orElse fun _ =>
              some notification.last.inputTokens
            episodeLastInputTokens := notification.last.inputTokens
          }

@[simp] theorem repeated_cumulative_sample_adds_no_event
    (now : Nat) (notification : Notification) (recent : List Event)
    (resets : Nat) :
    (update now notification {
      baseline := some {
        threadId := notification.threadId
        turnId := notification.turnId
        total := notification.total
      }
      recent
      episodeTokens := 0
      episodeModelSteps := 0
      episodeBaseInputTokens := some notification.last.inputTokens
      episodeLastInputTokens := notification.last.inputTokens
      counterResets := resets
    }).recent = prune now recent := by
  simp [update, Counts.componentwiseLE, Counts.isZero]

def rollingTokens (state : State) : Nat :=
  (state.recent.map (·.delta.totalTokens)).sum

/--
Stable App Server notifications expose accumulated usage updates, not exact
upstream request starts.  This count is therefore deliberately not named RPM.
-/
def rollingUpdates (state : State) : Nat := state.recent.length

theorem update_never_decreases_episode_without_counter_boundary
    {now : Nat} {notification : Notification} {state : State}
    {baseline : Baseline}
    (present : state.baseline = some baseline)
    (sameThread : baseline.threadId = notification.threadId)
    (monotone : baseline.total.componentwiseLE notification.total = true) :
    state.episodeTokens ≤ (update now notification state).episodeTokens := by
  simp [update, present, sameThread, monotone]
  split <;> simp_all

@[simp] theorem rollingTokens_eq (state : State) :
    rollingTokens state = (state.recent.map (·.delta.totalTokens)).sum := rfl

def natField? (json : Json) (name : String) : Option Nat :=
  (json.getObjVal? name).toOption.bind (Json.getNat? · |>.toOption)

def counts? (json : Json) : Option Counts := do
  let totalTokens ← natField? json "totalTokens"
  let inputTokens ← natField? json "inputTokens"
  let cachedInputTokens ← natField? json "cachedInputTokens"
  let outputTokens ← natField? json "outputTokens"
  let reasoningOutputTokens ← natField? json "reasoningOutputTokens"
  pure {
    totalTokens
    inputTokens
    cachedInputTokens
    cacheWriteInputTokens := (natField? json "cacheWriteInputTokens").getD 0
    outputTokens
    reasoningOutputTokens
  }

def stringField? (json : Json) (name : String) : Option String :=
  (json.getObjVal? name).toOption.bind (Json.getStr? · |>.toOption)

def notification? (message : Json) : Option Notification := do
  guard (stringField? message "method" = some "thread/tokenUsage/updated")
  let params := message.getObjValD "params"
  let threadId ← stringField? params "threadId"
  let turnId ← stringField? params "turnId"
  let usage := params.getObjValD "tokenUsage"
  let total ← counts? (usage.getObjValD "total")
  let last ← counts? (usage.getObjValD "last")
  pure {
    threadId
    turnId
    total
    last
    modelContextWindow := natField? usage "modelContextWindow"
  }

end Eggshell.Usage

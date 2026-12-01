module
public import Lean.Data.Json.FromToJson
@[expose] public section

namespace Eggshell.DeliveryValidity
open Lean

/-- What this context was told about one owner/projection. It is delivery
state only: every new search must independently validate the actual source. -/
structure Notice where
  graph : String
  current : Bool
  deriving Repr, DecidableEq, BEq, ToJson, FromJson

def lookup (state : List Notice) (graph : String) : Option Bool :=
  (state.find? (fun notice => notice.graph == graph)).map (·.current)

def update (state : List Notice) (notice : Notice) : List Notice :=
  notice :: state.filter (fun previous => previous.graph != notice.graph)

def merge (state notices : List Notice) : List Notice := notices.foldl update state

/-- Initial status travels with its body; only a later change needs a notice. -/
def changed (state : List Notice) (notice : Notice) : Bool :=
  match lookup state notice.graph with
  | none => false
  | some prior => prior != notice.current

theorem lookup_update (state : List Notice) (notice : Notice) :
    lookup (update state notice) notice.graph = some notice.current := by
  simp [lookup, update]

theorem update_idempotent (state : List Notice) (notice : Notice) :
    update (update state notice) notice = update state notice := by
  simp [update, List.filter_filter]

theorem acknowledged_does_not_repeat (state : List Notice) (notice : Notice) :
    changed (update state notice) notice = false := by
  simp [changed, lookup_update]

theorem update_space (state : List Notice) (notice : Notice) :
    (update state notice).length ≤ state.length + 1 := by
  simpa [update] using Nat.add_le_add_right
    (List.length_filter_le (fun previous : Notice => previous.graph != notice.graph) state) 1

theorem old_status_removed (state : List Notice) (notice previous : Notice)
    (present : previous ∈ update state notice) (same : previous.graph = notice.graph) :
    previous.current = notice.current := by
  simp only [update, List.mem_cons, List.mem_filter] at present
  rcases present with rfl | ⟨_, different⟩
  · rfl
  · simp [same] at different

end Eggshell.DeliveryValidity

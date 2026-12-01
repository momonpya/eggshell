module
public import Eggshell.PluginModel
@[expose] public section

namespace Eggshell.Plugin.ObservationJournal
open Lean

/-- The body is loaded only after duplicate staging plans have been removed. -/
inductive Source where
  | inline (tool : ToolEvent)
  | stored (receipt : ToolReceipt)
  deriving DecidableEq, BEq

def Source.useId : Source → String
  | .inline tool => tool.useId
  | .stored receipt => receipt.useId

def Source.load (files : SessionFiles) : Source → IO ToolEvent
  | .inline tool => pure tool
  | .stored receipt => loadToolReceipt files receipt

/-- Decode the journal pointer only. Reconciliation must not reopen the
receipt body merely to enqueue an already durable observation. -/
def readEntry (path : System.FilePath) : IO (Option Source) := do
  let some json ← (readJson? path : IO (Option Json)) | return none
  if (json.getObjVal? "id").isOk then
    pure (some (.stored (← IO.ofExcept (fromJson? json))))
  else pure (some (.inline (← IO.ofExcept (fromJson? json))))

def Source.checkpoint (source : Source) (pending : PendingTurn) : PendingTurn :=
  match source with
  | .inline tool => {pending with
      tools := [tool], toolReceipts := [], inFlight := [], finalMessage := none, finalCapture := none, closed := false}
  | .stored receipt => {pending with
      tools := [], toolReceipts := [receipt], inFlight := [], finalMessage := none, finalCapture := none, closed := false}

theorem stored_checkpoint_contains_no_body (pending : PendingTurn) (receipt : ToolReceipt) :
    (Source.checkpoint (.stored receipt) pending).tools = [] ∧
    (Source.checkpoint (.stored receipt) pending).toolReceipts = [receipt] := ⟨rfl, rfl⟩

def overwriteBy (key : α → String) (previous : List α) (next : α) : List α :=
  previous.filter (fun old => key old != key next) ++ [next]

def overlayBy (key : α → String) (previous updates : List α) : List α :=
  updates.foldl (overwriteBy key) previous

/-- Applying operation replacement to small references preserves the exact
old body-level replacement order, provided decoding verifies operation IDs. -/
theorem overwrite_map (sourceKey : α → String) (targetKey : β → String)
    (decode : α → β) (preserves : ∀ source, targetKey (decode source) = sourceKey source)
    (previous : List α) (next : α) :
    (overwriteBy sourceKey previous next).map decode =
      overwriteBy targetKey (previous.map decode) (decode next) := by
  simp [overwriteBy, List.filter_map, preserves, Function.comp_def]

theorem overlay_map (sourceKey : α → String) (targetKey : β → String)
    (decode : α → β) (preserves : ∀ source, targetKey (decode source) = sourceKey source)
    (previous updates : List α) :
    (overlayBy sourceKey previous updates).map decode =
      overlayBy targetKey (previous.map decode) (updates.map decode) := by
  induction updates generalizing previous with
  | nil => rfl
  | cons next rest ih =>
    simp only [overlayBy, List.foldl_cons, List.map_cons]
    rw [← overlayBy, ih, overwrite_map sourceKey targetKey decode preserves]
    rfl

def read (files : SessionFiles) (turn : String) (strict : Bool := false) : IO (List Source) := do
  let directory := toolDirectory files turn
  if !(← directory.pathExists) then return []
  let entries := (← directory.readDir).toList.mergeSort (fun a b => a.fileName ≤ b.fileName)
  let mut sources := []
  for entry in entries do
    if !entry.fileName.endsWith ".json" then continue
    try
      if let some source ← readEntry entry.path then
        sources := source :: sources
    catch error =>
      if strict then throw error
      IO.eprintln s!"Eggshell retained an unreadable journal entry: {error}"
  pure sources.reverse

structure Plan where
  session : String
  turn : String
  cwd : String
  prompt : String
  sources : List Source
  deriving DecidableEq, BEq

def plan (pending : PendingTurn) (journal : List Source) : Plan := {
  session := pending.sessionId
  turn := pending.turnId
  cwd := pending.cwd
  prompt := pending.prompt
  sources := overlayBy Source.useId
    (pending.tools.map Source.inline ++ pending.toolReceipts.map Source.stored) journal
}

def Plan.pending (plan : Plan) (tools : List ToolEvent) : PendingTurn := {
  sessionId := plan.session
  turnId := plan.turn
  prompt := plan.prompt
  cwd := plan.cwd
  profile := ""
  semanticMatcher := none
  read := []
  write := none
  handoffChars := 0
  projection := .automatic
  tools
}

/-- Staging depends only on observed operations, their original session/turn,
and the open parent Work. Profiles, save state and transport do not change it. -/
theorem staging_identity (pending : PendingTurn) (journal : List Source) (tools : List ToolEvent) :
    stagedGraphValues ((plan pending journal).pending tools) =
      stagedGraphValues { pending with tools, toolReceipts := [] } := by
  rfl

/-- Checkpoint recovery must not erase the directory that gives relative
resource paths their meaning. Transport settings may be discarded; location
context may not. -/
theorem staging_preserves_cwd (pending : PendingTurn) (journal : List Source) (tools : List ToolEvent) :
    ((plan pending journal).pending tools).cwd = pending.cwd := rfl

theorem different_cwd_different_plan (left right : PendingTurn)
    (leftJournal rightJournal : List Source) (different : left.cwd ≠ right.cwd) :
    plan left leftJournal ≠ plan right rightJournal := by
  intro equal
  exact different (congrArg Plan.cwd equal)

/-- The staging fold keeps compiled graph values and invocation metadata,
never a second list of decoded response bodies. -/
structure Compilation where
  invocations : List ToolInvocation := []
  roots : List Value := []

def Compilation.push (plan : Plan) (state : Compilation) (tool : ToolEvent) : Compilation := {
  invocations := ToolInvocation.ofTool tool :: state.invocations
  roots := (compileOperationOutcomes (.text plan.session) (.text plan.turn) tool plan.cwd).2 :: state.roots }

def Compilation.finish (plan : Plan) (state : Compilation) : Except String (List Value) := do
  let parent ← checkpointParent (plan.pending (state.invocations.reverse.map ToolInvocation.toTool))
  pure (state.roots.reverse ++ [parent])

theorem compilation_fold (plan : Plan) (state : Compilation) (tools : List ToolEvent) :
    tools.foldl (Compilation.push plan) state = {
      invocations := (tools.map ToolInvocation.ofTool).reverse ++ state.invocations
      roots := (observedRoots (plan.pending tools)).reverse ++ state.roots } := by
  induction tools generalizing state with
  | nil => simp [observedRoots, Plan.pending]
  | cons tool tools ih =>
    simp only [List.foldl_cons, ih]
    simp [Compilation.push, observedRoots, Plan.pending, List.append_assoc]

/-- The executable streaming compiler preserves exact Values, their order,
source directory and the open parent from the original batch compiler. -/
theorem compilation_exact (plan : Plan) (tools : List ToolEvent) :
    Compilation.finish plan (tools.foldl (Compilation.push plan) {}) =
      stagedGraphValues (plan.pending tools) := by
  rw [compilation_fold, stagedGraphValues_decomposes]
  simp only [Compilation.finish, List.append_nil, List.reverse_reverse,
    List.map_map, Function.comp_def, invocation_roundtrip]
  have parent := checkpointParent_without_responses (plan.pending tools)
  change checkpointParent (plan.pending (tools.map ToolEvent.invocation)) =
    checkpointParent (plan.pending tools) at parent
  rw [parent]

def Plan.compile (plan : Plan) (files : SessionFiles) : IO (List Value) := do
  let mut state : Compilation := {}
  for source in plan.sources do
    state := state.push plan (← source.load files)
  IO.ofExcept (state.finish plan)

end Eggshell.Plugin.ObservationJournal

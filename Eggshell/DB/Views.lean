module
public import Eggshell.DB.Store
public import Eggshell.DB.Query
public import Std.Sync.Mutex
public section
namespace Eggshell.DB
open Lean Storage

structure Evaluation (α : Type) where
  value : α
  generation : Nat
  reused : Bool
  computations : Nat

/-- A demand owns its evaluator and cache. No public constructor accepts an
old trace, arbitrary recipe label, or deserialized cached result. Combinators
close over already constructed children, forming a directed acyclic graph. -/
structure Demand (α : Type) where
  private mk ::
  private evaluateNode : Snapshot → IO (Evaluation α)

def Snapshot.validateReads (snapshot : Snapshot) (reads : List (Query.Read String ObjectRef)) : IO Bool := do
  for entry in reads do
    if (← snapshot.get entry.key) != entry.value then return false
  pure true

private structure LeafState (α : Type) where
  previous : Option (String × Query.Result String ObjectRef α) := none
  generation : Nat := 0

def Demand.create (plan : Query.Plan String ObjectRef α) : IO (Demand α) := do
  let cache ← Std.Mutex.new ({} : LeafState α)
  pure ⟨fun snapshot => cache.atomically do
    let state ← getThe (LeafState α)
    if let some (database, previous) := state.previous then
      if database == snapshot.head.identity && (← snapshot.validateReads previous.reads) then
        return ⟨previous.value, state.generation, true, 0⟩
    let result ← Query.runM (m := IO) snapshot.get plan
    let generation := state.generation + 1
    MonadStateOf.set (σ := LeafState α) ⟨some (snapshot.head.identity, result), generation⟩
    pure ⟨result.value, generation, false, 1⟩⟩

private structure UnaryState (α : Type) where
  previous : Option (Nat × α) := none
  generation : Nat := 0

/-- Cache by the child's generation, not by its last "reused" flag. The child
may also be used by another demand; that must not leave this parent stale. -/
def Demand.map (source : Demand α) (transform : α → β) : IO (Demand β) := do
  let cache ← Std.Mutex.new ({} : UnaryState β)
  pure ⟨fun snapshot => cache.atomically do
    let state ← getThe (UnaryState β)
    let child ← source.evaluateNode snapshot
    if let some (version, previous) := state.previous then
      if version == child.generation then
        return ⟨previous, state.generation, true, child.computations⟩
    let value := transform child.value
    let generation := state.generation + 1
    MonadStateOf.set (σ := UnaryState β) ⟨some (child.generation, value), generation⟩
    pure ⟨value, generation, false, child.computations + 1⟩⟩

private structure PairState (α : Type) where
  previous : Option (Nat × Nat × α) := none
  generation : Nat := 0

def Demand.combine (left : Demand α) (right : Demand β) (combine : α → β → γ) : IO (Demand γ) := do
  let cache ← Std.Mutex.new ({} : PairState γ)
  pure ⟨fun snapshot => cache.atomically do
    let state ← getThe (PairState γ)
    let a ← left.evaluateNode snapshot
    let b ← right.evaluateNode snapshot
    if let some (aVersion, bVersion, previous) := state.previous then
      if aVersion == a.generation && bVersion == b.generation then
        return ⟨previous, state.generation, true, a.computations + b.computations⟩
    let value := combine a.value b.value
    let generation := state.generation + 1
    MonadStateOf.set (σ := PairState γ) ⟨some (a.generation, b.generation, value), generation⟩
    pure ⟨value, generation, false, a.computations + b.computations + 1⟩⟩

/-- Unchanged branches reuse their intermediate results even when another
branch changes. Dormant demands perform no validation or computation. Each
cache has its own lock; no corpus-wide reader/writer lock is acquired. -/
def Demand.evaluateDetailed (demand : Demand α) (snapshot : Snapshot) : IO (Evaluation α) :=
  demand.evaluateNode snapshot

def Demand.evaluate (demand : Demand α) (snapshot : Snapshot) : IO (Demand α × α × Bool) := do
  let result ← demand.evaluateNode snapshot
  pure (demand, result.value, result.reused)

end Eggshell.DB

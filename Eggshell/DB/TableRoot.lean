module

public import Eggshell.DB.Pages
public import Eggshell.DB.Query

public section
namespace Eggshell.DB
open Storage

/-- An index root is not a stored body or an application value. Only this
adapter knows the current radix representation; callers cannot pass an index
root to ObjectStore.get or retain it as a semantic object dependency. -/
structure TableRoot where
  private mk ::
  private reference : ObjectRef
  deriving Lean.ToJson, Lean.FromJson, BEq, DecidableEq

/-- Storage-adapter boundary for the current catalog representation. -/
def TableRoot.fromIndex (reference : Option ObjectRef) : Option TableRoot :=
  reference.map TableRoot.mk

def TableRoot.get (store : ObjectStore) (root : Option TableRoot) (key : Radix.Key) :
    IO (Option ObjectRef) :=
  DB.get store (root.map TableRoot.reference) key

structure TablePage where
  value : Option ObjectRef
  children : List TableRoot

def TableRoot.load (store : ObjectStore) (root : TableRoot) : IO TablePage := do
  let page ← loadPage store root.reference (fun _ => pure ())
  pure ⟨page.value, (page.zero.toList ++ page.one.toList).map TableRoot.mk⟩

structure SeekResult (keyLength : Nat) where
  todo : List TableRoot
  nodes : Nat
  bounded : nodes ≤ keyLength + 1

/-- Locate the first radix subtree that can contain a key strictly greater
than `key`.  Sibling subtrees are retained in traversal order, so callers can
continue with `Tables.rows` without scanning the prefix before the bound. -/
def TableRoot.seekAfter (store : ObjectStore) (root : Option TableRoot)
    (key : Radix.Key) : IO (SeekResult key.length) := do
  let some root := root | return ⟨[], 0, by omega⟩
  let page ← loadPage store root.reference (fun _ => pure ())
  let stem ← readStem store page.stem page.stem.count
  match found : suffix stem key with
  | some [] =>
      pure ⟨(page.zero.toList ++ page.one.toList).map TableRoot.mk, 1, by omega⟩
  | some (bit :: rest) =>
      have smaller : rest.length < key.length := suffix_tail_lt found
      if bit then
        let next ← TableRoot.seekAfter store (page.one.map TableRoot.mk) rest
        pure ⟨next.todo, next.nodes + 1, by have := next.bounded; omega⟩
      else
        let next ← TableRoot.seekAfter store (page.zero.map TableRoot.mk) rest
        pure ⟨next.todo ++ (page.one.toList.map TableRoot.mk), next.nodes + 1, by
          have := next.bounded
          omega⟩
  | none =>
      if compare stem key == .gt then pure ⟨[root], 1, by omega⟩
      else pure ⟨[], 1, by omega⟩
termination_by key.length

theorem seek_after_nodes_bounded (result : SeekResult keyLength) :
    result.nodes ≤ keyLength + 1 := result.bounded

theorem TableRoot.get_fromIndex (store : ObjectStore) (root : Option ObjectRef) (key : Radix.Key) :
    TableRoot.get store (TableRoot.fromIndex root) key = DB.get store root key := by
  cases root <;> rfl

@[expose] def TableRoot.readThen (key : String)
    (next : Option TableRoot → Query.Plan String ObjectRef α) : Query.Plan String ObjectRef α :=
  .read key (fun ref => next (TableRoot.fromIndex ref))

@[expose] def TableRoot.readPlan (key : String) : Query.Plan String ObjectRef (Option TableRoot) :=
  TableRoot.readThen key .done

theorem TableRoot.readPlan_dependencies (database : String → Option ObjectRef) (key : String) :
    (Query.run database (TableRoot.readPlan key)).reads = [⟨key, database key⟩] := rfl

end Eggshell.DB

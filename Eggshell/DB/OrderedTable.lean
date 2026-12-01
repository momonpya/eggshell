module

public import Eggshell.DB.Tables
public import Eggshell.DB.OrderedKey

@[expose] public section
namespace Eggshell.DB.OrderedTable
open Storage

def get (store : ObjectStore) (root : Option TableRoot) (ordinal : Nat) : IO (Option ObjectRef) :=
  TableRoot.get store root (OrderedKey.encode ordinal)

def getPending (tx : Transaction) (table : String) (ordinal : Nat) : IO (Option ObjectRef) :=
  tx.nestedGet (tableKey table) (OrderedKey.encode ordinal)

/-- The same radix editor handles ordinal keys. It opens only the changed
path, and `prune` removes the last posting without leaving a dead subtree. -/
def set (tx : Transaction) (table : String) (ordinal : Nat) (value : Option ObjectRef) :
    IO Transaction := do
  let previous ← getPending tx table ordinal
  if previous == value then return tx
  if previous.isSome && value.isSome then
    throw (IO.userError "ordered index rank already belongs to another owner")
  tx.nestedSet (tableKey table) (OrderedKey.encode ordinal) value

def cursorAfter (snapshot : Snapshot) (table : String) (ordinal : Nat) : IO Cursor :=
  snapshot.tableCursorAfterKey table (OrderedKey.encode ordinal)

theorem edit_exact (resolve : ρ → Radix.Key → Option α) (tree : Radix.Tree α ρ)
    (ordinal query : Nat) (value : Option α) (next : Radix.Node α ρ)
    (accepted : Radix.update tree (OrderedKey.encode ordinal) value = .ok next) :
    Radix.lookup resolve (Radix.prune next.tree) (OrderedKey.encode query) =
      if query = ordinal then value else Radix.lookup resolve tree (OrderedKey.encode query) := by
  rw [Radix.prune_lookup, Radix.update_lookup _ _ _ _ _ accepted]
  have same : OrderedKey.encode query = OrderedKey.encode ordinal ↔ query = ordinal :=
    ⟨OrderedKey.encode_injective _ _, fun h => congrArg OrderedKey.encode h⟩
  simp only [same]

end Eggshell.DB.OrderedTable

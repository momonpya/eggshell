module

public import Eggshell.Blake3
public import Eggshell.DB.OrderedTable

@[expose] public section
namespace Eggshell.DB.ShardedOrdered
open Lean Storage

/-- A fixed-width digest selects both a physical directory and a bounded
radix key. The complete namespace is stored in the addressed entry and must
still compare equal before its posting root can be used. -/
structure Address where
  directory : String
  key : Radix.Key

def address (scope : String) : Address :=
  let digest := Blake3.digest "eggshell.ordered-shard.v2".toUTF8 [scope.toUTF8]
  ⟨"ordered-shard.v2:" ++ (Blake3.hex digest |>.take 2 |>.toString), bits digest⟩

def shard (scope : String) : String := (address scope).directory

structure Entry where
  scope : String
  root : ObjectRef
  deriving BEq, DecidableEq

def Entry.encode (entry : Entry) : Object :=
  .record (toJson ("eggshell.ordered-entry.v2", entry.scope)).compress [entry.root]

def Entry.decode (object : Object) : Except String Entry := do
  let .record metadata [root] := object | throw "invalid sharded ordered entry"
  let (format, scope) : String × String ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.ordered-entry.v2" do
    throw "unsupported sharded ordered entry"
  pure ⟨scope, root⟩

def Entry.accepts (entry : Entry) (scope : String) : Bool := entry.scope == scope

theorem Entry.accepts_exact (entry : Entry) (scope : String) :
    entry.accepts scope = true ↔ entry.scope = scope := by simp [Entry.accepts]

structure Root where
  directory : Option TableRoot
  scope : String
  deriving ToJson, FromJson, BEq, DecidableEq

/-- Resolve one logical ordered index by a fixed-width point read followed by
an exact namespace check. A digest collision is rejected; it can never alias
two logical indexes or authorize a wrong answer. -/
def Root.resolve (root : Root) (store : ObjectStore) : IO (Option TableRoot) := do
  let route := address root.scope
  let some ref ← TableRoot.get store root.directory route.key | return none
  let entry ← IO.ofExcept (Entry.decode (← store.get ref))
  unless entry.accepts root.scope do
    throw (IO.userError "sharded ordered routing collision")
  pure (TableRoot.fromIndex (some entry.root))

def readPlan (scope : String) : Query.Plan String ObjectRef Root :=
  tableRead (shard scope) fun directory => .done ⟨directory, scope⟩

def readThen (scope : String) (next : Root → Query.Plan String ObjectRef α) :
    Query.Plan String ObjectRef α :=
  .read (tableKey (shard scope)) fun directory =>
    next ⟨TableRoot.fromIndex directory, scope⟩

theorem readPlan_dependencies (database : String → Option ObjectRef) (scope : String) :
    (Query.run database (readPlan scope)).reads =
      [⟨tableKey (shard scope), database (tableKey (shard scope))⟩] := rfl

theorem readThen_dependency (database : String → Option ObjectRef) (scope : String)
    (next : Root → Query.Plan String ObjectRef α) :
    (Query.run database (readThen scope next)).reads =
      ⟨tableKey (shard scope), database (tableKey (shard scope))⟩ ::
        (Query.run database (next ⟨TableRoot.fromIndex
          (database (tableKey (shard scope))), scope⟩)).reads := rfl

def rootRefAt (tx : Transaction) (scope : String) (route : Address) : IO (Option ObjectRef) := do
  let some ref ← tx.nestedGet (tableKey route.directory) route.key | return none
  let entry ← IO.ofExcept (Entry.decode (← tx.base.db.objects.store.get ref))
  unless entry.accepts scope do throw (IO.userError "sharded ordered routing collision")
  pure (some entry.root)

def rootRef (tx : Transaction) (scope : String) : IO (Option ObjectRef) :=
  rootRefAt tx scope (address scope)

def snapshotRoot (snapshot : Snapshot) (scope : String) : IO Root := do
  pure ⟨← snapshot.tableRoot (shard scope), scope⟩

def getPending (tx : Transaction) (scope : String) (ordinal : Nat) : IO (Option ObjectRef) := do
  DB.get tx.base.db.objects.store (← rootRef tx scope) (OrderedKey.encode ordinal)

def get (snapshot : Snapshot) (scope : String) (ordinal : Nat) : IO (Option ObjectRef) := do
  let root ← (← snapshotRoot snapshot scope).resolve snapshot.db.objects.store
  OrderedTable.get snapshot.db.objects.store root ordinal

/-- Each update writes one immutable posting root and one exact namespace
witness. Only a 256-bit routing key enters the bounded transaction overlay;
long source/path namespaces are never copied through directory radix paths. -/
def set (tx : Transaction) (scope : String) (ordinal : Nat)
    (value : Option ObjectRef) : IO Transaction := do
  let store := tx.base.db.objects.store
  let route := address scope
  let root ← rootRefAt tx scope route
  let previous ← DB.get store root (OrderedKey.encode ordinal)
  if previous == value then return tx
  if previous.isSome && value.isSome then
    throw (IO.userError "sharded ordered rank already belongs to another owner")
  let next ← DB.edit store root (OrderedKey.encode ordinal) value
  let entry ← next.mapM fun root => store.put (Entry.encode ⟨scope, root⟩)
  tx.nestedSet (tableKey route.directory) route.key entry

def cursorAfter (store : ObjectStore) (root : Root) (ordinal : Nat) : IO Cursor := do
  let posting ← root.resolve store
  let found ← TableRoot.seekAfter store posting (OrderedKey.encode ordinal)
  pure ⟨found.todo⟩

def cursor (snapshot : Snapshot) (scope : String) : IO Cursor := do
  pure (Cursor.begin (← (← snapshotRoot snapshot scope).resolve snapshot.db.objects.store))

/-- A successful radix edit changes only its complete 256-bit routing key. -/
theorem directory_edit_separates (resolve : ρ → Radix.Key → Option α)
    (tree : Radix.Tree α ρ) (scope query : Radix.Key) (value : Option α)
    (next : Radix.Node α ρ)
    (accepted : Radix.update tree scope value = .ok next)
    (different : query ≠ scope) :
    Radix.lookup resolve next.tree query = Radix.lookup resolve tree query := by
  rw [Radix.update_lookup resolve tree scope value next accepted]
  simp [different]

end Eggshell.DB.ShardedOrdered

module
public import Eggshell.DB.Store
public import Eggshell.DB.TableRoot
@[expose] public section
namespace Eggshell.DB
open Lean Storage

def tableKey (name : String) : String := (toJson ("table", name)).compress

def tableRootWith (getKey : String → IO (Option ObjectRef)) (table : String) : IO (Option TableRoot) :=
  TableRoot.fromIndex <$> getKey (tableKey table)

/-- Shared table read boundary for source checks, receipts and revocations.
Callers do not decode the catalog value as an old physical radix root. -/
def tableLookupWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (table : String) (key : Radix.Key) : IO (Option ObjectRef) := do
  let root ← getKey (tableKey table)
  TableRoot.get store (TableRoot.fromIndex root) key

/-- This is equality of the executed IO program, not just a lookup model.
The bind shape is preserved, so no LawfulMonad IO assumption is needed. -/
theorem tableLookupWith_refinement (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (table : String) (key : Radix.Key) :
    tableLookupWith store getKey table key =
      (do DB.get store (← getKey (tableKey table)) key) := by
  simp only [tableLookupWith, TableRoot.get_fromIndex]

def Snapshot.tableRoot (snapshot : Snapshot) (table : String) : IO (Option TableRoot) :=
  tableRootWith snapshot.get table

def Transaction.tableRoot (tx : Transaction) (table : String) : IO (Option TableRoot) :=
  tableRootWith tx.get table

def tablePlan (table : String) : Query.Plan String ObjectRef (Option TableRoot) :=
  TableRoot.readPlan (tableKey table)

def tableRead (table : String) (next : Option TableRoot → Query.Plan String ObjectRef α) :
    Query.Plan String ObjectRef α :=
  TableRoot.readThen (tableKey table) next

def Transaction.tableGet (tx : Transaction) (table key : String) : IO (Option ObjectRef) :=
  tx.nestedGet (tableKey table) (bits key.toUTF8)

def Snapshot.tableGet (snapshot : Snapshot) (table key : String) : IO (Option ObjectRef) := do
  TableRoot.get snapshot.db.objects.store (← snapshot.tableRoot table) (bits key.toUTF8)

def Transaction.tableSet (tx : Transaction) (table key : String)
    (value : Option ObjectRef) : IO Transaction :=
  tx.nestedSet (tableKey table) (bits key.toUTF8) value

def Transaction.tableSetBatch (tx : Transaction) (table : String)
    (rows : List (Radix.Key × Option ObjectRef)) (bounded : rows.length ≤ 32) : IO Transaction :=
  tx.nestedSetBatch (tableKey table) rows bounded

structure Cursor where
  todo : List TableRoot
  deriving ToJson, FromJson

def Cursor.begin (root : Option TableRoot) : Cursor := ⟨root.toList⟩

structure Rows (budget : Nat) where
  values : Array ObjectRef
  bounded : values.size ≤ budget
  next : Cursor
  visited : Nat

def Rows.advance (result : Rows budget) (room : result.values.size < budget)
    (page : TablePage) (rest : List TableRoot) : Rows budget :=
  let values : Array ObjectRef := match page.value with
    | none => result.values
    | some value => result.values.push value
  have bounded : values.size ≤ budget := by
    cases found : page.value <;> simp [values, found]
    · exact result.bounded
    · omega
  ⟨values, bounded, ⟨page.children ++ rest⟩, result.visited + 1⟩

/-- The executable page transition preserves all remaining rows and their
order. Its sole representation premise describes the one decoded page. -/
theorem Rows.advance_exact (result : Rows budget) (room : result.values.size < budget)
    (page : TablePage) (rest : List TableRoot) (ref : TableRoot)
    (contents : TableRoot → List ObjectRef) (cursor : result.next.todo = ref :: rest)
    (decoded : contents ref = page.value.toList ++
      page.children.flatMap contents) :
    (result.advance room page rest).values.toList ++
      (result.advance room page rest).next.todo.flatMap contents =
      result.values.toList ++ result.next.todo.flatMap contents := by
  cases value : page.value <;> simp_all [advance, List.append_assoc]

theorem Rows.advance_visits (result : Rows budget) (room : result.values.size < budget)
    (page : TablePage) (rest : List TableRoot) :
    (result.advance room page rest).visited = result.visited + 1 := rfl

/-- Enumerate one page in exact radix order. A page can be empty while the
cursor still has work, e.g. when traversing deleted keys; only an empty cursor
means completion. Consumers may not treat a page boundary as query completion. -/
def rows (store : ObjectStore) (cursor : Cursor) (budget : Nat := 64)
    (visits : Nat := 256) : IO (Rows budget) := do
  unless 0 < budget && budget ≤ 256 && 0 < visits && visits ≤ 1024 do
    throw (IO.userError "invalid radix traversal page budget")
  let mut result : Rows budget := ⟨#[], by simp, cursor, 0⟩
  for _ in [:visits] do
    if room : result.values.size < budget then
      let ref :: rest := result.next.todo | break
      let page ← ref.load store
      result := result.advance room page rest
    else break
  pure result

def Snapshot.tableCursor (snapshot : Snapshot) (table : String) : IO Cursor := do
  pure (Cursor.begin (← snapshot.tableRoot table))

/-- Start an ordered table traversal after an ordinal without visiting any
smaller table entry. -/
def Snapshot.tableCursorAfterKey (snapshot : Snapshot) (table : String) (key : Radix.Key) : IO Cursor := do
  let found ← TableRoot.seekAfter snapshot.db.objects.store (← snapshot.tableRoot table)
    key
  pure ⟨found.todo⟩

def counter (store : ObjectStore) (ref : Option ObjectRef) : IO Nat := do
  let some ref := ref | return 0
  let .record metadata [] ← store.get ref | throw (IO.userError "invalid counter object")
  let (format, value) : String × Nat ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.counter.v1" do throw (IO.userError "invalid counter format")
  pure value

def Transaction.count (tx : Transaction) (key : String) : IO Nat := do
  counter tx.base.db.objects.store (← tx.get key)

def Snapshot.count (snapshot : Snapshot) (key : String) : IO Nat := do
  counter snapshot.db.objects.store (← snapshot.get key)

def Transaction.setCount (tx : Transaction) (key : String) (value : Nat) : IO Transaction := do
  let ref ← tx.base.db.objects.store.put (.record (toJson ("eggshell.counter.v1", value)).compress [])
  tx.set key (some ref)

end Eggshell.DB

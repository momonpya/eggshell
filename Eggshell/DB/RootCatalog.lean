module
public import Eggshell.DB.OrderedTable
public import Eggshell.DB.Dependency
public import Eggshell.Storage.Append
public import Eggshell.Storage.ValueFrames
@[expose] public section

namespace Eggshell.DB.RootCatalog
open Lean Storage

def members : String := "native-root-members.v1"
def ordered : String := "native-root-order.v1"
def next : String := "native-root-next.v1"

/-- Versioned capability for a complete physical AND literal child index.
The reader will not interpret an older physical-only index as a negative. -/
def childrenReadyKey (owner : ObjectRef) : String :=
  (toJson ("native-children-ready.v2", owner.id)).compress

def childrenCoverageKey : String := "native-children-catalog-coverage.v2"

def coverageMatches (catalog covered : Option ObjectRef) : Bool :=
  decide (catalog = covered)

/-- Coverage binds to the exact catalog root, including an empty catalog.
Any insertion/removal outside the indexed publication path invalidates it. -/
def childrenCompleteWith (getKey : String → IO (Option ObjectRef)) : IO Bool := do
  pure (coverageMatches (← getKey (tableKey ordered)) (← getKey childrenCoverageKey))

theorem coverage_exact (catalog covered : Option ObjectRef) :
    coverageMatches catalog covered = true ↔ catalog = covered := by simp [coverageMatches]

theorem coverage_changed (catalog covered : Option ObjectRef) (changed : catalog ≠ covered) :
    coverageMatches catalog covered = false := by simp [coverageMatches, changed]

/-- Every new All needs its own index before coverage may extend to the
next catalog. A non-All root adds no new child obligation. -/
def extendCoverage (covered isAll prepared : Bool) : Bool := covered && (!isAll || prepared)

theorem coverage_cannot_repair_unknown (isAll prepared : Bool) :
    extendCoverage false isAll prepared = false := rfl

theorem coverage_insert (roots : List α) (added : α) (isAll indexed : α → Bool)
    (prior : ∀ root ∈ roots, isAll root = true → indexed root = true)
    (accepted : extendCoverage true (isAll added) (indexed added) = true) :
    ∀ root ∈ added :: roots, isAll root = true → indexed root = true := by
  intro root member all
  rcases List.mem_cons.mp member with rfl | member
  · simpa [extendCoverage, all] using accepted
  · exact prior root member all

structure Entry where
  ordinal : Nat
  root : ObjectRef
  deriving Repr, BEq

def Entry.encode (entry : Entry) : Object :=
  .record (toJson ("eggshell.native.root.v1", entry.ordinal)).compress [entry.root]

def Entry.decode : Object → Except String Entry
  | .record metadata [root] => do
    let (format, ordinal) : String × Nat ← Json.parse metadata >>= fromJson?
    unless format == "eggshell.native.root.v1" do throw "invalid native root entry"
    pure ⟨ordinal, root⟩
  | _ => throw "invalid native root entry"

def memberUsing (store : ObjectStore) (read : Dependency.Key → IO (Option ObjectRef))
    (root : ObjectRef) : IO Bool := do
  let some entry ← read (.row members root.id) | return false
  let entry ← IO.ofExcept (Entry.decode (← store.get entry))
  unless entry.root == root do throw (IO.userError "native root reference changed")
  unless (← read (.ordinal ordered entry.ordinal)) == some root do
    throw (IO.userError "native root membership/order disagree")
  pure true

def memberWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (root : ObjectRef) : IO Bool :=
  memberUsing store (Dependency.readWith store getKey) root

def member (snapshot : Snapshot) (root : ObjectRef) : IO Bool :=
  memberWith snapshot.db.objects.store snapshot.get root

/-- Root membership and insertion order publish with the index in the same
transaction. No graph/response is decoded, and replay allocates no new rank. -/
def insert (tx : Transaction) (root : ObjectRef) : IO Transaction := do
  let store := tx.base.db.objects.store
  if let some ref ← tx.tableGet members root.id then
    let entry ← IO.ofExcept (Entry.decode (← store.get ref))
    unless entry.root == root && (← OrderedTable.get store
        (← tx.tableRoot ordered) entry.ordinal) == some root do
      throw (IO.userError "native root membership/order disagree")
    return tx
  let object ← store.get root
  let covered ← childrenCompleteWith tx.get
  let prepared ← (tx.get (childrenReadyKey root)).map Option.isSome
  let covered := match GraphCodec.ValueFrame.decode object with
    | .ok (.apply .all _) => extendCoverage covered true prepared
    | .ok _ => extendCoverage covered false prepared
    | .error _ => false
  let ordinal ← tx.count next
  let entry ← store.put (Entry.encode ⟨ordinal, root⟩)
  let tx ← OrderedTable.set tx ordered ordinal (some root)
  let tx ← tx.tableSet members root.id (some entry)
  let tx ← tx.setCount next (ordinal + 1)
  let coverage ← if covered then tx.get (tableKey ordered) else pure none
  tx.set childrenCoverageKey coverage

theorem entry_owns_root (entry : Entry) :
    ∃ metadata, entry.encode = .record metadata [entry.root] := ⟨_, rfl⟩

/-- The ordered catalog is the incremental form of native root deduplication.
Membership is checked against the published radix snapshot by the IO adapter. -/
theorem incremental_order [BEq α] [LawfulBEq α] (prior added : List α)
    (contains : α → Bool) (exact : ∀ value, contains value = prior.contains value) :
    prior.eraseDups ++ Append.suffix contains added = (prior ++ added).eraseDups :=
  Append.suffix_exact prior added contains exact

end Eggshell.DB.RootCatalog

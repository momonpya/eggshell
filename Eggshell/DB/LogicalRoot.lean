module

public import Eggshell.DB.Pages
public import Eggshell.DB.WriteBuffer
public import Eggshell.DB.SubtreeBuffer

@[expose] public section
namespace Eggshell.DB.LogicalRoot
open Storage

/-- Bound live logical routing nodes and stem cells independently of the
database's size. The physical writer has a separate bounded overlay. -/
def bufferUnits : Nat := 8192

inductive Root where
  | saved (reference : Option ObjectRef)
  | buffered (resident : WriteBuffer.Resident ObjectRef ObjectRef bufferUnits)
      (subtrees : SubtreeBuffer.SizedResident)

def Root.tree : Root → Tree
  | .saved ref => linked ref
  | .buffered resident _ => resident.tree

/-- An unpublished overlay has no serializable checkpoint address. Callers
must freeze it before publishing a head, restart frame or durable ticket. -/
def Root.saved? : Root → Except String (Option ObjectRef)
  | .saved ref => .ok ref
  | .buffered _ _ => .error "logical index buffer must be frozen before publication"

theorem saved_only (root : Root) (reference : Option ObjectRef)
    (accepted : root.saved? = .ok reference) : root = .saved reference := by
  cases root with
  | saved ref => cases accepted; rfl
  | buffered _ _ => contradiction

def Root.begin (root : Root) : Root :=
  match root with
  | .buffered _ _ => root
  | .saved ref => .buffered ⟨linked ref, by cases ref <;> simp [linked, WriteBuffer.units],
      0, by cases ref <;> rfl⟩ SubtreeBuffer.emptySized

theorem begin_tree (root : Root) : root.begin.tree = root.tree := by cases root <;> rfl

theorem resident_bounded (resident : WriteBuffer.Resident ObjectRef ObjectRef bufferUnits)
    (subtrees : SubtreeBuffer.SizedResident) :
    WriteBuffer.units (Root.buffered resident subtrees).tree ≤ bufferUnits := resident.bounded

theorem aggregate_bounded (resident : WriteBuffer.Resident ObjectRef ObjectRef bufferUnits)
    (subtrees : SubtreeBuffer.SizedResident) :
    WriteBuffer.units resident.tree + SubtreeBuffer.units subtrees.entries ≤
      bufferUnits + SubtreeBuffer.budget :=
  Nat.add_le_add resident.bounded subtrees.reference.bounded

def lookupM [Monad m] (resolve : ObjectRef → Radix.Key → m (Option ObjectRef)) :
    Tree → Radix.Key → m (Option ObjectRef)
  | .empty, _ => pure none
  | .link ref, key => resolve ref key
  | .node stem value zero one, key =>
    match suffix stem key with
    | none => pure none
    | some [] => pure value
    | some (bit :: rest) => if bit then lookupM resolve one rest else lookupM resolve zero rest

theorem along_suffix (stem key : Radix.Key) (next : Radix.Key → Option α) :
    Radix.along stem next key = (suffix stem key).bind next := by
  induction stem generalizing key with
  | nil => cases key <;> rfl
  | cons bit stem ih =>
    cases key with
    | nil => rfl
    | cons head rest =>
      simp only [Radix.along, suffix]
      by_cases same : head = bit
      · subst head
        simpa only [↓reduceIte] using ih rest
      · simp [same]

theorem lookupM_reference (resolve : ObjectRef → Radix.Key → Option ObjectRef)
    (tree : Tree) (key : Radix.Key) :
    (lookupM (m := Id) (fun ref key => pure (resolve ref key)) tree key).run =
      Radix.lookup resolve tree key := by
  induction tree generalizing key with
  | empty | link => simp only [lookupM, Radix.lookup, Id.run_pure]
  | node stem value zero one iz io =>
    simp only [lookupM, Radix.lookup, along_suffix]
    cases found : suffix stem key with
    | none => rfl
    | some rest => cases rest with
      | nil => rfl
      | cons bit rest => cases bit <;> simp [iz, io]

def getTree (store : ObjectStore) (tree : Tree) (key : Radix.Key) : IO (Option ObjectRef) :=
  lookupM (fun ref key => DB.get store (some ref) key) tree key

def pending (subtrees : SubtreeBuffer.SizedResident) (key : String) : Option Tree :=
  (subtrees.batch.find key).map (·.tree)

/-- Raw catalog access materializes a pending subtree, never an earlier root.
Point reads inside a table use `getNested` and do not need this flush. -/
def get (store : ObjectStore) (root : Root) (key : String) : IO (Option ObjectRef) := do
  if let .buffered _ subtrees := root then
    if let some tree := pending subtrees key then return ← DB.persist store tree
  getTree store root.tree (bits key.toUTF8)

def getNested (store : ObjectStore) (root : Root) (table : String) (key : Radix.Key) : IO (Option ObjectRef) := do
  if let .buffered _ subtrees := root then
    if let some tree := pending subtrees table then return ← getTree store tree key
  DB.get store (← getTree store root.tree (bits table.toUTF8)) key

/-- Untouched links remain unopened, and previously expanded shared paths
are reused rather than persisted and fetched again after each update. -/
def expandM [Monad m] (fetch : ObjectRef → Radix.Key → m Tree) (tree : Tree) (key : Radix.Key) : m Tree := do
  match tree with
  | .empty => pure .empty
  | .link ref => fetch ref key
  | .node stem value zero one =>
    let some rest := suffix stem key | return tree
    match rest with
    | [] => pure tree
    | bit :: tail =>
      if bit then
        let child ← expandM fetch one tail
        pure (.node stem value zero child)
      else
        let child ← expandM fetch zero tail
        pure (.node stem value child one)

theorem node_same (resolve : ObjectRef → Radix.Key → Option ObjectRef)
    (stem : Radix.Key) (value : Option ObjectRef) (a b zero one : Tree)
    (left : ∀ key, Radix.lookup resolve a key = Radix.lookup resolve zero key)
    (right : ∀ key, Radix.lookup resolve b key = Radix.lookup resolve one key) (query : Radix.Key) :
    Radix.lookup resolve (.node stem value a b) query =
      Radix.lookup resolve (.node stem value zero one) query := by
  simp only [Radix.lookup]
  congr 1
  funext rest
  cases rest with
  | nil => rfl
  | cons bit rest => cases bit <;> simp [left, right]

theorem expandM_reference (resolve : ObjectRef → Radix.Key → Option ObjectRef)
    (fetch : ObjectRef → Radix.Key → Tree)
    (exact : ∀ ref key query, Radix.lookup resolve (fetch ref key) query = resolve ref query)
    (tree : Tree) (key query : Radix.Key) :
    Radix.lookup resolve ((expandM (m := Id) (fun ref key => pure (fetch ref key)) tree key).run) query =
      Radix.lookup resolve tree query := by
  induction tree generalizing key query with
  | empty => rfl
  | link ref => exact exact ref key query
  | node stem value zero one iz io =>
      simp only [expandM]
      cases found : suffix stem key with
      | none => rfl
      | some rest => cases rest with
        | nil => rfl
        | cons bit rest =>
          cases bit <;> simp only [Bool.false_eq_true, ↓reduceIte, Id.run_bind, Id.run_pure]
          · exact node_same resolve stem value _ _ _ _ (iz rest) (fun _ => rfl) query
          · exact node_same resolve stem value _ _ _ _ (fun _ => rfl) (io rest) query

/-- Open only the changed path and count newly opened cells. Retained sibling
costs already belong to the enclosing Sized value. -/
def expandMeasuredM [Monad m] (fetch : ObjectRef → Radix.Key → m Tree)
    (tree : Tree) (key : Radix.Key) : m (WriteBuffer.Growth tree) := do
  match shape : tree with
  | .empty => pure ⟨.empty, 0, by simp [shape, WriteBuffer.units]⟩
  | .link ref =>
    let opened ← fetch ref key
    pure ⟨opened, WriteBuffer.units opened, by simp [shape, WriteBuffer.units]⟩
  | .node stem value zero one =>
    let some rest := suffix stem key | return ⟨tree, 0, by omega⟩
    match rest with
    | [] => pure ⟨tree, 0, by omega⟩
    | bit :: tail =>
      if bit then
        let child ← expandMeasuredM fetch one tail
        pure ⟨.node stem value zero child.tree, child.added, by
          have := child.exact; simp only [shape, WriteBuffer.units]; omega⟩
      else
        let child ← expandMeasuredM fetch zero tail
        pure ⟨.node stem value child.tree one, child.added, by
          have := child.exact; simp only [shape, WriteBuffer.units]; omega⟩

theorem expandMeasuredM_reference [Monad m] [LawfulMonad m]
    (fetch : ObjectRef → Radix.Key → m Tree) (tree : Tree) (key : Radix.Key) :
    (·.tree) <$> expandMeasuredM fetch tree key = expandM fetch tree key := by
  induction tree generalizing key with
  | empty => simp [expandMeasuredM, expandM]
  | link ref => simp [expandMeasuredM, expandM]
  | node stem value zero one iz io =>
    simp only [expandMeasuredM, expandM]
    cases found : suffix stem key with
    | none => simp
    | some rest => cases rest with
      | nil => simp
      | cons bit tail =>
        cases bit
        · simp [bind_pure_comp, ← iz tail]
        · simp [bind_pure_comp, ← io tail]

def applyMeasured (before : SubtreeBuffer.SizedTree) (key : Radix.Key)
    (value : Option ObjectRef) : Except String SubtreeBuffer.SizedTree :=
  match accepted : Radix.update before.tree key value with
  | .ok next => .ok (before.updated key value next accepted).pruned
  | .error _ => .error "logical buffer update encountered an unexpanded path"

theorem applyMeasured_reference (before : SubtreeBuffer.SizedTree) (key : Radix.Key)
    (value : Option ObjectRef) :
    (applyMeasured before key value).map (·.tree) =
      ((Radix.update before.tree key value).mapError fun _ =>
        "logical buffer update encountered an unexpanded path").map (fun next => Radix.prune next.tree) := by
  unfold applyMeasured
  split <;> rename_i accepted
  · simp [accepted, Except.map, Except.mapError, WriteBuffer.Sized.pruned_exact,
      WriteBuffer.Sized.updated]
  · simp [accepted, Except.map, Except.mapError]

def editSized (store : ObjectStore) (before : SubtreeBuffer.SizedTree) (key : Radix.Key)
    (value : Option ObjectRef) : IO SubtreeBuffer.SizedTree := do
  let growth ← expandMeasuredM (fun ref key => DB.expand store (some ref) key) before.tree key
  IO.ofExcept (applyMeasured (before.grow growth) key value)

theorem edited_lookup (resolve : ObjectRef → Radix.Key → Option ObjectRef)
    (tree : Tree) (key : Radix.Key) (value : Option ObjectRef) (node : Radix.Node ObjectRef ObjectRef)
    (accepted : Radix.update tree key value = .ok node) (query : Radix.Key) :
    Radix.lookup resolve (Radix.prune node.tree) query =
      if query = key then value else Radix.lookup resolve tree query := by
  rw [Radix.prune_lookup]
  exact Radix.update_lookup resolve tree key value node accepted query

def editResident (store : ObjectStore)
    (resident : WriteBuffer.Resident ObjectRef ObjectRef bufferUnits)
    (key : String) (value : Option ObjectRef) :
    IO (WriteBuffer.Resident ObjectRef ObjectRef bufferUnits) := do
  if (← getTree store resident.tree (bits key.toUTF8)) == value then return resident
  let next ← editSized store resident.sized (bits key.toUTF8) value
  WriteBuffer.rebalanceSizedM bufferUnits (fun branch _ => DB.persist store branch) next

/-- Spill the oldest tables until their total retained cost fits. No number
of tables gets an independent allowance. Spill publication is still scoped
by Session.stage and the transaction's final freeze. -/
def drain (store : ObjectStore) (catalog : WriteBuffer.Resident ObjectRef ObjectRef bufferUnits)
    (batch : SubtreeBuffer.Batch) :
    IO (WriteBuffer.Resident ObjectRef ObjectRef bufferUnits × SubtreeBuffer.SizedResident) :=
  SubtreeBuffer.drainSizedM (DB.persist store) (editResident store) catalog batch

def set (store : ObjectStore) (root : Root) (key : String)
    (value : Option ObjectRef) : IO Root := do
  match root with
  | .saved ref =>
    if (← DB.get store ref (bits key.toUTF8)) == value then return root
    return .saved (← DB.edit store ref (bits key.toUTF8) value)
  | .buffered resident subtrees =>
    -- A direct root replacement supersedes every pending edit to that table.
    -- `drain` supplies the aggregate certificate after removing those edits.
    let (resident, subtrees) ← drain store resident (subtrees.batch.erase key)
    pure (.buffered (← editResident store resident key value) subtrees)

def setNested (store : ObjectStore) (root : Root) (table : String) (key : Radix.Key)
    (value : Option ObjectRef) : IO Root := do
  if (← getNested store root table key) == value then return root
  match root with
  | .saved _ =>
    let ref ← get store root table
    set store root table (← DB.edit store ref key value)
  | .buffered resident subtrees =>
    let tree ← match subtrees.batch.find table with
      | some tree => pure tree
      | none => pure (WriteBuffer.Sized.measure (linked (← getTree store resident.tree (bits table.toUTF8))))
    let tree ← editSized store tree key value
    let (resident, subtrees) ← drain store resident (subtrees.batch.put table tree)
    pure (.buffered resident subtrees)

/-- Apply one bounded memtable to a nested radix before deciding whether the
finished subtree must spill.  Point-at-a-time `setNested` rebalances the same
large tree after every row; this path expands each changed search path but
rebalances and persists only the final tree. -/
def editNestedBatch (store : ObjectStore) (before : SubtreeBuffer.SizedTree)
    (rows : List (Radix.Key × Option ObjectRef)) : IO SubtreeBuffer.SizedTree := do
  let mut tree := before
  for (key, value) in rows do
    unless (← getTree store tree.tree key) == value do
      tree ← editSized store tree key value
  pure tree

/-- A batch is deliberately small enough to be owned by one text-index page.
The proof argument prevents callers from turning this optimization into an
unbounded resident write set.  Later duplicate rows retain sequential-update
semantics because `editNestedBatch` processes the list in order. -/
def setNestedBatch (store : ObjectStore) (root : Root) (table : String)
    (rows : List (Radix.Key × Option ObjectRef)) (_bounded : rows.length ≤ 32) : IO Root := do
  match root.begin with
  | .saved _ => throw (IO.userError "nested batch did not enter its bounded overlay")
  | .buffered resident subtrees =>
      let tree ← match subtrees.batch.find table with
        | some tree => pure tree
        | none => pure (WriteBuffer.Sized.measure
            (linked (← getTree store resident.tree (bits table.toUTF8))))
      let tree ← editNestedBatch store tree rows
      let (resident, subtrees) ← drain store resident (subtrees.batch.put table tree)
      pure (.buffered resident subtrees)

def freeze (store : ObjectStore) (root : Root) : IO Root := do
  match root with
  | .saved _ => pure root
  | .buffered resident subtrees =>
    let catalog ← SubtreeBuffer.flushM (DB.persist store) (editResident store) resident subtrees.entries
    pure (.saved (← DB.persist store catalog.tree))

/-- The executed editor plus bounded partial spill changes exactly the
requested key. The persistence premise concerns individual immutable trees,
not equality of an already computed index or query result. -/
theorem buffered_edit_reference (resolve : ObjectRef → Radix.Key → Option ObjectRef)
    (freeze : Tree → Radix.Key → Option ObjectRef)
    (stored : ∀ tree anchor query,
      Radix.lookup resolve (WriteBuffer.link (freeze tree anchor)) query = Radix.lookup resolve tree query)
    (tree : Tree) (key : Radix.Key) (value : Option ObjectRef) (node : Radix.Node ObjectRef ObjectRef)
    (accepted : Radix.update tree key value = .ok node) (query : Radix.Key) :
    Radix.lookup resolve
      ((WriteBuffer.rebalanceM (m := Id) bufferUnits freeze (Radix.prune node.tree)).run.tree) query =
      if query = key then value else Radix.lookup resolve tree query := by
  rw [WriteBuffer.rebalance_exact bufferUnits resolve freeze stored]
  exact edited_lookup resolve tree key value node accepted query

theorem measured_edit_reference (resolve : ObjectRef → Radix.Key → Option ObjectRef)
    (freeze : Tree → Radix.Key → Option ObjectRef)
    (stored : ∀ tree anchor query,
      Radix.lookup resolve (WriteBuffer.link (freeze tree anchor)) query = Radix.lookup resolve tree query)
    (before : SubtreeBuffer.SizedTree) (key : Radix.Key) (value : Option ObjectRef)
    (node : Radix.Node ObjectRef ObjectRef) (accepted : Radix.update before.tree key value = .ok node)
    (query : Radix.Key) :
    Radix.lookup resolve
      ((WriteBuffer.rebalanceSizedM (m := Id) bufferUnits freeze
        (before.updated key value node accepted).pruned).run.tree) query =
      if query = key then value else Radix.lookup resolve before.tree query := by
  rw [WriteBuffer.rebalanceSizedM_reference, WriteBuffer.rebalance_exact bufferUnits resolve freeze stored,
    WriteBuffer.Sized.pruned_exact]
  exact edited_lookup resolve before.tree key value node accepted query

end Eggshell.DB.LogicalRoot

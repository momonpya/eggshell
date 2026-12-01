module

public import Eggshell.DB.CongruenceModel
public import Eggshell.DB.UnionFind
public import Eggshell.Storage.ValueFrames
public import Eggshell.DB.StructuralIntern

@[expose] public section
namespace Eggshell.DB.CongruenceIndex
open Lean Storage GraphCodec
open UnionFind (Node Root)
open CongruenceModel

abbrev Frame := Form ObjectRef Node

def Frame.encode : Frame → Object
  | .atom bytes => .record "value.atom" [bytes]
  | .apply operator arguments => .record (operatorTag operator) [arguments.reference]
  | .nil => .record "refs.nil" []
  | .semantic value tail => .record "refs.semantic" [value.reference, tail.reference]
  | .exact value tail => .record "refs.exact" [value, tail.reference]

def decode (kind : UnionFind.Kind) (object : Object) : Except String Frame := do
  match kind with
  | .value => match ← ValueFrame.decode object with
    | .atom bytes => pure (.atom bytes)
    | .apply operator arguments => pure (.apply operator ⟨.refs, arguments⟩)
  | .refs => match ← RefFrame.decode object with
    | .nil => pure .nil
    | .cons .semantic value tail => pure (.semantic ⟨.value, value⟩ ⟨.refs, tail⟩)
    | .cons .exact value tail => pure (.exact value ⟨.refs, tail⟩)

def frame (store : ObjectStore) (node : Node) : IO Frame := do
  IO.ofExcept (decode node.kind (← store.get node.reference))

def Frame.literal : Frame → Option StructuralIntern.Input
  | .atom bytes => some ⟨.bytes, bytes⟩
  | .exact value _ => some ⟨.value, value⟩
  | _ => none

def Frame.withLiteral (form : Frame) (canonical : ObjectRef) : Frame :=
  match form with
  | .atom _ => .atom canonical
  | .exact _ tail => .exact canonical tail
  | _ => form

theorem literal_keeps_dependencies (form : Frame) (canonical : ObjectRef) :
    (form.withLiteral canonical).dependencies = form.dependencies := by
  cases form <;> rfl

/-- Structural literal keys can be shared across byte/Value encodings.
Pending interning yields, and never substitutes a raw physical key as if
that were a completed structural answer. Semantic child roots are separate. -/
def canonicalFrame (tx : Transaction) (node : Node) : IO (Transaction × Option Frame) := do
  let raw ← frame tx.base.db.objects.store node
  let some literal := raw.literal | return (tx, some raw)
  let (tx, key) ← StructuralIntern.ensure tx literal
  pure (tx, key.map raw.withLiteral)

def nodeKey (node : Node) : String := (toJson (node.kind, node.reference.id)).compress
def termsTable (scope : ObjectRef) : String := (toJson ("congruence.terms.v1", scope.id)).compress
def parentsTable (scope : ObjectRef) : String := (toJson ("congruence.parents.v1", scope.id)).compress
def pendingKey (scope : ObjectRef) : String := (toJson ("congruence.pending.v1", scope.id)).compress
def activeKey (scope : ObjectRef) : String := (toJson ("congruence.active.v1", scope.id)).compress

def requireScope (tx : Transaction) (scope : ObjectRef) : IO Unit := do
  let (found, _) ← UnionFind.headerWith tx.base.db.objects.store tx.get scope
  unless found.isSome do throw (IO.userError "congruence scope is missing")

/-- Parent-use bags are class-indexed. The row repeats its entire key, so
lookup never treats a digest/key collision as an equality proof. -/
def getParents (tx : Transaction) (scope : ObjectRef) (root : Node) : IO (Option ObjectRef) := do
  let some ref ← tx.tableGet (parentsTable scope) (nodeKey root) | return none
  let .record metadata [node, parents] ← tx.base.db.objects.store.get ref |
    throw (IO.userError "invalid congruence parent bag")
  let (format, original) : String × Node ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.congruence.parents.v1" && original == root && node == root.reference do
    throw (IO.userError "congruence parent bag belongs to another class")
  pure (some parents)

def setParents (tx : Transaction) (scope : ObjectRef) (root : Node)
    (parents : Option ObjectRef) : IO Transaction := do
  let entry ← parents.mapM fun parents => do
    tx.base.db.objects.store.put (.record (toJson ("eggshell.congruence.parents.v1", root)).compress
      [root.reference, parents])
  tx.tableSet (parentsTable scope) (nodeKey root) entry

def joinBags (store : ObjectStore) (left right : Option ObjectRef) : IO (Option ObjectRef) := do
  match left, right with
  | none, _ => pure right
  | _, none => pure left
  | some left, some right => some <$> store.put (.record "sequence.join" [left, right])

structure Pending where
  tree : ObjectRef
  tail : Option ObjectRef

def Pending.encode (pending : Pending) : Object :=
  .record "eggshell.congruence.pending.v1" (pending.tree :: pending.tail.toList)

def Pending.decode : Object → Except String Pending
  | .record "eggshell.congruence.pending.v1" [tree] => .ok ⟨tree, none⟩
  | .record "eggshell.congruence.pending.v1" [tree, tail] => .ok ⟨tree, some tail⟩
  | _ => .error "invalid congruence pending cell"

theorem pending_roundtrip (pending : Pending) : Pending.decode pending.encode = .ok pending := by
  cases pending with
  | mk tree tail => cases tail <;> rfl

def push (store : ObjectStore) (tree : ObjectRef) (tail : Option ObjectRef) : IO (Option ObjectRef) :=
  some <$> store.put (Pending.encode ⟨tree, tail⟩)

def enqueue (tx : Transaction) (scope : ObjectRef) (tree : Option ObjectRef) : IO Transaction := do
  let some tree := tree | return tx
  let pending ← push tx.base.db.objects.store tree (← tx.get (pendingKey scope))
  tx.set (pendingKey scope) pending

def loadNode (store : ObjectStore) (ref : ObjectRef) : IO Node := do
  IO.ofExcept (Node.decode (← store.get ref))

def member (tx : Transaction) (scope : ObjectRef) (node : Node) : IO Bool := do
  let some ref ← tx.tableGet (termsTable scope) (nodeKey node) | return false
  unless (← loadNode tx.base.db.objects.store ref) == node do
    throw (IO.userError "congruence term key was substituted")
  pure true

/-- Resolving dependencies is a separate budgeted UnionFind walk. The
registration step receives at most two completed roots and validates each
against this transaction. No whole graph or unbounded argument list is used. -/
def normalized (tx : Transaction) (scope : ObjectRef) (form : Frame) (roots : List Root) : IO Frame := do
  unless roots.length == form.dependencies.length do
    throw (IO.userError "congruence dependency roots are incomplete")
  for (dependency, root) in form.dependencies.zip roots do
    unless root.origin == dependency && root.node.kind == dependency.kind do
      throw (IO.userError "congruence dependency request changed")
    let header ← UnionFind.requireBinding tx.base.head tx.base.db.objects.store tx.get scope root.binding
    UnionFind.requireRoot tx.base.db.objects.store header root
  match form, roots with
  | .atom bytes, [] => pure (.atom bytes)
  | .nil, [] => pure .nil
  | .apply operator _, [arguments] => pure (.apply operator arguments.node)
  | .semantic _ _, [value, tail] => pure (.semantic value.node tail.node)
  | .exact value _, [tail] => pure (.exact value tail.node)
  | _, _ => throw (IO.userError "congruence dependency shape changed")

/-- Register a newly admitted native frame and every substitutable parent
dependency atomically, including the empty-to-first-parent transition.
Literal/Exact heads are not semantic dependencies. Same-class children add
one use entry. Replay is a no-op, not another queued rebuild. -/
def register (tx : Transaction) (scope : ObjectRef) (node : Node) (roots : List Root) : IO Transaction := do
  if ← member tx scope node then return tx
  let store := tx.base.db.objects.store
  let (_, header) ← UnionFind.headerWith store tx.get scope
  unless (← UnionFind.getRow store header.members node).isSome do
    throw (IO.userError "congruence term has not been admitted")
  let form ← frame store node
  let signature ← normalized tx scope form roots
  let entry ← store.put node.encode
  let leaf ← store.put (.record "sequence.leaf" [entry])
  let mut tx ← tx.tableSet (termsTable scope) (nodeKey node) (some entry)
  for root in signature.dependencies.eraseDups do
    tx ← setParents tx scope root (← joinBags store (← getParents tx scope root) (some leaf))
  enqueue tx scope (some leaf)

/-- A class link and its affected-parent notification are one publication.
Only the losing class's parents need new signatures; winner-only uses keep
their representatives. Joining bags does not enumerate a large class. -/
def link (tx : Transaction) (scope : ObjectRef) (left right : Root) : IO (Transaction × Option UnionFind.Link) := do
  let (tx, plan) ← UnionFind.link tx scope left right
  let some plan := plan | return (tx, none)
  let losing ← getParents tx scope plan.loser.node
  let winning ← getParents tx scope plan.winner.node
  let tx ← setParents tx scope plan.loser.node none
  let tx ← setParents tx scope plan.winner.node (← joinBags tx.base.db.objects.store losing winning)
  pure (← enqueue tx scope losing, some plan)

structure Ticket where
  node : Node
  reference : ObjectRef
  deriving Repr, DecidableEq, ToJson, FromJson

def activate (tx : Transaction) (scope : ObjectRef) (node : Node) : IO Ticket := do
  let entry ← tx.base.db.objects.store.put (.record
    (toJson ("eggshell.congruence.active.v1", tx.base.head.identity, scope, node,
      tx.base.head.generation, (← tx.savedRoot))).compress [node.reference])
  pure ⟨node, entry⟩

def activeTicket (tx : Transaction) (scope : ObjectRef) (entry : ObjectRef) : IO Ticket := do
  let .record metadata [ref] ← tx.base.db.objects.store.get entry |
    throw (IO.userError "invalid active congruence task")
  let (format, source, originalScope, node, _, _) :
      String × String × ObjectRef × Node × Nat × Option ObjectRef ←
    IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.congruence.active.v1" && source == tx.base.head.identity &&
      originalScope == scope && ref == node.reference do
    throw (IO.userError "active congruence task binding changed")
  pure ⟨node, entry⟩

inductive Next where
  | empty
  | branch
  | parent (ticket : Ticket)
  deriving Repr, DecidableEq

/-- Yield at most one parent. A yielded parent is durably active until an
explicit acknowledgement; popping a queue page does not lose unfinished
work. New unions may enqueue more work while that parent is active. -/
def next (tx : Transaction) (scope : ObjectRef) : IO (Transaction × Next) := do
  requireScope tx scope
  let store := tx.base.db.objects.store
  if let some active ← tx.get (activeKey scope) then
    return (tx, .parent (← activeTicket tx scope active))
  let some pending ← tx.get (pendingKey scope) | return (tx, .empty)
  let pending ← IO.ofExcept (Pending.decode (← store.get pending))
  let frame ← IO.ofExcept (ForeignStack.sequence (← store.get pending.tree))
  let mut tail := pending.tail
  for child in frame.children.reverse do
    unless child.height < pending.tree.height do
      throw (IO.userError "congruence pending tree does not decrease")
    tail ← push store child tail
  let tx ← tx.set (pendingKey scope) tail
  match frame.item with
  | some entry =>
    let parent ← loadNode store entry
    unless ← member tx scope parent do throw (IO.userError "congruence pending parent is unregistered")
    let ticket ← activate tx scope parent
    pure (← tx.set (activeKey scope) (some ticket.reference), .parent ticket)
  | none => pure (tx, .branch)

def acknowledges (active : Ticket) (requested : Ticket) : Bool := decide (active = requested)

theorem acknowledges_exact (active requested : Ticket) : acknowledges active requested = true ↔ active = requested := by
  simp [acknowledges]

theorem different_activation_rejected (active requested : Ticket)
    (different : active.reference ≠ requested.reference) : acknowledges active requested = false := by
  simp only [acknowledges, decide_eq_false_iff_not]
  intro same
  exact different (congrArg Ticket.reference same)

/-- Mechanical queue acknowledgement only. The native congruence worker
must publish the processed signature/derived work in this same transaction
before acknowledging. Queue emptiness alone is not semantic completeness. -/
def acknowledge (tx : Transaction) (scope : ObjectRef) (ticket : Ticket) : IO Transaction := do
  requireScope tx scope
  let some active ← tx.get (activeKey scope) | throw (IO.userError "congruence has no active parent")
  unless acknowledges (← activeTicket tx scope active) ticket do
    throw (IO.userError "congruence active task changed")
  tx.set (activeKey scope) none

end Eggshell.DB.CongruenceIndex

module

public import Eggshell.DB.UnionFindModel
public import Eggshell.DB.ReadView
public import Eggshell.DB.Tables
public import Eggshell.DB.ForeignStack
public import Eggshell.Union

@[expose] public section
namespace Eggshell.DB.UnionFind
open Lean Storage UnionFindModel

inductive Kind where
  | value | refs
  deriving Repr, DecidableEq, BEq, ToJson, FromJson

/-- Value classes and argument-list classes are disjoint. Reference identity
here is a physical node identity, not a claim that different encodings have
different meanings. Structural interning/congruence admission belongs to the
producer; this layer never turns different roots into semantic inequality. -/
structure Node where
  kind : Kind
  reference : ObjectRef
  deriving Repr, DecidableEq, BEq, ToJson, FromJson

def Node.key (node : Node) : Radix.Key := bits (toJson (node.kind, node.reference.id)).compress.toUTF8

def Node.encode (node : Node) : Object :=
  .record (toJson ("eggshell.union-find.alias.v1", node)).compress [node.reference]

def Node.decode (object : Object) : Except String Node := do
  let .record metadata [ref] := object | throw "invalid union-find alias"
  let (format, node) : String × Node ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.union-find.alias.v1" && node.reference == ref && ref.valid do
    throw "invalid union-find alias binding"
  pure node

def Row.encode (row : UnionFindModel.Row Node) : Object :=
  .record (toJson ("eggshell.union-find.row.v1", row)).compress [row.node.reference, row.parent.reference]

def Row.decode (object : Object) : Except String (UnionFindModel.Row Node) := do
  let .record metadata dependencies := object | throw "invalid union-find row"
  let (format, row) : String × UnionFindModel.Row Node ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.union-find.row.v1" && row.node.kind == row.parent.kind &&
      row.node.reference.valid && row.parent.reference.valid &&
      dependencies == [row.node.reference, row.parent.reference] do
    throw "invalid union-find row binding"
  pure row

structure Header where
  scope : ObjectRef
  ceiling : Nat
  members : Option ObjectRef
  classes : Option ObjectRef
  deriving Repr, DecidableEq, BEq, ToJson, FromJson

def Header.encode (header : Header) : Object :=
  .record (toJson ("eggshell.union-find.scope.v1", header)).compress
    (header.scope :: (header.members.toList ++ header.classes.toList))

def Header.decode (object : Object) : Except String Header := do
  let .record metadata dependencies := object | throw "invalid union-find scope"
  let (format, header) : String × Header ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.union-find.scope.v1" && header.scope.valid &&
      dependencies == header.scope :: (header.members.toList ++ header.classes.toList) do
    throw "invalid union-find scope binding"
  pure header

def scopeKey (scope : ObjectRef) : String := (toJson ("union-find.v1", scope.id)).compress

def headerWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (scope : ObjectRef) : IO (Option ObjectRef × Header) := do
  let ref ← getKey (scopeKey scope)
  let header ← match ref with
    | none => pure ⟨scope, 0, none, none⟩
    | some ref => IO.ofExcept (Header.decode (← store.get ref))
  unless header.scope == scope do throw (IO.userError "union-find scope was substituted")
  pure (ref, header)

def getRow (store : ObjectStore) (members : Option ObjectRef) (node : Node) :
    IO (Option (UnionFindModel.Row Node)) := do
  let some ref ← DB.get store members node.key | return none
  let row ← IO.ofExcept (Row.decode (← store.get ref))
  unless row.node == node do throw (IO.userError "union-find row belongs to another node")
  pure (some row)

def setRow (store : ObjectStore) (members : Option ObjectRef) (row : UnionFindModel.Row Node) :
    IO (Option ObjectRef) := do
  DB.edit store members row.node.key (some (← store.put (Row.encode row)))

def getClass (store : ObjectStore) (classes : Option ObjectRef) (node : Node) : IO ObjectRef := do
  let some ref ← DB.get store classes node.key | throw (IO.userError "union-find class is missing")
  let .record metadata [original, members] ← store.get ref | throw (IO.userError "invalid union-find class")
  let (format, bound) : String × Node ← IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.union-find.class.v1" && bound == node && original == node.reference do
    throw (IO.userError "union-find class belongs to another root")
  pure members

def setClass (store : ObjectStore) (classes : Option ObjectRef) (node : Node)
    (members : ObjectRef) : IO (Option ObjectRef) := do
  let entry ← store.put (.record (toJson ("eggshell.union-find.class.v1", node)).compress
    [node.reference, members])
  DB.edit store classes node.key (some entry)

def publish (tx : Transaction) (header : Header) : IO Transaction := do
  tx.set (scopeKey header.scope) (some (← tx.base.db.objects.store.put header.encode))

/-- Admission is explicit and idempotent. Querying a missing node is an
error, so a missing/incomplete scope cannot certify a singleton class. -/
def admit (tx : Transaction) (scope : ObjectRef) (node : Node) : IO Transaction := do
  let store := tx.base.db.objects.store
  let (_, header) ← headerWith store tx.get scope
  if (← getRow store header.members node).isSome then return tx
  let members ← setRow store header.members ⟨node, node, 0⟩
  let singleton ← store.put (.record "sequence.leaf" [← store.put node.encode])
  let classes ← setClass store header.classes node singleton
  publish tx {header with members, classes}

structure Binding where
  source : String
  scope : ObjectRef
  header : Option ObjectRef
  deriving Repr, DecidableEq, BEq, ToJson, FromJson

def Binding.agrees (binding : Binding) (source : String) (scope : ObjectRef)
    (header : Option ObjectRef) : Bool :=
  decide (binding.source = source ∧ binding.scope = scope ∧ binding.header = header)

theorem Binding.agrees_exact (binding : Binding) (source : String) (scope : ObjectRef)
    (header : Option ObjectRef) : binding.agrees source scope header = true ↔
      binding.source = source ∧ binding.scope = scope ∧ binding.header = header := by
  simp [agrees]

def requireBinding (head : Head) (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (scope : ObjectRef) (binding : Binding) : IO Header := do
  let (ref, header) ← headerWith store getKey scope
  unless binding.agrees head.identity scope ref do
    throw (IO.userError "union-find source, scope or revision changed")
  pure header

structure Job where
  binding : Binding
  cursor : UnionFindModel.Cursor Node
  deriving Repr, DecidableEq, ToJson, FromJson

def Job.forRequest (job : Job) (request : Node) : Bool := decide (job.cursor.origin = request)

theorem Job.other_request_rejected (job : Job) (request : Node)
    (different : job.cursor.origin ≠ request) : job.forRequest request = false := by
  simp [forRequest, different]

/-- Foreign source references are metadata, not scratch object dependencies.
Source lifetime is protected by each bounded ReadView callback. -/
def Job.encode (job : Job) : Object :=
  .record (toJson ("eggshell.union-find.job.v1", job)).compress []

def Job.decode (object : Object) : Except String Job := do
  let .record metadata [] := object | throw "invalid union-find job"
  let (format, job) : String × Job ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.union-find.job.v1" && !job.binding.source.isEmpty &&
      job.binding.scope.valid && job.cursor.origin.reference.valid && job.cursor.current.reference.valid &&
      job.cursor.origin.kind == job.cursor.current.kind do throw "invalid union-find job binding"
  unless if job.cursor.visited == 0 then
      job.cursor.current == job.cursor.origin && job.cursor.previousRank.isNone
    else job.cursor.previousRank.isSome do throw "invalid union-find continuation"
  pure job

def startWith (head : Head) (getKey : String → IO (Option ObjectRef))
    (scope : ObjectRef) (node : Node) : IO Job := do
  pure ⟨⟨head.identity, scope, ← getKey (scopeKey scope)⟩, UnionFindModel.Cursor.begin node⟩

structure Root where
  binding : Binding
  origin : Node
  node : Node
  rank : Nat
  deriving Repr, DecidableEq, ToJson, FromJson

inductive Result where
  | pending (job : Job)
  | root (root : Root)
  deriving Repr, DecidableEq

structure Page (budget : Nat) where
  result : Result
  reads : Nat
  bounded : reads ≤ budget

/-- Reads at most `budget` membership rows and no Value/Atom bodies. The
binding read is separate. Each call is bounded; a caller persists a pending
Job in its own scratch DB, without retaining a source connection. -/
def advanceWith (head : Head) (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (scope : ObjectRef) (request : Node) (job : Job) (budget : Nat) : IO (Page budget) := do
  unless budget ≤ 256 do throw (IO.userError "union-find page budget exceeds 256")
  unless job.forRequest request do throw (IO.userError "union-find request changed")
  let header ← requireBinding head store getKey scope job.binding
  let step := fun cursor : UnionFindModel.Cursor Node => do
    let some row ← getRow store header.members cursor.current |
      throw (IO.userError "union-find member is missing")
    IO.ofExcept (inspect header.ceiling cursor row)
  let page ← advanceM step budget job.cursor
  let result := match page.result with
    | .root row => .root ⟨job.binding, job.cursor.origin, row.node, row.rank⟩
    | .pending cursor => .pending {job with cursor}
  pure ⟨result, page.reads, page.bounded⟩

def advancePage (directory : System.FilePath) (scope : ObjectRef) (request : Node) (job : Job)
    (budget : Nat := 64) : IO (Page budget) := do
  -- The scheduler slice limit never limits the number of members or clients.
  ReadView.withOpen directory fun view => advanceWith view.head view.store view.get scope request job budget

structure Link where
  loser : UnionFindModel.Row Node
  winner : UnionFindModel.Row Node
  tied : Bool
  deriving Repr, DecidableEq

/-- Used only after both input roots have been revalidated in the current
transaction. The winner is chosen by rank; no class-member scan occurs. -/
def planLink (left right : Root) : Link :=
  let (loser, winner) := if left.rank ≤ right.rank then (left, right) else (right, left)
  let tied := loser.rank == winner.rank
  ⟨⟨loser.node, winner.node, loser.rank⟩,
    ⟨winner.node, winner.node, if tied then winner.rank + 1 else winner.rank⟩, tied⟩

def Link.writes (plan : Link) : List (UnionFindModel.Row Node) :=
  if plan.tied then [plan.loser, plan.winner] else [plan.loser]

theorem Link.writes_bounded (plan : Link) : 1 ≤ plan.writes.length ∧ plan.writes.length ≤ 2 := by
  unfold writes
  split <;> simp

def Link.patched (plan : Link) (before : Node → UnionFindModel.Row Node) (node : Node) : UnionFindModel.Row Node :=
  if node = plan.loser.node then plan.loser
  else if plan.tied && decide (node = plan.winner.node) then plan.winner
  else before node

theorem planLink_model (forest : Forest Node) (left right : Root)
    (leftRoot : forest.parent left.node = left.node) (rightRoot : forest.parent right.node = right.node)
    (leftRank : forest.rank left.node = left.rank) (rightRank : forest.rank right.node = right.rank)
    (different : left.node ≠ right.node) (ordered : left.rank ≤ right.rank) (node : Node) :
    let next := forest.link left.node right.node leftRoot rightRoot different (by omega)
    (planLink left right).patched (fun n => ⟨n, forest.parent n, forest.rank n⟩) node =
      ⟨node, next.parent node, next.rank node⟩ := by
  by_cases losing : node = left.node
  · subst node
    simp [Link.patched, planLink, ordered, Forest.link, linkParent, linkRank, different, leftRank]
  · by_cases winning : node = right.node
    · subst node
      by_cases tied : left.rank = right.rank
      · simp [Link.patched, planLink, Forest.link, linkParent, linkRank, losing,
          leftRank, rightRank, tied, rightRoot]
      · simp [Link.patched, planLink, ordered, Forest.link, linkParent, linkRank, losing,
          leftRank, rightRank, tied, rightRoot]
    · simp [Link.patched, planLink, ordered, Forest.link, linkParent, linkRank, losing, winning]

theorem planLink_model_reversed (forest : Forest Node) (left right : Root)
    (leftRoot : forest.parent left.node = left.node) (rightRoot : forest.parent right.node = right.node)
    (leftRank : forest.rank left.node = left.rank) (rightRank : forest.rank right.node = right.rank)
    (different : left.node ≠ right.node) (ordered : ¬ left.rank ≤ right.rank) (node : Node) :
    let next := forest.link right.node left.node rightRoot leftRoot different.symm (by omega)
    (planLink left right).patched (fun n => ⟨n, forest.parent n, forest.rank n⟩) node =
      ⟨node, next.parent node, next.rank node⟩ := by
  have reverse : right.rank ≤ left.rank := by omega
  have same : planLink left right = planLink right left := by simp [planLink, ordered, reverse]
  rw [same]
  exact planLink_model forest right left rightRoot leftRoot rightRank leftRank different.symm reverse node

def updateRow (before : Node → UnionFindModel.Row Node) (row : UnionFindModel.Row Node)
    (node : Node) : UnionFindModel.Row Node := if node = row.node then row else before node

/-- The actual one/two-row write list implements the model's sparse patch.
The radix adapter's map interpretation supplies each individual row update. -/
theorem Link.writes_exact (plan : Link) (before : Node → UnionFindModel.Row Node)
    (different : plan.loser.node ≠ plan.winner.node) :
    plan.writes.foldl updateRow before = plan.patched before := by
  funext node
  by_cases losing : node = plan.loser.node
  · subst node
    cases tied : plan.tied <;> simp [writes, tied, updateRow, patched, different]
  · cases tied : plan.tied <;> simp [writes, tied, updateRow, patched, losing]

theorem planLink_ordered (left right : Root) (ordered : left.rank ≤ right.rank) :
    planLink left right = ⟨⟨left.node, right.node, left.rank⟩,
      ⟨right.node, right.node, if left.rank == right.rank then right.rank + 1 else right.rank⟩,
      left.rank == right.rank⟩ := by simp [planLink, ordered]

theorem planLink_reversed (left right : Root) (ordered : ¬ left.rank ≤ right.rank) :
    planLink left right = ⟨⟨right.node, left.node, right.rank⟩,
      ⟨left.node, left.node, if right.rank == left.rank then left.rank + 1 else left.rank⟩,
      right.rank == left.rank⟩ := by simp [planLink, ordered]

def requireRoot (store : ObjectStore) (header : Header) (root : Root) : IO Unit := do
  let some row ← getRow store header.members root.node | throw (IO.userError "union-find root is missing")
  unless row.parent == root.node && row.rank == root.rank && row.rank ≤ header.ceiling do
    throw (IO.userError "union-find root changed")

/-- A mechanical class link, not a semantic admission policy. The caller
must justify the new equality (an admitted Union or a checked congruence).
Both rows and the scope revision publish atomically in the caller's tx.
Old roots are not reusable after an intervening change to this forest. -/
def link (tx : Transaction) (scope : ObjectRef) (left right : Root) : IO (Transaction × Option Link) := do
  let store := tx.base.db.objects.store
  let header ← requireBinding tx.base.head store tx.get scope left.binding
  let _ ← requireBinding tx.base.head store tx.get scope right.binding
  unless left.node.kind == right.node.kind do throw (IO.userError "union-find node kinds differ")
  requireRoot store header left
  requireRoot store header right
  if left.node == right.node then return (tx, none)
  let plan := planLink left right
  let loserClass ← getClass store header.classes plan.loser.node
  let winnerClass ← getClass store header.classes plan.winner.node
  let joined ← store.put (.record "sequence.join" [loserClass, winnerClass])
  let classes ← DB.edit store header.classes plan.loser.node.key none
  let classes ← setClass store classes plan.winner.node joined
  let mut members := header.members
  for row in plan.writes do members ← setRow store members row
  let tx ← publish tx {header with members, classes, ceiling := header.ceiling + 1}
  pure (tx, some plan)

structure Aliases where
  binding : Binding
  root : Node
  tree : ObjectRef
  todo : Option ObjectRef
  deriving Repr, DecidableEq, ToJson, FromJson

def Aliases.complete (cursor : Aliases) : Bool := cursor.todo.isNone

def Aliases.forRequest (cursor : Aliases) (request : Node) : Bool := decide (cursor.root = request)

theorem Aliases.other_request_rejected (cursor : Aliases) (request : Node)
    (different : cursor.root ≠ request) : cursor.forRequest request = false := by
  simp [forRequest, different]

def Aliases.encode (cursor : Aliases) : Object :=
  .record (toJson ("eggshell.union-find.aliases.v1", cursor)).compress cursor.todo.toList

def Aliases.decode (object : Object) : Except String Aliases := do
  let .record metadata dependencies := object | throw "invalid union-find aliases cursor"
  let (format, cursor) : String × Aliases ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.union-find.aliases.v1" && dependencies == cursor.todo.toList &&
      cursor.tree.valid && cursor.root.reference.valid && cursor.binding.scope.valid &&
      !cursor.binding.source.isEmpty do throw "invalid union-find aliases binding"
  pure cursor

def startAliasesWith (head : Head) (source scratch : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (scope : ObjectRef) (root : Root) : IO Aliases := do
  let header ← requireBinding head source getKey scope root.binding
  requireRoot source header root
  let tree ← getClass source header.classes root.node
  pure ⟨root.binding, root.node, tree, ← ForeignStack.push scratch tree none⟩

structure AliasPage (budget : Nat) where
  aliases : Array Node
  next : Aliases
  visits : Nat
  outputBound : aliases.size ≤ visits
  visitBound : visits ≤ budget

def AliasPage.advance (page : AliasPage budget) (room : page.visits < budget)
    (alias : Option Node) (next : Option ObjectRef) : AliasPage budget :=
  let aliases := match alias with | none => page.aliases | some node => page.aliases.push node
  ⟨aliases, {page.next with todo := next}, page.visits + 1, by
    cases found : alias <;> simp only [aliases, found, Array.size_push] <;>
      have := page.outputBound <;> omega, by omega⟩

theorem AliasPage.bound (page : AliasPage budget) : page.aliases.size ≤ budget :=
  Nat.le_trans page.outputBound page.visitBound

/-- A branch-only page is not an exhausted class. The remaining traversal
stack lives in the caller's scratch DB, not in a resident list. A merge adds
one sequence join regardless of the number of physical aliases it joins. -/
def aliasesWith (head : Head) (source scratch : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (scope : ObjectRef) (request : Node) (cursor : Aliases) (budget : Nat := 64) : IO (AliasPage budget) := do
  unless budget ≤ 256 do throw (IO.userError "union-find alias page budget exceeds 256")
  unless cursor.forRequest request do throw (IO.userError "union-find aliases request changed")
  let header ← requireBinding head source getKey scope cursor.binding
  unless (← getClass source header.classes cursor.root) == cursor.tree do
    throw (IO.userError "union-find alias tree changed")
  let mut page : AliasPage budget := ⟨#[], cursor, 0, by simp, by omega⟩
  for _ in [:budget] do
    if page.next.complete then break
    if room : page.visits < budget then
      let (entry, next) ← ForeignStack.step source scratch ForeignStack.sequence page.next.todo
      let node ← entry.mapM fun ref => do IO.ofExcept (Node.decode (← source.get ref))
      if let some node := node then
        unless node.kind == cursor.root.kind do throw (IO.userError "union-find alias kind changed")
      page := page.advance room node next
  pure page

def aliasesPage (directory : System.FilePath) (scratch : ObjectStore) (scope : ObjectRef)
    (request : Node) (cursor : Aliases) (budget : Nat := 64) : IO (AliasPage budget) :=
  ReadView.withOpen directory fun view => aliasesWith view.head view.store scratch view.get scope request cursor budget

/-- Root identity is only a positive semantic witness under an admitted
interpretation. Distinct roots are deliberately not exposed as `false` to
Matcher: congruence, physical aliases and authority coverage must be complete
before a semantic negative answer is justified. -/
theorem same_root_sound (edges : List UnionEdge) (forest : Forest Node)
    (meaning : Node → Value) (admitted : ∀ node, Equivalent edges (meaning node) (meaning (forest.root node)))
    (left right : Node) (same : forest.root left = forest.root right) :
    Equivalent edges (meaning left) (meaning right) :=
  .trans (admitted left) (.symm (same ▸ admitted right))

theorem same_root_preserves_exact (edges : List UnionEdge) (forest : Forest Node)
    (meaning : Node → Value) (admitted : ∀ node, Equivalent edges (meaning node) (meaning (forest.root node)))
    (left right : Node) (same : forest.root left = forest.root right) :
    Value.SameExactFootprint (meaning left) (meaning right) :=
  (same_root_sound edges forest meaning admitted left right same).exactAuthority

end Eggshell.DB.UnionFind

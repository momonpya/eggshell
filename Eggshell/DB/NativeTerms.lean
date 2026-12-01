module

public import Eggshell.DB.CongruenceWorker

@[expose] public section
namespace Eggshell.DB.NativeTerms
open Lean Storage
open UnionFind (Node)

/-- Semantic reachability only. An Exact head is a structural literal, not
a substitutable child; CongruenceIndex.frame supplies this exact boundary. -/
inductive Command where
  | visit (node : Node)
  | finish (node : Node)
  deriving Repr, DecidableEq, ToJson, FromJson

def Command.node : Command → Node
  | .visit node | .finish node => node

def expand (node : Node) (children : List Node) : List Command :=
  children.map Command.visit ++ [.finish node]

structure Cell where
  command : Command
  tail : Option ObjectRef

def Cell.encode (cell : Cell) : Object :=
  .record (toJson ("eggshell.native-terms.cell.v1", cell.command)).compress
    (cell.command.node.reference :: cell.tail.toList)

def Cell.decode (object : Object) : Except String Cell := do
  let .record metadata dependencies := object | throw "invalid native term stack"
  let (format, command) : String × Command ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.native-terms.cell.v1" && command.node.reference.valid do
    throw "invalid native term command"
  match dependencies with
  | [source] =>
    unless source == command.node.reference do throw "native term cell source changed"
    pure ⟨command, none⟩
  | [source, tail] =>
    unless source == command.node.reference do throw "native term cell source changed"
    pure ⟨command, some tail⟩
  | _ => throw "invalid native term dependencies"

/-- The caller supplies at most two children and one finish command. The
rest of a deep traversal is immutable disk state, not a resident List. -/
def prepend (store : ObjectStore) (commands : List Command) (tail : Option ObjectRef) :
    IO (Option ObjectRef) := do
  unless commands.length ≤ 3 do throw (IO.userError "invalid native term expansion")
  let mut todo := tail
  for command in commands.reverse do
    todo := some (← store.put (Cell.encode ⟨command, todo⟩))
  pure todo

def completedTable (scope : ObjectRef) : String := (toJson ("native-terms.completed.v1", scope.id)).compress
def progressTable (scope : ObjectRef) : String := (toJson ("native-terms.progress.v1", scope.id)).compress

/-- This receipt certifies completed child registration, not a completed
semantic closure. The lower-level term-member bit alone is insufficient. -/
def known (tx : Transaction) (scope : ObjectRef) (node : Node) : IO Bool := do
  let some ref ← tx.tableGet (completedTable scope) (CongruenceIndex.nodeKey node) | return false
  let .record metadata [source] ← tx.base.db.objects.store.get ref |
    throw (IO.userError "invalid native term receipt")
  let (format, sourceDB, expectedScope, expectedNode) : String × String × ObjectRef × Node ←
    IO.ofExcept (Json.parse metadata >>= fromJson?)
  unless format == "eggshell.native-terms.complete.v1" && sourceDB == tx.base.head.identity &&
      expectedScope == scope && expectedNode == node && source == node.reference do
    throw (IO.userError "native term receipt binding changed")
  unless ← CongruenceIndex.member tx scope node do
    throw (IO.userError "completed native term registration is missing")
  let (_, header) ← UnionFind.headerWith tx.base.db.objects.store tx.get scope
  unless (← UnionFind.getRow tx.base.db.objects.store header.members node).isSome do
    throw (IO.userError "completed native term forest member is missing")
  pure true

def mark (tx : Transaction) (scope : ObjectRef) (node : Node) : IO Transaction := do
  let ref ← tx.base.db.objects.store.put (.record
    (toJson ("eggshell.native-terms.complete.v1", tx.base.head.identity, scope, node)).compress
    [node.reference])
  tx.tableSet (completedTable scope) (CongruenceIndex.nodeKey node) (some ref)

structure Resolution where
  cell : ObjectRef
  binding : UnionFind.Binding
  roots : CongruenceWorker.Roots
  deriving Repr, DecidableEq, ToJson, FromJson

structure Job where
  source : String
  scope : ObjectRef
  request : Node
  todo : Option ObjectRef
  resolution : Option Resolution := none
  deriving Repr, DecidableEq, ToJson, FromJson

def Job.matches (job : Job) (source : String) (scope : ObjectRef) (request : Node) : Bool :=
  decide (job.source = source ∧ job.scope = scope ∧ job.request = request)

def Job.dependencies (job : Job) : List ObjectRef :=
  job.scope :: job.request.reference :: job.todo.toList

def Job.encode (job : Job) : Object :=
  .record (toJson ("eggshell.native-terms.job.v1", job)).compress job.dependencies

def Job.decode (object : Object) : Except String Job := do
  let .record metadata dependencies := object | throw "invalid native term checkpoint"
  let (format, job) : String × Job ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.native-terms.job.v1" && job.scope.valid &&
      job.request.reference.valid && dependencies == job.dependencies do
    throw "invalid native term checkpoint dependencies"
  pure job

def save (tx : Transaction) (job : Job) : IO Transaction := do
  let ref ← tx.base.db.objects.store.put job.encode
  tx.tableSet (progressTable job.scope) (CongruenceIndex.nodeKey job.request) (some ref)

def clear (tx : Transaction) (scope : ObjectRef) (request : Node) : IO Transaction := do
  tx.tableSet (progressTable scope) (CongruenceIndex.nodeKey request) none

def load (tx : Transaction) (scope : ObjectRef) (request : Node) : IO Job := do
  let store := tx.base.db.objects.store
  match ← tx.tableGet (progressTable scope) (CongruenceIndex.nodeKey request) with
  | none => pure ⟨tx.base.head.identity, scope, request,
      ← prepend store [.visit request] none, none⟩
  | some ref =>
    let job ← IO.ofExcept (Job.decode (← store.get ref))
    unless job.matches tx.base.head.identity scope request do
      throw (IO.userError "native term checkpoint source, scope or request changed")
    pure job

inductive Event where
  | pending | restarted | registered (node : Node) | ready
  deriving Repr, DecidableEq

/-- One resumable transition. Completed descendants never need to be
enumerated again. New registrations are notified to the congruence worker
in the same transaction as the receipt and continuation. Forest changes
restart only a suspended root lookup, not the completed source traversal. -/
def tick (tx : Transaction) (scope : ObjectRef) (request : Node) : IO (Transaction × Event) := do
  if ← known tx scope request then return (← clear tx scope request, .ready)
  let store := tx.base.db.objects.store
  let job ← load tx scope request
  let some todo := job.todo | throw (IO.userError "native term traversal ended without root registration")
  let cell ← IO.ofExcept (Cell.decode (← store.get todo))
  let node := cell.command.node
  if ← known tx scope node then
    return (← save tx {job with todo := cell.tail, resolution := none}, .pending)
  match cell.command with
  | .visit _ =>
    unless job.resolution.isNone do throw (IO.userError "native term root lookup has no finish command")
    let form ← CongruenceIndex.frame store node
    for child in form.dependencies do
      unless child.reference.height < node.reference.height do
        throw (IO.userError "native term dependency does not decrease")
    let tx ← UnionFind.admit tx scope node
    let todo ← prepend store (expand node form.dependencies) cell.tail
    pure (← save tx {job with todo}, .pending)
  | .finish _ =>
    let form ← CongruenceIndex.frame store node
    for child in form.dependencies do
      unless ← known tx scope child do
        throw (IO.userError "native term child registration is incomplete")
    let binding : UnionFind.Binding := ⟨tx.base.head.identity, scope, ← tx.get (UnionFind.scopeKey scope)⟩
    let resolution : Resolution := job.resolution.getD ⟨todo, binding, .start none⟩
    unless resolution.cell == todo && resolution.binding.source == tx.base.head.identity &&
        resolution.binding.scope == scope do
      throw (IO.userError "native term root lookup binding changed")
    unless resolution.binding == binding do
      return (← save tx {job with resolution := none}, .restarted)
    let roots ← CongruenceWorker.resolve tx scope form.dependencies resolution.roots
    if roots.completed.length < form.dependencies.length then
      return (← save tx {job with resolution := some {resolution with roots}}, .pending)
    let tx ← CongruenceIndex.register tx scope node roots.completed
    let tx ← mark tx scope node
    let tx ← save tx {job with todo := cell.tail, resolution := none}
    pure (tx, .registered node)

structure Slice (budget : Nat) where
  ready : Bool
  ticks : Nat
  registered : Nat
  bounded : ticks ≤ budget
  registrations : registered ≤ ticks
  deriving Repr

/-- Budget and deadline are scheduling limits, never capacity limits or a
semantic negative result. Each completed transition is committed before the
next deadline check. IO latency itself is not bounded by this scheduler. -/
def advance (db : Database) (scope : ObjectRef) (request : Node)
    (budget : Nat := 64) (milliseconds : Nat := 25) : IO (Slice budget) := do
  let deadline := (← IO.monoMsNow) + milliseconds
  let mut page : Slice budget := ⟨false, 0, 0, by omega, by omega⟩
  for _ in [:min budget 256] do
    if (← IO.monoMsNow) ≥ deadline then break
    if room : page.ticks < budget then
      let (tx, event) ← tick (Transaction.begin (← db.snapshot)) scope request
      let _ ← tx.commit
      let increment := match event with | .registered _ => 1 | _ => 0
      have small : increment ≤ 1 := by cases event <;> simp [increment]
      page := ⟨event == .ready, page.ticks + 1, page.registered + increment, by omega,
        by have := page.registrations; omega⟩
      if page.ready then break
  pure page

theorem page_bounded (page : Slice budget) : page.registered ≤ page.ticks ∧ page.ticks ≤ budget :=
  ⟨page.registrations, page.bounded⟩

theorem job_matches_exact (job : Job) (source : String) (scope : ObjectRef) (request : Node) :
    job.matches source scope request = true ↔
      job.source = source ∧ job.scope = scope ∧ job.request = request := by
  simp [Job.matches]

theorem job_fanout (job : Job) : job.dependencies.length ≤ 3 := by
  cases todo : job.todo <;> simp [Job.dependencies, todo]

theorem expansion_bounded (node : Node) (form : CongruenceIndex.Frame) :
    (expand node form.dependencies).length ≤ 3 := by
  have := form.dependencies_bounded
  simp only [expand, List.length_append, List.length_map, List.length_cons, List.length_nil]
  omega

end Eggshell.DB.NativeTerms

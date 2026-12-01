module
public import Eggshell.DB.Tables
public import Eggshell.DB.RadixDiffModel
@[expose] public section
namespace Eggshell.DB.RadixDiff
open Lean Storage

structure View where
  root : ObjectRef
  offset : Nat := 0
  deriving BEq, DecidableEq, ToJson, FromJson

structure Pair where
  before : Option View
  after : Option View
  deriving BEq, DecidableEq, ToJson, FromJson

def Pair.same (pair : Pair) : Bool := decide (pair.before = pair.after)

structure Cell where
  pair : Pair
  tail : Option ObjectRef

def Cell.encode (cell : Cell) : Object :=
  .record (toJson ("eggshell.radix-diff.cell.v1", cell.pair)).compress cell.tail.toList

def Cell.decode : Object → Except String Cell
  | .record metadata tail => do
    let (format, pair) : String × Pair ← Json.parse metadata >>= fromJson?
    unless format == "eggshell.radix-diff.cell.v1" do throw "invalid radix difference cell"
    match tail with
    | [] => pure ⟨pair, none⟩
    | [ref] => pure ⟨pair, some ref⟩
    | _ => throw "invalid radix difference tail"
  | _ => throw "invalid radix difference record"

def push (scratch : ObjectStore) (pair : Pair) (tail : Option ObjectRef) : IO (Option ObjectRef) :=
  if pair.same then pure tail else some <$> scratch.put (Cell.encode ⟨pair, tail⟩)

structure Change where
  before : Option ObjectRef
  after : Option ObjectRef
  deriving BEq, DecidableEq, ToJson, FromJson

def change (before after : Option ObjectRef) : Option Change :=
  if before = after then none else some ⟨before, after⟩

structure Step where
  changed : Option Change
  next : List Pair
  bounded : next.length ≤ 2

structure Branch where
  value : Option ObjectRef
  zero : Option View
  one : Option View

def branchStep (before after : Branch) : Step :=
  ⟨change before.value after.value,
    [⟨before.zero, after.zero⟩, ⟨before.one, after.one⟩], by simp⟩

def prefixStep (pair : Pair) : Step := ⟨none, [pair], by simp⟩

def disjointStep (pair : Pair) : Step :=
  ⟨none, [⟨pair.before, none⟩, ⟨none, pair.after⟩], by simp⟩

def load (source : ObjectStore) (view : View) : IO Page := do
  let page ← loadPage source view.root (fun _ => pure ())
  unless view.offset ≤ page.stem.count do throw (IO.userError "radix difference offset exceeds stem")
  for child in page.zero.toList ++ page.one.toList do
    unless child.height < view.root.height do throw (IO.userError "radix difference child height does not decrease")
  pure page

def prefixBits (source : ObjectStore) (view : View) (page : Page) (count : Nat) : IO Radix.Key := do
  unless view.offset + count ≤ page.stem.count && count ≤ 64 do
    throw (IO.userError "invalid radix difference prefix window")
  readStemRange source page.stem view.offset count

def split (source : ObjectStore) (view : View) (page : Page) : IO Branch := do
  if view.offset == page.stem.count then
    return ⟨page.value, page.zero.map (⟨·, 0⟩), page.one.map (⟨·, 0⟩)⟩
  let [bit] ← prefixBits source view page 1 | throw (IO.userError "invalid radix difference stem bit")
  let next := some {view with offset := view.offset + 1}
  pure ⟨none, if bit then none else next, if bit then next else none⟩

/-- Equal immutable subtrees require no source read. Changed compressed
prefixes are compared in at most 64-bit windows. A one-sided subtree needs
only its metadata; its stems and payload bodies are never opened. -/
def inspect (source : ObjectStore) (pair : Pair) : IO Step := do
  if pair.same then return ⟨none, [], by simp⟩
  match pair.before, pair.after with
  | none, none => pure ⟨none, [], by simp⟩
  | some before, none =>
    let page ← load source before
    pure (branchStep ⟨page.value, page.zero.map (⟨·, 0⟩), page.one.map (⟨·, 0⟩)⟩ ⟨none, none, none⟩)
  | none, some after =>
    let page ← load source after
    pure (branchStep ⟨none, none, none⟩ ⟨page.value, page.zero.map (⟨·, 0⟩), page.one.map (⟨·, 0⟩)⟩)
  | some before, some after =>
    let left ← load source before
    let right ← load source after
    let count := min 64 (min (left.stem.count - before.offset) (right.stem.count - after.offset))
    if count > 0 then
      let a ← prefixBits source before left count
      let b ← prefixBits source after right count
      if a == b then
        return prefixStep ⟨some {before with offset := before.offset + count},
          some {after with offset := after.offset + count}⟩
      else
        return disjointStep pair
    let a ← split source before left
    let b ← split source after right
    pure (branchStep a b)

structure Cursor where
  source : String
  before : Option ObjectRef
  after : Option ObjectRef
  todo : Option ObjectRef
  deriving ToJson, FromJson

def start (scratch : ObjectStore) (source : String) (before after : Option ObjectRef) : IO Cursor := do
  pure ⟨source, before, after, ← push scratch ⟨before.map (⟨·, 0⟩), after.map (⟨·, 0⟩)⟩ none⟩

def Cursor.complete (cursor : Cursor) : Bool := cursor.todo.isNone

def Cursor.encode (cursor : Cursor) : Object :=
  .record (toJson ("eggshell.radix-diff.cursor.v1", cursor)).compress cursor.todo.toList

def Cursor.decode : Object → Except String Cursor
  | .record metadata retained => do
    let (format, cursor) : String × Cursor ← Json.parse metadata >>= fromJson?
    unless format == "eggshell.radix-diff.cursor.v1" && retained == cursor.todo.toList do
      throw "invalid radix difference cursor"
    pure cursor
  | _ => throw "invalid radix difference cursor record"

structure Slice (budget : Nat) where
  changes : List Change
  cursor : Cursor
  visits : Nat
  bounded : visits ≤ budget
  output_bound : changes.length ≤ visits

def advanceSteps (source scratch : ObjectStore) : (budget : Nat) → Cursor → IO (Slice budget)
  | 0, cursor => pure ⟨[], cursor, 0, by omega, by simp⟩
  | budget + 1, cursor => do
    let some ref := cursor.todo | return ⟨[], cursor, 0, by omega, by simp⟩
    let cell ← IO.ofExcept (Cell.decode (← scratch.get ref))
    let step ← inspect source cell.pair
    let mut next := cell.tail
    for pair in step.next.reverse do next ← push scratch pair next
    let page ← advanceSteps source scratch budget {cursor with todo := next}
    pure ⟨step.changed.toList ++ page.changes, page.cursor, page.visits + 1,
      by have := page.bounded; omega,
      by
        have := page.output_bound
        cases step.changed <;> simp_all <;> omega⟩

def advance (source scratch : ObjectStore) (identity : String) (before after : Option ObjectRef)
    (cursor : Cursor) (budget : Nat) : IO (Slice budget) := do
  unless cursor.source == identity && cursor.before == before && cursor.after == after do
    throw (IO.userError "radix difference source/roots changed")
  advanceSteps source scratch budget cursor

def advanceIn (source : ObjectStore) (scratch : Packed.Session) (identity : String)
    (before after : Option ObjectRef) (cursor : Cursor) (budget : Nat) : IO (Slice budget) :=
  if budget == 0 then advance source scratch.store identity before after cursor budget
  else scratch.stage fun session => advance source session.store identity before after cursor budget

theorem step_fanout (step : Step) : step.next.length ≤ 2 := step.bounded
theorem slice_visits (slice : Slice budget) : slice.visits ≤ budget := slice.bounded
theorem slice_output (slice : Slice budget) : slice.changes.length ≤ budget :=
  Nat.le_trans slice.output_bound slice.bounded

/-- Accepting only additions is equivalent to preserving the old value at
this aligned key, including the unchanged-value shortcut. -/
theorem change_preserves (before after : Option ObjectRef) :
    (change before after).all (fun entry => entry.before.isNone) = true ↔
      RadixDiffModel.ValueExtends before after := by
  by_cases same : before = after
  · subst after; simp [change, RadixDiffModel.ValueExtends]
  · cases before <;> cases after <;> simp_all [change, RadixDiffModel.ValueExtends, eq_comm]

theorem change_added (before after : Option ObjectRef) (value : ObjectRef) :
    change before after = some ⟨none, some value⟩ ↔ before = none ∧ after = some value := by
  by_cases same : before = after
  · subst after; cases before <;> simp [change]
  · simp [change, same]

def task (meaning : Option View → RadixDiffModel.Map ObjectRef) (pair : Pair) :
    RadixDiffModel.Task ObjectRef := ⟨meaning pair.before, meaning pair.after⟩

/-- An IO decoder binds views to immutable maps. This contract describes the
actual emitted change and successor pairs, including negative/new matches. -/
def Step.exact (meaning : Option View → RadixDiffModel.Map ObjectRef) (pair : Pair) (step : Step) : Prop :=
  RadixDiffModel.Invariant (meaning pair.before) (meaning pair.after)
    (step.changed.all (fun entry => entry.before.isNone) = true)
    (fun value => step.changed = some ⟨none, some value⟩) (step.next.map (task meaning))

theorem branchStep_exact (meaning : Option View → RadixDiffModel.Map ObjectRef)
    (pair : Pair) (before after : Branch)
    (left : meaning pair.before = RadixDiffModel.branch before.value (meaning before.zero) (meaning before.one))
    (right : meaning pair.after = RadixDiffModel.branch after.value (meaning after.zero) (meaning after.one)) :
    (branchStep before after).exact meaning pair := by
  constructor
  · rw [left, right, RadixDiffModel.branch_extends]
    simp [branchStep, task, RadixDiffModel.AllExtend, change_preserves]
  · intro value
    rw [left, right, RadixDiffModel.branch_added]
    simp [branchStep, task, RadixDiffModel.AnyAdded, change_added, or_and_right, exists_or]

theorem prefixStep_exact (meaning : Option View → RadixDiffModel.Map ObjectRef)
    (pair next : Pair) (stem : Radix.Key)
    (left : meaning pair.before = Radix.along stem (meaning next.before))
    (right : meaning pair.after = Radix.along stem (meaning next.after)) :
    (prefixStep next).exact meaning pair := by
  constructor
  · rw [left, right, RadixDiffModel.prefix_extends]
    simp [prefixStep, task, RadixDiffModel.AllExtend]
  · intro value
    rw [left, right, RadixDiffModel.prefix_added]
    simp [prefixStep, task, RadixDiffModel.AnyAdded]

theorem disjointStep_exact (meaning : Option View → RadixDiffModel.Map ObjectRef)
    (pair : Pair) (empty : meaning none = fun _ => none)
    (apart : RadixDiffModel.Disjoint (meaning pair.before) (meaning pair.after)) :
    (disjointStep pair).exact meaning pair := by
  constructor
  · rw [RadixDiffModel.disjoint_extends _ _ apart]
    simp [disjointStep, task, RadixDiffModel.AllExtend, empty, RadixDiffModel.Extends]
  · intro value
    rw [RadixDiffModel.disjoint_added _ _ apart]
    simp [disjointStep, task, RadixDiffModel.AnyAdded, empty, RadixDiffModel.Added,
      or_and_right, exists_or]

theorem equalStep_exact (meaning : Option View → RadixDiffModel.Map ObjectRef)
    (pair : Pair) (same : pair.same = true) :
    (Step.mk none [] (by simp)).exact meaning pair := by
  have same : pair.before = pair.after := by simpa [Pair.same] using same
  constructor
  · simp [same, RadixDiffModel.Extends, RadixDiffModel.AllExtend]
  · intro value
    simp [same, RadixDiffModel.Added, RadixDiffModel.AnyAdded]
    intro key absent
    simp [absent]

end Eggshell.DB.RadixDiff

module

public import Eggshell.DB.RunCursor

@[expose] public section
namespace Eggshell.DB.RunMerge
open SortedRun Std

/-- Both inputs contain local versions of the same key space. Concurrent
writers' facts need writer-qualified keys before they reach this layer. -/
def mergeRows (newer older : List (Row α)) : List (Row α) :=
  match newer, older with
  | [], rows | rows, [] => rows
  | n :: ns, o :: os =>
    match compare n.1 o.1 with
    | .lt => n :: mergeRows ns (o :: os)
    | .eq => n :: mergeRows ns os
    | .gt => o :: mergeRows (n :: ns) os
termination_by newer.length + older.length

theorem merge_length (newer older : List (Row α)) :
    (mergeRows newer older).length ≤ newer.length + older.length := by
  induction newer generalizing older with
  | nil => simp [mergeRows]
  | cons n ns ih =>
    induction older with
    | nil => simp [mergeRows]
    | cons o os io =>
      rw [mergeRows]
      split
      · have := ih (o :: os); simp only [List.length_cons] at *; omega
      · have := ih os; simp only [List.length_cons] at *; omega
      · simp only [List.length_cons] at *; omega

private theorem lookup_cons (row : Row α) (rest : List (Row α)) (key : Radix.Key) :
    lookup (row :: rest) key = if row.1 == key then some row.2 else lookup rest key := by
  by_cases hit : row.1 == key <;> simp [lookup, hit]

private theorem absent_before (rows : List (Row α)) (key : Radix.Key)
    (before : ∀ row ∈ rows, compare key row.1 = .lt) : lookup rows key = none := by
  unfold lookup
  have absent : rows.find? (fun row => row.1 == key) = none := by
    apply List.find?_eq_none.mpr
    intro row member hit
    have same : row.1 = key := by simpa using hit
    have impossible := before row member
    simp [same] at impossible
  rw [absent]; rfl

/-- Exact last-version semantics, including tombstones. Removing a tombstone
without proving all older runs covered would violate this theorem. -/
theorem merge_lookup (newer older : List (Row α))
    (sorted : newer.Pairwise (fun a b => compare a.1 b.1 = .lt)) (key : Radix.Key) :
    lookup (mergeRows newer older) key = (lookup newer key).or (lookup older key) := by
  induction newer generalizing older with
  | nil => simp [mergeRows, lookup]
  | cons n ns ih =>
    obtain ⟨afterHead, sortedTail⟩ := List.pairwise_cons.mp sorted
    induction older with
    | nil => simp [mergeRows, lookup]
    | cons o os io =>
      rw [mergeRows]
      split
      · rw [lookup_cons, ih _ sortedTail]
        simp only [lookup_cons]
        by_cases hit : n.1 == key <;> simp [hit]
      · rename_i same
        have equal : n.1 = o.1 := compare_eq_iff_eq.mp same
        rw [lookup_cons, ih _ sortedTail]
        simp only [lookup_cons, equal]
        by_cases hit : o.1 == key <;> simp [hit]
      · rename_i before
        have less : compare o.1 n.1 = .lt := Std.OrientedCmp.lt_of_gt before
        have absent : lookup (n :: ns) o.1 = none := absent_before _ _ (by
          intro row member
          rcases List.mem_cons.mp member with equal | member
          · subst row; exact less
          · exact Std.TransCmp.lt_of_lt_of_isLE less (by rw [afterHead row member]; decide))
        rw [lookup_cons, io, lookup_cons o]
        by_cases hit : o.1 == key
        · have equal : o.1 = key := by simpa using hit
          rw [equal] at absent
          simp [hit, absent]
        · simp [hit]

/-- Exactly the one-row transition used by the streaming implementation. -/
structure Choice (α : Type) where
  row : Row α
  takeNewer : Bool
  takeOlder : Bool

def choose (newer older : List (Row α)) : Option (Choice α) :=
  match newer, older with
  | [], [] => none
  | n :: _, [] => some ⟨n, true, false⟩
  | [], o :: _ => some ⟨o, false, true⟩
  | n :: _, o :: _ => match compare n.1 o.1 with
    | .lt => some ⟨n, true, false⟩
    | .eq => some ⟨n, true, true⟩
    | .gt => some ⟨o, false, true⟩

theorem choose_exact (newer older : List (Row α)) (choice : Choice α)
    (selected : choose newer older = some choice) :
    mergeRows newer older = choice.row :: mergeRows
      (if choice.takeNewer then newer.drop 1 else newer)
      (if choice.takeOlder then older.drop 1 else older) := by
  cases newer with
  | nil => cases older with
    | nil => simp [choose] at selected
    | cons o os =>
      simp only [choose, Option.some.injEq] at selected
      subst choice
      simp [mergeRows]
  | cons n ns => cases older with
    | nil =>
      simp only [choose, Option.some.injEq] at selected
      subst choice
      cases ns <;> simp [mergeRows]
    | cons o os =>
      cases found : compare n.1 o.1 <;>
        simp only [choose, found, Option.some.injEq] at selected <;>
        subst choice <;> simp [mergeRows, found]

structure State (α ρ : Type) (value : Wire.Codec α) where
  newer : RunCursor.Stream α ρ
  older : RunCursor.Stream α ρ
  output : DeltaBuffer.Buffer α (rowCost value) := DeltaBuffer.empty
  builder : RunDirectory.Builder ρ := {}
  emitted : Nat := 0

def State.begin (value : Wire.Codec α) (newer older : RunDirectory.Ref ρ) : State α ρ value :=
  ⟨RunCursor.Stream.begin newer, RunCursor.Stream.begin older, DeltaBuffer.empty, {}, 0⟩

def State.done (state : State α ρ value) : Bool :=
  state.newer.done && state.older.done && state.output.changes.isEmpty

def State.flush (address : Wire.Codec ρ) (append : ByteArray → IO ρ)
    (state : State α ρ value) : IO (State α ρ value) := do
  if state.output.changes.isEmpty then return state
  let some page := prepare value state.output | throw (IO.userError "merge output exceeded its page budget")
  let builder ← state.builder.push address append page
  pure {state with output := DeltaBuffer.empty, builder}

structure Progress (α ρ : Type) (value : Wire.Codec α) (budget : Nat) where
  state : State α ρ value
  reads : Nat
  bounded : reads ≤ budget

/-- A work step reads at most one physical page OR consumes one row OR
flushes one output page. Directory carry costs logarithmic metadata appends;
no step scans or rewrites an entire input run. -/
def advance [BEq ρ] (value : Wire.Codec α) (address : Wire.Codec ρ)
    (fetch : ρ → IO ByteArray) (append : ByteArray → IO ρ) :
    (budget : Nat) → State α ρ value → IO (Progress α ρ value budget)
  | 0, state => pure ⟨state, 0, Nat.le_refl 0⟩
  | budget + 1, state => do
    if state.done then return ⟨state, 0, by omega⟩
    if !state.newer.ready then
      let newer ← state.newer.advance value address fetch
      let next ← advance value address fetch append budget {state with newer}
      return ⟨next.state, next.reads + 1, by have := next.bounded; omega⟩
    if !state.older.ready then
      let older ← state.older.advance value address fetch
      let next ← advance value address fetch append budget {state with older}
      return ⟨next.state, next.reads + 1, by have := next.bounded; omega⟩
    let some choice := choose state.newer.resident state.older.resident |
      return ⟨← state.flush address append, 0, by omega⟩
    -- Test the next row's exact charge before admitting it to the output.
    let charge := rowCost value choice.row.1 choice.row.2 + 1
    unless tag.length + charge + 1 ≤ 65536 do
      throw (IO.userError "one merge row requires external value/key chunks")
    if tag.length + state.output.charged + charge + 1 > 65536 then
      let next ← advance value address fetch append budget (← state.flush address append)
      return ⟨next.state, next.reads, by have := next.bounded; omega⟩
    let output := state.output.set choice.row.1 choice.row.2
    let newer := if choice.takeNewer then state.newer.consume else state.newer
    let older := if choice.takeOlder then state.older.consume else state.older
    let next ← advance value address fetch append budget {state with newer, older, output, emitted := state.emitted + 1}
    pure ⟨next.state, next.reads, by have := next.bounded; omega⟩

theorem reads_bounded (progress : Progress α ρ value budget) : progress.reads ≤ budget := progress.bounded

/-- A restart record contains no row values. Flush the partial output once
before capturing it, then sync the run before publishing this metadata. This
avoids reserializing the same growing output buffer at every checkpoint. -/
structure Frame (ρ : Type) where
  newer : RunCursor.Cursor ρ
  older : RunCursor.Cursor ρ
  builder : RunDirectory.Builder ρ
  emitted : Nat
  deriving Lean.ToJson, Lean.FromJson

def capture (state : State α ρ value) : Except String (Frame ρ) :=
  if state.output.changes.isEmpty then
    .ok ⟨state.newer.cursor, state.older.cursor, state.builder, state.emitted⟩
  else .error "flush merge output before recording its durable cursor"

theorem capture_flushed (state : State α ρ value) (frame : Frame ρ)
    (accepted : capture state = .ok frame) : state.output.changes.isEmpty = true := by
  unfold capture at accepted
  split at accepted
  · assumption
  · contradiction

def restore (value : Wire.Codec α) (frame : Frame ρ) : Except String (State α ρ value) := do
  unless frame.newer.valid && frame.older.valid && frame.builder.valid do
    throw "invalid merge checkpoint"
  pure ⟨⟨frame.newer, []⟩, ⟨frame.older, []⟩, DeltaBuffer.empty, frame.builder, frame.emitted⟩

/-- The actual restart function preserves both exact input positions, the
already-written output frontier, and the emitted count. It drops only live
leaf caches and the output buffer already required empty by capture. -/
theorem restore_capture (state : State α ρ value) (frame : Frame ρ)
    (accepted : capture state = .ok frame)
    (newer : state.newer.cursor.valid = true) (older : state.older.cursor.valid = true)
    (builder : state.builder.valid = true) :
    restore value frame = .ok { state with
      newer := ⟨state.newer.cursor, []⟩, older := ⟨state.older.cursor, []⟩,
      output := DeltaBuffer.empty } := by
  unfold capture at accepted
  split at accepted
  · cases accepted
    simp [restore, newer, older, builder, pure, Except.pure]
  · contradiction

end Eggshell.DB.RunMerge

module

public import Eggshell.DB.RunDirectory
public import Eggshell.DemandSolver

@[expose] public section
namespace Eggshell.DB.RunCursor

/-- Durable traversal state retains physical descriptors, not decoded pages.
`offset` belongs to the first pending leaf. The owning root fixes the input
snapshot for the entire traversal, including after a process restart. -/
structure Cursor (ρ : Type) where
  root : RunDirectory.Ref ρ
  pending : List (RunDirectory.Ref ρ)
  offset : Nat := 0
  deriving Lean.ToJson, Lean.FromJson, BEq

def begin (root : RunDirectory.Ref ρ) : Cursor ρ := ⟨root, [root], 0⟩

def Cursor.valid (cursor : Cursor ρ) : Bool :=
  cursor.root.valid && cursor.pending.length ≤ cursor.root.depth + 1 &&
    match cursor.pending with
    | [] => cursor.offset == 0
    | ref :: _ => ref.valid && (if ref.depth == 0 then cursor.offset < ref.rows else cursor.offset == 0)

/-- Model the remaining sequence at the durable byte/page boundary. -/
def remaining (resolve : RunDirectory.Ref ρ → List α) (cursor : Cursor ρ) : List α :=
  match cursor.pending with
  | [] => []
  | ref :: rest => (resolve ref).drop cursor.offset ++ rest.flatMap resolve

def descend (cursor : Cursor ρ) (branch : RunDirectory.Branch ρ) : Cursor ρ :=
  {cursor with pending := branch.left :: branch.right :: cursor.pending.drop 1, offset := 0}

theorem descend_exact (resolve : RunDirectory.Ref ρ → List α) (cursor : Cursor ρ)
    (ref : RunDirectory.Ref ρ) (rest : List (RunDirectory.Ref ρ))
    (branch : RunDirectory.Branch ρ) (head : cursor.pending = ref :: rest)
    (offset : cursor.offset = 0)
    (decoded : resolve ref = resolve branch.left ++ resolve branch.right) :
    remaining resolve (descend cursor branch) = remaining resolve cursor := by
  simp [remaining, descend, head, offset, decoded, List.append_assoc]

def consume (cursor : Cursor ρ) : Cursor ρ :=
  match cursor.pending with
  | [] => cursor
  | ref :: rest =>
    if cursor.offset + 1 < ref.rows then {cursor with offset := cursor.offset + 1}
    else {cursor with pending := rest, offset := 0}

theorem consume_exact (resolve : RunDirectory.Ref ρ → List α) (cursor : Cursor ρ)
    (ref : RunDirectory.Ref ρ) (rest : List (RunDirectory.Ref ρ))
    (head : cursor.pending = ref :: rest) (count : (resolve ref).length = ref.rows)
    (within : cursor.offset < ref.rows) :
    remaining resolve (consume cursor) = (remaining resolve cursor).drop 1 := by
  simp only [consume, head]
  split
  · simp only [remaining, head, List.drop_append, List.drop_drop]
    have length : 0 < ((resolve ref).drop cursor.offset).length := by
      simp only [List.length_drop, count]; omega
    simp only [Nat.sub_eq_zero_of_le (by omega : 1 ≤ ((resolve ref).drop cursor.offset).length), List.drop_zero]
  · rename_i last
    have empty : (resolve ref).drop (cursor.offset + 1) = [] :=
      List.drop_eq_nil_iff.mpr (by omega)
    have length : ((resolve ref).drop cursor.offset).length = 1 := by
      simp only [List.length_drop, count]; omega
    simp only [remaining, head, List.drop_append, List.drop_drop, length,
      Nat.sub_self, List.drop_zero, empty, List.nil_append]
    cases rest <;> simp

/-- Live cache holds at most one already size-checked leaf. It is deliberately
absent from the durable cursor: restoring never serializes an old run's rows. -/
structure Stream (α ρ : Type) where
  cursor : Cursor ρ
  resident : List (SortedRun.Row α) := []

def Stream.begin (root : RunDirectory.Ref ρ) : Stream α ρ := ⟨RunCursor.begin root, []⟩

def Stream.done (stream : Stream α ρ) : Bool := stream.cursor.pending.isEmpty

def Stream.ready (stream : Stream α ρ) : Bool := stream.done || !stream.resident.isEmpty

def Stream.consume (stream : Stream α ρ) : Stream α ρ :=
  ⟨RunCursor.consume stream.cursor, stream.resident.drop 1⟩

/-- Exactly one page fetch at most, including internal nodes. Empty cache
means pending until the durable cursor itself is exhausted, never end-of-run. -/
def Stream.advance [BEq ρ] (value : Wire.Codec α) (address : Wire.Codec ρ)
    (fetch : ρ → IO ByteArray) (stream : Stream α ρ) : IO (Stream α ρ) := do
  unless stream.cursor.valid do throw (IO.userError "invalid run traversal checkpoint")
  if stream.ready then return stream
  let ref :: _ := stream.cursor.pending | return stream
  match ← RunDirectory.load value address fetch ref with
  | .leaf rows =>
    let resident := rows.drop stream.cursor.offset
    unless !resident.isEmpty do throw (IO.userError "run cursor exceeds its leaf")
    pure {stream with resident}
  | .branch branch =>
    let next := descend stream.cursor branch
    unless next.valid && branch.left.depth < ref.depth && branch.right.depth < ref.depth do
      throw (IO.userError "run traversal exceeded its height or cursor bound")
    pure ⟨next, []⟩

/-- Expose one immutable ordered run directly to the demand solver.  At most
one checked leaf is resident; a downstream `.done` returns before consuming or
fetching any suffix row. Internal directory nodes remain cursor state rather
than becoming a resident page list. -/
def demandStream [BEq ρ] (value : Wire.Codec α) (address : Wire.Codec ρ)
    (fetch : ρ → IO ByteArray) (root : RunDirectory.Ref ρ) :
    DemandSolver.Stream IO (SortedRun.Row α) where
  fold initial step := do
    let mut source := Stream.begin (α := α) root
    let mut state := initial
    while !source.done do
      if !source.ready then
        source ← source.advance value address fetch
      else
        let some row := source.resident.head? |
          throw (IO.userError "ready run cursor has no resident row")
        match ← step state row with
        | .done final => return final
        | .yield next =>
          state := next
          source := source.consume
    pure state

end Eggshell.DB.RunCursor

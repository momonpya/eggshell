module

public import Eggshell.DB.MemoryIndex
public import Eggshell.LogicalText

@[expose] public section
namespace Eggshell.DB.LineIndex
open Lean Storage MemoryIndex LogicalText

structure Line where
  ordinal : Nat
  start : Nat
  stop : Nat
  deriving ToJson, FromJson, BEq, DecidableEq

def Line.encode (line : Line) : Object :=
  .record (toJson ("eggshell.source.line.v1", line)).compress []

def Line.decode (object : Object) : Except String Line := do
  let .record metadata [] := object | throw "invalid source line object"
  let (format, line) : String × Line ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.source.line.v1" && line.start ≤ line.stop do
    throw "invalid source line coordinates"
  pure line

structure Lane where
  start : Nat := 0
  count : Nat := 0
  deriving ToJson, FromJson, BEq, DecidableEq

structure State where
  offset : Nat := 0
  raw : Lane := {}
  escaped : Lane := {}
  slash : Bool := false
  deriving ToJson, FromJson, BEq, DecidableEq

structure Emitted where
  escaped : Bool
  line : Line
  deriving BEq, DecidableEq

/-- Both separator modes are indexed in one pass. The matcher chooses literal
backslash-n whenever it occurs anywhere, even if real newlines also occur.
Only coordinates and one preceding-backslash bit cross a source-page boundary. -/
def step (state : State) (character : Char) : State × List Emitted :=
  let next := state.offset + character.utf8Size
  let raw := if character = '\n' then
    [⟨false, ⟨state.raw.count, state.raw.start, state.offset⟩⟩] else []
  let escaped := if state.slash && character = 'n' then
    [⟨true, ⟨state.escaped.count, state.escaped.start, state.offset - 1⟩⟩] else []
  (⟨next,
    if raw.isEmpty then state.raw else ⟨next, state.raw.count + 1⟩,
    if escaped.isEmpty then state.escaped else ⟨next, state.escaped.count + 1⟩,
    character == '\\'⟩, raw ++ escaped)

def scan (state : State) : List Char → State × List Emitted
  | [] => (state, [])
  | character :: rest =>
    let first := step state character
    let tail := scan first.1 rest
    (tail.1, first.2 ++ tail.2)

theorem scan_append (state : State) (first rest : List Char) :
    scan state (first ++ rest) =
      let earlier := scan state first
      let suffix := scan earlier.1 rest
      (suffix.1, earlier.2 ++ suffix.2) := by
  induction first generalizing state with
  | nil => simp [scan]
  | cons character first ih => simp [scan, ih, List.append_assoc]

theorem step_offset (state : State) (character : Char) :
    (step state character).1.offset = state.offset + character.utf8Size := rfl

def append (tx : Transaction) (owner : ObjectRef) (field : Field) (event : Emitted) : IO Transaction := do
  unless event.line.start ≤ event.line.stop do throw (IO.userError "line scanner regressed")
  let ref ← tx.base.db.objects.store.put event.line.encode
  OrderedTable.set tx (lineTable owner field event.escaped) event.line.ordinal (some ref)

def observe (tx : Transaction) (owner : ObjectRef) (field : Field) (state : State)
    (character : Char) : IO (Transaction × State) := do
  let (next, emitted) := step state character
  let mut tx := tx
  for event in emitted do tx ← append tx owner field event
  pure (tx, next)

structure Manifest where
  source : ObjectRef
  count : Nat
  escaped : Bool
  deriving ToJson, FromJson

def Manifest.encode (manifest : Manifest) : Object :=
  .record (toJson ("eggshell.source.lines.v1", manifest.count, manifest.escaped)).compress [manifest.source]

def Manifest.decode (object : Object) : Except String Manifest := do
  let .record metadata [source] := object | throw "invalid source line manifest"
  let (format, count, escaped) : String × Nat × Bool ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.source.lines.v1" && count > 0 do throw "incomplete source line manifest"
  pure ⟨source, count, escaped⟩

def finish (tx : Transaction) (owner : ObjectRef) (field : Field)
    (source : ObjectRef) (state : State) : IO Transaction := do
  unless state.offset == source.bytes do throw (IO.userError "source line index is incomplete")
  let tx ← append tx owner field ⟨false, ⟨state.raw.count, state.raw.start, state.offset⟩⟩
  let tx ← append tx owner field ⟨true, ⟨state.escaped.count, state.escaped.start, state.offset⟩⟩
  let escaped := state.escaped.count > 0
  let count := (if escaped then state.escaped.count else state.raw.count) + 1
  let ref ← tx.base.db.objects.store.put (Manifest.encode ⟨source, count, escaped⟩)
  tx.set (lineLayoutKey owner field) (some ref)

/-- A finite binary search. The bound is derived from the row count rather
than a configured line limit. Every successful result certifies its reads. -/
structure Bound (lo width fuel : Nat) where
  position : Nat
  inside : lo ≤ position ∧ position ≤ lo + width
  reads : Nat
  bounded : reads ≤ fuel

def lowerM [Monad m] (before : Nat → m Bool) :
    (fuel lo width : Nat) → width < 2 ^ fuel → m (Bound lo width fuel)
  | 0, lo, width, bound => pure ⟨lo, by simp at bound; omega, 0, by omega⟩
  | fuel + 1, lo, width, bound => do
    if empty : width = 0 then return ⟨lo, by omega, 0, by omega⟩
    else
      let half := width / 2
      have halves : half < 2 ^ fuel ∧ width - half - 1 < 2 ^ fuel := by
        simp only [Nat.pow_succ, Nat.mul_two] at bound
        dsimp [half]
        omega
      if ← before (lo + half) then
        let next ← lowerM before fuel (lo + half + 1) (width - half - 1) halves.2
        return ⟨next.position, by have := next.inside; dsimp [half] at *; omega,
          next.reads + 1, by have := next.bounded; omega⟩
      else
        let next ← lowerM before fuel lo half halves.1
        return ⟨next.position, by have := next.inside; dsimp [half] at *; omega,
          next.reads + 1, by have := next.bounded; omega⟩

/-- With a monotone cut, binary search returns the exact cut, including empty
indexes and cuts at either end. This is the algorithm called by projection. -/
theorem lowerM_exact (before : Nat → Bool) (fuel lo width cut : Nat)
    (bound : width < 2 ^ fuel) (inside : lo ≤ cut ∧ cut ≤ lo + width)
    (ordered : ∀ i, lo ≤ i → i < lo + width → before i = decide (i < cut)) :
    (lowerM (m := Id) before fuel lo width bound).position = cut := by
  induction fuel generalizing lo width with
  | zero =>
    have empty : width = 0 := by simpa using bound
    have same : lo = cut := by omega
    simp only [lowerM]
    exact same
  | succ fuel ih =>
    rw [lowerM]
    split
    · rename_i empty
      change lo = cut
      omega
    · rename_i nonempty
      have mid := ordered (lo + width / 2) (by omega) (by omega)
      simp only [mid]
      dsimp only [Bind.bind, Pure.pure]
      split
      · rename_i h
        have below : lo + width / 2 < cut := of_decide_eq_true h
        dsimp only [Bind.bind, Pure.pure]
        apply ih
        · omega
        · intro i low high
          exact ordered i (by omega) (by omega)
      · rename_i h
        have above : ¬lo + width / 2 < cut := by simpa using h
        dsimp only [Bind.bind, Pure.pure]
        apply ih
        · omega
        · intro i low high
          exact ordered i low (by omega)

structure View where
  manifest : Manifest
  root : Option TableRoot

def openViewWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (owner : ObjectRef) (field : Field) : IO View := do
  let some ref ← getKey (lineLayoutKey owner field) |
    throw (IO.userError "source line index is missing; explicit backfill is required")
  let manifest ← IO.ofExcept (Manifest.decode (← store.get ref))
  let root ← tableRootWith getKey (lineTable owner field manifest.escaped)
  unless root.isSome do throw (IO.userError "source line index has no rows")
  pure ⟨manifest, root⟩

def openView (snapshot : Snapshot) (owner : ObjectRef) (field : Field) : IO View :=
  openViewWith snapshot.db.objects.store snapshot.get owner field

def readLine (store : ObjectStore) (view : View) (ordinal : Nat) : IO Line := do
  unless ordinal < view.manifest.count do throw (IO.userError "source line ordinal exceeds manifest")
  let some ref ← OrderedTable.get store view.root ordinal | throw (IO.userError "source line is missing")
  let line ← IO.ofExcept (Line.decode (← store.get ref))
  unless line.ordinal == ordinal && line.stop ≤ view.manifest.source.bytes do
    throw (IO.userError "source line does not belong to this layout")
  pure line

def cut (store : ObjectStore) (view : View) (before : Line → Bool) : IO (Bound 0 view.manifest.count (view.manifest.count.log2 + 1)) :=
  lowerM (m := IO) (fun ordinal => before <$> readLine store view ordinal)
    (view.manifest.count.log2 + 1) 0 view.manifest.count Nat.lt_log2_self

inductive Projection (budget : Nat) where
  | fits (bytes : ByteArray) (bounded : bytes.size ≤ budget)
  | overBudget

/-- Empty lines also cost one separator after the first line. Consequently
metadata cannot grow with arbitrarily many zero-byte lines in a small output. -/
structure Selection (budget : Nat) where
  lines : Array Line := #[]
  bytes : Nat := 0
  bounded : bytes ≤ budget := by omega
  rowsBounded : lines.size ≤ bytes + 1 := by simp

def Selection.append (selection : Selection budget) (line : Line) : Option (Selection budget) :=
  let next := selection.bytes + (if selection.lines.isEmpty then 0 else 1) + (line.stop - line.start)
  if accepted : next ≤ budget then
    some ⟨selection.lines.push line, next, accepted, by
      have old := selection.rowsBounded
      simp only [Array.size_push]
      by_cases empty : selection.lines.isEmpty = true
      · have size : selection.lines.size = 0 := by rw [Array.isEmpty_iff.mp empty]; rfl
        simp [next, empty]
        omega
      · simp [next, empty]
        omega⟩
  else none

theorem selection_rows_bound (selection : Selection budget) : selection.lines.size ≤ budget + 1 := by
  have := selection.bounded
  have := selection.rowsBounded
  omega

/-- Metadata determines selected complete lines and their total byte size
before any of their content is read. Oversized evidence is explicit, never a
truncated success. Unrelated lines and a giant rejected line are never opened. -/
def project (store : ObjectStore) (view : View) (spans : List ByteSpan) (budget : Nat) : IO (Projection budget) := do
  let ordered := (spans.toArray.mergeSort fun a b => a.start ≤ b.start).toList
  let mut chosen : Selection budget := {}
  let mut last : Option Nat := none
  for span in ordered do
    unless span.start ≤ span.stop && span.stop ≤ view.manifest.source.bytes do
      throw (IO.userError "evidence span exceeds source")
    let first ← cut store view (fun line => line.stop ≤ span.start)
    let ending ← cut store view (fun line => line.start < span.stop)
    for ordinal in [first.position:ending.position] do
      if last.any (ordinal ≤ ·) then continue
      let line ← readLine store view ordinal
      unless span.start < line.stop && line.start < span.stop do
        throw (IO.userError "source line index order is inconsistent")
      let some next := chosen.append line | return .overBudget
      chosen := next
      last := some ordinal
  let mut result := ByteArray.empty
  for line in chosen.lines do
    if line.ordinal != (chosen.lines[0]?.map (·.ordinal)).getD line.ordinal then
      result := result.push 10
    result := result ++ (← readRange store view.manifest.source line.start (line.stop - line.start))
  if bounded : result.size ≤ budget then return .fits result bounded
  throw (IO.userError "source projection exceeded its checked byte size")

end Eggshell.DB.LineIndex

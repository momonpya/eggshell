module

public import Std

@[expose] public section

namespace Eggshell.Storage

/-- A logical byte rope. Its physical implementation stores each node separately. -/
inductive Rope where
  | leaf (bytes : ByteArray)
  | branch (left right : Rope)

namespace Rope

def bytes : Rope → ByteArray
  | .leaf data => data
  | .branch left right => left.bytes ++ right.bytes

def byteSize : Rope → Nat
  | .leaf data => data.size
  | .branch left right => left.byteSize + right.byteSize

theorem bytes_size (tree : Rope) : tree.bytes.size = tree.byteSize := by
  induction tree with
  | leaf data => rfl
  | branch left right hl hr => simp [bytes, byteSize, hl, hr]

/-- Exact range decomposition used by the physical reader to skip disjoint children. -/
def range (tree : Rope) (start stop : Nat) : ByteArray :=
  match tree with
  | .leaf data => data.extract start stop
  | .branch left right =>
      left.range start stop ++ right.range (start - left.byteSize) (stop - left.byteSize)

theorem range_exact (tree : Rope) (start stop : Nat) :
    tree.range start stop = tree.bytes.extract start stop := by
  induction tree generalizing start stop with
  | leaf data => rfl
  | branch left right hl hr =>
      simp only [range, bytes, ByteArray.extract_append, hl, hr, bytes_size]

theorem range_size (tree : Rope) (start stop : Nat) :
    (tree.range start stop).size = min stop tree.byteSize - start := by
  rw [range_exact, ByteArray.size_extract, bytes_size]

theorem range_budget (tree : Rope) (start budget : Nat) :
    (tree.range start (start + budget)).size ≤ budget := by
  rw [range_size]
  omega

end Rope

def splitRange (leftBytes start stop : Nat) : (Nat × Nat) × (Nat × Nat) :=
  ((start, min stop leftBytes), (start - leftBytes, stop - leftBytes))

theorem splitRange_exact (left right : ByteArray) (start stop : Nat) :
    let ranges := splitRange left.size start stop
    left.extract ranges.1.1 ranges.1.2 ++ right.extract ranges.2.1 ranges.2.2 =
      (left ++ right).extract start stop := by
  simp only [splitRange, ByteArray.extract_append]
  congr 1
  apply ByteArray.ext
  simp only [ByteArray.data_extract]
  by_cases bound : stop ≤ left.size
  · rw [Nat.min_eq_left bound]
  · have over : left.data.size < stop := by simpa using (Nat.lt_of_not_ge bound)
    rw [Nat.min_eq_right (by omega), Array.extract_of_size_lt over]
    rfl

structure BoundedBytes (budget : Nat) where
  data : ByteArray
  bound : data.size ≤ budget

def rangeStop (current : BoundedBytes budget) (source : ByteArray) (start stop : Nat) : Nat :=
  min (min stop source.size) (start + budget - current.data.size)

/-- The executed accumulation step returns at most the page budget in logical bytes. -/
def appendRange (current : BoundedBytes budget) (source : ByteArray)
    (start stop : Nat) : BoundedBytes budget :=
  let endAt := rangeStop current source start stop
  ⟨current.data ++ source.extract start endAt, by
    simp only [ByteArray.size_append, ByteArray.size_extract]
    have bound := current.bound
    dsimp [endAt, rangeStop]
    omega⟩

theorem appendRange_exact (current : BoundedBytes budget) (source : ByteArray) (start stop : Nat) :
    (appendRange current source start stop).data =
      current.data ++ source.extract start (rangeStop current source start stop) := rfl

theorem appendRange_bound (current : BoundedBytes budget) (source : ByteArray) (start stop : Nat) :
    (appendRange current source start stop).data.size ≤ budget :=
  (appendRange current source start stop).bound

theorem appendWhole_exact (current : BoundedBytes budget) (source : ByteArray)
    (fits : source.size ≤ budget - current.data.size) :
    (appendRange current source 0 source.size).data = current.data ++ source := by
  simp [appendRange, rangeStop, Nat.min_eq_left fits]

/-- Binary carry slots, low rank first. Only O(log(chunks)) roots are retained. -/
abbrev Frontier := List (Option Rope)

def frontierBytes : Frontier → ByteArray
  | [] => ByteArray.empty
  | none :: tail => frontierBytes tail
  | some tree :: tail => frontierBytes tail ++ tree.bytes

def carry (tree : Rope) : Frontier → Frontier
  | [] => [some tree]
  | none :: tail => some tree :: tail
  | some previous :: tail => none :: carry (.branch previous tree) tail

theorem carry_exact (tree : Rope) (frontier : Frontier) :
    frontierBytes (carry tree frontier) = frontierBytes frontier ++ tree.bytes := by
  induction frontier generalizing tree with
  | nil => simp [carry, frontierBytes]
  | cons slot tail ih =>
      cases slot with
      | none => simp [carry, frontierBytes]
      | some previous =>
          simp only [carry, frontierBytes, ih, Rope.bytes]
          exact ByteArray.append_assoc.symm

def appendChunk (frontier : Frontier) (chunk : ByteArray) : Frontier :=
  carry (.leaf chunk) frontier

theorem appendChunk_exact (frontier : Frontier) (chunk : ByteArray) :
    frontierBytes (appendChunk frontier chunk) = frontierBytes frontier ++ chunk :=
  carry_exact (.leaf chunk) frontier

/-- Current bytes may be incomplete; completeness is explicit, not inferred from absence. -/
inductive Availability (α : Type) where
  | missing
  | verified (value : α)
  deriving Repr

def requireVerified : Availability α → Except String α
  | .missing => .error "required evidence has not been acquired"
  | .verified value => .ok value

theorem missing_is_not_verified :
    requireVerified (Availability.missing : Availability α) =
      .error "required evidence has not been acquired" := rfl

theorem verified_has_value {state : Availability α} {value : α}
    (accepted : requireVerified state = .ok value) : state = .verified value := by
  cases state with
  | missing => simp [requireVerified] at accepted
  | verified observed => simpa [requireVerified] using accepted

end Eggshell.Storage

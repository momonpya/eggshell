module

public import Eggshell.Freshness

@[expose] public section
namespace Eggshell.DB.StructuralHash
open Storage Freshness

/-- Hashes nominate byte streams; they never establish byte equality.
The block boundary depends on the logical byte position, not source chunks. -/
structure State where
  digest : Fingerprint := initial
  buffer : ByteArray := ByteArray.empty
  bounded : buffer.size < pageBytes := by decide

def start : State := {}

def consume (state : State) (byte : UInt8) : State :=
  let buffer := state.buffer.push byte
  if filled : buffer.size = pageBytes then
    ⟨advance state.digest buffer, ByteArray.empty, by decide⟩
  else ⟨state.digest, buffer, by
    have bound := state.bounded
    simp only [buffer, ByteArray.size_push] at filled ⊢
    omega⟩

def feed (state : State) (bytes : List UInt8) : State := bytes.foldl consume state

def finish (state : State) : Fingerprint :=
  if state.buffer.isEmpty then state.digest else advance state.digest state.buffer

def reference (bytes : List UInt8) : Fingerprint := finish (feed start bytes)

/-- Query-side hashing uses the existing array, without allocating a list
cell for every byte of a retained Work. Physical source pages remain bounded. -/
def referenceArray (bytes : ByteArray) : Fingerprint :=
  finish (bytes.data.foldl consume start)

theorem referenceArray_exact (bytes : ByteArray) :
    referenceArray bytes = reference bytes.data.toList := by
  simp [referenceArray, reference, feed, Array.foldl_toList]

def State.acquired (state : State) : Nat := state.digest.bytes + state.buffer.size

theorem consume_acquired (state : State) (byte : UInt8) :
    (consume state byte).acquired = state.acquired + 1 := by
  by_cases filled : state.buffer.size + 1 = pageBytes <;>
    simp [consume, State.acquired, advance_bytes, ByteArray.size_push, filled, Nat.add_assoc]

theorem feed_append (state : State) (left right : List UInt8) :
    feed state (left ++ right) = feed (feed state left) right := by
  simp [feed, List.foldl_append]

theorem feed_acquired (state : State) (bytes : List UInt8) :
    (feed state bytes).acquired = state.acquired + bytes.length := by
  induction bytes generalizing state with
  | nil => simp [feed]
  | cons byte rest ih =>
    change (feed (consume state byte) rest).acquired = state.acquired + (byte :: rest).length
    rw [ih, consume_acquired]
    simp [Nat.add_assoc, Nat.add_comm]

theorem finish_bytes (state : State) : (finish state).bytes = state.acquired := by
  unfold finish
  split
  · rename_i empty
    have size : state.buffer.size = 0 := by simpa [ByteArray.isEmpty] using empty
    simp [State.acquired, size]
  · simp [State.acquired, advance_bytes]

/-- The stream invariant retains no already-read prefix. Replacing a
pending branch by its children leaves it unchanged; consuming a leaf
preserves it by the fold law. An empty pending suffix yields the reference
digest for the whole stream, independently of physical chunk boundaries. -/
def Valid (whole : List UInt8) (state : State) (remaining : List UInt8) : Prop :=
  feed state remaining = feed start whole

theorem start_valid (bytes : List UInt8) : Valid bytes start bytes := rfl

theorem consume_prefix (whole consumed remaining : List UInt8) (state : State)
    (valid : Valid whole state (consumed ++ remaining)) :
    Valid whole (feed state consumed) remaining := by
  simpa only [Valid, feed_append] using valid

theorem complete_exact (whole : List UInt8) (state : State) (valid : Valid whole state []) :
    finish state = reference whole := by
  have same : state = feed start whole := by simpa [Valid, feed] using valid
  rw [same]
  rfl

theorem pending_buffer_bound (state : State) : state.buffer.size < 4096 := state.bounded

end Eggshell.DB.StructuralHash

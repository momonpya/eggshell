module
public import Eggshell.Retrieval.Vector.ProjectionCursor

@[expose] public section
namespace Eggshell.ProjectionCache
open DB

def maxRows : Nat := 16384

structure Cached where
  scope : String
  head : PageMap.Head
  row : ProjectionCursor.Row
  payload : ProjectionCursor.Raw row

def used (entries : Array Cached) : Nat := (entries.toList.map (·.payload.bytes.size)).sum

/-- The hash table retains coordinates, not another copy of the payloads.
All retained vector bytes occur in this one bounded array. -/
structure State (capacity : Nat) where
  entries : Array Cached
  index : Std.HashMap String Nat
  bytes : Nat
  exact : bytes = used entries
  bounded : bytes ≤ capacity
  slotsBounded : entries.size ≤ maxRows

theorem State.actual_bytes_bounded (state : State capacity) : used state.entries ≤ capacity := by
  rw [← state.exact]
  exact state.bounded

def State.empty (capacity : Nat) : State capacity := ⟨#[],{},0,rfl,Nat.zero_le _,by decide⟩

def State.tryPush (state : State capacity) (entry : Cached) : State capacity :=
  let key := entry.scope++entry.row.key
  if fits : state.bytes+entry.payload.bytes.size ≤ capacity ∧ state.entries.size+1 ≤ maxRows then
    ⟨state.entries.push entry,state.index.insert key state.entries.size,
      state.bytes+entry.payload.bytes.size,by simp [used,state.exact],fits.1,by simpa using fits.2⟩
  else state

/-- Amortize reindexing by retaining the newest half. Both the byte and
row bounds hold after every individual insertion, even for skewed row sizes. -/
def State.insert (state : State capacity) (entry : Cached) : State capacity := Id.run do
  if entry.payload.bytes.size > capacity then return state
  if state.bytes+entry.payload.bytes.size ≤ capacity && state.entries.size < maxRows then
    return state.tryPush entry
  let mut retained := State.empty capacity
  let available := (capacity - entry.payload.bytes.size)/2
  let mut keep := #[]
  for i in [:state.entries.size/2] do
    let some row := state.entries[state.entries.size-1-i]? | break
    if retained.bytes + row.payload.bytes.size > available then break
    retained := retained.tryPush row
    keep := keep.push row
  return (keep.reverse.foldl State.tryPush (State.empty capacity)).tryPush entry

structure Cache where
  capacity : Nat
  state : IO.Ref (State capacity)
  guard : Std.Mutex Unit

/-- One allowance is shared by every database served by this numerical daemon. -/
def Cache.make (capacity : Nat := 64*1024*1024) : IO Cache :=
  return ⟨capacity,← IO.mkRef (State.empty capacity),← Std.Mutex.new ()⟩

def scope (matrix : VectorMatrix.Ready) : String := Sha256.hex
  (Lean.toJson [matrix.snapshot.directory.toString,matrix.snapshot.head.identity]).compress.toUTF8

/-- Callers bracket a complete frame with committed-prefix checks. A miss reads
and authenticates each original chunk; hits retain those exact checked bytes.
Source admission and freshness remain outside this advisory cache. -/
def lookup (matrix : VectorMatrix.Ready) (cache : Cache) (scope key : String) : IO (Option Cached × Bool) := do
  unless Receipt.validId scope && Receipt.validId key do
    throw (IO.userError "invalid projection cache identity")
  let state ← cache.guard.atomically cache.state.get
  if let some position := state.index[scope++key]? then
    let some entry := state.entries[position]? | throw (IO.userError "projection cache coordinate is absent")
    unless entry.scope == scope && entry.row.key == key do
      throw (IO.userError "projection cache coordinate differs")
    if entry.head == matrix.snapshot.head then return (some entry,true)
    let some current ← matrix.snapshot.get ("row:"++key) | return (none,false)
    if current == (VectorMatrix.rowCodec.encode entry.row.value).toByteArray then
      return (some entry,true)
  let some encoded ← matrix.snapshot.get ("row:"++key) | return (none,false)
  let row ← ProjectionCursor.checked key encoded
  let payload ← ProjectionCursor.readPayload matrix row
  let entry := ⟨scope,matrix.snapshot.head,row,payload⟩
  cache.guard.atomically do
    cache.state.modify fun latest =>
      let prior := latest.index[scope++key]?.bind fun i => latest.entries[i]?
      if prior.any (·.head == matrix.snapshot.head) then latest else latest.insert entry
  return (some entry,false)

def read? (matrix : VectorMatrix.Ready) (cache : Cache) (scope key : String) : IO (Option Cached) :=
  (·.1) <$> lookup matrix cache scope key

def read (matrix : VectorMatrix.Ready) (cache : Cache) (scope key : String) : IO Cached := do
  let some entry ← read? matrix cache scope key | throw (IO.userError "requested projection is absent")
  return entry

end Eggshell.ProjectionCache

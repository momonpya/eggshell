module

public import Eggshell.Storage.Objects

@[expose] public section
namespace Eggshell.Storage.ByteWriter

/-- One bounded output block, plus the binary carry frontier. Fragmentation
does not affect physical block boundaries or the resulting content address. -/
structure Writer where
  store : ObjectStore
  buffer : IO.Ref (BoundedBytes store.blockBytes)
  frontier : IO.Ref ObjectFrontier
  closed : IO.Ref Bool

def create (store : ObjectStore) : IO Writer := do
  unless 0 < store.blockBytes && store.blockBytes ≤ 8388608 do
    throw (IO.userError "invalid output block budget")
  pure ⟨store, ← IO.mkRef ⟨ByteArray.empty, by simp⟩, ← IO.mkRef [], ← IO.mkRef false⟩

def Writer.flush (writer : Writer) : IO Unit := do
  let block ← writer.buffer.get
  unless block.data.isEmpty do
    let leaf ← writer.store.put (.data block.data)
    writer.frontier.set (← writer.store.carry leaf (← writer.frontier.get))
    writer.buffer.set ⟨ByteArray.empty, by simp⟩

/-- Exact consumed prefix in the executed buffer transition. -/
theorem consume_exact (buffer : BoundedBytes budget) (input : ByteArray) (offset : Nat) :
    (appendRange buffer input offset input.size).data =
      buffer.data ++ input.extract offset
        (min input.size (offset + budget - buffer.data.size)) := by
  simp [appendRange, rangeStop]

theorem consume_progress (buffer : BoundedBytes budget) (input : ByteArray) (offset : Nat)
    (room : buffer.data.size < budget) (remaining : offset < input.size) :
    offset < rangeStop buffer input offset input.size := by
  simp only [rangeStop, Nat.min_self]
  omega

def Writer.write (writer : Writer) (input : ByteArray) : IO Unit := do
  if ← writer.closed.get then throw (IO.userError "output writer already finalized")
  let mut offset := 0
  while offset < input.size do
    let buffer ← writer.buffer.get
    let stop := rangeStop buffer input offset input.size
    unless offset < stop do throw (IO.userError "output writer made no progress")
    let next := appendRange buffer input offset input.size
    writer.buffer.set next
    offset := stop
    if next.data.size == writer.store.blockBytes then writer.flush

def Writer.text (writer : Writer) (text : String) : IO Unit := writer.write text.toUTF8

def Writer.copyRange (writer : Writer) (sourceStore : ObjectStore) (source : ObjectRef)
    (start count : Nat) : IO Unit := do
  unless start + count ≤ source.bytes do throw (IO.userError "output source range exceeds object")
  let mut cursor := rangeCursor source start count
  while !cursor.todo.isEmpty do
    let page ← sourceStore.readPage cursor 4096
    writer.write page.data
    cursor := page.next

def Writer.finish (writer : Writer) : IO ObjectRef := do
  if ← writer.closed.get then throw (IO.userError "output writer already finalized")
  writer.flush
  writer.closed.set true
  writer.store.finish (← writer.frontier.get)

end Eggshell.Storage.ByteWriter

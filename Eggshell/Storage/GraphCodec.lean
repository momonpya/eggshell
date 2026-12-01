module
public import Eggshell.Storage.ValueFrames
@[expose] public section

namespace Eggshell.Storage.GraphCodec


def writeBytes (store : ObjectStore) (bytes : ByteArray) : IO ObjectRef :=
  store.putBytes bytes

/-- This is the explicit full-value boundary. Metadata/range readers do not call it. -/
def readBytes (store : ObjectStore) (ref : ObjectRef) : IO ByteArray := do
  let mut output := ByteArray.empty
  let mut cursor := rangeCursor ref 0 ref.bytes
  repeat
    let page ← store.readPage cursor
    output := output ++ page.data
    if page.complete then break
    cursor := page.next
  pure output

abbrev Memo := IO.Ref (Std.HashMap Value ObjectRef)

mutual

def writeValue (store : ObjectStore) (memo : Memo) (value : Value) : IO ObjectRef := do
  if let some ref := (← memo.get)[value]? then return ref
  let ref ← match value with
    | .atom bytes => store.put (ValueFrame.atom (← writeBytes store bytes)).encode
    | .apply operator refs => store.put (ValueFrame.apply operator (← writeRefs store memo refs)).encode
  memo.modify (·.insert value ref)
  pure ref

def writeRefs (store : ObjectStore) (memo : Memo) : Refs → IO ObjectRef
  | .nil => store.put RefFrame.nil.encode
  | .semantic value rest => do
    let value ← writeValue store memo value
    let rest ← writeRefs store memo rest
    store.put (RefFrame.cons .semantic value rest).encode
  | .exact value rest => do
    let value ← writeValue store memo value
    let rest ← writeRefs store memo rest
    store.put (RefFrame.cons .exact value rest).encode

end

abbrev ReadMemo := IO.Ref (Std.HashMap String Value)

mutual

def readValue (store : ObjectStore) (memo : ReadMemo) : Nat → ObjectRef → IO Value
  | 0, _ => throw (IO.userError "invalid graph dependency depth")
  | fuel + 1, ref => do
    -- Even a memo hit checks the supplied reference against the stored object.
    let object ← store.get ref
    if let some value := (← memo.get)[ref.id]? then return value
    let frame ← IO.ofExcept (ValueFrame.decode object)
    let value ← match frame with
      | .atom bytes => pure (.atom (← readBytes store bytes))
      | .apply operator refs => pure (.apply operator (← readRefs store memo fuel refs))
    memo.modify (·.insert ref.id value)
    pure value

def readRefs (store : ObjectStore) (memo : ReadMemo) : Nat → ObjectRef → IO Refs
  | 0, _ => throw (IO.userError "invalid reference dependency depth")
  | fuel + 1, ref => do
    match ← IO.ofExcept (RefFrame.decode (← store.get ref)) with
    | .nil => pure .nil
    | .cons .semantic value rest =>
      pure (.semantic (← readValue store memo fuel value) (← readRefs store memo fuel rest))
    | .cons .exact value rest =>
      pure (.exact (← readValue store memo fuel value) (← readRefs store memo fuel rest))

end

end Eggshell.Storage.GraphCodec

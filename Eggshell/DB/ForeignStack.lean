module
public import Eggshell.DB.Tables
public import Eggshell.Storage.Sequence
@[expose] public section
namespace Eggshell.DB.ForeignStack
open Lean Storage

/-- The walked node is foreign metadata. Only the tail belongs to scratch.
The caller retains/reacquires the source tree before opening a continuation. -/
structure Cell where
  node : ObjectRef
  tail : Option ObjectRef

def Cell.encode (cell : Cell) : Object :=
  .record (toJson ("eggshell.foreign-stack.v1", cell.node)).compress cell.tail.toList

def Cell.decode : Object → Except String Cell
  | .record metadata dependencies => do
    let (format, node) : String × ObjectRef ← Json.parse metadata >>= fromJson?
    unless format == "eggshell.foreign-stack.v1" && node.valid do
      throw "invalid foreign traversal cell"
    match dependencies with
    | [] => pure ⟨node, none⟩
    | [tail] => pure ⟨node, some tail⟩
    | _ => throw "invalid foreign traversal tail"
  | _ => throw "invalid foreign traversal record"

def push (scratch : ObjectStore) (node : ObjectRef) (tail : Option ObjectRef) : IO (Option ObjectRef) :=
  some <$> scratch.put (Cell.encode ⟨node, tail⟩)

def pop (scratch : ObjectStore) : Option ObjectRef → IO (Option Cell)
  | none => pure none
  | some ref => do some <$> IO.ofExcept (Cell.decode (← scratch.get ref))

structure Frame where
  item : Option ObjectRef
  children : List ObjectRef
  bounded : children.length ≤ 2

def Frame.meaning (contents : ObjectRef → List ObjectRef) (frame : Frame) : List ObjectRef :=
  frame.item.toList ++ frame.children.flatMap contents

def radix (object : Object) : Except String Frame := do
  let page ← Page.decode object
  pure ⟨page.value, page.zero.toList ++ page.one.toList, by
    cases page.zero <;> cases page.one <;> simp⟩

def sequence (object : Object) : Except String Frame := do
  match ← Sequence.instruction object with
  | .empty => pure ⟨none, [], by simp⟩
  | .item item => pure ⟨some item, [], by simp⟩
  | .one next => pure ⟨none, [next], by simp⟩
  | .two first second => pure ⟨none, [first, second], by simp⟩

/-- One transition opens one source frame. Pending nodes remain on disk;
neither an arbitrary-depth source tree nor a long premise list is resident. -/
def step (source scratch : ObjectStore) (decode : Object → Except String Frame)
    (todo : Option ObjectRef) : IO (Option ObjectRef × Option ObjectRef) := do
  let some cell ← pop scratch todo | return (none, none)
  let frame ← IO.ofExcept (decode (← source.get cell.node))
  let mut next := cell.tail
  for node in frame.children.reverse do
    unless node.height < cell.node.height do
      throw (IO.userError "foreign traversal does not decrease in height")
    next ← push scratch node next
  pure (frame.item, next)

/-- The disk-stack transition has exactly the same ordered suffix as the
decoded source frame. This is independent of the source tree's depth. -/
theorem step_order (contents : ObjectRef → List ObjectRef) (frame : Frame)
    (node : ObjectRef) (rest : List ObjectRef)
    (decoded : contents node = frame.meaning contents) :
    frame.item.toList ++ (frame.children ++ rest).flatMap contents =
      (node :: rest).flatMap contents := by
  simp [decoded, Frame.meaning, List.append_assoc]

theorem pending_fanout (frame : Frame) : frame.children.length ≤ 2 := frame.bounded

end Eggshell.DB.ForeignStack

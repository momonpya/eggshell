module

public import Eggshell.DB.NativeFrame

@[expose] public section
namespace Eggshell.DB.NativeWrite
open Storage GraphCodec StoredMeaning

/-- The exact, authority-tagged reference chain used by the native codec.
Only references are resident; a relation never needs its Atom bodies. -/
def references : List (Authority × ObjectRef) → ObjectRef
  | [] => RefFrame.nil.encode.reference
  | (authority, value) :: tail =>
    (RefFrame.cons authority value (references tail)).encode.reference

def cells : List (Authority × ObjectRef) → List Object
  | [] => [RefFrame.nil.encode]
  | (authority, value) :: tail =>
    cells tail ++ [(RefFrame.cons authority value (references tail)).encode]

def relation (operator : Operator) (refs : List (Authority × ObjectRef)) : Object :=
  (ValueFrame.apply operator (references refs)).encode

def prepend (tail : ObjectRef) (entry : Authority × ObjectRef) : ObjectRef :=
  (RefFrame.cons entry.1 entry.2 tail).encode.reference

theorem reverse_fold_references (refs : List (Authority × ObjectRef)) :
    refs.reverse.foldl prepend RefFrame.nil.encode.reference = references refs := by
  induction refs with
  | nil => rfl
  | cons head tail ih =>
    simp only [List.reverse_cons, List.foldl_append, List.foldl_cons, List.foldl_nil, ih]
    rfl

/-- Iteration avoids a call-stack frame per child of a long parent All.
The reverse fold has exactly the native codec's forward reference order. -/
def writeReferences (store : ObjectStore) (refs : List (Authority × ObjectRef)) : IO ObjectRef := do
  let mut tail ← store.put RefFrame.nil.encode
  for (authority, value) in refs.reverse do
    tail ← store.put (RefFrame.cons authority value tail).encode
  pure tail

def writeRelation (store : ObjectStore) (operator : Operator)
    (refs : List (Authority × ObjectRef)) : IO ObjectRef := do
  let arguments ← writeReferences store refs
  store.put (ValueFrame.apply operator arguments).encode

/-- Publication means that the actual native frames are present in the
immutable image; it makes no claim about the injectivity of their digest. -/
def Published (image : Image) (objects : List Object) : Prop :=
  ∀ object ∈ objects, At image object.reference object

inductive ReferencesAt (image : Image) : List (Authority × ObjectRef) → List Ref → Prop where
  | nil : ReferencesAt image [] []
  | cons (authority : Authority) (reference : ObjectRef) (native : Value)
      (refs : List (Authority × ObjectRef)) (values : List Ref)
      (head : ValueAt image reference native) (tail : ReferencesAt image refs values) :
      ReferencesAt image ((authority, reference) :: refs) ((authority, native) :: values)

/-- Building a reference chain from page-sized records produces exactly the
native reference list, including the order of Semantic and Exact positions. -/
theorem references_meaning (image : Image) (refs : List (Authority × ObjectRef))
    (values : List Ref) (inputs : ReferencesAt image refs values)
    (stored : Published image (cells refs)) :
    RefsAt image (references refs) (Refs.ofList values) := by
  induction inputs with
  | nil => exact .nil (stored _ (by simp [cells]))
  | cons authority reference native refs values meaning rest ih =>
    have tail := ih (fun object member => stored object (by simp [cells, member]))
    have present := stored (RefFrame.cons authority reference (references refs)).encode (by simp [cells])
    have result := RefsAt.cons present meaning tail
    cases authority <;> exact result

theorem relation_meaning (image : Image) (operator : Operator)
    (refs : List (Authority × ObjectRef)) (values : List Ref)
    (inputs : ReferencesAt image refs values)
    (stored : Published image (cells refs ++ [relation operator refs])) :
    ValueAt image (relation operator refs).reference (.applyList operator values) := by
  apply ValueAt.apply (stored _ (by simp [relation]))
  apply references_meaning image refs values inputs
  intro object member
  exact stored object (by simp [member])

theorem reference_cell_fanout (refs : List (Authority × ObjectRef))
    (object : Object) (member : object ∈ cells refs) :
    ∃ tag dependencies, object = .record tag dependencies ∧ dependencies.length ≤ 2 := by
  induction refs with
  | nil =>
    simp only [cells, List.mem_singleton] at member
    subst object
    exact ⟨_, _, rfl, by decide⟩
  | cons head tail ih =>
    rcases head with ⟨authority, ref⟩
    simp only [cells, List.mem_append, List.mem_singleton] at member
    rcases member with earlier | rfl
    · exact ih earlier
    · cases authority <;> exact ⟨_, _, rfl, by simp⟩

end Eggshell.DB.NativeWrite

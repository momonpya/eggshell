module

public import Eggshell.Storage.ValueFrames

@[expose] public section
namespace Eggshell.DB.StoredMeaning
open Storage GraphCodec

/-- An immutable object image is single-valued at each stored identifier.
No injectivity assumption about a finite digest is made: a second different
object at the same identifier cannot be admitted to this image. -/
abbrev Image := String → Option Object

def At (image : Image) (ref : ObjectRef) (object : Object) : Prop :=
  image ref.id = some object

theorem at_unique {image : Image} {ref : ObjectRef} {left right : Object}
    (a : At image ref left) (b : At image ref right) : left = right :=
  Option.some.inj (a.symm.trans b)

inductive Bytes (image : Image) : ObjectRef → ByteArray → Prop where
  | data (stored : At image ref (.data bytes)) : Bytes image ref bytes
  | branch (stored : At image ref (.branch left right))
      (a : Bytes image left first) (b : Bytes image right second) :
      Bytes image ref (first ++ second)

theorem Bytes.unique {image : Image} {ref : ObjectRef} {left right : ByteArray}
    (a : Bytes image ref left) (b : Bytes image ref right) : left = right := by
  induction a generalizing right with
  | data stored =>
    cases b with
    | data other => exact Object.data.inj (at_unique stored other)
    | branch other _ _ => cases at_unique stored other
  | branch stored _ _ firstIH secondIH =>
    cases b with
    | data other => cases at_unique stored other
    | branch other first second =>
      have equal := Object.branch.inj (at_unique stored other)
      rcases equal with ⟨rfl, rfl⟩
      rw [firstIH first, secondIH second]

mutual

inductive ValueAt (image : Image) : ObjectRef → Value → Prop where
  | atom (stored : At image ref (ValueFrame.atom payload).encode)
      (body : Bytes image payload bytes) : ValueAt image ref (.atom bytes)
  | apply (stored : At image ref (ValueFrame.apply operator arguments).encode)
      (args : RefsAt image arguments refs) : ValueAt image ref (.apply operator refs)

inductive RefsAt (image : Image) : ObjectRef → Refs → Prop where
  | nil (stored : At image ref RefFrame.nil.encode) : RefsAt image ref .nil
  | cons (stored : At image ref (RefFrame.cons authority value tail).encode)
      (head : ValueAt image value body) (rest : RefsAt image tail refs) :
      RefsAt image ref (match authority with
        | .semantic => .semantic body refs
        | .exact => .exact body refs)

end

theorem value_frame_unique {image : Image} {ref : ObjectRef} {left right : ValueFrame}
    (a : At image ref left.encode) (b : At image ref right.encode) : left = right := by
  have equal := congrArg ValueFrame.decode (at_unique a b)
  simpa only [value_frame_roundtrip, Except.ok.injEq] using equal

theorem refs_frame_unique {image : Image} {ref : ObjectRef} {left right : RefFrame}
    (a : At image ref left.encode) (b : At image ref right.encode) : left = right := by
  have equal := congrArg RefFrame.decode (at_unique a b)
  simpa only [reference_frame_preserves_authority_and_order, Except.ok.injEq] using equal

def ValueUnique (image : Image) (ref : ObjectRef) (left : Value) : Prop :=
  ∀ right, ValueAt image ref right → left = right

def RefsUnique (image : Image) (ref : ObjectRef) (left : Refs) : Prop :=
  ∀ right, RefsAt image ref right → left = right

theorem atom_unique {image : Image} {ref payload : ObjectRef} {bytes : ByteArray}
    (stored : At image ref (ValueFrame.atom payload).encode) (body : Bytes image payload bytes) :
    ValueUnique image ref (.atom bytes) := by
  intro right b
  cases b with
  | atom other otherBody =>
    have equal := ValueFrame.atom.inj (value_frame_unique stored other)
    subst equal
    exact congrArg Value.atom (body.unique otherBody)
  | apply other _ => cases value_frame_unique stored other

theorem apply_unique {image : Image} {ref arguments : ObjectRef} {operator : Operator} {refs : Refs}
    (stored : At image ref (ValueFrame.apply operator arguments).encode)
    (_args : RefsAt image arguments refs) (unique : RefsUnique image arguments refs) :
    ValueUnique image ref (.apply operator refs) := by
  intro right b
  cases b with
  | atom other _ => cases value_frame_unique stored other
  | apply other otherArgs =>
    have equal := ValueFrame.apply.inj (value_frame_unique stored other)
    rcases equal with ⟨rfl, rfl⟩
    exact congrArg (Value.apply _) (unique _ otherArgs)

theorem nil_unique {image : Image} {ref : ObjectRef} (stored : At image ref RefFrame.nil.encode) :
    RefsUnique image ref .nil := by
  intro right b
  cases b with
  | nil => rfl
  | cons other _ _ => cases refs_frame_unique stored other

theorem cons_unique {image : Image} {ref value tail : ObjectRef} {authority : Authority}
    {body : Value} {refs : Refs}
    (stored : At image ref (RefFrame.cons authority value tail).encode)
    (_head : ValueAt image value body) (_rest : RefsAt image tail refs)
    (headUnique : ValueUnique image value body) (tailUnique : RefsUnique image tail refs) :
    RefsUnique image ref (match authority with
      | .semantic => .semantic body refs | .exact => .exact body refs) := by
  intro right b
  cases b with
  | nil other => cases refs_frame_unique stored other
  | cons other otherHead otherRest =>
    have equal := RefFrame.cons.inj (refs_frame_unique stored other)
    rcases equal with ⟨rfl, rfl, rfl⟩
    have heads := headUnique _ otherHead
    have tails := tailUnique _ otherRest
    subst heads
    subst tails
    rfl

/-- Comparing a stored reference cannot merge different native Values in one
immutable image. No injectivity of the finite digest function is assumed. -/
theorem ValueAt.unique {image : Image} {ref : ObjectRef} {left right : Value}
    (a : ValueAt image ref left) (b : ValueAt image ref right) : left = right :=
  ValueAt.rec
    (motive_1 := fun ref left _ => ValueUnique image ref left)
    (motive_2 := fun ref left _ => RefsUnique image ref left)
    atom_unique apply_unique nil_unique cons_unique a right b

theorem RefsAt.unique {image : Image} {ref : ObjectRef} {left right : Refs}
    (a : RefsAt image ref left) (b : RefsAt image ref right) : left = right :=
  RefsAt.rec
    (motive_1 := fun ref left _ => ValueUnique image ref left)
    (motive_2 := fun ref left _ => RefsUnique image ref left)
    atom_unique apply_unique nil_unique cons_unique a right b

theorem reference_preserves_exact {image : Image} {ref : ObjectRef} {left right : Value}
    (a : ValueAt image ref left) (b : ValueAt image ref right) :
    Value.SameExactFootprint left right := by
  rw [a.unique b]
  exact Value.sameExactFootprint_refl right

end Eggshell.DB.StoredMeaning

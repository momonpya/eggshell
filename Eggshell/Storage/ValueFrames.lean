module

public import Eggshell.Value
public import Eggshell.Storage.Objects

@[expose] public section
namespace Eggshell.Storage.GraphCodec

def operatorTag : Operator → String
  | .all => "value.all"
  | .outcome => "value.outcome"
  | .occurrence => "value.occurrence"
  | .inquiry => "value.inquiry"
  | .receipt => "value.receipt"

def parseOperator : String → Except String Operator
  | "value.all" => .ok .all
  | "value.outcome" => .ok .outcome
  | "value.occurrence" => .ok .occurrence
  | "value.inquiry" => .ok .inquiry
  | "value.receipt" => .ok .receipt
  | _ => .error "invalid operator record"

theorem operator_roundtrip (operator : Operator) : parseOperator (operatorTag operator) = .ok operator := by
  cases operator <;> rfl

theorem parse_operator_sound (tag : String) (operator : Operator)
    (parsed : parseOperator tag = .ok operator) : operatorTag operator = tag := by
  unfold parseOperator at parsed
  split at parsed <;> cases parsed <;> rfl

inductive ValueFrame where
  | atom (bytes : ObjectRef)
  | apply (operator : Operator) (refs : ObjectRef)
  deriving DecidableEq

def ValueFrame.encode : ValueFrame → Object
  | .atom bytes => .record "value.atom" [bytes]
  | .apply operator refs => .record (operatorTag operator) [refs]

def ValueFrame.decode : Object → Except String ValueFrame
  | .record "value.atom" [bytes] => .ok (.atom bytes)
  | .record tag [refs] => (parseOperator tag).map (fun operator => .apply operator refs)
  | _ => .error "invalid Value record"

theorem value_frame_roundtrip (frame : ValueFrame) : ValueFrame.decode frame.encode = .ok frame := by
  cases frame with
  | atom bytes => rfl
  | apply operator refs => cases operator <;> rfl

theorem value_frame_decode_sound (object : Object) (frame : ValueFrame)
    (decoded : ValueFrame.decode object = .ok frame) : frame.encode = object := by
  unfold ValueFrame.decode at decoded
  split at decoded
  · cases decoded; rfl
  · rename_i tag refs notAtom
    cases parsed : parseOperator tag with
    | error error => simp [parsed, Except.map] at decoded
    | ok operator =>
      simp only [parsed, Except.map, Except.ok.injEq] at decoded
      subst frame
      simp only [ValueFrame.encode, parse_operator_sound tag operator parsed]
  · cases decoded

inductive RefFrame where
  | nil
  | cons (authority : Authority) (value rest : ObjectRef)
  deriving DecidableEq

def RefFrame.encode : RefFrame → Object
  | .nil => .record "refs.nil" []
  | .cons .semantic value rest => .record "refs.semantic" [value, rest]
  | .cons .exact value rest => .record "refs.exact" [value, rest]

def RefFrame.decode : Object → Except String RefFrame
  | .record "refs.nil" [] => .ok .nil
  | .record "refs.semantic" [value, rest] => .ok (.cons .semantic value rest)
  | .record "refs.exact" [value, rest] => .ok (.cons .exact value rest)
  | _ => .error "invalid authority-tagged reference record"

theorem reference_frame_preserves_authority_and_order (frame : RefFrame) :
    RefFrame.decode frame.encode = .ok frame := by
  cases frame with
  | nil => rfl
  | cons authority value rest => cases authority <;> rfl

theorem reference_frame_decode_sound (object : Object) (frame : RefFrame)
    (decoded : RefFrame.decode object = .ok frame) : frame.encode = object := by
  unfold RefFrame.decode at decoded
  split at decoded <;> cases decoded <;> rfl

end Eggshell.Storage.GraphCodec

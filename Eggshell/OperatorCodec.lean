module

public import Eggshell.Value

@[expose] public section

namespace Eggshell.Operator

/-- Stable physical spelling for the closed semantic operator vocabulary. -/
def name : Operator → String
  | .all => "all"
  | .outcome => "outcome"
  | .occurrence => "occurrence"
  | .inquiry => "inquiry"
  | .receipt => "receipt"

/-- Decode only spellings emitted by `name`; unknown data is never guessed. -/
def ofName : String → Except String Operator
  | "all" => pure .all
  | "outcome" => pure .outcome
  | "occurrence" => pure .occurrence
  | "inquiry" => pure .inquiry
  | "receipt" => pure .receipt
  | value => throw s!"unknown Eggshell operator: {value}"

@[simp] theorem ofName_name (operator : Operator) :
    ofName (name operator) = .ok operator := by
  cases operator <;> rfl

end Eggshell.Operator

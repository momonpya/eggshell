module

public import Eggshell.DB.NativeJson
public import Eggshell.TransportBudget

@[expose] public section
namespace Eggshell.DB.NativeReadable
open Storage GraphCodec

def reference : Value → String
  | .atom bytes => (String.fromUTF8? bytes).getD (ValueJson.encode (.atom bytes))
  | value => ValueJson.encode value

theorem utf8_size_bound (text : String) : text.utf8ByteSize ≤ 4 * text.length := by
  have chars : ∀ chars : List Char, (String.ofList chars).utf8ByteSize ≤ 4 * chars.length := by
    intro chars
    induction chars with
    | nil => simp
    | cons char rest ih =>
      have bound := char.utf8Size_le_four
      simp only [String.ofList_cons, String.utf8ByteSize_append,
        String.utf8ByteSize_singleton, List.length_cons]
      omega
  simpa [String.length_toList] using chars text.toList

theorem decoded_size (bytes : ByteArray) (text : String)
    (decoded : String.fromUTF8? bytes = some text) : bytes.size = text.utf8ByteSize := by
  unfold String.fromUTF8? at decoded
  split at decoded
  · cases decoded
    rfl
  · contradiction

/-- Even an unknown encoding can be excluded by stored byte length: UTF-8
uses at most four bytes per character; structural JSON needs at least one
character per byte. Invalid UTF-8 is not silently treated as text. -/
theorem atom_size_bound (bytes : ByteArray) :
    bytes.size ≤ 4 * (reference (.atom bytes)).length := by
  cases decoded : String.fromUTF8? bytes with
  | none =>
      have bound := NativeJson.atom_lower bytes
      simp only [reference, decoded, Option.getD_none]
      omega
  | some text =>
      have bound := utf8_size_bound text
      have same := decoded_size bytes text decoded
      simp only [reference, decoded, Option.getD_some]
      omega

theorem oversized_atom (bytes : ByteArray) (allowance : Nat)
    (oversized : 4 * allowance < bytes.size) :
    allowance < (reference (.atom bytes)).length := by
  have bound := atom_size_bound bytes
  omega

abbrev Text (allowance : Nat) := TransportBudget.Item String.length allowance

/-- Opens at most four times the output allowance for a textual Atom. Other
Values use the bounded structural renderer. A budget exclusion returns none;
corruption/read/deadline failures remain errors. This creates no Value or AST. -/
def render (store : ObjectStore) (root : ObjectRef) (allowance : Nat) : IO (Option (Text allowance)) := do
  let frame ← IO.ofExcept (ValueFrame.decode (← store.get root))
  if let .atom payload := frame then
    if 4 * allowance < payload.bytes then return none
    let bytes ← DB.readRange store payload 0 payload.bytes
    unless bytes.size == payload.bytes do throw (IO.userError "incomplete native text range")
    if let some text := String.fromUTF8? bytes then
      return TransportBudget.checked String.length allowance text
  match ← NativeJson.render store root allowance with
  | none => pure none
  | some text =>
      let some fitted := TransportBudget.checked String.length allowance text |
        throw (IO.userError "native structural rendering exceeded its allowance")
      pure (some fitted)

end Eggshell.DB.NativeReadable

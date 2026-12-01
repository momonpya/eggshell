module

public import Eggshell.DB.Pages

@[expose] public section
namespace Eggshell.DB

theorem byteBits_length (byte : UInt8) : (byteBits byte).length = 8 := by
  simp [byteBits]

theorem byteBits_testBit (byte : UInt8) (bit : Nat) (small : bit < 8) :
    (byteBits byte)[7 - bit]? = some (byte.toNat.testBit bit) := by
  have index : 7 - bit < 8 := by omega
  have reverse : 7 - (7 - bit) = bit := by omega
  simp only [byteBits, List.getElem?_map, List.getElem?_range, index,
    Option.map_some, reverse, Nat.testBit_eq_decide_div_mod_eq, Option.some.injEq]
  apply Bool.eq_iff_iff.mpr
  simp

theorem byteBits_injective {left right : UInt8} (same : byteBits left = byteBits right) :
    left = right := by
  apply UInt8.toNat_inj.mp
  apply Nat.eq_of_testBit_eq
  intro bit
  if small : bit < 8 then
    have equal := congrArg (fun key => key[7 - bit]?) same
    simpa only [byteBits_testBit _ _ small, Option.some.injEq] using equal
  else
    have leftSmall : left.toNat < 2 ^ bit :=
      Nat.lt_of_lt_of_le left.toNat_lt (Nat.pow_le_pow_right (by decide) (by omega))
    have rightSmall : right.toNat < 2 ^ bit :=
      Nat.lt_of_lt_of_le right.toNat_lt (Nat.pow_le_pow_right (by decide) (by omega))
    rw [Nat.testBit_lt_two_pow leftSmall, Nat.testBit_lt_two_pow rightSmall]

theorem bytesBits_injective {left right : List UInt8}
    (same : left.flatMap byteBits = right.flatMap byteBits) : left = right := by
  induction left generalizing right with
  | nil =>
    cases right with
    | nil => rfl
    | cons first rest =>
      have lengths := congrArg List.length same
      simp only [List.flatMap_nil, List.length_nil, List.flatMap_cons, List.length_append,
        byteBits_length] at lengths
      omega
  | cons first rest ih =>
    cases right with
    | nil =>
      have lengths := congrArg List.length same
      simp only [List.flatMap_nil, List.length_nil, List.flatMap_cons, List.length_append,
        byteBits_length] at lengths
      omega
    | cons next tail =>
      have firstSame := congrArg (List.take 8) same
      have tailSame := congrArg (List.drop 8) same
      simp only [List.flatMap_cons] at firstSame tailSame
      have heads : byteBits first = byteBits next := by
        simpa [List.take_append, byteBits_length] using firstSame
      have tails : rest.flatMap byteBits = tail.flatMap byteBits := by
        simpa [List.drop_append, byteBits_length] using tailSame
      rw [byteBits_injective heads, ih tails]

/-- Exact binary key identity; no digest assumption or textual normalization
can make different paths/URIs become the same radix key. -/
theorem bits_injective {left right : ByteArray} (same : bits left = bits right) : left = right := by
  have equal := bytesBits_injective same
  have arrays : left.data = right.data := by simpa using equal
  cases left
  cases right
  cases arrays
  rfl

theorem stemBits_roundtrip (key : Radix.Key) : stemBits (stemBytes key) = .ok key := by
  have roundtrip : ∀ bit : Bool, ((if bit then (1 : UInt8) else 0) == 1) = bit := by
    intro bit; cases bit <;> rfl
  simp [stemBits, stemBytes, Function.comp_def, roundtrip]
  rfl

end Eggshell.DB

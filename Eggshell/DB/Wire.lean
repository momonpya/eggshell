module

public import Lean.Data.Json

@[expose] public section
namespace Eggshell.DB.Wire

private theorem ok_bind (value : α) (next : α → Except String β) :
    ((Except.ok value : Except String α) >>= next) = next value := rfl
private theorem ok_map (value : α) (next : α → β) :
    next <$> (Except.ok value : Except String α) = .ok (next value) := rfl
attribute [local simp] ok_bind ok_map

/-- A binary codec consumes exactly its own prefix. The certificate is part
of the codec used at runtime, so composition cannot silently lose suffixes. -/
structure Codec (α : Type) where
  encode : α → List UInt8
  decode : List UInt8 → Except String (α × List UInt8)
  roundtrip : ∀ value tail, decode (encode value ++ tail) = .ok (value, tail)

def Codec.product (a : Codec α) (b : Codec β) : Codec (α × β) where
  encode value := a.encode value.1 ++ b.encode value.2
  decode bytes := do
    let (left, rest) ← a.decode bytes
    let (right, rest) ← b.decode rest
    pure ((left, right), rest)
  roundtrip := by
    intro value tail
    simp [List.append_assoc, a.roundtrip, b.roundtrip]

def Codec.iso (codec : Codec β) (encode : α → β) (decode : β → α)
    (inverse : ∀ value, decode (encode value) = value) : Codec α where
  encode value := codec.encode (encode value)
  decode bytes := do
    let (value, rest) ← codec.decode bytes
    pure (decode value, rest)
  roundtrip := by intro value tail; simp [codec.roundtrip, inverse]

def octet : Codec UInt8 where
  encode value := [value]
  decode
    | [] => .error "truncated octet"
    | value :: rest => .ok (value, rest)
  roundtrip := by intros; rfl

def encodeNat (value : Nat) : List UInt8 :=
  if value < 128 then [UInt8.ofNat value]
  else UInt8.ofNat (value % 128 + 128) :: encodeNat (value / 128)
termination_by value

def decodeNatSpec : List UInt8 → Except String (Nat × List UInt8)
  | [] => .error "truncated integer"
  | byte :: rest =>
    if byte.toNat < 128 then .ok (byte.toNat, rest)
    else do
      let (value, rest) ← decodeNatSpec rest
      if value == 0 then throw "noncanonical integer"
      pure (byte.toNat - 128 + 128 * value, rest)

theorem nat_spec_roundtrip (value : Nat) (tail : List UInt8) :
    decodeNatSpec (encodeNat value ++ tail) = .ok (value, tail) := by
  rw [encodeNat]
  split
  · rename_i small
    have exact : (UInt8.ofNat value).toNat = value :=
      UInt8.toNat_ofNat_of_lt' (by change value < 256; omega)
    simp [decodeNatSpec, exact, small]
  · rename_i large
    have digitBound : value % 128 + 128 < 256 := by omega
    have exact : (UInt8.ofNat (value % 128 + 128)).toNat = value % 128 + 128 :=
      UInt8.toNat_ofNat_of_lt' digitBound
    have high : ¬value % 128 + 128 < 128 := by omega
    have positive : value / 128 ≠ 0 := by omega
    simp only [List.cons_append, decodeNatSpec, exact, if_neg high]
    rw [nat_spec_roundtrip (value / 128) tail]
    simp only [ok_bind, beq_iff_eq, positive, ↓reduceIte, pure, Except.pure]
    have division := Nat.mod_add_div value 128
    have total : value % 128 + 128 - 128 + 128 * (value / 128) = value := by omega
    rw [total]
termination_by value

def natStep (value : Nat) (byte : UInt8) : Nat := byte.toNat - 128 + 128 * value

def finishNat (seen : List UInt8) (value : Nat) (rest : List UInt8) : Except String (Nat × List UInt8) :=
  if value == 0 && !seen.isEmpty then .error "noncanonical integer"
  else .ok (seen.foldl natStep value, rest)

/-- Accumulate continuation digits in a tail call and fold them iteratively.
Even a malformed full-size page does not grow the native call stack once per
continuation byte. No fixed-width limit is imposed on valid ordinals. -/
def decodeNatLoop : List UInt8 → List UInt8 → Except String (Nat × List UInt8)
  | [], _ => .error "truncated integer"
  | byte :: rest, seen =>
    if byte.toNat < 128 then finishNat seen byte.toNat rest
    else decodeNatLoop rest (byte :: seen)

theorem nat_loop_exact (bytes seen : List UInt8) :
    decodeNatLoop bytes seen = (decodeNatSpec bytes).bind (fun (value, rest) => finishNat seen value rest) := by
  induction bytes generalizing seen with
  | nil => rfl
  | cons byte rest ih =>
    simp only [decodeNatLoop, decodeNatSpec]
    split
    · rfl
    · rw [ih]
      cases decoded : decodeNatSpec rest with
      | error message => rfl
      | ok pair =>
        rcases pair with ⟨value, tail⟩
        cases value with
        | zero => simp [finishNat, bind, Except.bind, throw, throwThe]; rfl
        | succ value =>
          simp [finishNat, natStep, bind, Except.bind, pure, Except.pure]

def decodeNat (bytes : List UInt8) : Except String (Nat × List UInt8) := decodeNatLoop bytes []

theorem nat_decode_exact (bytes : List UInt8) : decodeNat bytes = decodeNatSpec bytes := by
  rw [decodeNat, nat_loop_exact]
  cases decodeNatSpec bytes with
  | error => rfl
  | ok value => cases value; simp [finishNat, Except.bind]

theorem nat_roundtrip (value : Nat) (tail : List UInt8) :
    decodeNat (encodeNat value ++ tail) = .ok (value, tail) := by
  rw [nat_decode_exact, nat_spec_roundtrip]

def natural : Codec Nat := ⟨encodeNat, decodeNat, nat_roundtrip⟩

/-- Canonical lowercase hexadecimal for the existing UTF-8 metadata envelope.
Only the coordinate payload is armored; references remain explicit graph edges. -/
def hexDigit : Nat → Char
  | 0 => '0' | 1 => '1' | 2 => '2' | 3 => '3'
  | 4 => '4' | 5 => '5' | 6 => '6' | 7 => '7'
  | 8 => '8' | 9 => '9' | 10 => 'a' | 11 => 'b'
  | 12 => 'c' | 13 => 'd' | 14 => 'e' | _ => 'f'

def hexValue : Char → Option Nat
  | '0' => some 0 | '1' => some 1 | '2' => some 2 | '3' => some 3
  | '4' => some 4 | '5' => some 5 | '6' => some 6 | '7' => some 7
  | '8' => some 8 | '9' => some 9 | 'a' => some 10 | 'b' => some 11
  | 'c' => some 12 | 'd' => some 13 | 'e' => some 14 | 'f' => some 15
  | _ => none

theorem hex_digit_exact (value : Nat) (small : value < 16) :
    hexValue (hexDigit value) = some value := by
  have choices : value = 0 ∨ value = 1 ∨ value = 2 ∨ value = 3 ∨
      value = 4 ∨ value = 5 ∨ value = 6 ∨ value = 7 ∨ value = 8 ∨
      value = 9 ∨ value = 10 ∨ value = 11 ∨ value = 12 ∨ value = 13 ∨
      value = 14 ∨ value = 15 := by omega
  rcases choices with h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h <;>
    subst value <;> rfl

def hexChars (bytes : List UInt8) : List Char :=
  bytes.flatMap fun byte => [hexDigit (byte.toNat / 16), hexDigit (byte.toNat % 16)]

def unhex : List Char → List UInt8 → Except String (List UInt8)
  | [], seen => .ok seen.reverse
  | high :: low :: rest, seen => do
      let some high := hexValue high | throw "invalid hexadecimal digit"
      let some low := hexValue low | throw "invalid hexadecimal digit"
      unhex rest (UInt8.ofNat (high * 16 + low) :: seen)
  | _, _ => .error "incomplete hexadecimal byte"

theorem unhex_exact (bytes seen : List UInt8) :
    unhex (hexChars bytes) seen = .ok (seen.reverse ++ bytes) := by
  induction bytes generalizing seen with
  | nil => simp [hexChars, unhex]
  | cons byte rest ih =>
    have high : byte.toNat / 16 < 16 := by have := byte.toNat_lt; omega
    have low : byte.toNat % 16 < 16 := by omega
    have assembled : byte.toNat / 16 * 16 + byte.toNat % 16 = byte.toNat := by omega
    simp only [hexChars, List.flatMap_cons, List.cons_append, List.nil_append, unhex,
      hex_digit_exact _ high, hex_digit_exact _ low]
    simp only [assembled, UInt8.ofNat_toNat]
    rw [show rest.flatMap (fun byte => [hexDigit (byte.toNat / 16), hexDigit (byte.toNat % 16)]) =
      hexChars rest from rfl, ih]
    simp

def hex (bytes : List UInt8) : String := String.ofList (hexChars bytes)
def fromHex (text : String) : Except String (List UInt8) := unhex text.toList []

theorem hex_exact (bytes : List UInt8) : fromHex (hex bytes) = .ok bytes := by
  simp [fromHex, hex, String.toList_ofList, unhex_exact]

/-- Consume only the requested prefix, without scanning the remainder for
every string field. The accumulator grows only when an input byte is removed;
an untrusted count cannot cause a corresponding allocation. -/
def takeBytes : Nat → List UInt8 → List UInt8 → Except String (List UInt8 × List UInt8)
  | 0, rest, seen => .ok (seen.reverse, rest)
  | _ + 1, [], _ => .error "truncated byte string"
  | count + 1, byte :: rest, seen => takeBytes count rest (byte :: seen)

theorem take_bytes_prefix (bytes tail seen : List UInt8) :
    takeBytes bytes.length (bytes ++ tail) seen = .ok (seen.reverse ++ bytes, tail) := by
  induction bytes generalizing seen with
  | nil => simp [takeBytes]
  | cons byte rest ih => simp [takeBytes, ih, List.reverse_cons, List.append_assoc]

theorem take_bytes_bounded (count : Nat) (bytes seen value tail : List UInt8)
    (accepted : takeBytes count bytes seen = .ok (value, tail)) :
    value.length ≤ seen.length + bytes.length := by
  induction count generalizing bytes seen with
  | zero =>
    simp only [takeBytes, Except.ok.injEq, Prod.mk.injEq] at accepted
    rw [← accepted.1, List.length_reverse]
    omega
  | succ count ih =>
    cases bytes with
    | nil => simp [takeBytes] at accepted
    | cons byte rest =>
      have bound := ih rest (byte :: seen) accepted
      simp only [List.length_cons] at bound ⊢
      omega

def blob : Codec (List UInt8) where
  encode bytes := natural.encode bytes.length ++ bytes
  decode bytes := do
    let (count, rest) ← natural.decode bytes
    takeBytes count rest []
  roundtrip := by
    intro value tail
    simp [List.append_assoc, natural.roundtrip, take_bytes_prefix]

theorem bytes_roundtrip (bytes : ByteArray) : bytes.data.toList.toByteArray = bytes := by
  apply ByteArray.ext
  apply Array.toList_inj.mp
  simp

def text : Codec String where
  encode value := blob.encode value.toUTF8.data.toList
  decode bytes := do
    let (encoded, rest) ← blob.decode bytes
    match String.fromUTF8? encoded.toByteArray with
    | some value => pure (value, rest)
    | none => throw "invalid UTF-8 in binary index"
  roundtrip := by
    intro value tail
    simp [blob.roundtrip, bytes_roundtrip, String.fromUTF8?,
      String.toUTF8_eq_toByteArray, value.isValidUTF8, String.fromUTF8, pure, Except.pure]

def optional (codec : Codec α) : Codec (Option α) where
  encode
    | none => [0]
    | some value => 1 :: codec.encode value
  decode
    | 0 :: rest => .ok (none, rest)
    | 1 :: rest => do
      let (value, rest) ← codec.decode rest
      pure (some value, rest)
    | _ => .error "invalid option tag"
  roundtrip := by intro value tail; cases value <;> simp [codec.roundtrip]

def sum (left : Codec α) (right : Codec β) : Codec (Sum α β) where
  encode
    | .inl value => 0 :: left.encode value
    | .inr value => 1 :: right.encode value
  decode
    | 0 :: rest => do
      let (value, rest) ← left.decode rest
      pure (.inl value, rest)
    | 1 :: rest => do
      let (value, rest) ← right.decode rest
      pure (.inr value, rest)
    | _ => .error "invalid variant tag"
  roundtrip := by intro value tail; cases value <;> simp [left.roundtrip, right.roundtrip]

def encodeList (codec : Codec α) : List α → List UInt8
  | [] => [0]
  | head :: rest => 1 :: codec.encode head ++ encodeList codec rest

def decodeListSpec (codec : Codec α) (fuel : Nat) (bytes : List UInt8) : Except String (List α × List UInt8) :=
  match fuel, bytes with
  | _, 0 :: rest => .ok ([], rest)
  | fuel + 1, 1 :: rest => do
    let (value, rest) ← codec.decode rest
    let (values, rest) ← decodeListSpec codec fuel rest
    pure (value :: values, rest)
  | _, _ => .error "invalid or truncated list"

theorem list_spec_roundtrip (codec : Codec α) (value : List α) (tail : List UInt8)
    (enough : value.length ≤ fuel) :
    decodeListSpec codec fuel (encodeList codec value ++ tail) = .ok (value, tail) := by
  induction value generalizing fuel with
  | nil => cases fuel <;> rfl
  | cons head rest ih =>
    cases fuel with
    | zero => simp at enough
    | succ fuel =>
      simp only [encodeList, List.cons_append, List.append_assoc, decodeListSpec, codec.roundtrip,
        ok_bind]
      rw [ih (by simpa using enough)]
      rfl

def decodeListLoop (codec : Codec α) (fuel : Nat) (bytes : List UInt8) (seen : List α) :
    Except String (List α × List UInt8) :=
  match fuel, bytes with
  | _, 0 :: rest => .ok (seen.reverse, rest)
  | fuel + 1, 1 :: rest => do
    let (value, rest) ← codec.decode rest
    decodeListLoop codec fuel rest (value :: seen)
  | _, _ => .error "invalid or truncated list"

theorem list_loop_exact (codec : Codec α) (fuel : Nat) (bytes : List UInt8) (seen : List α) :
    decodeListLoop codec fuel bytes seen =
      (decodeListSpec codec fuel bytes).map (fun (values, rest) => (seen.reverse ++ values, rest)) := by
  induction fuel generalizing bytes seen with
  | zero =>
    cases bytes with
    | nil => rfl
    | cons byte rest =>
      by_cases zero : byte = 0
      · subst byte; simp [decodeListLoop, decodeListSpec, Except.map]
      · simp [decodeListLoop, decodeListSpec, zero, Except.map]
  | succ fuel ih =>
    cases bytes with
    | nil => rfl
    | cons byte rest =>
      by_cases zero : byte = 0
      · subst byte; simp [decodeListLoop, decodeListSpec, Except.map]
      · by_cases one : byte = 1
        · subst byte
          simp only [decodeListLoop, decodeListSpec]
          cases decoded : codec.decode rest with
          | error => rfl
          | ok pair =>
            rcases pair with ⟨value, tail⟩
            simp only [ok_bind]
            rw [ih]
            cases decodeListSpec codec fuel tail with
            | error => rfl
            | ok pair =>
              rcases pair with ⟨values, rest⟩
              simp [Except.map, List.reverse_cons, List.append_assoc, pure, Except.pure]
        · simp [decodeListLoop, decodeListSpec, zero, one, Except.map]

def decodeList (codec : Codec α) (fuel : Nat) (bytes : List UInt8) : Except String (List α × List UInt8) :=
  decodeListLoop codec fuel bytes []

theorem list_roundtrip (codec : Codec α) (value : List α) (tail : List UInt8)
    (enough : value.length ≤ fuel) :
    decodeList codec fuel (encodeList codec value ++ tail) = .ok (value, tail) := by
  rw [decodeList, list_loop_exact, list_spec_roundtrip codec value tail enough]
  rfl

theorem list_bytes (codec : Codec α) (value : List α) : value.length ≤ (encodeList codec value).length := by
  induction value with
  | nil => simp [encodeList]
  | cons head rest ih => simp only [encodeList, List.length_cons, List.length_append]; omega

def list (codec : Codec α) : Codec (List α) where
  encode := encodeList codec
  decode bytes := decodeList codec bytes.length bytes
  roundtrip := by
    intro value tail
    apply list_roundtrip
    have := list_bytes codec value
    simp only [List.length_append]
    omega

def packOctet (a b c d e f g h : Bool) : UInt8 := UInt8.ofNat
  ((if a then 1 else 0) + 2 * (if b then 1 else 0) +
    4 * (if c then 1 else 0) + 8 * (if d then 1 else 0) +
    16 * (if e then 1 else 0) + 32 * (if f then 1 else 0) +
    64 * (if g then 1 else 0) + 128 * (if h then 1 else 0))

def unOctet (byte : UInt8) : List Bool :=
  [byte.toNat % 2 == 1, byte.toNat / 2 % 2 == 1,
    byte.toNat / 4 % 2 == 1, byte.toNat / 8 % 2 == 1,
    byte.toNat / 16 % 2 == 1, byte.toNat / 32 % 2 == 1,
    byte.toNat / 64 % 2 == 1, byte.toNat / 128 % 2 == 1]

theorem octet_exact (a b c d e f g h : Bool) :
    unOctet (packOctet a b c d e f g h) = [a, b, c, d, e, f, g, h] := by
  cases a <;> cases b <;> cases c <;> cases d <;>
    cases e <;> cases f <;> cases g <;> cases h <;> rfl

def packBits : List Bool → List UInt8
  | [] => []
  | [a] => [packOctet a false false false false false false false]
  | [a, b] => [packOctet a b false false false false false false]
  | [a, b, c] => [packOctet a b c false false false false false]
  | [a, b, c, d] => [packOctet a b c d false false false false]
  | [a, b, c, d, e] => [packOctet a b c d e false false false]
  | [a, b, c, d, e, f] => [packOctet a b c d e f false false]
  | [a, b, c, d, e, f, g] => [packOctet a b c d e f g false]
  | a :: b :: c :: d :: e :: f :: g :: h :: rest => packOctet a b c d e f g h :: packBits rest

theorem bits_exact (bits : List Bool) :
    ((packBits bits).flatMap unOctet).take bits.length = bits := by
  fun_induction packBits bits with
  | case1 => rfl
  | case2 | case3 | case4 | case5 | case6 | case7 | case8 => simp [octet_exact]
  | case9 a b c d e f g h rest ih =>
    simpa [packBits, octet_exact] using congrArg (a :: b :: c :: d :: e :: f :: g :: h :: ·) ih

def unpackBits (packed : List UInt8) (count : Nat) : List Bool :=
  (packed.flatMap unOctet).take count

theorem unpack_bounded (packed : List UInt8) (count : Nat) :
    (unpackBits packed count).length ≤ 8 * packed.length := by
  have size : (packed.flatMap unOctet).length = 8 * packed.length := by
    induction packed with
    | nil => rfl
    | cons byte rest ih => simp [unOctet, ih, Nat.mul_add, Nat.add_assoc]
  simp only [unpackBits, List.length_take, size]
  exact Nat.min_le_right _ _

/-- Eight bits per octet keep decoding linear in captured page bytes. An
attacker's integer length cannot allocate a corresponding unbounded list:
take operates on the finite decoded payload, then exact length/padding is
checked. Nonzero unused padding is rejected. -/
def bits : Codec (List Bool) where
  encode value := (natural.product blob).encode (value.length, packBits value)
  decode bytes := do
    let ((count, packed), rest) ← (natural.product blob).decode bytes
    let value := unpackBits packed count
    unless value.length == count && packBits value == packed do
      throw "invalid binary bit length or padding"
    pure (value, rest)
  roundtrip := by
    intro value tail
    simp only [(natural.product blob).roundtrip, ok_bind, unpackBits, bits_exact]
    simp [pure, Except.pure]

end Eggshell.DB.Wire

module

public import Eggshell.DB.Radix

@[expose] public section
namespace Eggshell.DB.OrderedKey
open Radix

/-- A big-endian word. The callers supply a width bounding the ordinal;
the recursive subtraction avoids a machine-integer limit on stored ranks. -/
def word : Nat → Nat → Key
  | 0, _ => []
  | width + 1, value =>
    if value < 2 ^ width then false :: word width value
    else true :: word width (value - 2 ^ width)

def less : Key → Key → Bool
  | [], [] => false
  | [], _ :: _ => true
  | _ :: _, [] => false
  | left :: ls, right :: rs =>
    if left == right then less ls rs else !left && right

theorem word_length (width value : Nat) : (word width value).length = width := by
  induction width generalizing value with
  | zero => rfl
  | succ width ih => simp only [word]; split <;> simp [ih]

theorem less_refl (key : Key) : less key key = false := by
  induction key with
  | nil => rfl
  | cons bit rest ih => simp [less, ih]

theorem word_less (width left right : Nat)
    (leftBound : left < 2 ^ width) (rightBound : right < 2 ^ width) :
    less (word width left) (word width right) = decide (left < right) := by
  induction width generalizing left right with
  | zero => simp_all [word, less]
  | succ width ih =>
    simp only [Nat.pow_succ, Nat.mul_two] at leftBound rightBound
    by_cases lh : left < 2 ^ width
    · by_cases rh : right < 2 ^ width
      · simp [word, lh, rh, less, ih left right lh rh]
      · simp [word, lh, rh, show left < right by omega, less]
    · by_cases rh : right < 2 ^ width
      · simp [word, lh, rh, show ¬left < right by omega, less]
      · have lb : left - 2 ^ width < 2 ^ width := by omega
        have rb : right - 2 ^ width < 2 ^ width := by omega
        have order : (left - 2 ^ width < right - 2 ^ width) ↔ left < right := by omega
        simp [word, lh, rh, less, ih _ _ lb rb, order]

/-- Prefix-free shortlex encoding: a unary bit-width precedes the binary
payload. Its size is logarithmic, without a fixed 32/64-bit ordinal cap. -/
def atWidth (width value : Nat) : Key :=
  List.replicate width true ++ false :: word width value

def encode (ordinal : Nat) : Key :=
  let positive := ordinal + 1
  let width := positive.log2
  atWidth width (positive - 2 ^ width)

theorem prefix_width_less (left right : Nat) (xs ys : Key) (different : left ≠ right) :
    less (List.replicate left true ++ false :: xs)
      (List.replicate right true ++ false :: ys) = decide (left < right) := by
  induction left generalizing right with
  | zero =>
    cases right with
    | zero => contradiction
    | succ right => simp [List.replicate_succ, less]
  | succ left ih =>
    cases right with
    | zero => simp [List.replicate_succ, less]
    | succ right =>
      have ne : left ≠ right := by omega
      simpa [List.replicate_succ, less] using ih right ne

theorem different_width_less (left right a b : Nat) (different : left ≠ right) :
    less (atWidth left a) (atWidth right b) = decide (left < right) :=
  prefix_width_less left right _ _ different

theorem same_width_less (width a b : Nat) :
    less (atWidth width a) (atWidth width b) = less (word width a) (word width b) := by
  have cancel (n : Nat) (xs ys : Key) :
      less (List.replicate n true ++ xs) (List.replicate n true ++ ys) = less xs ys := by
    induction n with
    | zero => rfl
    | succ n hn => simp [List.replicate_succ, less, hn]
  simp [atWidth, cancel, less]

/-- The persistent index's radix traversal orders keys by the original
ordinal, including across changes in bit-width. Hash order is irrelevant. -/
theorem encode_less (left right : Nat) :
    less (encode left) (encode right) = decide (left < right) := by
  have ll := Nat.log2_self_le (n := left + 1) (by omega)
  have lu := Nat.lt_log2_self (n := left + 1)
  have rl := Nat.log2_self_le (n := right + 1) (by omega)
  have ru := Nat.lt_log2_self (n := right + 1)
  by_cases same : (left + 1).log2 = (right + 1).log2
  · simp only [encode, same, same_width_less]
    rw [word_less]
    · rw [same] at ll
      have order : (left + 1 - 2 ^ (right + 1).log2 < right + 1 - 2 ^ (right + 1).log2) ↔
          left < right := by omega
      simp only [order]
    · simp only [same, Nat.pow_succ, Nat.mul_two] at lu
      omega
    · simp only [Nat.pow_succ, Nat.mul_two] at ru
      omega
  · rw [encode, encode, different_width_less _ _ _ _ same]
    have logOrder : (left + 1).log2 < (right + 1).log2 ↔ left < right := by
      constructor
      · intro h
        have bound := (Nat.log2_lt (n := left + 1) (by omega)).mp h
        omega
      · intro h
        by_cases order : (left + 1).log2 < (right + 1).log2
        · exact order
        · have gt : (right + 1).log2 < (left + 1).log2 := by omega
          have bound := (Nat.log2_lt (n := right + 1) (by omega)).mp gt
          omega
    simp [logOrder]

theorem encode_injective (left right : Nat) (equal : encode left = encode right) :
    left = right := by
  have forward := encode_less left right
  have backward := encode_less right left
  rw [equal, less_refl] at forward
  rw [equal, less_refl] at backward
  have notForward : ¬ left < right := of_decide_eq_false forward.symm
  have notBackward : ¬ right < left := of_decide_eq_false backward.symm
  omega

theorem encode_length (ordinal : Nat) :
    (encode ordinal).length = 2 * (ordinal + 1).log2 + 1 := by
  simp [encode, atWidth, word_length, Nat.two_mul, Nat.add_assoc]

end Eggshell.DB.OrderedKey

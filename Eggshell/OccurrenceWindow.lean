module

public import Std

@[expose] public section
namespace Eggshell.OccurrenceWindow

/-- New occurrences are pushed onto `front`; `back` evicts the oldest one.
The cached size makes the hot path independent of the query's quota. -/
structure T (α : Type) (capacity : Nat) where
  front : List α := []
  back : List α := []
  size : Nat := 0
  sized : front.length + back.length = size := by simp
  bounded : size ≤ capacity := by omega

namespace T

def items (window : T α capacity) : List α := window.front ++ window.back.reverse

theorem items_length (window : T α capacity) : window.items.length = window.size := by
  simpa [items] using window.sized

def push (window : T α capacity) (item : α) : T α capacity :=
  if zero : capacity = 0 then {}
  else if room : window.size < capacity then
    { window with
      front := item :: window.front
      size := window.size + 1
      sized := by have := window.sized; simp only [List.length_cons]; omega
      bounded := by omega }
  else
    match backEq : window.back with
    | _ :: rest => {
        front := item :: window.front, back := rest, size := window.size
        sized := by have := window.sized; simp only [backEq, List.length_cons] at *; omega
        bounded := window.bounded }
    | [] =>
      match reversed : window.front.reverse with
      | _ :: rest => {
          front := [item], back := rest, size := window.size
          sized := by
            have := window.sized
            have length := congrArg List.length reversed
            simp only [List.length_reverse, List.length_cons, backEq, List.length_nil] at *
            omega
          bounded := window.bounded }
      | [] => False.elim (by
          have length := congrArg List.length reversed
          have := window.sized
          simp only [List.length_reverse, backEq, List.length_nil] at *
          omega)

theorem push_exact (window : T α capacity) (item : α) :
    (window.push item).items = (item :: window.items).take capacity := by
  unfold push
  split
  · rename_i zero; simp [zero, items]
  · split
    · rename_i room
      rw [List.take_of_length_le (by simp only [List.length_cons, items_length]; omega)]
      rfl
    · rename_i full
      have size : window.size = capacity := by have := window.bounded; omega
      split
      · rename_i oldest rest backEq
        have length : (item :: window.front ++ rest.reverse).length = capacity := by
          have := window.sized
          simp only [backEq, List.length_cons] at this
          simp only [List.length_cons, List.length_append, List.length_reverse]
          omega
        have taken := List.take_left (l₁ := item :: window.front ++ rest.reverse) (l₂ := [oldest])
        simp only [length] at taken
        simpa only [items, backEq, List.reverse_cons, List.cons_append, List.append_assoc] using taken.symm
      · rename_i backEq
        split
        · rename_i oldest rest reversed
          have front : window.front = rest.reverse ++ [oldest] := by
            have := congrArg List.reverse reversed
            simpa only [List.reverse_reverse, List.reverse_cons] using this
          have length : (item :: rest.reverse).length = capacity := by
            have := window.sized
            simp only [backEq, front, List.length_append, List.length_reverse,
              List.length_cons, List.length_nil] at *
            omega
          have taken := List.take_left (l₁ := item :: rest.reverse) (l₂ := [oldest])
          simp only [length] at taken
          simpa only [items, backEq, List.reverse_nil, List.append_nil,
            front, List.cons_append, List.nil_append] using taken.symm
        · contradiction

/-- Count the list nodes touched by queue maintenance: one push plus a front
reversal only when the eviction stack is exhausted. Hashing/tokenization and
the final requested result are separate costs. -/
def work (window : T α capacity) : Nat :=
  if capacity = 0 || window.size < capacity || !window.back.isEmpty then 1
  else 1 + window.front.length

theorem push_amortized (window : T α capacity) (item : α) :
    window.work + (window.push item).front.length ≤ 2 + window.front.length := by
  unfold push
  split
  · rename_i zero; simp [work, zero] <;> omega
  · rename_i nonzero
    split
    · rename_i room; simp [work, nonzero, room] <;> omega
    · rename_i full
      split
      · rename_i oldest rest backEq; simp [work, nonzero, full, backEq] <;> omega
      · rename_i backEq
        split
        · simp [work, nonzero, full, backEq] <;> omega
        · contradiction

/-- An instrumented specification for any sequence of actual queue updates. -/
def feed (window : T α capacity) : List α → T α capacity × Nat
  | [] => (window, 0)
  | item :: rest =>
    let (result, cost) := feed (window.push item) rest
    (result, window.work + cost)

theorem feed_amortized (window : T α capacity) (input : List α) :
    (window.feed input).2 + (window.feed input).1.front.length ≤
      2 * input.length + window.front.length := by
  induction input generalizing window with
  | nil => simp [feed]
  | cons item input ih =>
    have next := ih (window.push item)
    have step := window.push_amortized item
    simp only [feed, List.length_cons] at *
    omega

theorem empty_feed_work (capacity : Nat) (input : List α) :
    (({} : T α capacity).feed input).2 ≤ 2 * input.length := by
  have := ({} : T α capacity).feed_amortized input
  simp only [List.length_nil, Nat.add_zero] at this
  omega

end T
end Eggshell.OccurrenceWindow

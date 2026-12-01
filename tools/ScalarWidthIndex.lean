module

public import Std.Data.HashMap

@[expose] public section
namespace Eggshell.ScalarWidthIndex

abbrev Width := Nat × Nat

/-- A cursor skips a prefix of precisely the same scalar. Positions count
characters in serialized JSON and start after its opening quote. -/
inductive Prefix (whole : List Width) : Nat → List Width → Prop
  | start : Prefix whole 1 whole
  | step : Prefix whole pos ((i,w)::rest) → Prefix whole (pos+w) rest

structure Cursor (whole : List Width) where
  pos : Nat
  rest : List Width
  witness : Prefix whole pos rest

abbrev Pages (whole : List Width) := Std.HashMap Nat (Cursor whole)

def pageSize := 256

def collect (whole : List Width) (rest : List Width) (pos fence : Nat)
    (witness : Prefix whole pos rest) (pages : Pages whole) : Pages whole :=
  match rest with
  | [] => pages
  | (i,w)::tail =>
    let next := pos+w
    if next < fence then
      collect whole tail next fence (.step witness) pages
    else
      let page := next / pageSize
      collect whole tail next ((page+1)*pageSize) (.step witness)
        (pages.insert page ⟨pos,(i,w)::tail,witness⟩)

def build (widths : List Width) : Pages widths :=
  collect widths widths 1 pageSize .start {}

theorem Prefix.skip {read : Nat → List Width → α} {lower : Nat}
    (step : ∀ pos i w rest, pos < lower → read pos ((i,w)::rest) = read (pos+w) rest)
    (witness : Prefix whole pos rest) (before : pos < lower) : read 1 whole = read pos rest := by
  induction witness with
  | start => rfl
  | step prev ih =>
    exact (ih (by omega)).trans (step _ _ _ _ (by omega))

/-- The witness allows a lookup to start at any proven prefix before the
requested interval. The behavior is independent of the table's completeness. -/
@[inline] def lookup (pages : Pages widths) (lower : Nat) (read : Nat → List Width → α) : α :=
  match pages[lower / pageSize]? with
  | some c => if c.pos < lower then read c.pos c.rest else read 1 widths
  | none => read 1 widths

theorem lookup_exact (pages : Pages widths) (lower : Nat) (read : Nat → List Width → α)
    (step : ∀ pos i w rest, pos < lower → read pos ((i,w)::rest) = read (pos+w) rest) :
    lookup pages lower read = read 1 widths := by
  cases found : pages[lower / pageSize]? with
  | none => simp [lookup, found]
  | some c =>
    by_cases h : c.pos < lower
    · simpa [lookup, found, h] using (c.witness.skip step h).symm
    · simp [lookup, found, h]

end Eggshell.ScalarWidthIndex

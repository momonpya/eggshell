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

/-- A reached cursor retains the consumed prefix and its exact raw length. -/
theorem Prefix.split (witness : Prefix whole pos rest) :
    ∃ before, before ++ rest = whole ∧ pos = 1 + (before.map Prod.snd).sum := by
  induction witness with
  | start => exact ⟨[],rfl,rfl⟩
  | @step pos i w rest _ ih =>
    obtain ⟨before, same, length⟩ := ih
    exact ⟨before ++ [(i,w)], by simpa using same, by simp [length, Nat.add_assoc]⟩

def Boundary (whole : List Width) (raw index : Nat) : Prop :=
  ∃ width tail, Prefix whole raw ((index,width)::tail)

def certifyFrom? (whole : List Width) (rest : List Width) (pos raw index : Nat)
    (witness : Prefix whole pos rest) : Option (PLift (Boundary whole raw index)) :=
  match rest with
  | [] => none
  | (i,w)::tail =>
    if same : pos = raw then
      if sameIndex : i = index then some ⟨⟨w,tail,same ▸ sameIndex ▸ witness⟩⟩ else none
    else if pos < raw then certifyFrom? whole tail (pos+w) raw index (.step witness)
    else none

def certify? (pages : Pages widths) (raw index : Nat) : Option (PLift (Boundary widths raw index)) :=
  match pages[raw / pageSize]? with
  | some cursor => if cursor.pos ≤ raw then
      certifyFrom? widths cursor.rest cursor.pos raw index cursor.witness
    else certifyFrom? widths widths 1 raw index .start
  | none => certifyFrom? widths widths 1 raw index .start

structure Window where
  first : Option Nat
  last : Nat
  rawStart : Nat
  rawStop : Nat

def scanWindowFrom (lower upper : Nat) (widths : List Width) (pos : Nat)
    (initial : Window) : Window := Id.run do
  let mut position := pos
  let mut first := initial.first
  let mut last := initial.last
  let mut rawStart := initial.rawStart
  let mut rawStop := initial.rawStop
  for (index, width) in widths do
    if position ≥ upper then break
    let next := position + width
    if lower ≤ position && next ≤ upper then
      if first.isNone then
        first := some index
        rawStart := position
      last := index + 1
      rawStop := next
    position := next
  return ⟨first, last, rawStart, rawStop⟩

/-- Carry the selected endpoints as tail-call arguments. No loop-state
products are allocated for each interior scalar character. -/
def windowEndpoints (lower upper : Nat) : List Width → Nat → Option Nat → Nat → Nat → Nat → Window
  | [], _, first, last, rawStart, rawStop => ⟨first, last, rawStart, rawStop⟩
  | (index, width) :: rest, pos, first, last, rawStart, rawStop =>
      if upper ≤ pos then ⟨first, last, rawStart, rawStop⟩ else
        let next := pos + width
        if lower ≤ pos && next ≤ upper then
          if first.isNone then
            windowEndpoints lower upper rest next (some index) (index + 1) pos next
          else windowEndpoints lower upper rest next first (index + 1) rawStart next
        else windowEndpoints lower upper rest next first last rawStart rawStop

theorem window_endpoints_exact (lower upper : Nat) (widths : List Width) (pos : Nat)
    (initial : Window) :
    windowEndpoints lower upper widths pos initial.first initial.last initial.rawStart initial.rawStop =
      scanWindowFrom lower upper widths pos initial := by
  induction widths generalizing pos initial with
  | nil => cases initial <;> rfl
  | cons entry rest ih =>
      obtain ⟨index, width⟩ := entry
      by_cases finished : upper ≤ pos
      · cases initial
        simp [windowEndpoints, scanWindowFrom, List.forIn_cons, finished]
      · simp only [windowEndpoints, scanWindowFrom, List.forIn_cons, if_neg finished,
          Id.run_bind, bind_pure_comp, Id.run_map] at *
        split <;> rename_i contained
        · split <;> rename_i first
          · exact ih (pos + width) ⟨some index, index + 1, pos, pos + width⟩
          · exact ih (pos + width) ⟨initial.first, index + 1, initial.rawStart, pos + width⟩
        · exact ih (pos + width) initial

def scanWindow (lower upper : Nat) (widths : List Width) (pos : Nat) : Window :=
  scanWindowFrom lower upper widths pos ⟨none, 0, 0, 0⟩

theorem scanWindow_skip (lower upper pos index width : Nat) (rest : List Width)
    (before : pos < lower) (ordered : lower < upper) :
    scanWindow lower upper ((index, width) :: rest) pos =
      scanWindow lower upper rest (pos + width) := by
  simp only [scanWindow, ← window_endpoints_exact]
  simp [windowEndpoints, Nat.not_le_of_lt before, Nat.not_le_of_lt (Nat.lt_trans before ordered)]

def scanWindowTail (lower upper : Nat) (widths : List Width) (pos : Nat) : Window :=
  windowEndpoints lower upper widths pos none 0 0 0

@[csimp] theorem scan_window_compiled : @scanWindow = @scanWindowTail := by
  funext lower upper widths pos
  exact (window_endpoints_exact lower upper widths pos ⟨none, 0, 0, 0⟩).symm

end Eggshell.ScalarWidthIndex

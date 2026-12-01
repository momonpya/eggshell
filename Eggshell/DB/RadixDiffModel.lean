module
public import Eggshell.DB.Radix
@[expose] public section
namespace Eggshell.DB.RadixDiffModel
open Radix

abbrev Map (α : Type) := Key → Option α

def Extends (before after : Map α) : Prop :=
  ∀ key value, before key = some value → after key = some value

def Added (before after : Map α) (value : α) : Prop :=
  ∃ key, before key = none ∧ after key = some value

def branch (value : Option α) (zero one : Map α) : Map α
  | [] => value
  | bit :: tail => if bit then one tail else zero tail

def ValueExtends (before after : Option α) : Prop :=
  ∀ value, before = some value → after = some value

theorem branch_extends (a b : Option α) (az ao bz bo : Map α) :
    Extends (branch a az ao) (branch b bz bo) ↔
      ValueExtends a b ∧ Extends az bz ∧ Extends ao bo := by
  constructor
  · intro h
    exact ⟨h [], (fun key => h (false :: key)), (fun key => h (true :: key))⟩
  · rintro ⟨root, zero, one⟩ key value found
    cases key with
    | nil => exact root value found
    | cons bit rest =>
      cases bit
      · exact zero rest value found
      · exact one rest value found

theorem branch_added (a b : Option α) (az ao bz bo : Map α) (value : α) :
    Added (branch a az ao) (branch b bz bo) value ↔
      (a = none ∧ b = some value) ∨ Added az bz value ∨ Added ao bo value := by
  constructor
  · rintro ⟨key, old, new⟩
    cases key with
    | nil => exact Or.inl ⟨old, new⟩
    | cons bit rest =>
      cases bit
      · exact Or.inr (Or.inl ⟨rest, old, new⟩)
      · exact Or.inr (Or.inr ⟨rest, old, new⟩)
  · rintro (⟨old, new⟩ | ⟨key, old, new⟩ | ⟨key, old, new⟩)
    · exact ⟨[], old, new⟩
    · exact ⟨false :: key, old, new⟩
    · exact ⟨true :: key, old, new⟩

theorem along_applied (stem key : Key) (next : Map α) :
    along stem next (stem ++ key) = next key := by
  induction stem with
  | nil => simp
  | cons bit rest ih => simp [ih]

theorem along_value (stem key : Key) (next : Map α) (value : α)
    (found : along stem next key = some value) :
    ∃ rest, key = stem ++ rest ∧ next rest = some value := by
  induction stem generalizing key with
  | nil => exact ⟨key, rfl, by simpa using found⟩
  | cons bit stem ih =>
    cases key with
    | nil => simp at found
    | cons b rest =>
      by_cases same : b = bit
      · subst b
        obtain ⟨tail, shape, present⟩ := ih rest (by simpa using found)
        exact ⟨tail, by simp [shape], present⟩
      · simp [same] at found

/-- A common compressed prefix can be consumed without enumerating any row. -/
theorem prefix_extends (stem : Key) (before after : Map α) :
    Extends (along stem before) (along stem after) ↔ Extends before after := by
  constructor
  · intro h key value present
    simpa [along_applied] using h (stem ++ key) value (by simpa [along_applied] using present)
  · intro h key value present
    obtain ⟨rest, rfl, found⟩ := along_value stem key before value present
    simpa [along_applied] using h rest value found

theorem prefix_added (stem : Key) (before after : Map α) (value : α) :
    Added (along stem before) (along stem after) value ↔ Added before after value := by
  constructor
  · rintro ⟨key, absent, present⟩
    obtain ⟨rest, rfl, found⟩ := along_value stem key after value present
    exact ⟨rest, by simpa [along_applied] using absent, found⟩
  · rintro ⟨key, absent, present⟩
    exact ⟨stem ++ key, by simpa [along_applied] using absent, by simpa [along_applied] using present⟩

def Disjoint (before after : Map α) : Prop := ∀ key, before key = none ∨ after key = none

/-- Unequal equal-length prefixes have disjoint key domains, even when their
values/subtrees are shared. It is sound to enumerate removals and additions
separately after this test. -/
theorem prefixes_disjoint (a b : Key) (sameLength : a.length = b.length) (different : a ≠ b)
    (before after : Map α) : Disjoint (along a before) (along b after) := by
  induction a generalizing b with
  | nil => cases b <;> simp_all
  | cons bit rest ih =>
    cases b with
    | nil => simp at sameLength
    | cons other tail =>
      intro key
      cases key with
      | nil => simp
      | cons head suffix =>
        by_cases equal : bit = other
        · subst other
          have remaining : rest ≠ tail := by intro same; exact different (by simp [same])
          have result := ih tail (by simpa using sameLength) remaining suffix
          by_cases matched : head = bit <;> simp_all
        · cases head <;> cases bit <;> cases other <;> simp_all

theorem disjoint_extends (before after : Map α) (separate : Disjoint before after) :
    Extends before after ↔ Extends before (fun _ => none) := by
  constructor
  · intro h key value found
    rcases separate key with absent | absent
    · rw [absent] at found; cases found
    · have result := h key value found
      rw [absent] at result
      exact result
  · intro h key value found
    have impossible := h key value found
    cases impossible

theorem disjoint_added (before after : Map α) (separate : Disjoint before after) (value : α) :
    Added before after value ↔ Added (fun _ => none) after value := by
  constructor
  · rintro ⟨key, _, found⟩; exact ⟨key, rfl, found⟩
  · rintro ⟨key, _, found⟩
    rcases separate key with absent | absent
    · exact ⟨key, absent, found⟩
    · rw [absent] at found; cases found

/-- A source interpreter supplies the meaning of each outstanding pair.
The worklist invariant tracks both preservation and new matches. Tracking
only facts used by the previous request would not establish the second half. -/
structure Task (α : Type) where
  before : Map α
  after : Map α

def AllExtend (pending : List (Task α)) : Prop :=
  ∀ task ∈ pending, Extends task.before task.after

def AnyAdded (pending : List (Task α)) (value : α) : Prop :=
  ∃ task ∈ pending, Added task.before task.after value

structure Invariant (before after : Map α) (preserved : Prop)
    (found : α → Prop) (pending : List (Task α)) : Prop where
  preservation : Extends before after ↔ preserved ∧ AllExtend pending
  additions : ∀ value, Added before after value ↔ found value ∨ AnyAdded pending value

theorem invariant_start (before after : Map α) :
    Invariant before after True (fun _ => False) [⟨before, after⟩] := by
  constructor <;> simp [AllExtend, AnyAdded]

theorem not_added_self (meaning : Map α) (value : α) : ¬Added meaning meaning value := by
  rintro ⟨key, absent, present⟩
  rw [absent] at present
  cases present

/-- The runtime omits equal immutable pairs when it pushes a cursor cell.
Omitting such a pair discharges no new match and loses no preservation check. -/
theorem invariant_skip_equal {before after : Map α} {accepted : Prop}
    {found : α → Prop} {task : Task α} {rest : List (Task α)}
    (state : Invariant before after accepted found (task :: rest))
    (same : task.before = task.after) : Invariant before after accepted found rest := by
  constructor
  · rw [state.preservation]
    simp [AllExtend, same, Extends]
  · intro value
    rw [state.additions]
    simp [AnyAdded, same, not_added_self]

theorem invariant_prefix (stem : Key) {before after : Map α} {accepted : Prop}
    {found : α → Prop} {pending : List (Task α)}
    (state : Invariant before after accepted found pending) :
    Invariant (along stem before) (along stem after) accepted found pending := by
  constructor
  · exact (prefix_extends stem before after).trans state.preservation
  · intro value; exact (prefix_added stem before after value).trans (state.additions value)

/-- One decoded transition replaces exactly the current obligation. This
composition also covers common-prefix skips and disjoint-subtree splits;
unvisited obligations and additions already collected remain intact. -/
theorem invariant_step {before after : Map α} {accepted localAccepted : Prop}
    {found localFound : α → Prop} {task : Task α} {rest next : List (Task α)}
    (prior : Invariant before after accepted found (task :: rest))
    (frame : Invariant task.before task.after localAccepted localFound next) :
    Invariant before after (accepted ∧ localAccepted)
      (fun value => found value ∨ localFound value) (next ++ rest) := by
  constructor
  · rw [prior.preservation]
    simp [AllExtend, frame.preservation, and_assoc, or_imp, forall_and]
  · intro value
    rw [prior.additions]
    simp [AnyAdded, frame.additions, or_assoc, or_and_right, exists_or]

/-- An exhausted cursor, rather than a page boundary or a timeout, discharges
all obligations. It certifies both old-row preservation and every new match. -/
theorem invariant_complete {before after : Map α} {accepted : Prop}
    {found : α → Prop} (state : Invariant before after accepted found []) :
    (Extends before after ↔ accepted) ∧
      (∀ value, Added before after value ↔ found value) := by
  constructor
  · simpa [AllExtend] using state.preservation
  · intro value; simpa [AnyAdded] using state.additions value

end Eggshell.DB.RadixDiffModel

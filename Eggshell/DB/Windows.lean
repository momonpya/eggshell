module

public import Std

@[expose] public section
namespace Eggshell.DB.Windows

/-- The previous two unit references suffice to enumerate every new 1–3
unit anchor. No old anchors or old body bytes enter this transition. -/
structure State (α : Type) where
  recent : List α := []
  bounded : recent.length ≤ 2 := by simp

def push (state : State α) (item : α) : State α :=
  ⟨(item :: state.recent).take 2, by simp only [List.length_take]; exact Nat.min_le_left _ _⟩

def ending (reversed : List α) : List (List α) :=
  [3, 2, 1].filterMap fun width =>
    if width ≤ reversed.length then some ((reversed.take width).reverse) else none

def emit (state : State α) (item : α) : List (List α) :=
  ending (item :: state.recent)

theorem push_exact (state : State α) (seen : List α)
    (accurate : state.recent = seen.reverse.take 2) (item : α) :
    (push state item).recent = (seen ++ [item]).reverse.take 2 := by
  simp [push, accurate, List.take_take]

theorem ending_take (items : List α) : ending (items.take 3) = ending items := by
  simp only [ending, List.filterMap_cons, List.filterMap_nil]
  have three : 3 ≤ (items.take 3).length ↔ 3 ≤ items.length := by simp; omega
  have two : 2 ≤ (items.take 3).length ↔ 2 ≤ items.length := by simp; omega
  have one : 1 ≤ (items.take 3).length ↔ 1 ≤ items.length := by simp; omega
  simp only [three, two, one, List.take_take]
  rfl

/-- Every emitted window equals a full-prefix calculation, including its
unit order and multiplicity. The result is not a sampled set. -/
theorem emit_exact (state : State α) (seen : List α)
    (accurate : state.recent = seen.reverse.take 2) (item : α) :
    emit state item = ending (seen ++ [item]).reverse := by
  rw [emit, accurate]
  have equal : item :: seen.reverse.take 2 = ((seen ++ [item]).reverse).take 3 := by simp
  rw [equal, ending_take]

theorem ending_bound (items : List α) : (ending items).length ≤ 3 := by
  exact List.length_filterMap_le _ _

theorem member_ending {window items : List α} (member : window ∈ ending items) :
    ∃ width ∈ [3, 2, 1], width ≤ items.length ∧ window = (items.take width).reverse := by
  obtain ⟨width, present, chosen⟩ := List.mem_filterMap.mp member
  split at chosen
  · exact ⟨width, present, by assumption, (Option.some.inj chosen).symm⟩
  · contradiction

theorem window_bound {state : State α} {item : α} {window : List α}
    (member : window ∈ emit state item) : 1 ≤ window.length ∧ window.length ≤ 3 := by
  obtain ⟨width, present, enough, rfl⟩ := member_ending member
  simp only [List.mem_cons, List.not_mem_nil, or_false] at present
  simp only [List.length_reverse, List.length_take, Nat.min_eq_left enough]
  rcases present with rfl | rfl | rfl <;> omega

end Eggshell.DB.Windows

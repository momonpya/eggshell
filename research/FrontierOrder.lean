module

public import Std

@[expose] public section
namespace Eggshell.Research.FrontierOrder

def project (domain before : List Nat) : List Nat := before.filter domain.contains

/-- Replace only observed positions. The dependent length prevents omission
or exhausted replacement queues; unobserved rows stay at their exact positions. -/
def splice (domain : List Nat) (before replacement : List Nat)
    (complete : replacement.length = (project domain before).length) : List Nat :=
  match before with
  | [] => []
  | head :: rest =>
    if observed : head ∈ domain then
      match replacement with
      | [] => False.elim (by simp [project, observed] at complete)
      | next :: remaining => next :: splice domain rest remaining
          (by simpa [project, observed] using complete)
    else head :: splice domain rest replacement
      (by simpa [project, observed] using complete)

theorem length_exact (domain : List Nat) (before replacement : List Nat)
    (complete : replacement.length = (project domain before).length) :
    (splice domain before replacement complete).length = before.length := by
  induction before generalizing replacement with
  | nil => rfl
  | cons head rest ih =>
      simp only [splice]
      split
      · rename_i observed
        cases replacement with
        | nil => simp [project, observed] at complete
        | cons next remaining => simp only [List.length_cons]; rw [ih]
      · simp only [List.length_cons]; rw [ih]

theorem outside_fixed (domain : List Nat) (before replacement : List Nat)
    (complete : replacement.length = (project domain before).length)
    (index : Nat) (value : Nat) (atPosition : before[index]? = some value)
    (outside : domain.contains value = false) :
    (splice domain before replacement complete)[index]? = some value := by
  induction before generalizing replacement index with
  | nil => simp at atPosition
  | cons head rest ih =>
    simp only [splice]
    split
    · rename_i observed
      cases replacement with
      | nil => simp [project, observed] at complete
      | cons next remaining =>
        cases index with
        | zero =>
          have equal : head = value := by simpa using atPosition
          have present : domain.contains value = true := List.contains_iff_mem.mpr (equal ▸ observed)
          rw [outside] at present
          contradiction
        | succ index => exact ih remaining _ index atPosition
    · cases index with
      | zero => exact atPosition
      | succ index => exact ih replacement _ index atPosition

def unobserved (domain before : List Nat) : List Nat := before.filter (fun value => !domain.contains value)

theorem partition (domain : List Nat) (before replacement : List Nat)
    (complete : replacement.length = (project domain before).length) :
    (splice domain before replacement complete).Perm (replacement ++ unobserved domain before) := by
  induction before generalizing replacement with
  | nil =>
      have empty : replacement = [] := List.length_eq_zero_iff.mp complete
      subst replacement
      exact .refl []
  | cons head rest ih =>
    simp only [splice]
    split
    · rename_i observed
      cases replacement with
      | nil => simp [project, observed] at complete
      | cons next remaining =>
          simpa [unobserved, observed] using (ih remaining _).cons next
    · rename_i outside
      simpa [unobserved, outside] using List.perm_cons_append_cons head (ih replacement _)

theorem original_partition (domain before : List Nat) :
    before.Perm (project domain before ++ unobserved domain before) := by
  induction before with
  | nil => exact .refl []
  | cons head rest ih =>
      by_cases observed : head ∈ domain
      · simpa [project, unobserved, List.filter_cons, observed] using ih.cons head
      · simpa [project, unobserved, List.filter_cons, observed] using List.perm_cons_append_cons head ih

structure Checked (domain before : List Nat) where
  replacement : List Nat
  complete : replacement.length = (project domain before).length
  sameMembers : replacement.Perm (project domain before)

def Checked.make? (domain before replacement : List Nat) : Option (Checked domain before) := do
  if complete : replacement.length = (project domain before).length then
    if sorted : replacement.mergeSort (· ≤ ·) = (project domain before).mergeSort (· ≤ ·) then
      some ⟨replacement, complete, (List.mergeSort_perm replacement (· ≤ ·)).symm.trans
        (by rw [sorted]; exact List.mergeSort_perm _ _)⟩
    else none
  else none

def Checked.result (checked : Checked domain before) : List Nat :=
  splice domain before checked.replacement checked.complete

theorem Checked.original_members (checked : Checked domain before) : checked.result.Perm before := by
  have partitioned := partition domain before checked.replacement checked.complete
  have original := original_partition domain before
  exact (partitioned.trans (checked.sameMembers.append_right _)).trans original.symm

theorem Checked.outside_positions (checked : Checked domain before) (index value : Nat)
    (atPosition : before[index]? = some value) (outside : domain.contains value = false) :
    checked.result[index]? = some value :=
  outside_fixed domain before checked.replacement checked.complete index value atPosition outside

end Eggshell.Research.FrontierOrder

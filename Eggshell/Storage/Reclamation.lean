module
public import Std
@[expose] public section

namespace Eggshell.Storage.Reclamation

inductive Reachable (edge : α → α → Prop) (root : α) : α → Prop where
  | root : Reachable edge root root
  | step : Reachable edge root parent → edge parent child → Reachable edge root child

/-- The database enforces both checks in the same deletion transaction. Pins
represent committed heads, in-progress writes and readers. No client-wide ACK
barrier or expiry-clock assumption is part of this rule. -/
def Collectible (edge : α → α → Prop) (pinned : α → Prop) (victim : α) : Prop :=
  ¬ pinned victim ∧ ∀ parent, ¬ edge parent victim

theorem Reachable.trans {α : Type u} {edge : α → α → Prop} {root middle target : α}
    (first : Reachable edge root middle)
    (second : Reachable edge middle target) : Reachable edge root target := by
  induction second with
  | root => exact first
  | step _ link induction => exact .step induction link

/-- Used when a durable parent pin replaces its children's writer pins. -/
theorem parent_pin_preserves_descendants {α : Type u} {edge : α → α → Prop} {parent child target : α}
    (link : edge parent child)
    (path : Reachable edge child target) : Reachable edge parent target :=
  Reachable.trans (.step .root link) path

theorem collectible_unreachable (safe : Collectible edge pinned victim)
    (held : pinned root) : ¬ Reachable edge root victim := by
  intro path
  cases path with
  | root => exact safe.1 held
  | step _ link => exact safe.2 _ link

def remove (edge : α → α → Prop) (victim : α) : α → α → Prop :=
  fun parent child => edge parent child ∧ parent ≠ victim ∧ child ≠ victim

theorem collecting_preserves_live_paths (safe : Collectible edge pinned victim)
    (held : pinned root) (path : Reachable edge root target) :
    Reachable (remove edge victim) root target := by
  induction path with
  | root => exact .root
  | @step parent child earlier link induction =>
    have parentSafe : parent ≠ victim := by
      intro equal
      subst parent
      exact collectible_unreachable safe held earlier
    have childSafe : child ≠ victim := by
      intro equal
      subst child
      exact safe.2 parent link
    exact .step induction ⟨link, parentSafe, childSafe⟩

theorem rank_never_increases (rank : α → Nat)
    (decreasing : ∀ parent child, edge parent child → rank child < rank parent)
    (path : Reachable edge root target) : rank target ≤ rank root := by
  induction path with
  | root => exact Nat.le_refl _
  | step _ link induction => exact Nat.le_trans (Nat.le_of_lt (decreasing _ _ link)) induction

theorem decreasing_edges_cannot_cycle (rank : α → Nat)
    (decreasing : ∀ parent child, edge parent child → rank child < rank parent)
    (link : edge parent child) : ¬ Reachable edge child parent := by
  intro path
  have forward := decreasing parent child link
  have backward := rank_never_increases rank decreasing path
  omega

end Eggshell.Storage.Reclamation

module

public import Eggshell.Storage.Reclamation

@[expose] public section
namespace Eggshell.DB.Retention
open Storage.Reclamation

/-- Published heads, durable restart points and live readers all contribute
roots. Being old, or having no current search hits, is not a deletion reason. -/
def protection (published checkpoints readers : α → Prop) (object : α) : Prop :=
  published object ∨ checkpoints object ∨ readers object

theorem checkpoint_is_protected (saved : checkpoints root) :
    protection published checkpoints readers root := Or.inr (Or.inl saved)

theorem reader_is_protected (reading : readers root) :
    protection published checkpoints readers root := Or.inr (Or.inr reading)

/-- A bounded operation-local hint avoids pinning every child of an already
retained immutable root. Eviction only causes an extra retain; it cannot release
the ancestor that established protection. Rollback clears this hint. -/
def remember (root : α) (children previous : List α) : List α :=
  (root :: children ++ previous).take 64

theorem remember_bounded (root : α) (children previous : List α) :
    (remember root children previous).length ≤ 64 := by
  simp only [remember, List.length_take]
  exact Nat.min_le_left _ _

theorem remember_protected (safeRoot : α → Prop) (root ref : α) (children previous : List α)
    (held : safeRoot root) (childHeld : ∀ child ∈ children, safeRoot child)
    (earlier : ∀ ref ∈ previous, safeRoot ref)
    (cached : ref ∈ remember root children previous) : safeRoot ref := by
  have member := List.mem_of_mem_take cached
  simp only [List.mem_cons, List.mem_append] at member
  rcases member with (same | child) | old
  · simpa [same] using held
  · exact childHeld ref child
  · exact earlier ref old

/-- Operation identities are monotonic arbitrary-precision integers. Reusing
an OS lock slot must never reuse the identity of its former operation. -/
def allocate (next : Nat) : Nat × Nat := (next, next + 1)

theorem allocation_advances (next : Nat) : (allocate next).1 < (allocate next).2 := by
  simp [allocate]

def mayReap (owner assigned : Nat) (locked : Bool) : Bool :=
  decide (owner < assigned) || (decide (owner = assigned) && !locked)

theorem active_owner_not_reaped (owner : Nat) : mayReap owner owner true = false := by
  simp [mayReap]

theorem reap_has_evidence (accepted : mayReap owner assigned locked = true) :
    owner < assigned ∨ (owner = assigned ∧ locked = false) := by
  simpa [mayReap] using accepted

/-- A collector may remove one object only after checking incoming edges and
all roots in the same transaction. This model allows a bounded batch of such
steps; its size is a maintenance budget, not a limit on stored data. -/
inductive Sweep (pins : α → Prop) : (α → α → Prop) → (α → α → Prop) → Nat → Prop where
  | done (edges) : Sweep pins edges edges 0
  | step (safe : Collectible edges pins victim)
      (rest : Sweep pins (remove edges victim) final count) :
      Sweep pins edges final (count + 1)

theorem sweep_preserves_reachable (sweep : Sweep pins before after count)
    (held : pins root) (path : Reachable before root target) :
    Reachable after root target := by
  induction sweep with
  | done => exact path
  | step safe _ ih => exact ih (collecting_preserves_live_paths safe held path)

def erase [DecidableEq α] (image : α → Option β) (victim : α) : α → Option β :=
  fun key => if key = victim then none else image key

theorem erase_preserves_live_object [DecidableEq α]
    (image : α → Option β) (safe : Collectible edges pins victim)
    (held : pins root) (path : Reachable edges root target) :
    erase image victim target = image target := by
  have different : target ≠ victim := by
    intro same
    subst target
    exact collectible_unreachable safe held path
  simp [erase, different]

end Eggshell.DB.Retention

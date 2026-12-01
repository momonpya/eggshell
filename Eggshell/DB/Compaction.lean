module
public import Std
@[expose] public section
namespace Eggshell.DB.Compaction

/-- Offsets below the durable scan frontier have no current references.
References of older readers are protected separately by their epoch guard. -/
def ClearBefore (frontier : Nat) (live : Nat → Prop) : Prop :=
  ∀ offset, live offset → frontier ≤ offset

/-- Every live address within the next checked frame is its frame address.
Relocation removes that address; sealing forbids adding new addresses in this
segment. These are the physical writer/decoder refinement obligations. -/
theorem advance_frontier {before after : Nat → Prop} {start next : Nat}
    (clear : ClearBefore start before)
    (noNew : ∀ offset, after offset → before offset)
    (frame : ∀ offset, before offset → start ≤ offset → offset < next → offset = start)
    (relocated : ¬ after start) : ClearBefore next after := by
  intro offset live
  have previous := noNew offset live
  have beginning := clear offset previous
  by_cases reached : next ≤ offset
  · exact reached
  · have same := frame offset previous beginning (by omega)
    exact False.elim (relocated (same ▸ live))

theorem completed_has_no_references {live : Nat → Prop} {limit : Nat}
    (clear : ClearBefore limit live) (within : ∀ offset, live offset → offset < limit) :
    ∀ offset, ¬ live offset := by
  intro offset live
  have := clear offset live
  have := within offset live
  omega

theorem ordinary_update_preserves_frontier {before after : Nat → Prop}
    (clear : ClearBefore frontier before)
    (noReintroduction : ∀ offset, after offset → before offset) :
    ClearBefore frontier after := fun offset live => clear offset (noReintroduction offset live)

end Eggshell.DB.Compaction

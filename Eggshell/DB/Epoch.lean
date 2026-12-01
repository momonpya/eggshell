module
public import Eggshell.FileSystem
@[expose] public section
namespace Eggshell.DB.Epoch

/-- Two reusable cohort files, not one lease file per client or generation.
A cohort is reused only after an exclusive non-waiting probe succeeds. -/
def slot (generation : Nat) : Nat := generation % 2

theorem successive_slots_differ (generation : Nat) :
    slot (generation + 1) ≠ slot generation := by unfold slot; omega

def accepted (captured current : Nat) : Bool := captured == current

/-- The manifest is checked again after acquiring the shared guard. Testing
the full generation, rather than parity, rejects readers delayed across reuse. -/
theorem checked_generation (check : accepted captured current = true) :
    captured = current := by simpa [accepted] using check

theorem recycled_slot_rejected (generation : Nat) :
    accepted generation (generation + 2) = false := by simp [accepted]

/-- Deletion needs both published retirement and absence of readers of the
retired cohort. `readers = 0` is established by the OS exclusive guard. -/
def deletable (retired current readers : Nat) : Bool :=
  decide (current = retired + 1 ∧ readers = 0)

theorem protected_reader_prevents_deletion (active : 0 < readers) :
    deletable retired current readers = false := by simp [deletable]; omega

def path (directory : System.FilePath) (generation : Nat) : System.FilePath :=
  directory / s!"readers-{slot generation}.lock"

def openGuard (directory : System.FilePath) (generation : Nat) : IO FileSystem.ReadHandle :=
  FileSystem.openRead (path directory generation).toString

end Eggshell.DB.Epoch

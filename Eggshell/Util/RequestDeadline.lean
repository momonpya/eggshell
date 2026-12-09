module
public import Lean
@[expose] public section
namespace Eggshell.RequestDeadline

/-- Absolute monotonic time on the same host. Only single-request worker processes set this. -/
initialize current : IO.Ref (Option Nat) ← IO.mkRef none

def limit (upstream : Option Nat) (now allowance : Nat) : Nat :=
  min (upstream.getD (now + allowance)) (now + allowance)

theorem limit_le_parent (endMs now allowance : Nat) :
    limit (some endMs) now allowance ≤ endMs := Nat.min_le_left _ _

theorem limit_le_stage (upstream : Option Nat) (now allowance : Nat) :
    limit upstream now allowance ≤ now + allowance := Nat.min_le_right _ _

def after (ms : Nat) : IO Nat := return limit (← current.get) (← IO.monoMsNow) ms
end Eggshell.RequestDeadline

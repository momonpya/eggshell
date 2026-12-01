module

public import Std

@[expose] public section
namespace Eggshell.DeferredIteration

/-- A bounded iteration whose step decides whether another iteration is
needed. Keeping the continuation as a function prevents its fuel computation
from becoming an unconditional prerequisite of the first step. -/
def run [Monad m] (exhausted : α) (step : (σ → m α) → σ → m α) :
    Nat → σ → m α
  | 0, _ => pure exhausted
  | fuel + 1, state => step (run exhausted step fuel) state

/-- Obtain the remaining bound only if the actual step requests continuation.
The provider is monadic so its absence is an effect property, not just a claim
about a pure value that an eager caller may already have computed. -/
def start [Monad m] (exhausted : α) (step : (σ → m α) → σ → m α)
    (remaining : Unit → m Nat) (state : σ) : m α :=
  step (fun next => do run exhausted step (← remaining ()) next) state

theorem start_reference [Monad m] [LawfulMonad m]
    (exhausted : α) (step : (σ → m α) → σ → m α) (fuel : Nat) (state : σ) :
    start exhausted step (fun _ => pure fuel) state = run exhausted step (fuel + 1) state := by
  simp only [start, run, pure_bind]

/-- A terminating step cannot execute, fail in, or allocate through the fuel
provider. The provider may be arbitrary, including a failing IO action. -/
theorem start_finishes [Monad m] (exhausted : α) (step : (σ → m α) → σ → m α)
    (remaining : Unit → m Nat) (state : σ) (result : m α)
    (finished : ∀ next, step next state = result) :
    start exhausted step remaining state = result := finished _

end Eggshell.DeferredIteration

module

public import Lean

@[expose] public section

namespace Eggshell.Deadline

def minimumDeliveryMs : Nat := 250

/-- Verification shares the existing absolute deadline. Reserve at least half
of the remaining interval and, when available, a small publication floor.
When only that floor remains, do not start another verification probe. -/
def verification (now deadline : Nat) : Nat :=
  min deadline (now + min ((deadline-now)/2) (deadline-now-minimumDeliveryMs))

theorem never_extends (now deadline : Nat) : verification now deadline ≤ deadline :=
  Nat.min_le_left _ _

theorem reserves_delivery (now deadline : Nat) (live : now ≤ deadline) :
    (deadline-now)/2 ≤ deadline-verification now deadline := by
  simp only [verification]
  omega

theorem reserves_minimum (now deadline : Nat) (live : now ≤ deadline) :
    min minimumDeliveryMs (deadline-now) ≤ deadline-verification now deadline := by
  simp only [verification,minimumDeliveryMs]
  omega

theorem expired_stays_expired (now deadline : Nat) (expired : deadline ≤ now) :
    verification now deadline = deadline := by
  simp only [verification]
  omega

def maximumSynapticMs : Nat := 1500

/-- Advisory graph traversal has a short absolute cutoff within the original
hook allowance. Cap the graph share even under contention, and retain the
rest for original evidence assembly, source checks, and stdout. -/
def synaptic (now deadline : Nat) : Nat :=
  min deadline (now + min maximumSynapticMs
    (min ((deadline-now)/8) (deadline-now-minimumDeliveryMs)))

theorem synaptic_never_extends (now deadline : Nat) : synaptic now deadline ≤ deadline :=
  Nat.min_le_left _ _

theorem synaptic_is_capped (now deadline : Nat) :
    synaptic now deadline ≤ now + maximumSynapticMs := by
  simp only [synaptic]
  omega

theorem synaptic_reserves_assembly (now deadline : Nat) :
    (deadline-now)-(deadline-now)/8 ≤ deadline-synaptic now deadline := by
  simp only [synaptic]
  omega

theorem synaptic_reserves_minimum (now deadline : Nat) :
    min minimumDeliveryMs (deadline-now) ≤ deadline-synaptic now deadline := by
  simp only [synaptic]
  omega

theorem synaptic_expired (now deadline : Nat) (expired : deadline ≤ now) :
    synaptic now deadline = deadline := by
  simp only [synaptic]
  omega

end Eggshell.Deadline

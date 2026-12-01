module

public import Std

@[expose] public section

namespace Eggshell.ResidentCache

/-- One worker owns one active generation. A cache is optional derived state;
eviction never deletes durable input or acknowledges a delivery. `charge` is an
explicit retention cost, not a claim about the runtime allocator's exact RSS. -/
structure Entry (κ α : Type) where
  key : κ
  value : α
  charge : Nat

structure T (κ α : Type) (budget : Nat) where
  entry : Option (Entry κ α) := none
  bounded : ∀ item ∈ entry, item.charge ≤ budget := by simp

instance : Inhabited (T κ α budget) := ⟨{}⟩

def replace (budget : Nat) (key : κ) (value : α) (charge : Nat) : T κ α budget :=
  if fits : charge ≤ budget then
    ⟨some ⟨key, value, charge⟩, by
      intro item present
      cases Option.mem_some_iff.mp present
      exact fits⟩
  else ⟨none, by simp⟩

def lookup [BEq κ] (cache : T κ α budget) (key : κ) : Option α :=
  cache.entry.bind fun item => if item.key == key then some item.value else none

theorem retained_within_budget (cache : T κ α budget) (item : Entry κ α)
    (retained : item ∈ cache.entry) : item.charge ≤ budget := cache.bounded item retained

theorem oversized_not_retained (key : κ) (value : α) (charge budget : Nat)
    (oversized : budget < charge) : (replace budget key value charge).entry = none := by
  simp [replace, Nat.not_le.mpr oversized]

theorem hit_is_exact [BEq κ] [LawfulBEq κ] (cache : T κ α budget)
    (key : κ) (value : α) (hit : lookup cache key = some value) :
    ∃ item ∈ cache.entry, item.key = key ∧ item.value = value := by
  simp only [lookup, Option.bind_eq_some_iff] at hit
  obtain ⟨item, present, hit⟩ := hit
  split at hit
  · exact ⟨item, present, beq_iff_eq.mp ‹_›, Option.some.inj hit⟩
  · contradiction

theorem replacement_drops_old_generation [BEq κ] [LawfulBEq κ]
    (key oldKey : κ) (value : α) (charge budget : Nat) (changed : key ≠ oldKey) :
    lookup (replace budget key value charge) oldKey = none := by
  by_cases fits : charge ≤ budget <;> simp [lookup, replace, fits, changed]

end Eggshell.ResidentCache

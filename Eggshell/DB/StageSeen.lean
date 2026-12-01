module

public import Std.Data.HashSet

@[expose] public section
namespace Eggshell.DB.StageSeen

/-- A stage-local negative index. Before saturation it is exact; after its
fixed capacity is reached it answers `true` for every key, falling back to the
durable run lookup without risking a false negative or unbounded memory. -/
structure Filter where
  keys : Std.HashSet String := {}
  saturated : Bool := false

def capacity : Nat := 32768

def Filter.mayContain (filter : Filter) (key : String) : Bool :=
  filter.saturated || filter.keys.contains key

def Filter.remember (filter : Filter) (key : String) : Filter :=
  if filter.saturated then filter
  else if filter.keys.size < capacity then
    {filter with keys := filter.keys.insert key}
  else
    {keys := {}, saturated := true}

theorem Filter.remember_mayContain (filter : Filter) (key : String) :
    (filter.remember key).mayContain key = true := by
  unfold Filter.remember Filter.mayContain
  split
  · simp_all
  · split
    · simp [Std.HashSet.contains_insert]
    · simp

theorem Filter.memory_bounded (filter : Filter)
    (bounded : filter.keys.size ≤ capacity) (key : String) :
    (filter.remember key).keys.size ≤ capacity := by
  unfold Filter.remember
  split
  · exact bounded
  · split
    · rename_i room
      exact Nat.le_trans Std.HashSet.size_insert_le (Nat.succ_le_of_lt room)
    · simp

end Eggshell.DB.StageSeen

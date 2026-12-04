module

public import Eggshell.SynapseIndex

@[expose] public section
namespace Eggshell.Synapses.QuoteAbsence

open Lean DB

def postingRange (key : Index.Key) : PageMap.KeyRange :=
  let stem := "lookup:" ++ Index.contentKey key
  ⟨stem ++ ":",stem ++ ";"⟩

def hasLive (range : PageMap.KeyRange) (rows : List PageMap.Row) : Bool :=
  (range.select rows).any (·.2.isSome)

theorem outside_has_no_live (range : PageMap.KeyRange) (ref : PageMap.Ref)
    (rows : List PageMap.Row)
    (bounded : ∀ row ∈ rows, ref.first ≤ row.1 ∧ row.1 ≤ ref.last)
    (outside : range.overlaps ref = false) : hasLive range rows = false := by
  simp [hasLive, range.prune_exact ref rows bounded outside]

abbrev Pending := Array (Nat × PageMap.KeyRange)

/-- Share a checked page among a bounded set of inverse ranges. Keep a live
row as present even if its payload is corrupt, so the regular reader still
validates it. An expired walk cannot prove absence. -/
def presentAt (snapshot : PageMap.Snapshot) (ref : PageMap.Ref) (pending : Pending)
    (deadline : Nat) (seen : Std.HashSet Nat) : IO (Option (Std.HashSet Nat)) := do
  if pending.isEmpty then return some seen
  if (← IO.monoMsNow) ≥ deadline then return none
  let loaded ← snapshot.load ref
  let relevant := pending.filter fun (slot,range) => !seen.contains slot && range.overlaps ref
  if relevant.isEmpty then return some seen
  match loaded.page with
  | .leaf rows =>
    return some (relevant.foldl (fun seen (slot,range) =>
      if hasLive range rows then seen.insert slot else seen) seen)
  | .branch children =>
    let mut found := seen
    for child in children do
      let wanted := relevant.filter fun (slot,range) => !found.contains slot && range.overlaps child
      unless wanted.isEmpty do
        if _smaller : child.height < ref.height then
          let some next ← presentAt snapshot child wanted deadline found | return none
          found := next
        else throw (IO.userError "quoted inverse directory height did not decrease")
    return some found
termination_by ref.height

def maxKeys : Nat := 64

def emptySlots (reader : Index.Reader) (keys : Array (Nat × Range)) (deadline : Nat) :
    IO (Std.HashSet Nat) := do
  if keys.size > maxKeys then throw (IO.userError "quoted inverse batch exceeds its bound")
  let pending := keys.map fun (slot,range) => (slot,postingRange (.quoted range))
  let found ← match reader.index.head.root with
    | some root => presentAt reader.index root pending deadline {}
    | none => pure (some {})
  let some present := found | return {}
  if (← IO.monoMsNow) ≥ deadline then return {}
  return keys.foldl (fun missing (slot,_) =>
    if present.contains slot then missing else missing.insert slot) {}

end Eggshell.Synapses.QuoteAbsence

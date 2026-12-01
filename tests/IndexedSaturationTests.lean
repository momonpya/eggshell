module

public import Eggshell.DB.Saturation
public import Eggshell.DB.Views
public import Eggshell.DB.UnionRules

public section
namespace IndexedSaturationTests
open Lean Eggshell Eggshell.Storage

private def requireDB (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

private def rejectedDB (action : IO α) : IO Bool := do
  try let _ ← action; pure false catch _ => pure true

def run (directory : System.FilePath) : IO Unit := do
  let rules : List (DB.Delta.Rule Nat) := [⟨[], 0⟩, ⟨[1], 2⟩, ⟨[2, 3], 4⟩,
    ⟨[4], 5⟩, ⟨[5], 4⟩, ⟨[10], 11⟩, ⟨[11], 10⟩]
  for mask in [:64] do
    let seeds := (List.range 6).filter fun n => mask / 2 ^ n % 2 == 1
    let expected := (List.range (rules.length + 1)).foldl
      (fun known _ => DB.Delta.fullStep rules known) seeds
    let actual := DB.Delta.saturateFacts rules seeds
    for fact in List.range 12 do
      requireDB (actual.contains fact == expected.contains fact) "delta closure differs from full rounds"
  let prior := DB.Delta.saturateFacts rules [1]
  let resumed := DB.Delta.extendFacts rules [1] [3]
  let fresh := DB.Delta.saturateFacts rules [1, 3]
  for fact in List.range 12 do
    requireDB (resumed.contains fact == fresh.contains fact)
      "resumed closure differs from fresh recomputation"
  requireDB (!resumed.contains 10 && !resumed.contains 11)
    "unsupported cycle became evidence"
  IO.println "PASS delta kernel: 64 full-recomputation comparisons, seed resumption and unsupported cycles"

  DB.Database.withOpen (directory / "rules.db") fun dbRules => do
    let _ ← dbRules.create
    let rulesStore := dbRules.objects.store
    let facts ← (List.range 12).mapM fun n => rulesStore.put (.record s!"fact:{n}" [])
    let fact (n : Nat) : IO ObjectRef := do
      let some ref := facts[n]? | throw (IO.userError "invalid saturation fixture fact")
      pure ref
    let mut ruleTx := DB.Transaction.begin (← dbRules.snapshot)
    for rule in rules do
      ruleTx ← DB.Saturation.insertRule ruleTx "product-a" ⟨← rule.premises.mapM fact, ← fact rule.conclusion⟩
    ruleTx ← DB.Saturation.insertRule ruleTx "product-b" ⟨[← fact 1], ← fact 9⟩
    let ruleSnapshot ← ruleTx.commit
    let mut computation ← DB.Saturation.start ruleSnapshot "product-a" [← fact 1]
    requireDB (← rejectedDB (computation.contains (← fact 2)))
      "unfinished saturation was exposed as a complete answer"
    while !computation.complete do computation ← computation.advance
    for n in [:12] do
      requireDB ((← computation.contains (← fact n)) == prior.contains n)
        s!"indexed initial closure disagrees on fact {n}"
    let beforeCount := computation.inspected
    computation ← computation.addSeeds [← fact 3, ← fact 3]
    while !computation.complete do computation ← computation.advance
    for n in [:12] do
      requireDB ((← computation.contains (← fact n)) == fresh.contains n)
        s!"indexed resumed closure disagrees on fact {n}"
    requireDB (computation.inspected - beforeCount == 3)
      "reverse dependencies revisited unrelated rules or duplicate seeds"
    let noChange ← computation.addSeeds [← fact 3]
    requireDB (noChange.complete && noChange.inspected == computation.inspected)
      "repeated seed restarted saturation"
    let ruleDemand ← DB.Demand.create
      (DB.Query.Plan.read (DB.tableKey (DB.Saturation.rulesTable "product-a")) DB.Query.Plan.done)
    let (ruleDemand, _, _) ← ruleDemand.evaluate ruleSnapshot
    let newRules ← (← DB.Saturation.insertRule (DB.Transaction.begin ruleSnapshot)
      "product-a" ⟨[← fact 2], ← fact 3⟩).commit
    let (_, _, reused) ← ruleDemand.evaluate newRules
    requireDB (!reused) "new rule with old premises escaped dependency invalidation"
    let mut newComputation ← DB.Saturation.start newRules "product-a" [← fact 1]
    while !newComputation.complete do newComputation ← newComputation.advance
    requireDB ((← newComputation.contains (← fact 5)) && !(← computation.contains (← fact 9)))
      "new rules were ignored or another rule scope leaked"
    let support ← DB.Saturation.writeRule rulesStore ⟨[← fact 2], ← fact 3⟩
    let removed ← (← DB.Saturation.retractRule (DB.Transaction.begin newRules) "product-a" support).commit
    let afterRetraction ← (← DB.Saturation.start removed "product-a" [← fact 1]).finish
    requireDB (!(← afterRetraction.contains (← fact 4)) && !(← afterRetraction.contains (← fact 5)))
      "retracted support survived as a self-supporting cycle"
    requireDB (← newComputation.contains (← fact 5)) "rule retraction mutated an old snapshot"
    requireDB (← rejectedDB (DB.Saturation.insertRule (DB.Transaction.begin removed)
      "product-a" ⟨[← fact 2], ← fact 3⟩)) "late rule replay resurrected a retracted inference"
    IO.println "PASS indexed saturation: reverse rule lookups, resumable deltas, new rules and scope isolation"

    let left := Value.text "read clock v1"
    let right := Value.text "inspect clock v1"
    let edge : UnionEdge := ⟨left, right, .run (Value.text "inquiry"), by intro item; rfl⟩
    let edges := [edge]
    let lhs := Refs.semantic left .nil
    let rhs := Refs.semantic right .nil
    let checked : List (DB.UnionRules.Checked edges) := [
      DB.UnionRules.explicit edges edge (by simp [edges]),
      DB.UnionRules.emptyRefs edges,
      DB.UnionRules.semantic edges left right .nil .nil,
      DB.UnionRules.application edges .all lhs rhs]
    let native := DB.Delta.saturateFacts (checked.map (·.rule)) []
    requireDB (native.contains (.value (.apply .all lhs) (.apply .all rhs)))
      "native Apply congruence did not follow semantic references"
    requireDB (!native.contains (.value
      (.apply .all (.exact left .nil)) (.apply .all (.exact right .nil))))
      "semantic equality crossed an Exact reference"
    IO.println "PASS native Union rules: semantic congruence preserves Exact authority"

end IndexedSaturationTests

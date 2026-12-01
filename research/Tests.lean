module

public import research.AllUnion
public import research.FrontierOrder
public import Eggshell.SemanticMatcher

@[expose] public section

open Eggshell Eggshell.Research.WeightedUnion

def check (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

def seed (inquiry left right : Value) (strength : Nat) : IO (Hypothesis inquiry) :=
  match hypothesis? inquiry left right strength with
  | some h => pure h
  | none => throw (IO.userError "test seed was rejected")

def strength (layers : List (Layer roots hypotheses)) (left right : Value) : Nat :=
  (witness? layers left right).map (·.layer.level.val) |>.getD 0

def sourceAll (parent : Value) (children : List Value) : IO AllEdge := do
  let relation := Value.applyList .all ((.semantic, parent) :: children.map Ref.semantic)
  let some edge := AllEdge.fromValue? relation | throw (IO.userError "invalid source All fixture")
  pure edge

def main : IO Unit := do
  let q := Value.text "current request"
  let a := Value.text "same task, different wording"
  let b := Value.text "supporting task"
  let c := Value.text "unrelated task"
  let ab ← seed q a b 900
  let bc ← seed q b c 600
  let roots := [a, b, c]
  let hypotheses := [ab, bc]
  let some layers := saturate? roots hypotheses | throw (IO.userError "layers failed")
  check (strength layers a c == 600) "chain amplified its weakest input"
  check (strength layers a b == 900) "strong direct correspondence lost"
  check (strength layers c a == 600) "approximate correspondence is asymmetric"
  check (strength layers a a == 1000) "reflexivity lost"
  check ((score? 1001).isNone) "out-of-range affinity accepted"
  let semA := Value.applyList .all [(.semantic, a)]
  let semC := Value.applyList .all [(.semantic, c)]
  let exactA := Value.applyList .outcome [(.semantic, a), (.exact, .text "source-before")]
  let exactC := Value.applyList .outcome [(.semantic, c), (.exact, .text "source-after")]
  let structured := roots ++ [semA, semC, exactA, exactC]
  let some structuredLayers := saturate? structured hypotheses |
    throw (IO.userError "structured saturation failed")
  check (strength structuredLayers semA semC == 600) "semantic Apply congruence did not saturate"
  check (strength structuredLayers exactA exactC == 0) "old/new Exact evidence was merged"
  check ((hypothesis? q exactA exactC 990).isNone) "unsafe structured seed accepted"
  let some duplicated := saturate? structured (hypotheses ++ hypotheses) |
    throw (IO.userError "duplicate saturation failed")
  check (strength duplicated semA semC == strength structuredLayers semA semC)
    "duplicate hypotheses increased affinity"
  let some corrected := saturate? structured [ab] | throw (IO.userError "corrected saturation failed")
  check (strength corrected a c == 0) "removed support remained in saturation"
  -- Exhaustive three-node widest-path oracle. This catches unsupported
  -- affinity amplification, missed chains and order-sensitive closure.
  let mut cases := 0
  for xy in [0, 250, 500, 1000] do
    for yz in [0, 250, 500, 1000] do
      for xz in [0, 250, 500, 1000] do
        let inputs := [← seed q a b xy, ← seed q b c yz, ← seed q a c xz]
        let some closure := saturate? roots inputs | throw (IO.userError "oracle saturation failed")
        let some reversed := saturate? roots inputs.reverse | throw (IO.userError "reverse saturation failed")
        check (strength closure a c == max xz (min xy yz)) "max/min oracle disagreed"
        check (strength reversed a c == strength closure a c) "seed order changed result"
        cases := cases + 1
  IO.println s!"PASS: weighted chain, congruence, Exact authority, duplicate/retraction and {cases} exhaustive oracle cases"
  let p := Value.text "investigate package behavior"
  let r := Value.text "examine corresponding package"
  let d := Value.text "corresponding second subtask"
  let pa ← sourceAll p [a, b]
  let rb ← sourceAll r [c, d]
  let rbReversed ← sourceAll r [d, c]
  let ac ← seed q a c 900
  let bd ← seed q b d 600
  let e := Value.text "extra source check"
  let f := Value.text "corresponding extra source check"
  let ef ← seed q e f 800
  let upperA := Value.text "upper investigation A"
  let upperB := Value.text "upper investigation B"
  let ua ← sourceAll upperA [p, e]
  let ub ← sourceAll upperB [f, r]
  let allRoots := [a, b, c, d, p, r, e, f, upperA, upperB]
  let some sourceLayers := Eggshell.Research.AllUnion.saturate? allRoots [pa, rb, ua, ub] [ac, bd, ef] |
    throw (IO.userError "source All fixed point failed")
  check (Eggshell.Research.AllUnion.strength sourceLayers p r == 600)
    "All Union did not preserve the weakest corresponding child"
  check (Eggshell.Research.AllUnion.strength sourceLayers upperA upperB == 600)
    "a new parent Union did not activate its ancestor"
  let some permuted := Eggshell.Research.AllUnion.saturate? allRoots [ub, ua, rbReversed, pa] [ef, bd, ac] |
    throw (IO.userError "permuted All saturation failed")
  check (Eggshell.Research.AllUnion.strength permuted upperA upperB == 600)
    "All AND-set depended on child or input order"
  let some incomplete := Eggshell.Research.AllUnion.saturate? allRoots [pa, rb] [ac] |
    throw (IO.userError "partial All saturation failed")
  check (Eggshell.Research.AllUnion.strength incomplete p r == 0)
    "an uncovered child was silently removed from its All requirement"
  let some absent := Eggshell.Research.AllUnion.saturate? allRoots [pa] [ac, bd] |
    throw (IO.userError "missing source saturation failed")
  check (Eggshell.Research.AllUnion.strength absent p r == 0)
    "an unprovided source relation was invented"
  let documents : List Eggshell.Persistence.Store.SearchDocument :=
    [{owner := 123, work := 321, windows := []}, {owner := 456, work := 654, windows := []}]
  check ((Eggshell.SemanticMatcher.WorkPull.check? documents [1, 0]).isSome)
    "closed Work pull rejected legitimate reordered owners"
  for indices in [[], [0, 0], [2], List.replicate 17 0] do
    check ((Eggshell.SemanticMatcher.WorkPull.check? documents indices).isNone)
      "foreign, duplicate, empty or unbounded Work pull was accepted"
  let observation : Eggshell.SemanticMatcher.IndexedResponse := {related := [1], ranked := [0, 1]}
  check ((Eggshell.SemanticMatcher.SelectedWorkPull.check? documents observation [1, 0]).isOk)
    "observed structural frontier was rejected"
  check ((Eggshell.SemanticMatcher.SelectedWorkPull.check? documents observation [0, 1]).isOk == false)
    "an unobserved structural frontier was accepted"
  check ((Eggshell.SemanticMatcher.SelectedWorkPull.check? documents {observation with ranked := [0]} [1, 0]).isOk == false)
    "an incomplete numerical observation authorized body hydration"
  check ((Eggshell.SemanticMatcher.SelectedWorkPull.check? documents {observation with related := [2]} [1, 0]).isOk == false)
    "a foreign numerical observation authorized body hydration"
  IO.println "PASS: source All bottleneck, multilevel saturation, unordered children, missing evidence and bounded owner pulls"
  let before := [0, 1, 2, 3, 4, 5, 6, 7]
  let domain := [1, 3, 6]
  let some revised := Eggshell.Research.FrontierOrder.Checked.make? domain before [6, 1, 3] |
    throw (IO.userError "valid observed frontier was rejected")
  check (revised.result == [0, 6, 2, 1, 4, 5, 3, 7])
    "unobserved evidence positions changed during refinement"
  for replacement in [[1, 1, 6], [1, 3], [1, 3, 8], [0, 3, 6]] do
    check ((Eggshell.Research.FrontierOrder.Checked.make? domain before replacement).isNone)
      "refinement accepted a duplicate, omission or foreign evidence owner"
  let some identical := Eggshell.Research.FrontierOrder.Checked.make? domain before [1, 3, 6] |
    throw (IO.userError "unchanged frontier was rejected")
  check (identical.result == before) "unchanged refinement moved a baseline evidence row"
  IO.println "PASS: frontier refinement preserves complete owner set and exact unobserved positions"

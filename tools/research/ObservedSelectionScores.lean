import Eggshell.ObservedFileRuns
import Eggshell.CanonicalSourceBlocks
import tools.ClosedCoverage
import tools.VerifiedWinnerCoverage
import tools.research.RequiredDelivery

namespace Eggshell.Research.ObservedSelectionScores
open Lean Synapses
open Synapses.CanonicalSource (Key)

private def indices (limit : Nat) : List Nat → Except String (List (Fin limit)) :=
  List.mapM fun index => if h : index < limit then pure ⟨index,h⟩ else throw "index leaves captured array"

private structure Coordinates where
  family : Nat
  ranges : List (Nat × Nat)
  rows : Array (Nat × Nat)
  deriving FromJson

private structure Input where
  costs : Array (Nat × Nat)
  weights : Array Nat
  fixed : Nat × Nat
  renderedCost : Option (Nat × Nat) := none
  retainedRecipes : Option Nat := none
  limit : Nat × Nat
  offers : Array (List Nat × List Nat)
  recipes : Array (List Nat × List Nat)
  selected : List Nat
  expanded : List Nat
  originals : Array (Option Original)
  files : Array File
  coordinates : Array Coordinates
  deriving FromJson

private def Input.problem (input : Input) : Except String SharedCoverage.Problem := do
  let offers ← input.offers.mapM fun (closure,covers) =>
    return ⟨← indices input.costs.size closure,← indices input.weights.size covers⟩
  return ⟨input.costs,input.weights,offers,input.fixed,input.limit⟩

private def Input.closedRecipes (input : Input) (original : SharedCoverage.Problem) :
    Except String (Array (ClosedCoverage.Recipe original)) :=
  input.recipes.mapM fun (parts,bonus) =>
    return ⟨← indices original.offers.size parts,← indices original.weights.size bonus⟩

private def Input.ranges (input : Input) (units : List Nat) : Except String (Array Range) := do
  let mut result := #[]
  for index in units do
    let some coordinate := input.coordinates[index]? | throw "unknown source offer"
    let some original := input.originals[coordinate.family]? | throw "unknown source family"
    if let some original := original then
      result := result ++ (coordinate.ranges.map fun (first,limit) => Range.original original first limit).toArray
    else unless coordinate.ranges.isEmpty do
      throw "original coordinates without an original"
    for (file,line) in coordinate.rows do
      let some file := input.files[file]? | throw "unknown file in retained offer"
      result := result.push ⟨.file file,line,line⟩
  unless result.all Range.valid do throw "invalid original range in captured offer"
  return result

/-- Replay the recorded selector and then measure the original spans of the
retained recipes. Runtime materialization may add other spans, so this is
the retained plan rather than a substitute for verification of stdout. -/
def retainedFootprints (trace : Json) : Except String (Array Range × Array Range) := do
  let input ← fromJson? (α := Input) trace
  let original ← input.problem
  let recipes ← input.closedRecipes original
  let candidates := ClosedCoverage.compile original recipes
  let selected ← indices candidates.offers.size input.selected
  let some chosen := SharedCoverage.Deferred.VerifiedWinner.choose? candidates |
    throw "captured problem has no feasible plan"
  unless selected == chosen.selected &&
      (hashDistinct (ClosedCoverage.expand original recipes selected)).map Fin.val == input.expanded do
    throw "captured source plan does not match the exact selector"
  let retained := input.retainedRecipes.getD selected.length
  unless retained ≤ selected.length do throw "retained recipe count exceeds selection"
  let used := hashDistinct (ClosedCoverage.expand original recipes (selected.take retained))
  return (← input.ranges (List.range original.offers.size),← input.ranges (used.map Fin.val))

private abbrev SourceBlock := Nat × Nat

/-- A recorded cue is assigned to a block only if every offer that earns
that cue has original rows in exactly one common physical source block. -/
private def Input.cueBlocks (input : Input) : Array (Option SourceBlock) := Id.run do
  let count := input.weights.size / 2
  let mut possible : Array (Option (List SourceBlock)) := Array.replicate count none
  for ((_,cues),coordinate) in input.offers.zip input.coordinates do
    let blocks := hashDistinct (coordinate.rows.toList.map fun (file,line) =>
      (file,CanonicalSource.Blocks.page line))
    for cue in hashDistinct (cues.map (· / 2)) do
      possible := possible.modify cue fun previous =>
        some ((previous.getD blocks).filter blocks.contains)
  return possible.map fun candidates =>
    match candidates with
    | some [block] => some block
    | _ => none

private def Input.balancedWeights (input : Input) (blocks : Array (Option SourceBlock)) : Array Nat := Id.run do
  let mut mass : Std.HashMap SourceBlock (Nat × Nat) := {}
  for (block,index) in blocks.zipIdx do
    let some block := block | continue
    let amount := (input.weights[2*index]?.getD 0) + (input.weights[2*index+1]?.getD 0)
    let (total,peak) := mass.getD block (0,0)
    mass := mass.insert block (total+amount,max peak amount)
  return input.weights.mapIdx fun index value =>
    match (blocks[index/2]?.join).bind (mass[·]?) with
    | some (total,peak) => if total > 0 then value*peak/total else value
    | none => value

theorem blockShare_conservative (value peak total : Nat) (bound : peak ≤ total) :
    value*peak/total ≤ value := by
  cases total with
  | zero => simp
  | succ total =>
    apply Nat.div_le_of_le_mul
    simpa [Nat.mul_comm] using Nat.mul_le_mul_left value bound

/-- Replay an isolated score change on the identical recorded offers and
requirements. The experiment changes only weights; the complete closure
and final wire audits still belong to the existing renderer. -/
def blockBalancedPlan (trace : Json) : Except String (Array Range × Json) := do
  let input ← fromJson? (α := Input) trace
  unless input.weights.size%2 == 0 && input.offers.size == input.coordinates.size do
    throw "source block replay lacks corresponding offer coordinates"
  let blocks := input.cueBlocks
  let weights := input.balancedWeights blocks
  let changed := {input with weights}
  let original ← changed.problem
  let recipes ← changed.closedRecipes original
  let problem := ClosedCoverage.compile original recipes
  let some chosen := SharedCoverage.Deferred.VerifiedWinner.choose? problem |
    throw "block weighted problem has no budget"
  let units := hashDistinct (ClosedCoverage.expand original recipes chosen.selected)
  let assigned := blocks.filterMap id
  let rows ← input.ranges (units.map Fin.val)
  return (rows,Json.mkObj [("eligibleCues",toJson blocks.size),("assignedCues",toJson assigned.size),
    ("blocks",toJson (Std.HashSet.ofArray assigned).size),("offers",toJson problem.offers.size),
    ("retainedOffers",toJson chosen.selected.length),("plannedCost",toJson (SharedCoverage.cost problem chosen.selected)),
    ("fixed",toJson problem.fixed),("limit",toJson problem.limit)])

private def completeUnit (unit : RequiredDelivery.EvidenceUnit) (ranges : Array Range) : Bool :=
  unit.alternatives.any (covered · ranges)

/-- Find a feasible plan with the frozen answers as an audit witness. Each
offer retains all original members and is charged by the unchanged model.
This supplies an existence witness, rather than advice to the live selector. -/
def frozenFitWitness (trace : Json) (targets : RequiredDelivery.Frozen) : Except String (Array Range × Json) := do
  let input ← fromJson? (α := Input) trace
  let prior ← input.problem
  let recipes ← input.closedRecipes prior
  let problem := ClosedCoverage.compile prior recipes
  let alternatives ← (List.finRange problem.offers.size).toArray.mapM fun index =>
    input.ranges ((ClosedCoverage.recipeAt prior recipes index).parts.map Fin.val)
  let some empty := SharedCoverage.empty? problem | throw "recorded fixed cost exceeds the ceiling"
  let mut current := empty
  let mut currentRanges := #[]
  for unit in targets.units do
    if completeUnit unit currentRanges then continue
    let state := SharedCoverage.evaluation current
    let mut best : Option (Fin problem.offers.size × Nat) := none
    for index in List.finRange problem.offers.size do
      if current.selected.contains index || !completeUnit unit (currentRanges ++ alternatives[index.val]!) then
        continue
      let (chars,bytes) := state.afterCost index
      if chars > problem.limit.1 || bytes > problem.limit.2 then continue
      let charge := max (chars*problem.limit.2) (bytes*problem.limit.1)
      if best.all (fun previous => charge < previous.2) then best := some (index,charge)
    if let some (index,_) := best then
      let some next := SharedCoverage.extend? current index | throw "audit witness failed its exact budget"
      current := next
      currentRanges := currentRanges ++ alternatives[index.val]!
  let required := current
  let requiredRanges := currentRanges
  let recorded ← indices problem.offers.size (input.selected.take (input.retainedRecipes.getD input.selected.length))
  for index in recorded do
    if let some next := SharedCoverage.extend? current index then
      current := next
      currentRanges := currentRanges ++ alternatives[index.val]!
  let both := current.selected.countP recorded.contains
  return (requiredRanges,Json.mkObj [("usesFrozenAnswers",toJson true),
    ("plannedWitness",toJson (RequiredDelivery.assess targets requiredRanges)),
    ("witnessCost",toJson (SharedCoverage.cost problem required.selected)),("witnessOffers",toJson required.selected.length),
    ("filledWitness",toJson (RequiredDelivery.assess targets currentRanges)),
    ("filledCost",toJson (SharedCoverage.cost problem current.selected)),
    ("keptFromBaseline",toJson both),("baselineOffers",toJson recorded.length),
    ("limit",toJson problem.limit)])

private def Input.toKeys (input : Input) (witness : Array ObservedFileRuns.Row) :
    Except String (Array (Std.HashSet Key)) := do
  let mut originals : Std.HashMap Original (Array (Range × Key)) := {}
  for row in witness do
    for span in row.sources do
      if let .original original := span.subject then
        originals := originals.insert original ((originals.getD original #[]).push (span,row.key))
  let wanted := Std.HashSet.ofArray (witness.map (·.key))
  input.coordinates.mapM fun location => do
    let some original := input.originals[location.family]? | throw "offer has no recorded family"
    let explicit ← location.rows.mapM fun (file,line) => do
      let some actual := input.files[file]? | throw "offer names an unknown archived file"
      unless actual.valid && line > 0 do throw "invalid captured file coordinate"
      return (⟨actual,line⟩ : Key)
    let mut keys := Std.HashSet.ofArray (explicit.filter wanted.contains)
    if let some original := original then
      for (range,key) in originals.getD original #[] do
        if location.ranges.any (fun (a,b) => a < range.first && range.last ≤ b) then keys := keys.insert key
    return keys

private structure OfferScore where
  ordinal : Nat
  proposed : Bool
  selected : Bool
  soloGain : Nat
  soloCost : Nat × Nat
  soloFits : Bool
  remainingGain : Nat
  marginalCost : Nat × Nat
  marginalFits : Bool
  deriving ToJson

private def score (p : SharedCoverage.Problem) (first predicted final : SharedCoverage.Selection p) :
    Fin p.offers.size → OfferScore :=
  let start := SharedCoverage.evaluation first
  let endState := SharedCoverage.evaluation final
  let chosen := Std.HashSet.ofList final.selected
  let proposed := Std.HashSet.ofList predicted.selected
  let fits := fun (cost : Nat × Nat) => cost.1 ≤ p.limit.1 && cost.2 ≤ p.limit.2
  fun index =>
    let total := endState.afterCost index
    let solo := start.afterCost index
    {ordinal := index.val,proposed := proposed.contains index,selected := chosen.contains index,
      soloGain := start.afterBenefit index,soloCost := solo,soloFits := fits solo,
      remainingGain := endState.afterBenefit index-endState.beforeBenefit,
      marginalCost := (total.1-endState.beforeCost.1,total.2-endState.beforeCost.2),
      marginalFits := fits total}

private def summary (rows : Array Key) (scores : Std.HashMap Key (Array OfferScore)) : Json :=
  let offers := fun key => scores.getD key #[]
  Json.mkObj [("witnessedRows",toJson rows.size),
    ("mappedToOffer",toJson (rows.filter fun k => !(offers k).isEmpty).size),
    ("proposed",toJson (rows.filter fun k => (offers k).any (·.proposed)).size),
    ("selected",toJson (rows.filter fun k => (offers k).any (·.selected)).size),
    ("positiveStandaloneOffer",toJson (rows.filter fun k => (offers k).any (fun o => o.soloGain > 0)).size),
    ("positiveFittingStandaloneOffer",toJson (rows.filter fun k =>
      (offers k).any (fun o => o.soloFits && o.soloGain > 0)).size),
    ("positiveMarginalOffer",toJson (rows.filter fun k => (offers k).any (fun o => o.remainingGain > 0)).size),
    ("positiveFittingMarginalOffer",toJson (rows.filter fun k =>
      (offers k).any (fun o => o.marginalFits && o.remainingGain > 0)).size)]

def run (trace : Json) (witness : Array ObservedFileRuns.Row) (cited : Array Key) : Except String Json := do
  let input ← fromJson? (α := Input) trace
  let original ← input.problem
  unless input.coordinates.size == original.offers.size do throw "missing offer coordinates"
  let recipes ← input.closedRecipes original
  let p := ClosedCoverage.compile original recipes
  let selected ← indices p.offers.size input.selected
  let expanded := hashDistinct (ClosedCoverage.expand original recipes selected)
  unless expanded.map Fin.val == input.expanded do throw "captured recipe expansion differs"
  let some initial := SharedCoverage.empty? p | throw "captured budget is below its fixed cost"
  let some chosen := SharedCoverage.Deferred.VerifiedWinner.choose? p | throw "captured problem has no fit"
  unless chosen.selected == selected do throw "captured selection differs from exact optimizer replay"
  let retained := input.retainedRecipes.getD selected.length
  unless retained ≤ selected.length do throw "retained recipe prefix exceeds optimizer choice"
  let admitted := selected.take retained
  let final ← if valid : admitted.Nodup ∧
      (SharedCoverage.cost p admitted).1 ≤ p.limit.1 ∧ (SharedCoverage.cost p admitted).2 ≤ p.limit.2 then
    pure (⟨admitted,valid.1,valid.2.1,valid.2.2⟩ : SharedCoverage.Selection p)
    else throw "retained recipes violate the captured budget"
  let keys ← input.toKeys witness
  let mut scores : Std.HashMap Key (Array OfferScore) := {}
  let calculate := score p initial chosen final
  for index in List.finRange p.offers.size do
    let recipe := ClosedCoverage.recipeAt original recipes index
    let affected := recipe.parts.foldl (fun (found : Std.HashSet Key) part =>
      found.union keys[part.val]!) {}
    unless affected.isEmpty do
      let result := calculate index
      scores := affected.fold (fun known key =>
        known.insert key ((known.getD key #[]).push result)) scores
  let all := (Std.HashSet.ofArray (witness.map (·.key))).toArray
  let files := (Std.HashSet.ofArray (all.map (·.file.relative))).toArray.qsort (· < ·)
  let (spentChars,spentBytes) := SharedCoverage.cost p admitted
  if let some (chars,bytes) := input.renderedCost then
    unless chars ≤ p.limit.1 && bytes ≤ p.limit.2 do throw "rendered fit exceeded the declared limit"
  return Json.mkObj [("selectorMatchesReceipt",toJson true),("offers",toJson p.offers.size),
    ("units",toJson original.offers.size),("pickedRecipes",toJson selected.length),("retainedRecipes",toJson retained),
    ("planned",toJson (spentChars,spentBytes)),("fixed",toJson p.fixed),("rendered",toJson input.renderedCost),
    ("limit",toJson p.limit),
    ("remaining",toJson (p.limit.1-spentChars,p.limit.2-spentBytes)),
    ("overall",summary all scores),("files",toJson (files.map fun file =>
      Json.mkObj [("path",toJson file),("counts",summary (all.filter (·.file.relative == file)) scores)])),
    ("finalCitations",toJson (cited.map fun key => Json.mkObj [("key",toJson key),
      ("offers",toJson (scores.getD key #[]))]))]

end Eggshell.Research.ObservedSelectionScores

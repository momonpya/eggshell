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

private def refinementCover (target : Range) (segments : Array (Nat × Range)) : Option (Array Nat) := Id.run do
  let ordered := segments.qsort fun a b =>
    a.2.first < b.2.first || (a.2.first == b.2.first && a.1 < b.1)
  let mut offset := 0
  let mut missing := target.first
  let mut selected := #[]
  while missing ≤ target.last do
    let mut best : Option (Nat × Nat) := none
    while offset < ordered.size do
      let some (index,segment) := ordered[offset]? | return none
      if missing < segment.first then break
      if missing ≤ segment.last && best.all (fun old => old.2 < segment.last) then
        best := some (index,segment.last)
      offset := offset+1
    let some (index,last) := best | return none
    selected := selected.push index
    missing := last+1
  return some selected

/-- A complete refinement can compose already offered parts. The seed plan
earns one vote per witnessed refinement and the refill retains the original
dependency closures. The frozen target list has no input to either step. -/
def refinementFirstPlan (trace : Json) (refinements : Array Range) :
    Except String (Array Range × Array Range × Json) := do
  let input ← fromJson? (α := Input) trace
  let original ← input.problem
  let captured ← input.closedRecipes original
  let aims := (hashDistinct refinements.toList).toArray
  unless aims.all Range.valid do throw "invalid observed refinement"
  let capturedRanges ← captured.mapM fun recipe => input.ranges (recipe.parts.map Fin.val)
  let mut postings : Std.HashMap Subject (Array (Nat × Range)) := {}
  for (ranges,index) in capturedRanges.zipIdx do
    for range in Synapses.Extraction.compactRanges ranges do
      if range.file?.isNone then continue
      postings := postings.insert range.subject ((postings.getD range.subject #[]).push (index,range))
  let mut recipes := captured
  let mut ranges := capturedRanges
  for aim in aims do
    let eligible := (postings.getD aim.subject #[]).filterMap fun (i,span) =>
      (span.intersection? aim).map (i,·)
    let some supporting := refinementCover aim eligible | continue
    if supporting.size < 2 then continue
    let component ← supporting.mapM fun index => do
      let some recipe := captured[index]? | throw "refinement uses an unknown captured recipe"
      return recipe
    let parts := hashDistinct (component.toList.flatMap ClosedCoverage.Recipe.parts)
    let source ← input.ranges (parts.map Fin.val)
    unless covered aim source do throw "combined closure omitted an observed original row"
    recipes := recipes.push {parts}
    ranges := ranges.push source
  let prior := ClosedCoverage.compile original recipes
  let weights := Array.replicate aims.size 1
  let entries := (List.finRange prior.offers.size).toArray
  let offers ← entries.mapM fun index => do
    let some coveredRanges := ranges[index.val]? | throw "refinement lacks an original range"
    let coveredAims := (List.finRange aims.size).filter fun aim => covered aims[aim] coveredRanges
    let covers : List (Fin weights.size) := coveredAims.map fun aim => ⟨aim.val,by simp [weights,aim.isLt]⟩
    return ({closure := prior.offers[index].closure,covers} : SharedCoverage.Offer prior.costs.size weights.size)
  let problem : SharedCoverage.Problem := {prior with costs := prior.costs,weights,offers}
  let some chosen := SharedCoverage.Deferred.VerifiedWinner.choose? problem | throw "captured fixed cost exceeds cap"
  let retained ← indices problem.offers.size (input.selected.take (input.retainedRecipes.getD input.selected.length))
  let mut filled := chosen
  for index in retained do
    if let some extended := SharedCoverage.extend? filled index then filled := extended
  let selected ← indices prior.offers.size (filled.selected.map Fin.val)
  let parts := hashDistinct (ClosedCoverage.expand original recipes selected)
  let delivered ← input.ranges (parts.map Fin.val)
  let achieved := aims.filter fun target => covered target delivered
  let available := (hashDistinct (offers.toList.flatMap (·.covers))).toArray.filterMap fun cue => aims[cue.val]?
  return (delivered,available,Json.mkObj [("aims",toJson aims.size),("assembledRecipes",toJson (recipes.size-captured.size)),
    ("aimsInOneOffer",toJson available.size),
    ("completeAims",toJson achieved.size),("refinementRecipes",toJson chosen.selected.length),
    ("keptBaselineRecipes",toJson (retained.countP filled.selected.contains)),
    ("baselineRecipes",toJson retained.length),("plannedCost",toJson (SharedCoverage.cost problem filled.selected)),
    ("originalCost",toJson (SharedCoverage.cost prior selected)),("limit",toJson problem.limit)])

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

private def Input.outcomeClasses (input : Input) : Array Nat := Id.run do
  let mut classes : Std.HashMap Original Nat := {}
  let mut result := #[]
  for (original,index) in input.originals.zipIdx do
    match original with
    | none => result := result.push index
    | some original =>
      let canonical := classes.getD original index
      classes := classes.insert original canonical
      result := result.push canonical
  return result

private def bestInOutcome {p : SharedCoverage.Problem} (prior : SharedCoverage.Selection p)
    (options : List (Fin p.offers.size)) : Option (SharedCoverage.Proposal prior) :=
  let evaluated := SharedCoverage.evaluation prior
  options.foldl (fun found index =>
    match SharedCoverage.proposalCached? prior evaluated index,found with
    | none,_ => found
    | some next,none => some next
    | some next,some incumbent => if SharedCoverage.better next incumbent then some next else found) none

private def Input.outcomeGroups (input : Input) (p : SharedCoverage.Problem)
    (recipes : Array (ClosedCoverage.Recipe p)) : Except String (Array (List Nat)) := do
  let classes := input.outcomeClasses
  recipes.mapM fun recipe => do
    let outcomes ← recipe.parts.mapM fun part => do
      let some coordinate := input.coordinates[part.val]? | throw "offer lacks an original coordinate"
      let some outcome := classes[coordinate.family]? | throw "invalid offer outcome"
      return outcome
    return hashDistinct outcomes

private def Input.publishedOutcomes (input : Input) (published : Std.HashSet Original) : Array Nat :=
  let classes := input.outcomeClasses
  (input.originals.zipIdx).filterMap fun (original,index) => do
    let original ← original
    if published.contains original then classes[index]? else none

private def firstOutcomes (p : SharedCoverage.Problem) (ownership : Array (List Nat))
    (recorded : List (Fin p.offers.size)) : Except String (SharedCoverage.Selection p × Array Nat) := do
  let some initial := SharedCoverage.empty? p | throw "captured overhead exceeds the ceiling"
  let mut current := initial
  let mut admitted : Std.HashSet Nat := {}
  let mut order := #[]
  for index in recorded do
    let some owned := ownership[index.val]? | throw "invalid captured recipe"
    let fresh := owned.filter (!admitted.contains ·)
    unless fresh.isEmpty do
      let some extended := SharedCoverage.extend? current index | throw "captured anchors do not fit"
      current := extended
      admitted := fresh.foldl (·.insert ·) admitted
      order := order ++ fresh.toArray
  return (current,order)

/-- Keep the first retained complete offer for each outcome. Within the
already selected outcomes, let each class choose one additional complete
offer per pass. Prices, ranks and the original recipes are shared with the
captured selector. The frozen answers have no input to this function. -/
def outcomeRoundPlan (trace : Json) (published : Std.HashSet Original := {}) :
    Except String (Array Range × Json) := do
  let input ← fromJson? (α := Input) trace
  let prior ← input.problem
  let recipes ← input.closedRecipes prior
  let problem := ClosedCoverage.compile prior recipes
  let recorded ← indices problem.offers.size (input.selected.take (input.retainedRecipes.getD input.selected.length))
  let ownership ← input.outcomeGroups prior recipes
  let mut buckets : Std.HashMap Nat (List (Fin problem.offers.size)) := {}
  for index in List.finRange problem.offers.size do
    let some [outcome] := ownership[index.val]? | continue
    buckets := buckets.insert outcome (index :: buckets.getD outcome [])
  let (initial,order) ← firstOutcomes problem ownership recorded
  let mut current := initial
  let anchors := current.selected
  let newlyVisible := (input.publishedOutcomes published).filter (!order.contains ·)
  let scheduled := hashDistinct (newlyVisible ++ order).toList
  let active := (scheduled.filter buckets.contains).map (fun outcome => (buckets.getD outcome []).reverse)
  let mut rounds := 0
  for _ in [:problem.offers.size] do
    let before := current.selected.length
    for options in active do
      if let some pick := bestInOutcome current options then current := pick.result
    if before == current.selected.length then break
    rounds := rounds+1
  let selectedByRounds := current.selected.length
  -- A complete connecting recipe can still use any remaining budget.
  for index in recorded do
    if let some next := SharedCoverage.extend? current index then current := next
  unless anchors.all current.selected.contains do throw "an original outcome anchor was displaced"
  let all := hashDistinct (ClosedCoverage.expand prior recipes current.selected)
  let rows ← input.ranges (all.map Fin.val)
  return (rows,Json.mkObj [("outcomes",toJson order.size),("anchors",toJson anchors.length),
    ("additionalPublishedOutcomes",toJson (hashDistinct newlyVisible.toList).length),
    ("rounds",toJson rounds),("selectedByRounds",toJson selectedByRounds),
    ("selected",toJson (current.selected.map Fin.val)),
    ("keptBaselineRecipes",toJson (recorded.countP current.selected.contains)),
    ("baselineRecipes",toJson recorded.length),("plannedCost",toJson (SharedCoverage.cost problem current.selected)),
    ("fixed",toJson problem.fixed),("limit",toJson problem.limit)])

private def completeUnit (unit : RequiredDelivery.EvidenceUnit) (ranges : Array Range) : Bool :=
  unit.alternatives.any (covered · ranges)

/-- Compare absent originals against the position of their best offer in the
original rank/cost ordering, at the fixed anchor prefix. This uses frozen
items after selection and cannot influence an offer or an anchor. -/
def outcomeAnchorAudit (trace : Json) (targets : RequiredDelivery.Frozen)
    (published : Std.HashSet Original) : Except String Json := do
  let input ← fromJson? (α := Input) trace
  let prior ← input.problem
  let recipes ← input.closedRecipes prior
  let problem := ClosedCoverage.compile prior recipes
  let recorded ← indices problem.offers.size (input.selected.take (input.retainedRecipes.getD input.selected.length))
  let recordedRanges ← input.ranges ((ClosedCoverage.expand prior recipes recorded).map Fin.val)
  let ownership ← input.outcomeGroups prior recipes
  let (anchorPlan,order) ← firstOutcomes problem ownership recorded
  let publishedOutcomes := input.publishedOutcomes published
  let inPublished := Std.HashSet.ofArray publishedOutcomes
  let relevantOutcomes := hashDistinct (order ++ publishedOutcomes).toList
  let anchors ← input.ranges ((ClosedCoverage.expand prior recipes anchorPlan.selected).map Fin.val)
  let entries := (List.finRange problem.offers.size).toArray
  let proposed ← entries.mapM fun index =>
    input.ranges ((ClosedCoverage.recipeAt prior recipes index).parts.map Fin.val)
  let evaluated := SharedCoverage.evaluation anchorPlan
  let mut ranks : Std.HashMap Nat (Array (Fin problem.offers.size × SharedCoverage.Proposal anchorPlan)) := {}
  for index in entries do
    let some [outcome] := ownership[index.val]? | continue
    if !order.contains outcome && !inPublished.contains outcome then continue
    let some proposal := SharedCoverage.proposalCached? anchorPlan evaluated index | continue
    ranks := ranks.insert outcome ((ranks.getD outcome #[]).push (index,proposal))
  let mut result := #[]
  for unit in targets.units do
    if completeUnit unit recordedRanges then continue
    let completions := entries.filter fun index =>
      completeUnit unit (anchors ++ proposed[index.val]!)
    let candidates := Std.HashSet.ofArray completions
    let admitted := completions.filter fun index =>
      (ownership[index.val]?.getD []).any order.contains
    let single := admitted.filter fun index => (ownership[index.val]?.getD []).length == 1
    let affordable := single.filter fun index => (SharedCoverage.extendCached? anchorPlan evaluated index).isSome
    let onWire := completions.filter fun index => (ownership[index.val]?.getD []).any inPublished.contains
    let mut observed := #[]
    for outcome in relevantOutcomes do
      let options := ranks.getD outcome #[]
      let chosen := options.foldl (fun found option =>
        if !candidates.contains option.1 then found else
        match found with
        | none => some option
        | some incumbent => if SharedCoverage.better option.2 incumbent.2 then some option else found) none
      let some (index,choice) := chosen | continue
      let before := options.countP (fun (other,proposal) => SharedCoverage.better proposal choice ||
        (!SharedCoverage.better choice proposal && other.val < index.val))
      observed := observed.push (Json.mkObj [("outcome",toJson outcome),("rank",toJson (before+1)),
        ("anchoredByPlan",toJson (order.contains outcome)),("displayedInActualHook",toJson (inPublished.contains outcome)),
        ("feasiblePositiveOffers",toJson options.size),("newCost",toJson (SharedCoverage.cost problem choice.result.selected))])
    result := result.push (Json.mkObj [("items",toJson unit.names),("allCompletingOffers",toJson completions.size),
      ("withAnchoredOutcome",toJson admitted.size),("singleAnchoredOutcome",toJson single.size),
      ("withPublishedOutcome",toJson onWire.size),
      ("affordableInAnchoredOutcome",toJson affordable.size),
      ("feasibleOfferRanks",toJson observed)])
  return toJson result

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

/-- Compare missing units with the actual complete recipes and both captured
budget dimensions. The expected originals are consulted only after replay. -/
def missingRecipeCosts (trace : Json) (targets : RequiredDelivery.Frozen)
    (actualMissing : Array (Array String)) : Except String Json := do
  let (offered,retained) ← retainedFootprints trace
  let input ← fromJson? (α := Input) trace
  let prior ← input.problem
  let recipes ← input.closedRecipes prior
  let p := ClosedCoverage.compile prior recipes
  let entries := (List.finRange p.offers.size).toArray
  let alternatives ← entries.mapM fun index =>
    input.ranges ((ClosedCoverage.recipeAt prior recipes index).parts.map Fin.val)
  let some empty := SharedCoverage.empty? p | throw "captured fixed cost exceeds the ceiling"
  let ids ← indices p.offers.size (input.selected.take (input.retainedRecipes.getD input.selected.length))
  let some selected := ids.foldlM (fun plan index => SharedCoverage.extend? plan index) empty |
    throw "retained recipes do not fit the captured model"
  let start := SharedCoverage.evaluation empty
  let endState := SharedCoverage.evaluation selected
  let fits := fun (cost : Nat × Nat) => cost.1 ≤ p.limit.1 && cost.2 ≤ p.limit.2
  let order := fun (chars,bytes) => max (chars*p.limit.2) (bytes*p.limit.1)
  let additional := fun index =>
    let cost := endState.afterCost index
    (cost.1-endState.beforeCost.1,cost.2-endState.beforeCost.2)
  let renderedSlack := input.renderedCost.map fun (chars,bytes) => (p.limit.1-chars,p.limit.2-bytes)
  let slackOrder : Array (Fin p.offers.size) ← if let some slack := renderedSlack then do
      let adjusted := {p with limit := (endState.beforeCost.1+slack.1,endState.beforeCost.2+slack.2)}
      let some empty := SharedCoverage.empty? adjusted | throw "captured slack lost the retained plan"
      let some retainedPlan := ids.foldlM (fun plan index => SharedCoverage.extend? plan index) empty |
        throw "retained recipes do not fit the slack comparison"
      let cached := SharedCoverage.evaluation retainedPlan
      let proposals := entries.filterMap fun index =>
        (SharedCoverage.proposalCached? retainedPlan cached index).map (index,·)
      pure ((proposals.qsort fun (a,left) (b,right) =>
        SharedCoverage.better left right ||
          (!SharedCoverage.better right left && a.val < b.val)).map Prod.fst)
    else pure #[]
  let mut gaps := #[]
  for names in actualMissing do
    let #[unit] := targets.units.filter (·.names == names) |
      throw "missing evidence is outside the frozen target set"
    let solo := entries.filter fun index => completeUnit unit alternatives[index.val]!
    let retainedCovers := completeUnit unit retained
    let joining := if retainedCovers then #[] else entries.filter fun index =>
      !ids.contains index && completeUnit unit (retained ++ alternatives[index.val]!)
    gaps := gaps.push (Json.mkObj [
      ("items",toJson names),
      ("offeredUnionCovers",toJson (completeUnit unit offered)),
      ("retainedPlanCovers",toJson retainedCovers),
      ("completeRecipes",toJson solo.size),
      ("cheapestStandalone",toJson ((solo.map start.afterCost).toList.minOn? order)),
      ("completeRecipesFit",toJson (solo.countP (fits ∘ start.afterCost))),
      ("cheapestWithRetained",toJson ((joining.map endState.afterCost).toList.minOn? order)),
      ("cheapestEstimatedAddition",toJson ((joining.map additional).toList.minOn? order)),
      ("completingRecipesFitWithRetained",toJson (joining.countP (fits ∘ endState.afterCost))),
      ("estimatedSlackCompletionRank",toJson ((slackOrder.findIdx? joining.contains).map (·+1))),
      ("positiveCompletionsPricedWithinRenderedSlack",toJson (renderedSlack.map fun slack =>
        joining.countP fun index =>
          let cost := additional index
          cost.1 ≤ slack.1 && cost.2 ≤ slack.2 && endState.afterBenefit index > endState.beforeBenefit)),
      ("positiveCompletingRecipesFitWithRetained",toJson (joining.countP fun index =>
        fits (endState.afterCost index) && endState.afterBenefit index > endState.beforeBenefit))])
  let (_,budgetWitness) ← frozenFitWitness trace targets
  return Json.mkObj [
    ("exactSelectorReplay",toJson true),
    ("retainedPlanCost",toJson (SharedCoverage.cost p selected.selected)),
    ("renderedPlanCost",toJson input.renderedCost),
    ("renderedSlack",toJson renderedSlack),
    ("positiveRecipesPricedWithinRenderedSlack",toJson slackOrder.size),
    ("firstEstimatedAdditions",toJson (slackOrder.toList.take 2 |>.map fun index => alternatives[index.val]!)),
    ("limit",toJson p.limit),
    ("estimatedFitWitness",budgetWitness),
    ("gaps",toJson gaps)]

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

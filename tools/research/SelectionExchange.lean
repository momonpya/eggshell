import Eggshell.CanonicalSource
import tools.research.RequiredDelivery
import tools.SharedCoverage

open Lean Eggshell Eggshell.Synapses Eggshell.Synapses.CanonicalSource

namespace Eggshell.Research.SelectionExchange

private structure CapturedUnit where
  family : Nat
  rows : Array (Nat × Array Nat)
  original : Array (Nat × Nat)
  unverifiedAtomic : Bool
  deriving FromJson

private def ensure (ok : Bool) (message : String) : Except String Unit :=
  unless ok do throw message

-- Any alternative suffices. Each of its rows must have at least one
-- complete immutable witness, either the row itself or a bound original.
private abbrev Routes (α : Type) := Array (Array (Array α))

private def routes (registry : Registry) (ids : Std.HashMap String Original)
    (unit : RequiredDelivery.EvidenceUnit) : Except String (Routes Range) :=
  unit.alternatives.mapM fun target => do
    let some file := target.file? | return #[#[target]]
    let some block := registry.resolve? target | throw "missing frozen file alternative"
    block.rows.mapM fun row => do
      let aliases ← row.origins.mapM fun origin => do
        let some id := ids[origin.binding.owner]? | throw "unknown original row owner"
        return Range.original id origin.binding.first origin.binding.limit
      return #[Range.mk (.file file) row.key.line row.key.line] ++ aliases

private def unitRanges (units : Array CapturedUnit) (owners : Array String) (files : Array File)
    (registry : Registry) (ids : Std.HashMap String Original) : Except String (Array (Array Range)) :=
  units.mapM fun u => do
    ensure (!u.unverifiedAtomic) "unverified atomic unit in packing audit"
    let some owner := owners[u.family]? | throw "unknown family"
    let mut result := #[]
    for (a,b) in u.original do
      let some id := ids[owner]? | throw "unknown original source"
      ensure (a < b && b ≤ id.chars) "invalid original coordinates"
      result := result.push (Range.original id a b)
    for (fi,ns) in u.rows do
      let some file := files[fi]? | throw "unknown file"
      for n in ns do
        ensure (registry.atoms.contains ⟨file,n⟩) "offered file row lacks a saved original"
        result := result.push ⟨.file file,n,n⟩
    return result

-- Partition each required range on actual offer boundaries. Thus two
-- partial original fragments can jointly satisfy a requirement, but a gap
-- or a different immutable subject cannot do so.
private def atomize (goals : Array (Routes Range)) (units : Array (Array Range)) :
    Array (Routes Nat) × Array Nat := Id.run do
  let spans := hashDistinct units.flatten.toList
  let requested := hashDistinct goals.flatten.flatten.flatten.toList
  let mut cells : Std.HashMap Range Nat := {}
  let mut masks : Std.HashMap Range Nat := {}
  for r in requested do
    let mut cuts := #[r.first,r.last+1]
    for s in spans do
      if r.subject == s.subject && r.first ≤ s.last && s.first ≤ r.last then
        cuts := (cuts.push (max r.first s.first)).push ((min r.last s.last)+1)
    let sorted := (hashDistinct cuts.toList).toArray.qsortOrd
    let mut mask := 0
    for i in [1:sorted.size] do
      let cell := {r with first := sorted[i-1]!,last := sorted[i]!-1}
      let bit := cells.getD cell (1 <<< cells.size)
      cells := cells.insert cell bit
      mask := mask ||| bit
    masks := masks.insert r mask
  let atoms := cells.toArray
  let body := units.map fun parts => atoms.foldl (fun mask (cell,bit) =>
    if parts.any (·.contains cell) then mask ||| bit else mask) 0
  return (goals.map (·.map (·.map (·.map (fun r => masks.getD r 0)))),body)

private def satisfied (routes : Routes Nat) (body : Nat) : Bool :=
  routes.any fun required => required.all fun ways => ways.any fun mask => mask != 0 && body &&& mask == mask

-- Dropping an offer cannot make an unfulfilled requirement attainable by
-- adding a candidate which fails even alongside the entire original body.
private theorem largerBody (need : Routes Nat) {small large : Nat}
    (inside : large &&& small = small) (present : satisfied need small = true) :
    satisfied need large = true := by
  simp only [satisfied, Array.any_eq_true', Array.all_eq_true', Bool.and_eq_true, beq_iff_eq] at *
  obtain ⟨chosen,hchosen,rows⟩ := present
  refine ⟨chosen,hchosen,fun row hrow => ?_⟩
  obtain ⟨mask,hmask,nonempty,full⟩ := rows row hrow
  refine ⟨mask,hmask,nonempty,?_⟩
  calc large &&& mask = large &&& (small &&& mask) := congrArg (large &&& ·) full.symm
       _ = (large &&& small) &&& mask := (Nat.and_assoc ..).symm
       _ = mask := by rw [inside,full]

private theorem noRecoveryByDropping (need : Routes Nat) {prior base extra : Nat}
    (inside : base &&& prior = prior) (absent : satisfied need (base ||| extra) = false) :
    satisfied need (prior ||| extra) = false := by
  apply Bool.eq_false_iff.mpr
  intro recovered
  have inclusion : (base ||| extra) &&& (prior ||| extra) = prior ||| extra := by
    rw [← Nat.or_and_distrib_right, inside]
  have := largerBody need inclusion recovered
  simp [absent] at this

private structure Offer where
  nodes : Array Nat
  cues : Array Nat
  body : Nat
  deriving Inhabited

private structure Paid where
  nodes : Std.HashSet Nat := {}
  cues : Std.HashSet Nat := {}
  charge : Nat × Nat
  value : Nat := 0
  body : Nat := 0

private def insert (costs : Array (Nat × Nat)) (weights : Array Nat) (paid : Paid) (offer : Offer) : Paid := Id.run do
  let mut next := {paid with body := paid.body ||| offer.body}
  for n in offer.nodes do
    if !next.nodes.contains n then
      let (c,b) := costs[n]!
      next := {next with nodes := next.nodes.insert n,charge := (next.charge.1+c,next.charge.2+b)}
  for id in offer.cues do
    if !next.cues.contains id then next := {next with cues := next.cues.insert id,value := next.value+weights[id]!}
  return next

private structure Swap where
  remove : Option Nat
  add : Nat
  charge : Nat × Nat
  value : Nat
  deriving ToJson

private def bounded (n : Nat) (indices : Array Nat) : Except String (List (Fin n)) :=
  indices.toList.mapM fun i => if h : i < n then pure ⟨i,h⟩ else throw "out-of-domain recipe index"

private def exchanged (selected : Array Nat) (swap : Swap) : Array Nat :=
  (selected.filter (fun i => some i != swap.remove)).push swap.add

-- Each accepted move fits both limits and preserves every already complete
-- requirement. The input to this diagnostic is revealed only after selection.
private def exchanges (costs : Array (Nat × Nat)) (weights : Array Nat)
    (offers : Array Offer) (needs : Array (Routes Nat)) (fits : Nat × Nat → Bool)
    (applySet : Array Nat → Paid) (selected : Array Nat) (base : Paid) :
    Except String (Array Nat × Array (Option Swap)) := do
  let keep := needs.filter (satisfied · base.body)
  if keep.size == needs.size then return (Array.replicate needs.size 0, Array.replicate needs.size none)
  let selectedIds := Std.HashSet.ofArray selected
  let interesting := offers.zipIdx.filter fun (offer,i) => !selectedIds.contains i &&
    needs.any fun need => !satisfied need base.body && satisfied need (base.body ||| offer.body)
  let mut best : Array (Option Swap) := Array.replicate needs.size none
  let mut counts := Array.replicate needs.size 0
  for drop in #[none] ++ selected.map some do
    let prior := if let some i := drop then applySet (selected.filter (· != i)) else base
    ensure (base.body &&& prior.body == prior.body) "removal introduced new evidence"
    for (offer,id) in interesting do
      let mask := prior.body ||| offer.body
      if !keep.all (satisfied · mask) then continue
      let next := insert costs weights prior offer
      if !fits next.charge then continue
      for i in [:needs.size] do
        if satisfied needs[i]! base.body || !satisfied needs[i]! mask then continue
        counts := counts.modify i (·+1)
        if (best[i]!).all (fun w => w.value < next.value || (w.value == next.value &&
            (next.charge.1 < w.charge.1 || (next.charge.1 == w.charge.1 && next.charge.2 < w.charge.2)))) then
          best := best.set! i (some ⟨drop,id,next.charge,next.value⟩)
  return (counts,best)

def audit (plan : Json) (registry : Registry) (ids : Std.HashMap String Original)
    (frozen : RequiredDelivery.Frozen) : Except String Json := do
  let units ← plan.getObjValAs? (Array CapturedUnit) "units"
  let ranges ← unitRanges units (← plan.getObjValAs? _ "owners") (← plan.getObjValAs? _ "files") registry ids
  let (needs,body) := atomize (← frozen.units.mapM (routes registry ids)) ranges
  let fixed ← plan.getObjValAs? (Nat × Nat) "fixed"
  let limit ← plan.getObjValAs? (Nat × Nat) "limit"
  let costs ← plan.getObjValAs? (Array (Nat × Nat)) "costs"
  let weights ← (← plan.getObjValAs? (Array String) "weights").mapM fun w => do
    let some value := w.toNat? | throw "invalid weight"
    pure value
  let raw ← plan.getObjValAs? (Array (Array Nat × Array Nat)) "offers"
  ensure (raw.size == units.size) "base offers differ from units"
  let recipes ← plan.getObjValAs? (Array (Array Nat × Array Nat)) "recipes"
  let offers ← recipes.mapM fun (parts,bonus) => do
    let mut nodes := #[]
    let mut cues := bonus
    let mut mask := 0
    for index in parts do
      let some (ns,cs) := raw[index]? | throw "recipe with foreign offer"
      nodes := nodes ++ ns
      cues := cues ++ cs
      mask := mask ||| body[index]!
    ensure (nodes.all (· < costs.size) && cues.all (· < weights.size)) "foreign cue or cost"
    return ({nodes := (hashDistinct nodes.toList).toArray,cues := (hashDistinct cues.toList).toArray,body := mask} : Offer)
  let selected ← plan.getObjValAs? (Array Nat) "selected"
  ensure (selected.all (· < offers.size) && (hashDistinct selected.toList).length == selected.size) "invalid winners"
  let verifiedOffers ← offers.mapM fun offer => do
    return (⟨← bounded costs.size offer.nodes, ← bounded weights.size offer.cues⟩ : SharedCoverage.Offer costs.size weights.size)
  let problem : SharedCoverage.Problem := {costs,weights,offers := verifiedOffers,fixed,limit}
  let some replay := SharedCoverage.choose? problem | throw "reference selector could not reproduce the choice"
  ensure (replay.selected.map Fin.val == selected.toList) "reference selector returned different winners"
  let applySet := fun (winners : Array Nat) => winners.foldl (fun state i => insert costs weights state offers[i]!)
    ({charge := fixed} : Paid)
  let base := applySet selected
  ensure (SharedCoverage.cost problem replay.selected == base.charge && SharedCoverage.benefit problem replay.selected == base.value)
    "replayed cost or value differs"
  let fits := fun (c : Nat × Nat) => c.1 ≤ limit.1 && c.2 ≤ limit.2
  ensure (fits base.charge) "captured winners exceed their planning budget"
  let domain := offers.foldl (fun mask offer => mask ||| offer.body) 0
  let search := exchanges costs weights offers needs fits applySet
  let (counts,best) ← search selected base
  for swap in best.filterMap id do
    let choice ← bounded problem.offers.size ((selected.filter (fun id => some id != swap.remove)).push swap.add)
    ensure (SharedCoverage.cost problem choice == swap.charge && SharedCoverage.benefit problem choice == swap.value)
      "exchange witness differs from reference cost or value"
  let sourceRanges := fun (i : Nat) =>
    Extraction.compactRanges (recipes[i]!.1.flatMap fun part => ranges[part]!)
  let describe := fun (swap : Swap) => Json.mkObj [
    ("add",toJson swap.add),("remove",toJson swap.remove),("charge",toJson swap.charge),
    ("addedRanges",toJson (sourceRanges swap.add)),("removedRanges",toJson (swap.remove.map sourceRanges)),
    ("value",toJson (toString swap.value)),("strictlyLower",toJson (decide (swap.value < base.value))),
    ("lossMillionths",toJson ((base.value - swap.value)*1000000/base.value))]
  let mut winners := selected
  let mut current := base
  let mut moves := #[]
  let mut options := best
  for _ in [:needs.size] do
    let mut next : Option (Swap × Nat) := none
    for swap in options.filterMap id do
      let other := applySet (exchanged winners swap)
      let count := (needs.filter (satisfied · other.body)).size
      if next.all (fun (old,n) => n < count || (n == count && old.value < swap.value)) then
        next := some (swap,count)
    let some (swap,count) := next | break
    let before := current
    winners := exchanged winners swap
    current := applySet winners
    ensure ((hashDistinct winners.toList).length == winners.size) "repeated recipe in joint plan"
    let indices ← bounded problem.offers.size winners
    ensure (current.charge == SharedCoverage.cost problem indices && current.value == SharedCoverage.benefit problem indices &&
      fits current.charge && (needs.filter (satisfied · before.body)).size < count &&
      needs.all (fun n => !satisfied n before.body || satisfied n current.body)) "invalid joint exchange"
    moves := moves.push (describe swap)
    options := (← search winners current).2
  let joint := Json.mkObj [("moves",toJson moves),("winners",toJson winners),("charge",toJson current.charge),
    ("value",toJson (toString current.value)),("complete",toJson ((needs.zip frozen.units).filterMap fun (need,unit) =>
      if satisfied need current.body then some unit.names else none))]
  let items := (needs.zip frozen.units).zipIdx.map fun ((need,unit),i) => Json.mkObj [
    ("names",toJson unit.names),("offered",toJson (satisfied need domain)),
    ("chosen",toJson (satisfied need base.body)),("feasibleSingleExchanges",toJson counts[i]!),
    ("bestExchange",toJson ((best[i]!).map describe))]
  return Json.mkObj [("exactWinnerReplay",toJson true),("offers",toJson offers.size),("selected",toJson selected.size),
    ("planningLimit",toJson limit),("plannedCost",toJson base.charge),("plannedValue",toJson (toString base.value)),("items",toJson items),("joint",joint)]

end Eggshell.Research.SelectionExchange

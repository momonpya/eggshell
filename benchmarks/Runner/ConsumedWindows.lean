module
public import Eggshell.Retrieval.Synapses.SynapseTransport
public import Eggshell.Retrieval.SearchRank

@[expose] public section
namespace Eggshell.Synapses.ConsumedWindows
open Lean DB

/-- Positions in the producer's and consumer's original focus directories. -/
structure Link where
  producer : String
  consumer : String
  fromSlot : Nat
  toSlot : Nat
  deriving BEq, Hashable, ToJson, FromJson

def directory (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO System.FilePath := do
  return (← Sidecar.locate source storage).directory / "consumed-windows" /
    ((source.head.root.map (·.checksum)).getD "empty")

def authority (source : PageMap.Snapshot) := "consumed-windows:" ++ source.head.identity

def openAt? (source : PageMap.Snapshot) : IO (Option PageMap.Snapshot) := do
  for storage in [Sidecar.Storage.database,.user] do
    let some index ← PageMap.open? (← directory source storage) | continue
    if index.head.authority == authority source &&
      (← index.get "source") == some (toJson source.head).compress.toUTF8 then return some index
  return none

def choose (capacity : Nat) (existing linked : List Nat) : List Nat :=
  SearchRank.select capacity existing.length [] (SearchRank.fused [linked,existing])

theorem choose_within_budget (n : Nat) (existing linked : List Nat) :
    (choose n existing linked).length ≤ existing.length :=
  SearchRank.selected_within_budget ..

structure Review where
  indices : Nat := 0
  facts : Nat := 0
  links : Nat := 0
  activated : Nat := 0
  changed : Nat := 0
  novel : Nat := 0
  deriving ToJson

abbrev Focus := List (Value × List Nat)

/-- Spend the existing focus budget on consumer result windows reached
from a currently focused producer window through an admitted fact. -/
def refine (sources : Array Recommend.Prepared) (plan : Transport.Plan)
    (focus : Focus) : IO (Focus × Review) := do
  let mut ranks : Std.HashMap (String × Nat) Nat := {}
  for ((owner,slots),ownerRank) in focus.zipIdx do
    let key := Persistence.selectionKey owner
    for (slot,slotRank) in slots.zipIdx do
      ranks := ranks.insert (key,slot) (ownerRank+slotRank)
  let mut scores : Std.HashMap String (Std.HashMap Nat Nat) := {}
  let mut review : Review := {}
  for (source,result) in sources.zip plan.results do
    let some index ← openAt? source.source | continue
    review := {review with indices := review.indices+1}
    let mut seen : Std.HashSet String := {}
    for offer in result.admitted do
      let .consumed _ := offer.fact | continue
      if seen.contains offer.identity then continue
      seen := seen.insert offer.identity
      review := {review with facts := review.facts+1}
      let some bytes ← index.get offer.identity | continue
      let some raw := String.fromUTF8? bytes | throw (IO.userError "invalid alignment posting")
      let links ← IO.ofExcept (Json.parse raw >>= fromJson? (α := Array Link))
      review := {review with links := review.links+links.size}
      for link in links do
        let some rank := ranks[(link.producer,link.fromSlot)]? | continue
        let slots := scores.getD link.consumer {}
        let score := rank+offer.priority
        scores := scores.insert link.consumer (slots.insert link.toSlot (min score (slots.getD link.toSlot score)))
        review := {review with activated := review.activated+1}
  let mut revised := #[]
  for (owner,existing) in focus do
    let key := Persistence.selectionKey owner
    if let some slots := scores[key]? then
      if let some edge := plan.owners.find? (·.document.owner == key) then
        let size := max 1 (((edge.document.workText.getD "").length+1+(edge.document.source.getD "").length+383)/384)
        let order := slots.toArray.qsort fun a b => a.2 < b.2 || (a.2 == b.2 && a.1 < b.1)
        let next := choose size existing (order.map Prod.fst).toList
        if existing != next then
          review := {review with changed := review.changed+1,novel := review.novel+(next.filter (!existing.contains ·)).length}
        revised := revised.push (owner,next)
        continue
    revised := revised.push (owner,existing)
  return (revised.toList,review)
end Eggshell.Synapses.ConsumedWindows

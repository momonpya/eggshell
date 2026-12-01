module
public import Eggshell.ObservedBlockOffers

@[expose] public section
namespace Eggshell.Synapses.ConsumerAliasRows
open CanonicalSource Lean DB

def directory (source : PageMap.Snapshot) (storage : Sidecar.Storage) : IO System.FilePath := do
  return (← Sidecar.locate source storage).directory / "consumer-original-rows" /
    (source.head.root.map (·.checksum)).getD "empty"

def authority (source : PageMap.Snapshot) := "consumer-original-rows:" ++ source.head.identity

def openAt? (source : PageMap.Snapshot) : IO (Option PageMap.Snapshot) := do
  for storage in [Sidecar.Storage.database,.user] do
    let some table ← PageMap.open? (← directory source storage) | continue
    if table.head.authority == authority source &&
        (← table.get "source") == some (toJson source.head).compress.toUTF8 then return some table
  return none

/-- The edge chooses a recorded consumer. Additional rows must have a
canonical origin among already admitted owners in the same database. -/
def collect (sources : Array Recommend.Prepared) (plan : Transport.Plan) (owners : ObservedBlocks.Owners) :
    IO (Array StoredRow) := do
  let mut parts := #[]
  for (db,result) in sources.zip plan.results do
    let some table ← openAt? db.source | continue
    let some cache := db.canonical | continue
    let mut consumers : Std.HashSet Occurrence := {}
    for offer in result.admitted do
      if let .consumed e := offer.fact then consumers := consumers.insert e.consumer
    let mut keys : Std.HashSet Key := {}
    for occurrence in consumers do
      let some data ← table.get (Index.contentKey occurrence) | continue
      let some raw := String.fromUTF8? data | throw (IO.userError "invalid consumer row posting")
      let rows ← IO.ofExcept (Json.parse raw >>= fromJson? (α := Array Key))
      for key in rows do keys := keys.insert key
    for key in keys do
      let some atom := cache.registry.atoms[key]? | throw (IO.userError "missing canonical payload")
      if atom.origins.any (fun o => consumers.contains o.occurrence) then continue
      let eligible := atom.origins.toArray.filter fun o =>
        o.binding.database == db.source.head.identity &&
          (owners[(o.binding.database,o.binding.owner)]?).any (fun owner =>
            owner.work == o.binding.work && owner.files.contains key.file)
      if let some origin := (eligible.qsort fun a b => (toJson a).compress < (toJson b).compress)[0]? then
        parts := parts.push ⟨key,atom.code,#[origin]⟩
  return ← IO.ofExcept (Delivery.merge parts)

end Eggshell.Synapses.ConsumerAliasRows

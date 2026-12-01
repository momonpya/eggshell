module
public import Eggshell.ObservedBlockOffers

@[expose] public section
namespace Eggshell.Synapses.ConsumerAliasRows
open CanonicalSource Lean DB

inductive Channel where
  | alias | middle | operation | operationUse
  deriving BEq

def Channel.name : Channel → String
  | .alias => "consumer-original-rows"
  | .middle => "middle-observed-rows"
  | .operation => "observed-operation-sites"
  | .operationUse => "observed-operation-uses"

def directory (source : PageMap.Snapshot) (storage : Sidecar.Storage) (channel := Channel.alias) : IO System.FilePath := do
  return (← Sidecar.locate source storage).directory / channel.name /
    (source.head.root.map (·.checksum)).getD "empty"

def authority (source : PageMap.Snapshot) (channel := Channel.alias) := channel.name ++ ":" ++ source.head.identity

structure RowPage where
  file : File
  page : Nat
  offsets : Array (Fin 128)

instance : ToJson RowPage := ⟨fun p => toJson (p.file,p.page,p.offsets.map Fin.val)⟩

instance : FromJson RowPage := ⟨fun value => do
  let (file,page,ns) ← fromJson? (α := File × Nat × Array Nat) value
  let offsets ← ns.mapM fun n => do
    if h : n < 128 then pure (⟨n,h⟩ : Fin 128) else throw "consumer offset outside page"
  return ⟨file,page,offsets⟩⟩

def lineAt (page : Nat) (offset : Fin 128) := page*128+offset.val

theorem lineAt_position (n : Nat) :
    lineAt (n/128) ⟨n%128,Nat.mod_lt n (by decide)⟩ = n := by
  change n/128*128+n%128 = n
  simpa only [Nat.mul_comm, Nat.add_comm] using Nat.mod_add_div n 128

def pages (keys : Std.HashSet Key) : Array RowPage := Id.run do
  let mut grouped : Std.HashMap (File × Nat) (Array (Fin 128)) := {}
  for key in keys do
    let block := (key.file,key.line/128)
    let offset : Fin 128 := ⟨key.line%128,Nat.mod_lt _ (by decide)⟩
    grouped := grouped.insert block ((grouped.getD block #[]).push offset)
  return grouped.toArray.map fun ((file,page),offsets) => ⟨file,page,offsets.qsortOrd⟩

def openAt? (source : PageMap.Snapshot) (channel := Channel.alias) : IO (Option PageMap.Snapshot) := do
  for storage in [Sidecar.Storage.database,.user] do
    let some table ← PageMap.open? (← directory source storage channel) | continue
    if table.head.authority == authority source channel &&
        (← table.get "source") == some (toJson source.head).compress.toUTF8 then return some table
  return none

/-- The edge chooses a recorded consumer. Additional rows must have a
canonical origin among already admitted owners in the same database. -/
def collect (sources : Array Recommend.Prepared) (plan : Transport.Plan) (owners : ObservedBlocks.Owners)
    (channel := Channel.alias) :
    IO (Array StoredRow) := do
  let mut parts := #[]
  for (db,result) in sources.zip plan.results do
    let some table ← openAt? db.source channel | continue
    let some cache := db.canonical | continue
    let mut consumers : Std.HashSet Occurrence := {}
    for offer in result.admitted do
      if let .consumed e := offer.fact then consumers := consumers.insert e.consumer
    let mut keys : Std.HashSet Key := {}
    for occurrence in consumers do
      let stem := Index.contentKey occurrence
      keys ← table.foldRange ⟨stem ++ ":",stem ++ ";"⟩ (fun found (_,value) => do
        let some data := value | return found
        let page ← Index.decode (α := RowPage) data
        return page.offsets.foldl (fun acc offset => acc.insert ⟨page.file,lineAt page.page offset⟩) found) keys
    for key in keys do
      let some atom := cache.registry.atoms[key]? | throw (IO.userError "missing canonical payload")
      if channel == .alias && atom.origins.any (fun o => consumers.contains o.occurrence) then continue
      let eligible := atom.origins.toArray.filter fun o =>
        o.binding.database == db.source.head.identity &&
          (owners[(o.binding.database,o.binding.owner)]?).any (fun owner =>
            owner.work == o.binding.work && owner.files.contains key.file)
      if let some origin := (eligible.qsort fun a b => (toJson a).compress < (toJson b).compress)[0]? then
        parts := parts.push ⟨key,atom.code,#[origin]⟩
  return ← IO.ofExcept (Delivery.merge parts)

end Eggshell.Synapses.ConsumerAliasRows

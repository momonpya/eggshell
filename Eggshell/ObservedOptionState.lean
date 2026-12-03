module
public import Eggshell.ConsumerAliasRows
public import Eggshell.CrossCaseContrast

@[expose] public section
namespace Eggshell.Synapses.ObservedOptionState
open Lean DB CanonicalSource

abbrev Spelling := List String

structure Passage where
  file : File
  first : Nat
  last : Nat
  deriving BEq, Hashable, ToJson, FromJson

def Passage.lines (p : Passage) := List.range' p.first (p.last-p.first+1)

/-- A hole or an inadmissible original discards the entire proposed passage. -/
def gather (row : Nat → Option StoredRow) : List Nat → Option (List StoredRow)
  | [] => some []
  | n :: ns => do return (← row n) :: (← gather row ns)

def Passage.witnessed? (p : Passage) (row : Nat → Option StoredRow) : Option (List StoredRow) :=
  if p.first ≤ p.last && p.last-p.first < 32 then gather row p.lines else none

private theorem gather_length (row : Nat → Option StoredRow) (ns : List Nat) (rows : List StoredRow)
    (found : gather row ns = some rows) : rows.length = ns.length := by
  induction ns generalizing rows with
  | nil => simp_all [gather]
  | cons n ns ih =>
    cases h : row n <;> cases tail : gather row ns <;> simp_all [gather]
    subst rows
    simp_all

theorem witnessed_all (p : Passage) (row : Nat → Option StoredRow) (rows : List StoredRow)
    (found : p.witnessed? row = some rows) : rows.length = p.lines.length := by
  unfold Passage.witnessed? at found
  split at found
  · exact gather_length _ _ _ found
  · contradiction

def directory (db : PageMap.Snapshot) (storage : Sidecar.Storage) : IO System.FilePath := do
  return (← Sidecar.locate db storage).directory / "observed-option-state" /
    (db.head.root.map (·.checksum)).getD "empty"

def authority (db : PageMap.Snapshot) := "observed-option-state:" ++ db.head.identity

def get? [FromJson α] [ToJson α] (table : PageMap.Snapshot) (key : String) : IO (Option α) := do
  let some bytes ← table.get key | return none
  return some (← Index.decode bytes)

structure Selected where
  rows : Array StoredRow := #[]
  explicitOptions : Nat := 0
  inferredOptions : Nat := 0
  passages : Nat := 0

def collect (sources : Array Recommend.Prepared) (owners : ObservedBlocks.Owners)
    (question : String) : IO Selected := do
  let explicit := QueryLiterals.query question
  let phrases := CrossCaseContrast.cues question
  let mut result : Selected := {}
  for db in sources do
    let some cache := db.canonical | continue
    let mut index : Option PageMap.Snapshot := none
    for storage in [Sidecar.Storage.database,.user] do
      let some table ← PageMap.open? (← directory db.source storage) | continue
      if table.head.authority == authority db.source &&
          (← table.get "source") == some (toJson db.source.head).compress.toUTF8 then
        index := some table
        break
    let some table := index | continue
    let mut terms := explicit
    if terms.isEmpty then
      for cue in phrases do
        if let some option ← get? (α := Spelling) table ("cue:" ++ Index.contentKey cue) then
          unless terms.contains option do terms := option :: terms
      result := {result with inferredOptions := result.inferredOptions+terms.length}
    else result := {result with explicitOptions := result.explicitOptions+explicit.length}
    let mut seen : Std.HashSet Passage := {}
    for term in terms do
      let some hits ← get? (α := Array Passage) table ("option:" ++ Index.contentKey term) | continue
      for p in hits do
        if seen.contains p then continue
        seen := seen.insert p
        unless 0 < p.first && p.first ≤ p.last && p.last-p.first < 32 do continue
        let registry ← cache.registryFor #[⟨.file p.file,p.first,p.last⟩]
        let found := p.witnessed? fun n => do
          let key : Key := ⟨p.file,n⟩
          let atom ← registry.atoms[key]?
          let eligible := atom.origins.toArray.filter fun o => o.binding.database == db.source.head.identity &&
            owners[(o.binding.database,o.binding.owner)]?.any fun owner =>
              owner.work == o.binding.work && owner.files.contains p.file
          let origin ← (eligible.qsort fun a b => (toJson a).compress < (toJson b).compress)[0]?
          return ⟨key,atom.code,#[origin]⟩
        if let some checked := found then
          result := {result with rows := result.rows ++ checked.toArray, passages := result.passages+1}
  return {result with rows := ← IO.ofExcept (Delivery.merge result.rows)}

end Eggshell.Synapses.ObservedOptionState

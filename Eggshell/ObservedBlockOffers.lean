module
public import Eggshell.SynapseTransport
public import tools.QueryLiterals
@[expose] public section

namespace Eggshell.Synapses.ObservedBlocks
open CanonicalSource

structure Fragment where
  owner : String
  first : Nat
  limit : Nat
  text : String

structure Owner where
  work : String
  files : Array File
  provenance : List SourceEvidence.Record

abbrev Owners := Std.HashMap (String × String) Owner

structure Offers where
  literals : Array (Array StoredRow) := #[]
  citations : Array (Array StoredRow) := #[]
  visible : Nat := 0
  linkedAnswers : Nat := 0
  incompleteAnswers : Nat := 0

/-- Only a row with the same bytes and a binding inside the actual transported
fragment can open another source block. Printed paths and locators supply no
such witness. All positions are offsets in the original stored scalar. -/
def shownRows (registry : Registry) (database : String) (owners : Owners)
    (fragments : Array Fragment) (shared : Array StoredRow) : Std.HashSet Key := Id.run do
  let mut seen : Std.HashSet Key := {}
  for row in shared do
    if row.origins.any (fun o => o.binding.database == database) then seen := seen.insert row.key
  for part in fragments do
    let some owner := owners[(database,part.owner)]? | continue
    for line in part.text.splitOn "\n" do
      let some (number,code) := Extraction.numbered line | continue
      for file in owner.files do
        let key : Key := ⟨file,number⟩
        let some atom := registry.atoms[key]? | continue
        if atom.code == code && atom.origins.any (fun o => o.binding.database == database &&
            o.binding.owner == part.owner && o.binding.work == owner.work &&
            part.first ≤ o.binding.first && o.binding.limit ≤ part.limit) then
          seen := seen.insert key
  return seen

/-- All emitted rows must resolve on this pinned publication and have an
origin among the eligible Work owners in the same DB and file lineage. -/
def expand (cache : Cache.Ready) (owners : Owners) (seen : Std.HashSet Key)
    (hints : Array Range) (deadline : Nat) : IO (Array (Array StoredRow)) := do
  let mut found : Std.HashSet Range := {}
  let mut groups := #[]
  for hint in hints do
    if (← IO.monoMsNow) ≥ deadline then break
    let some file := hint.file? | continue
    for (lo,hi) in ← cache.blocks.enclosing file hint.first hint.last do
      let range := Range.mk (.file file) lo hi
      if found.contains range then continue
      found := found.insert range
      let some witness := cache.registry.resolve? range | continue
      let mut additions := #[]
      let mut complete := true
      for row in witness.rows do
        if seen.contains row.key then continue
        let origins := row.origins.filter fun o =>
          o.binding.database == cache.metadata.source.identity &&
          owners[(o.binding.database,o.binding.owner)]?.any (fun owner =>
            owner.work == o.binding.work && owner.files.contains file)
        if origins.isEmpty then
          complete := false
          break
        additions := additions.push {row with origins}
      if complete && !additions.isEmpty then groups := groups.push additions
  return groups

def gather (sources : Array Recommend.Prepared) (owners : Owners) (answers : List String)
    (fragments : Array Fragment) (shared : Array StoredRow) (question : String) (deadline : Nat) :
    IO Offers := do
  let literals := QueryLiterals.query question
  let mut offers : Offers := {}
  for source in sources do
    if (← IO.monoMsNow) ≥ deadline then break
    let some cache := source.canonical | continue
    let db := source.source.head.identity
    let seen := shownRows cache.registry db owners fragments shared
    if seen.isEmpty then continue
    offers := {offers with visible := offers.visible+seen.size}
    let visible := seen.toArray.map fun key => Range.mk (.file key.file) key.line key.line
    let literalHints := seen.toArray.filterMap fun key => do
      guard (!literals.isEmpty)
      let row ← cache.registry.atoms[key]?
      guard ((QueryLiterals.identifiers row.code).any (fun name => literals.any (fun q => QueryLiterals.suffix q name)))
      return Range.mk (.file key.file) key.line key.line
    let direct ← expand cache owners seen literalHints deadline
    offers := {offers with literals := offers.literals ++ direct}
    let some index := source.shared | continue
    let mut hints : Std.HashSet Range := {}
    for answer in answers do
      if (← IO.monoMsNow) ≥ deadline then break
      let result ← index.lookup (.answer db answer) 8192 deadline (some (8*1024*1024))
      if !result.complete then
        offers := {offers with incompleteAnswers := offers.incompleteAnswers+1}
        continue
      let supports := result.facts.filterMap fun | .supports s => some s | _ => none
      unless supports.any (fun s => visible.any (fun row => (s.source.intersection? row).isSome)) do continue
      offers := {offers with linkedAnswers := offers.linkedAnswers+1}
      for s in supports do
        if s.cited.file?.isSome && !visible.any (fun row => (s.cited.intersection? row).isSome) then
          hints := hints.insert s.cited
    let cited ← expand cache owners seen hints.toArray deadline
    offers := {offers with citations := offers.citations ++ cited}
  return offers

end Eggshell.Synapses.ObservedBlocks

module
public import Eggshell.Retrieval.ObservedBlockOffers
@[expose] public section
namespace Eggshell.Synapses.AnchoredCitations
open CanonicalSource ObservedBlocks

/-- A row already grounded in this packet needs no more bytes. -/
def unshown (seen : Std.HashSet Key) (rows : Array StoredRow) : Array StoredRow :=
  rows.filter fun r => !seen.contains r.key

theorem covered_by_completion (seen : Std.HashSet Key) (rows : Array StoredRow) (row : StoredRow)
    (member : row ∈ rows) : seen.contains row.key = true ∨ row ∈ unshown seen rows := by
  by_cases present : seen.contains row.key = true
  · exact Or.inl present
  · exact Or.inr (by simp [unshown, member, present])

structure Offer where
  tier : Nat
  rank : Nat
  block : UsedBlock

def prefer (a b : Offer) : Bool :=
  if a.tier != b.tier then a.tier < b.tier
  else if a.rank != b.rank then a.rank < b.rank
  else if a.block.chars != b.block.chars then a.block.chars < b.block.chars
  else a.block.order < b.block.order

/-- All members of a completion have the file identity, occurrence, Work and
original coordinates of an actual support edge from this publication. -/
def rowsFor (registry : Registry) (database : String) (owners : Owners)
    (support : Support) : Option (Array StoredRow) := do
  let file ← support.source.file?
  let bound := support.binding
  let owner ← owners[(database,bound.owner)]?
  guard (support.claim.database == database && bound.database == database &&
    owner.work == bound.work && owner.files.contains file)
  let block ← registry.resolve? support.source
  block.rows.mapM fun row => do
    let origin ← row.origins.find? fun o => o.occurrence == support.read.occurrence &&
      o.binding.database == database && o.binding.owner == bound.owner && o.binding.work == bound.work &&
      bound.first ≤ o.binding.first && o.binding.limit ≤ bound.limit
    return {row with origins := #[origin]}

/-- Project one complete answer posting. Cells for the same citation can be
spread over several observations. A gap in the cited interval prevents an offer. -/
def fromAnswer (registry : Registry) (database answer : String) (rank : Nat)
    (owners : Owners) (seen : Std.HashSet Key) (supports : Array Support) : Array Offer := Id.run do
  let mut byRange : Std.HashMap Range (Std.HashMap Key StoredRow) := {}
  let mut claims : Std.HashMap Range (Std.HashSet Claim) := {}
  let mut anchors : Std.HashSet Claim := {}
  for s in supports do
    unless s.claim.answer == answer do continue
    let some rows := rowsFor registry database owners s | continue
    let mut covered := byRange.getD s.cited {}
    for row in rows do
      if seen.contains row.key then anchors := anchors.insert s.claim
      if !covered.contains row.key then covered := covered.insert row.key row
    byRange := byRange.insert s.cited covered
    claims := claims.insert s.cited ((claims.getD s.cited {}).insert s.claim)
  if anchors.isEmpty then return #[]
  let mut offers := #[]
  for (cited,cell) in byRange do
    unless cell.size == cited.last+1-cited.first do continue
    let rows := orderFileRows (cell.toArray.map Prod.snd)
    let missing := unshown seen rows
    if missing.isEmpty then continue
    let tier := if missing.size < rows.size then 0
      else if (claims.getD cited {}).any anchors.contains then 1 else 2
    let part : Delivery.Part := {rows := missing}
    let block : UsedBlock := ⟨missing,0,false,part.render.length,(Lean.toJson (database,cited)).compress⟩
    offers := offers.push ⟨tier,rank,block⟩
  return offers

structure Proposals where
  ranked : Array Offer := #[]
  queries : Nat := 0
  facts : Nat := 0
  complete : Bool := true

def collect (sources : Array Recommend.Prepared) (owners : Owners) (answers : List String)
    (fragments : Array Fragment) (shared : Array StoredRow) (postings : AnswerPostings)
    (deadline : Nat) : IO Proposals := do
  let mut result : Proposals := {}
  for source in sources do
    let some cache := source.canonical | continue
    let some index := source.shared | continue
    let database := source.source.head.identity
    let seen ← shownRowsAt cache database owners fragments shared
    if seen.isEmpty then continue
    for (answer,rank) in answers.zipIdx do
      if (← IO.monoMsNow) ≥ deadline then return {result with complete := false}
      let some supports := postings[(database,index.index.head.root.map (·.checksum),answer)]?
        | result := {result with complete := false}; continue
      let registry ← cache.registryFor (supports.map (·.source))
      let offers := fromAnswer registry database answer rank owners seen supports
      result := {result with ranked := result.ranked ++ offers, queries := result.queries+1, facts := result.facts+supports.size}
  return result

end Eggshell.Synapses.AnchoredCitations

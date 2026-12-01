import Eggshell.CanonicalSource
import tools.SourceWindow
import tools.research.RequiredDelivery

open Lean Eggshell Eggshell.Synapses Eggshell.Synapses.Extraction Eggshell.Synapses.CanonicalSource

namespace Eggshell.Research.ObservedReadOrder

structure Row where
  key : Key
  first : Nat
  stop : Nat
  deriving BEq, Hashable

abbrev ByOwner := Std.HashMap String (Array Row)

def byOwner (registry : Registry) : ByOwner := Id.run do
  let mut result := {}
  for (key,atom) in registry.atoms.toArray do
    for o in atom.origins.toArray do
      let row : Row := ⟨key,o.binding.first,o.binding.limit⟩
      result := result.insert o.binding.owner ((result.getD o.binding.owner #[]).push row)
  return result

-- Group consecutive observed file lines in their actual output order.
-- Multiple origins of an identical raw row cannot create a second group.
def groups (rows : Array Row) : Array (Row × Nat) := Id.run do
  let sorted := (hashDistinct rows.toList).toArray.qsort fun a b =>
    (compare a.first b.first |>.then (compare a.stop b.stop)
      |>.then (compare a.key.file.relative b.key.file.relative)
      |>.then (compare a.key.file.fingerprint b.key.file.fingerprint)
      |>.then (compare a.key.file.bytes b.key.file.bytes) |>.then (compare a.key.line b.key.line)) == .lt
  let mut prior : Option Row := none
  let mut run := 0
  let mut result := #[]
  for row in sorted do
    unless prior.any (fun p => p.key.file == row.key.file && p.key.line+1 == row.key.line &&
        p.stop ≤ row.first) do run := run+1
    result := result.push (row,run)
    prior := some row
  return result

-- Count only observed raw characters. A slot crossing two disjoint reads
-- belongs to the read with the greater overlap. Zero denotes unmapped text.
def slotGroups (rows : Array (Row × Nat)) (prefixChars count : Nat) : Array Nat := Id.run do
  let mut votes : Array (Std.HashMap Nat Nat) := Array.replicate count {}
  for (row,run) in rows do
    let start := row.first+prefixChars
    let stop := row.stop+prefixChars
    for i in [(start+1-512+383)/384:min count ((stop+383)/384)] do
      let overlap := min stop (384*i+512) - max start (384*i)
      if overlap > 0 then
        votes := votes.modify i fun v => v.insert run (v.getD run 0+overlap)
  return votes.map fun v => (v.fold (fun (best : Nat × Nat) id chars =>
    if best.2 < chars || (best.2 == chars && id < best.1) then (id,chars) else best) (0,0)).1

private def depths (group : Nat → Nat) (seen : Std.HashMap Nat Nat) : List Nat → List (Nat × Nat)
  | [] => []
  | i :: rest =>
    let key := group i
    let n := seen.getD key 0
    (n,i) :: depths group (seen.insert key (n+1)) rest

private theorem depths_slots (group : Nat → Nat) (seen : Std.HashMap Nat Nat) (order : List Nat) :
    (depths group seen order).map Prod.snd = order := by
  induction order generalizing seen with
  | nil => rfl
  | cons head tail ih => simp [depths,ih]

def interleave (group : Nat → Nat) (order : List Nat) : List Nat :=
  ((depths group {} order).mergeSort fun a b => a.1 ≤ b.1).map Prod.snd

theorem interleave_perm (group : Nat → Nat) (order : List Nat) : (interleave group order).Perm order := by
  unfold interleave
  have h := (List.mergeSort_perm (depths group {} order) (fun a b => decide (a.1 ≤ b.1))).map Prod.snd
  simpa only [depths_slots] using h

/-- Preserve the first slot of every admitted Work. Allocate the remaining
fixed number of slots by the product of the two one-based ranks, with ties
in original Work order. No answer labels or source features enter here. -/
def allot (capacity : Array Nat) (budget : Nat) : Array Nat := Id.run do
  let starts := capacity.map (min 1)
  let remaining := budget - starts.foldl (·+·) 0
  let extra := capacity.zipIdx.flatMap fun (size,owner) =>
    (Array.range (min (size-1) remaining)).map fun i => ((owner+1)*(i+2),owner)
  let ordered := extra.qsort fun a b => a.1 < b.1 || (a.1 == b.1 && a.2 < b.2)
  return (ordered.extract 0 remaining).foldl (fun n row => n.modify row.2 (·+1)) starts

structure Ranked where
  document : Document
  numerical : List Nat
  balanced : List Nat
  assigned : Array Nat

def prepare (rows : ByOwner) (doc : Document) (order : List Nat) : Ranked :=
  let assigned := slotGroups (groups (rows.getD doc.owner #[])) ((doc.workText.getD "").length+1) order.length
  ⟨doc,order,interleave (fun i => assigned[i]?.getD 0) order,assigned⟩

-- Minimum prefix fully covering a bound original. Two partial windows may
-- jointly supply the bytes. Report the first touch separately from coverage.
private def firstCover (doc : Document) (order : List Nat) (first stop : Nat) : Option Nat × Option Nat := Id.run do
  let mut hit := none
  let mut spans : List (Nat × Nat) := []
  let src := (doc.source.getD "").length
  let prefixChars := (doc.workText.getD "").length + 1
  for (i,k) in order.zipIdx do
    let some slice := SourceWindow.project src prefixChars i | continue
    if slice.last ≤ first || stop ≤ slice.first then continue
    if hit.isNone then hit := some (k+1)
    spans := (max first slice.first,min stop slice.last) :: spans
    let covered := (spans.mergeSort (fun a b => a.1 ≤ b.1)).foldl (fun pos (a,b) =>
      if a ≤ pos then max pos b else pos) first
    if stop ≤ covered then return (hit,some (k+1))
  return (hit,none)

private def minimum (xs : List (Option Nat)) := (xs.filterMap id).min?

private def fileDepth (rows : Array StoredRow) (ranked : Std.HashMap String Ranked)
    (order : Ranked → List Nat) : Option Nat × Option Nat := Id.run do
  let mut touched := []
  let mut complete := []
  for row in rows do
    let depths := row.origins.toList.filterMap fun o => do
      let r ← ranked[o.binding.owner]?
      pure (firstCover r.document (order r) o.binding.first o.binding.limit)
    touched := minimum (depths.map Prod.fst) :: touched
    complete := minimum (depths.map Prod.snd) :: complete
  return (minimum touched, if complete.all Option.isSome then (complete.filterMap id).max? else none)

def needDepth (registry : Registry) (ranked : Std.HashMap String Ranked) (ids : Std.HashMap String Original)
    (order : Ranked → List Nat)
    (unit : RequiredDelivery.EvidenceUnit) : Option Nat × Option Nat := Id.run do
  let mut candidates := []
  for ref in unit.alternatives do
    match ref.subject with
    | .file _ =>
      if let some block := registry.resolve? ref then candidates := fileDepth block.rows ranked order :: candidates
    | .original id =>
      for (owner,r) in ranked.toArray do
        if ids[owner]? == some id then
          candidates := firstCover r.document (order r) (ref.first-1) ref.last :: candidates
  return (minimum (candidates.map Prod.fst),minimum (candidates.map Prod.snd))

end Eggshell.Research.ObservedReadOrder

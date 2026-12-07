module
public import Eggshell.PublishedPeers

@[expose] public section
namespace Eggshell.Synapses.ControlEvidence
open Lean System DB CanonicalSource

structure Span where
  file : File
  first : Nat
  last : Nat
  owner : String
  extent : Range
  names : List String
  identifiers : List (List String)
  directReturn : Bool
  deriving BEq, Hashable, ToJson, FromJson

structure Offer where
  span : Span
  cue : String
  specificity : Nat
  hits : Nat

def before (a b : Offer) : Bool :=
    (compare b.specificity a.specificity |>.then (compare b.hits a.hits)
      |>.then (compare (a.span.extent.last-a.span.extent.first) (b.span.extent.last-b.span.extent.first))
      |>.then (compare a.span.file.relative b.span.file.relative) |>.then (compare a.span.first b.span.first)
      |>.then (compare a.span.owner b.span.owner) |>.then (compare a.span.extent.first b.span.extent.first)) == .lt

def propose (spans : Array Span) (allowed : Std.HashSet String) (printed : Std.HashSet Key)
    (calls : ObservedDefinitions.Calls) (question : String) : Array Offer := Id.run do
  let literals := QueryLiterals.query question
  let mut offers := #[]
  for s in spans do
    unless allowed.contains s.owner do continue
    let size := s.last-s.first+1
    let hits := (Array.range size).countP (fun i => printed.contains ⟨s.file,s.first+i⟩)
    if hits == size then continue
    if s.directReturn then
      let terms := (literals.filter fun l => s.identifiers.any (QueryLiterals.suffix l)).mergeSort (fun a b => a.length ≥ b.length)
      if let some l := terms.head? then offers := offers.push ⟨s,String.intercalate "-" l,l.length,hits⟩
    else if hits > 0 then
      if let some name := s.names.find? (fun n => (calls.getD (s.file,n) {}).any fun pos => pos < s.first || pos > s.last) then
        offers := offers.push ⟨s,name,0,hits⟩
  return offers.qsort before

def ownerKey (o : String) := "control:" ++ o

/-- Partitioning by owner permits skipping every unadmitted Work, regardless
    of its score, without changing which evidence is eligible. -/
theorem mem_admitted_partition (spans : List Span) (owners : List String) (s : Span) :
    s ∈ owners.flatMap (fun o => spans.filter (fun x => decide (x.owner = o))) ↔
    s ∈ spans ∧ s.owner ∈ owners := by
  simp
  exact and_comm

def schema := Index.contentKey (include_str "ControlEvidence.lean",
  include_str "../tools/research/ObservedControlEvidence.lean", include_str "ObservedFileRuns.lean")
def authority (s : PageMap.Snapshot) := "observed-control:" ++ s.head.identity
def path (s : PageMap.Snapshot) (dest : Sidecar.Storage) : IO FilePath := do
  return (← Sidecar.locate s dest).indexes / "observed-control" / schema / Index.contentKey s.head

def openAt? (s : PageMap.Snapshot) (dest : Sidecar.Storage) : IO (Option PageMap.Snapshot) := do
  let some t ← Sidecar.openIndex? (← path s dest) | return none
  if t.head.authority == authority s && (← t.get "source") == some (toJson s.head).compress.toUTF8 then return some t
  return none

def lookup (t : PageMap.Snapshot) (owners : Std.HashSet String) (printed : Std.HashSet Key)
    (calls : ObservedDefinitions.Calls) (question : String) (budget : IO.Ref PublishedPeers.Budget) : IO (Array Offer) := do
  let mut found : Std.HashSet Span := {}
  for owner in owners.toArray.qsortOrd do
    let rows ← PublishedPeers.readRows (α := Span) t (ownerKey owner) budget
    for s in rows do
      unless s.owner == owner && s.extent.valid && s.file.valid && s.first > 0 && s.first ≤ s.last &&
          s.last-s.first ≤ s.extent.last-s.extent.first do throw (IO.userError "foreign control posting")
      found := found.insert s
  return propose found.toArray owners printed calls question

end Eggshell.Synapses.ControlEvidence

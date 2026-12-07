module
public import Eggshell.Retrieval.InquiryCallIndex

@[expose] public section
namespace Eggshell.Synapses.ReceiverPostings
open Lean System DB

structure Link where
  anchorOwner : String
  anchor : Range
  file : File
  line : Nat
  owner : String
  extent : Range
  deriving ToJson, FromJson, BEq, Hashable

def schema := Index.contentKey (include_str "ReceiverPostings.lean", InquiryCallIndex.schema)
def authority (s : PageMap.Snapshot) := "receiver-uses:" ++ s.head.identity
def path (s : PageMap.Snapshot) (mode : Sidecar.Storage) : IO FilePath := do
  return (← Sidecar.locate s mode).indexes / "receiver-uses" / schema /
    (s.head.root.map (·.checksum)).getD "empty"

def openAt? (s : PageMap.Snapshot) (mode : Sidecar.Storage) : IO (Option PageMap.Snapshot) := do
  let some table ← Sidecar.openIndex? (← path s mode) | return none
  if table.head.authority == authority s && (← table.get "source") == some (toJson s.head).compress.toUTF8 then
    return some table
  return none

def page (offset : Nat) := offset / 2048
def bucket (owner : String) (p : Nat) := (toJson (owner,p)).compress

/-- A visible original interval can request exactly the buckets touched by its bytes. -/
theorem anchor_in_visible_pages {first limit anchor : Nat} (lo : first ≤ anchor) (hi : anchor < limit) :
    page first ≤ page anchor ∧ page anchor ≤ page (limit-1) :=
  ⟨Nat.div_le_div_right lo,Nat.div_le_div_right (by omega)⟩

abbrev Visible := String × Nat × Nat

def lookup (table : PageMap.Snapshot) (owners : Std.HashSet String) (visible : Array Visible) : IO (Array Link) := do
  let mut byPage : Std.HashMap (String × Nat) (Array (Nat × Nat)) := {}
  for (owner,first,limit) in visible do
    unless owners.contains owner && first < limit do continue
    for p in [page first:page (limit-1)+1] do
      let k := (owner,p)
      byPage := byPage.insert k ((byPage.getD k #[]).push (first,limit))
  let mut found : Std.HashSet Link := {}
  for ((owner,p),intervals) in byPage do
    let links ← InquiryCallIndex.posting (α := Link) table (bucket owner p)
    for link in links do
      unless link.anchorOwner == owner && link.anchor.valid && link.extent.valid && link.line > 0 &&
          link.file.valid && page (link.anchor.first-1) == p do throw (IO.userError "foreign receiver posting")
      if owners.contains link.owner && intervals.any (fun (a,b) => a ≤ link.anchor.first-1 && link.anchor.last ≤ b) then
        found := found.insert link
  return found.toArray.qsort fun a b =>
    if a.file.relative != b.file.relative then a.file.relative < b.file.relative else
    if a.line != b.line then a.line < b.line else
    if a.owner != b.owner then a.owner < b.owner else a.extent.first < b.extent.first

end Eggshell.Synapses.ReceiverPostings

module
public import Eggshell.Retrieval.InquiryCallIndex

@[expose] public section
namespace Eggshell.Synapses.PublishedPeers
open Lean DB ObservedSiblingEffects CanonicalSource Persistence.Store

structure Shape where
  file : File
  guardOperator : String
  destination : String
  exitText : String
  deriving BEq, Hashable, ToJson, FromJson

def shape (b : Branch) : Shape := ⟨b.file,b.guardOperator,b.destination,b.exitText⟩

/-- An independent observation at line n must lie outside at least one peer.
    Two extrema suffice even for disjoint observations of the same guard. -/
structure Limits where
  earliestEnd : Nat
  latestStart : Nat
  deriving BEq, ToJson, FromJson

def Limits.union (a b : Limits) : Limits :=
  ⟨min a.earliestEnd b.earliestEnd,max a.latestStart b.latestStart⟩

def Limits.outside (a : Limits) (n : Nat) : Prop := n < a.latestStart ∨ a.earliestEnd < n

instance (a : Limits) (n : Nat) : Decidable (a.outside n) := by unfold Limits.outside; infer_instance

theorem outside_union (a b : Limits) (n : Nat) :
    (a.union b).outside n ↔ a.outside n ∨ b.outside n := by
  simp only [Limits.union, Limits.outside]
  omega

structure Family where
  signature : Shape
  guards : Array (String × Limits)
  values : Array String
  deriving BEq, ToJson, FromJson

def directoryKey (owner : String) := "peer-families:" ++ owner

/-- Each observed interval stays in its existing owner and operator posting.
    This small directory records how to reach it from a value in the inquiry. -/
def prepare (branches : Array Branch) : Array Family := Id.run do
  let mut grouped : Std.HashMap Shape (Std.HashMap String Limits × Std.HashSet String) := {}
  for b in branches do
    let k := shape b
    let (guards,values) := grouped.getD k ({},{})
    let range := Limits.mk b.last b.first
    let bounds := (guards.getD b.guardText range).union range
    grouped := grouped.insert k (guards.insert b.guardText bounds,b.valueCalls.foldl (·.insert ·) values)
  let entries := grouped.toArray.map fun (signature,guards,values) =>
    ((toJson signature).compress,
     (⟨signature,guards.toArray.qsort (fun a b => a.1 < b.1),values.toArray.qsortOrd⟩ : Family))
  return (entries.qsort (fun a b => a.1 < b.1)).map Prod.snd

structure Budget where
  bytes : Nat := 1048576
  reads : Nat := 256
  deadline : Nat

def readRows [FromJson α] (table : PageMap.Snapshot) (tag : String) (budget : IO.Ref Budget) : IO (Array α) := do
  let left ← budget.get
  if left.reads == 0 || (← IO.monoMsNow) ≥ left.deadline then throw (IO.userError "peer lookup budget")
  budget.set {left with reads := left.reads-1}
  let k := key tag 0
  let some header ← table.get k | return #[]
  let count ← IO.ofExcept (payloadSize (some header))
  if left.bytes < count then throw (IO.userError "peer posting byte budget")
  budget.modify fun r => {r with bytes := left.bytes-count}
  let raw ← readChunks table (fun id => if id == k then pure (some header) else table.get id) tag 0
  let some text := String.fromUTF8? raw | throw (IO.userError "invalid peer posting")
  IO.ofExcept (Json.parse text >>= fromJson?)

structure Offer where
  branch : Branch
  value : String

def lookup (table : PageMap.Snapshot) (database : String) (owners : Std.HashSet String)
    (visible : Array StoredRow) (budget : IO.Ref Budget) : IO (Array Offer) := do
  let mut calls : Std.HashMap (File × String) (Std.HashSet Nat) := {}
  let mut printed : Std.HashSet Key := {}
  for row in visible do
    unless row.origins.any (fun o => o.binding.database == database && owners.contains o.binding.owner) do continue
    if printed.contains row.key then continue
    printed := printed.insert row.key
    for name in ObservedCalls.callNames row.code do
      let k := (row.key.file,name)
      calls := calls.insert k ((calls.getD k {}).insert row.key.line)
  if calls.isEmpty then return #[]
  let mut families : Std.HashMap Shape (Std.HashMap String Limits) := {}
  let mut postings : Std.HashSet (String × File × String) := {}
  for owner in owners.toArray.qsortOrd do
    for f in ← readRows (α := Family) table (directoryKey owner) budget do
      let s := f.signature
      let mut guards := families.getD s {}
      for (name,limits) in f.guards do
        guards := guards.insert name ((guards.getD name limits).union limits)
      families := families.insert s guards
      if f.values.any (fun name => calls.contains (s.file,name)) then
        postings := postings.insert (owner,s.file,s.guardOperator)
  let mut result := #[]
  for (owner,file,op) in postings do
    let tag := InquiryCallIndex.branchKey file op ++ ":" ++ owner
    for b in ← readRows (α := Branch) table tag budget do
      unless b.owner == owner && b.file == file && b.guardOperator == op && b.first > 0 &&
        b.first ≤ b.last && b.extent.valid do throw (IO.userError "foreign peer target")
      let some guards := families[shape b]? | continue
      if guards.size < 2 then continue
      let some value := b.valueCalls.find? (fun name => (calls.getD (b.file,name) {}).any fun line =>
        (line < b.first || b.last < line) && guards.any (fun g limits =>
          g != b.guardText && decide (limits.outside line))) | continue
      let size := b.last-b.first+1
      if size ≤ printed.size && (Array.range size).all (fun d => printed.contains ⟨b.file,b.first+d⟩) then continue
      result := result.push ⟨b,value⟩
  return result

end Eggshell.Synapses.PublishedPeers

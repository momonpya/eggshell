module
public import Eggshell.Retrieval.Source.ObservedFileRuns
public import Eggshell.Retrieval.ObservedCalls

@[expose] public section
namespace Eggshell.Synapses.InquiryCalls
open Lean CanonicalSource

abbrev Phrase := String × String

def phrases (question : String) : List Phrase :=
  let words := IdentifierParts.parts (fun _ => false) question
  (words.zip (words.drop 1)).filter fun (a,b) => a.length ≥ 3 && b.length ≥ 3 && a != b

/-- At least one complete component anchors the lookup. The other may have
    an inflectional or derivational ending. Both readings are advisory. -/
def aligned (a b x y : String) : Bool :=
  (a == x && (b.startsWith y || y.startsWith b)) ||
  (b == y && (a.startsWith x || x.startsWith a))

def matchesPhrase (key query : Phrase) : Bool :=
  aligned key.1 key.2 query.1 query.2 || aligned key.1 key.2 query.2 query.1

theorem matches_has_exact_anchor (a b x y : String) (ok : matchesPhrase (a,b) (x,y) = true) :
    a = x ∨ a = y ∨ b = x ∨ b = y := by
  simp [matchesPhrase, aligned, Bool.or_eq_true, Bool.and_eq_true] at ok
  grind

structure Site where
  file : File
  line : Nat
  name : String
  components : Phrase
  owner : String
  extent : Range
  deriving BEq, Hashable, ToJson, FromJson

def sites (runs : Array (Array ObservedFileRuns.Row)) : Array Site := Id.run do
  let mut found : Std.HashSet Site := {}
  for run in runs do
    for row in run do
      let #[extent] := row.sources | continue
      for name in ObservedCalls.callNames row.code do
        let [a,b] := IdentifierParts.parts (fun _ => false) name | continue
        if a.length ≥ 3 && b.length ≥ 3 && a != b then
          found := found.insert ⟨row.key.file,row.key.line,name,(a,b),row.owner,extent⟩
  return found.toArray

def before (a b : Site) : Bool :=
  if a.file.relative != b.file.relative then a.file.relative < b.file.relative
  else if a.line != b.line then a.line < b.line
  else if a.name != b.name then a.name < b.name
  else if a.owner != b.owner then a.owner < b.owner
  else a.extent.first < b.extent.first

def choose (all : Array Site) (query : List Phrase) (owners : Std.HashSet String) : Array Site :=
  (all.filter fun site => owners.contains site.owner && query.any (matchesPhrase site.components)).qsort before

end Eggshell.Synapses.InquiryCalls

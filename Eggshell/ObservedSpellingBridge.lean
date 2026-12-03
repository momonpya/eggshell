module
public import Eggshell.ObservedOptionState
@[expose] public section
namespace Eggshell.Synapses.SpellingBridge
open Lean DB CanonicalSource
open ObservedOptionState (Passage)

abbrev Symbol := String × String
abbrev Word := List String

def qualified (s : String) : List Symbol := Id.run do
  let parts := s.splitOn "::"
  let mut result := []
  for (left,right) in parts.zip parts.tail do
    let space := String.ofList (left.toList.reverse.takeWhile QueryLiterals.nameChar).reverse
    let leaf := String.ofList (right.toList.takeWhile QueryLiterals.nameChar)
    if !space.isEmpty && !leaf.isEmpty then result := (space,leaf) :: result
  return result.eraseDups

structure Witness where
  word : Word
  span : Passage
  deriving ToJson, FromJson

def implementation := Index.contentKey (include_str "ObservedSpellingBridge.lean",
      include_str "../tools/research/PrepareSpellingBridge.lean",include_str "../tools/research/ObservedOptionInventory.lean",
      include_str "../tools/QueryLiterals.lean",include_str "../tools/IdentifierParts.lean")

def path (db : PageMap.Snapshot) (storage : Sidecar.Storage) : IO System.FilePath := do
  return (← Sidecar.locate db storage).indexes / "observed-spelling-bridge" /
    implementation / Index.contentKey db.head

def authority (db : PageMap.Snapshot) := "spelling-bridge:" ++ db.head.identity

def at? (db : PageMap.Snapshot) (storage : Sidecar.Storage) : IO (Option PageMap.Snapshot) := do
  let some table ← PageMap.open? (← path db storage) | return none
  return if table.head.authority == authority db &&
    (← table.get "source") == some (toJson db.head).compress.toUTF8 then some table else none

def checkedRows (registry : Registry) (db : String) (admitted : Std.HashMap String String)
    (p : Passage) : Option (Array StoredRow) := do
  guard (p.first > 0 && p.first ≤ p.last && p.last-p.first < 32)
  p.lines.toArray.mapM fun line => do
    let key := Key.mk p.file line
    let atom ← registry.atoms[key]?
    let origins := atom.origins.toArray.filter fun o =>
      o.binding.database == db && admitted[o.binding.owner]? == some o.binding.work
    let witness ← (origins.qsort (fun a b => (toJson a).compress < (toJson b).compress))[0]?
    return ⟨key,atom.code,#[witness]⟩

/-- All steps are scoped to one pinned source and its admitted original Works. -/
def lookupUsing (table : PageMap.Snapshot) (checked : Passage → IO (Option (Array StoredRow)))
    (symbols : List Symbol) :
    IO (Array StoredRow) := do
  let mut words := #[]
  for symbol in symbols.eraseDups do
    let witnesses := (← ObservedOptionState.get? (α := Array Witness) table ("symbol:" ++ Index.contentKey symbol)).getD #[]
    let mut alternatives : Std.HashSet Word := {}
    for w in witnesses do
      if (← checked w.span).isSome then alternatives := alternatives.insert w.word
    if let [term] := alternatives.toList then
      unless words.contains term do words := words.push term
  let mut passages : Std.HashSet Passage := {}
  for term in words do
    for p in (← ObservedOptionState.get? (α := Array Passage) table ("word:" ++ Index.contentKey term)).getD #[] do
      passages := passages.insert p
  let rows ← passages.toArray.filterMapM checked
  IO.ofExcept (Delivery.merge rows.flatten)

def lookup (table : PageMap.Snapshot) (registry : Registry) (db : String)
    (admitted : Std.HashMap String String) (symbols : List Symbol) :
    IO (Array StoredRow) :=
  lookupUsing table (fun p => pure (checkedRows registry db admitted p)) symbols

def lookupAt (table : PageMap.Snapshot) (cache : Cache.Pinned) (db : String)
    (admitted : Std.HashMap String String) (symbols : List Symbol) :
    IO (Array StoredRow) :=
  lookupUsing table (fun p => do
    unless 0 < p.first && p.first ≤ p.last && p.last-p.first < 32 do return none
    let registry ← cache.registryFor #[⟨.file p.file,p.first,p.last⟩]
    return checkedRows registry db admitted p) symbols

end Eggshell.Synapses.SpellingBridge

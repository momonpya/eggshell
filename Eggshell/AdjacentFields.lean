module

public import Eggshell.CanonicalSource
public import Eggshell.SynapseExtraction

@[expose] public section
namespace Eggshell.Synapses.CanonicalSource.AdjacentFields

/-- Identifiers and numbers are fields. Delimiters are literal, including indentation. -/
def fields (s : String) : List (Bool × String) := Id.run do
  let mut result := []
  for c in s.toList do
    let word := c == '_' || RetrievalResearch.Unicode.letterNumber c || RetrievalResearch.Unicode.mark c
    match result with
    | (kind,part) :: rest =>
      if kind == word then result := (kind,c :: part) :: rest
      else result := (word,[c]) :: result
    | [] => result := [(word,[c])]
  return result.reverse.map fun (kind,chars) => (kind,String.ofList chars.reverse)

/-- An advisory witness for a single changed field on the same literal layout. -/
def parallel (a b : String) : Bool := Id.run do
  let left := fields a
  let right := fields b
  unless left.length == right.length do return false
  let mut changed := 0
  let mut anchors := 0
  for ((word,x),(other,y)) in left.zip right do
    unless word == other do return false
    if x != y then
      unless word && changed == 0 do return false
      changed := changed+1
    else if word then anchors := anchors+1
  return changed == 1 && anchors ≥ 2

def witness (o : Origin) := (o.binding.database,o.binding.owner,o.binding.work,o.occurrence)

/-- A new row must have an original native witness in common with the selected row. -/
def neighbour? (registry : Registry) (anchor : StoredRow) (line : Nat) : Option StoredRow :=
  if line == 0 || !(line+1 == anchor.key.line || anchor.key.line+1 == line) then none else
    match registry.atoms[{anchor.key with line}]? with
    | none => none
    | some atom =>
      if !parallel anchor.code atom.code then none else
        let origins := atom.origins.toArray.filter (fun o => anchor.origins.any (fun p => witness p == witness o))
        if origins.isEmpty then none else some ⟨{anchor.key with line},atom.code,origins⟩

theorem returned_bytes_were_recorded (registry : Registry) (anchor row : StoredRow) (line : Nat)
    (hit : neighbour? registry anchor line = some row) :
    ∃ atom, registry.atoms[row.key]? = some atom ∧ row.code = atom.code := by
  unfold neighbour? at hit
  split at hit <;> try contradiction
  split at hit <;> try contradiction
  next atom h =>
    split at hit <;> try contradiction
    dsimp only at hit
    split at hit <;> try contradiction
    cases hit
    exact ⟨atom,h,rfl⟩

end Eggshell.Synapses.CanonicalSource.AdjacentFields

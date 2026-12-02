import Eggshell.AdjacentFields

open Eggshell.Synapses Eggshell.Synapses.CanonicalSource
open Eggshell.Synapses.CanonicalSource.AdjacentFields

#guard parallel "ticket 42 state=open" "ticket 42 state=closed"
#guard parallel "計測 ジョブ A=失敗" "計測 ジョブ B=失敗"
#guard !parallel "ticket 42 state=open" "ticket 43 state=closed"
#guard !parallel "ticket 42 state=open" "ticket 42 state:closed"
#guard !parallel "ticket 42 state=open" " ticket 42 state=open"
#guard !parallel "ticket 42 state=open" "ticket 42 state=open"
#guard !parallel "state=open" "state=closed"

private def occurrence (session : String) : Origin := ⟨⟨session,"t","read"⟩,⟨"project","owner","work",1,9⟩⟩
private def file : Eggshell.Synapses.File := ⟨"support.log","fingerprint",400⟩
private def selected : StoredRow := ⟨⟨file,18⟩,"ticket 42 state=open",#[occurrence "a"]⟩
private def registry (f : Eggshell.Synapses.File) (n : Nat) (o : Origin) : Registry :=
  ⟨({} : Std.HashMap Key Atom).insert ⟨f,n⟩ ⟨"ticket 42 state=closed",({} : Std.HashSet Origin).insert o⟩⟩

#guard (neighbour? (registry file 19 (occurrence "a")) selected 19).isSome
#guard (neighbour? (registry file 19 (occurrence "b")) selected 19).isNone
#guard (neighbour? (registry {file with fingerprint := "updated"} 19 (occurrence "a")) selected 19).isNone
#guard (neighbour? (registry file 20 (occurrence "a")) selected 20).isNone
#guard (neighbour? (registry file 17 {occurrence "a" with binding := ⟨"other","owner","work",0,5⟩}) selected 17).isNone

example (registry : Registry) (anchor row : StoredRow) (n : Nat) (o : Origin)
    (hit : neighbour? registry anchor n = some row) (inside : o ∈ row.origins) :
    ∃ p ∈ anchor.origins, witness p = witness o := by
  unfold neighbour? at hit
  split at hit <;> try contradiction
  split at hit <;> try contradiction
  split at hit <;> try contradiction
  dsimp only at hit
  split at hit <;> try contradiction
  cases hit
  have both := Array.mem_filter.mp inside
  obtain ⟨i,hi,eq⟩ := Array.any_eq_true.mp both.2
  exact ⟨anchor.origins[i],Array.getElem_mem hi,by simpa using eq⟩

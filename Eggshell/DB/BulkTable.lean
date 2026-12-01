module

public import Eggshell.DB.Pages

@[expose] public section
namespace Eggshell.DB.BulkTable
open Eggshell.Storage

abbrev Row := Radix.Key × Option ObjectRef

/-- Reference meaning of an ordered edit batch. Later rows override earlier
rows exactly as repeated point updates do. -/
def replay (base : Radix.Key → Option ObjectRef) : List Row → Radix.Key → Option ObjectRef
  | [], query => base query
  | (key, value) :: rest, query =>
      replay (fun wanted => if wanted = key then value else base wanted) rest query

/-- Construct the final compressed radix tree in RAM and persist only that
tree. No intermediate path version is written to the database. -/
def apply : Tree → List Row → Except ObjectRef Tree
  | tree, [] => .ok tree
  | tree, (key, value) :: rest => do
      let node ← Radix.update tree key value
      apply node.tree rest

theorem apply_exact (resolve : ObjectRef → Radix.Key → Option ObjectRef)
    (tree next : Tree) (rows : List Row) (accepted : apply tree rows = .ok next)
    (query : Radix.Key) :
    Radix.lookup resolve next query = replay (Radix.lookup resolve tree) rows query := by
  induction rows generalizing tree next with
  | nil => simp only [apply, Except.ok.injEq] at accepted; subst next; rfl
  | cons row rows ih =>
    cases edited : Radix.update tree row.1 row.2 with
    | error reference => simp [apply, edited, bind, Except.bind] at accepted
    | ok node =>
      have tail : apply node.tree rows = .ok next := by
        simpa only [apply, edited, bind, Except.bind] using accepted
      rw [ih node.tree next tail]
      change replay (Radix.lookup resolve node.tree) rows query =
        replay (fun wanted => if wanted = row.1 then row.2
          else Radix.lookup resolve tree wanted) rows query
      apply congrArg (fun meaning => replay meaning rows query)
      funext wanted
      exact Radix.update_lookup resolve tree row.1 row.2 node edited wanted

def build (store : ObjectStore) (rows : List Row) : IO (Option ObjectRef) := do
  let tree ← IO.ofExcept ((apply .empty rows).mapError fun _ =>
    "bulk radix construction encountered an immutable link")
  DB.persist store tree

end Eggshell.DB.BulkTable

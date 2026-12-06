module

public import Eggshell.GraphStore

public section

open Lean Eggshell Eggshell.DB Eggshell.Persistence.Store

structure ExpectedObservation where
  project : String
  session : String
  turn : String
  useId : String
  deriving FromJson, ToJson

def load [FromJson α] (path : System.FilePath) : IO α := do
  IO.ofExcept (Json.parse (← IO.FS.readFile path) >>= fromJson?)

/-- Count only live native Outcome occurrences with the original exact Work,
result, session, turn and tool-use endpoints. No ranking/index participates. -/
def counts (snapshot : PageMap.Snapshot) (expected : Array ExpectedObservation) :
    IO (Array Nat) := do
  let requested ← expected.mapM fun item => do
    let ids ← [item.session,item.turn,item.useId].mapM (findNode? snapshot ∘ Value.text)
    return (ids.mapM id : Option (List Nat))
  let mut found := Array.replicate expected.size 0
  for id in ← rootIds snapshot do
    let some outcome := OutcomeHeader.fromFrame? (← readFrame snapshot snapshot.get id) | continue
    for occurrence in outcome.observations do
      let .apply .occurrence refs := (← readFrame snapshot snapshot.get occurrence).frame | continue
      let some ([observed,invoked],identity) := Relation.splitOccurrence refs | continue
      unless observed == outcome.outcome && invoked == outcome.work do continue
      for (scope,index) in requested.zipIdx do
        if scope == some identity then
          found := found.modify index (·+1)
  return found

def main (arguments : List String) : IO Unit := do
  let [project,database,initial,prior,matrix] := arguments |
    throw (IO.userError "expected project, live DB, initial and pre-kill heads, and the occurrence matrix")
  let snapshot ← PageMap.pin (.mk database)
  let initial ← load (α := PageMap.Head) (.mk initial)
  let prior ← load (α := PageMap.Head) (.mk prior)
  unless initial.revision < prior.revision && prior.revision < snapshot.head.revision &&
      (← PageMap.HistoryReader.make? snapshot initial).isSome &&
      (← PageMap.HistoryReader.make? snapshot prior).isSome do
    throw (IO.userError "restarted DB no longer descends from both pinned publications")
  let expected ← load (α := Array ExpectedObservation) (.mk matrix)
  let actual ← counts snapshot expected
  let slots := expected.zip actual
  unless slots.size == expected.size &&
      slots.all (fun (item,count) => count == (if item.project == project then 1 else 0)) do
    throw (IO.userError s!"missing, duplicated or foreign native occurrence in {project}: {toJson slots}")
  IO.println (Json.mkObj [("project",toJson project),("head",toJson snapshot.head.root),
    ("lineageVerified",toJson true),("counts",toJson slots)]).compress

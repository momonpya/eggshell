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

structure RequestedPublication where
  project : String
  databaseIdentity : String
  headBefore : Nat
  rootBefore : String
  deriving FromJson, ToJson

def sourceAt (snapshot : PageMap.Snapshot) (revision : Nat) : IO PageMap.Head := do
  if revision == snapshot.head.revision then return snapshot.head
  unless revision < snapshot.head.revision do throw (IO.userError "requested revision was not published")
  let record ← readPublication snapshot (revision+1)
  let some history ← PageMap.HistoryReader.make? snapshot record.parent |
    throw (IO.userError "recorded publication no longer available")
  return history.snapshot.head

def auditWorkday (args : List String) : IO Unit := do
  let [project,database,seedFile,occurrencesFile,readsFile] := args |
    throw (IO.userError "expected project, database, seed, expected observations, and recorded reads")
  let snapshot ← PageMap.pin (.mk database)
  let seed ← load (α := PageMap.Head) (.mk seedFile)
  unless (← sourceAt snapshot seed.revision) == seed do
    throw (IO.userError s!"seed publication differs for {project}")
  let allReads ← load (α := Array RequestedPublication) (.mk readsFile)
  let reads := allReads.filter (·.project == project)
  for request in reads do
    let source ← sourceAt snapshot request.headBefore
    unless source.identity == request.databaseIdentity &&
        source.root.any (·.checksum == request.rootBefore) do
      throw (IO.userError s!"read receipt is not tied to its original publication in {project}")
  let expected ← load (α := Array ExpectedObservation) (.mk occurrencesFile)
  let actual ← counts snapshot expected
  let slots := expected.zip actual
  unless slots.size == expected.size &&
      slots.all (fun (item,count) => count == (if item.project == project then 1 else 0)) do
    throw (IO.userError s!"missing, duplicated or foreign native occurrence in {project}: {toJson slots}")
  IO.println (Json.mkObj [("project",toJson project),("identity",toJson snapshot.head.identity),
    ("root",toJson (snapshot.head.root.map (·.checksum))),("revision",toJson snapshot.head.revision),
    ("seedVerified",toJson true),("recordedReadsVerified",toJson reads.size),
    ("scopes",toJson slots)]).compress

def auditRecovery (arguments : List String) : IO Unit := do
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

def main (arguments : List String) : IO Unit :=
  match arguments with
  | "workday" :: rest => auditWorkday rest
  | other => auditRecovery other

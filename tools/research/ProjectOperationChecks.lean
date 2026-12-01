import Eggshell.ObservedOperationCache

open Lean System Eggshell DB Persistence.Store Synapses
open Synapses.ObservedOperationCache

private def verify (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

private def rows (source : Snapshot) (workspace : FilePath) : IO (Array (Array ObservedFileRuns.Row)) := do
  let reader ← NodeReader.new source
  let docs ← (← Build.entries source).mapM fun entry => Build.document reader entry.id
  let (observed,missing) ← ObservedFileRuns.collect docs none workspace
  verify missing.isEmpty "oracle missing source dependencies"
  return observed

/-- Compare every named call, definition and witnessed output branch, including negative
buckets from the old publication, with an independent scan of the pinned DB. -/
private def compare (ready : Ready) (expected previous : Array (Array ObservedFileRuns.Row)) : IO Json := do
  let sites := InquiryCalls.sites expected
  let effects := ObservedSiblingEffects.branches expected
  let defs := ObservedDefinitions.definitions expected
  let buckets := groups sites (fun r => (InquiryCallIndex.bucket r.components,r.owner))
  let branchBuckets := groups effects (fun r => (InquiryCallIndex.branchKey r.file r.guardOperator,r.owner))
  let before := InquiryCalls.sites previous
  let oldEffects := ObservedSiblingEffects.branches previous
  let names := (sites ++ before).map fun r => (InquiryCallIndex.bucket r.components,r.owner)
  let branches := (effects ++ oldEffects).map fun r => (InquiryCallIndex.branchKey r.file r.guardOperator,r.owner)
  for (name,owner) in Std.HashSet.ofArray names do
    let actual ← InquiryCallIndex.posting (α := InquiryCalls.Site) ready.index (name ++ ":" ++ owner)
    verify (actual.qsort InquiryCalls.before == (buckets.getD (name,owner) #[]).qsort InquiryCalls.before) "call postings differ"
  for (name,owner) in Std.HashSet.ofArray branches do
    let actual ← InquiryCallIndex.posting (α := ObservedSiblingEffects.Branch) ready.index (name ++ ":" ++ owner)
    let sorted := fun (x : Array ObservedSiblingEffects.Branch) => (x.map (fun r => (toJson r).compress)).qsortOrd
    verify (sorted actual == sorted (branchBuckets.getD (name,owner) #[])) "branch postings differ"
  for file in Std.HashSet.ofArray ((defs ++ ObservedDefinitions.definitions previous).map (·.file)) do
    let actual ← InquiryCallIndex.posting (α := ObservedDefinitions.Definition) ready.index (Index.contentKey file)
    let sorted := fun (x : Array ObservedDefinitions.Definition) => (x.map (fun r => (toJson r).compress)).qsortOrd
    verify (sorted actual == sorted (defs.filter (·.file == file))) "definition postings differ"
  for (key,_) in Std.HashSet.ofArray (names ++ branches) do
    let count := (buckets.keys.filter (fun b => b.1 == key)).length +
      (branchBuckets.keys.filter (fun b => b.1 == key)).length
    verify ((← getNat ready.index.get ("has:" ++ key)) == count) "bucket membership count differs"
  return Json.mkObj [("sites",toJson sites.size),("definitions",toJson defs.size),("branches",toJson effects.size)]

private def view (s : Snapshot) : IO Ready := do
  let some value ← openAt? s .user | throw (IO.userError "private view is missing")
  verify (value.manifest.pending == 0 && value.manifest.source == s.head) "wrong or partial view"
  return value

private def delta (s : Snapshot) (workspace : FilePath) : IO Result := do
  s.trace.set (some {})
  let update ← refresh s .user workspace
  let trace ← s.trace.get
  s.trace.set none
  verify (update.mode == "publication-delta" && trace.any (fun r => r.complete &&
    r.operations.all (fun op => match op with | .range .. => false | _ => true))) "increment opened source directory"
  return update

def main (args : List String) : IO Unit := do
  let [database,workspace] := args | throw (IO.userError "expected disposable DB copy and workspace")
  let source ← PageMap.pin (.mk database)
  let parent := (← readPublication source source.head.revision).parent
  let some older ← PageMap.HistoryReader.make? source parent | throw (IO.userError "missing prior publication")
  verify (!(← (source.directory / "derived").pathExists) && (← shared? older.snapshot).isNone) "expected clean test DB"
  let base ← refresh older.snapshot .user (.mk workspace)
  let prior ← rows older.snapshot (.mk workspace)
  let pinned ← view older.snapshot
  let initial ← compare pinned prior #[]
  let update ← delta source (.mk workspace)
  let current ← rows source (.mk workspace)
  let added ← compare (← view source) current prior
  let some victim := (InquiryCalls.sites current)[0]? | throw (IO.userError "no real postings to retract")
  let some id ← Build.ownerId? source victim.owner | throw (IO.userError "original owner missing")
  let _ ← PageMap.withWriter source fun w => do
    removeRoot w id
    writeChange w ⟨[],[id],false⟩
  let next ← PageMap.pin source.directory
  let withdrawal ← delta next (.mk workspace)
  let remaining ← rows next (.mk workspace)
  let last ← compare (← view next) remaining current
  verify (withdrawal.ownersExamined == 1 && !(InquiryCalls.sites remaining).any (·.owner == victim.owner))
    "withdrawal left a current posting of its original"
  let archived ← compare (← view older.snapshot) prior #[]
  verify ((← compare pinned prior #[]) == initial && archived == initial && !(← (source.directory / "derived").pathExists))
    "private warming changed old readers or wrote to source DB"
  IO.println (Json.mkObj [("priorRevision",toJson older.snapshot.head.revision),("initial",toJson base),
    ("initialOracle",initial),("publishedRevision",toJson source.head.revision),("update",toJson update),
    ("updatedOracle",added),("retraction",toJson withdrawal),("retractedOracle",last),("archivedOracle",archived)]).compress

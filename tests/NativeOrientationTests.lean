module

public import Eggshell.DB.NativeOrientation
public import Eggshell.IndexedObservation
public import tests.ResourceGuard
public meta import Lean

public section
namespace NativeOrientationTests
open Lean Eggshell Eggshell.Storage Eggshell.DB Eggshell.DB.NativeOrientation

run_meta do
  for name in #[``NativeOrientation.parse_split, ``NativeOrientation.matches_exact,
      ``NativeOrientation.parse_meaning, ``NativeOrientation.chain_meaning,
      ``NativeOrientation.start_occurrence, ``NativeOrientation.advance_preserves,
      ``NativeOrientation.completed_meaning, ``NativeOrientation.classified_exact,
      ``NativeOrientation.completed_matches] do
    for dependency in ← Lean.collectAxioms name do
      unless #[``propext, ``Classical.choice, ``Quot.sound].contains dependency do
        throwError "{name} depends on {dependency}"

private def check (accepted : Bool) (message : String) : IO Unit :=
  unless accepted do throw (IO.userError message)

def referenceComparisons : IO Unit := do
  let work := Value.text "inspect clock source"
  let outcome := Value.text "clock source evidence"
  let edge := OutcomeEdge.make work outcome [] (by simp) (by decide)
  let alphabet : List Ref := [.semantic work, .semantic outcome, .exact work, .exact outcome]
  let mut current : List (List Ref) := [[]]
  let mut count := 0
  for _ in [:5] do
    for arguments in current do
      for operator in Operator.allValues do
        let occurrence := Value.applyList operator arguments
        check (orientedFor outcome work occurrence == Matcher.nativeOccurrenceFor edge occurrence)
          "metadata parser changed the production native orientation"
        count := count + 1
    current := current.flatMap fun items => alphabet.map (items ++ [·])
  check (count == 1705) "unexpected orientation comparison count"
  IO.println s!"PASS {count} production orientation comparisons: every authority placement, arity, operator and reversed meaning"

/-- Recreating a cursor from JSON at every metadata boundary exercises restart
without retaining the object reader or an already decoded reference list. -/
def finish (store : ObjectStore) (owner : ObjectRef) (budgets : List Nat := [1, 2, 3]) :
    IO (Option (ObjectRef × ObjectRef) × Nat) := do
  let mut progress ← start store owner
  let mut count := 1
  let mut round := 0
  repeat
    match progress with
    | .complete pair => return (pair, count)
    | .pending cursor =>
      let serialized := (toJson cursor).compress
      let restored : NativeOrientation.Cursor ← IO.ofExcept (Json.parse serialized >>= fromJson?)
      let zero ← advance store restored 0
      check (zero.reads == 0 && (toJson zero.next).compress == (toJson progress).compress)
        "zero read budget lost its continuation or manufactured a result"
      let budget := budgets[round % budgets.length]?.getD 1
      let page ← advance store restored budget
      check (page.reads ≤ budget) "orientation reader exceeded its metadata budget"
      count := count + page.reads
      round := round + 1
      progress := page.next

def storedCases (store : ObjectStore) : IO Unit := do
  let work ← Plugin.IndexedObservation.writeText store "inspect clock source"
  let outcome ← Plugin.IndexedObservation.writeText store "clock source evidence"
  let provenance ← Plugin.IndexedObservation.writeText store
    (String.ofList (List.replicate 8191 'x'))
  let cases : List (List (Authority × ObjectRef) × Option (ObjectRef × ObjectRef)) := [
    ([], none), ([(.semantic, outcome)], none),
    ([(.semantic, outcome), (.semantic, work)], some (outcome, work)),
    ([(.semantic, outcome), (.semantic, work), (.exact, provenance)], some (outcome, work)),
    ([(.semantic, outcome), (.exact, work)], none),
    ([(.exact, outcome), (.semantic, work)], none),
    ([(.semantic, outcome), (.semantic, work), (.semantic, provenance)], none),
    ([(.semantic, outcome), (.semantic, work), (.exact, provenance), (.semantic, work)], none),
    ([(.semantic, work), (.semantic, outcome), (.exact, provenance)], some (work, outcome))]
  let calls ← IO.mkRef 0
  let guarded : ObjectStore := {store with get := fun ref => do
    check (![work, outcome, provenance].contains ref) "orientation opened a meaning/provenance Value"
    calls.modify (· + 1)
    let object ← store.get ref
    match object with
    | .record .. => pure object
    | _ => throw (IO.userError "orientation read original Atom bytes") }
  for (arguments, expected) in cases do
    let owner ← NativeWrite.writeRelation store .occurrence arguments
    calls.set 0
    let (actual, reads) ← finish guarded owner
    check (decide (actual = expected)) "stored orientation changed an authority/meaning position"
    check (reads == (← calls.get)) "reported page IO does not count actual metadata reads"
    if let some pair := actual then
      if pair == (outcome, work) then
        check (classify outcome work actual == .known true) "exact positive witness was not usable"
      else
        check (classify outcome work actual == .needsEquality pair.1 pair.2)
          "different reference identifiers were treated as negative semantic equality"
  let longOwner ← NativeWrite.writeRelation store .occurrence
    ([(.semantic, outcome), (.semantic, work)] ++ List.replicate 32 (.exact, provenance))
  calls.set 0
  let (longPair, reads) ← finish guarded longOwner [1]
  check (decide (longPair = some (outcome, work)) && reads == 36 && (← calls.get) == 36)
    "one-record restart skipped Exact provenance or reopened a body"
  IO.println "PASS persisted orientation: restart after each metadata record, exact read budget, no Work/Outcome/provenance payload reads"

  let rejected ← NativeWrite.writeRelation store .occurrence
    [(.semantic, outcome), (.semantic, work), (.semantic, provenance), (.exact, provenance)]
  let .record _ [args] ← store.get rejected | throw (IO.userError "fixture owner has no args")
  let .record _ [_, tail1] ← store.get args | throw (IO.userError "fixture has no first argument")
  let .record _ [_, tail2] ← store.get tail1 | throw (IO.userError "fixture has no second argument")
  let .record _ [_, forbidden] ← store.get tail2 | throw (IO.userError "fixture has no third argument")
  let rejectingGuard : ObjectStore := {guarded with get := fun ref => do
    check (ref != forbidden) "rejected orientation continued through its unused suffix"
    guarded.get ref }
  let (negative, count) ← finish rejectingGuard rejected
  check (negative.isNone && count == 4) "rejected third Semantic did not terminate immediately"
  IO.println "PASS early rejection: a third Semantic argument stops before unread suffix metadata"

def unequalRepresentation (store : ObjectStore) : IO Unit := do
  let left ← store.put (.data "clock source ".toUTF8)
  let right ← store.put (.data "evidence".toUTF8)
  let split ← store.put (.branch left right)
  let alternate ← store.put (GraphCodec.ValueFrame.atom split).encode
  let outcome ← Plugin.IndexedObservation.writeText store "clock source evidence"
  let work ← Plugin.IndexedObservation.writeText store "inspect clock source"
  check (alternate != outcome) "alternate encoding fixture has the same physical representation"
  let owner ← NativeWrite.writeRelation store .occurrence [(.semantic, alternate), (.semantic, work)]
  let onlyMetadata : ObjectStore := {store with get := fun ref => do
    check (![left, right, split, alternate, outcome, work].contains ref)
      "comparison opened either representation"
    store.get ref }
  let (pair, _) ← finish onlyMetadata owner
  check (classify outcome work pair == .needsEquality alternate work)
    "same content in different byte trees was classified as a different meaning"
  let value ← GraphCodec.readValue store (← IO.mkRef {}) (alternate.height + 1) alternate
  let reference ← GraphCodec.readValue store (← IO.mkRef {}) (outcome.height + 1) outcome
  check (value == reference) "alternate byte trees do not denote equal Values"
  IO.println "PASS alternate byte-tree representation: equal content with unequal refs remains explicitly unresolved"

def corruptCases (store : ObjectStore) : IO Unit := do
  let value ← Plugin.IndexedObservation.writeText store "small"
  let invalid ← store.put (.record "refs.invalid" [])
  let owner ← store.put (GraphCodec.ValueFrame.apply .occurrence invalid).encode
  let rejected ← try
    let _ ← finish store owner
    pure false
  catch error => pure (error.toString.contains "invalid authority-tagged reference record")
  check rejected "invalid metadata was accepted as non-native instead of failing"
  let valid ← NativeWrite.writeRelation store .occurrence [(.semantic, value), (.semantic, value)]
  let (pair, _) ← finish store valid
  check (classify value value pair == .known true) "known good occurrence was damaged by corrupt metadata"
  for operator in [.all, .outcome, .inquiry, .receipt] do
    let owner ← NativeWrite.writeRelation store operator [(.semantic, value), (.semantic, value)]
    let (pair, count) ← finish store owner
    check (pair.isNone && count == 1) "non-occurrence opened its irrelevant arguments"
  IO.println "PASS corrupt metadata fails explicitly; non-occurrences require one frame and valid data remains usable"

end NativeOrientationTests

def main : IO UInt32 := do
  Eggshell.TestResources.requireFixture 16384 128
  NativeOrientationTests.referenceComparisons
  let directory ← IO.FS.realPath (← IO.FS.createTempDir)
  try
    Eggshell.DB.Database.withOpen (directory / "orientation.db") fun db => do
      let _ ← db.create
      NativeOrientationTests.storedCases db.objects.store
      NativeOrientationTests.unequalRepresentation db.objects.store
      NativeOrientationTests.corruptCases db.objects.store
    pure 0
  finally IO.FS.removeDirAll directory

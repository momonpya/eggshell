import Eggshell.GraphStore

open Lean Eggshell Eggshell.DB Eggshell.Persistence.Store

structure ExpectedTurn where
  session : String
  turn : String
  answerSha256 : String
  deriving BEq, ToJson

private def readExpected (file : System.FilePath) : IO ExpectedTurn := do
  let usage ← IO.ofExcept (Json.parse (← IO.FS.readFile file))
  unless usage.getObjValD "protocolPassed" == toJson true &&
      usage.getObjValD "finalUsageKnown" == toJson true &&
      usage.getObjValD "terminalStatus" == toJson "completed" do
    throw (IO.userError s!"unfinished answering trial: {file}")
  let scope ← IO.ofExcept (usage.getObjVal? "scope")
  return {
    session := ← IO.ofExcept (scope.getObjValAs? String "threadId")
    turn := ← IO.ofExcept (scope.getObjValAs? String "turnId")
    answerSha256 := ← IO.ofExcept (usage.getObjValAs? String "answerSha256") }

structure PublishedTurn where
  expected : ExpectedTurn
  receipt : Nat
  outcome : Nat
  deriving ToJson

/-- Check the original publication and its exact turn occurrence without
consulting prepared search indexes or inferring writes from head advancement. -/
private def published (source : PageMap.Snapshot) (expected : List ExpectedTurn) :
    IO (Array PublishedTurn) := do
  let expectedIds ← expected.filterMapM fun turn => do
    let some threadId ← findNode? source (.text turn.session) | return none
    let some turnId ← findNode? source (.text turn.turn) | return none
    return some ((threadId, turnId), turn)
  if expectedIds.isEmpty then return #[]
  let mut found := #[]
  for id in ← rootIds source do
    let .apply .receipt refs := (← readFrame source source.get id).frame | continue
    let some [thread, turn, prompt, answer, owner, _, _] := exactIds refs | continue
    let some (_, expected) := expectedIds.find? (fun (scope, _) => scope == (thread, turn)) | continue
    let some header := OutcomeHeader.fromFrame? (← readFrame source source.get owner) |
      continue
    unless header.work == prompt && header.outcome == answer &&
        (← source.get (key "member" owner)).isSome do continue
    let observed ← header.observations.anyM fun occurrence => do
      let .apply .occurrence refs := (← readFrame source source.get occurrence).frame | return false
      let some ([work, result], [session, id, _]) := Relation.splitOccurrence refs | return false
      return work == prompt && result == answer && session == thread && id == turn
    unless observed do continue
    let .atom bytes ← readNode source source.get answer | continue
    unless Sha256.hex bytes == expected.answerSha256 do continue
    found := found.push ⟨expected, id, owner⟩
  return found

def main (args : List String) : IO Unit := do
  let beforePath :: afterPath :: usage := args |
    throw (IO.userError "expected an initial DB, a resulting DB, and completed usage receipts")
  unless !usage.isEmpty do throw (IO.userError "expected at least one usage receipt")
  let expected ← usage.mapM (readExpected ∘ System.FilePath.mk)
  unless expected.length == (expected.map fun turn => (turn.session, turn.turn)).eraseDups.length do
    throw (IO.userError "duplicate answering turn in the audit")
  let before ← PageMap.pin ⟨beforePath⟩
  let after ← PageMap.pin ⟨afterPath⟩
  unless before.head.identity == after.head.identity && before.head.revision < after.head.revision &&
      (← PageMap.HistoryReader.make? after before.head).isSome do
    throw (IO.userError "the DB head did not advance from the retained experiment publication")
  unless (← published before expected).isEmpty do
    throw (IO.userError "an answering turn was already in the initial publication")
  let actual ← published after expected
  unless expected.all (fun turn => (actual.filter (·.expected == turn)).size == 1) do
    throw (IO.userError s!"expected one correctly scoped original answer per turn; found {actual.size}/{expected.length}")
  IO.println (Json.mkObj [
    ("database",toJson after.head.identity),("fromRevision",toJson before.head.revision),
    ("toRevision",toJson after.head.revision),("published",toJson actual)]).compress

module

public import Eggshell.KeyedSearchProvider

public section

open Lean Eggshell Eggshell.DB Eggshell.Persistence.Store Eggshell.KeyedSearchProvider

structure ScoreTrace where
  mode : String
  candidate_ids : Array Nat
  semantic_rank : List Nat
  lexical_rank : List Nat
  selected : List Nat
  deriving FromJson

def load [FromJson α] (path : System.FilePath) : IO α := do
  IO.ofExcept (Json.parse (← IO.FS.readFile path) >>= fromJson?)

def openCut (latest : Snapshot) (expected : PageMap.Head) : IO Snapshot := do
  let mut cursor := latest
  while cursor.head.revision > expected.revision do
    let publication ← readPublication cursor cursor.head.revision
    cursor := {cursor with head := publication.parent}
  unless cursor.head == expected do throw (IO.userError "hook root missing from publication history")
  let some history ← PageMap.HistoryReader.make? latest cursor.head |
    throw (IO.userError "hook root's physical extent is no longer available")
  return history.snapshot

def choice (cut : Snapshot) (owner : Nat) : IO KeyedProtocol.Choice := do
  let header ← readOutcomeHeader cut owner
  let ordinal ← getNat cut.get (key "member" owner)
  return ⟨0,owner,header.work,ordinal,[]⟩

def resolveExpected (cut : Snapshot) (session turn useId : String) : IO KeyedProtocol.Choice := do
  let keys ← [session,turn,useId].mapM fun text => findNode? cut (.text text)
  let some scope := (keys.mapM id : Option (List Nat)) |
    throw (IO.userError "expected occurrence identifiers are absent")
  let mut owners := []
  for id in ← rootIds cut do
    let some owner := OutcomeHeader.fromFrame? (← readFrame cut cut.get id) | continue
    for observation in owner.observations do
      let .apply .occurrence refs := (← readFrame cut cut.get observation).frame | continue
      let some ([observed,invoked],exact) := Relation.splitOccurrence refs | continue
      if observed == owner.outcome && invoked == owner.work && exact == scope then
        owners := id :: owners
  let [id] := owners | throw (IO.userError s!"expected one original occurrence: {session} {owners}")
  choice cut id

def audit (cut : Snapshot) (fixture : System.FilePath) (actor peer : String) : IO Json := do
  let path := fixture / actor
  let query ← IO.FS.readFile (path / "prompt.txt")
  let some scope := temporalScope query | throw (IO.userError "original question was not a temporal request")
  let trace ← load (α := ScoreTrace) (path / "scorer.jsonl")
  let order := SearchProvider.presentationRanking trace.mode trace.candidate_ids.size trace.semantic_rank trace.lexical_rank
  let ranked ← order.mapM fun index => do
    let some id := trace.candidate_ids[index]? | throw (IO.userError "trace contains a foreign scored index")
    choice cut id
  let initial := trace.selected.filterMap fun index => order.idxOf? index
  let references := (sourceReferences query).take 4
  let topK := trace.selected.length
  let exact ← literalNominationOwners cut references topK
  let exactCandidates := Std.HashSet.ofList (exact.map (0,·))
  let lexical := Std.HashSet.ofList ((trace.lexical_rank.take (2*topK)).filterMap fun index =>
    trace.candidate_ids[index]?.map (0,·))
  let related ← observedAdmissions #[cut] ranked initial lexical exactCandidates topK (Std.HashSet.ofList references)
  let selected := SearchRank.select ranked.length 64 related (List.range ranked.length)
  let rows ← ranked.zipIdx.filterMapM fun (row,index) => temporalCandidate scope cut row index
  let reviewed := rows.filter (fun row => selected.contains row.rank)
  let winners := (temporalWinners reviewed).take 4
  let completeWinners := (temporalWinners rows).take 4
  let receipt ← load (α := Json) (path / "keyed-temporal-admission.json")
  let expectation := receipt.getObjValD "data"
  unless expectation.getObjValD "ordered" == toJson winners &&
      expectation.getObjValD "reviewed" == toJson selected.length &&
      expectation.getObjValD "matched" == toJson reviewed.length do
    throw (IO.userError s!"ranking replay does not reproduce receipt for {actor}")
  let expected ← resolveExpected cut ("linux-"++peer) "turn-80" "handover"
  let position := (ranked.map (·.owner)).idxOf? expected.owner
  let original ← position.mapM fun index => temporalCandidate scope cut expected index
  return Json.mkObj [("actor",toJson actor),("head",toJson cut.head),("ranked",toJson ranked.length),
    ("checkedOriginally",toJson selected.length),("receiptVerified",toJson true),
    ("expectedOwner",toJson expected.owner),("expectedOrdinal",toJson expected.ordinal),
    ("expectedRank",toJson position),("expectedWasReviewed",toJson (position.any selected.contains)),
    ("expectedQualified",toJson original.join),("originalWinners",toJson winners),
    ("completeReviewWinners",toJson completeWinners)]

def main (args : List String) : IO Unit := do
  let [base] := args | throw (IO.userError "expected diagnostic directory")
  let directory : System.FilePath := .mk base
  let latest ← PageMap.pin (directory / "work.egg")
  let expected ← load (α := PageMap.Head) (directory / "hook-head.json")
  let cut ← openCut latest expected
  for (actor,peer) in [("user-a","user-b"),("user-b","user-a")] do
    IO.println (← audit cut directory actor peer).compress

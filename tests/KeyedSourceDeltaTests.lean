import Eggshell.KeyedSearchProvider
import Eggshell.MiniLM

open Lean Eggshell DB Persistence.Store

private def check (ok : Bool) (message : String) : IO Unit :=
  unless ok do throw (IO.userError message)

private def outcome (name : String) : Value :=
  .apply .outcome (.semantic (.text ("inspect " ++ name))
    (.semantic (.text ("independent sharedterm evidence " ++ name)) .nil))

private def publish (source : Snapshot) (name : String) (removed : List Nat := [])
    (otherRoots : Nat := 0) :
    IO (Snapshot × Nat) := do
  let (owner,_,_) ← PageMap.withWriter source fun writer => do
    for id in removed do removeRoot writer id
    let intern : Intern := ⟨writer,← IO.mkRef {}⟩
    let owner ← intern.root (outcome name)
    let others ← (List.range otherRoots).mapM fun i => intern.root (.text s!"metadata {i}")
    writeChange writer {added := owner :: others,removed,unionsChanged := false}
    return owner
  return (← PageMap.pin source.directory,owner)

private def checkPublicationParents (directory : System.FilePath) : IO Unit := do
  let db ← PageMap.create (directory / "publication-parents.egg") "publication ancestry fixture"
  let (first, _) ← publish db "first original"
  let (second, _) ← publish first "second original"
  let mut latest := second
  for n in [0:24] do
    let (next, _) ← publish latest s!"later observation {n}"
    latest := next
  let key := PageMap.publicationParentKey (first.head.revision + 1)
  let initial ← second.get key
  check (initial == some (PageMap.headCodec.encode first.head).toByteArray && (← latest.get key) == initial)
    "subsequent publications changed a historical parent"
  for replacement in [none, some (PageMap.headCodec.encode db.head).toByteArray] do
    let rejected ← try
      let _ ← PageMap.withWriter latest (·.put key replacement)
      pure false
    catch error => pure (error.toString.contains "publisher-owned")
    check rejected "an ordinary edit replaced a published parent"
  for _ in [0:3] do
    -- Open independent readers so neither an ancestry cache nor a page cache
    -- from the previous lookup can conceal a journal walk.
    let source ← PageMap.pin latest.directory
    let history ← SourceDelta.Ancestry.new source
    let count ← source.reads.get
    let some cut ← history.at? first.head | throw (IO.userError "missing historical source cut")
    check (cut.snapshot.head == first.head) "parent lookup changed the original snapshot"
    let reads := (← source.reads.get) - count
    check (0 < reads && reads ≤ (source.head.root.map (·.height)).getD 0 + 1)
      "historical source lookup read more than one index path"
    let different := {first.head with root := db.head.root}
    check ((← history.at? different).isNone) "same-revision forged root was accepted"
    let fresh ← SourceDelta.Ancestry.new source
    check ((← fresh.at? different).isNone) "same-revision forged root bypassed direct verification"
  IO.println "historical source cuts passed: exact roots, publisher-owned rows, one point read per independent job"

private def checkPublishedHead (directory : System.FilePath) : IO Unit := do
  let db ← PageMap.create (directory / "replaced-head.egg") "atomic head read fixture"
  let path := db.directory / "head"
  let original ← FileSystem.boundedBytes path 16384
  let opens ← IO.mkRef (0 : Nat)
  let openFile := do
    opens.modify (·+1)
    FileSystem.openRead path.toString
  let actual ← FileSystem.boundedPublishedReadUsing openFile 16384 fun handle offset count => do
    let first ← opens.get
    if first == 1 then
      IO.sleep 5
      discard <| publish db "published during the read"
    let bytes ← FileSystem.readPage handle offset count
    if first == 1 then
      check (bytes == original) "head replacement changed the read from the old descriptor"
    return bytes
  let snapshot ← PageMap.pin db.directory
  check ((← opens.get) == 2 && snapshot.head.revision == 1 &&
    actual == (toJson snapshot.head).compress.toUTF8) "a changed head did not reopen the current publication"

  opens.set 0
  let pages ← IO.mkRef (0 : Nat)
  let failed ← try
    discard <| FileSystem.boundedPublishedReadUsing openFile 16384 fun _ _ _ => do
      pages.modify (·+1)
      return ByteArray.empty
    pure false
  catch error => pure (error.toString.contains "truncated storage object")
  check (failed && (← opens.get) == 1 && (← pages.get) == 1)
    "a short storage page triggered a publication retry"

  let churning := directory / "churning-checkpoint"
  FileSystem.atomicBytes churning "a".toUTF8
  opens.set 0
  let failed ← try
    discard <| FileSystem.boundedPublishedReadUsing (do
      opens.modify (·+1)
      FileSystem.openRead churning.toString) 1 fun handle offset count => do
      let attempt ← opens.get
      IO.sleep 5
      FileSystem.atomicExistingBytes churning (if attempt % 2 == 0 then "a" else "b").toUTF8
      FileSystem.readPage handle offset count
    pure false
  catch error => pure (error.toString.contains "storage object mutated during read")
  check (failed && (← opens.get) == 3) "publication retry was not bounded by three attempts"
  IO.println "publication metadata passed: exact new head after replacement, short-read rejection, three attempts under continuous replacement"

private def vector : String := "000000000000f03f0000000000000000"

private theorem demandSharesPrefix (total count lanes : Nat) :
    ((List.range lanes).map (PartitionBuild.share total count)).sum =
      lanes * (total / count) + min lanes (total % count) := by
  induction lanes with
  | zero => simp
  | succ lanes previous =>
    rw [List.range_succ, List.map_append, List.sum_append, previous, List.map_singleton, List.sum_singleton]
    simp only [PartitionBuild.share, Nat.succ_mul]
    split <;> omega

/-- Splitting a request into more search lanes does not enlarge its key or row budget. -/
theorem demandShares (total count : Nat) (positive : 0 < count) :
    ((List.range count).map (PartitionBuild.share total count)).sum = total := by
  rw [demandSharesPrefix, Nat.min_eq_right (Nat.le_of_lt (Nat.mod_lt total positive)), Nat.div_add_mod]

private def checkDemandRanking : IO Unit := do
  let split := KeyedSearchProvider.additionalQuestions
  check (split "Why failed? What moved?" == ["Why failed?","What moved?"] &&
    split "失敗の原因は？どの版から？" == ["失敗の原因は？","どの版から？"] &&
    split "What does `test ? x` return?" == [] &&
    split "What changed in https://example.invalid/?view=diff?" == [] &&
    split "What changed? Include dates." == []) "question boundary or original clause text changed"
  let spans := KeyedSearchProvider.additionalDemandSpans
  check (spans "Trace the restart. Check the journal." == ["Trace the restart.","Check the journal."] &&
    spans "Trace the restart\nCheck the journal" == ["Trace the restart","Check the journal"] &&
    spans "再起動の手順を追う。ジャーナルも確認する。" == ["再起動の手順を追う。","ジャーナルも確認する。"] &&
    spans "Read the literal `f(a. b)`. Check the restart." ==
      ["Read the literal `f(a. b)`.","Check the restart."] &&
    spans "Read the literal ``a ` b. c``. Check the restart." ==
      ["Read the literal ``a ` b. c``.","Check the restart."] &&
    spans "Open https://example.invalid/log and check v1.2.3" == [])
    "demand spans depend on question marks or split a literal"
  let prose := "Identify why the service could not start on the latest release and determine which configuration option controls the timeout reported during restart"
  let [leading, trailing] := spans prose | throw (IO.userError "running prose did not get two bounded spans")
  check (prose.startsWith leading && prose.endsWith trailing &&
    prose.length < leading.length + trailing.length) "prose spans lost original bytes or overlap"
  let one : KeyedProtocol.Choice := ⟨0,2,3,4,[⟨0,"original"⟩],[]⟩
  let second := {one with windows := [⟨1,"later"⟩]}
  let foreign := {one with source := 1}
  let weak := {one with owner := 6}
  let primary : KeyedProtocol.Response := ⟨[one,weak],[0],[]⟩
  let part : KeyedProtocol.Response := ⟨[foreign,second],[0,1],[]⟩
  let merged ← IO.ofExcept (KeyedSearchProvider.mergeRankings [primary,part])
  check (merged.ranked == [{one with windows := one.windows ++ second.windows},foreign,weak] &&
    merged.related == [0,1]) "source scope, separate admission, or original window was lost"
  let bounded ← IO.ofExcept (KeyedSearchProvider.mergeRankings [primary,part,part] true)
  check (bounded.ranked == [foreign,{one with windows := one.windows ++ second.windows},weak] &&
    bounded.related == [0,1]) "a repeated subquestion admitted extra owners or hid the full query"
  let scopedRanks ← IO.ofExcept (KeyedSearchProvider.mergeRankings [primary,part] true true)
  check ((scopedRanks.ranked[1]?.map (·.anchors)) == some (one.windows ++ second.windows))
    "merged windows lost the original leading position of a separate query"
  check ((KeyedSearchProvider.mergeRankings [primary,{part with ranked := [{second with work := 9}]}]).isOk == false)
    "different owners' windows were merged across Work identities"

private def prepare (source : Snapshot) :
    IO (VectorMatrix.Ready × RetrievalResearch.Index.Result) := do
  let root := (← Sidecar.prepare (Sidecar.Owner.ofSnapshot source) .database).semantic
  let keys := (← SourceCatalogue.references source).toList.map Prod.fst
  let metadata := (toJson (⟨1,1,1,1,1,1,128,16,true⟩ : SearchProvider.EncodingCoverage)).compress
  let _ ← VectorMatrix.ensureUsing root MiniLM.model SearchProvider.encoderContract keys fun key =>
    return ⟨key,metadata,vector⟩
  let some matrix ← VectorMatrix.open? root MiniLM.model SearchProvider.encoderContract |
    throw (IO.userError "test matrix did not open")
  let _ ← WindowOwners.refresh source .database
  let lexical ← RetrievalResearch.Index.warm source .database
  let _ ← PartitionBuild.prepare root MiniLM.model SearchProvider.encoderContract source matrix
  return (matrix,lexical)

private def checkFocusContinuity (base captured : Snapshot) (kept removed added : Nat) : IO Unit := do
  let query := "inspect sharedterm kept removed newlydurable"
  let requested := #[(17,kept),(35,removed),(58,added)]
  let original ← RetrievalResearch.Index.focusTermsFor base query requested
  let some surviving := original[17]? | throw (IO.userError "prepared original has no focus terms")
  check (surviving.owner.contains "Pinspect" &&
    surviving.windows.any (·.contains "Psharedterm") &&
    surviving.windows.all (!·.contains "Pinspect") && original.size == 2)
    "window proof fixture did not distinguish Work terms from original evidence"
  let exact ← RetrievalResearch.Index.focusTermsFor captured query requested
  check exact.isEmpty "fixture unexpectedly prepared the updated source"
  let some borrowed ← RetrievalResearch.Index.focusBasis? captured true |
    throw (IO.userError "missing retained focus basis")
  check (borrowed.basis.head == base.head && borrowed.changed.contains removed &&
    borrowed.changed.contains added && !borrowed.changed.contains kept)
    "focus reused a different publication or skipped a change in its lineage"
  let inherited ← RetrievalResearch.Index.focusTermsFor captured query requested true
  check (inherited.size == 1 && inherited[17]? == some surviving)
    "focus hid a retained original or reused terms on a changed owner"
  let otherDB ← PageMap.create (captured.directory.parent.getD captured.directory / "other-project.egg")
    "separate project focus fixture"
  let (other, coincident) ← publish otherDB "otherproject"
  let _ ← RetrievalResearch.Index.warm other .database
  let isolated ← RetrievalResearch.Index.focusTermsFor other query #[(17,coincident)] true
  check (coincident == kept && isolated[17]?.isSome && isolated[17]? != some surviving)
    "same local owner ordinal crossed project term dictionaries"

def main (args : List String) : IO Unit := do
  checkDemandRanking
  let [directory] := args | throw (IO.userError "expected a fresh fixture directory")
  let directory : System.FilePath := .mk directory
  check (!(← directory.pathExists)) "fixture must be new"
  IO.FS.createDirAll directory
  checkPublishedHead directory
  checkPublicationParents directory
  let empty ← PageMap.create (directory / "source.egg") "keyed publication delta fixture"
  let (first,kept) ← publish empty "kept"
  let (base,removed) ← publish first "removed"
  let (before,_) ← prepare base
  let (captured,added) ← publish base "newlydurable" [removed] 130
  checkFocusContinuity base captured kept removed added
  let (newer,future) ← publish captured "futureonly"
  let (after,lexical) ← prepare newer
  check (lexical.mode == "publication-delta" && lexical.added == 2 && lexical.removed == 1 &&
    lexical.hydrated == 2 && lexical.examinedOwners == 133)
    "focus publication recompiled unchanged owners or lost a delta edit"
  let ready ← RetrievalResearch.Index.focusTermsFor newer "kept removed newlydurable futureonly"
    #[(0,kept),(1,removed),(2,added),(3,future)]
  check (ready.size == 3 && ready[1]?.isNone &&
    ready[2]?.any (fun terms => terms.owner.contains "Pnewlydurable") &&
    ready[3]?.any (fun terms => terms.owner.contains "Pfutureonly"))
    "published focus lost a surviving or newly indexed owner"
  let oldRequest ← RetrievalResearch.Index.focusTermsFor captured "futureonly kept" #[(0,kept),(1,future)] true
  check (oldRequest.size == 1 && oldRequest[0]?.any (fun terms => terms.owner == ["Pkept"]) &&
    oldRequest[1]?.isNone) "focus borrowed a future row or missed the retained earlier view"
  let root := (← Sidecar.locate base .database).semantic
  let options : SearchProvider.Options := {cache := root,models := directory / "unused-models"}
  check (before.snapshot.head != after.snapshot.head) "fixture did not advance numerical storage"
  check ((← WindowOwners.openShared? captured).isNone && (← RetrievalResearch.Index.open? captured).isNone)
    "fixture unexpectedly prepared the skipped source"
  let rejections ← IO.mkRef (#[] : Array (Nat × String))
  let some view ← KeyedSearchProvider.readView captured options true (some rejections) |
    throw (IO.userError "skipped publication lost its prepared vector ancestry")
  check ((← rejections.get) == #[(captured.head.revision,"window-owners")])
    "view diagnostic did not identify the absent current window index"
  check (view.basis.head == base.head && view.partition.any (fun pair => pair.1.header.basis.matrix == before.snapshot.head))
    "overlay substituted a future source or projection"
  let .overlay changes := view.cut | throw (IO.userError "expected the captured publication delta")
  check (changes.original.owners.length == 132 && changes.owners.length == 2 &&
    changes.owners.contains added && changes.owners.contains removed)
    "search allowance did not isolate changed candidates at either endpoint"
  let ranked ← view.query "sharedterm newlydurable" none
  check (ranked.ranked == [added,kept] && !ranked.ranked.contains removed && !ranked.ranked.contains future)
    "lexical overlay lost the new original or kept an invalid owner"
  let confirmed ← LexicalAdvice.originals ranked ranked.ranked
  check (confirmed.map (·.owner) == [added,kept]) "overlay choices were not consumed at the original pinned source"
  let request : KeyedProtocol.Request := ⟨"sharedterm newlydurable",#[KeyedProtocol.Scope.ofSnapshot captured],4096,8192,none⟩
  let plan ← KeyedSearchProvider.planSource captured 0 1 options true request #[Json.str vector]
  check (plan.choices.any (·.owner == kept) && plan.choices.any (·.owner == added) &&
    !plan.choices.any (fun choice => choice.owner == removed || choice.owner == future) &&
    plan.changed.contains added && !plan.changed.contains kept)
    "combined keyed plan did not distinguish prepared and pending owners"
  let cold : Snapshot := {captured with head := {captured.head with authority := "foreign"}}
  let foreign ← try KeyedSearchProvider.priorView cold options true catch _ => pure none
  check foreign.isNone "foreign editor history was accepted"
  unless (← PageMap.pin newer.directory).head == newer.head do
    throw (IO.userError "query changed the stored source")
  IO.println "checked retained focus terms, separated project dictionaries, skipped publication and exact lexical order"

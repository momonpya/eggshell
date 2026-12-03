module
public import Eggshell.KeyedProtocol
public import Eggshell.SearchProvider
public import PartitionBuild
public import Eggshell.LexicalReads
public import Eggshell.LexicalAdvice

@[expose] public section
namespace Eggshell.KeyedSearchProvider
open Lean DB Persistence.Store SearchProvider

structure Lexical where
  ranked : List Nat
  anchors : List Nat
  deriving Inhabited

/-- Preserve the original ranked positions. A directory prevents a repeated
linear list walk for every result of a large posting set. -/
def originalOwners (rows positions : List Nat) : List Nat :=
  positions.filterMap (rows[·]?)

def originalOwnersIndexed (rows positions : List Nat) : List Nat :=
  let directory := rows.toArray
  positions.filterMap (directory[·]?)

@[csimp] theorem originalOwners_compiled : originalOwners = originalOwnersIndexed := by
  funext rows positions
  simp [originalOwners,originalOwnersIndexed]

def lexical (source : Snapshot) (queryText : String) (receipt : Option String) :
    IO LexicalAdvice.Result := LexicalAdvice.query source queryText receipt

def add (choices : Array KeyedProtocol.Choice) (table : Std.HashMap (Nat × Nat) Nat)
    (source : Nat) (window : String) (row : WindowOwners.Occurrence) :
    IO (Array KeyedProtocol.Choice × Std.HashMap (Nat × Nat) Nat) := do
  let original : KeyedProtocol.Window := ⟨row.position,window⟩
  if let some index := table[(source,row.owner)]? then
    let some known := choices[index]? | throw (IO.userError "invalid keyed owner directory")
    unless known.work == row.work && known.ordinal == row.ordinal do
      throw (IO.userError "keyed postings disagree about original owner")
    if let some previous := known.windows.find? (·.position == row.position) then
      unless previous == original do throw (IO.userError "keyed postings disagree about original window")
      return (choices,table)
    return (choices.set! index {known with windows := known.windows ++ [original]},table)
  else
    return (choices.push ⟨source,row.owner,row.work,row.ordinal,[original]⟩,
      table.insert (source,row.owner) choices.size)

def canonicalWindows (choice : KeyedProtocol.Choice) : KeyedProtocol.Choice :=
  {choice with windows := choice.windows.mergeSort (fun a b => a.position ≤ b.position)}

theorem canonical_windows_preserved (choice : KeyedProtocol.Choice) :
    (canonicalWindows choice).windows.Perm choice.windows :=
  List.mergeSort_perm _ _

def canonical (choices : List KeyedProtocol.Choice) : List KeyedProtocol.Choice :=
  (choices.map canonicalWindows).mergeSort fun a b =>
    a.source < b.source || (a.source == b.source &&
      (a.ordinal < b.ordinal || (a.ordinal == b.ordinal && a.owner ≤ b.owner)))

def originalIdentity (choice : KeyedProtocol.Choice) : Nat × Nat × Nat × Nat :=
  (choice.source,choice.owner,choice.work,choice.ordinal)

theorem canonical_original_identities (choices : List KeyedProtocol.Choice) :
    ((canonical choices).map originalIdentity).Perm (choices.map originalIdentity) := by
  have h := (List.mergeSort_perm (choices.map canonicalWindows) (fun a b =>
    a.source < b.source || (a.source == b.source &&
      (a.ordinal < b.ordinal || (a.ordinal == b.ordinal && a.owner ≤ b.owner))))).map originalIdentity
  have kept : (choices.map canonicalWindows).map originalIdentity = choices.map originalIdentity := by
    rw [List.map_map]
    rfl
  rw [kept] at h
  exact h

def partition? (source : Snapshot) (options : SearchProvider.Options) (historical : Bool) :
    IO (Option (VectorPartition.Ready × Sidecar.Storage)) := do
  for storage in [.database,.user] do
    let root := (← Sidecar.locate source storage).semantic
    if let some matrix ← try VectorMatrix.open? root options.model encoderContract catch _ => pure none then
      if let some partition ← try PartitionBuild.open? root options.model encoderContract source matrix historical
          catch _ => pure none then
        return some (partition,storage)
  return none

inductive SourceCut (basis source : PageMap.Head) where
  | exact (equal : basis = source)
  | overlay (delta : SourceDelta.CandidateDelta basis source)

def SourceCut.historical : SourceCut basis source → Bool
  | .exact _ => false
  | .overlay _ => true

structure ReadView (source : Snapshot) where
  basis : Snapshot
  owners : WindowOwners.Ready
  lexical : RetrievalResearch.Index.Reader basis
  partition : Option (VectorPartition.Ready × Sidecar.Storage)
  cut : SourceCut basis.head source.head

theorem ReadView.on_source_lineage (view : ReadView source) :
    SourceDelta.Lineage view.basis.head source.head := by
  cases view.cut with
  | exact equal => rw [equal]; exact .same _
  | overlay delta => exact delta.original.lineage

abbrev ViewRejections := IO.Ref (Array (Nat × String))

def noteRejectedCut (rejections : Option ViewRejections) (head : PageMap.Head) (stage : String) : IO Unit := do
  if let some trace := rejections then trace.modify (·.push (head.revision,stage))

def openView (source basis : Snapshot) (options : SearchProvider.Options) (numerical : Bool)
    (cut : SourceCut basis.head source.head) (rejections : Option ViewRejections := none) :
    IO (Option (ReadView source)) := do
  let some owners ← WindowOwners.openShared? basis | do
    noteRejectedCut rejections basis.head "window-owners"
    return none
  let some lexical ← RetrievalResearch.Index.open? basis | do
    noteRejectedCut rejections basis.head "lexical"
    return none
  let partition ← if numerical then partition? basis options cut.historical else pure none
  if numerical && partition.isNone then
    noteRejectedCut rejections basis.head "vector-partition"
    return none
  return some {basis,owners,lexical,partition,cut}

/-- Read the bounded publication catalogue only when the requested cut has
no complete view. Every candidate must still be on the pinned source chain. -/
def priorCuts (source : Snapshot) (storage : Sidecar.Storage) : IO (List PageMap.Head) := do
  let some index ← PageMap.open? (← WindowOwners.folder source storage) | return []
  unless index.head.authority == WindowOwners.authority source.head.identity do
    throw (IO.userError "foreign window-owner index authority")
  let some catalogue ← PageMap.open? (PreparedRoot.path index) | return []
  unless catalogue.head.authority == PreparedRoot.authority source.head index.head do
    throw (IO.userError "foreign prepared-root catalogue")
  let heads ← catalogue.foldRange ⟨"view:", "view;"⟩ (fun heads row => do
    let some raw := row.2 | return heads
    let view ← PreparedRoot.decode raw
    let head := view.source
    if row.1 == PreparedRoot.key head && head.revision < source.head.revision &&
        source.head.revision-head.revision ≤ 128 then return head :: heads
    return heads) []
  return heads.mergeSort (fun a b => a.revision ≥ b.revision)

def priorView (source : Snapshot) (options : SearchProvider.Options) (numerical : Bool)
    (rejections : Option ViewRejections := none) :
    IO (Option (ReadView source)) := do
  let project ← priorCuts source .database
  let localCuts ← priorCuts source .user
  for head in (project ++ localCuts).eraseDups.mergeSort (fun a b => a.revision ≥ b.revision) do
    let some history ← PageMap.HistoryReader.make? source head | do
      noteRejectedCut rejections head "source-history"
      continue
    let some delta ← SourceDelta.read? source history.snapshot.head | do
      noteRejectedCut rejections head "source-lineage"
      continue
    if delta.records > 128 then
      noteRejectedCut rejections head "source-delta-bound"
      continue
    let changed ← SourceDelta.candidates history.snapshot source delta
    if changed.owners.length > 128 then
      noteRejectedCut rejections head "candidate-delta-bound"
      continue
    if let some base ← openView source history.snapshot options numerical (.overlay changed) rejections then
      return some base
  return none

def readView (source : Snapshot) (options : SearchProvider.Options) (numerical : Bool)
    (rejections : Option ViewRejections := none) :
    IO (Option (ReadView source)) := do
  if let some exact ← openView source source options numerical (.exact rfl) rejections then
    return some exact
  priorView source options numerical rejections

def routedUsing (source : Snapshot) (partition : VectorPartition.Ready) (storage : Sidecar.Storage)
    (queries : Array Json) (sourceIndex sourceCount keys : Nat)
    (receipt : Option String := none) : IO VectorPartition.Nominations := do
  unless !queries.isEmpty && sourceCount > 0 do throw (IO.userError "empty keyed query scope")
  let vectors ← queries.mapM fun query => do
    let hex ← IO.ofExcept query.getStr?
    IO.ofExcept (VectorMatrix.decodeHex hex >>= VectorPartition.decode)
  let quota := PartitionBuild.share keys sourceCount sourceIndex
  let began ← IO.monoMsNow
  let result ← VectorPartition.nominate partition vectors quota
  Receipt.observe receipt ("keyed-partition-"++source.head.identity) (Json.mkObj [
    ("basis",toJson partition.header.basis),("source",toJson source.head),("storage",toJson storage),
    ("keys",toJson result.val.keys.length),("keyAllowance",toJson quota),
    ("postingRows",toJson result.val.physicalRows),("postingAllowance",toJson (2*quota)),
    ("cells",toJson result.val.visitedCells),("totalCells",toJson result.val.totalCells),
    ("unseenVectorKeys",toJson (result.val.totalPoints-result.val.keys.length)),
    ("partialCell",toJson result.val.partialCell),("safeFloatPruning",toJson false),
    ("elapsedMs",toJson ((← IO.monoMsNow)-began))])
  return result.val

def routed (source : Snapshot) (options : SearchProvider.Options) (queries : Array Json)
    (sourceIndex sourceCount keys : Nat) (receipt : Option String := none) : IO VectorPartition.Nominations := do
  let some (partition,storage) ← partition? source options false |
    throw (IO.userError "source discovery partition is pending explicit warm")
  routedUsing source partition storage queries sourceIndex sourceCount keys receipt

def ReadView.query (view : ReadView source) (text : String) (receipt : Option String) :
    IO LexicalAdvice.Result :=
  match view.cut with
  | .exact _ => LexicalAdvice.queryUsing source view.lexical [] text receipt
  | .overlay delta => LexicalAdvice.queryOverlay source view.lexical delta text receipt

def ReadView.nominate (view : ReadView source) (queries : Array Json) (sourceIndex sourceCount keys : Nat)
    (receipt : Option String) : IO VectorPartition.Nominations :=
  match view.partition with
  | some (partition,storage) => routedUsing source partition storage queries sourceIndex sourceCount keys receipt
  | none => pure ⟨[],0,0,0,false,0⟩

def ReadView.observe (view : ReadView source) (receipt : Option String) : IO Unit := do
  if let .overlay delta := view.cut then
    Receipt.observe receipt ("keyed-source-delta-"++source.head.identity) (Json.mkObj [
      ("source",toJson source.head),("preparedSource",toJson view.basis.head),
      ("changedOwners",toJson delta.owners.length),
      ("publicationOwners",toJson delta.original.owners.length),("advisoryOnly",toJson true)])

/-- Translate score-local positions back to the original source coordinates.
Compacting the score domain must never renumber an original window. -/
def project (choices : Array KeyedProtocol.Choice) (response : SemanticMatcher.IndexedResponse) :
    Except String (List KeyedProtocol.Choice × List Nat) := do
  let mut ranked := []
  let mut positions : Std.HashMap Nat Nat := {}
  for (candidate,rank) in response.ranked.zipIdx do
    let some choice := choices[candidate]? | throw "keyed scorer names a foreign owner"
    let evidence := (response.evidence.find? (·.document == candidate)).map (·.indices) |>.getD []
    let windows ← evidence.mapM fun position => do
      let some window := choice.windows[position]? | throw "keyed scorer names a foreign window"
      return window
    ranked := {choice with windows} :: ranked
    positions := positions.insert candidate rank
  let related ← response.related.mapM fun candidate => do
    let some position := positions[candidate]? | throw "keyed scorer selected an unranked owner"
    return position
  return (ranked.reverse,related)

structure SourcePlan where
  choices : Array KeyedProtocol.Choice
  lexical : Lexical
  changed : Std.HashSet Nat
  coverage : KeyedProtocol.Coverage

def planSource (source : Snapshot) (index count : Nat) (options : SearchProvider.Options)
    (numerical : Bool) (request : KeyedProtocol.Request) (queries : Array Json) : IO SourcePlan := do
  let population ← getNat source.get "candidates"
  if population == 0 then return ⟨#[],⟨[],[]⟩,{},⟨index,0,0,0,0,0,0,[],0,0,true,0,0,false⟩⟩
  let trace ← if request.receipt.isSome && (← IO.getEnv "EGGSHELL_STUDY_KEYED_VIEWS") == some "1" then
    some <$> IO.mkRef (#[] : Array (Nat × String))
    else pure none
  let view ← readView source options numerical trace
  if let some trace := trace then
    let stage := if numerical then "keyed-vector-view-" else "keyed-lexical-view-"
    Receipt.observe request.receipt (stage ++ source.head.identity) (Json.mkObj [
      ("sourceRevision",toJson source.head.revision),("numerical",toJson numerical),
      ("selectedRevision",toJson (view.map (·.basis.head.revision))),("rejected",toJson (← trace.get))])
  let some view := view |
    throw (IO.userError "source discovery has no complete view or bounded prepared ancestor")
  let ranked ← view.query request.query request.receipt
  let nomination ← view.nominate queries index count request.keys request.receipt
  let allowance := request.rows/count + (if index < request.rows%count then 1 else 0)
  let selected ← WindowOwners.lookup view.owners nomination.keys (allowance*3/4)
  let mut remaining := allowance-selected.val.physicalRows
  let mut choices : Array KeyedProtocol.Choice := #[]
  let mut table : Std.HashMap (Nat × Nat) Nat := {}
  for (key,row) in selected.val.occurrences do
    if ranked.changed.contains row.owner then continue
    let updated ← add choices table index key row
    choices := updated.1; table := updated.2
  let wanted := hashDistinct (ranked.ranked.take options.topK ++ ranked.anchors.take options.anchorK)
  let documents ← LexicalAdvice.originals ranked wanted request.receipt
  let mut omitted := 0
  for document in documents do
    let ordinal ← getNat source.get (key "member" document.owner)
    for (key,position) in document.windows.zipIdx do
      if remaining == 0 then
        omitted := omitted+1
        continue
      remaining := remaining-1
      let updated ← add choices table index key ⟨document.owner,document.work,ordinal,position⟩
      choices := updated.1; table := updated.2
  view.observe request.receipt
  let coverage : KeyedProtocol.Coverage := ⟨index,population,nomination.totalPoints,nomination.visitedCells,
    nomination.totalCells,nomination.keys.length,selected.val.physicalRows,
    selected.val.partialKeys,wanted.length,choices.size,true,omitted,
    nomination.totalPoints-nomination.keys.length,nomination.partialCell⟩
  return ⟨choices,⟨ranked.ranked,ranked.anchors⟩,ranked.changed,coverage⟩

/-- The wire carries source scopes, not a document catalogue. Vector keys and
postings nominate a bounded score domain. Coverage remains advisory. -/
def handle (options : SearchProvider.Options) (child : Option Encoder) (request : KeyedProtocol.Request) : IO Json := do
  unless request.keys ≤ 4096 && request.rows ≤ 8192 && options.topK ≤ 128 && options.anchorK ≤ 128 do
    throw (IO.userError "excess keyed request allowance")
  let sources ← request.sources.mapM KeyedProtocol.Scope.pin
  let queries : Array Json ← match child with
    | none => pure #[]
    | some child => do
      let privateOptions ← queryOptions options
      store privateOptions child [request.query] true
      IO.ofExcept (← vectors privateOptions request.query).getArr?
  let plans ← sources.toList.zipIdx.mapM fun (source,index) =>
    planSource source index sources.size options child.isSome request queries
  let plans := plans.toArray
  -- Float-score ties and within-owner evidence ties use the original order,
  -- not the order in which approximate cells happened to nominate them.
  let choices := (canonical (plans.toList.flatMap fun plan => plan.choices.toList)).toArray
  let mut table : Std.HashMap (Nat × Nat) Nat := {}
  for (choice,index) in choices.toList.zipIdx do
    table := table.insert (choice.source,choice.owner) index
  let candidates ← choices.mapM fun choice => do
    let some scope := request.sources[choice.source]? | throw (IO.userError "foreign keyed score source")
    return Json.mkObj [("id",toJson choice.owner),("cache",toJson scope.owner),
      ("windows",toJson (choice.windows.map (·.key)))]
  let lookup := fun (source : Nat) (owners : List Nat) => owners.filterMap (fun owner => table[(source,owner)]?)
  let lexical := SearchRank.fused (plans.toList.zipIdx.map fun (plan,source) => lookup source plan.lexical.ranked)
  let anchors := SearchRank.fused (plans.toList.zipIdx.map fun (plan,source) => lookup source plan.lexical.anchors)
  let lexicalOnly := choices.toList.zipIdx.foldl (fun indices (choice,position) =>
    if (plans[choice.source]?).any (fun plan => plan.changed.contains choice.owner) then
      indices.insert position else indices)
    ({} : Std.HashSet Nat)
  let input := Json.mkObj [("documents",toJson candidates),("lexical",toJson lexical),
    ("anchors",toJson anchors),("receipt",toJson request.receipt),("purpose",toJson "keyed-discovery")]
  let result ← handleIndexed options child request.query input unavailableRepair lexicalOnly
  let response ← IO.ofExcept (fromJson? result : Except String SemanticMatcher.IndexedResponse)
  let (ranked,related) ← IO.ofExcept (project choices response)
  let output : KeyedProtocol.Response := ⟨ranked,related,plans.toList.map (·.coverage)⟩
  let _ ← IO.ofExcept (KeyedProtocol.check sources output)
  Receipt.observe request.receipt "keyed-coverage" (toJson output.coverage)
  return toJson output

def run (arguments : List String) : IO UInt32 := SearchProvider.withProvider arguments fun options child => do
    let stdin ← IO.getStdin
    let stdout ← IO.getStdout
    repeat
      let line ← stdin.getLine
      if line.isEmpty then break
      try
        let request ← IO.ofExcept (Json.parse line >>= fromJson? (α := KeyedProtocol.Request))
        stdout.putStrLn (← handle options child request).compress
        stdout.flush
      catch error =>
        stdout.putStrLn (Json.mkObj [("error",toJson error.toString)]).compress
        stdout.flush
    return 0

end Eggshell.KeyedSearchProvider

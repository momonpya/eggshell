module
public import Eggshell.Retrieval.Vector.KeyedProtocol
public import Eggshell.Retrieval.SearchProvider
public import Eggshell.Retrieval.Vector.PartitionBuild
public import Eggshell.Retrieval.LexicalReads
public import Eggshell.Retrieval.LexicalAdvice
public import Eggshell.Retrieval.Synapses.SynapseProvenance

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
  if let some target := rejections then target.modify (·.push (head.revision,stage))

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
  let some index ← Sidecar.openIndex? (← WindowOwners.folder source storage) | return []
  unless index.head.authority == WindowOwners.authority source.head.identity do
    throw (IO.userError "foreign window-owner index authority")
  let some catalogue ← Sidecar.openIndex? (PreparedRoot.path index) | return []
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

/-- A retained component is an advisory directory. Each selected row must
still name the same live candidate in the query's pinned source. -/
def retainedSource (source workspace : Snapshot) : IO (Option Snapshot) := do
  let some catalogue ← PageMap.open? (PreparedRoot.path workspace) | return none
  unless catalogue.head.authority == PreparedRoot.authority source.head workspace.head do return none
  let some latest ← PreparedRoot.read? catalogue "latest" | return none
  return (← PageMap.HistoryReader.make? source latest.source).map (·.snapshot)

structure NominationView where
  revision : Nat
  owners : WindowOwners.Ready
  partition : Option (VectorPartition.Ready × Sidecar.Storage)
  ranked : LexicalAdvice.Result
  retainedMatrix : Option VectorMatrix.Ready := none

def retainedLexical (source : Snapshot) (request : KeyedProtocol.Request) :
    IO (Option LexicalAdvice.Result) := do
  if let some reader ← RetrievalResearch.Index.open? source then
    return some (← LexicalAdvice.queryUsing source reader [] request.query request.receipt)
  for storage in [.database,.user] do
    let result ← try do
      let some index ← PageMap.open? (← RetrievalResearch.Index.path source storage) | pure none
      let some basis ← retainedSource source index | pure none
      let some reader ← RetrievalResearch.Index.openAt? basis storage | pure none
      some <$> LexicalAdvice.queryUsing source reader [] request.query request.receipt
      catch _ => pure none
    if result.isSome then return result
  return none

def retainedView (source : Snapshot) (options : SearchProvider.Options)
    (request : KeyedProtocol.Request) : IO (Option NominationView) := do
  let currentOwners ← WindowOwners.openShared? source
  for storage in [.database,.user] do
    let root := (← Sidecar.locate source storage).semantic
    let result ← try do
      let some matrix ← VectorMatrix.open? root options.model encoderContract | pure none
      let some index ← PageMap.open? (PartitionBuild.folder root options.model encoderContract) | pure none
      let some basis ← retainedSource source index | pure none
      let some partition ← PartitionBuild.open? root options.model encoderContract basis matrix true | pure none
      let some owners ← (if currentOwners.isSome then pure currentOwners else WindowOwners.openShared? basis) |
        pure none
      let some ranked ← retainedLexical source request | pure none
      pure (some ({
        revision := basis.head.revision, owners, partition := some (partition,storage),
        ranked, retainedMatrix := some matrix } : NominationView))
      catch _ => pure none
    if result.isSome then return result
  return none

def liveOrdinal? (source : Snapshot) (owner : Nat) : IO (Option Nat) := do
  let some candidate ← source.get (key "candidate" owner) | return none
  unless (← IO.ofExcept (payloadSize (some candidate))) == 1 do return none
  let ordinal ← getNat source.get (key "member" owner)
  if (← getNat source.get (key "searchCandidate" ordinal)) == owner then return some ordinal
  return none

def planSource (source : Snapshot) (index count : Nat) (options : SearchProvider.Options)
    (numerical : Bool) (request : KeyedProtocol.Request) (queries : Array Json)
    (literalOwners : List Nat := []) : IO SourcePlan := do
  let population ← getNat source.get "candidates"
  if population == 0 then return ⟨#[],⟨[],[]⟩,{},⟨index,0,0,0,0,0,0,[],0,0,true,0,0,false⟩⟩
  let trace ← if request.receipt.isSome && (← IO.getEnv "EGGSHELL_STUDY_KEYED_VIEWS") == some "1" then
    some <$> IO.mkRef (#[] : Array (Nat × String))
    else pure none
  let standard ← readView source options numerical trace
  let retained ← if numerical && (standard.isNone ||
      (standard.any (·.cut.historical) && (← RetrievalResearch.Index.open? source).isSome)) then
    retainedView source options request
    else pure none
  let view ← match retained, standard with
    | some view, _ => pure (some view)
    | none, none => pure none
    | none, some view => do
      let ranked ← view.query request.query request.receipt
      pure (some ({
        revision := view.basis.head.revision, owners := view.owners,
        partition := view.partition, ranked } : NominationView))
  if let some rejectedViews := trace then
    let stage := if numerical then "keyed-vector-view-" else "keyed-lexical-view-"
    Receipt.observe request.receipt (stage ++ source.head.identity) (Json.mkObj [
      ("sourceRevision",toJson source.head.revision),("numerical",toJson numerical),
      ("selectedRevision",toJson (view.map (·.revision))),("rejected",toJson (← rejectedViews.get))])
  let some view := view |
    throw (IO.userError "source discovery has no usable prepared index")
  let ranked := view.ranked
  let nomination ← match view.partition with
    | some (partition, storage) => routedUsing source partition storage queries index count request.keys request.receipt
    | none => pure ⟨[],0,0,0,false,0⟩
  let allowance := request.rows/count + (if index < request.rows%count then 1 else 0)
  let selected ← WindowOwners.lookup view.owners nomination.keys (allowance*3/4)
  let mut remaining := allowance-selected.val.physicalRows
  let mut choices : Array KeyedProtocol.Choice := #[]
  let mut table : Std.HashMap (Nat × Nat) Nat := {}
  let retained := view.retainedMatrix.isSome
  let mut changed := ranked.changed
  let wanted := hashDistinct (literalOwners ++ ranked.ranked.take options.topK ++ ranked.anchors.take options.anchorK)
  let documents ← if retained then do
    let owners ← wanted.filterM fun owner =>
      return (← liveOrdinal? source owner).any fun ordinal =>
        (ranked.ordinals[owner]?).all (· == ordinal)
    SourceDelta.documents source owners
  else LexicalAdvice.originals ranked wanted request.receipt
  let mut checked : Std.HashMap Nat (Option (Nat × SearchDocument)) := {}
  for (window,row) in selected.val.occurrences do
    if ranked.changed.contains row.owner then continue
    if retained && view.owners.manifest.source != source.head then
      let live ← match checked[row.owner]? with
        | some live => pure live
        | none => do
          let ordinal ← liveOrdinal? source row.owner
          let live ← match ordinal with
            | none => pure none
            | some ordinal => do
              pure ((← SourceDelta.documents source [row.owner]).head?.map (ordinal, ·))
          checked := checked.insert row.owner live
          pure live
      unless live.any (fun (ordinal, document) =>
          ordinal == row.ordinal && document.work == row.work &&
            document.windows[row.position]? == some window) do continue
    let updated ← add choices table index window row
    choices := updated.1; table := updated.2
  let mut omitted := 0
  for document in documents do
    let ordinal ← getNat source.get (key "member" document.owner)
    for (key,position) in document.windows.zipIdx do
      if let some i := table[(index,document.owner)]? then
        if let some choice := choices[i]? then
          if choice.windows.any (·.position == position) then
            -- A duplicate is free, but still requires exact agreement.
            let _ ← add choices table index key ⟨document.owner,document.work,ordinal,position⟩
            continue
      if remaining == 0 then
        omitted := omitted+1
        continue
      remaining := remaining-1
      let updated ← add choices table index key ⟨document.owner,document.work,ordinal,position⟩
      choices := updated.1; table := updated.2
  if let some matrix := view.retainedMatrix then
    for (choice, position) in choices.toList.zipIdx do
      let prepared ← choice.windows.filterM fun window =>
        return (← matrix.snapshot.get ("row:" ++ window.key)).isSome
      if prepared.isEmpty then
        changed := changed.insert choice.owner
      else
        choices := choices.set! position {choice with windows := prepared}
    Receipt.observe request.receipt ("keyed-retained-vector-"++source.head.identity) (Json.mkObj [
      ("preparedRevision", toJson view.revision), ("sourceRevision", toJson source.head.revision),
      ("lexicalBasisRevision", toJson ranked.basis.head.revision), ("advisoryOnly", toJson true)])
  if !retained then
    if let some view := standard then view.observe request.receipt
  let coverage : KeyedProtocol.Coverage := ⟨index,population,nomination.totalPoints,nomination.visitedCells,
    nomination.totalCells,nomination.keys.length,selected.val.physicalRows,
    selected.val.partialKeys,wanted.length,choices.size,true,omitted,
    nomination.totalPoints-nomination.keys.length,nomination.partialCell⟩
  return ⟨choices,⟨ranked.ranked,ranked.anchors⟩,changed,coverage⟩

inductive EvidenceKind where
  | interpretation | output | file | named
  deriving BEq, Inhabited

/-- Identify a native occurrence by the stored work and result positions.
The result is an advisory classification of a ranked original. -/
def namesObservation (work output : Nat) : NodeFrame → Bool
  | .apply .occurrence [(.semantic, result),(.semantic, invoked),(.exact,_),(.exact,_),(.exact,_)] =>
    result == output && invoked == work
  | _ => false

theorem names_observation_binds_work_result (work output : Nat) (observed : NodeFrame)
    (named : namesObservation work output observed = true) :
    ∃ session turn call, observed = .apply .occurrence
      [(.semantic,output),(.semantic,work),(.exact,session),(.exact,turn),(.exact,call)] := by
  unfold namesObservation at named
  split at named
  · rename_i _ result invoked session turn call
    rcases Bool.and_eq_true_iff.mp named with ⟨resultEq,workEq⟩
    refine ⟨session,turn,call,?_⟩
    rw [beq_iff_eq.mp resultEq,beq_iff_eq.mp workEq]
  · contradiction

def literalReferences (text : String) : List String :=
  (text.splitToList (fun c => !(c.isAlpha || c.isDigit || c == '_' || c == '-' || c == '.' || c == '/'))).filterMap fun token =>
    let token := String.ofList ((token.toList.reverse.dropWhile (· == '.')).reverse)
    if token.length ≥ 4 && token.toList.any Char.isAlpha && (token.contains '/' || token.toList.any Char.isDigit)
      then some token else none

/-- A basename with a suffix can identify an original artifact even when the
caller supplies neither a directory nor digits. Trailing sentence periods
are outside the name. -/
def artifactReferences (text : String) : List String :=
  (text.splitToList (fun char =>
    !(char.isAlpha || char.isDigit || ['-','_','.'].contains char))).filterMap fun token =>
    let token := String.ofList ((token.toList.reverse.dropWhile (· == '.')).reverse)
    let parts := token.splitOn "."
    let suffix := parts.getLast?.getD ""
    if parts.length ≥ 2 && (parts.head?.getD "").length ≥ 2 &&
        !suffix.isEmpty && suffix.toList.all Char.isAlpha
      then some token
      else none

#guard artifactReferences "Inspect memory-region.dump." == ["memory-region.dump"]
#guard artifactReferences "For example, e.g. in v6.12." == []

def sourceReferences (text : String) : List String :=
  hashDistinct (literalReferences text ++ artifactReferences text)

def evidenceKind (source : Snapshot) (choice : KeyedProtocol.Choice)
    (references : Std.HashSet String) : IO EvidenceKind := do
  let header ← readOutcomeHeader source choice.owner
  unless header.work == choice.work do return .interpretation
  let native ← header.observations.anyM fun id => do
    let original ← readFrame source source.get id
    pure (namesObservation header.work header.outcome original.frame)
  if !native then return .interpretation
  let reader ← NodeReader.new source
  let records ← reader.sources choice.owner
  if records.any (fun record => record.files.any (·.content.isSome)) then return .file
  if references.isEmpty then return .output
  let .atom := (← readFrame source source.get header.work).frame | return .output
  let size ← IO.ofExcept (payloadSize (← source.get (key "body" header.work)))
  if size > 4096 then return .output
  let bytes ← readChunks source source.get "body" header.work
  let some work := String.fromUTF8? bytes | return .output
  return if (sourceReferences work).any references.contains then .named else .output

/-- Spend the same admission budget on anchored results and original
observations. Preserve already admitted observations and the leading results. -/
def selectObserved (count limit : Nat) (related files outputs named : List Nat) : List Nat :=
  let retained := related.filter (fun id => files.contains id || outputs.contains id || named.contains id)
  let front := related.take 1 ++ named ++ retained
  let extra := (if !named.isEmpty || related.any outputs.contains then [] else outputs.take 1) ++ files ++ outputs
  SearchRank.select count limit front (extra ++ related)

theorem select_observed_bounded (count limit : Nat) (related files outputs named : List Nat) :
    (selectObserved count limit related files outputs named).length ≤ limit :=
  SearchRank.selected_within_budget _ _ _ _

theorem select_observed_in_ranked (count limit : Nat) (related files outputs named : List Nat)
    (id : Nat)
    (selected : id ∈ selectObserved count limit related files outputs named) :
    id < count :=
  SearchRank.selected_is_existing _ _ _ _ _ selected

def literalNominationOwners (source : Snapshot) (references : List String)
    (limit : Nat) : IO (List Nat) := do
  let lists ← references.mapM fun reference => do
    let ranked ← try (·.ranked) <$> LexicalAdvice.query source reference catch _ => pure []
    return ranked.take limit
  return hashDistinct lists.flatten

structure ObservedAdmissions where
  files : Array Nat := #[]
  outputs : Array Nat := #[]
  named : Array Nat := #[]
  interpretations : Std.HashSet (Nat × Nat) := {}

def inspectObservations (sources : Array Snapshot) (ranked : Array KeyedProtocol.Choice)
    (references : Std.HashSet String) (indices : List Nat) (initial : ObservedAdmissions) :
    IO ObservedAdmissions :=
  indices.foldlM (fun state index => do
    let some choice := ranked[index]? | return state
    let some source := sources[choice.source]? | return state
    let some kind ← (try some <$> evidenceKind source choice references catch _ => pure none)
      | return state
    return match kind with
      | .file => {state with files := state.files.push index}
      | .output => {state with outputs := state.outputs.push index}
      | .named => {state with named := state.named.push index}
      | .interpretation => {state with
          interpretations := state.interpretations.insert (choice.source,choice.work)}) initial

/-- Repeated interpretations occupy ranking positions but do not warrant
more evidence probes when the primary inspection failed to find an original
file. Retain every version of observations from other Work. -/
def alternativeObservationProbes (ranked : List KeyedProtocol.Choice)
    (seen : Std.HashSet Nat) (interpreted : Std.HashSet (Nat × Nat)) (limit : Nat) : List Nat :=
  SearchRank.select ranked.length limit [] (ranked.zipIdx.filterMap fun (choice,index) =>
    if seen.contains index || interpreted.contains (choice.source,choice.work)
      then none else some index)

theorem alternative_observation_probes_bounded (ranked : List KeyedProtocol.Choice)
    (seen : Std.HashSet Nat) (interpreted : Std.HashSet (Nat × Nat)) (limit : Nat) :
    (alternativeObservationProbes ranked seen interpreted limit).length ≤ limit :=
  SearchRank.selected_within_budget _ _ _ _

theorem alternative_observation_probes_are_ranked (ranked : List KeyedProtocol.Choice)
    (seen : Std.HashSet Nat) (interpreted : Std.HashSet (Nat × Nat)) (limit index : Nat)
    (member : index ∈ alternativeObservationProbes ranked seen interpreted limit) :
    index < ranked.length :=
  SearchRank.selected_is_existing _ _ _ _ _ member

theorem observation_probe_budget (ranked : List KeyedProtocol.Choice)
    (primary : List Nat) (interpreted : Std.HashSet (Nat × Nat))
    (bounded : primary.length ≤ 64) :
    primary.length + (alternativeObservationProbes ranked (Std.HashSet.ofList primary)
      interpreted (64 - primary.length)).length ≤ 64 := by
  have more := alternative_observation_probes_bounded ranked (Std.HashSet.ofList primary)
    interpreted (64 - primary.length)
  omega

def observedAdmissions (sources : Array Snapshot) (ranked : List KeyedProtocol.Choice)
    (related : List Nat) (lexical exactCandidates : Std.HashSet (Nat × Nat)) (limit : Nat)
    (references : Std.HashSet String) : IO (List Nat) := do
  if related.length < limit || ranked.length ≤ limit || limit ≤ 2 then return related
  let candidates := ranked.toArray
  let exactPositions := ranked.zipIdx.filterMap fun (choice,index) =>
    if exactCandidates.contains (choice.source,choice.owner) then some index else none
  let lexicalPositions := if references.isEmpty then [] else ranked.zipIdx.filterMap fun (choice, index) =>
    if lexical.contains (choice.source,choice.owner) then some index else none
  let scan := SearchRank.select candidates.size (min 64 (4 * limit)) related
    (exactPositions ++ lexicalPositions ++ List.range candidates.size)
  let primary ← inspectObservations sources candidates references scan {}
  let evidence ← if primary.files.isEmpty && primary.named.isEmpty then
      inspectObservations sources candidates references
        (alternativeObservationProbes ranked (Std.HashSet.ofList scan) primary.interpretations
          (64 - scan.length)) primary
    else pure primary
  if evidence.files.isEmpty && evidence.named.isEmpty then return related
  return selectObserved candidates.size limit related (evidence.files.qsort (· < ·)).toList
    (evidence.outputs.qsort (· < ·)).toList (evidence.named.qsort (· < ·)).toList

def sentenceParts : List Char → List Char → List String
  | [], pending => [String.ofList pending.reverse]
  | char :: rest, pending =>
    let next := char :: pending
    let terminal := char == '。' || char == '？' || char == '！' ||
      ((char == '.' || char == '?' || char == '!') && rest.head?.any Char.isWhitespace)
    if terminal then String.ofList next.reverse :: sentenceParts rest []
    else sentenceParts rest next

def identifierParts (text : String) : List String :=
  (text.toLower.splitToList (fun char => !(char.isAlpha || char.isDigit))).filter (! ·.isEmpty)

def identifierRuns (text : String) : List (List String) :=
  (text.splitToList (fun char =>
    !(char.isAlpha || char.isDigit || ['-','_','.','/','@'].contains char))).map identifierParts

def containsParts (name : List String) : List String → Bool
  | [] => false
  | part :: rest => name.isPrefixOf (part :: rest) || containsParts name rest

def asksForRecency (text : String) : Bool :=
  let terms := identifierParts text
  terms.contains "latest" || terms.contains "newest" || containsParts ["most","recent"] terms ||
    (text.splitOn "最新").length > 1 || (text.splitOn "直近").length > 1

structure TemporalScope where
  name : List String
  subjects : List String

/-- An ordering request must identify a subject with a structured name and
surrounding terms. An explicit record locator already has its own admission. -/
def temporalScope (query : String) : Option TemporalScope := do
  if query.length > 8192 then none else
    let clause ← ((sentenceParts query.toList []).filter asksForRecency).getLast?
    let tokens := identifierParts clause
    if tokens.any (fun word => word.toList.any Char.isDigit ||
        ["not","except","excluding","before","until"].contains word) ||
      ["以前","より前","ではなく","除く"].any (fun phrase => (clause.splitOn phrase).length > 1) then none else
    if (literalReferences clause).isEmpty then
      match hashDistinct ((identifierRuns clause).filter (fun name => name.length ≥ 2)) with
      | [name] =>
        let subjects := (identifierParts clause).filter (fun token =>
          token.length ≥ 4 && !name.contains token &&
            !["latest","newest","most","recent"].contains token)
        some ⟨name,subjects⟩
      | _ => none
    else none

def TemporalScope.qualifies (scope : TemporalScope) (work : String) : Bool :=
  let identifiers := identifierRuns work
  identifiers.any (containsParts scope.name) &&
    identifiers.any (fun parts => parts.any scope.subjects.contains)

example : containsParts ["core", "logger"] ["run", "core", "logger"] = true := by decide
example : containsParts ["core", "logger"] ["run", "hardcore", "logger"] = false := by decide
#guard (temporalScope "Find recurrences. Quote the latest incident for core-logger.").isSome
#guard (temporalScope "Quote the latest incident for core-logger-51.").isNone
#guard (temporalScope "Quote the latest finding for core-logger before June.").isNone
#guard (temporalScope "Do not quote the latest finding for core-logger.").isNone
#guard (temporalScope "直近に core-logger が残した記録を引用してください。").isSome

/-- A repeated named input can be compared across ordinals when its recorded
tool, field and all other arguments are the same. The signature is advice
about a family of observations, outside the exact Work equivalence. -/
def observedFamily (scope : TemporalScope) (work : String) : Option String := do
  let operation :: input := work.splitOn "\n" | none
  let data ← (Json.parse (String.intercalate "\n" input)).toOption
  let fields ← data.getObj?.toOption
  let changed := fields.toArray.toList.filterMap fun (key, value) => do
    let text ← value.getStr?.toOption
    let parts := identifierParts text
    if !(containsParts scope.name parts) || (parts.countP (·.toList.all Char.isDigit)) != 1
      then none
      else
        let stem := parts.map fun part =>
          if part.toList.all Char.isDigit then Json.null else toJson part
        some (key,toJson stem)
  let [(key,replacement)] := changed | none
  some (Sha256.hex (toJson (operation, Json.mkObj ((fields.insert key replacement).toArray.toList))).compress.toUTF8)

structure TimedChoice where
  source : Nat
  rank : Nat
  ordinal : Nat
  received : Nat
  subjectMatch : Bool
  family : Option String
  deriving ToJson

/-- Bind the clock to an actual original outcome on the pinned publication.
The local ordinal orders observations when both have no wall clock. -/
def temporalCandidate (scope : TemporalScope) (source : Snapshot)
    (choice : KeyedProtocol.Choice) (rank : Nat) : IO (Option TimedChoice) := do
  let .atom := (← readFrame source source.get choice.work).frame | return none
  let size ← IO.ofExcept (payloadSize (← source.get (key "body" choice.work)))
  if size > 4096 then return none
  let body ← readChunks source source.get "body" choice.work
  let some work := String.fromUTF8? body | return none
  let subjectMatch := scope.qualifies work
  let family := observedFamily scope work
  if !subjectMatch && family.isNone then return none
  if (← getNat source.get (key "member" choice.owner)) != choice.ordinal then return none
  let origins ← Synapses.Provenance.originalOrigins source choice.owner choice.work 4
  if origins.isEmpty then return none
  let received := origins.foldl (fun newest origin => max newest (origin.receivedUnixMs.getD 0)) 0
  return some ⟨choice.source,rank,choice.ordinal,received,subjectMatch,family⟩

def TimedChoice.newer (left right : TimedChoice) : Bool :=
  left.received > right.received ||
    (left.received == right.received && left.ordinal > right.ordinal)

def temporalWinners (qualifiedRows : List TimedChoice) : List TimedChoice :=
  let sources := hashDistinct (qualifiedRows.map (·.source))
  sources.filterMap fun source =>
    let localRows := qualifiedRows.filter (·.source == source)
    let lexical := localRows.filter (·.subjectMatch)
    if !lexical.isEmpty then (lexical.mergeSort TimedChoice.newer).head? else do
      let neighborhoods := localRows.mergeSort (fun left right => left.rank ≤ right.rank)
      let anchor ← neighborhoods.find? fun row => row.family.any fun family =>
        (localRows.countP (·.family == some family)) ≥ 2
      ((localRows.filter (·.family == anchor.family)).mergeSort TimedChoice.newer).head?

def temporalSeeds (count limit : Nat) (winners related : List Nat) : List Nat :=
  SearchRank.select count (min 128 (limit + winners.length)) winners related

theorem temporal_seeds_bound (count limit : Nat) (winners related : List Nat) :
    (temporalSeeds count limit winners related).length ≤ 128 := by
  exact Nat.le_trans (SearchRank.selected_within_budget _ _ _ _) (Nat.min_le_left _ _)

theorem temporal_seed_from_ranked (count limit : Nat) (winners related : List Nat)
    (index : Nat) (selected : index ∈ temporalSeeds count limit winners related) :
    index < count :=
  SearchRank.selected_is_existing _ _ _ _ _ selected

/-- Semantic rank identifies the family. Inspect recent original positions in
that source independently, without rechecking the initial ranked prefix. -/
def recentUnreviewed (ranked : List KeyedProtocol.Choice) (source : Nat)
    (reviewed : Std.HashSet Nat) (limit : Nat) : List (KeyedProtocol.Choice × Nat) :=
  (((ranked.zipIdx).filter (fun (choice,rank) =>
      choice.source == source && !reviewed.contains rank)).mergeSort
    (fun (left,i) (right,j) => left.ordinal > right.ordinal ||
      (left.ordinal == right.ordinal && i ≤ j))).take limit

theorem recent_unreviewed_bounded (ranked : List KeyedProtocol.Choice) (source : Nat)
    (reviewed : Std.HashSet Nat) (limit : Nat) :
    (recentUnreviewed ranked source reviewed limit).length ≤ limit := by
  simp [recentUnreviewed, List.length_take, Nat.min_le_left]

def canRefresh (previous observed : TimedChoice) : Bool :=
  observed.source == previous.source &&
    (previous.family.isSome && observed.family == previous.family &&
      (!previous.subjectMatch || observed.subjectMatch) && observed.newer previous)

theorem refresh_keeps_source (previous observed : TimedChoice)
    (allowed : canRefresh previous observed = true) : observed.source = previous.source :=
  beq_iff_eq.mp (Bool.and_eq_true_iff.mp allowed).1

def refreshTemporalFamily (scope : TemporalScope) (snapshots : Array Snapshot)
    (ranked : List KeyedProtocol.Choice) (reviewed : Std.HashSet Nat)
    (start : TimedChoice) (deadline : Nat) : IO (TimedChoice × Nat) := do
  let some snapshot := snapshots[start.source]? | return (start,0)
  if start.family.isNone then return (start,0)
  let mut latest := start
  let mut checked := 0
  for (choice,rank) in recentUnreviewed ranked start.source reviewed 16 do
    if (← IO.monoMsNow) ≥ deadline then break
    checked := checked+1
    let some observed ← try temporalCandidate scope snapshot choice rank catch _ => pure none | continue
    if canRefresh latest observed then latest := observed
  return (latest,checked)

/-- The time signal only replaces an older qualifying observation in the
same source. An otherwise unrepresented source can supply one bounded seed. -/
def temporalAdmissions (sources : Array Snapshot) (ranked : List KeyedProtocol.Choice)
    (related : List Nat) (limit : Nat) (query : String) (receipt : Option String) :
    IO (List KeyedProtocol.Choice × List Nat × List KeyedProtocol.Choice) := do
  let some scope := temporalScope query | return (ranked,related,[])
  let candidates := ranked.toArray
  let review := SearchRank.select candidates.size 64 related (List.range candidates.size)
  let qualify := fun index => do
    let some choice := candidates[index]? | return none
    let some source := sources[choice.source]? | return none
    try temporalCandidate scope source choice index catch _ => pure none
  let qualifiedRows ← review.filterMapM qualify
  let tagged := Std.HashSet.ofList review
  -- A narrow relevance prefix may contain no occurrence for the named
  -- subject. Inspect the already scored publication's recent coordinates
  -- within a separate shared allowance before declaring it unrepresented.
  let initial := temporalWinners qualifiedRows
  let seeds := if initial.isEmpty && review.length < ranked.length then
    (List.range sources.size).flatMap fun source =>
      (recentUnreviewed ranked source tagged (min 16 (PartitionBuild.share 64 sources.size source))).map Prod.snd
    else []
  let recentRows ← seeds.filterMapM qualify
  let winners := (if seeds.isEmpty then initial else temporalWinners recentRows).take 4
  if winners.isEmpty then return (ranked,related,[])
  let refreshed ← if review.length == ranked.length || !seeds.isEmpty then
      -- No more original reads: the recent seed lane already chose a
      -- witness within the same per-source publication window.
      pure (winners.map (·,0))
    else do
      let deadline := (← IO.monoMsNow)+120
      winners.mapM (fun winner => refreshTemporalFamily scope sources ranked tagged winner deadline)
  let winners := refreshed.map Prod.fst
  let winnerSources := Std.HashSet.ofList (winners.map (·.source))
  let winning := winners.map (·.rank)
  let displaced := Std.HashSet.ofList
    (winning ++ ((qualifiedRows ++ recentRows).filter (fun row => winnerSources.contains row.source)).map (·.rank))
  let remaining := related.filter (!displaced.contains ·)
  let added := related.length - remaining.length
  let admitted := temporalSeeds candidates.size
    (limit - min winning.length added) winning remaining
  let ordered := hashDistinct (winning ++ List.range candidates.size)
  let indices := Std.HashMap.ofList ordered.zipIdx
  Receipt.observe receipt "keyed-temporal-admission" (Json.mkObj [
    ("reviewed",toJson review.length),("matched",toJson qualifiedRows.length),
    ("recentSeedReviewed",toJson seeds.length),
    ("recentReviewed",toJson (refreshed.map Prod.snd).sum),
    ("ordered",toJson winners),("replaced",toJson added)])
  return (ordered.filterMap (candidates[·]?), admitted.filterMap (indices[·]?), winning.filterMap (candidates[·]?))

/-- The wire carries source scopes, not a document catalogue. Vector keys and
postings nominate a bounded score domain. Coverage remains advisory. -/
def rankPinned (options : SearchProvider.Options) (child : Option Encoder)
    (request : KeyedProtocol.Request) (sources : Array Snapshot) : IO (KeyedProtocol.Response × List KeyedProtocol.Choice) := do
  let queries : Array Json ← match child with
    | none => pure #[]
    | some child => do
      let privateOptions ← queryOptions options
      store privateOptions child [request.query] true
      IO.ofExcept (← vectors privateOptions request.query).getArr?
  let references := if child.isSome then (sourceReferences request.query).take 4 else []
  let exact ← sources.mapM (literalNominationOwners · references options.topK)
  let exactKeys := Std.HashSet.ofList (exact.toList.zipIdx.flatMap fun (owners,index) =>
    owners.map (index,·))
  let plans ← sources.toList.zipIdx.mapM fun (source,index) =>
    planSource source index sources.size options child.isSome request queries (exact[index]?.getD [])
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
  let lexicalOwners := Std.HashSet.ofList ((lexical.take (2 * options.topK)).filterMap fun index =>
    choices[index]?.map fun choice => (choice.source,choice.owner))
  let related ← if child.isSome then
      observedAdmissions sources ranked related lexicalOwners exactKeys options.topK (Std.HashSet.ofList references)
    else pure related
  let (ranked,related,winners) ← if child.isSome then
      temporalAdmissions sources ranked related options.topK request.query request.receipt
    else pure (ranked,related,[])
  let output : KeyedProtocol.Response := ⟨ranked,related,plans.toList.map (·.coverage)⟩
  return (output,winners)

/-- A bounded supplementary lookup is reserved for a trailing time-qualified
request. Other compound questions keep their ordinary search. -/
def temporalSubrequest (query : String) : Option (String × String) := do
  if query.length > 8192 then none else
    let sentences := ((sentenceParts query.toList []).map (·.trimAscii.toString)).filter (!·.isEmpty)
    let suffix ← sentences.getLast?
    let leading := String.intercalate " " sentences.dropLast
    let _ ← temporalScope suffix
    if leading.length ≥ 24 then some (leading,suffix) else none

def splitTemporalAllowance (request : KeyedProtocol.Request) (suffix : String) :
    KeyedProtocol.Request × KeyedProtocol.Request :=
  let keys := request.keys / 4
  let rows := request.rows / 4
  ({request with keys := request.keys-keys, rows := request.rows-rows},
   {request with query := suffix, keys, rows, receipt := none})

theorem temporal_allowance_is_shared (request : KeyedProtocol.Request) (suffix : String) :
    (splitTemporalAllowance request suffix).1.keys + (splitTemporalAllowance request suffix).2.keys = request.keys ∧
    (splitTemporalAllowance request suffix).1.rows + (splitTemporalAllowance request suffix).2.rows = request.rows := by
  have keys := Nat.sub_add_cancel (Nat.div_le_self request.keys 4)
  have rows := Nat.sub_add_cancel (Nat.div_le_self request.rows 4)
  simp [splitTemporalAllowance,keys,rows]

/-- Keep the primary shortlist intact. Only an actually observed temporal
winner may add a related owner, and it must carry its pinned source identity. -/
def appendTemporalWinner (primary : KeyedProtocol.Response) (choice : KeyedProtocol.Choice) :
    KeyedProtocol.Response :=
  if primary.related.length ≥ 128 then primary
  else
    match primary.ranked.findIdx? (fun prior => prior.source == choice.source && prior.owner == choice.owner) with
    | some index => if primary.related.contains index then primary
        else {primary with related := primary.related ++ [index]}
    | none => if primary.ranked.length ≥ 8192 then primary
        else {primary with ranked := primary.ranked ++ [choice], related := primary.related ++ [primary.ranked.length]}

theorem temporal_append_keeps_primary (primary : KeyedProtocol.Response) (choice : KeyedProtocol.Choice)
    (index : Nat) (member : index ∈ primary.related) : index ∈ (appendTemporalWinner primary choice).related := by
  unfold appendTemporalWinner
  split
  · exact member
  · split <;> split <;> simp_all

def handle (options : SearchProvider.Options) (child : Option Encoder) (request : KeyedProtocol.Request) : IO Json := do
  unless request.keys ≤ 4096 && request.rows ≤ 8192 && options.topK ≤ 128 && options.anchorK ≤ 128 do
    throw (IO.userError "excess keyed request allowance")
  let sources ← request.sources.mapM KeyedProtocol.Scope.pin
  let output ← match if child.isSome then temporalSubrequest request.query else none with
    | none => (·.1) <$> rankPinned options child request sources
    | some (leading,suffix) => do
      let (primary,secondary) := splitTemporalAllowance request suffix
      let winners ← try (·.2) <$> rankPinned options child secondary sources catch _ => pure []
      if winners.isEmpty then (·.1) <$> rankPinned options child primary sources else do
        let (ranked,_) ← rankPinned options child {primary with query := leading} sources
        let joined := winners.foldl appendTemporalWinner ranked
        Receipt.observe request.receipt "keyed-temporal-subrequest" (Json.mkObj [
          ("primary",toJson ranked.related.length),("supplement",toJson winners.length),
          ("combined",toJson joined.related.length)])
        pure joined
  let _ ← IO.ofExcept (KeyedProtocol.check sources output)
  Receipt.observe request.receipt "keyed-coverage" (toJson output.coverage)
  return toJson output

def run (arguments : List String) : IO UInt32 := do
  RequestDeadline.current.set ((← IO.getEnv "EGGSHELL_PROVIDER_END_MS").bind String.toNat?)
  SearchProvider.withProvider arguments fun options child => do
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

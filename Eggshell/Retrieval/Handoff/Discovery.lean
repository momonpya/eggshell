module

public import Eggshell.Retrieval.Handoff.Rendering

@[expose] public section

namespace Eggshell.Plugin
open Lean

/-- The selected interpreter receives the entire readable pinned domain. -/
structure SingleSource (snapshots : List (Option Persistence.Store.Snapshot)) where
  snapshot : Persistence.Store.Snapshot
  complete : snapshots.filterMap id = [snapshot]

/-- Missing configured sources carry no readable publication. Select the
single-source interpreter only when its table is the entire readable domain;
two publications, including two copies of one DB, retain federation. -/
def SingleSource.find? (snapshots : List (Option Persistence.Store.Snapshot)) :
    Option (SingleSource snapshots) :=
  match present : snapshots.filterMap id with
  | [snapshot] => some ⟨snapshot, present⟩
  | _ => none

theorem SingleSource.table_exact (source : SingleSource snapshots) :
    (snapshots.filterMap id).toArray = #[source.snapshot] := by
  rw [source.complete]

theorem SingleSource.only_present (source : SingleSource snapshots)
    (snapshot : Persistence.Store.Snapshot) (present : snapshot ∈ snapshots.filterMap id) :
    snapshot = source.snapshot := by
  rw [source.complete] at present
  exact List.mem_singleton.mp present

theorem SingleSource.two_rejected (first second : Persistence.Store.Snapshot) :
    SingleSource.find? [some first, some second] = none := rfl

/-- Finish an exact native root directly from its complete Work posting list.
The complete published population and document frequencies still control
scoring. Only nominated original owners are hydrated. A request which can
expose more Work is left to discovery, rather than mistaken for a terminal
answer. The outer Option distinguishes that case from a completed miss. -/
def indexedTerminalRoot (selection : Config.Selection)
    (snapshots : List (Option Persistence.Store.Snapshot)) (current : String)
    (delivered : List String) (enforce : Bool) (evidence : Option String)
    (enableLocalUnion : Bool) (refreshSources : Bool := false)
    (receipt : Option String := none) : IO (Option (Option Handoff)) := do
  let some source := SingleSource.find? snapshots | return none
  let snapshot := source.snapshot
  let reader ← Persistence.Store.NodeReader.new snapshot
  let currentValue := Value.text current
  let query := Matcher.CompiledDemand.make LogicalText.logicalNormalizer current true
  let ids ← Persistence.Store.workSurfaceCandidates snapshot query.pattern.surfaces.toList
  -- At a literal terminal root, reference roles suffice: no source All can
  -- expose another demand, and only the current Work's child membership can
  -- affect its completion. Do not restore unrelated All descendants just
  -- to rediscover either fact.
  let noUnions := (← Persistence.Store.unionDirectory snapshot).isEmpty
  let sparse ← if noUnions then
      pure (← Persistence.Store.literalAllParents snapshot currentValue).isEmpty
    else pure false
  if sparse && ids.isEmpty then return some none
  let some all ← if sparse then pure (some []) else reader.atomTopology? | return none
  let owner ← Persistence.Store.authority snapshot
  let some unions ← if noUnions then pure (some []) else reader.atomUnions? owner | return none
  let persistent := unions.map (·.edge)
  let some index := QuotientBuilder.AtomQuotient.prepare persistent | return none
  let some certified := IncrementalQuotient.certifyExplicit? index |
    throw (IO.userError "published atom Union index is invalid")
  let quotient := certified.val
  let topology : WorkGraph := { all }
  if !(topology.decompositionsFor quotient.toEquality currentValue).isEmpty then return none
  if ids.isEmpty then return some none
  let located ← ids.attach.mapM fun id => do
    let entry ← Persistence.Store.locateOutcome snapshot id.val
    pure (Sigma.mk id.val entry)
  -- This gate certifies a single unchanged demand domain. Partial Work,
  -- aliases with different text, and fragment-derived owners need discovery.
  for entry in located do
    unless (← reader.work entry.2) == currentValue do return none
  let observations ← IO.mkRef ({} : Std.HashMap Value Persistence.Store.ChildObservation)
  let subworks ← if sparse then do
      let children ← Persistence.Store.literalAllChildren snapshot currentValue
        (receipt.map fun _ observed => observations.modify (·.insert currentValue observed))
      pure (if children.isEmpty then [] else [currentValue])
    else pure topology.subworks
  let owners ← located.mapM fun entry => reader.outcome entry.2
  let graph : WorkGraph := { all, outcomes := owners }
  let candidates := (Matcher.Corpus.compileCandidatesUsing LogicalText.logicalNormalizer {} owners).1
  let units := Matcher.Corpus.scoringTerms candidates query
  let mut frequencies : Std.HashMap String Nat := {}
  for unit in units do
    frequencies := frequencies.insert unit (← Persistence.Store.frequency snapshot unit)
  let population ← Persistence.Store.getNat snapshot.get "candidates"
  unless population ≥ candidates.length do
    throw (IO.userError "selected owners exceed the published candidate population")
  let corpus : Matcher.Corpus := {
    candidates, population, frequency := fun unit => frequencies.getD unit 0
    subworks, parents := all }
  let view : RunView := { graph, quotient, localUnions := [] }
  let hits := Matcher.findIn LogicalText.logicalNormalizer quotient corpus currentValue current
    evidence {} true
  let hits := if enableLocalUnion then hits else
    hits.map fun matched => { matched with retrieved := true }
  let some terminal := Matcher.TerminalRoot.check? view currentValue current hits | return none
  let provenance ← located.mapM fun entry => do
    let owner ← reader.outcome entry.2
    let records ← try reader.sources entry.1 catch _ => pure [SourceEvidence.unverified]
    pure (owner.relation, if records.isEmpty then [SourceEvidence.unverified] else records)
  let discovery := terminal.discovery persistent (by simpa [view] using certified.property)
    (by simpa [view] using Matcher.LocalUnionOrigins.empty)
  let prepared : { extraction : Extraction // extraction = Matcher.extraction discovery } :=
    ⟨Matcher.extraction discovery, rfl⟩
  let rendered := renderAutomatic [] selection.handoffChars current delivered enforce true discovery prepared
    (provenance := provenance) (refreshSources := refreshSources) (byteBudget := selection.handoffBytes)
  let children ← observations.get
  let observed := if receipt.isSome then hits.reverse.map (fun matched =>
    {(SelectionAudit.Admission.observe view currentValue corpus children matched) with schedule := some 0}) else []
  let trail : DiscoveryAudit.Trail := {current := some 0, schedules := [DiscoveryAudit.Schedule.terminal terminal]}
  pure (some (← auditRenderedSelection receipt discovery prepared rendered observed trail))

/-- A positive whole-Work child can be reused before lexical or numerical
discovery. Negative child reads are not a complete global miss: they fall
through, including structured aliases absent from the finite edge domain. -/
def indexedIdentifiedRoot (selection : Config.Selection)
    (snapshots : List (Option Persistence.Store.Snapshot)) (current : String)
    (delivered : List String) (refreshSources : Bool := false)
    (receipt : Option String := none) (staged : List Value := []) (stagedVisible : Bool := true) :
    IO (Option (Option Handoff)) := do
  let started ← IO.monoMsNow
  let sources := (snapshots.filterMap id).toArray
  if sources.isEmpty then return none
  let readers ← Persistence.Store.NodeReaders.new sources
  let mut persistent : List UnionEdge := []
  for source in List.finRange sources.size do
    let edges ← (readers.at source).unions (← Persistence.Store.authority sources[source])
    persistent := persistent ++ edges.map (·.edge)
  let some classes := WorkClassLookup.prepare? persistent [] |
    throw (IO.userError "current original Work class is invalid")
  let originals ← readers.classOwners classes current.toUTF8
  if originals.isEmpty then return none
  let currentValue := Value.text current
  -- The terminal extractor has no topology. Prove the full text class is
  -- covered by the point probes before asking it to certify an empty All.
  unless classes.atomOnly current.toUTF8 do return none
  let aliases := classes.members current.toUTF8
  for snapshot in sources do
    for alias in aliases do
      unless (← Persistence.Store.literalAllParents snapshot alias).isEmpty do return none
  if staged.any (fun value => (AllEdge.fromValue? value).any fun edge =>
      classes.checked.quotient.toEquality.same edge.parent currentValue) then return none
  let emptyView : RunView := {graph := {}, quotient := classes.checked.quotient, localUnions := []}
  let children ← IO.mkRef ({} : Std.HashMap Value Persistence.Store.ChildObservation)
  let lookups ← (List.finRange sources.size).mapM fun source => do
    let demand ← Persistence.Store.DemandTopology.new (readers.at source)
    demand.childLookup emptyView (some fun observed => children.modify (·.insert observed.requested observed))
  let mut hits : List Matcher.Match := []
  let mut provenance : List (Value × List SourceEvidence.Record) := []
  let mut observed : List SelectionAudit.Admission := []
  for (source, original) in originals do
    let mut child := false
    for lookup in lookups do
      if ← lookup original.edge.work then
        child := true
        break
    unless child do continue
    let matched := Matcher.Match.identified currentValue original.edge persistent
      (by simpa only [currentValue, Value.text, List.append_nil] using original.generated) true
    hits := hits ++ [matched]
    let some childObservation := (← children.get)[original.edge.work]? |
      throw (IO.userError "recognized child has no original indexed witness")
    let admission : SelectionAudit.Admission := {
      matched
      runLocal := []
      child := childObservation.encode
      inquiry := currentValue
      nomination := none
      schedule := some 0}
    observed := admission :: observed
    let some id ← Persistence.Store.findNode? sources[source] original.edge.relation |
      throw (IO.userError "recognized owner lost its original source")
    let records ← (readers.at source).sources id
    let records := if records.isEmpty then [SourceEvidence.unverified] else records
    let previous := (provenance.find? (·.1 == original.edge.relation)).map Prod.snd |>.getD []
    provenance := (original.edge.relation, (previous ++ records).eraseDups) ::
      provenance.filter (·.1 != original.edge.relation)
  if hits.isEmpty then return none
  let graph : WorkGraph := {outcomes := hits.map (·.edge)}
  let view : RunView := {graph, quotient := classes.checked.quotient, localUnions := []}
  let some terminal := Matcher.TerminalRoot.check? view currentValue current hits | return none
  let discovery := terminal.discovery persistent classes.checked.generated Matcher.LocalUnionOrigins.empty
  let prepared : {extraction : Extraction // extraction = Matcher.extraction discovery} :=
    ⟨Matcher.extraction discovery, rfl⟩
  let rendered := renderAutomatic staged selection.handoffChars current delivered true stagedVisible discovery prepared
    (provenance := provenance) (refreshSources := refreshSources) (byteBudget := selection.handoffBytes)
  let rendered := rendered.map fun handoff => {handoff with reason := handoff.reason ++ " producer=work-class"}
  let trail : DiscoveryAudit.Trail := {current := some 0, schedules := [DiscoveryAudit.Schedule.terminal terminal]}
  let result ← auditRenderedSelection receipt discovery prepared rendered observed trail
  Receipt.observe receipt "work-class-root" (Json.mkObj [
    ("sourceCount",toJson sources.size),("originalOwners",toJson originals.length),
    ("recognizedChildren",toJson hits.length),("semanticRequested",toJson false),
    ("elapsedMs",toJson ((← IO.monoMsNow)-started)),
    ("completed",toJson (result.map (·.completed) |>.getD 0)),
    ("blocksBeforeFreshness",toJson (result.any (·.blocksCurrent)))])
  return some result

/-- A loaded row carries the production compiler certificate with its owner.
There is no second map which can omit or substitute the row's candidate. -/
structure IndexedOwner where
  candidate : Matcher.Candidate
  compiled : Matcher.Corpus.compileCandidate LogicalText.logicalNormalizer candidate.edge = some candidate

structure IndexedOwners where
  owners : Std.TreeMap Nat IndexedOwner := {}
  /-- Every raw-admitted Work keeps its original ordinal even when its result
  is deferred. This is the quotient/topology domain, not Outcome authority. -/
  works : Std.TreeMap Nat Value := {}
  frequencies : Std.HashMap String Nat := {}
  coverage : Matcher.GeometryMemo.Cache := {}
  ranks : Matcher.RankMemo.Prepared := {}
  outcomePatterns : Matcher.Corpus.OutcomeMemo.Cache LogicalText.logicalNormalizer := {}
  topology : Option (List AllEdge) := none
  subworks : List Value := []

def IndexedOwners.rows (state : IndexedOwners) : List IndexedOwner :=
  state.owners.values

/-- The original publication ordinal is the sole key. Its checked tree
supplies stable original order without a second list or an ordinal field. -/
theorem IndexedOwners.original_order (state : IndexedOwners) :
    state.owners.toList.Pairwise (fun a b => compare a.1 b.1 = .lt) :=
  Std.TreeMap.ordered_keys_toList

def IndexedOwners.graph (owners : IndexedOwners) (all : List AllEdge) : WorkGraph :=
  { all, outcomes := owners.rows.map (·.candidate.edge) }

def IndexedOwners.candidates (owners : IndexedOwners) : List Matcher.Candidate :=
  owners.rows.map (·.candidate)

def IndexedOwners.workRoots (state : IndexedOwners) : List Value := state.works.values

/-- Equality compares Work and topology, not each owner's result bytes.
Explicit Union endpoints are added by the kernel itself. Keep original
Outcome bodies in their owners for grounding/transport, outside this domain. -/
def quotientWorkRoots (all : List AllEdge) (outcomes : List OutcomeEdge) (staged : List Value) : List Value :=
  all.map (·.relation) ++ outcomes.map (·.work) ++ staged

theorem quotientWorkRoots_contains_work (all : List AllEdge) (outcomes : List OutcomeEdge)
    (staged : List Value) (edges : List UnionEdge) (edge : OutcomeEdge) (present : edge ∈ outcomes) :
    edge.work ∈ QuotientBuilder.kernelValues (quotientWorkRoots all outcomes staged) edges := by
  apply QuotientBuilder.CongruenceComplete.kernel_root
  exact List.mem_append_left _ (List.mem_append_right _ (List.mem_map.mpr ⟨edge, present, rfl⟩))

/-- The exact list supplied to scoring is the compiler output for all loaded
owners, in the same order. This follows from each row's dependent certificate. -/
theorem IndexedOwners.candidates_exact (owners : IndexedOwners) :
    owners.candidates = (owners.rows.map (·.candidate.edge)).filterMap
      (Matcher.Corpus.compileCandidate LogicalText.logicalNormalizer) := by
  have exactRows (rows : List IndexedOwner) :
      rows.map (·.candidate) = (rows.map (·.candidate.edge)).filterMap
        (Matcher.Corpus.compileCandidate LogicalText.logicalNormalizer) := by
    induction rows with
    | nil => rfl
    | cons row rest ih => simp [row.compiled, ih]
  exact exactRows owners.rows

theorem IndexedOwners.atom_outcomes (owners : IndexedOwners) (all : List AllEdge) :
    ∀ edge ∈ (owners.graph all).outcomes,
      QuotientBuilder.AtomQuotient.isAtom edge.work = true := by
  intro edge present
  obtain ⟨row, _, same⟩ := List.mem_map.mp present
  rw [← same]
  exact Matcher.Corpus.compileCandidate_atom_work row.compiled

/-- Retain each admitted owner once, in its original global insertion order.
Rejected Work is rechecked against later demands and quotient changes. -/
def IndexedOwners.retain (state : IndexedOwners) (ordinal : Nat) (work : Matcher.Candidate)
    (prepared : Matcher.Corpus.compileWorkCandidate LogicalText.logicalNormalizer work.edge = some work) :
    IndexedOwners :=
  let preparedBody := Matcher.Corpus.OutcomeMemo.prepare state.outcomePatterns work.edge.outcome
  let candidate := Matcher.Corpus.OutcomeMemo.finish work preparedBody.compiled
  let row : IndexedOwner := {
    candidate
    compiled := by
      have accepted := Matcher.Corpus.finishCandidate_compiled prepared
      rw [← Matcher.Corpus.OutcomeMemo.finish_exact work preparedBody.compiled] at accepted
      rw [Matcher.Corpus.compileCandidate_owner accepted]
      exact accepted }
  {state with
    owners := state.owners.insert ordinal row
    works := state.works.insert ordinal work.edge.work
    outcomePatterns := preparedBody.cache}

/-- Required original projection owners have already been selected by Match.
They are resolved directly and retain the complete compiler certificate. -/
def IndexedOwners.load (ordinalOf : Nat → IO Nat) (readOwner : Nat → IO OutcomeEdge)
    (state : IndexedOwners) (id : Nat) : IO IndexedOwners := do
  let ordinal ← ordinalOf id
  if state.owners.contains ordinal then return state
  let owner ← readOwner id
  match prepared : Matcher.Corpus.compileWorkCandidate LogicalText.logicalNormalizer owner with
  | none => throw (IO.userError "indexed candidate has no textual Work")
  | some work =>
      have ownerSame := Matcher.Corpus.compileWorkCandidate_owner prepared
      pure (state.retain ordinal work (by rw [ownerSame]; exact prepared))

/-- The rejected path reads only original Work/occurrence metadata. Accepted
owners are hydrated and must agree before the shallow compilation can acquire
any Outcome authority; there is no fake edge or unchecked candidate flag. -/
structure CompiledWork where
  origin : Persistence.Store.WorkOrigin
  view : Matcher.WorkView
  compiled : Matcher.WorkView.compile LogicalText.logicalNormalizer origin.work origin.native = some view

def IndexedOwners.loadWork (ordinalOf : Nat → IO Nat)
    (readWork : Nat → IO CompiledWork) (readOwner : Nat → IO OutcomeEdge)
    (confirm : List UnionEdge → IO Unit)
    (state : IndexedOwners) (id : Nat)
    (admit : Nat → Matcher.WorkView → IO WorkInference.Decision) :
    IO IndexedOwners := do
  let ordinal ← ordinalOf id
  if state.owners.contains ordinal then return state
  let loaded ← readWork id
  let origin := loaded.origin
  let view := loaded.view
  match ← admit ordinal view with
  | .reject => return state
  | .defer => return {state with works := state.works.insert ordinal origin.work}
  | .hydrate proposals =>
      let owner ← readOwner id
      if agrees : owner.work = origin.work ∧ Matcher.nativeOutcome owner = origin.native then
        have compiled : Matcher.WorkView.compile LogicalText.logicalNormalizer owner.work
            (Matcher.nativeOutcome owner) = some view := by
          rw [agrees.1, agrees.2]
          exact loaded.compiled
        let work : Matcher.Candidate := {
          edge := owner, work := view.pattern, workPatterns := view.patterns,
          outcome := none, native := view.native }
        have accepted : Matcher.Corpus.compileWorkCandidate LogicalText.logicalNormalizer work.edge = some work :=
          Matcher.Corpus.compiled_work_view_candidate compiled
        let retained := state.retain ordinal work accepted
        confirm proposals
        pure retained
      else throw (IO.userError "Work origin disagrees with its original owner")

/-- Preserve the semantic provider's summary-first, then child ordering using
immutable Work node ids. Global lexical counts and complete query postings
are read from the same publication; no candidate Outcome body is decoded. -/
def indexedSemanticDocuments (snapshot : Persistence.Store.Snapshot) (all : List AllEdge) :
    IO (List Persistence.Store.SearchDocument) := do
  let documents ← Persistence.Store.searchDocuments snapshot
  let workIds : Std.HashSet Nat := Std.HashSet.ofList (documents.map (·.work))
  let mut childIds : Std.HashSet Nat := {}
  for edge in all do
    if let some parent ← Persistence.Store.findNode? snapshot edge.parent then
      if workIds.contains parent then
        for child in edge.children do
          if let some id ← Persistence.Store.findNode? snapshot child then
            childIds := childIds.insert id
  let documents := documents.filter (fun doc => !childIds.contains doc.work) ++
    documents.filter (fun doc => childIds.contains doc.work)
  pure documents

inductive IndexedSemanticSource where
  | stored (document : Persistence.Store.SearchDocument)
  | staged (candidate : Matcher.Candidate) (windows : Array String) (terms : Std.HashSet String)

structure IndexedSemanticNominations where
  durable : List Nat := []
  staged : List Value := []
  durableWindows : List (Nat × List Nat) := []
  stagedWindows : List (Value × List Nat) := []
  durableRanking : List Nat := []
  stagedRanking : List Value := []
  /-- Preserve interleaving of durable and unpublished owners from the checked
  provider order. The separate lists serve the two source readers. -/
  presentationOrder : List (Sum Nat Value) := []
  /-- Ordered original owner/window observations from focused graph ranking.
  These are observed before packet reuse, never inferred from an old packet. -/
  focused : List Nat := []
  complete : Bool := true

/-- Complete query postings nominate advisory owners without reading Outcome
bodies or numerical windows. Nonmatching rows are omitted from scoring, while
weights retain the complete population. Only the top eight owners are hydrated. -/
def lexicalNominations (population : Nat) (posting : String → IO (List Nat × Nat))
    (ordinal : Nat → IO Nat) (current : String) (staged : List Matcher.Candidate) :
    IO IndexedSemanticNominations := do
  let wanted := SearchRank.terms current
  let added := staged.map fun candidate =>
    (candidate, Std.HashSet.ofList (SearchRank.terms (SemanticMatcher.candidateText candidate)))
  let mut postings : Std.HashMap String (Std.HashSet Nat) := {}
  let mut frequencies : Std.HashMap String Nat := {}
  let mut matched : Std.HashSet Nat := {}
  for unit in wanted do
    let (owners, count) ← posting unit
    postings := postings.insert unit (Std.HashSet.ofList owners)
    frequencies := frequencies.insert unit (count + (added.filter (·.2.contains unit)).length)
    for owner in owners do matched := matched.insert owner
  let ordered ← matched.toList.mapM fun id => do pure (← ordinal id, id)
  let durable := (ordered.mergeSort (fun a b => a.1 ≤ b.1)).map Prod.snd
  let rows : List (Sum Nat (Matcher.Candidate × Std.HashSet String)) :=
    durable.map .inl ++ (added.filter (fun row => wanted.any row.2.contains)).map .inr
  let contains := fun row unit => match row with
    | .inl id => (postings.getD unit {}).contains id
    | .inr (_, terms) => terms.contains unit
  let ranked := SearchRank.rankRows current rows contains (frequencies.getD · 0) false
    (population + staged.length)
  let ordered := ranked.filterMap (rows[·]?)
  let nominated := ordered.take 8
  pure {
    durable := nominated.filterMap (fun row => match row with | .inl id => some id | _ => none)
    staged := nominated.filterMap (fun row => match row with | .inr (candidate, _) => some candidate.edge.relation | _ => none)
    durableRanking := ordered.filterMap (fun row => match row with | .inl id => some id | _ => none)
    stagedRanking := ordered.filterMap (fun row => match row with | .inr (candidate, _) => some candidate.edge.relation | _ => none)
    presentationOrder := ordered.map (fun row => match row with
      | .inl id => .inl id | .inr (candidate, _) => .inr candidate.edge.relation) }

/-- Numerical nominations are reference data, never native completion input. -/
def discoveryNominations (native : Bool) (owners : IndexedSemanticNominations) :
    IndexedSemanticNominations := if native then {} else owners

theorem native_discovery_nominations_empty (owners : IndexedSemanticNominations) :
    (discoveryNominations true owners).durable = [] ∧
      (discoveryNominations true owners).staged = [] := by
  constructor <;> rfl

def IndexedSemanticNominations.hasSourcePositions (nominations : IndexedSemanticNominations) : Bool :=
  nominations.durableWindows.any (fun row => !row.2.isEmpty) ||
    nominations.stagedWindows.any (fun row => !row.2.isEmpty)

structure DeferredWindowRow where
  owner : Nat
  keepEmpty : Bool
  windows : List KeyedProtocol.Window

def DeferredWindowRow.project (row : DeferredWindowRow) (positions : List Nat) : Option (Nat × List Nat) :=
  if row.keepEmpty || !positions.isEmpty then some (row.owner, positions) else none

/-- Resolving only demanded rows gives the same ordered position table as
resolving all rows and then retaining the demanded owners. -/
theorem demanded_window_projection_exact (rows : List DeferredWindowRow)
    (positions : DeferredWindowRow → List Nat) (requested : Nat → Bool) :
    (rows.filter (fun row => requested row.owner)).filterMap (fun row => row.project (positions row)) =
      (rows.filterMap (fun row => row.project (positions row))).filter (fun row => requested row.1) := by
  rw [List.filterMap_filter, List.filter_filterMap]
  congr 1
  funext row
  unfold DeferredWindowRow.project
  split <;> split <;> simp_all [Option.filter]

/-- A numerical rank may carry advisory positions from a different copy of
the same owner. The request pins its representative and checks deferred
positions before giving them to the renderer. -/
structure DeferredWindows where
  rows : List DeferredWindowRow
  check : DeferredWindowRow → IO (List Nat)

structure IndexedSemanticObservation where
  nominations : IndexedSemanticNominations
  deferred : Option DeferredWindows := none

def IndexedSemanticObservation.hasSourcePositions (result : IndexedSemanticObservation) : IO Bool := do
  if result.nominations.hasSourcePositions then return true
  let some deferred := result.deferred | return false
  deferred.rows.anyM fun row => return !(← deferred.check row).isEmpty

def IndexedSemanticObservation.forOwners (result : IndexedSemanticObservation) (requested : Nat → Bool) :
    IO IndexedSemanticNominations := do
  let some deferred := result.deferred | return result.nominations
  let rows ← (deferred.rows.filter fun row => requested row.owner).filterMapM fun row =>
    row.project <$> deferred.check row
  return {result.nominations with durableWindows := result.nominations.durableWindows ++ rows}

def IndexedSemanticNominations.memoIdentity (nominations : IndexedSemanticNominations) : List Nat :=
  [nominations.durable.length] ++ nominations.durable ++
    [nominations.durableWindows.length] ++ nominations.durableWindows.flatMap
      (fun (owner, windows) => [owner, windows.length] ++ windows) ++
    [nominations.durableRanking.length] ++ nominations.durableRanking ++
    [nominations.focused.length] ++ nominations.focused

theorem IndexedSemanticNominations.focused_identity_injective
    (nominations : IndexedSemanticNominations) (first second : List Nat) :
    ({nominations with focused := first}).memoIdentity =
      ({nominations with focused := second}).memoIdentity ↔ first = second := by
  simp only [memoIdentity, List.append_assoc, List.append_cancel_left_eq,
    List.singleton_append, List.cons.injEq]
  constructor
  · exact And.right
  · intro same; simp [same]

/-- A completed provider observation precedes any reuse decision. The memo
may reuse graph computation, never the provider's external state. -/
abbrev SemanticReuse := IndexedSemanticNominations → IO (Option (Option Handoff))

/-- Cached discovery has the same publication boundary as a fresh search.
After acknowledgement, rerun concrete demand rather than reviving an old
advisory packet from a different ranking/cache entry. -/
def fenceAdvisoryReuse (frontiers : List AdvisoryFrontier) (question : String)
    (delivered : List String) (reuse : SemanticReuse) : SemanticReuse := fun owners => do
  if frontiers.any (fun frontier =>
      (acceptedAdvisoryFrontier question frontier.identity delivered).isSome) then return none
  pure ((← reuse owners).map fun result => result.map fun handoff =>
    if handoff.packet.isSome then
      {handoff with deliveredGraphs := (handoff.deliveredGraphs ++
        frontiers.map (advisoryFrontierKey question)).eraseDups}
    else handoff)

def IndexedSemanticNominations.fromProjection (result : OwnerProjection.Result Nat Value) :
    IndexedSemanticNominations := {
  durable := result.durable, staged := result.staged
  durableWindows := result.durableWindows, stagedWindows := result.stagedWindows
  durableRanking := result.durableRanking, stagedRanking := result.stagedRanking
  presentationOrder := result.presentationOrder, focused := result.focused, complete := result.complete }

def IndexedSemanticNominations.toProjection (result : IndexedSemanticNominations) :
    OwnerProjection.Result Nat Value := {
  durable := result.durable, staged := result.staged
  durableWindows := result.durableWindows, stagedWindows := result.stagedWindows
  durableRanking := result.durableRanking, stagedRanking := result.stagedRanking
  presentationOrder := result.presentationOrder, focused := result.focused, complete := result.complete }

theorem IndexedSemanticNominations.projection_roundtrip (result : IndexedSemanticNominations) :
    fromProjection (toProjection result) = result := by cases result; rfl

theorem IndexedSemanticNominations.projection_preserved (result : OwnerProjection.Result Nat Value) :
    toProjection (fromProjection result) = result := by cases result; rfl

/-- Resolve the same checked request document through its closed source
array. The accumulator cannot make a foreign source or window authoritative. -/
def resolveSemanticOwner {σ : Type} (owner : σ → Sum Nat Value) (table : Array σ)
    (missing : String) {documents : List Persistence.Store.SearchDocument}
    (nomination : SemanticMatcher.IndexedNomination documents) :
    IO (OwnerProjection.Choice Nat Value) := do
  let some source := table[nomination.document.owner]? | throw (IO.userError missing)
  pure (owner source, nomination.indices)

/-- Unpublished owners participate in the same ordered provider corpus, but
are not persisted as shared evidence or mistaken for a DB owner. Request
ordinals resolve through this closed source table, including bounded repairs. -/
def indexedSemanticNominationsUsing (snapshot : Persistence.Store.Snapshot)
    (documents : List Persistence.Store.SearchDocument) (childIds : Std.HashSet Nat)
    (stagedChildren : Std.HashSet Value) (command : List String) (current : String)
    (staged : List Matcher.Candidate := []) (receipt : Option String := none) :
    IO (Option IndexedSemanticNominations) := do
  let lexicalPosting ← if documents.isEmpty then pure (fun _ => pure ([],0))
    else LexicalReads.strictLookup snapshot receipt
  let stagedSources := staged.map fun candidate =>
    let text := SemanticMatcher.candidateText candidate
    IndexedSemanticSource.staged candidate (SearchRank.windows text).toArray
      (Std.HashSet.ofList (SearchRank.terms text))
  let sources := documents.map IndexedSemanticSource.stored ++ stagedSources
  let child := fun source => match source with
    | .stored document => childIds.contains document.work
    | .staged candidate .. => stagedChildren.contains candidate.edge.work
  let sources := sources.filter (!child ·) ++ sources.filter child
  let requestDocuments := sources.zipIdx.map fun (source, index) =>
    let windows := match source with
      | .stored document => document.windows
      | .staged _ windows _ => windows.toList.map Persistence.Store.windowKey
    let cache := match source with
      | .stored document => document.cache
      | .staged .. => none
    ({owner := index, work := index, windows, cache} : Persistence.Store.SearchDocument)
  let sourceTable := sources.toArray
  let mut postings : Std.HashMap String (Std.HashSet Nat) := {}
  let mut frequencies : Std.HashMap String Nat := {}
  for unit in SearchRank.terms current do
    let (owners, count) ← lexicalPosting unit
    postings := postings.insert unit (Std.HashSet.ofList owners)
    let added := stagedSources.filter fun source => match source with
      | .staged _ _ terms => terms.contains unit
      | .stored _ => false
    frequencies := frequencies.insert unit (count + added.length)
  let contains := fun source => fun unit => match source with
    | .stored document => (postings.getD unit {}).contains document.owner
    | .staged _ _ terms => terms.contains unit
  let frequency := fun unit => frequencies.getD unit 0
  let lexical := SearchRank.rankRows current sources contains frequency false
  let anchors := SearchRank.rankRows current sources contains frequency true
  let pulling ← snapshot.forkReader
  let readWindow := fun (document : Persistence.Store.SearchDocument)
      (index : Fin document.windows.length) => do
    let some source := sourceTable[document.owner]? |
      throw (IO.userError "foreign staged semantic source")
    match source with
    | .stored original => Persistence.Store.readSearchWindow pulling original index.val
    | .staged _ windows _ =>
        let some text := windows[index.val]? | throw (IO.userError "foreign staged semantic window")
        pure text
  let some indices ← SemanticMatcher.nominateIndexed command current requestDocuments lexical anchors readWindow false receipt |
    return none
  let owner : IndexedSemanticSource → Sum Nat Value := fun source => match source with
    | .stored document => .inl document.owner
    | .staged candidate .. => .inr candidate.edge.relation
  (some ∘ IndexedSemanticNominations.fromProjection) <$>
    OwnerProjection.legacyIO {} indices.related indices.ranking
    (resolveSemanticOwner owner sourceTable "foreign staged semantic nomination")
    (resolveSemanticOwner owner sourceTable "foreign ranked semantic source")

def semanticChildIds (workIds : Std.HashSet Nat) (links : List (Nat × List Nat)) : Std.HashSet Nat :=
  Std.HashSet.ofList ((links.filter fun link => workIds.contains link.1).flatMap Prod.snd)

theorem semantic_child_membership (workIds : Std.HashSet Nat) (links : List (Nat × List Nat))
    (child : Nat) :
    child ∈ semanticChildIds workIds links ↔
      ∃ link ∈ links, workIds.contains link.1 = true ∧ child ∈ link.2 := by
  simp [semanticChildIds, List.mem_flatMap, List.mem_filter, and_left_comm, and_comm]

/-- Stored parent/child roles come from complete pinned numeric frames even
when discovery's current topology is only a demand projection. -/
def savedSemanticChildren (snapshot : Persistence.Store.Snapshot)
    (workIds : Std.HashSet Nat) : IO (Std.HashSet Nat) := do
  let mut links := []
  for entry in (← Persistence.Store.allHeaders snapshot) do
    let some located := entry.2.atHead? snapshot.head |
      throw (IO.userError "semantic All ordering belongs to another pinned publication")
    links := (located.val.header.parent, located.val.header.children) :: links
  pure (semanticChildIds workIds links)

def indexedSemanticNominations (snapshot : Persistence.Store.Snapshot) (all : List AllEdge)
    (command : List String) (current : String) (staged : List Matcher.Candidate := [])
    (receipt : Option String := none) :
    IO (Option IndexedSemanticNominations) := do
  let documents ← Persistence.Store.searchDocuments snapshot
  let mut workIds := Std.HashSet.ofList (documents.map (·.work))
  let stagedWorks := Std.HashSet.ofList (staged.map (·.edge.work))
  for candidate in staged do
    if let some work ← Persistence.Store.findNode? snapshot candidate.edge.work then
      workIds := workIds.insert work
  let mut childIds ← savedSemanticChildren snapshot workIds
  let mut stagedChildren : Std.HashSet Value := {}
  for candidate in staged do
    if let some work ← Persistence.Store.findNode? snapshot candidate.edge.work then
      if childIds.contains work then stagedChildren := stagedChildren.insert candidate.edge.work
  for edge in all do
    let parent ← Persistence.Store.findNode? snapshot edge.parent
    if stagedWorks.contains edge.parent || parent.any workIds.contains then
      for child in edge.children do
        stagedChildren := stagedChildren.insert child
        if let some id ← Persistence.Store.findNode? snapshot child then
          childIds := childIds.insert id
  indexedSemanticNominationsUsing snapshot documents childIds stagedChildren command current staged receipt

/-- The same complete stored corpus is ordered from the pinned All references.
Both paths use the same provider and bounded source-window reader; no All
descendant is restored merely to order the numerical request. -/
def headerSemanticNominations (snapshot : Persistence.Store.Snapshot)
    (command : List String) (current : String) (receipt : Option String := none) : IO (Option IndexedSemanticNominations) := do
  let documents ← Persistence.Store.searchDocuments snapshot
  let workIds := Std.HashSet.ofList (documents.map (·.work))
  let childIds ← savedSemanticChildren snapshot workIds
  indexedSemanticNominationsUsing snapshot documents childIds {} command current [] receipt

/-- The normal stored producer sends one closed source scope, not every owner
or window. Original admission checks happen in the client and normal reader;
the bounded numerical ranking remains advisory throughout. -/
def keyedSemanticNominations (snapshot : Persistence.Store.Snapshot)
    (command : List String) (current : String) (staged : List Matcher.Candidate := [])
    (receipt : Option String := none) (supervised : IO Bool := pure false) : IO (Option IndexedSemanticNominations) := do
  let some nominated ← KeyedSearchClient.nominate command #[snapshot] current receipt supervised | return none
  let choice := fun row : KeyedProtocol.ScopedChoice #[snapshot] => row.choice
  let stored : IndexedSemanticNominations := {
    complete := nominated.coverage.all (·.complete)
    durable := nominated.related.map (fun row => (choice row).owner)
    durableRanking := nominated.ranked.map (fun row => (choice row).owner)
    durableWindows := nominated.ranked.filterMap fun row =>
      let original := choice row
      if original.windows.isEmpty then none else some (original.owner,original.windows.map (·.position))
    presentationOrder := nominated.ranked.map (fun row => .inl (choice row).owner) }
  if staged.isEmpty then return some stored
  -- Unpublished text is a separate, already bounded local domain. No stored
  -- catalogue is reopened to combine it with the persistent nominations.
  let some unpublished ← indexedSemanticNominationsUsing snapshot [] {} {} command current staged receipt | return none
  Receipt.observe receipt "keyed-staged" (Json.mkObj [
    ("candidates",toJson staged.length),("related",toJson unpublished.staged.length)])
  return some { stored with
    staged := unpublished.staged
    stagedRanking := unpublished.stagedRanking
    stagedWindows := unpublished.stagedWindows
    presentationOrder := stored.presentationOrder ++ unpublished.presentationOrder }

def indexedSemanticOwners (snapshot : Persistence.Store.Snapshot) (all : List AllEdge)
    (command : List String) (current : String) : IO (Option (List Nat)) := do
  pure ((← indexedSemanticNominations snapshot all command current).map (·.durable))

/-- Adapters supply only pinned source readers and exact global statistics.
One discovery controller is shared by single and overlapping source sets. -/
def synapticRoots (ranking : List Value) (nominated : List OutcomeEdge) : List (Value × Nat) :=
  ranking.zipIdx.filter fun (owner, _) => nominated.any (·.relation == owner)

theorem synaptic_roots_are_nominated (ranking : List Value) (nominated : List OutcomeEdge)
    (root : Value × Nat) (present : root ∈ synapticRoots ranking nominated) :
    nominated.any (·.relation == root.1) = true :=
  (List.mem_filter.mp present).2

structure IndexedContext where
  hookDeadline : Option Nat := none
  synaptic : Array Synapses.Recommend.Prepared := #[]
  receipt : Option String := none
  onSemanticReady : IO Unit := pure ()
  all : List AllEdge
  persistent : List UnionEdge
  identityOwners : Option ((runLocal : List UnionEdge) →
    (prepared : WorkClassLookup.Prepared persistent runLocal) → (query : ByteArray) →
      IO (List (WorkClassLookup.Owner prepared query))) := none
  outcomeCount : Nat
  population : Nat
  semanticPopulation : Nat
  live : Value → IO Bool
  semanticPresent : Value → IO Bool
  semantic : List AllEdge → List String → String → List Matcher.Candidate →
    IO (Option IndexedSemanticObservation)
  lexical : String → List Matcher.Candidate → IO IndexedSemanticNominations
  ordinal : Nat → IO Nat
  readWork : Nat → IO Persistence.Store.WorkOrigin
  readOwner : Nat → IO OutcomeEdge
  readSources : Nat → IO (List SourceEvidence.Record) := fun _ => pure []
  surfaces : List String → IO (List Nat)
  frequencies : List String → IO (Std.HashMap String Nat)
  liveOwner : Value → IO (Option Nat)
  advisoryFrontiers : List AdvisoryFrontier := []
  advisoryPositions : Value → IO (List AdvisoryPosition) := fun _ => pure []
  allCount : Option Nat := none
  prepareTopology : Option (List UnionEdge → List Value → IO (List AllEdge)) := none
  childMembership : Option (RunView → Option (Persistence.Store.ChildObservation → IO Unit) →
    IO (Value → IO Bool)) := none
  neighborhood : Option (List UnionEdge → List Value → IO (List AllEdge)) := none
  supportOwners : Option (List Value → List Value → Nat → List Nat → List (Value × Nat) →
    IO (List OutcomeEdge)) := none
  /-- Observe all graph-admitted numerical source windows before the body
  hydration cap. A complete checked order is not a claim of irrelevance. -/
  focusSupport : Option (List Value → List String → String →
    IO (Option (List Nat × List (Nat × List Nat)))) := none

/-- Use a checked publication's recorded inquiry only to nominate its native
originals. Resolve Work and source rows from the same pinned publication. -/
def inquiryOwnerRows (db : Synapses.Recommend.Prepared) (ids : Array Nat) (rawByteBound : Nat) :
    IO (Synapses.ObservedBlocks.Owners × Array Synapses.CanonicalSource.StoredRow) := do
  let some cache := db.canonical | return ({},#[])
  let reader ← Persistence.Store.NodeReader.new db.source
  let mut originals : Array Synapses.Transport.Owner := #[]
  let mut originalBytes := 0
  let mut keys := {}
  for id in ids do
    let located ← reader.locateOutcome id
    let outcome := located.header.outcome
    unless (← Persistence.Store.readFrame db.source db.source.get outcome).frame == .atom do
      return ({},#[])
    originalBytes := originalBytes + (← Persistence.Store.getNat db.source.get
      (Persistence.Store.key "body" outcome))
    if originalBytes > rawByteBound then return ({},#[])
    let edge ← reader.outcome located
    if (Synapses.Provenance.identities edge).isEmpty then return ({},#[])
    let provenance ← reader.sources id
    keys := keys.insert (relationKey edge.relation)
    originals := originals.push ⟨db.source.head.identity,edge,provenance⟩
  let owners := Synapses.ObservedBlocks.admittedOwners originals []
  unless owners.size == originals.size && !owners.isEmpty do return ({},#[])
  let allowed := Std.HashSet.ofArray (owners.toArray.map Prod.fst)
  let registry ← cache.registryForOwners keys
  let stored := Synapses.CanonicalSource.Delivery.byOwner registry allowed
  let rows ← IO.ofExcept (Synapses.CanonicalSource.Delivery.merge (stored.toArray.flatMap Prod.snd))
  return (owners,rows)

def recordedInquiryRows (source : IndexedContext) (question : String) (rawByteBound deadline : Nat) :
    IO (Synapses.ObservedBlocks.Owners × Array Synapses.CanonicalSource.StoredRow) := do
  let databases := source.synaptic.filter (·.canonical.isSome)
  let choices ← InquiryIndex.shortlist (databases.map (·.source)) question deadline
  for (db, receipt) in choices do
    if (← IO.monoMsNow) ≥ deadline then return ({},#[])
    let some database := databases[db]? | continue
    let owners ← InquiryIndex.readOwners database.source receipt deadline
    if owners.isEmpty then continue
    let rows ← inquiryOwnerRows database owners rawByteBound
    unless rows.2.isEmpty do return rows
  return ({},#[])

/-- Arbitrary saved hints leave every pass of the actual discovery interpreter
and its final view unchanged. The IO observer is shared by both executions;
the claim is about memo refinement, not unselected source-domain pruning. -/
theorem indexed_saturation_memo_exact {σ : Type}
    (saved : SaturationMemo.Saved) (initial : σ) (all : List AllEdge)
    (sourceOwners : σ → List OutcomeEdge) (roots : σ → List Value)
    (depth : σ → WorkGraph → Option Nat)
    (evaluate : σ → RunView → List Value → IO (σ × List Matcher.Match))
    (inquiry : Value) (persistent : List UnionEdge) (current : String)
    (iterations : Nat) (enableLocalUnion : Bool)
    (record : List Value → RunView → IO Unit)
    (recordTrace : Matcher.DiscoveryTrace → IO Unit := fun _ => pure ()) :
    Matcher.discoverUsingM? initial all sourceOwners roots depth evaluate inquiry persistent
      current iterations enableLocalUnion (SaturationMemo.viewProvider saved) record (recordTrace := recordTrace) =
    Matcher.discoverUsingM? initial all sourceOwners roots depth evaluate inquiry persistent
      current iterations enableLocalUnion IncrementalQuotient.ViewProvider.reference record (recordTrace := recordTrace) :=
  Matcher.discoverUsingM_views_exact initial all sourceOwners roots depth evaluate inquiry
    persistent current iterations enableLocalUnion (SaturationMemo.viewProvider saved) record (recordTrace := recordTrace)

/-- Extend a pinned request's frequency table only at previously unread
keys. A context read cannot change the weights that produced its Work. -/
def extendDemandFrequencies (known fresh : Std.HashMap String Nat) : Std.HashMap String Nat :=
  fresh.fold (fun table unit count =>
    if known.contains unit then table else table.insert unit count) known

theorem extendDemandFrequencies_preserves (known fresh : Std.HashMap String Nat)
    (unit : String) (present : known.contains unit = true) :
    (extendDemandFrequencies known fresh).getD unit 0 = known.getD unit 0 := by
  unfold extendDemandFrequencies
  rw [Std.HashMap.fold_eq_foldl_toList]
  have preserve (entries : List (String × Nat)) (table : Std.HashMap String Nat)
      (stable : table.getD unit 0 = known.getD unit 0) :
      (entries.foldl (fun table entry =>
        if known.contains entry.1 then table else table.insert entry.1 entry.2) table).getD unit 0 =
        known.getD unit 0 := by
    induction entries generalizing table with
    | nil => exact stable
    | cons entry rest ih =>
      simp only [List.foldl_cons]
      cases found : known.contains entry.1 with
      | true => simpa only [found, ↓reduceIte] using ih table stable
      | false =>
        have distinct : entry.1 ≠ unit := by
          intro same
          rw [same, present] at found
          contradiction
        have inserted : (table.insert entry.1 entry.2).getD unit 0 = table.getD unit 0 := by
          simp [Std.HashMap.getD_insert, distinct]
        simpa only [found, Bool.false_eq_true, ↓reduceIte] using
          ih (table.insert entry.1 entry.2) (inserted.trans stable)
  exact preserve fresh.toList known rfl

/-- Completeness and stability are carried into the production search path.
An omitted requested zero is an error, rather than an invented default. -/
structure DemandFrequencyRead (known : Std.HashMap String Nat) (terms : List String) where
  table : Std.HashMap String Nat
  complete : ∀ unit ∈ terms, table.contains unit = true
  preserves : ∀ unit, known.contains unit = true → table.getD unit 0 = known.getD unit 0

def readDemandFrequencies (read : List String → IO (Std.HashMap String Nat))
    (known : Std.HashMap String Nat) (terms : List String) : IO (DemandFrequencyRead known terms) := do
  let missing := terms.filter (!known.contains ·)
  let fresh ← read missing
  let table := extendDemandFrequencies known fresh
  if complete : terms.all table.contains = true then
    pure {
      table
      complete := List.all_eq_true.mp complete
      preserves := fun unit present => extendDemandFrequencies_preserves known fresh unit present
    }
  else throw (IO.userError "published discovery frequency read omitted a demanded unit")

/-- Every explicit decomposition supplied by this turn contributes both its
parent and its children to the saved demand lookup. The certificate prevents
an unpublished parent from hiding a saved subtree beneath its child. -/
structure TopologyDemand (all : List AllEdge) where
  works : List Value
  references : ∀ edge ∈ all, ∀ work ∈ edge.parent :: edge.children, work ∈ works

def topologyDemand (roots : List Value) (all : List AllEdge) : TopologyDemand all := {
  works := roots ++ all.flatMap (fun edge => edge.parent :: edge.children)
  references := by
    intro edge saved work referenced
    exact List.mem_append_right _ (List.mem_flatMap.mpr ⟨edge, saved, referenced⟩)
}

theorem topology_demand_keeps_references (roots : List Value) (all : List AllEdge)
    (edge : AllEdge) (saved : edge ∈ all) (work : Value)
    (referenced : work ∈ edge.parent :: edge.children) :
    work ∈ (topologyDemand roots all).works :=
  (topologyDemand roots all).references edge saved work referenced

/-- Both candidate lanes need the global child-role lookup. A pending owner
can occupy an already saved All child position without having a saved Outcome
row; consulting only persisted candidates changes its completion judgment. -/
structure MembershipDemand (saved staged : List Matcher.Candidate) where
  works : List Value
  savedCovered : ∀ candidate ∈ saved, candidate.edge.work ∈ works
  stagedCovered : ∀ candidate ∈ staged, candidate.edge.work ∈ works

def membershipDemand (saved staged : List Matcher.Candidate) : MembershipDemand saved staged := {
  works := hashDistinct ((saved ++ staged).map (·.edge.work))
  savedCovered := by
    intro candidate present
    exact (HashDistinct.mem _ _).mpr (List.mem_map.mpr
      ⟨candidate, List.mem_append_left _ present, rfl⟩)
  stagedCovered := by
    intro candidate present
    exact (HashDistinct.mem _ _).mpr (List.mem_map.mpr
      ⟨candidate, List.mem_append_right _ present, rfl⟩)
}

theorem membership_demand_covers_staged (saved staged : List Matcher.Candidate)
    (candidate : Matcher.Candidate) (present : candidate ∈ staged) :
    candidate.edge.work ∈ (membershipDemand saved staged).works :=
  (membershipDemand saved staged).stagedCovered candidate present

/-- A full relation value decides membership after the hash lookup.
This counts projected owners only; it does not filter the matching domain. -/
def projectedOutcomeCount (original projected : List OutcomeEdge) : Nat :=
  let known := Std.HashSet.ofList (original.map (·.relation))
  (projected.filter fun edge => !known.contains edge.relation).length

theorem projectedOutcomeCount_exact (original projected : List OutcomeEdge) :
    projectedOutcomeCount original projected =
      (projected.filter fun edge =>
        !(original.any fun saved => saved.relation == edge.relation)).length := by
  unfold projectedOutcomeCount
  dsimp only
  apply congrArg List.length
  apply List.filter_congr
  intro edge _
  rw [Std.HashSet.contains_ofList, List.contains_map]
  exact congrArg Bool.not (List.any_congr rfl (fun _ => BEq.comm))

/-- Child membership depends on All edges alone. Do not materialize
every loaded Outcome merely to project this independent topology field. -/
def sourceSubworks (all : List AllEdge) : List Value :=
  hashDistinct (all.flatMap (·.children))

theorem sourceSubworks_exact (all : List AllEdge) (outcomes : List OutcomeEdge) :
    sourceSubworks all = ({all, outcomes} : WorkGraph).subworks :=
  HashDistinct.reference _

/-- Add source references for admitted observations without adding a completed
    operation or replacing an existing source use. -/
def withObservedAdvisorySources (handoff : Handoff) (owners : Synapses.ObservedBlocks.Owners)
    (identities : List (String × String)) : Option {next : Handoff //
      next.completed = handoff.completed ∧ next.blocksCurrent = handoff.blocksCurrent} := do
  let mut records := handoff.sourceRecords
  let mut uses := handoff.sourceUses
  for key in hashDistinct identities do
    let owner ← owners[key]?
    let provenance := if owner.provenance.isEmpty then [SourceEvidence.unverified] else owner.provenance
    records := (records ++ provenance).eraseDups
    let refs := sourceReferences records provenance
    if !uses.any (fun use => use.owner == key.2 && use.references == refs) then
      uses := uses ++ [{owner := key.2,references := refs,completed := false}]
  return ⟨{handoff with sourceRecords := records,sourceUses := uses},rfl,rfl⟩

/-- Append a verified advisory part only when the existing packet, its source
status envelopes and the complete new part fit. Native control remains with
the original extraction. A second reconciliation applies ordinary receipts. -/
def fitObservedBlockPart (handoff : Handoff) (packet : DeliveryPacket) (owners : Synapses.ObservedBlocks.Owners)
    (groups : Array (Array Synapses.CanonicalSource.StoredRow)) (delivered : List String)
    (chars bytes : Nat) (format : OwnerStatusFormat := .full) : Option (BoundedDelivery chars bytes) := do
  guard (!groups.isEmpty && handoff.controlDeltaChars == 0)
  let rows ← (Synapses.CanonicalSource.Delivery.merge groups.flatten).toOption
  let original : Synapses.CanonicalSource.Delivery.Part := {rows}
  let part ← original.remaining delivered
  let rendered := part.render
  let packet := {packet with parts := packet.parts ++ [{keys := part.keys,text := rendered,shared := some part}]}
  let text := packet.render
  let reserve := ownerStatusReserve (handoff.sourceUses.map (·.owner) ++ part.owners) format
  guard (text.length+reserve.1 ≤ chars && text.utf8ByteSize+reserve.2 ≤ bytes)
  let next ← withObservedAdvisorySources {handoff with packet := some packet,text} owners
    (part.rows.toList.flatMap fun row => row.origins.toList.map fun o =>
      (o.binding.database,o.binding.owner))
  next.val.reconcileDelivery delivered chars bytes

def addObservedBlockPart (handoff : Handoff) (packet : DeliveryPacket) (owners : Synapses.ObservedBlocks.Owners)
    (groups : Array (Array Synapses.CanonicalSource.StoredRow)) (delivered : List String)
    (chars bytes : Nat) (format : OwnerStatusFormat := .full) : Option Handoff :=
  (fitObservedBlockPart handoff packet owners groups delivered chars bytes format).map (·.handoff)

/-- An explicit original can form the first advisory part when graph fitting
produces no packet. Use the same admission, receipts and budgets as an append. -/
def originalAdvisoryDelivery (owners : Synapses.ObservedBlocks.Owners)
    (rows : Array Synapses.CanonicalSource.StoredRow) (delivered : List String) (chars bytes : Nat) :
    Option {delivery : BoundedDelivery chars bytes // delivery.handoff.carriesControl = false} := do
  let packet : DeliveryPacket := {header := "", footer := "", parts := []}
  let base := {sourceRefresh [] with reason := "direct-original-advisory"}
  let delivery ← fitObservedBlockPart base packet owners #[rows] delivered chars bytes
  let handoff := {delivery.handoff with advisory := delivery.handoff.sourceUses.length}
  if advisory : handoff.carriesControl = false then
    return ⟨⟨handoff, delivery.charsFit, delivery.bytesFit⟩, advisory⟩
  else none

theorem original_advisory_no_control (owners : Synapses.ObservedBlocks.Owners)
    (rows : Array Synapses.CanonicalSource.StoredRow) (delivered : List String) (chars bytes : Nat) :
    (originalAdvisoryDelivery owners rows delivered chars bytes).any
      (fun delivery => delivery.val.handoff.carriesControl) = false := by
  cases originalAdvisoryDelivery owners rows delivered chars bytes with
  | none => rfl
  | some delivery => exact delivery.property

def DeliveryPacket.observedFragments (packet : DeliveryPacket) : Array Synapses.ObservedBlocks.Fragment :=
  packet.parts.toArray.flatMap fun part => match part.context with
    | none => #[]
    | some c => c.fragments.toArray.map fun f => ⟨c.owner,f.first,f.first+f.original.length,f.presentation.1⟩

def DeliveryPacket.sharedRows (packet : DeliveryPacket) : Array Synapses.CanonicalSource.StoredRow :=
  packet.parts.toArray.flatMap fun part => (part.shared.map (·.rows)).getD #[]

namespace OriginalReadContinuation

open Synapses.CanonicalSource

def retainWitness (witness : Packet.ReadOrigin) (row : StoredRow) : Option StoredRow :=
  let origins := row.origins.filter (fun origin => Packet.readOrigin origin == witness)
  if origins.isEmpty then none else some {row with origins}

theorem retainWitness_original (witness : Packet.ReadOrigin) (row kept : StoredRow)
    (result : retainWitness witness row = some kept) :
    kept.key = row.key ∧ kept.code = row.code ∧
      ∀ origin ∈ kept.origins, Packet.readOrigin origin = witness := by
  unfold retainWitness at result
  dsimp only at result
  split at result
  · simp at result
  · cases Option.some.inj result
    exact ⟨rfl,rfl,fun _ present => beq_iff_eq.mp (Array.mem_filter.mp present).2⟩

def rowsAfter (anchor : StoredRow) (witness : Packet.ReadOrigin)
    (rows : Std.HashMap Key StoredRow) (limit : Nat) : List StoredRow :=
  let candidate := (List.range limit).map fun offset =>
    (rows[Key.mk anchor.key.file (anchor.key.line+1+offset)]?).bind (retainWitness witness)
  (candidate.takeWhile Option.isSome).filterMap id

theorem rowsAfter_within_limit (anchor : StoredRow) (witness : Packet.ReadOrigin)
    (rows : Std.HashMap Key StoredRow) (limit : Nat) :
    (rowsAfter anchor witness rows limit).length ≤ limit := by
  unfold rowsAfter
  apply Nat.le_trans (List.length_filterMap_le _ _)
  exact Nat.le_trans (List.takeWhile_sublist _).length_le (by simp)

def originalReadLimit : Nat := 32

/-- An observed row at the edge of a delivered excerpt can also belong to
another native read. Admit that read only from this DB's checked live root,
with its actual occurrence and file dependency. The row links are advisory. -/
def checkOwner (db : Synapses.Recommend.Prepared) (witness : Packet.ReadOrigin)
    (file : Synapses.File) (question : String) (delivered : List String) :
    IO (Option Synapses.ObservedBlocks.Owner) := do
  unless witness.1 == db.source.head.identity do return none
  let some ownerKey := Persistence.SelectionKey.check? witness.2.1 | return none
  let candidates ← Persistence.Store.getIds db.source.get ("owner:" ++ toString ownerKey.digest)
  let [id] ← candidates.filterM (fun id =>
    (db.source.get (Persistence.Store.key "member" id)).map Option.isSome) | return none
  let reader ← Persistence.Store.NodeReader.new db.source
  let located ← reader.locateOutcome id
  let body := located.header.outcome
  unless (← Persistence.Store.readFrame db.source db.source.get body).frame == .atom do return none
  let size ← Persistence.Store.getNat db.source.get (Persistence.Store.key "body" body)
  unless size ≤ 131072 do return none
  let edge ← reader.outcome located
  let some (ordinal, originalId) ← reader.liveRoot? edge.relation | return none
  unless id == originalId && relationKey edge.relation == witness.2.1 &&
      relationKey edge.work == witness.2.2.1 &&
      (Synapses.Provenance.identities edge).contains witness.2.2.2 &&
      advisoryPositionAllowed (acceptedAdvisoryFrontier question witness.1 delivered) ordinal do
    return none
  let provenance ← reader.sources id
  let .ok files := Synapses.Extraction.fileMap (provenance.toArray.map toJson) | return none
  unless files.contains file do return none
  return some ⟨relationKey edge.work,files,provenance⟩

/-- Only change the presentation. The receipt retains both independent
parts and the compact writer keeps each read header with its original rows. -/
def compactPacket (packet : DeliveryPacket) : DeliveryPacket :=
  {packet with joinShared := true, groupReads := true}

theorem compactPacket_keeps_original_parts (packet : DeliveryPacket) :
    (compactPacket packet).parts = packet.parts ∧ (compactPacket packet).frames = packet.frames :=
  ⟨rfl,rfl⟩

/-- Link a visible equality test to a case label only when both spell the
same selector and qualified value. Unparsed expressions remain ordinary rows. -/
def qualifiedChoice (text : String) : Bool :=
  let words := (text.replace "::" ".").splitOn "."
  words.length ≥ 2 && words.all (fun word => !word.isEmpty && word.toList.all QueryLiterals.nameChar)

def comparedChoices (code : String) : List (String × String) := Id.run do
  if code.length > 512 then return []
  let parts := code.splitOn "=="
  let name := fun (c : Char) => QueryLiterals.nameChar c || c == '.' || c == ':' || c == '>'
  return (parts.zip (parts.drop 1)).filterMap fun (left,right) => do
    let left := left.trimAscii.toString
    let called := left.endsWith "()"
    let stem := if called then (left.dropEnd 2).toString else left
    let selector := String.ofList ((stem.toList.reverse.takeWhile name).reverse)
    let value := String.ofList (right.trimAscii.toString.toList.takeWhile name)
    guard (!selector.isEmpty && qualifiedChoice value)
    return (selector ++ if called then "()" else "", value)

def switchSelector? (code : String) : Option String := do
  let body ← code.trimAscii.toString.dropPrefix? "switch"
  let opening ← body.toString.trimAscii.toString.dropPrefix? "("
  let contents ← opening.toString.trimAscii.toString.dropSuffix? "{"
  let selector ← contents.toString.trimAscii.toString.dropSuffix? ")"
  return selector.toString.trimAscii.toString

def caseValue? (code : String) : Option String := do
  let named ← code.trimAscii.toString.dropPrefix? "case "
  let value ← named.toString.trimAscii.toString.dropSuffix? ":"
  return value.toString.trimAscii.toString

def choiceGroups (recorded : Array StoredRow) (values : List String) : Array AlternativeEntries.Group :=
  AlternativeEntries.groups recorded |>.filter fun group =>
    recorded.any (fun row => AlternativeEntries.touches group row.key.line &&
      (caseValue? row.code).any values.contains)

theorem choiceGroups_original (recorded : Array StoredRow) (values : List String)
    (g : AlternativeEntries.Group) (chosen : g ∈ choiceGroups recorded values) :
    g ∈ AlternativeEntries.groups recorded := by
  exact (Array.mem_filter.mp chosen).1

def choiceScopes (anchor : StoredRow) (continuation : List StoredRow)
    (comparisons : List (String × String)) : Array (Array StoredRow) := Id.run do
  let interior := continuation.takeWhile (fun row => row.code.trimAscii.isEmpty ||
    Records.indentation row.code > Records.indentation anchor.code)
  let starting := interior.dropWhile fun row => row.code.trimAscii.isEmpty ||
    row.code.trimAscii.startsWith "//"
  let some opening := starting.head? | return #[]
  let some selector := switchSelector? opening.code | return #[]
  let values := (comparisons.filter (·.1 == selector)).map (·.2)
  if values.isEmpty then return #[]
  let nested := (starting.drop 1).takeWhile fun row =>
    !(row.code.trimAscii.startsWith "}" &&
      Records.indentation row.code ≤ Records.indentation opening.code)
  let recorded := (opening :: nested).toArray
  return (choiceGroups recorded values).map fun group =>
    #[opening] ++ recorded.filter fun row => group.first ≤ row.key.line && row.key.line ≤ group.last

/-- Keep a verified alternate branch of a comparison already in the packet.
Read the bounded overlap from the pinned row cache, with one original witness
for the fallback marker and all newly included rows. -/
def guardedAlternatives (source : IndexedContext) (base : Handoff)
    (owners : Synapses.ObservedBlocks.Owners) (delivered : List String) (chars bytes : Nat) : IO Handoff := do
  let some ready := base.advisoryPacket? | return base
  let packet := ready.val
  let visible := packet.sharedRows
  let shown := Std.HashSet.ofArray (visible.map (·.key))
  let byLine := Std.HashMap.ofList (visible.toList.map fun row => (row.key,row))
  let fallback := visible.filter (fun row => row.code.trimAscii.toString == "default:")
  if fallback.isEmpty then return base
  let now ← IO.monoMsNow
  let deadline := min (now+350) (source.hookDeadline.getD (now+350))
  let mut used := 0
  let mut additions : Array (Array StoredRow) := #[]
  let mut cached : Std.HashMap (String × Synapses.File × Nat) (Array StoredRow) := {}
  for anchor in fallback do
    if used ≥ 6 || additions.size ≥ 3 || (← IO.monoMsNow) ≥ deadline then break
    let left := anchor.key.line-24
    let earlier := (List.range (anchor.key.line-left)).filterMap fun step =>
      byLine[Key.mk anchor.key.file (left+step)]?
    let witnesses := (anchor.origins.map Packet.readOrigin).toList.eraseDups
    for witness in witnesses do
      if used ≥ 6 || (← IO.monoMsNow) ≥ deadline then break
      let key := (witness.1,witness.2.1)
      unless owners[key]?.any (fun owner => owner.work == witness.2.2.1 &&
          owner.files.contains anchor.key.file) do continue
      let comparisons := earlier.flatMap fun row =>
        if (retainWitness witness row).isSome then comparedChoices row.code else []
      if comparisons.isEmpty then continue
      let some prepared := source.synaptic.find? (·.source.head.identity == witness.1) | continue
      let some cache := prepared.canonical | continue
      used := used+1
      let first := Blocks.page anchor.key.line
      let last := Blocks.page (anchor.key.line+96)
      let mut rows : Std.HashMap Key StoredRow := {}
      for page in [first:last+1] do
        let address := (witness.1,anchor.key.file,page)
        let chunk ← match cached[address]? with
          | some chunk => pure chunk
          | none => cache.bucket anchor.key.file page
        cached := cached.insert address chunk
        for row in chunk do rows := rows.insert row.key row
      let some verified := rows[anchor.key]? | continue
      if verified.code != anchor.code || (retainWitness witness verified).isNone then continue
      let scopes := choiceScopes anchor (rowsAfter anchor witness rows 96) comparisons
      let new := scopes.map (·.filter fun row => !shown.contains row.key)
      additions := additions ++ (new.filter (!·.isEmpty)).take (3-additions.size)
      if !new.isEmpty || used ≥ 6 || (← IO.monoMsNow) ≥ deadline then break
  let fitted := if additions.isEmpty then none else
    let compact := compactPacket packet
    addObservedBlockPart base compact owners additions delivered
        (chars-sourceStatusReserve) (bytes-sourceStatusByteReserve) base.ownerStatusFormat
  Receipt.observe source.receipt "guarded-alternatives" (Json.mkObj [
    ("markers",toJson fallback.size),("reads",toJson used),
    ("regions",toJson (additions.map (·.map (·.key.line)))),
    ("included",toJson fitted.isSome)])
  return fitted.getD base

def supplement (source : IndexedContext) (base : Handoff) (question : String)
    (delivered : List String) (chars bytes : Nat) : IO Handoff := do
  let some ready := base.advisoryPacket? | return base
  let packet := ready.val
  let visible := packet.sharedRows
  if visible.isEmpty then return base
  let keys := Std.HashSet.ofArray (visible.map (·.key))
  let acknowledged := Std.HashSet.ofList delivered
  let mut tails : Std.HashMap (String × Synapses.File) StoredRow := {}
  for row in visible do
    for origin in row.origins do
      let key := (origin.binding.database,row.key.file)
      if (tails[key]?).all (fun previous => previous.key.line < row.key.line) then
        tails := tails.insert key row
  let now ← IO.monoMsNow
  let deadline := min (now+250) (source.hookDeadline.getD (now+250))
  let mut groups := #[]
  let mut owners : Synapses.ObservedBlocks.Owners := {}
  let mut probes := 0
  let ordered := tails.toArray.qsort (fun ((a,f),_) ((b,g),_) =>
    if a != b then a < b else if f.relative != g.relative then f.relative < g.relative
    else if f.fingerprint != g.fingerprint then f.fingerprint < g.fingerprint else f.bytes < g.bytes)
  for db in source.synaptic do
    let some cache := db.canonical | continue
    for ((database,file),anchor) in ordered do
      if database != db.source.head.identity then continue
      if probes ≥ 8 || (← IO.monoMsNow) ≥ deadline then break
      let frontier := anchor.key.line
      let start := Blocks.page frontier
      let stop := Blocks.page (frontier+originalReadLimit)
      let mut rows : Std.HashMap Key StoredRow := {}
      for bucket in [start:stop+1] do
        for row in ← cache.bucket file bucket do
          rows := rows.insert row.key row
      probes := probes+1
      let some verified := rows[anchor.key]? | continue
      unless anchor.code == verified.code do continue
      let some next := rows[Key.mk file (frontier+1)]? | continue
      for witness in (next.origins.map Packet.readOrigin).toList.eraseDups.take 4 do
        if (← IO.monoMsNow) ≥ deadline then break
        unless verified.origins.any (fun origin => Packet.readOrigin origin == witness) do continue
        let after := rowsAfter anchor witness rows originalReadLimit
        let added := after.filter fun row => !keys.contains row.key &&
          !acknowledged.contains (Delivery.rowKey row.key)
        if added.isEmpty then continue
        let some owner ← checkOwner db witness file question delivered | continue
        owners := owners.insert (database,witness.2.1) owner
        groups := groups.push added.toArray
        break
  let result := (addObservedBlockPart base packet owners groups delivered chars bytes base.ownerStatusFormat)
    |>.filter fun next =>
      let reserve := ownerStatusReserve (next.sourceUses.map (·.owner)) next.ownerStatusFormat
      next.text.length+reserve.1+sourceStatusReserve ≤ chars &&
        next.text.utf8ByteSize+reserve.2+sourceStatusByteReserve ≤ bytes
  Receipt.observe source.receipt "original-read-continuation" (Json.mkObj [
    ("lookups",toJson probes),("offered",toJson (groups.map (·.size))),
    ("included",toJson result.isSome)])
  let some fitted := result | return base
  let some next := fitted.packet | return fitted
  let compact := compactPacket next
  let text := compact.render
  let used := text.utf8ByteSize
  let original := fitted.text.utf8ByteSize
  let smaller := text.length ≤ fitted.text.length && used < original
  Receipt.observe source.receipt "original-read-continuation-wire" (Json.mkObj [
    ("before",toJson original),("after",toJson (if smaller then used else original))])
  return if smaller then {fitted with packet := some compact,text} else fitted

end OriginalReadContinuation

namespace SelectedLocationEvidence
open Synapses.CanonicalSource

/-- Only rows under one original read may form a new source paragraph. -/
def inRead (origin : Packet.ReadOrigin) (rows : Array StoredRow) : Bool :=
  rows.all (fun row => row.origins.any (fun r => Packet.readOrigin r == origin))

theorem inRead_identifies_original (origin : Packet.ReadOrigin) (rows : Array StoredRow)
    (whole : inRead origin rows = true) (row : StoredRow) (member : row ∈ rows) :
    row.origins.any (fun witness => Packet.readOrigin witness == origin) = true :=
  Array.all_eq_true'.mp whole row member

theorem inRead_append (origin : Packet.ReadOrigin) (first second : Array StoredRow)
    (left : inRead origin first = true) (right : inRead origin second = true) :
    inRead origin (first ++ second) = true := by
  simp only [inRead] at left right ⊢
  simp [left,right]

/-- The supplement uses the same layout records and query option spellings
as the canonical source route. A posting only nominates an address. Return
it only when the existing admitted rows contain the whole original read.
Canonical lookup establishes availability. Actual delivery is checked
against the fitted packet and prior acknowledgments. -/
def publishedOptions (source : IndexedContext) (owners : Synapses.ObservedBlocks.Owners)
    (files : Std.HashSet Synapses.File) (rows : Std.HashMap String (Array StoredRow))
    (question : String) (deadline : Nat)
    (recent : Std.HashMap (String × String) (Array Synapses.ObservedLineIndex.OptionBlock) := {}) :
    IO (Array StoredRow) := do
  let mut found := #[]
  let mut requests := 0
  let limits : Synapses.Recommend.Limits := {}
  for prepared in source.synaptic do
    if prepared.observedLines.isNone && recent.isEmpty then continue
    let db := prepared.source.head.identity
    for file in files.toArray do
      for option in QueryLiterals.query question do
        if requests ≥ limits.requests || (← IO.monoMsNow) ≥ deadline then return #[]
        let indexed ← match prepared.observedLines with
          | some table => do
            Synapses.ObservedOperationCache.optionBlocks table file option limits.facts deadline
              (fun owner => owners.contains (db,owner))
          | none => pure #[]
        let candidates := indexed ++ recent.getD (db,Synapses.ObservedLineIndex.optionKey file option) #[]
        requests := requests+1
        for hit in candidates do
          if (← IO.monoMsNow) ≥ deadline then return #[]
          let some owner := owners[(db,hit.owner)]? | continue
          unless owner.files.contains file && 0 < hit.first && hit.first ≤ hit.last &&
              hit.last+1-hit.first ≤ 2048 do continue
          let block := (rows.getD hit.owner #[]).filter fun row => row.key.file == file &&
            hit.first ≤ row.key.line && row.key.line ≤ hit.last
          unless block.map (·.key.line) == (Array.range (hit.last+1-hit.first)).map (hit.first+·) do continue
          let some first := block[0]? | continue
          unless (QueryLiterals.identifiers first.code).any (fun name =>
            option.length < name.length && QueryLiterals.suffix option name) do continue
          let some witness := first.origins.find? (fun o =>
            o.binding.database == db && o.binding.owner == hit.owner && o.binding.work == owner.work &&
              inRead (Packet.readOrigin o) block) | continue
          let origin := Packet.readOrigin witness
          found := found ++ block.map fun row =>
            {row with origins := row.origins.filter (fun o => Packet.readOrigin o == origin)}
          if found.size ≥ limits.facts then return #[]
  IO.ofExcept (Delivery.merge found)

/-- A witnessed call in a named file can answer an operation specified by
the inquiry. The stored posting is checked against the actual original row. -/
def publishedCalls (source : IndexedContext) (owners : Synapses.ObservedBlocks.Owners)
    (files : Std.HashSet Synapses.File) (rows : Std.HashMap String (Array StoredRow))
    (question : String) : IO (Array StoredRow) := do
  let query := Synapses.InquiryCalls.phrases question
  if query.isEmpty then return #[]
  let mut found := #[]
  for prepared in source.synaptic do
    let some table := prepared.observedLines | continue
    let db := prepared.source.head.identity
    let allowed := (owners.toArray.filterMap fun ((database,owner),record) =>
      if database == db && record.files.any files.contains then some owner else none)
    let hits ← Synapses.InquiryCallIndex.lookup table (Std.HashSet.ofArray allowed) query
    for hit in hits do
      if found.size ≥ 256 then return #[]
      unless files.contains hit.file do continue
      let some owner := owners[(db,hit.owner)]? | continue
      let some row := (rows.getD hit.owner #[]).find? (·.key == ⟨hit.file,hit.line⟩) | continue
      unless (ObservedCalls.callNames row.code).contains hit.name do continue
      let origins := row.origins.filter fun o =>
        o.binding.database == db && o.binding.owner == hit.owner && o.binding.work == owner.work &&
          o.binding.first+1 == hit.extent.first && o.binding.limit == hit.extent.last
      if !origins.isEmpty then found := found.push {row with origins}
  IO.ofExcept (Delivery.merge found)

structure Offer where
  destination : Nat
  origin : Packet.ReadOrigin
  rows : Array StoredRow
  chars : Nat
  tie : String
  scope : Synapses.Range
  context : Array StoredRow
  newWitness : Bool

def admittedWitness? (owners : Synapses.ObservedBlocks.Owners) (database : String)
    (file : Synapses.File) (rows : Array StoredRow) : Option Packet.ReadOrigin := do
  let first ← rows[0]?
  let witness ← first.origins.find? fun origin =>
    let binding := origin.binding
    binding.database == database &&
      (owners[(database,binding.owner)]?).any (fun owner => owner.work == binding.work && owner.files.contains file) &&
      inRead (Packet.readOrigin origin) rows
  return Packet.readOrigin witness

def shortFileLocation (range : Synapses.Range) : Bool :=
  range.file?.isSome && range.valid && range.last + 1 - range.first ≤ 16

/-- A position can nominate a complete short original even when the packet
has no frame for that file. The pinned publication checks displayed positions
against the original output. Admission still requires one original read from
an admitted Work, even when the read has no captured file dependency. -/
def pinnedLocationOrigin? (owners : Synapses.ObservedBlocks.Owners) (database : String)
    (range : Synapses.Range) (block : Cache.ReadRange range) : Option Packet.ReadOrigin := do
  let file ← range.file?
  let first ← block.rows[0]?
  guard (block.rows.all (fun row => row.key.file == file))
  let origin ← first.origins.find? fun witness =>
    let binding := witness.binding
    binding.database == database &&
      owners[(database,binding.owner)]?.any (·.work == binding.work) &&
      inRead (Packet.readOrigin witness) block.rows
  return Packet.readOrigin origin

def witnessedLocation? (owners : Synapses.ObservedBlocks.Owners) (database : String)
    (range : Synapses.Range) (block : Cache.ReadRange range) : Option (Array StoredRow) := do
  let origin ← pinnedLocationOrigin? owners database range block
  return block.rows.map fun row => {row with origins := row.origins.filter (fun witness =>
    Packet.readOrigin witness == origin)}

theorem witnessed_location_keeps_rows (owners : Synapses.ObservedBlocks.Owners) (database : String)
    (range : Synapses.Range) (block : Cache.ReadRange range) (result : Array StoredRow)
    (found : witnessedLocation? owners database range block = some result) :
    result.map (fun row => (row.key,row.code)) = block.rows.map (fun row => (row.key,row.code)) := by
  unfold witnessedLocation? at found
  cases lookup : pinnedLocationOrigin? owners database range block <;> simp [lookup] at found
  subst result
  simp

def locationInRows (keys : Std.HashSet Key) (range : Synapses.Range) : Bool :=
  match range.file? with
  | none => false
  | some file =>
    let count := range.last+1-range.first
    (range.valid && count ≤ keys.size) && (List.range count).all
      (fun offset => keys.contains ⟨file,range.first+offset⟩)

theorem location_in_rows_has_each_line (keys : Std.HashSet Key) (range : Synapses.Range)
    (file : Synapses.File) (identified : range.file? = some file)
    (covered : locationInRows keys range = true) (offset : Nat)
    (within : offset < range.last+1-range.first) :
    keys.contains ⟨file,range.first+offset⟩ = true := by
  rw [locationInRows,identified] at covered
  exact List.all_eq_true.mp (Bool.and_eq_true_iff.mp covered).2 offset (List.mem_range.mpr within)

/-- Remove positions made redundant by the code in this packet. Verify the
canonical suffix before changing it so other frame text is retained. -/
def replaceCoveredPositions (keys : Std.HashSet Key) (frame : DeliveryFrame) : DeliveryFrame := Id.run do
  let remaining := frame.canonicalPositions.filter (!locationInRows keys ·)
  if remaining.size == frame.canonicalPositions.size then return frame
  let suffix := Delivery.renderLocators frame.canonicalPositions true
  let some leading := frame.text.dropSuffix? suffix | return frame
  return {frame with canonicalPositions := remaining, text := leading.toString ++ Delivery.renderLocators remaining true}

def fitShortLocations (base : Handoff) (packet : DeliveryPacket) (owners : Synapses.ObservedBlocks.Owners)
    (groups : Array (Array StoredRow)) (delivered : List String) (chars bytes : Nat) :
    Option (BoundedDelivery chars bytes) := do
  guard (!groups.isEmpty)
  let rows := groups.flatten
  let keys := Std.HashSet.ofArray ((packet.sharedRows ++ rows).map (·.key))
  let packet := {packet with
    frames := packet.frames.map (replaceCoveredPositions keys)
    groupReads := packet.joinShared || packet.groupReads}
  let format : OwnerStatusFormat := .table
  fitObservedBlockPart {base with ownerStatusFormat := format} packet owners #[rows] delivered chars bytes format

/-- Fill spare packet capacity from complete short locations, removing
the positions each addition covers. A completed pass is bounded by original
reads. If the hook's remaining allowance expires, retain the prior packet. -/
def deliverShortLocations (source : IndexedContext) (base : Handoff)
    (owners : Synapses.ObservedBlocks.Owners) (delivered : List String)
    (chars bytes : Nat) (locations : Array Synapses.Range) : IO Handoff := do
  let some packet := base.packet | return base
  if base.completed != 0 || base.blocksCurrent || base.controlDeltaChars != 0 ||
      locations.isEmpty then return base
  let now ← IO.monoMsNow
  let deadline := Deadline.verification now (source.hookDeadline.getD (now+600))
  let available := (chars-sourceStatusReserve,bytes-sourceStatusByteReserve)
  let acknowledged := Std.HashSet.ofList delivered
  let mut files := Std.HashSet.ofArray (packet.sharedRows.map (·.key.file))
  let mut reads := 0
  let mut found := 0
  let mut witnessed := 0
  let mut expired := false
  let mut groups : Array (Array StoredRow) := #[]
  let mut result : Option (BoundedDelivery available.1 available.2) := none
  for range in locations do
    if (← IO.monoMsNow) ≥ deadline then
      expired := true
      break
    unless shortFileLocation range do continue
    let some file := range.file? | continue
    if files.contains file then continue
    for db in source.synaptic do
      if reads ≥ 8 then break
      if (← IO.monoMsNow) ≥ deadline then
        expired := true
        break
      let some cache := db.canonical | continue
      reads := reads + 1
      let some block ← cache.resolve? range | continue
      found := found + 1
      let some original := witnessedLocation? owners db.source.head.identity range block | continue
      witnessed := witnessed + 1
      let rows := original.filter fun row => !acknowledged.contains (Delivery.rowKey row.key)
      if rows.isEmpty then continue
      let next := groups.push rows
      if let some fitted := fitShortLocations base packet owners next delivered available.1 available.2 then
        groups := next
        result := some fitted
        files := files.insert file
      break
    if reads ≥ 8 || expired then break
  let deadlineExpired := expired || (← IO.monoMsNow) ≥ deadline
  let committed := if deadlineExpired then none else result
  Receipt.observe source.receipt "short-recorded-fit" (Json.mkObj [
    ("positions",toJson locations.size),("reads",toJson reads),("found",toJson found),
    ("witnessed",toJson witnessed),("groups",toJson groups.size),("fitted",toJson committed.isSome),
    ("deadlineExpired",toJson deadlineExpired),
    ("elapsedMs",toJson ((← IO.monoMsNow)-now)),("baseChars",toJson base.text.length),
    ("characterLimit",toJson available.1)])
  return (committed.map (·.handoff)).getD base


def finishShortLocations (source : IndexedContext) (rendered : Option Handoff)
    (synapticOwners : Array Synapses.Transport.Owner) (excluded : List Value)
    (delivered : List String) (chars bytes : Nat) : IO (Option Handoff) :=
  rendered.mapM fun prior => do
    let positions := (prior.packet.toList.flatMap (·.frames)).flatMap (·.canonicalPositions.toList)
    Receipt.observe source.receipt "short-recorded-input" (Json.mkObj [
      ("positions",toJson positions.length),("completed",toJson prior.completed),
      ("blocksCurrent",toJson prior.blocksCurrent),("controlChars",toJson prior.controlDeltaChars)])
    if positions.isEmpty then return prior
    try
      let owners := Synapses.ObservedBlocks.admittedOwners synapticOwners excluded (includeWithoutFiles := true)
      deliverShortLocations source prior owners delivered chars bytes positions.toArray
    catch error =>
      Receipt.observe source.receipt "short-recorded-locations" (Json.mkObj [("error",toJson error.toString)])
      return prior

def propose (spans : Array Synapses.Range) (packet : DeliveryPacket) (source : IndexedContext)
    (owners : Synapses.ObservedBlocks.Owners) (delivered : List String) (deadline : Nat) : IO (Array Offer) := do
  let parts := packet.parts.toArray
  let visible := Std.HashSet.ofArray (packet.sharedRows.map (·.key))
  let acknowledged := Std.HashSet.ofList delivered
  let mut headers : Std.HashMap (String × Synapses.File) (Array (Nat × Packet.ReadOrigin)) := {}
  for (part,i) in parts.zipIdx do
    let some shared := part.shared | continue
    let mut seen : Std.HashSet (Synapses.File × Packet.ReadOrigin) := {}
    for row in shared.rows do
      for origin in row.origins do
        let id := Packet.readOrigin origin
        let witness := (row.key.file,id)
        if seen.contains witness then continue
        seen := seen.insert witness
        let key := (origin.binding.database,row.key.file)
        headers := headers.insert key ((headers.getD key #[]).push (i,id))
  let mut offers := #[]
  for db in source.synaptic do
    let some cache := db.canonical | continue
    let mut seen : Std.HashSet Synapses.Range := {}
    for span in spans do
      if (← IO.monoMsNow) ≥ deadline then return #[]
      let some file := span.file? | continue
      let refs := headers.getD (db.source.head.identity,file) #[]
      if refs.isEmpty then continue
      for (lo,hi) in ← cache.blocks.enclosing file span.first span.first do
        let range := Synapses.Range.mk file lo hi
        if seen.contains range then continue
        seen := seen.insert range
        let some paragraph ← cache.resolve? range | continue
        let existing := refs.find? (fun (_,o) => inRead o paragraph.rows)
        let alternative := fun _ : Unit => do
          let (destination,_) ← refs[0]?
          let origin ← admittedWitness? owners db.source.head.identity file paragraph.rows
          return (destination,origin)
        let some (destination,origin) := existing.orElse alternative | continue
        let missing := paragraph.rows.filter fun row =>
          !visible.contains row.key && !acknowledged.contains (Delivery.rowKey row.key)
        if missing.isEmpty then continue
        let chars := (missing.map (fun row => (Packet.rowText row).length)).sum
        offers := offers.push ⟨destination,origin,missing,chars,(toJson range).compress,range,paragraph.rows,
          existing.isNone⟩
  return offers

def paragraphText (rows : Array StoredRow) : String :=
  "\n".intercalate (rows.toList.map (·.code))

def originalWords (text : String) : Std.HashSet String :=
  Std.HashSet.ofList ((text.toLower.splitToList (!Char.isAlpha ·)).filter (·.length ≥ 3))

def beforeOffer (a b : Offer) : Bool :=
  a.chars < b.chars || (a.chars == b.chars && a.tie < b.tie)

structure PairScan where
  pairs : Array Offer := #[]
  postingReads : Nat := 0
  blockReads : Nat := 0
  complete : Bool := true

def companions (source : IndexedContext) (packet : DeliveryPacket) (original : Array Offer)
    (delivered : List String) (deadline : Nat) : IO PairScan := do
  let seen := Std.HashSet.ofArray (packet.sharedRows.map (·.key))
  let ack := Std.HashSet.ofList delivered
  let limits : Synapses.Recommend.Limits := {}
  let mut scan : PairScan := {}
  let mut postings : Std.HashMap (String × Synapses.File × String) (Option (Array Nat)) := {}
  let mut paragraphs : Std.HashMap (String × Key) (Array (Nat × Nat)) := {}
  for primary in original.qsort beforeOffer do
    let text := paragraphText primary.context
    let cues := QueryLiterals.query text
    if cues.isEmpty then continue
    let some cache := source.synaptic.findSome? (fun db =>
      if db.source.head.identity == primary.origin.1 then db.canonical else none) | continue
    let some file := primary.scope.file? | continue
    let words := originalWords text
    let mut visited : Std.HashSet (Nat × Nat) := {}
    let mut closest : Option (Nat × Offer) := none
    for cue in cues do
      if (← IO.monoMsNow) ≥ deadline then return {scan with complete := false}
      let tag := Synapses.Index.contentKey (Names.SourceTerm.option cue)
      let address := (primary.origin.1,file,tag)
      unless postings.contains address do
        if (← IO.monoMsNow) ≥ deadline || scan.postingReads+scan.blockReads == limits.requests then
          return {scan with complete := false}
        let found ← Names.matchingLines cache.blocks.snapshot (cache.blocks.space ++ ":names")
          file tag limits.facts deadline
        postings := postings.insert address found
        scan := {scan with postingReads := scan.postingReads+1, complete := scan.complete && found.isSome}
      let some lines := (postings[address]?).join | continue
      for line in lines do
        let key : Key := ⟨file,line⟩
        let some atom ← cache.atom? key | continue
        unless atom.origins.toArray.any (fun o => Packet.readOrigin o == primary.origin) do continue
        let address := (primary.origin.1,key)
        unless paragraphs.contains address do
          if (← IO.monoMsNow) ≥ deadline || scan.postingReads+scan.blockReads == limits.requests then
            return {scan with complete := false}
          paragraphs := paragraphs.insert address (← cache.blocks.enclosing file line line)
          scan := {scan with blockReads := scan.blockReads+1}
        for (lo,hi) in paragraphs.getD address #[] do
          if visited.contains (lo,hi) then continue
          visited := visited.insert (lo,hi)
          let scope := Synapses.Range.mk file lo hi
          if (primary.scope.intersection? scope).isSome then continue
          let some block ← cache.resolve? scope | continue
          unless inRead primary.origin block.rows do continue
          let originalText := paragraphText block.rows
          unless (QueryLiterals.query originalText).any cues.contains &&
              (originalWords originalText).any words.contains do continue
          let missing := block.rows.filter (fun row =>
            !seen.contains row.key && !ack.contains (Delivery.rowKey row.key))
          if missing.isEmpty then continue
          let first := if lo > primary.scope.last then lo-primary.scope.last else primary.scope.first-hi
          let chars := (missing.map (fun row => (Packet.rowText row).length)).sum
          let offer : Offer := ⟨primary.destination,primary.origin,missing,chars,(toJson scope).compress,scope,
            block.rows,primary.newWitness⟩
          if closest.all (fun (distance,prior) =>
            first < distance || (first == distance && beforeOffer offer prior)) then
            closest := some (first,offer)
    if let some (_,companion) := closest then
      let rows := primary.rows ++ companion.rows
      let chars := primary.chars+companion.chars
      scan := {scan with pairs := scan.pairs.push {primary with rows, chars}}
  return scan

def fit (source : IndexedContext) (base : Handoff) (packet : DeliveryPacket)
    (owners : Synapses.ObservedBlocks.Owners) (delivered : List String)
    (chars bytes : Nat) (offers : Array Offer) (locationCount : Nat) (scan : PairScan) : IO Handoff := do
  if offers.isEmpty || base.advisoryPacket?.isNone then return base
  let compact := {packet with joinShared := true,groupReads := true}
  let compactText := compact.render
  let mut printedOwners := base.sourceUses.map (·.owner)
  let mut reserve := ownerStatusReserve printedOwners base.ownerStatusFormat
  let mut spent := (compactText.length+sourceStatusReserve,compactText.utf8ByteSize+sourceStatusByteReserve)
  let mut taken : Std.HashSet Key := {}
  let mut added : Std.HashMap Nat (Array StoredRow) := {}
  let mut witnessed : Std.HashSet (Nat × Synapses.File × Packet.ReadOrigin) := {}
  let mut sourceUses : List (String × String) := []
  for offer in scan.pairs.qsort beforeOffer ++ offers do
    let fresh := offer.rows.filter (!taken.contains ·.key)
    if fresh.isEmpty then continue
    let rows := fresh.map fun row =>
      {row with origins := row.origins.filter (fun o => Packet.readOrigin o == offer.origin)}
    let some file := offer.scope.file? | continue
    let sourceKey := (offer.destination,file,offer.origin)
    let newWitness := offer.newWitness && !witnessed.contains sourceKey
    let read := if newWitness then Packet.readCost offer.origin else (0,0)
    let newOwner := newWitness && !printedOwners.contains offer.origin.2.1
    let ownersAfter := if newOwner then offer.origin.2.1 :: printedOwners else printedOwners
    let reserveAfter := if newOwner then ownerStatusReserve ownersAfter base.ownerStatusFormat else reserve
    let charge := rows.foldl (fun (c,b) row =>
      let line := Packet.rowText row
      (c+line.length,b+line.utf8ByteSize)) (spent.1+read.1,spent.2+read.2)
    if charge.1+reserveAfter.1 > chars || charge.2+reserveAfter.2 > bytes then continue
    spent := charge
    reserve := reserveAfter
    printedOwners := ownersAfter
    if newWitness then
      witnessed := witnessed.insert sourceKey
      sourceUses := (offer.origin.1,offer.origin.2.1) :: sourceUses
    for row in rows do taken := taken.insert row.key
    added := added.insert offer.destination ((added.getD offer.destination #[]) ++ rows)
  if added.isEmpty then return base
  let parts := compact.parts.toArray.zipIdx.map fun (part,index) => Id.run do
    let some extra := added[index]? | return part
    let some shared := part.shared | return part
    let shared := {shared with rows := orderFileRows (shared.rows ++ extra)}
    return {part with shared := some shared,text := shared.render,keys := shared.keys}
  let packet := {compact with parts := parts.toList}
  let text := packet.render
  let some proposed := withObservedAdvisorySources {base with packet := some packet,text} owners sourceUses |
    return base
  let some checked := proposed.val.reconcileDelivery delivered chars bytes | return base
  let out := checked.handoff
  if out.text != text || out.text.length+reserve.1+sourceStatusReserve > chars ||
      out.text.utf8ByteSize+reserve.2+sourceStatusByteReserve > bytes then return base
  Receipt.observe source.receipt "selected-location-evidence" (Json.mkObj [
    ("locators",toJson locationCount),("offers",toJson offers.size),("pairs",toJson scan.pairs.size),
    ("newWitnessOffers",toJson (offers.filter (·.newWitness)).size),
    ("newWitnessesDelivered",toJson witnessed.size),
    ("postingReads",toJson scan.postingReads),("blockReads",toJson scan.blockReads),
    ("searchComplete",toJson scan.complete),("addedRows",toJson taken.size),
    ("chars",toJson out.text.length)])
  return out

def supplement (source : IndexedContext) (base : Handoff) (owners : Synapses.ObservedBlocks.Owners)
    (delivered : List String)
    (chars bytes : Nat) (paired := false) : IO Handoff := do
  let some packet := base.advisoryPacket? | return base
  let locations := (packet.val.frames.flatMap (·.omitted.toList)).toArray
  if locations.isEmpty then return base
  let deadline := RequestDeadline.limit source.hookDeadline (← IO.monoMsNow) 1000
  let offers ← propose locations packet.val source owners delivered deadline
  if offers.isEmpty then return base
  let scan ← if paired then companions source packet.val offers delivered deadline else pure ({} : PairScan)
  fit source base packet.val owners delivered chars bytes (offers.qsort beforeOffer) locations.size scan

end SelectedLocationEvidence

structure ObservedDefinitionPart where
  file : Synapses.File
  name : String
  first : Nat
  last : Nat
  database : String
  part : DeliveryPart
  owner : String
  provenance : List SourceEvidence.Record

def nativeObservedPart (item : Synapses.Transport.Owner) (file : Synapses.File) (name : String)
    (first last : Nat) (extent : Synapses.Range) (delivered : List String) : Option ObservedDefinitionPart := do
  let doc ← item.document.toOption
  let raw ← doc.source
  guard (doc.native && doc.files.contains file && extent.valid && extent.subject ==
    .original (Synapses.ObservationContext.originalSubject doc.work raw))
  let text ← Synapses.Extraction.scalarSlice raw (extent.first-1) extent.last
  let fragment : DeliveryFragment := {first := extent.first-1,original := text}
  let owner := relationKey item.original.relation
  let context : ContextDelivery := {
    owner, outcome := relationKey item.original.outcome, sourceChars := raw.length,
    cues := [(fragment.first,extent.last)], fragments := [fragment], compactCaptions := true,
    leading := "\nWORK GRAPH " ++ owner ++ "\n  GROUNDED OUTCOME\n", trailing := "\n  TRACE\n"}
  guard (!context.keys.all delivered.contains)
  let part : DeliveryPart := {text := context.render,keys := context.keys,context := some context}
  return ⟨file,name,first,last,item.database,part,owner,item.provenance⟩

/-- Only a pinned native outcome can supply the returned text. The definition
    lookup supplies coordinates and has advisory authority. -/
def observedDefinitionParts (source : IndexedContext) (packet : DeliveryPacket)
    (originals : Array Synapses.Transport.Owner) (excluded delivered : List String) :
    IO (Array ObservedDefinitionPart) := do
  let mut parts := #[]
  let shown := packet.sharedRows
  for prepared in source.synaptic do
    let some operations := prepared.operations | continue
    let table := operations.index
    let database := prepared.source.head.identity
    let eligible := originals.filter fun item => item.database == database &&
      !excluded.contains (relationKey item.original.relation)
    let byOwner := Std.HashMap.ofList (eligible.toList.map fun o => (relationKey o.original.relation,o))
    let candidates ← Synapses.ObservedDefinitions.lookup table database shown (Std.HashSet.ofList byOwner.keys)
    for d in candidates do
      let some item := byOwner[d.owner]? | continue
      if let some p := nativeObservedPart item d.file d.name d.first d.last d.deliveryExtent.val delivered then
        parts := parts.push p
  return parts

/-- Extend the visible prefix of a witnessed definition using the same original.
The dependent result retains the old start and original bytes and fits a
single delivery fragment. -/
def DeliveryFragment.extendDefinition (fragment : DeliveryFragment) (raw : String)
    (extent : Synapses.Range) :
    Option {next : DeliveryFragment // next.first = fragment.first ∧
      next.original.startsWith fragment.original = true ∧ next.original.length ≤ 2048} := do
  let stop := fragment.first + fragment.original.length
  guard (fragment.first ≤ extent.first-1 && extent.first-1 < stop && stop < extent.last &&
    extent.last-fragment.first ≤ 2048)
  guard (fragment.decoded || fragment.path.isNone)
  let original ← Synapses.Extraction.scalarSlice raw fragment.first extent.last
  let next := {fragment with original}
  guard (!fragment.decoded || next.presentation.2)
  if valid : original.startsWith fragment.original = true ∧ original.length ≤ 2048 then
    some ⟨next, rfl, valid⟩
  else none

/-- Use published definitions only to close an interval already selected for
delivery. The original outcome, source provenance and receipt control stay
attached to the same packet part. -/
def closeVisibleDefinitions (source : IndexedContext) (base : Handoff)
    (originals : Array Synapses.Transport.Owner) (excluded : List Value)
    (delivered : List String) (chars bytes : Nat) : IO Handoff := do
  let some packet := base.packet | return base
  if base.blocksCurrent || base.controlDeltaChars != 0 then return base
  let reserve := ownerStatusReserve (base.sourceUses.map (·.owner)) base.ownerStatusFormat
  let ceiling := (chars-reserve.1-sourceStatusReserve,bytes-reserve.2-sourceStatusByteReserve)
  let mut spent := (base.text.length,base.text.utf8ByteSize)
  if spent.1 ≥ ceiling.1 || spent.2 ≥ ceiling.2 then return base
  let tables := Std.HashMap.ofArray (source.synaptic.filterMap fun database =>
    database.operations.map fun table => (database.source.head.identity,table.index))
  if tables.isEmpty then return base
  let owners := originals.foldl (fun (m : Std.HashMap String (List Synapses.Transport.Owner)) item =>
    let owner := relationKey item.original.relation
    if !tables.contains item.database || excluded.contains item.original.relation then m
    else m.insert owner (item :: m.getD owner [])) {}
  let budget ← IO.mkRef ({deadline := RequestDeadline.limit source.hookDeadline (← IO.monoMsNow) 1000} : Synapses.PublishedPeers.Budget)
  let mut cached : Std.HashMap (String × Synapses.File) (Std.HashMap String (Array Synapses.Range)) := {}
  let mut parts := #[]
  let mut count := 0
  for part in packet.parts do
    parts := parts.push part
    let some context := part.context | continue
    let some item := (owners.getD context.owner []).find? (fun item =>
      relationKey item.original.outcome == context.outcome && base.sourceUses.any (fun use =>
        use.owner == context.owner && resolveSourceReferences? base.sourceRecords use.references ==
          some (if item.provenance.isEmpty then [SourceEvidence.unverified] else item.provenance))) | continue
    let some table := tables[item.database]? | continue
    let .ok doc := item.document | continue
    let some raw := doc.source | continue
    unless doc.native && raw.length == context.sourceChars do continue
    let mut extents := #[]
    for file in doc.files do
      let byOwner ← match cached[(item.database,file)]? with
        | some found => pure found
        | none => do
          let rows ← Synapses.PublishedPeers.readRows (α := Synapses.ObservedDefinitions.Definition)
            table (Synapses.Index.contentKey file) budget
          pure (rows.foldl (fun grouped row =>
            if row.file != file || !row.extent.valid then grouped
            else grouped.insert row.owner ((grouped.getD row.owner #[]).push row.extent)) {})
      cached := cached.insert (item.database,file) byOwner
      extents := extents ++ byOwner.getD context.owner #[]
    if extents.isEmpty then continue
    let subject := Synapses.ObservationContext.originalSubject doc.work raw
    let ordered := (extents.filter (·.subject == .original subject)).qsort (fun a b => a.last < b.last)
    let covered := context.previous delivered
    let mut fragments := #[]
    let mut changed := false
    for fragment in context.fragments do
      fragments := fragments.push fragment
      let stop := fragment.first+fragment.original.length
      let some extended := ordered.findSome? (fun extent => do
        guard (!covered.any (fun prior => stop < prior.stop && prior.start < extent.last))
        guard (!context.fragments.any (fun other =>
          other.first < extent.last && stop < other.first+other.original.length))
        fragment.extendDefinition raw extent) | continue
      let next := extended.val
      let oldText := fragment.render context.compactCaptions
      let newText := next.render context.compactCaptions
      let cost := (spent.1-oldText.length+newText.length,spent.2-oldText.utf8ByteSize+newText.utf8ByteSize)
      if cost.1 > ceiling.1 || cost.2 > ceiling.2 then continue
      spent := cost
      fragments := fragments.set! (fragments.size-1) next
      changed := true
      count := count+1
    unless changed do continue
    let next := {context with fragments := fragments.toList}
    parts := parts.set! (parts.size-1) {part with text := next.render,keys := next.keys,context := some next}
  if count == 0 then return base
  let packet := {packet with parts := parts.toList}
  let text := packet.render
  let candidate := {base with text,packet := some packet}
  let some checked := candidate.reconcileDelivery delivered ceiling.1 ceiling.2 | return base
  let result := checked.handoff
  if result.text != text || result.blocksCurrent != base.blocksCurrent || result.completed != base.completed then return base
  Receipt.observe source.receipt "closed-visible-definitions" (toJson count)
  return result

/-- Compare the existing packet with one retaining every selected fragment and
filling corroborated gaps from the same checked original. No new owner, file
read, recommendation or completion authority is introduced. -/
def includeInteriorEvidence (base : Handoff) (originals : Array Synapses.Transport.Owner)
    (excluded : List Value) (delivered : List String) (chars bytes : Nat) : Handoff := Id.run do
  let some checked := base.advisoryPacket? | return base
  let packet := checked.val
  let wanted := Std.HashSet.ofList (packet.parts.filterMap fun p => do
    let c ← p.context
    guard (c.compactCaptions && c.fragments.length ≥ 2)
    pure c.owner)
  if wanted.isEmpty then return base
  let mut owners : Std.HashMap String (List Synapses.Transport.Owner) := {}
  for item in originals do
    let owner := relationKey item.original.relation
    if wanted.contains owner && !excluded.contains item.original.relation then
      owners := owners.insert owner (item :: owners.getD owner [])
  let mut offers := #[]
  let mut parts := #[]
  for part in packet.parts do
    let position := parts.size
    parts := parts.push part
    let some c := part.context | continue
    unless wanted.contains c.owner && c.compactCaptions do continue
    let runs := c.fragments.foldr FragmentRun.prepend []
    if runs.length < c.fragments.length then
      let joined := {c with joinAdjacent := true}
      parts := parts.set! position {part with context := some joined, text := joined.render}
    let some item := (owners.getD c.owner []).find? (fun i =>
      relationKey i.original.outcome == c.outcome && base.sourceUses.any (fun use =>
        use.owner == c.owner && resolveSourceReferences? base.sourceRecords use.references ==
          some (if i.provenance.isEmpty then [SourceEvidence.unverified] else i.provenance))) | continue
    let .ok doc := item.document | continue
    let some raw := doc.source | continue
    unless doc.native && raw.length == c.sourceChars do continue
    let idx := IndexedCharacters.make raw
    let covered := c.previous delivered
    let inString := Thunk.mk fun _ => (decodedToolText? raw).isSome
    for (l,r) in runs.zip (runs.drop 1) do
      unless l.limit < r.first do continue
      if c.fragments.any (fun f => f.first < r.first && l.limit < f.first+f.original.length) then continue
      if let some o := InteriorEvidence.between idx (l.decoded && inString.get) covered position l r then
        offers := offers.push o
  if offers.isEmpty then return base
  let visible := base.sourceUses.map (·.owner)
  let originalReserve := ownerStatusReserve visible base.ownerStatusFormat
  let tableReserve := ownerStatusReserve visible .table
  let format := if tableReserve.1 ≤ originalReserve.1 && tableReserve.2 ≤ originalReserve.2 then
      OwnerStatusFormat.table else base.ownerStatusFormat
  let reserve := ownerStatusReserve visible format
  let ceiling := (chars-reserve.1-sourceStatusReserve,bytes-reserve.2-sourceStatusByteReserve)
  let packed := ({packet with parts := parts.toList} : DeliveryPacket).render
  let picked := InteriorEvidence.select offers (ceiling.1-packed.length) (ceiling.2-packed.utf8ByteSize)
  if picked.isEmpty then return base
  let expanded := parts.mapIdx fun i part => Id.run do
    let some c := part.context | return part
    let fragments := InteriorEvidence.insertSelected picked i c.fragments
    let next := {c with fragments,joinAdjacent := c.joinAdjacent || fragments.length > c.fragments.length}
    return {part with context := some next,text := next.render,keys := next.keys}
  let next := {packet with parts := expanded.toList}
  let text := next.render
  let some bounded := ({base with text,packet := some next, ownerStatusFormat := format} : Handoff).reconcileDelivery delivered ceiling.1 ceiling.2 | return base
  if bounded.handoff.text != text then return base
  return bounded.handoff

def DeliveryPacket.printedCallSites (packet : DeliveryPacket) :
    Std.HashMap (String × Synapses.File × String) (Std.HashSet Nat) := Id.run do
  let present := packet.sharedRows
  let mut sites : Std.HashMap (String × Synapses.File × String) (Std.HashSet Nat) := {}
  for row in present do
    let databases := (row.origins.map (·.binding.database)).toList.eraseDups
    for name in ObservedCalls.callNames row.code do
      for db in databases do
        let key := (db,row.key.file,name)
        sites := sites.insert key ((sites.getD key {}).insert row.key.line)
  return sites

def attachDefinitionParts (base : Handoff) (parts : Array ObservedDefinitionPart)
    (delivered : List String) (chars bytes : Nat) (format : OwnerStatusFormat := .full) : Option Handoff := do
  let packet ← base.packet
  guard (base.completed == 0 && !base.blocksCurrent && base.controlDeltaChars == 0)
  let mut kept := #[]
  let sites := packet.printedCallSites
  for p in parts do
    if (sites.getD (p.database,p.file,p.name) {}).toArray.any (fun n => n < p.first || p.last < n) then kept := kept.push p
  guard (!kept.isEmpty)
  let packet := {packet with parts := packet.parts ++ kept.toList.map (·.part)}
  let text := packet.render
  let reserve := ownerStatusReserve (base.sourceUses.map (·.owner) ++ kept.toList.map (·.owner)) format
  guard (text.length+reserve.1 ≤ chars && text.utf8ByteSize+reserve.2 ≤ bytes)
  let mut records := base.sourceRecords
  let mut uses := base.sourceUses
  for p in kept do
    let provenance := if p.provenance.isEmpty then [SourceEvidence.unverified] else p.provenance
    records := (records ++ provenance).eraseDups
    let refs := sourceReferences records provenance
    if !uses.any (fun u => u.owner == p.owner && u.references == refs) then
      uses := uses ++ [{owner := p.owner,references := refs,completed := false}]
  let next := {base with packet := some packet,text,sourceRecords := records,sourceUses := uses}
  return (← next.reconcileDelivery delivered chars bytes).handoff

/-- Complete a definition already visible in the packet from one admitted
    original read. Charge the packet for the missing canonical rows. -/
def fitPrintedDefinitionRows (source : IndexedContext) (base : Handoff)
    (owners : Synapses.ObservedBlocks.Owners) (offers : Array ObservedDefinitionPart)
    (delivered : List String) (chars bytes : Nat) : IO Handoff := do
  let some packet := base.packet | return base
  let shown := packet.sharedRows
  let shownKeys := Std.HashSet.ofArray (shown.map (·.key))
  let eligible := offers.filter fun d =>
    d.last+1-d.first ≤ 128 &&
    shown.any (fun row => row.key.file == d.file && d.first ≤ row.key.line && row.key.line ≤ d.last &&
      row.origins.any (fun origin => origin.binding.database == d.database)) &&
    (List.range (d.last+1-d.first)).any (fun index => !shownKeys.contains ⟨d.file,d.first+index⟩)
  if eligible.isEmpty then return base
  let started ← IO.monoMsNow
  let deadline := min (started+250) (source.hookDeadline.getD (started+750)-500)
  let mut result := base
  let mut fitted := 0
  let mut checked := 0
  for d in eligible.toList.take 8 do
    if (← IO.monoMsNow) ≥ deadline then break
    let some database := source.synaptic.find? (·.source.head.identity == d.database) | continue
    let some cache := database.canonical | continue
    let span : Synapses.Range := ⟨.file d.file,d.first,d.last⟩
    let some block ← cache.resolve? span | continue
    let exactOwners := owners.filter fun key _ => key == (d.database,d.owner)
    let some witnessed := SelectedLocationEvidence.witnessedLocation? exactOwners d.database span block | continue
    checked := checked+1
    let some prior := result.packet | break
    let keys := Std.HashSet.ofArray (prior.sharedRows.map (·.key))
    let missing := witnessed.filter (!keys.contains ·.key)
    let compact := OriginalReadContinuation.compactPacket prior
    let base := {result with packet := some compact,text := compact.render}
    if let some next := addObservedBlockPart base compact exactOwners #[missing] delivered
        (chars-sourceStatusReserve) (bytes-sourceStatusByteReserve) base.ownerStatusFormat then
      result := next
      fitted := fitted+1
  Receipt.observe source.receipt "printed-definition-rows" (Json.mkObj [
    ("eligible",toJson eligible.size),("checked",toJson checked),("fitted",toJson fitted)])
  return result

inductive NativeCallOrigin where
  | sibling | receiver | inquiry
  deriving BEq

structure NativeCallExcerpt where
  name : String
  file : Synapses.File
  line : Nat
  owner : String
  extent : Synapses.Range
  origin : NativeCallOrigin

def withInquiryCalls (source : IndexedContext) (base : Handoff) (originals : Array Synapses.Transport.Owner)
    (question : String) (excluded delivered : List String) (chars bytes : Nat) : IO Handoff := do
  let some packet := base.packet | return base
  if base.completed != 0 || base.blocksCurrent || base.controlDeltaChars != 0 ||
      !packet.parts.any (·.shared.isSome) then return base
  let query := Synapses.InquiryCalls.phrases question
  let owners := base.sourceUses.map (·.owner)
  let mut format := OwnerStatusFormat.brief
  let mut reserve := ownerStatusReserve owners format
  let text := packet.render
  let mut usedChars := text.length + reserve.1 + sourceStatusReserve
  let mut usedBytes := text.utf8ByteSize + reserve.2 + sourceStatusByteReserve
  let mut extra : Array DeliveryPart := #[]
  let mut labels := #[]
  let mut effects := #[]
  let mut receiverRows := #[]
  let shared := packet.sharedRows.flatMap (·.origins) |>.map (·.binding)
  let fragments := packet.observedFragments
  for prepared in source.synaptic do
    let some operations := prepared.operations | continue
    let table := operations.index
    let database := prepared.source.head.identity
    let eligible := originals.filter fun item =>
      let owner := relationKey item.original.relation
      item.database == database && owners.contains owner && !excluded.contains owner &&
        base.sourceUses.any (fun u => u.owner == owner &&
          resolveSourceReferences? base.sourceRecords u.references == some
            (if item.provenance.isEmpty then [SourceEvidence.unverified] else item.provenance))
    let byOwner := Std.HashMap.ofList (eligible.toList.map fun o => (relationKey o.original.relation,o))
    let allowed := Std.HashSet.ofList byOwner.keys
    let hits ← Synapses.InquiryCallIndex.lookup table allowed query
    let frequencies := hits.foldl (fun (m : Std.HashMap String (Std.HashSet (Synapses.File × Nat))) h =>
      m.insert h.name ((m.getD h.name {}).insert (h.file,h.line))) {}
    let ordered := hits.qsort fun a b =>
      let n := (frequencies.getD a.name {}).size
      let m := (frequencies.getD b.name {}).size
      if n == m then Synapses.InquiryCalls.before a b else n < m
    let siblings ← Synapses.InquiryCallIndex.siblingEffects table database allowed packet.sharedRows
    let mut uses := #[]
    if let some index := prepared.receivers then
      let visible := (shared.filter (·.database == database)).map (fun b => (b.owner,b.first,b.limit)) ++
        fragments.map (fun f => (f.owner,f.first,f.limit))
      let links ← Synapses.ReceiverPostings.lookup index allowed visible
      let mut printed : Std.HashSet Synapses.CanonicalSource.Key := {}
      for row in packet.sharedRows do
        if row.origins.any (fun o => o.binding.database == database && allowed.contains o.binding.owner) then
          printed := printed.insert row.key
      for link in links do
        if visible.any (fun (owner,first,limit) =>
            owner == link.owner && first ≤ link.extent.first-1 && link.extent.last ≤ limit) then
          printed := printed.insert ⟨link.file,link.line⟩
      let mut anchors : Std.HashMap String Synapses.Original := {}
      for link in links do
        if printed.contains ⟨link.file,link.line⟩ then continue
        let some item := byOwner[link.anchorOwner]? | continue
        if !anchors.contains link.anchorOwner then
          let .ok doc := item.document | continue
          let some raw := doc.source | continue
          unless doc.native do continue
          anchors := anchors.insert link.anchorOwner (Synapses.ObservationContext.originalSubject doc.work raw)
        unless anchors[link.anchorOwner]?.any (fun id => link.anchor.subject == .original id) do continue
        uses := uses.push (⟨"receiver-use",link.file,link.line,link.owner,link.extent,.receiver⟩ : NativeCallExcerpt)
    let grouped := !siblings.isEmpty || !uses.isEmpty
    if grouped && format != .table then
      format := .table
      let compact := ownerStatusReserve owners format
      usedChars := usedChars - reserve.1 + compact.1
      usedBytes := usedBytes - reserve.2 + compact.2
      reserve := compact
    let proposals : Array NativeCallExcerpt := (siblings.map fun b =>
      ⟨b.guardOperator,b.file,b.first,b.owner,b.extent,.sibling⟩) ++ uses ++ ordered.map fun h =>
      ⟨h.name,h.file,h.line,h.owner,h.extent,.inquiry⟩
    let mut addedByOwner : Std.HashMap String Nat := {}
    let mut images : Std.HashMap String (Synapses.Extraction.Document × Synapses.Original × Array Char) := {}
    let mut taken : Std.HashSet (String × Nat × Nat) := {}
    let mut deliveredReceiverRows : Std.HashSet Synapses.CanonicalSource.Key := {}
    for h in proposals do
      let key : Synapses.CanonicalSource.Key := ⟨h.file,h.line⟩
      if h.origin == .receiver && deliveredReceiverRows.contains key then continue
      let first := h.extent.first - 1
      let limit := h.extent.last
      if taken.contains (h.owner,first,limit) ||
          shared.any (fun r => r.database == database && r.owner == h.owner && r.first ≤ first && limit ≤ r.limit) ||
          fragments.any (fun r => r.owner == h.owner && r.first ≤ first && limit ≤ r.limit) then continue
      let some item := byOwner[h.owner]? | continue
      if !images.contains h.owner then
        let .ok doc := item.document | continue
        let some raw := doc.source | continue
        unless doc.native do continue
        images := images.insert h.owner (doc,Synapses.ObservationContext.originalSubject doc.work raw,raw.toList.toArray)
      let some (doc,id,raw) := images[h.owner]? | continue
      unless doc.files.contains h.file && h.extent.subject == .original id && first < limit && limit ≤ raw.size do continue
      let fragment : DeliveryFragment := {first,original := String.ofList (raw.extract first limit).toList}
      let context : ContextDelivery := {
        owner := h.owner, outcome := relationKey item.original.outcome, sourceChars := raw.size,
        cues := [(first,limit)], fragments := [fragment], compactCaptions := true,
        leading := "\nWORK GRAPH " ++ h.owner ++ "\n  GROUNDED OUTCOME\n", trailing := "\n  TRACE\n"}
      if context.keys.all delivered.contains then continue
      let index := addedByOwner[h.owner]?
      let oldPart := index.bind fun i => extra[i]?
      let joined := match oldPart.bind (·.context) with
        | none => context
        | some prior => {prior with cues := prior.cues ++ context.cues,
                                    fragments := prior.fragments ++ context.fragments}
      let part : DeliveryPart := {text := joined.render,keys := joined.keys,context := some joined}
      let nextChars := usedChars + part.text.length + 1 - (oldPart.map (fun p => p.text.length+1)).getD 0
      let nextBytes := usedBytes + part.text.utf8ByteSize + 1 - (oldPart.map (fun p => p.text.utf8ByteSize+1)).getD 0
      if nextChars > chars || nextBytes > bytes then continue
      usedChars := nextChars
      usedBytes := nextBytes
      if let some i := index then
        extra := extra.set! i part
      else
        if grouped then addedByOwner := addedByOwner.insert h.owner extra.size
        extra := extra.push part
      if h.origin == .sibling then effects := effects.push (h.owner,h.file.relative,h.line,first,limit)
      if h.origin == .receiver then
        deliveredReceiverRows := deliveredReceiverRows.insert key
        receiverRows := receiverRows.push (h.owner,h.file.relative,h.line,first,limit)
      labels := labels.push (h.name,h.file.relative,h.line)
      taken := taken.insert (h.owner,first,limit)
  if extra.isEmpty then return base
  let packet := {packet with parts := packet.parts ++ extra.toList}
  let next := {base with packet := some packet,text := packet.render,ownerStatusFormat := format}
  let result := ((next.reconcileDelivery delivered chars bytes).map (·.handoff)).filter fun h =>
    h.text.length + reserve.1 + sourceStatusReserve ≤ chars &&
      h.text.utf8ByteSize + reserve.2 + sourceStatusByteReserve ≤ bytes
  Receipt.observe source.receipt "inquiry-calls" (Json.mkObj [
    ("added",toJson labels),("siblingEffects",toJson effects),("receiverUses",toJson receiverRows),("included",toJson result.isSome)])
  return result.getD base

def withObservedBlocks (source : IndexedContext) (selection : Config.Selection) (handoff : Handoff)
    (originals : Array Synapses.Transport.Owner) (answers : List String) (excluded : List Value)
    (entryWorks : List Value) (question : String) (delivered : List String)
    (capture : Option (IO.Ref Synapses.ObservedBlocks.AnswerPostings) := none) : IO Handoff := do
  let some packet := handoff.packet | return handoff
  if handoff.blocksCurrent || handoff.completed != 0 || handoff.controlDeltaChars != 0 then return handoff
  let owners := Synapses.ObservedBlocks.admittedOwners originals excluded
  let fragments := packet.observedFragments
  let offers ← Synapses.ObservedBlocks.gather source.synaptic owners answers fragments packet.sharedRows question
    (RequestDeadline.limit source.hookDeadline (← IO.monoMsNow) 1500) capture.isSome
  if let some ref := capture then ref.set offers.postings
  let fit := fun groups => addObservedBlockPart handoff packet owners groups delivered selection.handoffChars
    (selection.handoffBytes.getD (selection.handoffChars*4))
  let both := offers.literals ++ offers.citations
  let proposed := fit both <|> (if !offers.literals.isEmpty && !offers.citations.isEmpty then
    fit offers.literals <|> fit offers.citations else none)
  Receipt.observe source.receipt "observed-source-blocks" (Json.mkObj [
    ("visibleRows",toJson offers.visible),("linkedAnswers",toJson offers.linkedAnswers),
    ("incompleteAnswers",toJson offers.incompleteAnswers),("literalOffers",toJson offers.literals.size),
    ("citationOffers",toJson offers.citations.size),("added",toJson proposed.isSome)])
  let base := proposed.getD handoff
  let some packet := base.packet | return base
  let prior ← try
    let links ← Synapses.ObservedBlocks.namedRows source.synaptic originals excluded
      (Std.HashSet.ofList (entryWorks.map relationKey)) (RequestDeadline.limit source.hookDeadline (← IO.monoMsNow) 1500)
    let shown := packet.sharedRows
    let groups := Synapses.ObservedBlocks.selectedFileAdditions shown links.rows delivered
    let chars := selection.handoffChars
    let bytes := selection.handoffBytes.getD (chars*4)
    let priorOwners := base.sourceUses.map (·.owner)
    let mut ownersUsed := priorOwners
    let frame := Synapses.CanonicalSource.Packet.wrapper ++ Synapses.CanonicalSource.Packet.footer
    let mut spent := (base.text.length+frame.length+1,base.text.utf8ByteSize+frame.utf8ByteSize+1)
    let mut accepted := #[]
    let charge := fun spent ownersSoFar rows => Id.run do
      let part : Synapses.CanonicalSource.Delivery.Part := {rows}
      let text := part.render
      let nextOwners := (part.owners ++ ownersSoFar).eraseDups
      let reserve := ownerStatusReserve nextOwners
      let next := ((spent : Nat × Nat).1 + (text.length-frame.length),spent.2 + (text.utf8ByteSize-frame.utf8ByteSize))
      if next.1 + reserve.1 ≤ chars && next.2 + reserve.2 ≤ bytes then
        return some (next,nextOwners,rows)
      return none
    for rows in groups do
      let choice := charge spent ownersUsed rows <|> (do
        let primary := rows.filter fun row => links.entryRows.contains row.key
        guard (!primary.isEmpty && primary.size < rows.size)
        charge spent ownersUsed primary)
      if let some (next,nextOwners,chosenRows) := choice then
        spent := next
        ownersUsed := nextOwners
        accepted := accepted.push chosenRows
    let supplement := addObservedBlockPart base packet owners accepted delivered chars bytes
    Receipt.observe source.receipt "observed-name-links" (Json.mkObj [
      ("complete",toJson links.complete),("entries",toJson links.entries),("rows",toJson links.rows.size),
      ("eligibleFileRows",toJson (groups.map (·.size))),("entryRows",toJson links.entryRows.size),
      ("acceptedFileRows",toJson (accepted.map (·.size))),
      ("added",toJson supplement.isSome)])
    pure (supplement.getD base)
  catch error =>
    Receipt.observe source.receipt "observed-name-links" (Json.mkObj [("error",toJson error.toString)])
    pure base
  let some packet := prior.packet | return prior
  try
    let visible := Std.HashSet.ofList (packet.parts.flatMap DeliveryPart.owners)
    let shared := packet.sharedRows
    let uses ← Synapses.ObservedBlocks.producerBlocks source.synaptic originals owners
      fragments shared visible delivered question (RequestDeadline.limit source.hookDeadline (← IO.monoMsNow) 1500)
    let reserve := ownerStatusReserve (prior.sourceUses.map (·.owner))
    let chars := selection.handoffChars
    let bytes := selection.handoffBytes.getD (chars*4)
    let additions := if uses.complete then
      Synapses.ObservedBlocks.fitProducerBlocks uses.blocks
        (chars-prior.text.length-reserve.1-1) (bytes-prior.text.utf8ByteSize-reserve.2-1)
      else #[]
    let result := addObservedBlockPart prior packet owners additions delivered chars bytes
    Receipt.observe source.receipt "observed-producer-use" (Json.mkObj [
      ("complete",toJson uses.complete),("queries",toJson uses.queries),("facts",toJson uses.facts),
      ("blocks",toJson uses.blocks.size),("accepted",toJson additions.size),
      ("rows",toJson (additions.map Array.size).sum),("added",toJson result.isSome)])
    return result.getD prior
  catch error =>
    Receipt.observe source.receipt "observed-producer-use" (Json.mkObj [("error",toJson error.toString)])
    return prior

/-- Plan direct evidence from an admitted original read or a historical
citation before spending the packet allowance on graph neighbors. -/
@[noinline] def directWorkPacket (source : IndexedContext) (owners : Synapses.ObservedBlocks.Owners)
    (rows : Std.HashMap String (Array Synapses.CanonicalSource.StoredRow))
    (answers delivered : List String) (query : String) (requireQueryPosting : Bool)
    (render : Nat → Option Nat → Option Handoff) (chars bytes : Nat)
    (checkRenderedControl : Bool) (probeControl : Nat → Option Nat → Option Handoff)
    (recent : Std.HashMap (String × String) (Array Synapses.ObservedLineIndex.OptionBlock) := {}) :
    IO (Option Handoff) := do
  let requested := Synapses.ObservedBlocks.requestedFiles owners query
  if requested.isEmpty then return none
  if requireQueryPosting && (QueryLiterals.query query).isEmpty &&
      (Synapses.CanonicalSource.Names.claimTerms query).all (·.2.isEmpty) then
    Receipt.observe source.receipt "direct-resource-scope" (Json.mkObj [
      ("requestedFiles",toJson requested.size),("reason",toJson "no explicit query term")])
    return none
  try
    let original ← try
      let options ← SelectedLocationEvidence.publishedOptions source owners requested rows query
        (RequestDeadline.limit source.hookDeadline (← IO.monoMsNow) 1000) recent
      let calls ← SelectedLocationEvidence.publishedCalls source owners requested rows query
      Receipt.observe source.receipt "original-query-postings" (Json.mkObj [
        ("options",toJson options.size),("calls",toJson calls.size)])
      IO.ofExcept (Synapses.CanonicalSource.Delivery.merge (options ++ calls))
    catch error =>
      Receipt.observe source.receipt "original-option-error" (toJson error.toString)
      pure #[]
    let acknowledged := Std.HashSet.ofList delivered
    let original := original.filter fun row =>
      !acknowledged.contains (Synapses.CanonicalSource.Delivery.rowKey row.key)
    -- A possible completion can be absent from the fitted packet. Only
    -- consider a replacement if this query identifies new original rows,
    -- and preserve the default packet if it actually carries control.
    if checkRenderedControl && original.isEmpty then return none
    let start ← IO.monoMsNow
    let baseline := if checkRenderedControl then probeControl chars (some bytes) else none
    let afterControl ← IO.monoMsNow
    if let some handoff := baseline.filter Handoff.carriesControl then return some handoff
    let support ← try
      Synapses.ObservedBlocks.directSupport source.synaptic owners requested answers delivered
        (RequestDeadline.limit source.hookDeadline (← IO.monoMsNow) 1500)
    catch error =>
      if original.isEmpty then throw error
      Receipt.observe source.receipt "direct-support-error" (toJson error.toString)
      pure none
    let afterSupport ← IO.monoMsNow
    let direct : Synapses.ObservedBlocks.DirectEvidence := support.getD ⟨#[], {}⟩
    if direct.rows.isEmpty && original.isEmpty then return none
    let extra ← if direct.rows.isEmpty then pure {} else do
      try
        Synapses.ObservedBlocks.termEvidence source.synaptic owners requested direct query delivered
          (RequestDeadline.limit source.hookDeadline (← IO.monoMsNow) 1500)
      catch error =>
        Receipt.observe source.receipt "source-term-error" (Json.mkObj [("error",toJson error.toString)])
        pure {complete := false}
    let afterTerms ← IO.monoMsNow
    if requireQueryPosting && original.isEmpty && (!extra.complete || extra.activatedFiles == 0) then
      Receipt.observe source.receipt "direct-resource-scope" (Json.mkObj [
        ("requestedFiles",toJson requested.size),("complete",toJson extra.complete),
        ("activatedFiles",toJson extra.activatedFiles),("reason",toJson "no confirmed query posting")])
      return none
    -- An explicit query posting can identify the complete original before
    -- any historical answer exists. Reserve its bytes with other direct evidence.
    let budgetFor := fun rows => do
      if (rows : Array Synapses.CanonicalSource.StoredRow).isEmpty then none else do
        let basis : Synapses.CanonicalSource.Delivery.Part := {rows}
        let cost := basis.render
        let reserve := ownerStatusReserve basis.owners
        guard (cost.length+reserve.1+1 < chars && cost.utf8ByteSize+reserve.2+1 < bytes)
        return (chars-cost.length-reserve.1-1,bytes-cost.utf8ByteSize-reserve.2-1)
    let reserved := (budgetFor (direct.rows ++ original)).map fun budget => (budget,true)
    let some ((baseChars,baseBytes),includeOriginal) := reserved <|>
      (budgetFor direct.rows).map (fun budget => (budget,false)) | return none
    let beforeRender ← IO.monoMsNow
    let some base := render baseChars (some baseBytes) |
      let first := (originalAdvisoryDelivery owners original delivered chars bytes).map (·.val.handoff)
      Receipt.observe source.receipt "direct-work-evidence" (Json.mkObj [
        ("graphPacket",toJson false),("publishedOptionRows",toJson original.size),
        ("publishedOptionIncluded",toJson first.isSome),("included",toJson first.isSome)])
      return first
    let afterRender ← IO.monoMsNow
    if base.completed != 0 || base.blocksCurrent || base.controlDeltaChars != 0 then return none
    let some packet := base.packet | return none
    let fragments := packet.observedFragments
    let shared := packet.sharedRows
    let mut shown : Std.HashSet Synapses.CanonicalSource.Key := {}
    for db in source.synaptic do
      if let some cache := db.canonical then
        let found ← Synapses.ObservedBlocks.shownRowsAt cache db.source.head.identity owners fragments shared
        shown := found.fold (fun set key => set.insert key) shown
    let prior := direct.rows.filter fun r => !shown.contains r.key
    let additions := extra.rows.filter fun r => !shown.contains r.key
    -- Registry-backed views can identify shown direct rows. The published
    -- options bypass that registry, so check their actual packet rows too.
    let shownOriginals := Std.HashSet.ofArray (shared.map (·.key))
    let original := if includeOriginal then
      original.filter fun row => !shown.contains row.key && !shownOriginals.contains row.key
      else #[]
    let fit := fun (rows : Array Synapses.CanonicalSource.StoredRow) => if rows.isEmpty then some base else
      addObservedBlockPart base packet owners #[rows] delivered chars bytes
    let offer := fun includeOriginal includeTerms => do
      let rows := prior ++ (if includeOriginal then original else #[]) ++
        (if includeTerms then additions else #[])
      let next ← fit rows
      return (next,rows,includeOriginal,includeTerms)
    let hasTerms := extra.complete && !additions.isEmpty
    let joined := (if original.isEmpty then none else
      (if hasTerms then offer true true else none) <|> offer true false) <|>
      (if hasTerms then offer false true else none) <|> offer false false
    let rows := (joined.map (·.2.1)).getD #[]
    let part : Synapses.CanonicalSource.Delivery.Part := {rows}
    let afterFit ← IO.monoMsNow
    Receipt.observe source.receipt "direct-work-evidence" (Json.mkObj [
      ("graphPacket",toJson true),
      ("timing",Json.mkObj [("controlProbeMs",toJson (afterControl-start)),
        ("supportMs",toJson (afterSupport-afterControl)),("termsMs",toJson (afterTerms-afterSupport)),
        ("reserveMs",toJson (beforeRender-afterTerms)),("renderMs",toJson (afterRender-beforeRender)),
        ("fitAndReconcileMs",toJson (afterFit-afterRender))]),
      ("requestedFiles",toJson requested.size),("rows",toJson rows.size),
      ("directRows",toJson direct.rows.size),("termRows",toJson extra.rows.size),
      ("optionRows",toJson extra.optionRows),("symbolRows",toJson extra.symbolRows),
      ("queries",toJson extra.queries),("activatedFiles",toJson extra.activatedFiles),
      ("oversized",toJson extra.oversized),("termsComplete",toJson extra.complete),
      ("directAlreadyInGraph",toJson (direct.rows.size-prior.size)),("termsAlreadyInGraph",toJson (extra.rows.size-additions.size)),
      ("publishedOptionRows",toJson original.size),
      ("publishedOptionIncluded",toJson (joined.any (·.2.2.1))),
      ("termSupplementIncluded",toJson (joined.any (·.2.2.2))),
      ("chars",toJson part.render.length),("fitted",toJson true),
      ("included",toJson joined.isSome)])
    pure (joined.map (·.1) <|> baseline)
  catch error =>
    Receipt.observe source.receipt "direct-work-evidence" (Json.mkObj [("error",toJson error.toString)])
    pure none

end Eggshell.Plugin

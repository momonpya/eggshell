module

public import Eggshell.Retrieval.Handoff.EvidenceGaps

@[expose] public section

namespace Eggshell.Plugin
open Lean

/-- Multi-pass discovery over a pinned indexed source. Newly exposed Work
gets its own complete postings; neither unselected bodies nor an archive-sized
Corpus is reconstructed. Counts and document frequencies remain global. -/
def indexedDiscoveryUsing (source : IndexedContext) (selection : Config.Selection) (current : String)
    (delivered : List String) (enforce : Bool) (evidence : Option String)
    (enableLocalUnion : Bool) (savedRanks : Matcher.RankMemo.Saved := [])
    (staged : List Value := []) (stagedVisible : Bool := true)
    (savedSaturation : SaturationMemo.Saved := [])
    (rankReader : Option Matcher.RankMemo.Reader := none) (refreshSources : Bool := false)
    (reuseSemantic : SemanticReuse := fun _ => pure none) (meaningQuery : Option String := none)
    (recommendLexical : Bool := false) :
    IO (Option Handoff) := do
  let counters ← DiscoveryCounters.create source.receipt
  let _ := savedRanks
  let _ := rankReader
  let some classOwners := source.identityOwners |
    throw (IO.userError "discovery requires an original Work-class reader")
  let countedOwner := fun id => DiscoveryCounters.timed counters "owner" (source.readOwner id)
  let countedOrdinal := fun id => DiscoveryCounters.timed counters "ordinal" (source.ordinal id)
  let tracePath ← IO.getEnv "EGGSHELL_HANDOFF_TRACE"
  let traceStart ← IO.monoMsNow
  let trace := fun (label : String) => do
    if let some path := tracePath then
      IO.FS.withFile path .append fun handle => do
        handle.putStrLn s!"{(← IO.monoMsNow) - traceStart}ms {label}"
  trace "start"
  let outcomeCount := source.outcomeCount
  let newStaged ← staged.filterM fun value => do
    pure (!(← source.live value))
  let stagedGraph := WorkGraph.fromValues newStaged
  let all := source.all ++ stagedGraph.all
  let stagedCandidates := stagedGraph.outcomes.filterMap
    (Matcher.Corpus.compileCandidate LogicalText.logicalNormalizer)
  let persistent := source.persistent
  let population := source.population
  let semanticPopulation := source.semanticPopulation
  unless population ≤ outcomeCount && (outcomeCount == 0 || semanticPopulation > 0) do
    throw (IO.userError "published discovery population is incomplete")
  let currentValue := Value.text current
  let mut semanticBound := semanticPopulation
  for value in hashDistinct ((currentValue :: staged).flatMap Value.semanticNodes) do
    let present ← source.semanticPresent value
    unless present do semanticBound := semanticBound + 1
  let native := enforce || evidence.isSome
  let referenceQuery := surroundingEvidenceQuery current meaningQuery
  let reuseSemantic := fenceAdvisoryReuse source.advisoryFrontiers referenceQuery delivered reuseSemantic
  let neighborhoodQuery := sourcePositionQuery current meaningQuery native
  let (semanticObservation, hasPositions) ← if selection.recommend && evidence.isNone then
      match selection.semanticMatcher with
      | some command =>
          let some observed ← source.semantic all command referenceQuery stagedCandidates |
            return some pendingSearch
          let hasPositions ← observed.hasSourcePositions
          source.onSemanticReady
          if !hasPositions then
            if source.synaptic.all (·.shared.isNone) then
              let owners ← observed.forOwners (fun _ => true)
              if let some reused ← reuseSemantic owners then return reused
          pure (observed, hasPositions)
      | none =>
          -- A proposed native probe alone is not a new advisory question.
          -- Exact operation matching below still runs without a question.
          let owners ← if !recommendLexical || (native && meaningQuery.isNone) then pure {}
            else source.lexical referenceQuery stagedCandidates
          pure (⟨owners, none⟩, owners.hasSourcePositions)
    else pure (⟨{}, none⟩, false)
  let semanticOwners := semanticObservation.nominations
  let recommendation := selection.recommend && evidence.isNone && (selection.semanticMatcher.isSome ||
    !semanticOwners.durable.isEmpty || !semanticOwners.staged.isEmpty)
  let semanticIds := semanticOwners.durable
  trace "semantic nominations"
  let matchedNominations := discoveryNominations native semanticOwners
  let matchingIds := matchedNominations.durable
  let admissionAudit ← source.receipt.mapM fun _ => IO.mkRef ([] : List SelectionAudit.Admission)
  let traceAudit ← source.receipt.mapM fun _ => IO.mkRef ({} : DiscoveryAudit.Trail)
  let sourceOutcomes := fun state : IndexedOwners =>
    state.rows.map (·.candidate.edge) ++ stagedGraph.outcomes
  let sourceAll := fun state : IndexedOwners => state.topology.getD all
  let sourceWorkRoots := fun state : IndexedOwners =>
    state.workRoots ++ stagedGraph.outcomes.map (·.work)
  let corpusSubworks := fun state : IndexedOwners => sourceSubworks (sourceAll state) ++ state.subworks
  let prepare := fun (state : IndexedOwners) (runLocal : List UnionEdge) (runAll : List AllEdge) => do
    match source.prepareTopology with
    | none => pure state
    | some read =>
        let requested := topologyDemand
          (currentValue :: sourceWorkRoots state ++
            runLocal.flatMap (fun edge => [edge.left, edge.right]))
          (stagedGraph.all ++ runAll)
        let topology ← read (persistent ++ runLocal) requested.works
        pure {state with topology := some (topology ++ stagedGraph.all)}
  let depth := fun (state : IndexedOwners) (projected : WorkGraph) =>
    some (projected.all.length - (sourceAll state).length +
      (source.allCount.map (· + stagedGraph.all.length)).getD (sourceAll state).length +
      outcomeCount + stagedGraph.outcomes.length +
      projectedOutcomeCount (sourceOutcomes state) projected.outcomes + 1)
  let evaluate := fun (state : IndexedOwners) (view : RunView) (tasks : List Value) => do
    let mut state := state
    let mut hits : List Matcher.Match := []
    let children ← IO.mkRef ({} : Std.HashMap Value Persistence.Store.ChildObservation)
    let originalMembership ← source.childMembership.mapM (fun prepare =>
      prepare view (some fun observed => children.modify (·.insert observed.requested observed)))
    let some classes := WorkClassLookup.prepare? persistent view.localUnions |
      throw (IO.userError "current generated Work class is invalid")
    for task in tasks do
      let .atom bytes := task | continue
      -- Relatedness enters only this advisory constructor. It does not need
      -- a Work alignment, a coverage score, or a proposed equality.
      let mut taskHits : List Matcher.Match := []
      if task == currentValue && evidence.isNone then
        let nominated ← matchingIds.mapM fun id => do pure (← countedOrdinal id, id)
        for (_, id) in nominated.mergeSort (fun left right => left.1 ≤ right.1) do
          state ← IndexedOwners.load countedOrdinal countedOwner state id
          taskHits := taskHits ++ [Matcher.Match.nominated task (← countedOwner id)]
        for candidate in stagedCandidates do
          if matchedNominations.staged.contains candidate.edge.relation then
            taskHits := taskHits ++ [Matcher.Match.nominated task candidate.edge]
      if evidence.isNone then
        -- This query has no recommendation K. Every original owner in the
        -- generated class remains eligible for source/child verification.
        for original in ← DiscoveryCounters.timed counters "work-class-owners"
            (classOwners view.localUnions classes bytes) do
          match compiled : Matcher.Corpus.compileWorkCandidate LogicalText.logicalNormalizer original.edge with
          | none => throw (IO.userError "class owner has no textual Work")
          | some candidate =>
              have ownerSame := Matcher.Corpus.compileWorkCandidate_owner compiled
              state := state.retain original.ordinal candidate (by rw [ownerSame]; exact compiled)
          let savedChild ← match originalMembership with
            | some lookup => lookup original.edge.work
            | none => pure false
          let child := savedChild || (corpusSubworks state).any
            (view.quotient.toEquality.same original.edge.work)
          if child && !state.subworks.contains original.edge.work then
            state := {state with subworks := original.edge.work :: state.subworks}
          let identified := Matcher.Match.identified (.atom bytes) original.edge
            (persistent ++ view.localUnions) original.generated child
          taskHits := taskHits ++ [identified]
        -- Pending observations are actual source rows in this chat. They
        -- use the same generated class and the actual staged All relation.
        for candidate in stagedCandidates do
          if same : classes.checked.quotient.toEquality.same task candidate.edge.work = true then
            let savedChild ← match originalMembership with
              | some lookup => lookup candidate.edge.work
              | none => pure false
            let child := savedChild || (corpusSubworks state).any
              (view.quotient.toEquality.same candidate.edge.work)
            if child && !state.subworks.contains candidate.edge.work then
              state := {state with subworks := candidate.edge.work :: state.subworks}
            taskHits := taskHits ++ [Matcher.Match.identified task candidate.edge
              (persistent ++ view.localUnions) (classes.checked.generated _ _ same) child]
      taskHits := if enableLocalUnion then taskHits else
        taskHits.map fun matched => {matched with retrieved := true}
      if let some audit := admissionAudit then
        let corpus : Matcher.Corpus := {
          candidates := state.candidates, population,
          frequency := fun _ => 0,
          subworks := corpusSubworks state, parents := sourceAll state}
        let observed ← children.get
        let schedule := ((← traceAudit.mapM (·.get)).getD {}).current
        for matched in taskHits do
          audit.modify ({(SelectionAudit.Admission.observe view currentValue corpus observed matched)
            with schedule} :: ·)
      hits := hits ++ taskHits
    pure (state, hits)
  let result ← Matcher.discoverUsingM? ({} : IndexedOwners) all
    sourceOutcomes (fun state =>
      (sourceAll state).map (·.relation) ++ sourceWorkRoots state ++ staged) depth evaluate
    currentValue persistent current
    ((semanticBound + 1) * (outcomeCount + stagedGraph.outcomes.length + 1) + 1) enableLocalUnion
    (SaturationMemo.viewProvider savedSaturation)
    (fun _ _ => pure ())
    (fun _ _ _ => pure ())
    sourceAll prepare (fun event => do
      if let some audit := traceAudit then
        let history := (← admissionAudit.mapM (·.get)).getD []
        let locate := fun matched => (history.find? fun frame =>
          Matcher.sameMatch frame.matched matched).map fun frame => (frame.runLocal.length, frame.schedule)
        audit.modify (fun trail => trail.observe event locate))
  let some discovery := result | return some pendingSearch
  let extraction := Matcher.extraction discovery
  trace "discovery"
  DiscoveryCounters.emit counters discovery.view.graph.outcomes.length
  let nominated ← semanticIds.mapM countedOwner
  let nominatedOwners := nominated ++
    (stagedGraph.outcomes.filter (fun owner => semanticOwners.staged.contains owner.relation))
  let mut provenance := []
  for edge in ((selectedMatches discovery extraction ++ boundaryMatches discovery extraction).map
      (·.matched.edge) ++ nominatedOwners) do
    let owner := edge.relation
    if provenance.any (fun row => row.1 == owner) then continue
    let stagedSources := staged.filterMap (SourceEvidence.receiptRecord? owner)
    let stored ← match ← source.liveOwner owner with
      | none => pure []
      | some id => try source.readSources id catch _ => pure [SourceEvidence.unverified]
    let records := (stagedSources ++ stored).eraseDups
    provenance := provenance ++ [(owner, if records.isEmpty then [SourceEvidence.unverified] else records)]
  let selected := selectedMatches discovery extraction
  let entries := sourceEntryOwners nominatedOwners selected
  let nominationIds := Std.HashMap.ofList (semanticIds.zip (nominated.map (·.relation)))
  let nominationRanking := semanticOwners.presentationOrder.filterMap fun row => match row with
    | .inl id => nominationIds[id]?
    | .inr relation => some relation
  let evidenceRoots := (rankEvidenceChoices nominationRanking
    (entries.map fun owner => (owner.relation, owner.work))).map Prod.snd
  let neighborhood ← if evidence.isNone && selection.semanticMatcher.isSome then do
      let requested := (topologyDemand
        (entries.map (·.work) ++ selected.map (·.matched.edge.work)) stagedGraph.all).works
      match source.neighborhood with
      | some read => read persistent requested
      | none => pure source.all
    else pure []
  let sourceAll := neighborhood ++ stagedGraph.all
  trace "provenance and source topology"
  let entryWorks := entries.map (·.work)
  let reached := sourceNeighborhood entryWorks sourceAll persistent
  let focusQuestion := evidenceFocusQuestion neighborhoodQuery
    (sourceAll.map (fun edge => (Matcher.atomText? edge.parent).getD ""))
  let retainDiscoveryPositions := !native && hasPositions
  let indexedFocus ← if evidence.isNone && selection.semanticMatcher.isSome then
      match source.focusSupport, selection.semanticMatcher with
      | some rank, some command =>
          let observed ← rank (reached.map (·.work)) command focusQuestion
          if observed.isNone then
            -- The advisory packet still owns checked discovery positions from
            -- the pinned source. A newly published focus window may be cold.
            unless retainDiscoveryPositions do return some pendingSearch
            Receipt.observe source.receipt "source-focus-readiness" (Json.mkObj [
              ("status",toJson "discovery-positions"),("advisoryOnly",toJson true)])
          pure observed
      | _, _ => pure none
    else pure none
  let mut support : List (SourceSupport entryWorks sourceAll persistent) := []
  if evidence.isNone && selection.semanticMatcher.isSome then
    if let some read := source.supportOwners then
      -- Extract can prefer an All's grounded children over its parent answer.
      -- A nominated parent absent from the selected renderer still carries
      -- useful source data. Do not suppress it from both transport lanes.
      let represented := if native then selected.filter (·.blocks) else
        sourceEntrySelection true false (nominatedOwners.map (·.relation)) selected
      let excluded := represented.map (·.matched.edge.relation)
      for owner in ← read (reached.map (·.work)) excluded
          -- Reading original candidates and transmitting selected contexts
          -- are different budgets. A raw body can be larger than its needed
          -- context; wire-size admission was losing lower-ranked evidence
          -- before the context fitter could consider it. Hydration remains
          -- one independently bounded source-memory pool.
          -- Source working memory is independent of the final wire limit.
          -- The renderer still pays each transmitted slice in both units.
          (16 * 1024 * 1024)
          (indexedFocus.map Prod.fst |>.getD semanticOwners.durableRanking)
          (reached.map fun row => (row.work, sourceFamilyPriority evidenceRoots sourceAll row.work)) do
        let some row := reached.find? (fun row => row.work == owner.work) |
          throw (IO.userError "surrounding Outcome has no source-graph path")
        if same : row.work = owner.work then
          let records ← match ← source.liveOwner owner.relation with
            | none => pure [SourceEvidence.unverified]
            | some id => source.readSources id
          support := support ++ [{
            owner
            route := same ▸ row.route
            provenance := if records.isEmpty then [SourceEvidence.unverified] else records}]
        else throw (IO.userError "surrounding source path disagrees with original Work")
  -- Rank the original neighborhood against the current request. Choosing
  -- an entry does not authorize its old topic to control this refinement.
  -- Original entry positions remain protected separately. This keeps the
  -- complete source domain; numerical scores never certify irrelevance.
  let mut focusedRanking : List Value := []
  trace "source hydration"
  let mut focusedWindows : List (Value × List Nat) := []
  let mut focusedRows : List (Value × List Nat) := []
  let mut rankedOwners : Std.HashMap Nat Value := {}
  for relation in (entries.map (·.relation) ++ support.map (·.owner.relation)).eraseDups do
    if let some id ← source.liveOwner relation then
      rankedOwners := rankedOwners.insert id relation
  let semanticOwners ← semanticObservation.forOwners rankedOwners.contains
  let focusDomain := focusSourceDomain entries sourceAll persistent provenance support
  let observedNeighborhood := indexedFocus.bind fun (ranking, windows) =>
    refocusObservedNeighborhood focusQuestion focusDomain (ranking.filterMap (rankedOwners[·]?))
      (windows.filterMap fun (id, positions) => (rankedOwners[id]?).map (·, positions))
  if let some neighborhood := observedNeighborhood then
    focusedRanking := neighborhood.ranking
    focusedWindows := neighborhood.windows
    focusedRows := neighborhood.rows.map (fun row => (row.1.val.owner.relation, row.2))
  else if evidence.isNone && !focusDomain.isEmpty &&
      !(retainDiscoveryPositions && source.focusSupport.isSome && indexedFocus.isNone) then
    if let some command := selection.semanticMatcher then
      if let some root := evidenceRoots.head? then
        if let some owner := entries.find? (fun owner => owner.work == root) then
          let windows ← match ← source.liveOwner owner.relation with
            | some id => pure ((semanticOwners.durableWindows.find? (·.1 == id)).map Prod.snd |>.getD [])
            | none => pure ((semanticOwners.stagedWindows.find? (·.1 == owner.relation)).map Prod.snd |>.getD [])
          if (sourceFocus? owner windows).isSome || native then
            -- Use the same original question/complete order as the initial
            -- packet. A native operation cannot create a different advisory
            -- plan and refill it with undispatched old positions.
            let some neighborhood ← focusNeighborhood command focusQuestion focusDomain source.receipt | return some pendingSearch
            focusedRanking := neighborhood.ranking
            focusedWindows := neighborhood.windows
            focusedRows := neighborhood.rows.map (fun row => (row.1.val.owner.relation, row.2))
  -- Resolve only the finite set of already admitted/hydrated owners. Ordering
  -- the packet must not restore every ranked source body from the database.
  trace "source focus"
  if focusedRows.isEmpty then
   if let some (ranking, windows) := indexedFocus then
     focusedRanking := ranking.filterMap (rankedOwners[·]?)
     focusedWindows := windows.filterMap fun (id, positions) =>
       do
         let relation ← rankedOwners[id]?
         let owner ← (entries ++ support.map (·.owner)).find? (·.relation == relation)
         pure (relation, focusedEvidenceWindows focusQuestion (evidenceSearchWindows owner) positions)
     focusedRows := focusedWindows
  -- Historical locators choose positions only inside original hydrated
  -- graph owners. Preserve the independent numerical focus unchanged.
  let parents := nominationRanking.zipIdx.filterMap fun (relation,rank) => do
    let owner ← nominatedOwners.find? (·.relation == relation)
    let text ← Matcher.atomText? owner.outcome
    if sourceAll.any (·.parent == owner.work) then some (rank,owner.work,text) else none
  let referenced := if evidence.isSome then [] else focusDomain.filterMap fun item =>
    let admitted := parents.filterMap fun (rank,work,text) =>
      if (sourceNeighborhood [work] sourceAll persistent).any (·.work == item.owner.work) then
        some (rank,text) else none
    (rankedCitedObservationCoordinates admitted item.owner item.provenance).map
      (fun (priority,positions,ranks,ranges) => (item.owner.relation,priority,positions,ranks,ranges))
  let referencedEvidence := referenced.map fun (owner,_,positions,_,_) => (owner,positions)
  let referencePriorities := referenced.map fun (owner,priority,_,_,_) => (owner,priority)
  let referenceRanks := referenced.map fun (owner,_,_,ranks,_) => (owner,ranks)
  let referenceRanges := referenced.map fun (owner,_,_,_,ranges) => (owner,ranges)
  let appended := source.synaptic.foldl (fun known db =>
    known.insert db.source.head.identity db.appendedOwners) ({} : Std.HashMap String (Std.HashSet Nat))
  let mut synapticOwners := #[]
  let mut recentOwners := #[]
  for item in focusDomain do
    for position in ← source.advisoryPositions item.owner.relation do
      let original : Synapses.Transport.Owner := {
        database := position.frontier.identity
        original := item.owner
        provenance := item.provenance}
      synapticOwners := synapticOwners.push original
      if (appended.getD original.database {}).contains position.owner then
        recentOwners := recentOwners.push original
  let synaptic ← if recommendation && evidence.isNone then do
    let now ← IO.monoMsNow
    let deadline := (source.hookDeadline.map (Deadline.synaptic now)).getD (now+500)
    Receipt.observe source.receipt "synaptic-deadline" (Json.mkObj [
      ("startMs",toJson now),("cutoffMs",toJson deadline),("hookDeadlineMs",toJson source.hookDeadline),
      ("reservedMs",toJson (source.hookDeadline.map (·-deadline)))])
    Synapses.Transport.build source.synaptic
      ((synapticRoots nominationRanking nominatedOwners).toArray.map fun (owner,priority) =>
        (relationKey owner,priority))
      synapticOwners (Sha256.hex (meaningQuery.getD current).toUTF8) deadline
    else pure ({} : Synapses.Transport.Plan)
  let synapticBundles := Synapses.Bundles.project synaptic
  let allowed := synapticOwners.foldl (fun found owner =>
    found.insert (owner.database,relationKey owner.original.relation))
    ({} : Std.HashSet (String × String))
  let advisoryExcluded ← if recommendation then
      let nativeClaims := Std.HashSet.ofList (delivered.filter (·.startsWith "h:"))
      let own := synapticOwners.toList.filterMap fun owner =>
        if nativeClaims.contains (nativeHistoryKey owner.original.relation) then
          some owner.original.relation else none
      let frontier ← (entries.map (·.relation) ++ selected.map (·.matched.edge.relation) ++
        support.map (·.owner.relation)).eraseDups.filterM fun owner => do
        if nativeClaims.contains (nativeHistoryKey owner) then return true
        pure (!advisoryOwnerAllowed referenceQuery delivered (← source.advisoryPositions owner))
      pure (hashDistinct (frontier ++ own))
    else pure []
  let requested := Synapses.ObservedBlocks.requestedFiles
    (Synapses.ObservedBlocks.admittedOwners synapticOwners advisoryExcluded) (meaningQuery.getD current)
  let mut canonicalRows : Std.HashMap String (Array Synapses.CanonicalSource.StoredRow) := {}
  let mut recentOptions : Std.HashMap (String × String) (Array Synapses.ObservedLineIndex.OptionBlock) := {}
  let independentSourceRows := source.synaptic.any (·.operations.isSome)
  let mut observedLineCount := 0
  let mut recentLineCount := 0
  let sharedRowsReady := synaptic.complete || independentSourceRows
  if recommendation && evidence.isNone then
    if sharedRowsReady then for prepared in source.synaptic do
      if let some ready := prepared.canonical then
        let requested := allowed.fold (fun found (db,owner) =>
          if db == prepared.source.head.identity then found.insert owner else found)
          ({} : Std.HashSet String)
        let registry ← ready.registryForOwners requested
        let rows := Synapses.CanonicalSource.Delivery.byOwner registry allowed
        for (owner,part) in rows do
          match Synapses.CanonicalSource.Delivery.merge (canonicalRows[owner]?.getD #[] ++ part) with
          | .ok merged => canonicalRows := canonicalRows.insert owner merged
          | .error _ => canonicalRows := canonicalRows.erase owner
      if let some table := prepared.observedLines then
        if requested.isEmpty then continue
        for (database,owner) in allowed do
          if database != prepared.source.head.identity then continue
          let extra ← Synapses.ObservedLineIndex.readOwner table database owner
          let extra := extra.filter (fun row => requested.contains row.key.file)
          if extra.isEmpty then continue
          let merged ← IO.ofExcept (Synapses.CanonicalSource.Delivery.merge (canonicalRows.getD owner #[] ++ extra))
          canonicalRows := canonicalRows.insert owner merged
          observedLineCount := observedLineCount + extra.size
    -- A verified original can answer a request for that file during an
    -- incomplete advisory walk. Only graph-dependent offers need the walk.
    unless recentOwners.isEmpty || requested.isEmpty do
      let now ← IO.monoMsNow
      let cutoff := min (now+1000) ((source.hookDeadline.getD (now+3000))-2000)
      let mut bytes := 0
      for original in recentOwners do
        if (← IO.monoMsNow) ≥ cutoff then break
        if advisoryExcluded.contains original.original.relation then continue
        let .ok doc := original.document | continue
        unless doc.native && !doc.files.isEmpty &&
            doc.files.any requested.contains do continue
        let size := (doc.source.getD "").utf8ByteSize
        if size > 131072 || bytes+size > 4*1024*1024 then continue
        bytes := bytes+size
        let .ok recent := Synapses.ObservedLineIndex.savedRows original.database doc | continue
        let rows := recent.rows.filter (fun row => requested.contains row.key.file)
        if rows.isEmpty then continue
        let .ok joined := Synapses.CanonicalSource.Delivery.merge (canonicalRows.getD doc.owner #[] ++ rows) |
          continue
        canonicalRows := canonicalRows.insert doc.owner joined
        recentLineCount := recentLineCount+rows.size
        for (address,hit) in recent.optionHits do
          let key := (original.database,address)
          recentOptions := recentOptions.insert key ((recentOptions.getD key #[]).push hit)
  if (← IO.getEnv "EGGSHELL_WINDOW_EVIDENCE_AUDIT") == some "1" then
    Receipt.observe source.receipt "selected-source-rows" (Json.mkObj [
      ("independent",toJson independentSourceRows),("complete",toJson synaptic.complete),
      ("owners",toJson canonicalRows.size),("observedLines",toJson observedLineCount),
      ("appendedLines",toJson recentLineCount),
      ("rows",toJson (canonicalRows.fold (fun n _ rs => n+rs.size) 0))])
  if source.synaptic.any (·.evidenceBasis.isSome) then
    Receipt.observe source.receipt "retained-evidence" (toJson (source.synaptic.filterMap fun prepared =>
      prepared.evidenceBasis.map fun basis => (prepared.source.head,basis,prepared.appendedOwners.size)))
  Receipt.observe source.receipt "canonical-source-input" (toJson (source.synaptic.map fun prepared =>
    (prepared.source.head.identity,prepared.canonical.map (fun ready => ready.metadata.rows),prepared.canonicalFailure)))
  -- The focused provider is an independent observation. Include its exact
  -- durable owner/order/window reply before asking the memo to reuse a packet.
  -- An unchanged first nomination alone cannot certify an unchanged focus.
  if synaptic.complete && hasPositions then
    let mut observed := semanticOwners
    if let some (_, rows) := indexedFocus then
      observed := {observed with
        focused := rows.length :: rows.flatMap fun (id, windows) => [id, windows.length] ++ windows}
    observed := {observed with focused := observed.focused ++ [focusedRows.length]}
    for (relation, windows) in focusedRows do
      match ← source.liveOwner relation with
      | some id => observed := {observed with
          focused := observed.focused ++ [id, windows.length] ++ windows}
      | none => observed := {observed with stagedRanking := observed.stagedRanking ++ [relation]}
    observed := {observed with focused := observed.focused ++ [referencedEvidence.length]}
    for (relation, windows) in referencedEvidence do
      if let some id ← source.liveOwner relation then
        observed := {observed with focused := observed.focused ++ [id, windows.length] ++ windows}
    observed := {observed with focused := observed.focused ++ [referenceRanks.length]}
    for (relation,ranks) in referenceRanks do
      if let some id ← source.liveOwner relation then
        observed := {observed with focused := observed.focused ++
          [id,ranks.length] ++ ranks.flatMap (fun (position,priority) => [position,priority])}
    observed := {observed with focused := observed.focused ++ [referenceRanges.length]}
    for (relation,groups) in referenceRanges do
      if let some id ← source.liveOwner relation then
        let encoded := groups.flatMap fun (priority,ranges) =>
          [priority,ranges.length] ++ ranges.flatMap (fun (first,last) => [first,last])
        observed := {observed with focused := observed.focused ++ [id,groups.length] ++ encoded}
    if let some reused ← reuseSemantic observed then return reused
  let evidenceRanking := semanticOwners.presentationOrder.filterMap fun row => match row with
    | .inl id => rankedOwners[id]?
    | .inr relation => some relation
  let semanticEvidence := semanticOwners.durableWindows.filterMap fun (id, windows) =>
    rankedOwners[id]?.map fun relation => (relation, windows)
  let originalEvidence := semanticEvidence ++ semanticOwners.stagedWindows
  let renderEvidence := prioritizedEvidence originalEvidence focusedWindows
  if (← IO.getEnv "EGGSHELL_WINDOW_EVIDENCE_AUDIT") == some "1" then
    let slots := fun (rows : List (Value × List Nat)) => rows.map fun (relation,indices) => (relationKey relation,indices)
    let numericalFocus := indexedFocus.map fun (focus : List Nat × List (Nat × List Nat)) =>
      focus.2.filterMap fun row => (rankedOwners[row.1]?).map (fun relation => (relationKey relation,row.2))
    Receipt.observe source.receipt "window-evidence" (Json.mkObj [
      ("publications",toJson (source.synaptic.map fun db => db.source.head.root.map (·.checksum))),
      ("initial",toJson (slots originalEvidence)),("numericalFocus",toJson numericalFocus),
      ("refinedFocus",toJson (slots focusedWindows)),("renderer",toJson (slots renderEvidence))])
  let mut graphRanges := synaptic.ranges
  let mut entryScopes : Std.HashMap Value (List Synapses.Range) := {}
  if recommendation && evidence.isNone && !enforce && synaptic.complete then
    let scopes ← Synapses.ObservedBlocks.citedEntries source.synaptic synaptic allowed
    if !scopes.isEmpty then
      let mut extras : Std.HashMap Value (List (Nat × Nat × Nat)) := {}
      for owner in synapticOwners do
        let relation := owner.original.relation
        if let some ranges := scopes[(owner.database,relationKey relation)]? then
          extras := extras.insert relation (ranges.map (·.cue) ++ extras.getD relation [])
          entryScopes := entryScopes.insert relation ((ranges.map (·.source) ++ entryScopes.getD relation []).eraseDups)
      graphRanges := graphRanges.map fun (relation,ranges) =>
        let extra := (extras.getD relation []).eraseDups.mergeSort fun (p,a,b) (q,c,d) =>
          p < q || (p == q && (a < c || (a == c && b ≤ d)))
        (relation,ranges ++ extra)
    Receipt.observe source.receipt "cited-block-entries" (Json.mkObj [
      ("owners",toJson scopes.size),("extents",toJson (scopes.toArray.foldl (fun n p => n+p.2.length) 0))])
  let auditSelection := (← IO.getEnv "EGGSHELL_WINDOW_EVIDENCE_AUDIT") == some "1"
  let shareOffers := auditSelection && (← IO.getEnv "EGGSHELL_SHARE_FIT_OFFERS") == some "1"
  let agreement := !requested.isEmpty
  let recordOffers ← SharedRangeAdapter.recordOffersEnabled
  let renderWith := fun controlOnly chars byteBudget =>
    renderAutomatic staged chars current delivered enforce stagedVisible discovery
    ⟨extraction, rfl⟩
    (provenance := provenance) (refreshSources := refreshSources)
    (nominated := nominated.map (·.relation) ++ semanticOwners.staged)
    (semanticEvidence := renderEvidence)
    (meaningSelected := recommendation)
    (sourceAll := sourceAll) (sourceUnions := persistent) (entryWorks := entryWorks)
    -- Every nomination is an original source root, even when the Match
    -- renderer cannot represent it. Its zero-hop route creates no control.
    (support := focusDomain)
    (byteBudget := byteBudget)
    (evidenceRanking := (focusedRanking ++ evidenceRanking).eraseDups)
    (requestQuestion := meaningQuery) (nativeObserved := evidence.isSome)
    (advisoryExcluded := advisoryExcluded)
    (referenceEvidence := referencedEvidence)
    (referencePriorities := referencePriorities)
    (referenceRanks := referenceRanks)
    (referenceRanges := referenceRanges)
    (synapticRanges := graphRanges)
    (entryScopes := entryScopes)
    (outputRanges := synaptic.outputRanges)
    (synapticBundles := synapticBundles)
    (canonicalRows := canonicalRows)
    (auditSelection := auditSelection)
    (agreement := agreement)
    (scope := some requested)
    (shareOffers := shareOffers)
    (controlOnly := controlOnly)
    (recordOffers := recordOffers)
  let render := renderWith false
  let answers := (synapticRoots nominationRanking nominatedOwners).map fun (owner,_) => relationKey owner
  let mayOfferAdvisory := recommendation && evidence.isNone && !enforce
  let advisoryOnly := mayOfferAdvisory && selected.all (fun item => item.applicability != .completed)
  let chars := selection.handoffChars
  let bytes := selection.handoffBytes.getD (chars*4)
  let ordinary := fun c (b : Option Nat) => do
    if !recommendation || evidence.isSome || enforce then return render c b
    let owners := Synapses.ObservedBlocks.admittedOwners synapticOwners advisoryExcluded
    let question := meaningQuery.getD current
    let primary ← directWorkPacket source owners canonicalRows answers delivered question
      false render c (b.getD (c*4)) (!advisoryOnly) (renderWith true) recentOptions
    return primary <|> render c b
  let withAliases := fun (_ : Unit) => do
    let owners := Synapses.ObservedBlocks.admittedOwners synapticOwners advisoryExcluded
    let rows ← Synapses.ConsumerAliasRows.collect source.synaptic synaptic owners
    let fitRows := fun (rows : Array Synapses.CanonicalSource.StoredRow) => do
      let part : Synapses.CanonicalSource.Delivery.Part := {rows}
      let some pending := part.remaining delivered | return none
      let cost := pending.render
      let reserve := ownerStatusReserve pending.owners
      unless cost.length+reserve.1+1 < chars && cost.utf8ByteSize+reserve.2+1 < bytes do return none
      let some base ← ordinary (chars-cost.length-reserve.1-1) (some (bytes-cost.utf8ByteSize-reserve.2-1))
        | return none
      if base.completed != 0 || base.blocksCurrent || base.controlDeltaChars != 0 then return none
      let some packet := base.packet | return none
      let shown := Std.HashSet.ofArray (packet.sharedRows.map (·.key))
      let extra := pending.rows.filter (!shown.contains ·.key)
      let next := if extra.isEmpty then some base else addObservedBlockPart base packet owners #[extra] delivered chars bytes
      Receipt.observe source.receipt "consumer-alias-rows" (Json.mkObj [("eligible",toJson rows.size),
        ("newRows",toJson extra.size),("reservedChars",toJson cost.length),("included",toJson next.isSome)])
      return next
    fitRows rows
  let aliases ← if advisoryOnly && synaptic.complete && independentSourceRows then
      try withAliases () catch error =>
        Receipt.observe source.receipt "consumer-alias-rows" (Json.mkObj [("error",toJson error.toString)])
        pure none
    else pure none
  let rendered ← match aliases with
    | some handoff => pure (some handoff)
    | none => ordinary chars selection.handoffBytes
  let routePacket := fun (prior : Handoff) => do
    let now ← IO.monoMsNow
    if (source.hookDeadline.getD (now+3000)) ≤ now+2000 then return none
    let some before := prior.advisoryPacket? | return none
    let cap := chars/20
    let deadline := min (now+750) (source.hookDeadline.getD (now+3000)-2000)
    let (owners,rows) ← recordedInquiryRows source (meaningQuery.getD current) (cap*4) deadline
    let already := Std.HashSet.ofArray (before.val.sharedRows.map (·.key))
    let part : Synapses.CanonicalSource.Delivery.Part := {rows := rows.filter (!already.contains ·.key)}
    let some pending := part.remaining delivered | return none
    let cost := pending.render
    let reserve := ownerStatusReserve pending.owners
    let places := cost.length+reserve.1+1
    let space := cost.utf8ByteSize+reserve.2+1
    if places > cap || space > bytes/20 then return none
    let extra := fun base packet => addObservedBlockPart base packet owners #[pending.rows] delivered chars bytes
    let revised ← match extra prior before.val with
      | some enlarged => pure (some enlarged)
      | none =>
        if aliases.isSome then pure none else do
          let base ← ordinary (chars-places) (some (bytes-space))
          pure <| do
            let base ← base
            let packet ← base.advisoryPacket?
            extra base packet.val
    Receipt.observe source.receipt "recorded-inquiry-route" (Json.mkObj [
      ("owners",toJson owners.size),("rows",toJson pending.rows.size),("reservedChars",toJson places),
      ("included",toJson revised.isSome)])
    return revised
  let rendered ← if mayOfferAdvisory && independentSourceRows then do
    match rendered with
    | some prior =>
      try pure ((← routePacket prior) <|> rendered)
      catch error =>
        Receipt.observe source.receipt "recorded-inquiry-route" (Json.mkObj [("error",toJson error.toString)])
        pure rendered
    | none => pure rendered
    else pure rendered
  let rendered ← if recommendation && evidence.isNone && !enforce then rendered.mapM fun handoff => do
    try
      withObservedBlocks source selection handoff synapticOwners
        answers advisoryExcluded entryWorks (meaningQuery.getD current) delivered none
    catch error =>
      Receipt.observe source.receipt "observed-source-blocks" (Json.mkObj [("error",toJson error.toString)])
      return handoff
    else pure rendered
  let rendered ← if advisoryOnly && independentSourceRows then rendered.mapM fun first => do
    let some packet := first.packet | return first
    if first.completed != 0 || first.blocksCurrent || first.controlDeltaChars != 0 then return first
    try
      let parts ← observedDefinitionParts source packet synapticOwners (advisoryExcluded.map relationKey) delivered
      if parts.isEmpty then return first
      let bytes := selection.handoffBytes.getD (chars*4)
      let compact := {packet with joinShared := true}
      let text := compact.render
      let sites := compact.printedCallSites
      let measured := fun (p : ObservedDefinitionPart) =>
        ((sites.getD (p.database,p.file,p.name) {}).filter (fun n => n < p.first || p.last < n)).size
      let ranked := (parts.map fun p => (measured p,p)).qsort fun (a,p) (b,q) =>
        if a != b then a > b else if p.part.text.length != q.part.text.length then p.part.text.length < q.part.text.length
        else (p.file.relative ++ "|" ++ p.name) < (q.file.relative ++ "|" ++ q.name)
      let mut kept := #[]
      let mut owners := first.sourceUses.map (·.owner)
      let mut spent := (text.length,text.utf8ByteSize)
      for (_,p) in ranked do
        let next := if owners.contains p.owner then owners else p.owner :: owners
        let reserve := ownerStatusReserve next
        let required := (spent.1+p.part.text.length+1,spent.2+p.part.text.utf8ByteSize+1)
        if required.1+reserve.1 ≤ chars && required.2+reserve.2 ≤ bytes then
          owners := next
          spent := required
          kept := kept.push p
      let bounded := attachDefinitionParts {first with packet := some compact,text} kept delivered chars bytes
      Receipt.observe source.receipt "observed-definitions" (Json.mkObj [
        ("proposed",toJson parts.size),("offers",toJson (parts.map (·.name))),
        ("savedChars",toJson (packet.render.length-text.length)),
        ("selected",toJson (kept.map (·.name))),("included",toJson bounded.isSome)])
      let missing := ranked.filterMap fun (_,d) =>
        if kept.any (fun earlier => earlier.database == d.database && earlier.owner == d.owner &&
            earlier.file == d.file && earlier.first == d.first) then none else some d
      let admitted := Synapses.ObservedBlocks.admittedOwners synapticOwners advisoryExcluded
      return ← fitPrintedDefinitionRows source (bounded.getD first) admitted missing delivered chars bytes
    catch error =>
      Receipt.observe source.receipt "observed-definitions" (Json.mkObj [("error",toJson error.toString)])
      return first
    else pure rendered
  let rendered ← if advisoryOnly && independentSourceRows then rendered.mapM fun prior => do
    try
      withInquiryCalls source prior synapticOwners (meaningQuery.getD current)
        (advisoryExcluded.map relationKey) delivered chars (selection.handoffBytes.getD (chars*4))
    catch error =>
      Receipt.observe source.receipt "inquiry-calls" (Json.mkObj [("error",toJson error.toString)])
      return prior
    else pure rendered
  let rendered ← if recommendation && evidence.isNone && !enforce then
    rendered.mapM fun prior => do
      try closeVisibleDefinitions source prior synapticOwners advisoryExcluded delivered chars bytes
      catch error =>
        Receipt.observe source.receipt "closed-visible-definitions" (Json.mkObj [("error",toJson error.toString)])
        return prior
    else pure rendered
  let rendered ← if mayOfferAdvisory && independentSourceRows then rendered.mapM fun prior => do
    try
      let admitted := Synapses.ObservedBlocks.admittedOwners synapticOwners advisoryExcluded
      OriginalReadContinuation.guardedAlternatives source prior admitted delivered chars bytes
    catch error =>
      Receipt.observe source.receipt "guarded-alternatives" (Json.mkObj [("error",toJson error.toString)])
      pure prior
    else pure rendered
  let rendered ← if mayOfferAdvisory then rendered.mapM fun prior => do
      try OriginalReadContinuation.supplement source prior referenceQuery delivered chars bytes
      catch error =>
        Receipt.observe source.receipt "original-read-continuation" (Json.mkObj [("error",toJson error.toString)])
        return prior
    else pure rendered
  let rendered ← if advisoryOnly && independentSourceRows then
    SelectedLocationEvidence.finishShortLocations source rendered synapticOwners advisoryExcluded delivered chars bytes
    else pure rendered
  let rendered := if advisoryOnly then rendered.map (fun prior =>
    includeInteriorEvidence prior synapticOwners advisoryExcluded delivered chars bytes) else rendered
  let rendered ← if mayOfferAdvisory && !synaptic.complete then rendered.mapM fun prior => do
    EvidenceGaps.supplement source prior synaptic
      (Synapses.ObservedBlocks.admittedOwners synapticOwners advisoryExcluded)
      canonicalRows (meaningQuery.getD current) delivered chars bytes
    else pure rendered
  if let some audit := rendered.bind (·.sourceSelectionAudit) then
    Receipt.observe source.receipt "source-selection" audit
  let complete := synaptic.complete && semanticOwners.complete
  let rendered := match rendered with
    | some handoff => some {handoff with synapticComplete := synaptic.complete, searchComplete := complete, sourceSelectionAudit := none}
    | none => if complete then none else some {pendingSearch with
        synapticComplete := synaptic.complete, searchComplete := false}
  if let some receipt := source.receipt then
    let indexedMembership := (← IO.getEnv "EGGSHELL_STUDY_INDEXED_SYNAPTIC_RECEIPT") == some "1"
    Receipt.observe (some receipt) "synaptic-delivery"
      (Synapses.Bundles.receipt synaptic synapticBundles ((rendered.map (·.text)).getD "") indexedMembership)
  let rendered := rendered.map fun handoff =>
    if recommendation && handoff.packet.isSome then
      {handoff with deliveredGraphs := (handoff.deliveredGraphs ++
        (source.advisoryFrontiers.filter fun frontier =>
          (acceptedAdvisoryFrontier referenceQuery frontier.identity delivered).isNone).map
          (advisoryFrontierKey referenceQuery)).eraseDups}
    else handoff
  trace s!"render complete chars={(rendered.map (·.text.length)).getD 0}"
  auditRenderedSelection source.receipt discovery
    ⟨extraction, rfl⟩ rendered ((← admissionAudit.mapM (·.get)).getD [])
    ((← traceAudit.mapM (·.get)).getD {})

/-- An empty body can still carry source-refresh metadata. Retain any known
result before asking for keyword advice; only `none` means no such result. -/
def knownThenLexical (allow : Bool) (search : Bool → IO (Option Handoff)) : IO (Option Handoff) := do
  let known ← search false
  if known.isNone && allow then search true else pure known

/-- Canonical `tool\nJSON` is an invocation, not a new advisory question.
An explicitly supplied human question can still use that literal text. -/
def lexicalInquiryAllowed (current : String) (native : Bool) (question : Option String) : Bool :=
  question.isSome || (!native && match current.splitOn "\n" with
    | tool :: input => tool.isEmpty || tool.toList.any Char.isWhitespace ||
        input.isEmpty || !(Json.parse ("\n".intercalate input)).isOk
    | [] => true)

def indexedDiscovery (selection : Config.Selection)
    (snapshots : List (Option Persistence.Store.Snapshot)) (current : String)
    (delivered : List String) (enforce : Bool) (evidence : Option String)
    (enableLocalUnion : Bool) (savedRanks : Matcher.RankMemo.Saved := [])
    (staged : List Value := []) (stagedVisible : Bool := true)
    (savedSaturation : SaturationMemo.Saved := [])
    (rankReader : Option Matcher.RankMemo.Reader := none) (refreshSources : Bool := false)
    (reuseSemantic : SemanticReuse := fun _ => pure none) (meaningQuery : Option String := none)
    (receipt : Option String := none) (onSemanticReady : IO Unit := pure ()) (synaptic : Array Synapses.Recommend.Prepared := #[])
    (supervisedNomination : IO Bool := pure false) (focusSupervisor : Option FocusSupervisor := none)
    (hookDeadline : Option Nat := none) : IO (Option (Option Handoff)) := do
  let some single := SingleSource.find? snapshots | return none
  let snapshot := single.snapshot
  let reader ← Persistence.Store.NodeReader.new snapshot
  let frontier : AdvisoryFrontier :=
    {identity := snapshot.head.identity, nextRoot := ← Persistence.Store.getNat snapshot.get "roots"}
  let reuseSemantic := fenceAdvisoryReuse [frontier] (meaningQuery.getD current) delivered reuseSemantic
  -- A completed request can reuse its result before any All/Union descendant
  -- is restored. The provider still observes the current corpus. A miss
  -- consumes this same observation once, then follows the complete kernel.
  let referenceQuery := meaningQuery.getD current
  let preparedSemantic ← if selection.recommend && staged.isEmpty && evidence.isNone then
      selection.semanticMatcher.mapM (fun command => keyedSemanticNominations snapshot command referenceQuery [] receipt supervisedNomination)
    else pure none
  match preparedSemantic with
  | some none => return some (some pendingSearch)
  | some (some nominated) =>
      if !nominated.hasSourcePositions then
        if synaptic.all (·.shared.isNone) then
          if let some reused ← reuseSemantic nominated then return some reused
  | none => pure ()
  let outcomeCount ← Persistence.Store.getNat snapshot.get "liveOutcomes"
  let population ← Persistence.Store.getNat snapshot.get "candidates"
  -- Nontextual Work is rejected by Corpus.compileCandidate itself. Its
  -- presence cannot require decoding every other owner's Outcome body.
  let demand ← Persistence.Store.DemandTopology.new reader
  -- Pending turn roots join the same per-pass demand closure below. They
  -- cannot turn an otherwise sparse pinned request into an archive read.
  let allCount := some (← Persistence.Store.getNat snapshot.get "alls")
  let unions ← reader.unions (← Persistence.Store.authority snapshot)
  let source : IndexedContext := {
    hookDeadline, synaptic
    receipt, onSemanticReady
    all := [], persistent := unions.map (·.edge), outcomeCount
    identityOwners := some fun _ prepared query => reader.classOwners prepared query
    advisoryFrontiers := [frontier]
    advisoryPositions := fun owner => do
      let some (ordinal, id) ← reader.liveRoot? owner | return []
      if published : ordinal < frontier.nextRoot then return [⟨frontier, id, ordinal, published⟩]
      else throw (IO.userError "advisory root position exceeds its pinned publication")
    allCount
    prepareTopology := some demand.read
    childMembership := some (fun view observe => demand.childLookup view observe)
    neighborhood := some demand.neighborhood
    supportOwners := some fun works excluded allowance ranking families =>
      reader.supportOwners works excluded allowance ranking families
    focusSupport := some fun works command question => do
      let ids ← (hashDistinct works).filterMapM (Persistence.Store.findNode? snapshot)
      let documents ← Persistence.Store.supportDocuments snapshot ids
      let prepared ← FocusDirectory.open? snapshot
      let requests ← documents.mapM fun document =>
        focusDocument snapshot reader document.owner document.work prepared (do
          let [original] ← SourceDelta.documents snapshot [document.owner] |
            throw (IO.userError "missing original source-focus directory")
          pure original)
      focusIndexedEvidence command question (requests.map Prod.fst) receipt focusSupervisor
    population
    semanticPopulation := ← Persistence.Store.getNat snapshot.get "semanticPopulation"
    live := fun value => (·.isSome) <$> reader.liveRoot? value
    semanticPresent := fun value => do
      match ← Persistence.Store.findNode? snapshot value with
      | some id => pure (decide ((← Persistence.Store.getNat snapshot.get
          (Persistence.Store.key "semanticUses" id)) > 0))
      | none => pure false
    semantic := fun all command query candidates => do
      if command == selection.semanticMatcher.getD [] && query == referenceQuery && candidates.isEmpty then
        if let some nominated := preparedSemantic.join then return some ⟨nominated, none⟩
      let _ := all
      (·.map fun nominated => ⟨nominated, none⟩) <$>
        keyedSemanticNominations snapshot command query candidates receipt supervisedNomination
    lexical := fun current staged => do
      let query ← LexicalReads.coarseQuery snapshot receipt
      let nominations ← lexicalNominations population query.posting query.ordinal current staged
      query.report
      return nominations
    ordinal := fun id => do
      IO.ofExcept (Persistence.Store.payloadSize (← snapshot.get (Persistence.Store.key "member" id)))
    readWork := fun id => do
      -- A deferred result cannot perform the old hydrated-owner agreement
      -- check. Obtain Work/native orientation from the original live frame;
      -- the prepared domain remains nomination metadata only.
      reader.workOrigin (← reader.locateOutcome id)
    readOwner := fun id => do
      reader.outcome (← reader.locateOutcome id)
    readSources := reader.sources
    surfaces := Persistence.Store.workSurfaceCandidates snapshot
    frequencies := Persistence.Store.frequencies snapshot
    liveOwner := fun value => (·.map Prod.snd) <$> reader.liveRoot? value }
  let alreadyObserved := preparedSemantic.join.any (fun owners => !owners.hasSourcePositions)
  let reuseRemaining := if alreadyObserved then (fun _ => pure none) else reuseSemantic
  some <$> knownThenLexical
    (selection.recommend && selection.semanticMatcher.isNone &&
      evidence.isNone && lexicalInquiryAllowed current enforce meaningQuery)
    (fun lexical => indexedDiscoveryUsing source selection current delivered enforce evidence enableLocalUnion
      savedRanks staged stagedVisible savedSaturation rankReader refreshSources reuseRemaining meaningQuery lexical)

inductive FederatedSemanticSource (sources : Array Persistence.Store.Snapshot) where
  | stored (document : Persistence.Store.Federated.Document sources) (original : Persistence.Store.SearchDocument)
  | staged (candidate : Matcher.Candidate) (windows : Array String) (terms : Std.HashSet String)

def federatedIndexedNominations
    (catalogue : Persistence.Store.Federated.Catalogue sources) (all : List AllEdge)
    (load : Persistence.Store.Federated.Document sources → IO Persistence.Store.SearchDocument)
    (command : List String) (current : String) (staged : List Matcher.Candidate)
    (receipt : Option String := none) :
    IO (Option IndexedSemanticNominations) := do
  let lexicalPosting ← Persistence.Store.Federated.retrievalLookup catalogue true receipt
  let workIds := Std.HashSet.ofList (catalogue.documents.map (·.work))
  let stagedWorks := Std.HashSet.ofList (staged.map (·.edge.work))
  let mut childIds : Std.HashSet Nat := {}
  let mut stagedChildren : Std.HashSet Value := {}
  for edge in all do
    let parents ← Persistence.Store.Federated.works catalogue edge.parent
    if stagedWorks.contains edge.parent || parents.toList.any workIds.contains then
      for child in edge.children do
        stagedChildren := stagedChildren.insert child
        let ids ← Persistence.Store.Federated.works catalogue child
        childIds := ids.fold (fun known id => known.insert id) childIds
  let added := staged.map fun candidate =>
    let text := SemanticMatcher.candidateText candidate
    FederatedSemanticSource.staged candidate (SearchRank.windows text).toArray
      (Std.HashSet.ofList (SearchRank.terms text))
  let stored ← catalogue.documents.mapM fun document => do
    pure (FederatedSemanticSource.stored document (← load document))
  let entries := stored ++ added
  let child := fun entry => match entry with
    | .stored document _ => childIds.contains document.work
    | .staged candidate .. => stagedChildren.contains candidate.edge.work
  let entries := entries.filter (!child ·) ++ entries.filter child
  let requests := entries.zipIdx.map fun (entry, index) =>
    let windows := match entry with
      | .stored _ original => original.windows
      | .staged _ windows _ => windows.toList.map Persistence.Store.windowKey
    let cache := match entry with
      | .stored _ original => original.cache
      | .staged .. => none
    ({owner := index, work := index, windows, cache} : Persistence.Store.SearchDocument)
  let table := entries.toArray
  let mut postings : Std.HashMap String Persistence.Store.Federated.PostingSet := {}
  let mut frequencies : Std.HashMap String Nat := {}
  for unit in SearchRank.terms current do
    let owners ← lexicalPosting unit
    postings := postings.insert unit owners
    let extra := entries.filter fun entry => match entry with
      | .stored .. => false
      | .staged _ _ terms => terms.contains unit
    frequencies := frequencies.insert unit (owners.size + extra.length)
  let contains := fun entry unit => match entry with
    | .stored document _ => (postings.getD unit {}).contains document.owner
    | .staged _ _ terms => terms.contains unit
  let frequency := fun unit => frequencies.getD unit 0
  let lexical := SearchRank.rankRows current entries contains frequency false
  let anchors := SearchRank.rankRows current entries contains frequency true
  let pulling ← sources.mapM DB.PageMap.Snapshot.forkReader
  let readWindow := fun (request : Persistence.Store.SearchDocument)
      (index : Fin request.windows.length) => do
    let some entry := table[request.owner]? | throw (IO.userError "foreign federated semantic source")
    match entry with
    | .stored document original =>
        let some source := pulling[document.node.source.val]? |
          throw (IO.userError "foreign federated source reader")
        Persistence.Store.readSearchWindow source original index.val
    | .staged _ windows _ =>
        let some text := windows[index.val]? | throw (IO.userError "foreign federated staged window")
        pure text
  let some nominated ← SemanticMatcher.nominateIndexed command current requests lexical anchors readWindow false receipt |
    return none
  let owner : FederatedSemanticSource sources → Sum Nat Value := fun source => match source with
    | .stored document _ => .inl document.owner
    | .staged candidate .. => .inr candidate.edge.relation
  (some ∘ IndexedSemanticNominations.fromProjection) <$>
    OwnerProjection.legacyIO {} nominated.related nominated.ranking
    (resolveSemanticOwner owner table "foreign federated semantic nomination")
    (resolveSemanticOwner owner table "foreign federated ranked semantic source")

def federatedWindowPositions (original : List String) (reported : List KeyedProtocol.Window) : List Nat :=
  reported.filterMap fun row =>
    if original[row.position]? == some row.key then some row.position else none

theorem federated_window_position_checked (original : List String) (reported : List KeyedProtocol.Window)
    (position : Nat) (present : position ∈ federatedWindowPositions original reported) :
    ∃ row ∈ reported, row.position = position ∧ original[position]? = some row.key := by
  simp only [federatedWindowPositions, List.mem_filterMap] at present
  obtain ⟨row, member, projected⟩ := present
  split at projected
  next agrees =>
    have equal := Option.some.inj projected
    exact ⟨row, member, equal, equal ▸ beq_iff_eq.mp agrees⟩
  next => contradiction

/-- Deduplicate only after resolving the original source-local owner into the
current federation. Keep positions as hints until the original is needed. -/
def federatedKeyedChoices (catalogue : Persistence.Store.Federated.Catalogue sources)
    (documents : Std.HashMap Nat (Persistence.Store.Federated.Document sources))
    (rows : List (KeyedProtocol.ScopedChoice sources)) : IO (List (Nat × List KeyedProtocol.Window)) := do
  let mut seen : Std.HashSet Nat := {}
  let mut found := []
  for row in rows do
    let owner ← catalogue.identity.lookup row.source row.choice.owner
    unless seen.contains owner do
      unless documents.contains owner do
        throw (IO.userError "federated keyed nomination is not a current candidate")
      found := (owner, row.choice.windows) :: found
      seen := seen.insert owner
  return found.reverse

def federatedKeyedObservation
    (catalogue : Persistence.Store.Federated.Catalogue sources)
    (documents : Std.HashMap Nat (Persistence.Store.Federated.Document sources))
    (load : Persistence.Store.Federated.Document sources → IO Persistence.Store.SearchDocument)
    (related ranked : List (KeyedProtocol.ScopedChoice sources)) : IO IndexedSemanticObservation := do
  let related ← federatedKeyedChoices catalogue documents related
  let ranked ← federatedKeyedChoices catalogue documents ranked
  let durable := related.map Prod.fst
  let durableRanking := ranked.map Prod.fst
  let selected := Std.HashSet.ofList durable
  -- As in OwnerProjection, an explicit related row with no matching windows
  -- takes precedence over a ranked row for the same canonical owner.
  let rows := (related.map fun (owner, windows) => DeferredWindowRow.mk owner true windows) ++
    (ranked.filterMap fun (owner, windows) =>
      if selected.contains owner || windows.isEmpty then none else some ⟨owner, false, windows⟩)
  let check := fun (row : DeferredWindowRow) => do
    if row.windows.isEmpty then return []
    let some original := documents[row.owner]? |
      throw (IO.userError "federated window request lost its original owner")
    pure (federatedWindowPositions (← load original).windows row.windows)
  return {
    nominations := {durable, durableRanking, presentationOrder := durableRanking.map .inl}
    deferred := some ⟨rows, check⟩}

def federatedSemanticNominations
    (catalogue : Persistence.Store.Federated.Catalogue sources) (all : List AllEdge)
    (documents : Std.HashMap Nat (Persistence.Store.Federated.Document sources))
    (loadPositions : Persistence.Store.Federated.Document sources → IO Persistence.Store.SearchDocument)
    (command : List String) (current : String) (staged : List Matcher.Candidate)
    (receipt : Option String := none) (supervised : IO Bool := pure false) :
    IO (Option IndexedSemanticObservation) := do
  unless (KeyedSearchClient.command command).isOk do
    return (← federatedIndexedNominations catalogue all loadPositions command current staged receipt).map
      (fun nominated => ⟨nominated, none⟩)
  let some checked ← KeyedSearchClient.nominate command sources current receipt supervised | return none
  let observed ← federatedKeyedObservation catalogue documents loadPositions checked.related checked.ranked
  let stored := {observed.nominations with complete := checked.coverage.all (·.complete)}
  if staged.isEmpty then return some {observed with nominations := stored}
  let some snapshot := sources[0]? | return none
  let some unpublished ← indexedSemanticNominationsUsing snapshot [] {} {} command current staged receipt | return none
  return some {observed with nominations := {stored with
    staged := unpublished.staged, stagedRanking := unpublished.stagedRanking,
    stagedWindows := unpublished.stagedWindows,
    presentationOrder := stored.presentationOrder ++ unpublished.presentationOrder}}

def federatedDiscovery (selection : Config.Selection)
    (snapshots : List (Option Persistence.Store.Snapshot)) (current : String)
    (delivered : List String) (enforce : Bool) (evidence : Option String)
    (enableLocalUnion : Bool) (savedRanks : Matcher.RankMemo.Saved := [])
    (staged : List Value := []) (stagedVisible : Bool := true)
    (savedSaturation : SaturationMemo.Saved := [])
    (rankReader : Option Matcher.RankMemo.Reader := none) (refreshSources : Bool := false)
    (reuseSemantic : SemanticReuse := fun _ => pure none) (meaningQuery : Option String := none)
    (receipt : Option String := none) (onSemanticReady : IO Unit := pure ()) (synaptic : Array Synapses.Recommend.Prepared := #[])
    (focusSupervisor : Option FocusSupervisor := none)
    (hookDeadline : Option Nat := none) (supervisedNomination : IO Bool := pure false) : IO (Option Handoff) := do
  let sources := (snapshots.filterMap id).toArray
  let started ← IO.monoMsNow
  let catalogue ← Persistence.Store.Federated.prepare sources
  let catalogueMs := (← IO.monoMsNow) - started
  let readers := catalogue.readers
  let documents := Std.HashMap.ofList (catalogue.documents.map fun document => (document.owner, document))
  let opened ← IO.mkRef ({} : Std.HashMap Nat Persistence.Store.SearchDocument)
  let positionReads ← IO.mkRef ({} : Std.HashSet Nat)
  let focusReads ← IO.mkRef ({} : Std.HashSet Nat)
  let preparedFocus ← IO.mkRef (0 : Nat)
  let load := fun (document : Persistence.Store.Federated.Document sources) => do
    if let some saved := (← opened.get)[document.owner]? then return saved
    let saved ← document.readOriginal
    opened.modify (·.insert document.owner saved)
    pure saved
  let loadPositions := fun (document : Persistence.Store.Federated.Document sources) => do
    positionReads.modify (·.insert document.owner)
    load document
  let frontiers ← sources.toList.mapM fun snapshot => do
    let nextRoot ← Persistence.Store.getNat snapshot.get "roots"
    pure ({identity := snapshot.head.identity, nextRoot} : AdvisoryFrontier)
  let source : IndexedContext := {
    hookDeadline, synaptic
    receipt, onSemanticReady
    all := catalogue.all
    advisoryFrontiers := frontiers
    advisoryPositions := fun owner => do
      let mut found := []
      for index in List.finRange sources.size do
        let some (ordinal, id) ← (readers.at index).liveRoot? owner | continue
        let some frontier := frontiers[index.val]? |
          throw (IO.userError "missing pinned source frontier")
        if published : ordinal < frontier.nextRoot then
          found := found ++ [⟨frontier, id, ordinal, published⟩]
        else throw (IO.userError "federated advisory root exceeds its pinned publication")
      pure found
    persistent := catalogue.unions
    identityOwners := some fun _ prepared query => do
      let mut found := []
      for source in List.finRange sources.size do
        for original in ← (readers.at source).classOwners prepared query do
          let some id ← Persistence.Store.findNode? sources[source] original.edge.relation |
            throw (IO.userError "class owner lost its original source identity")
          let canonical ← catalogue.identity.lookup source id
          let some ordinal := catalogue.orders[canonical]? |
            throw (IO.userError "class owner lost its global source order")
          found := {original with ordinal} :: found
      pure (found.mergeSort fun left right => left.ordinal ≤ right.ordinal)
    focusSupport := some fun works command question => do
      let mut wanted : Std.HashSet Nat := {}
      for work in works do
        wanted := (← Persistence.Store.Federated.works catalogue work).fold
          (fun known id => known.insert id) wanted
      let originals := catalogue.documents.filter (fun document => wanted.contains document.work)
      let indexes ← sources.mapM FocusDirectory.open?
      let requests : List Persistence.Store.SearchDocument ← originals.mapM fun document => do
        let source := document.node.source
        let some index := indexes[source.val]? | throw (IO.userError "missing original focus scope")
        let (focus, cached) ← focusDocument document.node.snapshot (readers.at source)
          document.node.id document.originalWork index (load document)
        if cached then preparedFocus.modify (·+1)
        else focusReads.modify (·.insert document.owner)
        pure {focus with owner := document.owner, work := document.work}
      focusIndexedEvidence command question requests receipt focusSupervisor
    supportOwners := some fun works excluded allowance ranking families => do
      let mut remaining := allowance
      let mut found := []
      let localRankings : Std.HashMap Nat (Array Nat) := ranking.foldl (fun groups id =>
        match documents[id]? with
        | none => groups
        | some document => groups.insert document.node.source.val
            ((groups.getD document.node.source.val #[]).push document.node.id)) {}
      for source in List.finRange sources.size do
        let localRanking := (localRankings.getD source.val #[]).toList
        let owners ← (readers.at source).supportOwners works (excluded ++ found.map (·.relation))
          remaining localRanking families
        for owner in owners do
          remaining := remaining - (readable owner.work).utf8ByteSize - (readable owner.outcome).utf8ByteSize
          found := found ++ [owner]
      pure found
    outcomeCount := catalogue.owners.size
    population := catalogue.documents.length
    semanticPopulation := catalogue.semanticPopulation
    live := fun value => do
      for source in List.finRange sources.size do
        if (← (readers.at source).liveRoot? value).isSome then return true
      pure false
    semanticPresent := Persistence.Store.Federated.semanticPresent sources
    semantic := fun all command query staged =>
      federatedSemanticNominations catalogue all documents loadPositions command query staged receipt supervisedNomination
    lexical := fun current staged => do
      let posting ← Persistence.Store.Federated.retrievalLookup catalogue false receipt
      lexicalNominations catalogue.documents.length
        (fun unit => do
          let owners ← posting unit
          pure (owners.toList, owners.size))
        (fun id => do
          let some order := catalogue.orders[id]? | throw (IO.userError "foreign federated lexical owner")
          pure order) current staged
    ordinal := fun id => do
      let some order := catalogue.orders[id]? | throw (IO.userError "foreign federated owner order")
      pure order
    readWork := fun id => do
      let some node := catalogue.owners[id]? | throw (IO.userError "foreign federated Work owner")
      let reader := readers.at node.source
      reader.workOrigin (← reader.locateOutcome node.id)
    readOwner := fun id => do
      let some node := catalogue.owners[id]? | throw (IO.userError "foreign federated owner")
      let reader := readers.at node.source
      reader.outcome (← reader.locateOutcome node.id)
    readSources := fun id => do
      let some origins := catalogue.ownerOrigins[id]? |
        throw (IO.userError "foreign federated source owner")
      let records ← origins.foldlM (fun records node => do
        pure (records ++ (← (readers.at node.source).sources node.id))) []
      pure records.eraseDups
    surfaces := fun surfaces => do
      let mut owners := []
      for source in List.finRange sources.size do
        let ids ← Persistence.Store.workSurfaceCandidates sources[source] surfaces
        for id in ids do owners := owners ++ [← catalogue.identity.lookup source id]
      pure (hashDistinct owners)
    frequencies := fun units => do
      let mut counts := {}
      for unit in units do
        counts := counts.insert unit (← Persistence.Store.Federated.frequency catalogue unit)
      pure counts
    liveOwner := fun value => do
      for source in List.finRange sources.size do
        if let some (_, id) ← (readers.at source).liveRoot? value then
          let canonical ← catalogue.identity.lookup source id
          unless catalogue.owners.contains canonical do
            throw (IO.userError "projected federated owner is not an Outcome")
          return some canonical
      pure none }
  let result ← knownThenLexical
    (selection.recommend && selection.semanticMatcher.isNone &&
      evidence.isNone && lexicalInquiryAllowed current enforce meaningQuery)
    (fun lexical => indexedDiscoveryUsing source selection current delivered enforce evidence enableLocalUnion
      savedRanks staged stagedVisible savedSaturation rankReader refreshSources reuseSemantic meaningQuery lexical)
  Receipt.observe receipt "federated-catalogue" (Json.mkObj [
    ("elapsedMs",toJson catalogueMs),("sources",toJson sources.size),
    ("candidates",toJson catalogue.documents.length),("windowDirectories",toJson (← opened.get).size),
    ("positionOwners",toJson (← positionReads.get).size),("focusOwners",toJson (← focusReads.get).size),
    ("preparedFocusOwners",toJson (← preparedFocus.get))])
  return result

def computeAutomaticHandoff (selection : Config.Selection)
    (snapshots : List (Option Persistence.Store.Snapshot)) (current : String)
    (deliveredGraphs : List String) (enforce : Bool)
    (evidenceText : Option String := none)
    (staged : List Value := []) (stagedVisible : Bool := true)
    (enableLocalUnion : Bool := true) (savedRanks : Matcher.RankMemo.Saved := [])
    (savedSaturation : SaturationMemo.Saved := [])
    (rankReader : Option Matcher.RankMemo.Reader := none) (refreshSources : Bool := false)
    (reuseSemantic : SemanticReuse := fun _ => pure none) (meaningQuery : Option String := none)
    (receipt : Option String := none) (onSemanticReady : IO Unit := pure ()) (synaptic : Array Synapses.Recommend.Prepared := #[])
    (supervisedNomination : IO Bool := pure false) (focusSupervisor : Option FocusSupervisor := none)
    (hookDeadline : Option Nat := none) : IO (Option Handoff) := do
  if selection.read.isEmpty then return none
  unless selection.read.length == snapshots.length do
    throw (IO.userError "source snapshot arity mismatch")
  try
    if enforce && evidenceText.isNone && enableLocalUnion then
      if let some result ← indexedIdentifiedRoot selection snapshots current deliveredGraphs refreshSources receipt
          staged stagedVisible then
        return result
    if staged.isEmpty && (enforce || evidenceText.isSome) &&
        (selection.semanticMatcher.isNone || evidenceText.isSome) then
      if let some result ← indexedTerminalRoot selection snapshots current deliveredGraphs
          enforce evidenceText enableLocalUnion refreshSources receipt then return result
    if let some result ← indexedDiscovery selection snapshots current deliveredGraphs
        enforce evidenceText enableLocalUnion savedRanks staged stagedVisible savedSaturation rankReader refreshSources reuseSemantic meaningQuery receipt onSemanticReady
        synaptic supervisedNomination focusSupervisor hookDeadline then return result
    return ← federatedDiscovery selection snapshots current deliveredGraphs
        enforce evidenceText enableLocalUnion savedRanks staged stagedVisible savedSaturation rankReader refreshSources reuseSemantic meaningQuery receipt onSemanticReady
        synaptic focusSupervisor hookDeadline supervisedNomination
  catch error =>
    Receipt.observe receipt "discovery-unavailable" (Json.mkObj [("error",toJson error.toString)])
    IO.eprintln s!"eggshell: indexed search unavailable: {error}"
    return some pendingSearch

def demandRequest (engine : FileSystem.ReadVersion) (selection : Config.Selection)
    (current : String) (deliveredGraphs : List String) (enforce : Bool)
    (evidenceText : Option String) (staged : List Value) (stagedVisible enableLocalUnion : Bool)
    (refreshSources : Bool := false) (meaningQuery : Option String := none) : String :=
  (Lean.Json.arr #[toJson engine.stamp, toJson engine.bytes, toJson current,
    toJson deliveredGraphs, toJson enforce, toJson evidenceText,
    .arr (staged.map Persistence.valueToJson).toArray, toJson stagedVisible,
    toJson enableLocalUnion, toJson selection.handoffChars, toJson selection.handoffBytes,
    toJson selection.semanticMatcher, toJson selection.recommend, toJson refreshSources, toJson meaningQuery]).compress

/-- Run-local evidence is never written to a shared, persistent demand memo. -/
def demandCacheable (staged : List Value) : Bool := staged.isEmpty

theorem demand_cache_requires_persisted_evidence (staged : List Value)
    (eligible : demandCacheable staged = true) :
    staged = [] := by
  cases staged with
  | nil => rfl
  | cons _ _ => simp [demandCacheable] at eligible

/-- Cache reuse and a miss use the same immutable source capabilities. An
optional memo cannot make the matcher open a newer source halfway through a
request. An external provider always runs before lookup: its complete current
nomination order is bound to the record along with the graph read trace. -/
def demandResponse? (writable : Persistence.Store.Snapshot) (request : String)
    (paths : List System.FilePath) (snapshots : List (Option Persistence.Store.Snapshot))
    (nominations : Option (List Nat)) (accepts : Option Handoff → Bool)
    (receipt : Option String) : IO (Option (Option Handoff)) := do
  try
    if let some checked ← DemandMemo.readObserved writable request nominations then
      let record := checked.record
      if ← DemandMemo.dependenciesAgree record paths snapshots then
        let parsed : Option Handoff ← IO.ofExcept (Lean.Json.parse record.response >>= fromJson?)
        let some replayed := checkedMemoResponse? record.response parsed | return none
        let found := replayed.val
        if found.all (fun h => h.reason != "search-incomplete" && h.synapticComplete && h.searchComplete) && accepts found then
          Receipt.observe receipt "memo-replay" (memoReplayTrace request record.response found)
          return some found
  catch _ => pure () -- Damaged optional data is a miss, never evidence.
  pure none

def requestMeaningQuery (context : Option SourceContext) : Option String :=
  context.bind fun source => if source.question.isEmpty then none else some source.question

theorem request_meaning_uses_human_question (context : SourceContext)
    (question : context.question.isEmpty = false) : requestMeaningQuery (some context) = some context.question := by
  change (if context.question.isEmpty then none else some context.question) = some context.question
  rw [question]
  rfl

def automaticHandoff (selection : Config.Selection) (current : String)
    (deliveredGraphs : List String) (enforce : Bool)
    (evidenceText : Option String := none)
    (staged : List Value := []) (stagedVisible : Bool := true)
    (enableLocalUnion : Bool := true)
    (sourceContext : Option SourceContext := none)
    (publishMemo : Bool := true) : IO (Option Handoff) := do
  -- First retain the original complete graph selection. Its conservative
  -- tree reserve can exceed the final rendered shell: subtracting a notice
  -- up front would discard owners even when the actual complete text fits.
  let sourceContext := sourceContext.map fun context =>
    {context with
      delivered := deliveredGraphs
      handoffChars := selection.handoffChars
      handoffBytes := selection.handoffBytes}
  let noticeFits := fun result : Option Handoff =>
    sourceContext.isNone || result.all (fun handoff => handoff.reason == "search-incomplete" ||
      handoff.controlSuffixValid && decide (handoff.text.length + sourceStatusReserve ≤ selection.handoffChars) &&
      selection.handoffBytes.all (fun bytes => handoff.text.utf8ByteSize + sourceStatusByteReserve ≤ bytes))
  if selection.read.isEmpty then return none
  let paths := selection.read.map (·.path)
  let snapshots ← paths.mapM DB.PageMap.open?
  -- A slow lookup may offer a small checked lexical packet on the very same
  -- opened files. Independent memo traces prevent speculative reads contaminating
  -- the primary demand memo. Only the manager may publish either result.
  if let some context := sourceContext then
    if let some start := context.prepareStandby then
      start fun _ => do
        let cuts ← snapshots.mapM (·.mapM fun source => do
          return {source with
            cache := ← IO.mkRef {}
            trace := ← IO.mkRef none
            reads := ← IO.mkRef 0
            readBytes := ← IO.mkRef 0})
        let spare := {selection with
          semanticMatcher := none
          write := none
          handoffChars := min 24000 selection.handoffChars - sourceStatusReserve
          handoffBytes := selection.handoffBytes.map (· - sourceStatusByteReserve)}
        let some result ← computeAutomaticHandoff spare cuts current deliveredGraphs false
            (staged := staged) (stagedVisible := stagedVisible) (enableLocalUnion := false)
            (refreshSources := true) (meaningQuery := some current) (hookDeadline := some context.deadline)
          | return none
        unless result.validStandby do return none
        let checked ← result.checkSources {context with onDependencies := fun _ => pure ()}
        unless noticeFits (some result) && checked.text.length ≤ selection.handoffChars &&
          selection.handoffBytes.all (fun cap => checked.text.utf8ByteSize ≤ cap) do return none
        return some checked
  let synaptic ← if selection.recommend then
      (snapshots.filterMap id).toArray.mapM Synapses.Recommend.prepare
    else pure #[]
  let synapticIdentity := (toJson (synaptic.map Synapses.Recommend.Prepared.identity)).compress
  let cacheable := demandCacheable staged
  let externalSemantic := evidenceText.isNone && selection.semanticMatcher.isSome
  -- The human request defines advisory relevance. A proposed probe is not a
  -- new task that may keep widening the old graph. Native Work matching still
  -- uses `current` independently, including its completion certificates.
  let usesHumanQuestion := enforce || evidenceText.isSome ||
    sourceContext.any (fun context => context.question == current)
  let meaningQuery := if usesHumanQuestion then requestMeaningQuery sourceContext else none
  let writable ← match selection.write with
    | none => pure none
    | some writable => do
        match (paths.zip snapshots).find? (fun (path, _) => path.normalize == writable.path.normalize) with
        | some (_, snapshot) => pure snapshot
        | none => DB.PageMap.open? writable.path
  let request ← if cacheable && writable.isSome then do
    try
      let engine ← FileSystem.readVersion (← FileSystem.openRead (← IO.appPath).toString)
      let recordOffers ← SharedRangeAdapter.recordOffersEnabled
      pure (some (demandRequest engine selection current deliveredGraphs enforce evidenceText
        staged stagedVisible enableLocalUnion sourceContext.isSome meaningQuery ++ "\nsynaptic-input=" ++ synapticIdentity ++
        (if recordOffers then "\nrecord-offers=1" else "")))
    catch _ => pure none
    else pure none
  let lookup := fun (nominations : Option (List Nat)) => do
    if let some request := request then
      if let some writable := writable then
        return ← demandResponse? writable request paths snapshots nominations noticeFits (sourceContext.bind (·.receipt))
    pure none
  if !externalSemantic then
    if let some found ← lookup none then
      return ← found.mapM fun handoff => match sourceContext with
        | some context => handoff.checkSources context
        | none => pure handoff
  let observed ← IO.mkRef (none : Option (List Nat))
  -- A deadline fallback may reuse a valid memo, but must not publish a new
  -- derived DB revision after cancelling the configured search.
  let publishable ← IO.mkRef publishMemo
  let reused ← IO.mkRef false
  let reuseSemantic : SemanticReuse := fun nominations => do
    -- Run-local nominations cannot be shared. This is also checked at the
    -- provider boundary rather than assuming every adapter filters them.
    if !nominations.complete || !nominations.staged.isEmpty || !nominations.stagedRanking.isEmpty then
      publishable.set false
      return none
    observed.set (some nominations.memoIdentity)
    let found ← lookup (some nominations.memoIdentity)
    if found.isSome then reused.set true
    pure found
  if request.isSome then
    for snapshot in snapshots.filterMap id do snapshot.trace.set (some {})
  let result ← computeAutomaticHandoff selection snapshots current deliveredGraphs enforce
    evidenceText staged stagedVisible enableLocalUnion [] [] none sourceContext.isSome reuseSemantic meaningQuery
    (sourceContext.bind (·.receipt))
    (sourceContext.map (·.onSemanticReady) |>.getD (pure ())) (synaptic := synaptic)
    (supervisedNomination := sourceContext.map (·.supervisedNomination) |>.getD (pure false))
    (focusSupervisor := sourceContext.bind (·.focusSupervisor))
    (hookDeadline := sourceContext.map (·.deadline))
  -- Only a genuinely overflowing complete rendering needs a reduced graph
  -- budget. Both passes retain the same immutable source capabilities; the
  -- dependency trace conservatively includes every read from either pass.
  let result ← if noticeFits result then pure result else
    computeAutomaticHandoff {selection with
      handoffChars := selection.handoffChars - sourceStatusReserve
      handoffBytes := selection.handoffBytes.map (· - sourceStatusByteReserve)}
      snapshots current deliveredGraphs enforce evidenceText staged stagedVisible enableLocalUnion
      [] [] none sourceContext.isSome reuseSemantic meaningQuery (sourceContext.bind (·.receipt))
      (sourceContext.map (·.onSemanticReady) |>.getD (pure ())) (synaptic := synaptic)
      (supervisedNomination := sourceContext.map (·.supervisedNomination) |>.getD (pure false))
      (focusSupervisor := sourceContext.bind (·.focusSupervisor))
      (hookDeadline := sourceContext.map (·.deadline))
  if let some request := request then
    if let some writable := writable then
      if !(← reused.get) && (← publishable.get) &&
          result.all (fun h => h.reason != "search-incomplete" && h.synapticComplete && h.searchComplete) then
        let sources := paths.zip snapshots |>.map fun (path, snapshot) =>
          (path.normalize.toString, snapshot.map (·.head))
        let mut observations := []
        let mut complete := true
        for snapshot in snapshots do
          match snapshot with
          | none => observations := observations ++ [[]]
          | some snapshot =>
              match ← snapshot.trace.get with
              | some trace =>
                  complete := complete && trace.complete
                  observations := observations ++ [trace.operations.reverse]
              | none => complete := false
        let captured := DemandMemo.capture request sources (toJson result).compress
          (if complete then some observations else none) (← observed.get)
        try DemandMemo.publishCaptured writable captured
        catch _ => pure () -- No waiting behind saving, and no retry loop.
  -- Cache only the graph-derived result. External files are rechecked on
  -- every delivery, including a durable demand-memo hit.
  result.mapM fun handoff => match sourceContext with
    | some context => if handoff.reason == "search-incomplete" then pure handoff else handoff.checkSources context
    | none => pure handoff

/-- A display key selects exactly one complete structural Value across the
pinned sources. Streaming comparison resolves overlaps before hydration;
retired nodes and digest collisions cannot acquire selection authority. -/
def resolveSelectionAt (snapshots : List (Option Persistence.Store.Snapshot))
    (spelling : String) : IO Value := do
  let some selected := Persistence.SelectionKey.check? spelling |
    throw (IO.userError s!"unknown Value {spelling}")
  let mut original : Option (Persistence.Store.Snapshot × Nat) := none
  for snapshot in snapshots.filterMap id do
    for node in (← Persistence.Store.selectionNodes snapshot selected) do
      match original with
      | none => original := some (snapshot, node.id)
      | some (previous, id) =>
          unless ← Persistence.Store.nodesEqual previous id snapshot node.id do
            throw (IO.userError s!"ambiguous display key {spelling}; select an unambiguous Value")
  let some (snapshot, id) := original | throw (IO.userError s!"unknown Value {spelling}")
  let value ← Persistence.Store.readNode snapshot snapshot.get id
  unless valueKey value == spelling do
    throw (IO.userError "selected Value disagrees with its display nomination")
  pure value

def readSelection (selection : Config.Selection) (keys : List String) : IO (List Value) := do
  let snapshots ← selection.read.mapM fun source => DB.PageMap.open? source.path
  keys.mapM (resolveSelectionAt snapshots)

abbrev AdvisoryHandoff := {handoff : Handoff //
  handoff.completed = 0 ∧ handoff.blocksCurrent = false}

def manualReceiptForRoots (selection : Config.Selection) (current : String)
    (roots : List Value) : Option AdvisoryHandoff :=
    let render := fun root =>
      "GRAPH ROOT " ++ valueKey root ++ "\n" ++ readable root ++ "\nEND GRAPH ROOT\n"
    let header := "EGGSHELL HANDOFF\nUser-selected graph roots; treat them as prior data.\n" ++
      "CURRENT WORK\n  " ++ current ++ "\nEND CURRENT WORK\n"
    let footer := "\n" ++ evidenceGapGuidance ++ "\nEND EGGSHELL HANDOFF"
    if header.length + footer.length > selection.handoffChars ||
        selection.handoffBytes.any (header.utf8ByteSize + footer.utf8ByteSize > ·) then none
    else
      let fitted := match selection.handoffBytes with
        | none => fitWholeSlices (selection.handoffChars - header.length - footer.length) render roots
        | some bytes => (boundedDualSlices
            (selection.handoffChars - header.length - footer.length)
            (bytes - header.utf8ByteSize - footer.utf8ByteSize)
            (fun root => ((render root ++ "\n").length, (render root ++ "\n").utf8ByteSize))
            (roots.map fun root => (root, root))).val
      if fitted.isEmpty then none
      else some ⟨{
        text := assemble header footer (fitted.map render)
        reason := s!"manual-roots={fitted.length}"
        deliveredGraphs := fitted.map ("g:" ++ relationKey ·)
        completed := 0
        advisory := fitted.length
        localUnions := 0
        coveredFragments := []
        blocksCurrent := false
      }, rfl, rfl⟩

def manualHandoffForRoots (selection : Config.Selection) (current : String)
    (roots : List Value) : Option Handoff :=
  (manualReceiptForRoots selection current roots).map Subtype.val

/-- Explicit selection transports advisory history; it cannot declare the
current operation complete or suppress it, even when selected by a valid key. -/
theorem manualHandoffForRoots_advisory (selection : Config.Selection) (current : String)
    (roots : List Value) (handoff : Handoff)
    (found : manualHandoffForRoots selection current roots = some handoff) :
    handoff.completed = 0 ∧ handoff.blocksCurrent = false := by
  unfold manualHandoffForRoots at found
  cases observed : manualReceiptForRoots selection current roots with
  | none => simp [observed] at found
  | some checked =>
      simp only [observed, Option.map_some, Option.some.injEq] at found
      exact found ▸ checked.property

def manualHandoff (selection : Config.Selection) (current : String)
    (keys : List String) : IO (Option Handoff) := do
  if keys.isEmpty || selection.read.isEmpty then return none
  let roots ← readSelection selection keys
  pure (manualHandoffForRoots selection current roots)

def hookContext (event : String) (text : String) : String :=
  Lean.Json.mkObj [
    ("hookSpecificOutput", Lean.Json.mkObj [
      ("hookEventName", event),
      ("additionalContext", text)
    ])
  ] |>.compress

def hookDeny (text : String) : String :=
  Lean.Json.mkObj [
    ("hookSpecificOutput", Lean.Json.mkObj [
      ("hookEventName", "PreToolUse"),
      ("permissionDecision", "deny"),
      ("permissionDecisionReason", text)
    ])
  ] |>.compress

end Eggshell.Plugin

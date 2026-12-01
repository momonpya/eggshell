module

public import Eggshell.ProjectedSelection
public import Eggshell.WorkQuotient
public import Std.Data.TreeMap.Lemmas
public import Std.Data.HashMap.Lemmas

@[expose] public section
namespace Eggshell.Matcher.ReferenceDiscovery
open Match QuotientBuilder Std

def resolveM [Monad m] (read : α → m OutcomeEdge) : ProjectedOwner α → m OutcomeEdge
  | .original source => read source
  | .derived work outcome source => do
      let edge ← read source
      pure (edge.project work (outcome.resolve edge.outcome id))

theorem resolveM_pure [Monad m] [LawfulMonad m] (interpret : α → OutcomeEdge)
    (owner : ProjectedOwner α) :
    resolveM (m := m) (fun source => pure (interpret source)) owner =
      pure (owner.resolve interpret) := by
  cases owner <;> simp [resolveM, ProjectedOwner.resolve]

/-- A pass owns only source references, Work topology and current admissions.
Outcome payloads cannot be restored through this frame's API. -/
structure Frame (owner : Type) where
  owners : List (ProjectedOwner owner)
  all : List AllEdge
  rows : List (ProjectedMatch (ProjectedOwner owner))

structure IndexedFrame (owner : Type) extends Frame owner where
  classes : ProjectedSelection.ClassificationIndex (ProjectedOwner owner)

def Frame.topology (frame : Frame α) : WorkGraph := {all := frame.all}

def IndexedFrame.topology (frame : IndexedFrame α) : WorkGraph :=
  frame.toFrame.topology

def Frame.resident (interpret : α → OutcomeEdge) (frame : Frame α) : WorkGraph :=
  {outcomes := frame.owners.map (ProjectedOwner.resolve interpret), all := frame.all}

def IndexedFrame.resident (interpret : α → OutcomeEdge)
    (frame : IndexedFrame α) : WorkGraph :=
  frame.toFrame.resident interpret

def assembleM [Monad m] (sameOwner : α → α → m Bool)
    (sameOutcome : α → Value → m Bool) (owners : List (ProjectedOwner α))
    (all : List AllEdge) (rows : List (ProjectedMatch (ProjectedOwner α))) : m (Frame α) := do
  let retained ← ProjectionGraph.ownersM (ProjectionGraph.sameM sameOwner sameOutcome) owners rows
  pure ⟨retained, all, rows⟩

/-- Reference-native assembly uses a hash only to choose the equality bucket.
`sameM` remains the authority for identity, and the retained handles preserve
the reference algorithm's first-occurrence order. -/
def assembleIndexedM [Monad m] (key : ProjectedOwner α → m UInt64)
    (sameOwner : α → α → m Bool) (sameOutcome : α → Value → m Bool)
    (owners : List (ProjectedOwner α)) (all : List AllEdge)
    (rows : List (ProjectedMatch (ProjectedOwner α))) : m (IndexedFrame α) := do
  let retained ← ProjectionGraph.ownersIndexedM key
    (ProjectionGraph.sameM sameOwner sameOutcome) owners rows
  let classes ← ProjectedSelection.ClassificationIndex.buildM key rows
  pure {toFrame := ⟨retained, all, rows⟩, classes}

/-- With the production empty base, indexed assembly is exactly the complete
linear assembly for every hash function, including total collision. -/
theorem assembleIndexedM_empty_reference (interpret : α → OutcomeEdge)
    (original : ∀ owner, ProjectionGraph.Original (interpret owner))
    (key : Value → UInt64) (all : List AllEdge)
    (rows : List (ProjectedMatch (ProjectedOwner α))) :
    ((assembleIndexedM (m := Id)
      (fun owner => pure (key (owner.resolve interpret).relation))
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      (fun owner value => pure (value == (interpret owner).outcome)) [] all rows).run).toFrame =
    (assembleM (m := Id)
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      (fun owner value => pure (value == (interpret owner).outcome)) [] all rows).run := by
  have comparison : ProjectionGraph.sameM (m := Id)
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      (fun owner value => pure (value == (interpret owner).outcome)) =
      (fun left right => pure
        ((left.resolve interpret).relation == (right.resolve interpret).relation)) := by
    funext left right
    exact ProjectionGraph.sameM_reference interpret original left right
  unfold assembleIndexedM assembleM
  simp only [Id.run_bind, Id.run_pure, comparison]
  rw [ProjectionGraph.ownersIndexedM_empty_reference
    (fun owner => (owner.resolve interpret).relation) key rows]

def Frame.view? (ownerWork : α → Value) (frame : Frame α) (unions : List UnionEdge) :
    Option RunView := do
  if !(frame.owners.all (fun owner => AtomQuotient.isAtom (owner.workWith ownerWork)) &&
      WorkQuotient.atomWork frame.topology &&
      unions.all (fun edge => AtomQuotient.isAtom edge.left && AtomQuotient.isAtom edge.right)) then
    none
  else WorkQuotient.make? frame.topology [] [] unions

def IndexedFrame.view? (ownerWork : α → Value) (frame : IndexedFrame α)
    (unions : List UnionEdge) : Option RunView :=
  frame.toFrame.view? ownerWork unions

def Frame.frontierM [Monad m] (ownerWork : α → Value)
    (size : ProjectedOwner α → m Nat) (same : ProjectedOwner α → ProjectedOwner α → m Bool)
    (frame : Frame α) (view : RunView) (root : Value) : m (List Value) :=
  ProjectedSelection.frontierM (ProjectedOwner.workWith ownerWork) size same
    frame.owners frame.all frame.rows view.quotient.toEquality root

def Frame.selectM [Monad m] (ownerWork : α → Value)
    (size : ProjectedOwner α → m Nat) (same : ProjectedOwner α → ProjectedOwner α → m Bool)
    (frame : Frame α) (view : RunView) (root : Value) : m (Selection (ProjectedOwner α) AllEdge) :=
  ProjectedSelection.selectM (ProjectedOwner.workWith ownerWork) size same
    frame.owners frame.all frame.rows view.quotient.toEquality root

def IndexedFrame.frontierM [Monad m] (ownerWork : α → Value)
    (ownerKey : ProjectedOwner α → m UInt64)
    (size : ProjectedOwner α → m Nat) (same : ProjectedOwner α → ProjectedOwner α → m Bool)
    (frame : IndexedFrame α) (view : RunView) (root : Value) : m (List Value) :=
  ProjectedSelection.indexedFrontierM (ProjectedOwner.workWith ownerWork)
    ownerKey size same frame.owners frame.all frame.classes view.quotient.toEquality root

def IndexedFrame.selectM [Monad m] (ownerWork : α → Value)
    (ownerKey : ProjectedOwner α → m UInt64)
    (size : ProjectedOwner α → m Nat) (same : ProjectedOwner α → ProjectedOwner α → m Bool)
    (frame : IndexedFrame α) (view : RunView) (root : Value) :
    m (Selection (ProjectedOwner α) AllEdge) :=
  ProjectedSelection.indexedSelectM (ProjectedOwner.workWith ownerWork)
    ownerKey size same frame.owners frame.all frame.classes view.quotient.toEquality root

theorem assemble_reference (interpret : α → OutcomeEdge)
    (original : ∀ owner, ProjectionGraph.Original (interpret owner))
    (owners : List (ProjectedOwner α)) (all : List AllEdge)
    (rows : List (ProjectedMatch (ProjectedOwner α))) :
    ((assembleM (m := Id)
      (fun a b => pure ((interpret a).relation == (interpret b).relation))
      (fun owner value => pure (value == (interpret owner).outcome)) owners all rows).run).resident interpret =
      graphFromProjections {outcomes := owners.map (ProjectedOwner.resolve interpret), all}
        (rows.map (ProjectedMatch.mapOwner (ProjectedOwner.resolve interpret))) :=
  ProjectionGraph.planned_graph_reference interpret original owners rows all

theorem Frame.frontier_reference (frame : Frame α) (interpret : α → OutcomeEdge)
    (ownerWork : α → Value) (workExact : ∀ owner, ownerWork owner = (interpret owner).work)
    (size : ProjectedOwner α → Nat)
    (sizeExact : ∀ owner, size owner = (owner.resolve interpret).structuralSize)
    (view : RunView) (root : Value) :
    (frame.frontierM (m := Id) ownerWork (fun owner => pure (size owner))
      (fun a b => pure ((a.resolve interpret).relation == (b.resolve interpret).relation)) view root).run =
      Extract.Frontier.run (frame.resident interpret) view.quotient.toEquality
        (OutcomePolicy.admitted ((frame.rows.map
          (ProjectedMatch.mapOwner (ProjectedOwner.resolve interpret))).map ProjectedMatch.admission)) root :=
  ProjectedSelection.frontierM_reference (ProjectedOwner.resolve interpret) _
    (ProjectedOwner.workWith_exact interpret ownerWork workExact) size sizeExact
    frame.owners frame.all frame.rows view.quotient.toEquality root

theorem Frame.selection_reference (frame : Frame α) (interpret : α → OutcomeEdge)
    (ownerWork : α → Value) (workExact : ∀ owner, ownerWork owner = (interpret owner).work)
    (size : ProjectedOwner α → Nat)
    (sizeExact : ∀ owner, size owner = (owner.resolve interpret).structuralSize)
    (view : RunView) (root : Value) :
    ((frame.selectM (m := Id) ownerWork (fun owner => pure (size owner))
      (fun a b => pure ((a.resolve interpret).relation == (b.resolve interpret).relation)) view root).run).mapEdges
        (ProjectedOwner.resolve interpret) id =
      (Extract.selectCertified (frame.resident interpret) view.quotient.toEquality
        (OutcomePolicy.admitted ((frame.rows.map
          (ProjectedMatch.mapOwner (ProjectedOwner.resolve interpret))).map ProjectedMatch.admission)) root).val :=
  ProjectedSelection.selectM_reference (ProjectedOwner.resolve interpret) _
    (ProjectedOwner.workWith_exact interpret ownerWork workExact) size sizeExact
    frame.owners frame.all frame.rows view.quotient.toEquality root

/-- The same checked saturation kernel as the resident adapter. No fallback
can reconstruct a graph or silently substitute a different selection rule. -/
def runM [Monad m] (sameOwner : α → α → m Bool) (sameOutcome : α → Value → m Bool)
    (ownerWork : α → Value) (ownerSize outcomeSize : α → m Nat)
    (owners : List (ProjectedOwner α)) (gate : SourcePolicy α)
    (current : String) (enableLocalUnion : Bool)
    (project : List (Match α) → m (List (ProjectedMatch (ProjectedOwner α))))
    (findMatches : RunView → List Value → m (List (Match α)))
    (finish : Frame α → RunView → Value → Nat → gate.Checked → m β)
    (remainingFuel : _root_.Unit → m Nat) (baseAll : List AllEdge := []) : m (Option β) :=
  DeferredIteration.start none
    (fun resume state => discoveryStepCoreM sameOwner (.text current) current enableLocalUnion gate
      (fun all hits => do
        assembleM sameOwner sameOutcome owners (all ++ baseAll.filter gate.acceptsAll) (← project hits))
      (fun frame unions _ => frame.view? ownerWork unions) Frame.topology
      (Frame.frontierM ownerWork (ProjectedOwner.structuralSizeM ownerSize outcomeSize)
        (ProjectionGraph.sameM sameOwner sameOutcome))
      findMatches finish resume state)
    remainingFuel {accumulated := gate.check []}

/-- A streamed pass keeps the already deduplicated discovery state and the
distinct Local Unions produced by this pass.  Raw pass matches never coexist
as a resident list. -/
structure StreamPass (gate : SourcePolicy α) where
  accumulated : gate.Checked
  proposed : List UnionEdge := []

namespace RecentMatches

/-- A retained reference carries its source-policy witness with it. This lets
the indexed accumulator materialize a `Checked` value without re-running or
trusting a later source decision. -/
abbrev Admitted (α : Type) (gate : SourcePolicy α) :=
  {hit : Match α // gate.accepts hit.edge = true ∧
    (gate.certifies hit.edge = false → hit.retrieved = true)}

abbrev Stamped (α : Type) (gate : SourcePolicy α) := Nat × Admitted α gate

/-- One live entry per complete Match identity. Hash buckets bound expensive
owner comparisons; the ordered tree preserves the reference algorithm's
newest-first replacement order without retaining overwritten matches. -/
structure State (α : Type) (gate : SourcePolicy α) where
  buckets : Std.HashMap UInt64 (List (Stamped α gate)) := {}
  ordered : Std.TreeMap Nat (Admitted α gate) := {}
  next : Nat := 0

def State.hits (state : State α gate) : List (Match α) :=
  state.ordered.toList.reverse.map (fun entry => entry.2.val)

def State.checked (state : State α gate) : gate.Checked := {
  hits := state.hits
  valid := by
    intro hit member
    obtain ⟨entry, _, same⟩ := List.mem_map.mp member
    subst hit
    exact entry.2.property }

theorem State.hits_valid (state : State α gate) : gate.Valid state.hits :=
  state.checked.valid

private theorem erase_toList (tree : TreeMap Nat β) (stamp : Nat) :
    (tree.erase stamp).toList =
      tree.toList.filter (fun entry => entry.1 != stamp) := by
  have leftNodup : (tree.erase stamp).toList.Nodup :=
    (tree.erase stamp).distinct_keys_toList.imp
      (fun h same => h (compare_eq_iff_eq.mpr (congrArg Prod.fst same)))
  have rightNodup : (tree.toList.filter (fun entry => entry.1 != stamp)).Nodup :=
    (tree.distinct_keys_toList.imp
      (fun h same => h (compare_eq_iff_eq.mpr (congrArg Prod.fst same)))).filter _
  have perm : (tree.erase stamp).toList.Perm
      (tree.toList.filter (fun entry => entry.1 != stamp)) :=
    (List.perm_ext_iff_of_nodup leftNodup rightNodup).2 (by
      intro entry
      rcases entry with ⟨key, value⟩
      simp only [TreeMap.mem_toList_iff_getElem?_eq_some, List.mem_filter]
      rw [TreeMap.getElem?_erase]
      simp only [compare_eq_iff_eq]
      by_cases same : stamp = key
      · simp [same]
      · simp [same, Ne.symm same])
  apply List.Perm.eq_of_pairwise
    (le := fun a b : Nat × β => compare a.1 b.1 = .lt)
    (fun a b _ _ ab ba => by
      simp only [Nat.compare_eq_lt] at ab ba
      omega)
    (tree.erase stamp).ordered_keys_toList
    (tree.ordered_keys_toList.filter _)
    perm

private theorem eraseMany_toList (tree : TreeMap Nat β) (stamps : List Nat) :
    (stamps.foldl (fun current stamp => current.erase stamp) tree).toList =
      stamps.foldl (fun rows stamp =>
        rows.filter (fun entry => entry.1 != stamp)) tree.toList := by
  induction stamps generalizing tree with
  | nil => rfl
  | cons stamp rest ih =>
    simp only [List.foldl_cons]
    rw [ih, erase_toList]

private theorem foldFilters_eq (rows : List (Nat × β)) (stamps : List Nat) :
    stamps.foldl (fun rows stamp =>
      rows.filter (fun entry => entry.1 != stamp)) rows =
      rows.filter (fun entry => !stamps.contains entry.1) := by
  induction stamps generalizing rows with
  | nil =>
    change rows = rows.filter (fun _ => true)
    symm
    apply List.filter_eq_self.mpr
    intro entry member
    rfl
  | cons stamp rest ih =>
    simp only [List.foldl_cons, ih, List.contains_cons, Bool.not_or]
    rw [List.filter_filter]
    apply List.filter_congr
    intro entry member
    rw [bne_comm]
    rw [Bool.and_comm]
    congr 1
    exact bne_comm

private theorem eraseMany_toList_filter (tree : TreeMap Nat β) (stamps : List Nat) :
    (stamps.foldl (fun current stamp => current.erase stamp) tree).toList =
      tree.toList.filter (fun entry => !stamps.contains entry.1) := by
  rw [eraseMany_toList, foldFilters_eq]

private theorem insertFresh_toList (tree : TreeMap Nat β) (stamp : Nat) (value : β)
    (fresh : ∀ entry ∈ tree.toList, entry.1 < stamp) :
    (tree.insert stamp value).toList = tree.toList ++ [(stamp, value)] := by
  have absentDecide :
      tree.toList.filter (fun entry => decide (¬ (stamp == entry.1) = true)) =
        tree.toList := by
    apply List.filter_eq_self.mpr
    intro entry member
    simp only [decide_eq_true_eq]
    intro equal
    have same : stamp = entry.1 := beq_iff_eq.mp equal
    have earlier := fresh entry member
    omega
  have perm : (tree.insert stamp value).toList.Perm
      (tree.toList ++ [(stamp, value)]) := by
    exact (TreeMap.toList_insert_perm.trans (by rw [absentDecide]; exact
      (List.perm_append_singleton (stamp, value) tree.toList).symm))
  apply List.Perm.eq_of_pairwise
    (le := fun a b : Nat × β => compare a.1 b.1 = .lt)
    (fun a b _ _ ab ba => by
      simp only [Nat.compare_eq_lt] at ab ba
      omega)
    (tree.insert stamp value).ordered_keys_toList
    (by
      simp only [List.pairwise_append, List.pairwise_singleton]
      exact ⟨tree.ordered_keys_toList, True.intro, by
        intro left leftMem right rightMem
        simp only [List.mem_singleton] at rightMem
        subst right
        simpa only [Nat.compare_eq_lt] using fresh left leftMem⟩)
    perm

private theorem treeEntry_eq_of_key_eq (tree : TreeMap Nat β)
    (left right : Nat × β) (leftMem : left ∈ tree.toList)
    (rightMem : right ∈ tree.toList) (same : left.1 = right.1) : left = right := by
  rcases left with ⟨leftKey, leftValue⟩
  rcases right with ⟨rightKey, rightValue⟩
  simp only at same
  subst rightKey
  have leftFound := TreeMap.mem_toList_iff_getElem?_eq_some.mp leftMem
  have rightFound := TreeMap.mem_toList_iff_getElem?_eq_some.mp rightMem
  rw [leftFound] at rightFound
  injection rightFound with values
  simp [values]

/-- Remove every exactly equal live entry from one hash bucket. Multiple
matches can share a hash; only `sameMatchWithM` authorizes replacement. -/
def pruneM [Monad m] (sameOwner : α → α → m Bool)
    (incoming : Admitted α gate) : List (Stamped α gate) →
    m (List Nat × List (Stamped α gate))
  | [] => pure ([], [])
  | entry :: rest => do
      let equal ← sameMatchWithM sameOwner incoming.val entry.2.val
      let (removed, kept) ← pruneM sameOwner incoming rest
      if equal then pure (entry.1 :: removed, kept)
      else pure (removed, entry :: kept)

/-- The bucket kernel removes exactly the resident reference algorithm's
equal matches and keeps every collision in its original bucket order. -/
theorem pruneM_resident (incoming : Admitted OutcomeEdge gate)
    (bucket : List (Stamped OutcomeEdge gate)) :
    let result := (pruneM (m := Id)
      (fun a b : OutcomeEdge => pure (a.relation == b.relation)) incoming bucket).run
    result.1 = (bucket.filter fun entry => sameMatch incoming.val entry.2.val).map (·.1) ∧
      result.2 = bucket.filter fun entry => !sameMatch incoming.val entry.2.val := by
  induction bucket with
  | nil => simp [pruneM]
  | cons entry rest ih =>
    dsimp only at ih
    simp only [pruneM, sameMatchWithM_resident, Id.run_bind, Id.run_pure]
    rw [ih.1, ih.2]
    cases equal : sameMatch incoming.val entry.2.val <;> simp [equal]

def sameBy (sameOwner : α → α → Bool) (left right : Match α) : Bool :=
  (sameMatchWithM (m := Id) (fun a b => pure (sameOwner a b)) left right).run

theorem pruneM_pure (sameOwner : α → α → Bool)
    (incoming : Admitted α gate) (bucket : List (Stamped α gate)) :
    let result := (pruneM (m := Id) (fun a b => pure (sameOwner a b))
      incoming bucket).run
    result.1 = (bucket.filter fun entry => sameBy sameOwner incoming.val entry.2.val).map (·.1) ∧
      result.2 = bucket.filter fun entry => !sameBy sameOwner incoming.val entry.2.val := by
  induction bucket with
  | nil => simp [pruneM]
  | cons entry rest ih =>
    dsimp only at ih
    simp only [sameBy] at ih ⊢
    simp only [pruneM, Id.run_bind]
    rw [ih.1, ih.2]
    cases equal : (sameMatchWithM (m := Id)
      (fun a b => pure (sameOwner a b)) incoming.val entry.2.val).run <;> simp [equal]

/-- Upsert is bounded by one collision bucket plus logarithmic order edits.
An overwrite erases its old timestamp before publishing the new one, so state
size is proportional to live identities rather than cumulative discoveries. -/
def State.insertM [Monad m] (key : Match α → m UInt64)
    (sameOwner : α → α → m Bool) (state : State α gate)
    (incoming : Admitted α gate) : m (State α gate) := do
  let hash ← key incoming.val
  let bucket := state.buckets[hash]?.getD []
  let (removed, kept) ← pruneM sameOwner incoming bucket
  let ordered := removed.foldl (fun tree stamp => tree.erase stamp) state.ordered
  let stamp := state.next
  pure {
    buckets := state.buckets.insert hash ((stamp, incoming) :: kept)
    ordered := ordered.insert stamp incoming
    next := stamp + 1 }

/-- `Ready` is the complete semantic contract of the two physical indices:
every hash bucket is exactly the corresponding slice of the ordered live set,
and `next` is fresh. It rules out both lost entries and stale duplicates. -/
def State.Ready (key : Match α → UInt64) (state : State α gate) : Prop :=
  (∀ hash entry,
    entry ∈ state.buckets[hash]?.getD [] ↔
      entry ∈ state.ordered.toList ∧ key entry.2.val = hash) ∧
  ∀ entry ∈ state.ordered.toList, entry.1 < state.next

theorem State.empty_ready (key : Match α → UInt64) :
    ({} : State α gate).Ready key := by
  constructor
  · intro hash entry
    change entry ∈ (∅ : HashMap UInt64 (List (Stamped α gate)))[hash]?.getD [] ↔
      entry ∈ (∅ : TreeMap Nat (Admitted α gate)).toList ∧ key entry.2.val = hash
    rw [HashMap.getElem?_empty]
    simp only [Option.getD_none, List.not_mem_nil, false_iff, not_and]
    intro member
    have found := TreeMap.mem_toList_iff_getElem?_eq_some.mp member
    rw [TreeMap.getElem?_emptyc] at found
    contradiction
  · intro entry member
    change entry ∈ [] at member
    simp at member

theorem removed_mem_iff (key : Match α → UInt64)
    (sameOwner : α → α → Bool) (state : State α gate)
    (incoming : Admitted α gate) (ready : state.Ready key)
    (keySame : ∀ old, sameBy sameOwner incoming.val old = true →
      key incoming.val = key old)
    (entry : Stamped α gate) (member : entry ∈ state.ordered.toList) :
    let hash := key incoming.val
    let result := (pruneM (m := Id) (fun a b => pure (sameOwner a b)) incoming
      (state.buckets[hash]?.getD [])).run
    entry.1 ∈ result.1 ↔ sameBy sameOwner incoming.val entry.2.val = true := by
  dsimp only
  rw [(pruneM_pure sameOwner incoming
    (state.buckets[key incoming.val]?.getD [])).1]
  simp only [List.mem_map]
  constructor
  · rintro ⟨old, oldMember, stamp⟩
    obtain ⟨oldBucket, oldSame⟩ := List.mem_filter.mp oldMember
    have oldOrdered := (ready.1 (key incoming.val) old).mp oldBucket |>.1
    have equal := treeEntry_eq_of_key_eq state.ordered old entry oldOrdered member stamp
    simpa [equal] using oldSame
  · intro same
    have bucket : entry ∈ state.buckets[key incoming.val]?.getD [] :=
      (ready.1 (key incoming.val) entry).mpr ⟨member, (keySame entry.2.val same).symm⟩
    exact ⟨entry, List.mem_filter.mpr ⟨bucket, same⟩, rfl⟩

theorem State.insertM_ordered_reference (key : Match α → UInt64)
    (sameOwner : α → α → Bool) (state : State α gate)
    (incoming : Admitted α gate) (ready : state.Ready key)
    (keySame : ∀ old, sameBy sameOwner incoming.val old = true →
      key incoming.val = key old) :
    let result := (state.insertM (m := Id) (fun matched => pure (key matched))
      (fun a b => pure (sameOwner a b)) incoming).run
    result.ordered.toList =
      state.ordered.toList.filter
        (fun entry => !sameBy sameOwner incoming.val entry.2.val) ++
        [(state.next, incoming)] := by
  let hash := key incoming.val
  let bucket := state.buckets[hash]?.getD []
  let pruned := (pruneM (m := Id) (fun a b => pure (sameOwner a b))
    incoming bucket).run
  let erased := pruned.1.foldl (fun tree stamp => tree.erase stamp) state.ordered
  have erasedRows : erased.toList =
      state.ordered.toList.filter (fun entry => !pruned.1.contains entry.1) := by
    exact eraseMany_toList_filter state.ordered pruned.1
  have fresh : ∀ entry ∈ erased.toList, entry.1 < state.next := by
    intro entry member
    rw [erasedRows] at member
    exact ready.2 entry (List.mem_filter.mp member).1
  have inserted := insertFresh_toList erased state.next incoming fresh
  unfold State.insertM
  simp only [Id.run_bind, Id.run_pure]
  change (erased.insert state.next incoming).toList = _
  rw [inserted, erasedRows]
  congr 1
  apply List.filter_congr
  intro entry member
  congr 1
  apply Bool.eq_iff_iff.mpr
  simpa only [List.contains_iff_mem] using
    (removed_mem_iff key sameOwner state incoming ready keySame entry member)

theorem State.insertM_hits_reference (key : Match α → UInt64)
    (sameOwner : α → α → Bool) (state : State α gate)
    (incoming : Admitted α gate) (ready : state.Ready key)
    (keySame : ∀ old, sameBy sameOwner incoming.val old = true →
      key incoming.val = key old) :
    let result := (state.insertM (m := Id) (fun matched => pure (key matched))
      (fun a b => pure (sameOwner a b)) incoming).run
    result.hits = incoming.val :: state.hits.filter
      (fun old => !sameBy sameOwner incoming.val old) := by
  have ordered := state.insertM_ordered_reference key sameOwner incoming ready keySame
  unfold State.hits
  dsimp only at ordered ⊢
  rw [ordered]
  simp only [List.reverse_append, List.reverse_singleton, List.map_append,
    List.map_cons, List.map_nil]
  change incoming.val :: _ = incoming.val :: _
  congr 1
  simp only [List.map_reverse]
  rw [List.filter_reverse, List.filter_map]
  rfl

theorem State.insertM_upsert_reference (key : Match α → UInt64)
    (sameOwner : α → α → Bool) (state : State α gate)
    (incoming : Admitted α gate) (ready : state.Ready key)
    (keySame : ∀ old, sameBy sameOwner incoming.val old = true →
      key incoming.val = key old) :
    let result := (state.insertM (m := Id) (fun matched => pure (key matched))
      (fun a b => pure (sameOwner a b)) incoming).run
    result.hits = (upsertMatchWithM (m := Id)
      (fun a b => pure (sameOwner a b)) state.hits incoming.val).run.val := by
  dsimp only
  rw [state.insertM_hits_reference key sameOwner incoming ready keySame]
  unfold upsertMatchWithM
  simp only [Id.run_bind, Id.run_pure]
  congr 1
  have retained := MatchRetention.keepM_pure (m := Id)
    (fun existing => !sameBy sameOwner incoming.val existing) state.hits
  have ran := congrArg Id.run retained
  change state.hits.filter (fun old => !sameBy sameOwner incoming.val old) =
    (MatchRetention.keepM (m := Id)
      (fun existing => pure (!sameBy sameOwner incoming.val existing)) state.hits).run.val
  simpa [sameBy] using ran.symm

theorem State.insertM_ready (key : Match α → UInt64)
    (sameOwner : α → α → Bool) (state : State α gate)
    (incoming : Admitted α gate) (ready : state.Ready key)
    (keySame : ∀ old, sameBy sameOwner incoming.val old = true →
      key incoming.val = key old) :
    let result := (state.insertM (m := Id) (fun matched => pure (key matched))
      (fun a b => pure (sameOwner a b)) incoming).run
    result.Ready key := by
  let hash := key incoming.val
  let bucket := state.buckets[hash]?.getD []
  let pruned := (pruneM (m := Id) (fun a b => pure (sameOwner a b))
    incoming bucket).run
  let erased := pruned.1.foldl (fun tree stamp => tree.erase stamp) state.ordered
  let result : State α gate := {
    buckets := state.buckets.insert hash ((state.next, incoming) :: pruned.2)
    ordered := erased.insert state.next incoming
    next := state.next + 1 }
  have resultShape :
      (state.insertM (m := Id) (fun matched => pure (key matched))
        (fun a b => pure (sameOwner a b)) incoming).run = result := rfl
  have orderedRows : result.ordered.toList =
      state.ordered.toList.filter
        (fun entry => !sameBy sameOwner incoming.val entry.2.val) ++
        [(state.next, incoming)] := by
    rw [← resultShape]
    exact state.insertM_ordered_reference key sameOwner incoming ready keySame
  have keptRows : pruned.2 = bucket.filter
      (fun entry => !sameBy sameOwner incoming.val entry.2.val) :=
    (pruneM_pure sameOwner incoming bucket).2
  rw [resultShape]
  constructor
  · intro query entry
    change entry ∈ (state.buckets.insert hash
      ((state.next, incoming) :: pruned.2))[query]?.getD [] ↔
      entry ∈ result.ordered.toList ∧ key entry.2.val = query
    rw [orderedRows]
    by_cases sameQuery : hash = query
    · subst query
      rw [HashMap.getElem?_insert_self]
      simp only [Option.getD_some, List.mem_cons, List.mem_append, List.mem_filter]
      rw [keptRows]
      simp only [List.mem_filter]
      constructor
      · intro selected
        rcases selected with new | old
        · subst entry
          exact ⟨Or.inr (Or.inl rfl), rfl⟩
        · obtain ⟨oldBucket, distinct⟩ := old
          have oldReady := (ready.1 hash entry).mp oldBucket
          exact ⟨Or.inl ⟨oldReady.1, distinct⟩, oldReady.2⟩
      · rintro ⟨ordered, hashed⟩
        rcases ordered with old | new
        · exact Or.inr ⟨(ready.1 hash entry).mpr ⟨old.1, hashed⟩, old.2⟩
        · rcases new with new | impossible
          · subst entry
            exact Or.inl rfl
          · simp at impossible
    · rw [HashMap.getElem?_insert]
      have different : (hash == query) = false :=
        beq_eq_false_iff_ne.mpr sameQuery
      rw [different]
      simp only [Option.getD]
      constructor
      · intro oldBucket
        have oldReady := (ready.1 query entry).mp oldBucket
        have distinct : sameBy sameOwner incoming.val entry.2.val = false := by
          cases value : sameBy sameOwner incoming.val entry.2.val
          · rfl
          · exact False.elim (sameQuery ((keySame entry.2.val value).trans oldReady.2))
        exact ⟨List.mem_append.mpr (Or.inl
          (List.mem_filter.mpr ⟨oldReady.1, by simp [distinct]⟩)), oldReady.2⟩
      · rintro ⟨ordered, hashed⟩
        rcases List.mem_append.mp ordered with old | new
        · exact (ready.1 query entry).mpr ⟨(List.mem_filter.mp old).1, hashed⟩
        · have newEq : entry = (state.next, incoming) := by simpa using new
          subst entry
          change hash = query at hashed
          exact False.elim (sameQuery hashed)
  · intro entry member
    change entry.1 < state.next + 1
    rw [orderedRows] at member
    rcases List.mem_append.mp member with old | new
    · have earlier := ready.2 entry (List.mem_filter.mp old).1
      omega
    · simp only [List.mem_singleton] at new
      subst entry
      omega

/-- A previously unseen identity can add at most one live row. This bound is
about resident state, independent of how many raw discoveries were streamed. -/
theorem State.insertM_live_count_le_succ (key : Match α → UInt64)
    (sameOwner : α → α → Bool) (state : State α gate)
    (incoming : Admitted α gate) (ready : state.Ready key)
    (keySame : ∀ old, sameBy sameOwner incoming.val old = true →
      key incoming.val = key old) :
    let result := (state.insertM (m := Id) (fun matched => pure (key matched))
      (fun a b => pure (sameOwner a b)) incoming).run
    result.ordered.size ≤ state.ordered.size + 1 := by
  dsimp only
  have rows := state.insertM_ordered_reference key sameOwner incoming ready keySame
  dsimp only at rows
  rw [← TreeMap.length_toList, rows, List.length_append, List.length_singleton]
  simpa only [TreeMap.length_toList] using
    (Nat.add_le_add_right (List.length_filter_le
      (fun entry => !sameBy sameOwner incoming.val entry.2.val)
      state.ordered.toList) 1)

/-- Replacing an existing identity does not increase the resident live set.
Together with `insertM_ready`, repeated refreshes cannot accumulate stale rows. -/
theorem State.insertM_replacement_does_not_grow (key : Match α → UInt64)
    (sameOwner : α → α → Bool) (state : State α gate)
    (incoming : Admitted α gate) (ready : state.Ready key)
    (keySame : ∀ old, sameBy sameOwner incoming.val old = true →
      key incoming.val = key old)
    (replaces : ∃ old ∈ state.hits,
      sameBy sameOwner incoming.val old = true) :
    let result := (state.insertM (m := Id) (fun matched => pure (key matched))
      (fun a b => pure (sameOwner a b)) incoming).run
    result.ordered.size ≤ state.ordered.size := by
  dsimp only
  have rows := state.insertM_ordered_reference key sameOwner incoming ready keySame
  dsimp only at rows
  obtain ⟨old, oldMember, same⟩ := replaces
  unfold State.hits at oldMember
  obtain ⟨entry, reverseMember, equal⟩ := List.mem_map.mp oldMember
  subst old
  have member : entry ∈ state.ordered.toList := List.mem_reverse.mp reverseMember
  have shorter :
      (state.ordered.toList.filter
        (fun row => !sameBy sameOwner incoming.val row.2.val)).length <
        state.ordered.toList.length := by
    apply List.length_filter_lt_length_iff_exists.mpr
    exact ⟨entry, member, by simp [same]⟩
  rw [← TreeMap.length_toList, rows, List.length_append, List.length_singleton]
  rw [← TreeMap.length_toList]
  omega

def residentKey (matched : Match) : UInt64 :=
  matched.dedupHash (ValueHash.value matched.edge.relation)

theorem residentKey_same (incoming old : Match)
    (same : sameBy (fun a b : OutcomeEdge => a.relation == b.relation)
      incoming old = true) :
    residentKey incoming = residentKey old := by
  apply Match.dedupHash_same incoming old
  simpa [sameBy, sameMatchWithM_resident] using same

/-- One resident insertion simultaneously preserves the physical index
contract and returns exactly the old complete-list upsert result. Starting
from `empty_ready`, this theorem composes over every streamed update. -/
theorem State.insertM_resident_reference (state : State OutcomeEdge gate)
    (incoming : Admitted OutcomeEdge gate) (ready : state.Ready residentKey) :
    let result := (state.insertM (m := Id) (fun matched => pure (residentKey matched))
      (fun a b : OutcomeEdge => pure (a.relation == b.relation)) incoming).run
    result.Ready residentKey ∧ result.hits = upsertMatch state.hits incoming.val := by
  dsimp only
  constructor
  · exact state.insertM_ready residentKey
      (fun a b : OutcomeEdge => a.relation == b.relation) incoming ready
      (fun old same => residentKey_same incoming.val old same)
  · rw [state.insertM_upsert_reference residentKey
      (fun a b : OutcomeEdge => a.relation == b.relation) incoming ready
      (fun old same => residentKey_same incoming.val old same)]
    rfl

def State.mergeCheckedM [Monad m] (key : Match α → m UInt64)
    (sameOwner : α → α → m Bool) (state : State α gate)
    (checked : gate.Checked) : m (State α gate) :=
  checked.hits.attach.foldlM (fun current hit =>
    current.insertM key sameOwner ⟨hit.val, checked.valid hit.val hit.property⟩) state

@[simp] theorem State.empty_hits (gate : SourcePolicy α) :
    ({} : State α gate).hits = [] := rfl

end RecentMatches

def ingestM [Monad m] (sameOwner : α → α → m Bool) (gate : SourcePolicy α)
    (enableLocalUnion : Bool) (view : RunView) (inquiry : Value)
    (source : DemandSolver.Stream m (Match α)) (before : gate.Checked) :
    m (StreamPass gate) :=
  source.foldAll ⟨before, []⟩ fun state raw => do
    let checked := gate.checkPass enableLocalUnion [raw]
    let accumulated ← state.accumulated.mergeWithM sameOwner checked
    let proposed := if enableLocalUnion then
      extendLocalUnions view inquiry state.proposed checked.hits
    else state.proposed
    pure ⟨accumulated, proposed⟩

theorem ingest_empty [Monad m] (sameOwner : α → α → m Bool)
    (gate : SourcePolicy α) (enableLocalUnion : Bool) (view : RunView)
    (inquiry : Value) (before : gate.Checked) :
    ingestM sameOwner gate enableLocalUnion view inquiry
      (DemandSolver.Stream.ofList []) before = pure ⟨before, []⟩ := by
  simp [ingestM, DemandSolver.Stream.foldAll, DemandSolver.Stream.ofList]

theorem ingest_single [Monad m] [LawfulMonad m] (sameOwner : α → α → m Bool)
    (gate : SourcePolicy α) (enableLocalUnion : Bool) (view : RunView)
    (inquiry : Value) (before : gate.Checked) (raw : Match α) :
    ingestM sameOwner gate enableLocalUnion view inquiry
      (DemandSolver.Stream.ofList [raw]) before = (do
        let checked := gate.checkPass enableLocalUnion [raw]
        let accumulated ← before.mergeWithM sameOwner checked
        let proposed := if enableLocalUnion then
          extendLocalUnions view inquiry [] checked.hits else []
        pure ⟨accumulated, proposed⟩) := by
  simp [ingestM, DemandSolver.Stream.foldAll, DemandSolver.Stream.ofList]

structure IndexedStreamPass (α : Type) (gate : SourcePolicy α) where
  accumulated : RecentMatches.State α gate
  proposed : List UnionEdge := []

structure IndexedStreamState (α : Type) (gate : SourcePolicy α) where
  passes : Nat := 0
  localUnions : List UnionEdge := []
  runAll : List AllEdge := []
  accumulated : RecentMatches.State α gate := {}

def ingestIndexedM [Monad m] (matchKey : Match α → m UInt64)
    (sameOwner : α → α → m Bool) (gate : SourcePolicy α)
    (enableLocalUnion : Bool) (view : RunView) (inquiry : Value)
    (source : DemandSolver.Stream m (Match α))
    (before : RecentMatches.State α gate) : m (IndexedStreamPass α gate) :=
  source.foldAll ⟨before, []⟩ fun state raw => do
    let checked := gate.checkPass enableLocalUnion [raw]
    let accumulated ← state.accumulated.mergeCheckedM matchKey sameOwner checked
    let proposed := if enableLocalUnion then
      extendLocalUnions view inquiry state.proposed checked.hits
    else state.proposed
    pure ⟨accumulated, proposed⟩

@[simp] theorem ingestIndexed_empty [Monad m] (matchKey : Match α → m UInt64)
    (sameOwner : α → α → m Bool) (gate : SourcePolicy α)
    (enableLocalUnion : Bool) (view : RunView) (inquiry : Value)
    (before : RecentMatches.State α gate) :
    ingestIndexedM matchKey sameOwner gate enableLocalUnion view inquiry
      (DemandSolver.Stream.ofList []) before = pure ⟨before, []⟩ := by
  simp [ingestIndexedM, DemandSolver.Stream.foldAll, DemandSolver.Stream.ofList]

/-- Production streamed discovery retains one live Match per exact identity.
The ordered index materializes only the current live set at graph boundaries;
overwritten results cannot accumulate across saturation passes. -/
def discoveryStepIndexedM [Monad m]
    (matchKey : Match α → m UInt64) (sameOwner : α → α → m Bool)
    (inquiry : Value) (currentText : String) (enableLocalUnion : Bool)
    (gate : SourcePolicy α)
    (assemble : List AllEdge → List (Match α) → m frame)
    (makeView : frame → List UnionEdge → List AllEdge → Option RunView)
    (graphOf : frame → WorkGraph)
    (demand : frame → RunView → Value → m (List Value))
    (findMatches : RunView → List Value → DemandSolver.Stream m (Match α))
    (finish : frame → RunView → Value → Nat → gate.Checked → m β)
    (resume : IndexedStreamState α gate → m (Option β))
    (state : IndexedStreamState α gate) : m (Option β) := do
  let current := Value.text currentText
  let ⟨passes, localUnions, runAll, accumulated⟩ := state
  let checked := accumulated.checked
  let frame ← assemble runAll checked.hits
  let graph := graphOf frame
  let some view := makeView frame localUnions runAll | return none
  let demanded ← demand frame view current
  let matchable := demanded.filter fun task =>
    !HandoffRemainder.isValue task && freshDemand current runAll task
  let pass ← ingestIndexedM matchKey sameOwner gate enableLocalUnion view inquiry
    (findMatches view matchable) accumulated
  let accumulated := pass.accumulated
  let checked := accumulated.checked
  if !pass.proposed.isEmpty then
    resume ⟨passes + 1, localUnions ++ pass.proposed, runAll, accumulated⟩
  else
    let proposedAll := (rootContinuation? graph view.quotient.toEquality
      current currentText checked.hits).toList
    let bridges := proposedAll.filter (fun edge => edge.children.length > 1)
    let nextRunAll := addContinuations runAll bridges
    let newAll := nextRunAll.length != runAll.length
    if newAll then
      resume ⟨passes + 1, localUnions, nextRunAll, accumulated⟩
    else
      let finalRunAll := addContinuations runAll proposedAll
      let finalFrame ← assemble finalRunAll checked.hits
      let some finalView := makeView finalFrame localUnions finalRunAll | return none
      some <$> finish finalFrame finalView current passes checked

/-- Reference-native discovery consumes routed Matches as they are produced.
The persistent route remains the candidate universe; only admitted,
deduplicated Matches survive into the next saturation state. -/
def discoveryStepStreamM [Monad m]
    (sameOwner : α → α → m Bool) (inquiry : Value)
    (currentText : String) (enableLocalUnion : Bool) (gate : SourcePolicy α)
    (assemble : List AllEdge → List (Match α) → m frame)
    (makeView : frame → List UnionEdge → List AllEdge → Option RunView)
    (graphOf : frame → WorkGraph)
    (demand : frame → RunView → Value → m (List Value))
    (findMatches : RunView → List Value → DemandSolver.Stream m (Match α))
    (finish : frame → RunView → Value → Nat → gate.Checked → m β)
    (resume : DiscoveryState gate → m (Option β))
    (state : DiscoveryState gate) : m (Option β) := do
  let current := Value.text currentText
  let ⟨passes, localUnions, runAll, accumulated⟩ := state
  let frame ← assemble runAll accumulated.hits
  let graph := graphOf frame
  let some view := makeView frame localUnions runAll | return none
  let demanded ← demand frame view current
  let matchable := demanded.filter fun task =>
    !HandoffRemainder.isValue task && freshDemand current runAll task
  let pass ← ingestM sameOwner gate enableLocalUnion view inquiry
    (findMatches view matchable) accumulated
  let accumulated := pass.accumulated
  if !pass.proposed.isEmpty then
    resume ⟨passes + 1, localUnions ++ pass.proposed, runAll, accumulated⟩
  else
    let proposedAll := (rootContinuation? graph view.quotient.toEquality
      current currentText accumulated.hits).toList
    let bridges := proposedAll.filter (fun edge => edge.children.length > 1)
    let nextRunAll := addContinuations runAll bridges
    let newAll := nextRunAll.length != runAll.length
    if newAll then
      resume ⟨passes + 1, localUnions, nextRunAll, accumulated⟩
    else
      let finalRunAll := addContinuations runAll proposedAll
      let finalFrame ← assemble finalRunAll accumulated.hits
      let some finalView := makeView finalFrame localUnions finalRunAll | return none
      some <$> finish finalFrame finalView current passes accumulated

def runStreamM [Monad m] (sameOwner : α → α → m Bool)
    (sameOutcome : α → Value → m Bool) (ownerKey : ProjectedOwner α → m UInt64)
    (matchKey : Match α → m UInt64) (ownerWork : α → Value)
    (ownerSize outcomeSize : α → m Nat) (owners : List (ProjectedOwner α))
    (gate : SourcePolicy α) (current : String) (enableLocalUnion : Bool)
    (project : List (Match α) → m (List (ProjectedMatch (ProjectedOwner α))))
    (findMatches : RunView → List Value → DemandSolver.Stream m (Match α))
    (finish : IndexedFrame α → RunView → Value → Nat → gate.Checked → m β)
    (remainingFuel : _root_.Unit → m Nat) (baseAll : List AllEdge := []) :
    m (Option β) :=
  DeferredIteration.start none
    (fun resume state => discoveryStepIndexedM matchKey sameOwner (.text current)
      current enableLocalUnion gate
      (fun all hits => do
        assembleIndexedM ownerKey sameOwner sameOutcome owners
          (all ++ baseAll.filter gate.acceptsAll) (← project hits))
      (fun frame unions _ => frame.view? ownerWork unions) IndexedFrame.topology
      (IndexedFrame.frontierM ownerWork ownerKey
        (ProjectedOwner.structuralSizeM ownerSize outcomeSize)
        (ProjectionGraph.sameM sameOwner sameOutcome))
      findMatches finish resume state)
    remainingFuel ({} : IndexedStreamState α gate)

theorem topology_continuation (frame : Frame α) (interpret : α → OutcomeEdge)
    (equality : Equality) (current : Value) (currentText : String) (hits : List (Match β)) :
    rootContinuation? frame.topology equality current currentText hits =
      rootContinuation? (frame.resident interpret) equality current currentText hits := rfl

theorem view_reference (frame : Frame α) (interpret : α → OutcomeEdge)
    (ownerWork : α → Value) (workExact : ∀ owner, ownerWork owner = (interpret owner).work)
    (roots : List Value) (unions : List UnionEdge)
    (atoms : WorkQuotient.Atoms (frame.resident interpret)) (endpoints : AtomQuotient.AtomEdges unions) :
    (frame.view? ownerWork unions).map (fun view => {view with graph := frame.resident interpret}) =
      WorkQuotient.make? (frame.resident interpret) roots [] unions := by
  have works : frame.owners.all (fun owner => AtomQuotient.isAtom (owner.workWith ownerWork)) = true := by
    apply List.all_eq_true.mpr
    intro owner member
    rw [ProjectedOwner.workWith_exact interpret ownerWork workExact]
    exact atoms.1 _ (List.mem_map.mpr ⟨owner, member, rfl⟩)
  have all : WorkQuotient.atomWork frame.topology = true :=
    (WorkQuotient.atomWork_exact _).mpr ⟨by simp [Frame.topology], atoms.2⟩
  have edges : unions.all (fun edge => AtomQuotient.isAtom edge.left && AtomQuotient.isAtom edge.right) = true := by
    simpa [AtomQuotient.AtomEdges, List.all_eq_true] using endpoints
  simp only [Frame.view?, works, all, edges, Bool.and_self, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
  exact WorkQuotient.make_without_outcomes (frame.resident interpret) roots unions atoms endpoints

end Eggshell.Matcher.ReferenceDiscovery

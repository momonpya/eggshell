module

public import Eggshell.Util.Deadline
public import Eggshell.Retrieval.DiscoveryCounters
public import Eggshell.Graph.WorkInference
public import Eggshell.Graph.WorkClassLookup
public import Eggshell.Retrieval.LexicalReads
public import Eggshell.Codex.Receipt
public import Eggshell.Retrieval.InquiryIndex

public import Std.Data.HashSet.Lemmas
public import Std.Data.TreeMap.Lemmas
public import Eggshell.Codex.PluginModel
public import Eggshell.Retrieval.ExactMemo
public import Eggshell.Retrieval.PairDecisions
public import Eggshell.Retrieval.IndexedCharacters
public import Eggshell.Retrieval.ScalarWidthIndex
public import Eggshell.Retrieval.BoundedRowSearch
public import Eggshell.Retrieval.BudgetPlan
public import Eggshell.Retrieval.SharedCoverage
public import Eggshell.Retrieval.VerifiedWinnerCoverage
public import Eggshell.Retrieval.Source.CanonicalSourceRecords
public import Eggshell.Retrieval.ClosedCoverage
public import Eggshell.Retrieval.FocusWindows
public import Eggshell.Retrieval.Source.FocusDirectory
public import Eggshell.Retrieval.SourceWindow
public import Eggshell.Retrieval.AdvisoryFrontier
public import Eggshell.Retrieval.Vector.SemanticMatcher
public import Eggshell.Retrieval.Vector.KeyedSearchClient
public import Eggshell.Retrieval.OwnerProjection
public import Eggshell.DB.GeometryMemo
public import Eggshell.Retrieval.SaturationMemo
public import Eggshell.Retrieval.DiscoveryMemo
public import Eggshell.DB.DemandMemo
public import Eggshell.Retrieval.Vector.FederatedSearch
public import Eggshell.Retrieval.DeliveryPacket
public import Eggshell.Retrieval.InteriorEvidence
public import Eggshell.Graph.CompletedAuthority
public import Eggshell.Retrieval.Synapses.SynapseTransport
public import Eggshell.Retrieval.ConsumerAliasRows
public import Eggshell.Retrieval.Synapses.SynapseBundles
public import Eggshell.Retrieval.ObservedBlockOffers
public import Eggshell.Retrieval.Source.CanonicalSourceDelivery
public import Eggshell.Retrieval.RetrievalIndex

public import Eggshell.Retrieval.QueryLiterals

@[expose] public section

namespace Eggshell.Plugin
open Lean

/-- Diagnostic component for the actual chosen extraction. This does not
certify matcher admission, sparse child-role provenance or local-Union ancestry. -/
def discoverySelectionReport (discovery : Matcher.Discovery) :=
  SelectionDependency.report? discovery.view.graph discovery.view.quotient.toEquality
    discovery.policy discovery.current (Matcher.extraction discovery).selection

theorem discovery_selection_report_exists (discovery : Matcher.Discovery) :
    (discoverySelectionReport discovery).isSome = true := by
  simp [discoverySelectionReport, SelectionDependency.report?, Matcher.extraction_sound]

structure Selected where
  applicability : Applicability
  matched : Matcher.Match
  provenance : List SourceEvidence.Record := [SourceEvidence.unverified]

/--
A control connection must be intrinsic Local Union over an independently
observed Work child. Retrieval and parent-turn similarity can transport context,
but never control a native operation.
-/
def Selected.localConnection (selected : Selected) : Bool :=
  !selected.matched.retrieved && selected.matched.work.subwork &&
    selected.matched.work.fragmentIdentity

/-- Only a completed local connection may prevent native Work from running. -/
def Selected.blocks (selected : Selected) : Bool :=
  decide (selected.applicability = .completed) && selected.localConnection

theorem Selected.block_requires_completed
    {selected : Selected} (blocks : selected.blocks = true) :
    selected.applicability = .completed := by
  simp [Selected.blocks] at blocks
  exact blocks.1

theorem Selected.block_requires_local_connection
    {selected : Selected} (blocks : selected.blocks = true) :
    selected.localConnection = true := by
  simp [Selected.blocks] at blocks
  exact blocks.2

theorem Selected.advisory_never_blocks
    {selected : Selected} (advisory : selected.applicability = .advisory) :
    selected.blocks = false := by
  simp [Selected.blocks, advisory]

theorem Selected.completed_local_connection_blocks
    {selected : Selected}
    (completed : selected.applicability = .completed)
    (connected : selected.localConnection = true) :
    selected.blocks = true := by
  simp [Selected.blocks, completed, connected]

/--
Transport the run-local Outcome selected by the kernel.  A whole Work keeps its
whole result; a fragment match carries only source bytes grounded in the durable
owner.  The projected edge cites that owner exactly.
-/
def Selected.handoffOutcome (selected : Selected) : Value :=
  selected.matched.projectionOutcome

theorem Selected.handoff_outcome_is_owned_or_grounded (selected : Selected) :
    selected.handoffOutcome = selected.matched.edge.outcome ∨
      ∃ context fragment,
        selected.matched.context = some context ∧
        context.outcomeFragment = some fragment ∧
        selected.handoffOutcome = fragment := by
  exact selected.matched.projectionOutcome_is_owned_or_grounded

/-- Native visibility suppresses bytes, never the graph's control judgment. -/
def Selected.needsTransport (selected : Selected) (staged : List Value)
    (stagedVisible : Bool) : Bool :=
  !stagedVisible || !staged.contains selected.matched.edge.relation

theorem Selected.staged_needs_no_transport
    {selected : Selected} {staged : List Value}
    (present : selected.matched.edge.relation ∈ staged) :
    selected.needsTransport staged true = false := by
  simp [Selected.needsTransport, present]

/-- Already transported historical evidence may acquire a new native control
connection without repeating its body. Native results already in this chat
need neither a body nor a connection echo unless another graph is transported. -/
def controlDeltaSelection (staged : List Value) (stagedVisible : Bool)
    (transportable checkpointed : List Selected) : List Selected :=
  if transportable.isEmpty then
    checkpointed.filter (fun selected => selected.needsTransport staged stagedVisible)
  else checkpointed

theorem control_delta_only_uses_checkpoints (staged : List Value) (stagedVisible : Bool)
    (transportable checkpointed : List Selected) (item : Selected)
    (present : item ∈ controlDeltaSelection staged stagedVisible transportable checkpointed) :
    item ∈ checkpointed := by
  unfold controlDeltaSelection at present
  split at present
  · exact (List.mem_filter.mp present).1
  · exact present

theorem control_delta_omits_staged_native_history (staged : List Value)
    (checkpointed : List Selected) (item : Selected)
    (present : item.matched.edge.relation ∈ staged) :
    item ∉ controlDeltaSelection staged true [] checkpointed := by
  simp [controlDeltaSelection, Selected.needsTransport, present]

def graphKey (selected : Selected) : String :=
  /-
  Transport identity is the durable owner plus its grounded Outcome projection.
  It deliberately excludes the current spelling of Work: rewording the same
  Demand must not resend evidence already present in native history.
  -/
  "g:" ++ relationKey selected.matched.edge.relation ++ ":" ++
    relationKey selected.handoffOutcome

/--
An Outcome owner produced by this Codex session is already present in native
history in full.  Unlike `graphKey`, this key intentionally covers every future
projection of that owner until compaction clears the session delivery state.
-/
def nativeHistoryKey (relation : Value) : String :=
  "h:" ++ relationKey relation

def graphVisibleInHistory (delivered : List String) (selected : Selected) : Bool :=
  delivered.contains (nativeHistoryKey selected.matched.edge.relation) ||
    delivered.contains (graphKey selected) ||
    delivered.contains ("g:" ++ relationKey selected.matched.edge.relation ++ ":" ++
      relationKey selected.matched.edge.outcome)

def selectedMatches (discovery : Matcher.Discovery) (extraction : Extraction) :
    List Selected :=
  let completed := extraction.selection.completedEdges.map (·.relation)
  let advisory := extraction.selection.advisoryEdges.map (·.relation)
  discovery.hits.filterMap fun matched =>
    if !matched.automatic then none else
    /-
    PostToolUse may reconnect a historical owner through bytes already present
    in the native result. The agent already has those bytes; transmitting the
    same Outcome again is not graph progress. PreToolUse and prompt matching do
    not set `alreadyVisible`, so work can still be erased before execution.
    -/
    if matched.context.any (·.alreadyVisible) then none else
    if completed.contains matched.projectedEdge.relation then
      some { applicability := .completed, matched }
    else if advisory.contains matched.projectedEdge.relation then
      some { applicability := .advisory, matched }
    else none

def Selected.sources (selected : Selected) : List SourceEvidence.Record :=
  selected.provenance

def sourceTable (selected : List Selected) : List SourceEvidence.Record :=
  selected.flatMap Selected.sources |>.eraseDups

theorem source_table_contains (selected : List Selected) (owner : Selected)
    (present : owner ∈ selected) (record : SourceEvidence.Record) (source : record ∈ owner.sources) :
    record ∈ sourceTable selected := by
  simp only [sourceTable, List.mem_eraseDups, List.mem_flatMap]
  exact ⟨owner, present, source⟩

/-- The worker brackets a local focus call; its manager independently enforces the cutoff. -/
structure FocusSupervisor where
  beginSearch : Nat → IO Unit
  endSearch : IO Unit

structure SourceContext where
  workspace : System.FilePath
  deadline : Nat
  /-- The user's scope ranks advisory data independently of native control. -/
  question : String := ""
  receipt : Option String := none
  targets : Option (List String) := none
  native : Bool := false
  delivered : List String := []
  handoffChars : Nat := 160000
  handoffBytes : Option Nat := none
  /-- Scheduling only: complete checked nominations are not a delivered body. -/
  onSemanticReady : IO Unit := pure ()
  /-- Schedule advisory fallback against the same opened source snapshots. -/
  prepareStandby : Option ((Unit → IO (Option Handoff)) → IO Unit) := none
  /-- True while the search worker's parent owns a bounded, unextended response window. -/
  supervisedNomination : IO Bool := pure false
  focusSupervisor : Option FocusSupervisor := none
  /-- Queue locators only; observation and indexing belong to the save worker. -/
  onDependencies : List SourceEvidence.File → IO Unit := fun _ => pure ()

def sourceApplicable (context : SourceContext) (records : List SourceEvidence.Record) : Bool :=
  (!context.native || records.all (·.closed)) &&
    ((context.targets.map (fun targets => SourceEvidence.targetAgreement targets records))
      |>.getD (!context.native))

theorem open_source_domain_cannot_complete_native (context : SourceContext)
    (records : List SourceEvidence.Record) (record : SourceEvidence.Record)
    (native : context.native = true) (present : record ∈ records) (openDomain : record.closed = false) :
    sourceApplicable context records = false := by
  have notClosed : records.all (·.closed) = false := by
    apply Bool.eq_false_iff.mpr
    intro allClosed
    have := List.all_eq_true.mp allClosed record present
    simp [openDomain] at this
  simp [sourceApplicable, native, notClosed]

structure CheckedSourceUse (table : List SourceEvidence.Record) (use : SourceUse)
    (ledger : SourceEvidence.Ledger) where
  available : List SourceEvidence.Record
  records : List SourceEvidence.Record
  restored : resolveSourceReferences? table use.references = some available
  selected : ∀ record ∈ records, record ∈ available
  authorization : SourceEvidence.Authorization records
  observed : authorization.ledger = ledger

/-- Receipts are independent observations of the same immutable result. All
dependencies in a chosen receipt must agree; an older receipt cannot revoke
a newer matching observation. Native control chooses a receipt that also
covers its own operation, rather than borrowing another result's receipt. -/
def checkSourceUse? (table : List SourceEvidence.Record) (use : SourceUse)
    (ledger : SourceEvidence.Ledger) (accept : List SourceEvidence.Record → Bool := fun _ => true) :
    Option (CheckedSourceUse table use ledger) :=
  match restored : resolveSourceReferences? table use.references with
  | none => none
  | some available => do
      let record ← available.attach.find? fun record =>
        SourceEvidence.recordAgrees ledger record.val && accept [record.val]
      let records := [record.val]
      match accepted : SourceEvidence.authorize? records ledger with
      | none => none
      | some authorization => some {
          available
          records
          restored
          selected := by
            intro source present
            simp only [records, List.mem_singleton] at present
            subst source
            exact record.property
          authorization
          observed := SourceEvidence.authorization_uses_observed_ledger _ _ _ accepted }

/-- Current observations may be reused as data across different requests.
Erasing a native operation additionally requires its own target coverage. -/
structure ApplicableSourceUse (table : List SourceEvidence.Record) (use : SourceUse)
    (context : SourceContext) (ledger : SourceEvidence.Ledger) where
  checked : CheckedSourceUse table use ledger
  applicable : sourceApplicable context checked.records = true

def checkApplicableSourceUse? (table : List SourceEvidence.Record) (use : SourceUse)
    (context : SourceContext) (ledger : SourceEvidence.Ledger) :
    Option (ApplicableSourceUse table use context ledger) := do
  let checked ← checkSourceUse? table use ledger (sourceApplicable context)
  if applicable : sourceApplicable context checked.records = true then
    some ⟨checked, applicable⟩ else none

theorem checked_source_use_retains_own_receipt
    (checked : CheckedSourceUse table use ledger) (record : SourceEvidence.Record)
    (present : record ∈ checked.records) :
    ∃ available, resolveSourceReferences? table use.references = some available ∧ record ∈ available :=
  ⟨checked.available, checked.restored, checked.selected record present⟩

/-- Adding expired or incomplete observations cannot deny reuse while this
result still owns a current, applicable receipt. -/
theorem current_receipt_suffices (table : List SourceEvidence.Record) (use : SourceUse)
    (ledger : SourceEvidence.Ledger) (accept : List SourceEvidence.Record → Bool)
    (available : List SourceEvidence.Record)
    (restored : resolveSourceReferences? table use.references = some available)
    (record : SourceEvidence.Record) (present : record ∈ available)
    (agrees : SourceEvidence.recordAgrees ledger record = true)
    (applicable : accept [record] = true) :
    (checkSourceUse? table use ledger accept).isSome = true := by
  have found : (available.attach.find? fun candidate =>
      SourceEvidence.recordAgrees ledger candidate.val && accept [candidate.val]).isSome = true := by
    apply List.find?_isSome.mpr
    exact ⟨⟨record, present⟩, by simp, by simp [agrees, applicable]⟩
  obtain ⟨chosen, selected⟩ := Option.isSome_iff_exists.mp found
  have foundPredicate := List.find?_some selected
  have candidateAgrees : (SourceEvidence.recordAgrees ledger chosen.val && accept [chosen.val]) = true :=
    foundPredicate
  have matching := Bool.and_eq_true_iff.mp candidateAgrees
  unfold checkSourceUse?
  split
  · rename_i missing
    simp [restored] at missing
  · rename_i candidates sameReferences
    have same : candidates = available := by
      rw [restored] at sameReferences
      exact Option.some.inj sameReferences.symm
    subst candidates
    simp only [selected]
    dsimp only [Bind.bind, Option.bind]
    split
    · rename_i denied
      have authorized : (SourceEvidence.authorize? [chosen.val] ledger).isSome = true := by
        simp [SourceEvidence.authorize?, matching.1]
      simp [denied] at authorized
    · rfl

theorem checked_source_use_has_current_dependencies
    (checked : CheckedSourceUse table use ledger)
    (record : SourceEvidence.Record) (present : record ∈ checked.records) :
    ∃ current, SourceEvidence.currentFiles? ledger record.files = some current ∧
      record.valid = true ∧ current = record.files := by
  have current := SourceEvidence.authorization_has_current_dependencies checked.authorization record present
  simpa [checked.observed] using current

/-- The stronger control witness retains both live dependencies and the
current operation's scope; a freshness label alone cannot supply it. -/
theorem applicable_source_use_has_current_dependencies
    (checked : ApplicableSourceUse table use context ledger)
    (record : SourceEvidence.Record) (present : record ∈ checked.checked.records) :
    (∃ current, SourceEvidence.currentFiles? ledger record.files = some current ∧
      record.valid = true ∧ current = record.files) ∧
      sourceApplicable context checked.checked.records = true :=
  ⟨checked_source_use_has_current_dependencies checked.checked record present, checked.applicable⟩

/-- A positive owner label requires every recorded use of that owner to pass
the observed file authorization. One checked sibling cannot certify an
unchecked result, and an empty dependency set cannot acquire this label. -/
structure CheckedOwnerSources (table : List SourceEvidence.Record) (uses : List SourceUse)
    (ledger : SourceEvidence.Ledger) : Type where
  nonempty : uses ≠ []
  checked : ∀ use ∈ uses, (checkSourceUse? table use ledger).isSome = true

def checkedOwnerSources? (table : List SourceEvidence.Record) (uses : List SourceUse)
    (ledger : SourceEvidence.Ledger) :
    Option (CheckedOwnerSources table uses ledger) :=
  if nonempty : uses ≠ [] then
    if checked : uses.all (fun use => (checkSourceUse? table use ledger).isSome) = true then
      some ⟨nonempty, List.all_eq_true.mp checked⟩ else none
  else none

theorem checked_owner_requires_every_dependency
    (owner : CheckedOwnerSources table uses ledger) (use : SourceUse)
    (present : use ∈ uses) :
    ∃ checked : CheckedSourceUse table use ledger,
      checkSourceUse? table use ledger = some checked :=
  Option.isSome_iff_exists.mp (owner.checked use present)

def ownerSourceUses (handoff : Handoff) (owner : String) : List SourceUse :=
  handoff.sourceUses.filter (·.owner == owner)

def ownerStatusHeader : String :=
  "SOURCE CHECKS BY GRAPH\nRecorded file state is checked separately for each original result; this does not certify a conclusion or a passing test.\n"

def ownerStatusFooter : String := "END SOURCE CHECKS BY GRAPH\n\n"

def sourceUseChanged (table : List SourceEvidence.Record) (use : SourceUse)
    (ledger : SourceEvidence.Ledger) : Bool :=
  (resolveSourceReferences? table use.references).any fun records => records.any fun record =>
    record.valid && (SourceEvidence.currentFiles? ledger record.files).any
      (fun current => decide (current ≠ record.files))

theorem changed_source_use_has_observed_difference (table : List SourceEvidence.Record)
    (use : SourceUse) (ledger : SourceEvidence.Ledger)
    (changed : sourceUseChanged table use ledger = true) :
    ∃ records, resolveSourceReferences? table use.references = some records ∧
      ∃ record ∈ records, record.valid = true ∧
        ∃ current, SourceEvidence.currentFiles? ledger record.files = some current ∧
          current ≠ record.files := by
  simpa [sourceUseChanged, Option.any_eq_true, List.any_eq_true] using changed

def ownerStatusLegend : String :=
  ownerStatusHeader ++ "Unchanged: reuse the recorded data. Changed: use as historical data only.\n"

def OwnerStatusFormat.header : OwnerStatusFormat → String
  | .full => ownerStatusHeader
  | .brief => ownerStatusLegend
  | .table => ownerStatusHeader ++ "= unchanged: reuse recorded data. ! changed: historical data only.\n"

def ownerStatusDescription (owner : String) (verified : Bool) (changed : Bool := false)
    (format : OwnerStatusFormat := .full) : String :=
  if format == .table then
    if verified then "= " ++ owner ++ "\n" else if changed then "! " ++ owner ++ "\n" else ""
  else if format == .brief then
    if verified then "  GRAPH " ++ owner ++ ": unchanged\n"
    else if changed then "  GRAPH " ++ owner ++ ": changed\n"
    else ""
  else if verified then
    "  GRAPH " ++ owner ++ ": recorded file dependencies unchanged in this workspace; reuse the observed data.\n"
  else if changed then
    "  GRAPH " ++ owner ++ ": recorded file dependencies changed; keep this earlier observation as history.\n"
  else ""

def describeOwnerSource (handoff : Handoff) (ledger : SourceEvidence.Ledger) (owner : String)
    (format : OwnerStatusFormat := .full) : String :=
  let uses := ownerSourceUses handoff owner
  ownerStatusDescription owner
    (checkedOwnerSources? handoff.sourceRecords uses ledger).isSome
    (uses.any (sourceUseChanged handoff.sourceRecords · ledger)) format

def sourceNoticeFor (handoff : Handoff) (ledger : SourceEvidence.Ledger)
    (workspace : System.FilePath) (context : ContextDelivery) : ContextDelivery :=
  let uses := ownerSourceUses handoff context.owner
  let records := uses.flatMap (fun use => (resolveSourceReferences? handoff.sourceRecords use.references).getD [])
  let observed := records.flatMap (·.files) |>.eraseDups |>.map fun file =>
    (file.relative, (ledger[file.relative]?).join)
  let text := describeOwnerSource handoff ledger context.owner
  let key := "f:source:" ++ context.owner ++ ":" ++ Blake3.hex (Blake3.digest
    "eggshell.source.owner.notice".toUTF8 [(toJson (records, observed)).compress.toUTF8,
      workspace.normalize.toString.toUTF8])
  {context with sourceNotice := text, sourceNoticeKey := if text.isEmpty then "" else key}

theorem source_notice_preserves_observed_body (handoff : Handoff) (ledger : SourceEvidence.Ledger)
    (workspace : System.FilePath) (context : ContextDelivery) :
    (sourceNoticeFor handoff ledger workspace context).fragments = context.fragments := rfl

/-- Reserve the larger checked/unchecked row before fitting source data.
The ledger may change the status, but cannot enlarge this structural shell. -/
def ownerStatusReserve (owners : List String) (format : OwnerStatusFormat := .full) : Nat × Nat :=
  let header := format.header
  let rows := owners.eraseDups.map fun owner =>
    let yes := ownerStatusDescription owner true false format
    let no := ownerStatusDescription owner false false format
    let changed := ownerStatusDescription owner false true format
    (max yes.length (max no.length changed.length),
      max yes.utf8ByteSize (max no.utf8ByteSize changed.utf8ByteSize))
  (header.length + ownerStatusFooter.length + (rows.map Prod.fst).sum,
    header.utf8ByteSize + ownerStatusFooter.utf8ByteSize + (rows.map Prod.snd).sum)

structure BoundedOwnerStatus (allowance bytes : Nat) where
  text : String
  bounded : text.length ≤ allowance
  bytesBounded : text.utf8ByteSize ≤ bytes

def renderOwnerSourceStatus (handoff : Handoff)
    (ledger : SourceEvidence.Ledger) (allowance : Nat) (bytes : Nat := allowance * 4) :
    BoundedOwnerStatus allowance bytes :=
  let header := handoff.ownerStatusFormat.header
  let footer := ownerStatusFooter
  if allowance < header.length + footer.length || bytes < header.utf8ByteSize + footer.utf8ByteSize
    then ⟨"", by simp, by simp⟩ else
    let owners := (handoff.sourceUses.map (·.owner)).eraseDups.map fun owner =>
      describeOwnerSource handoff ledger owner handoff.ownerStatusFormat
    let rows := (boundedDualSlices (allowance - header.length - footer.length)
      (bytes - header.utf8ByteSize - footer.utf8ByteSize)
      (fun (row : String) => (row.length, row.utf8ByteSize))
      (owners.map fun owner => (owner, owner))).val
    let text := if rows.isEmpty then "" else header ++ "".intercalate rows ++ footer
    if bounded : text.length ≤ allowance ∧ text.utf8ByteSize ≤ bytes
      then ⟨text, bounded.1, bounded.2⟩ else ⟨"", by simp, by simp⟩

theorem owner_source_status_within_budget (handoff : Handoff)
    (ledger : SourceEvidence.Ledger) (allowance : Nat) :
    (renderOwnerSourceStatus handoff ledger allowance).text.length ≤ allowance :=
  (renderOwnerSourceStatus handoff ledger allowance).bounded

theorem owner_source_status_within_byte_budget (handoff : Handoff)
    (ledger : SourceEvidence.Ledger) (allowance bytes : Nat) :
    (renderOwnerSourceStatus handoff ledger allowance bytes).text.utf8ByteSize ≤ bytes :=
  (renderOwnerSourceStatus handoff ledger allowance bytes).bytesBounded

structure SourceFrame (chars bytes : Nat) where
  text : String
  charsFit : text.length ≤ chars
  bytesFit : text.utf8ByteSize ≤ bytes

/-- Validate the complete frame, never just its evidence body. No clipping can
separate a displayed source relationship from its original data. -/
def sourceFrame? (chars bytes : Nat) (text : String) : Option (SourceFrame chars bytes) :=
  if fits : text.length ≤ chars ∧ text.utf8ByteSize ≤ bytes
    then some ⟨text, fits.1, fits.2⟩ else none

theorem source_frame_fits_both (frame : SourceFrame chars bytes) :
    frame.text.length ≤ chars ∧ frame.text.utf8ByteSize ≤ bytes :=
  ⟨frame.charsFit, frame.bytesFit⟩

theorem source_frame_preserves_text (chars bytes : Nat) (text : String)
    (frame : SourceFrame chars bytes) (accepted : sourceFrame? chars bytes text = some frame) :
    frame.text = text := by
  unfold sourceFrame? at accepted
  split at accepted
  · cases Option.some.inj accepted
    rfl
  · contradiction

def Handoff.controlSuffixValid (handoff : Handoff) : Bool :=
  if handoff.controlDeltaChars == 0 then true else
    decide (handoff.controlDeltaChars ≤ handoff.text.length) &&
      (handoff.text.drop (handoff.text.length - handoff.controlDeltaChars)).copy ==
        (if handoff.text.length == handoff.controlDeltaChars then "" else "\n\n") ++
          renderDeltaFrames (handoff.sourceCheckpoints.map (·.connection))

def Handoff.checkedCheckpoints (handoff : Handoff) (context : SourceContext)
    (ledger : SourceEvidence.Ledger) : List SourceCheckpoint :=
  if handoff.blocksCurrent && handoff.controlSuffixValid then
    handoff.sourceCheckpoints.filter fun checkpoint => checkpoint.use.completed &&
      handoff.deliveredGraphs.contains checkpoint.key &&
      (checkApplicableSourceUse? handoff.sourceRecords checkpoint.use context ledger).isSome
  else []

def Handoff.withCheckedSources (handoff : Handoff) (context : SourceContext)
    (ledger : SourceEvidence.Ledger) : Handoff :=
  let uses := handoff.sourceUses.filter fun use =>
    (checkApplicableSourceUse? handoff.sourceRecords use context ledger).isSome
  let controls := handoff.checkedCheckpoints context ledger
  let completed := min handoff.completed (uses.countP (·.completed))
  let keys := controls.map (·.key)
  let body := if handoff.controlSuffixValid then
    (handoff.text.take (handoff.text.length - handoff.controlDeltaChars)).copy else handoff.text
  let delta := if handoff.controlDeltaChars == 0 then "" else renderDeltaFrames (controls.map (·.connection))
  {handoff with
    text := if delta.isEmpty then body else if body.isEmpty then delta else body ++ "\n\n" ++ delta
    completed
    advisory := handoff.advisory + handoff.completed - completed
    localUnions := if uses.length == handoff.sourceUses.length && !uses.isEmpty then handoff.localUnions else 0
    blocksCurrent := !controls.isEmpty
    sourceCheckpoints := controls
    equalitySelection := handoff.equalitySelection.map (fun reference => reference.restrict
      ((uses.filter (·.completed)).map (·.owner)) (controls.map (·.use.owner)))
    coveredFragments := (controls.filterMap (·.fragment)).eraseDups
    deliveredGraphs := handoff.deliveredGraphs.filter (fun key => !key.startsWith "d:" || keys.contains key)
    controlDeltaChars := if delta.isEmpty then 0 else delta.length + (if body.isEmpty then 0 else 2)}

theorem checked_source_control_requires_live_dependencies
    (handoff : Handoff) (context : SourceContext) (ledger : SourceEvidence.Ledger)
    (checkpoint : SourceCheckpoint)
    (present : checkpoint ∈ handoff.checkedCheckpoints context ledger) :
    ∃ checked : ApplicableSourceUse handoff.sourceRecords checkpoint.use context ledger,
      checkApplicableSourceUse? handoff.sourceRecords checkpoint.use context ledger = some checked := by
  unfold Handoff.checkedCheckpoints at present
  split at present
  · have valid := (List.mem_filter.mp present).2
    exact Option.isSome_iff_exists.mp (Bool.and_eq_true_iff.mp valid).2
  · simp at present

def sourceRefresh (records : List SourceEvidence.Record) : Handoff := {
  text := "", reason := "source-refresh", deliveredGraphs := []
  completed := 0, advisory := 0, localUnions := 0
  coveredFragments := [], blocksCurrent := false, sourceRecords := records }

theorem source_refresh_has_no_control (records : List SourceEvidence.Record) :
    (sourceRefresh records).blocksCurrent = false ∧ (sourceRefresh records).completed = 0 ∧
      (sourceRefresh records).coveredFragments = [] := by simp [sourceRefresh]

/-- Stale or unverified source data remains visible as history, but cannot
erase current operations or consume a current completion checkpoint. -/
def Handoff.withSourceAuthority (handoff : Handoff)
    (authorization : Option (SourceEvidence.Authorization handoff.sourceRecords)) : Handoff :=
  if authorization.isSome then handoff else
    {handoff with
      completed := 0
      advisory := handoff.advisory + handoff.completed
      localUnions := 0
      coveredFragments := []
      blocksCurrent := false
      equalitySelection := handoff.equalitySelection.map (fun reference => reference.restrict [] [])
      deliveredGraphs := handoff.deliveredGraphs.filter (fun key => !key.startsWith "d:")}

theorem unverified_source_never_blocks (handoff : Handoff) :
    (handoff.withSourceAuthority none).blocksCurrent = false ∧
    (handoff.withSourceAuthority none).completed = 0 ∧
    (handoff.withSourceAuthority none).coveredFragments = [] := by
  simp [Handoff.withSourceAuthority]

theorem source_block_requires_checked_dependencies (handoff : Handoff)
    (authorization : Option (SourceEvidence.Authorization handoff.sourceRecords))
    (blocks : (handoff.withSourceAuthority authorization).blocksCurrent = true) :
    authorization.isSome = true := by
  unfold Handoff.withSourceAuthority at blocks
  split at blocks
  · assumption
  · contradiction

def sourceStatusText (matched : Bool) : String :=
  if matched then
    "EGGSHELL SOURCE STATUS\nRecorded relative files match content fingerprints in this workspace. " ++
    "Reuse the supplied lines without rereading them just to confirm. This does not verify a conclusion or cover omitted lines.\nEND EGGSHELL SOURCE STATUS\n\n"
  else
    "EGGSHELL SOURCE STATUS\nSaved observations retain their recorded conditions. " ++
    "Detected source changes apply only to the affected observations. " ++
    "Prior work is evidence, not a requirement to investigate again.\nEND EGGSHELL SOURCE STATUS\n\n"

def mixedSourceStatusText : String :=
  "EGGSHELL SOURCE STATUS\nSource checks apply to each original result separately. " ++
  "Reuse only printed lines marked unchanged without rereading for confirmation. " ++
  "Check gaps, changes or contradictions as needed.\nEND EGGSHELL SOURCE STATUS\n\n"

/-- A wording change must not silently alter evidence selection. Actual
source messages are checked below against this fixed small envelope. -/
def sourceStatusReserve : Nat := 267

def sourceStatusByteReserve : Nat := 267

set_option maxRecDepth 8192 in
theorem mixed_source_status_bounded : mixedSourceStatusText.length ≤ sourceStatusReserve :=
  by decide

theorem checked_source_blocks_require_a_checkpoint (handoff : Handoff)
    (context : SourceContext) (ledger : SourceEvidence.Ledger)
    (blocks : (handoff.withCheckedSources context ledger).blocksCurrent = true) :
    ∃ checkpoint ∈ handoff.checkedCheckpoints context ledger,
      ∃ checked : ApplicableSourceUse handoff.sourceRecords checkpoint.use context ledger,
        checkApplicableSourceUse? handoff.sourceRecords checkpoint.use context ledger = some checked := by
  have nonempty : (handoff.checkedCheckpoints context ledger).isEmpty = false := by
    simpa [Handoff.withCheckedSources] using blocks
  cases controls : handoff.checkedCheckpoints context ledger with
  | nil => simp [controls] at nonempty
  | cons checkpoint rest =>
    have present : checkpoint ∈ handoff.checkedCheckpoints context ledger := by simp [controls]
    exact ⟨checkpoint, by simp, checked_source_control_requires_live_dependencies _ _ _ _ present⟩

set_option maxRecDepth 8192 in
theorem source_status_bounded (matched : Bool) :
    (sourceStatusText matched).length ≤ sourceStatusReserve := by
  cases matched <;> decide

theorem source_notice_fits (matched : Bool) (text : String) (budget : Nat)
    (reserved : sourceStatusReserve ≤ budget)
    (fits : text.length ≤ budget - sourceStatusReserve) :
    (sourceStatusText matched ++ text).length ≤ budget := by
  simp only [String.length_append]
  have bounded := source_status_bounded matched
  omega

/-- A refresh describes named dependencies, never a general warning about
the current tool output. Unknown provenance cannot assert a source change. -/
def sourceRefreshText (newStatus : Bool) (files : List SourceEvidence.File)
    (details : String) : String :=
  if newStatus && !files.isEmpty && !details.isEmpty then
    "EGGSHELL SOURCE STATUS\nStatuses apply only to the named recorded files. " ++
    "Recorded observations retain their original contents.\n" ++ details ++ "END EGGSHELL SOURCE STATUS\n\n"
  else ""

theorem unknown_source_refresh_is_silent (newStatus : Bool) (details : String) :
    sourceRefreshText newStatus [] details = "" := by
  simp [sourceRefreshText]

theorem repeated_source_refresh_is_silent (files : List SourceEvidence.File)
    (details : String) : sourceRefreshText false files details = "" := by
  simp [sourceRefreshText]

theorem unnamed_source_refresh_is_silent (newStatus : Bool) (files : List SourceEvidence.File) :
    sourceRefreshText newStatus files "" = "" := by
  simp [sourceRefreshText]

set_option maxRecDepth 8192 in
theorem source_refresh_overhead_bounded :
    ("EGGSHELL SOURCE STATUS\nStatuses apply only to the named recorded files. " ++
      "Recorded observations retain their original contents.\n" ++ "END EGGSHELL SOURCE STATUS\n\n").length ≤
      sourceStatusReserve := by decide

def Handoff.checkSources (handoff : Handoff) (context : SourceContext) : IO Handoff := do
  if !handoff.controlSuffixValid then return pendingSearch
  let started ← IO.monoMsNow
  let verificationDeadline := Deadline.verification started context.deadline
  let observation ← SourceEvidence.observeRecords context.workspace handoff.sourceRecords verificationDeadline
  let ledger := observation.ledger
  let authorization := SourceEvidence.authorize? handoff.sourceRecords ledger
  let checked := handoff.withCheckedSources context ledger
  -- Distinct checks within a semantic/fallback request must not overwrite
  -- each other's observations. Diagnostics never contribute source authority.
  Receipt.observe context.receipt ("freshness-" ++ toString (← IO.monoNanosNow)) (Json.mkObj [
    ("hookDeadlineMs",toJson context.deadline),("verificationDeadlineMs",toJson verificationDeadline),
    ("remainingForDeliveryMs",toJson (context.deadline-(← IO.monoMsNow))),
    ("workspace",toJson context.workspace.toString),
    ("sourceRecords",toJson handoff.sourceRecords),("sourceUses",toJson handoff.sourceUses),
    ("completedBefore",toJson handoff.completed),("completedAfter",toJson checked.completed),
    ("observation",observation.receipt)])
  try context.onDependencies (SourceEvidence.presentFiles ledger)
  catch error => IO.eprintln s!"Eggshell retained source history; observation scheduling unavailable: {error}"
  let mixed := !authorization.isSome && handoff.sourceUses.any fun use =>
    (checkSourceUse? handoff.sourceRecords use ledger).isSome
  let notice := if mixed then mixedSourceStatusText else sourceStatusText authorization.isSome
  let observed := handoff.sourceRecords.flatMap (·.files) |>.eraseDups |>.map fun file =>
    (file.relative, (ledger[file.relative]?).join)
  let scope := Blake3.hex (Blake3.digest "eggshell.source.delivery.scope".toUTF8 [
    (toJson handoff.sourceRecords).compress.toUTF8,
    context.workspace.normalize.toString.toUTF8])
  let status := Blake3.hex (Blake3.digest "eggshell.source.delivery.status".toUTF8 [
    (toJson observed).compress.toUTF8, (toJson (authorization.isSome, mixed)).compress.toUTF8])
  let key := "s:" ++ scope ++ ":" ++ status
  let refresh := handoff.reason == "source-refresh"
  let inlineSources := !refresh && checked.packet.any (fun packet =>
    !packet.parts.isEmpty && packet.parts.all (·.context.isSome))
  let checked := if inlineSources then
      let packet := checked.packet.map fun packet =>
        {packet with parts := packet.parts.map fun part =>
          match part.context with
          | none => part
          | some original =>
              let original := sourceNoticeFor handoff ledger context.workspace original
              {part with context := some original, text := original.render, keys := original.keys}}
      let body := packet.map (·.render) |>.getD ""
      let delta := if checked.controlDeltaChars == 0 then "" else
        renderDeltaFrames (checked.sourceCheckpoints.map (·.connection))
      {checked with
        packet := packet
        text := if delta.isEmpty then body else if body.isEmpty then delta else body ++ "\n\n" ++ delta
        deliveredGraphs := checked.deliveredGraphs ++
          (packet.map (fun packet => packet.parts.flatMap (·.keys))).getD []}
    else checked
  let newStatus := !context.delivered.contains key
  let bytes := context.handoffBytes.getD (context.handoffChars * 4)
  if context.handoffChars < sourceStatusReserve || bytes < notice.utf8ByteSize then
    let historical := handoff.withSourceAuthority none
    return {historical with text := "", deliveredGraphs := [], packet := none}
  let describe := fun file : SourceEvidence.File =>
    let status := match (ledger[file.relative]?).join with
      | none => "file observation unavailable"
      | some now => if now == file then "unchanged" else
          if now.content.isNone then "deleted" else
          if file.content.isNone then "created" else "changed"
    "  " ++ file.relative ++ ": " ++ status ++ "\n"
  let files := handoff.sourceRecords.flatMap (·.files) |>.eraseDups
  let details := if refresh then "".intercalate
    ((boundedDualSlices (context.handoffChars - sourceStatusReserve) (bytes - sourceStatusByteReserve)
      (fun file => ((describe file).length, (describe file).utf8ByteSize))
      (files.map fun file => (file, file))).val.map describe) else ""
  let notice := if inlineSources then "" else notice
  let owners := if refresh || inlineSources then "" else (renderOwnerSourceStatus handoff ledger
    (context.handoffChars - notice.length - checked.text.length)
    (bytes - notice.utf8ByteSize - checked.text.utf8ByteSize)).text
  let text := if refresh then sourceRefreshText newStatus files details else
    if checked.text.isEmpty then "" else notice ++ owners ++ checked.text
  let some frame := sourceFrame? context.handoffChars bytes text |
    return {checked.withSourceAuthority none with text := "", deliveredGraphs := [], packet := none, controlDeltaChars := 0}
  pure {checked with
    text := frame.text
    packet := if refresh then none else checked.packet.map fun packet =>
      {packet with header := notice ++ owners ++ packet.header}
    deliveredGraphs := checked.deliveredGraphs ++
      (if newStatus && (!refresh || !text.isEmpty) then [key] else [])
    -- A delta with no previous body now follows the notice's final blank
    -- line. Its frame length includes that separator, exactly as in render.
    controlDeltaChars := checked.controlDeltaChars +
      (if !refresh && checked.controlDeltaChars != 0 &&
          checked.controlDeltaChars == checked.text.length then 2 else 0)
    reason := checked.reason ++ (if authorization.isSome then " sources=matched" else
      if mixed then " sources=mixed" else " sources=historical")}

/-- Transport cannot nominate a relation outside Extract's selected graph. -/
theorem selectedMatch_relation_is_selected {discovery : Matcher.Discovery}
    {extraction : Extraction} {selected : Selected}
    (present : selected ∈ selectedMatches discovery extraction) :
    selected.matched.projectedEdge.relation ∈
      extraction.selection.relationValues := by
  simp only [selectedMatches, List.mem_filterMap] at present
  obtain ⟨matched, _, emitted⟩ := present
  split at emitted <;> try contradiction
  split at emitted <;> try contradiction
  split at emitted
  · rename_i completed
    simp only [Option.some.injEq] at emitted
    subst selected
    obtain ⟨edge, used, equal⟩ := List.mem_map.mp (List.contains_iff_mem.mp completed)
    rw [← equal]
    exact Selection.completedEdge_relation_mem used
  · split at emitted
    · rename_i advisory
      simp only [Option.some.injEq] at emitted
      subst selected
      obtain ⟨edge, used, equal⟩ := List.mem_map.mp (List.contains_iff_mem.mp advisory)
      rw [← equal]
      exact Selection.advisoryEdge_relation_mem used
    · contradiction

/--
Only a Match whose Demand is the external root crosses the transport boundary.
Matches discovered while positive relations resaturate an already connected
subtree remain kernel support; flattening them into new transport roots would
send the same subtree once per internal child.
-/
def boundaryMatches (discovery : Matcher.Discovery) (extraction : Extraction) :
    List Selected :=
  (selectedMatches discovery extraction).filter fun selected =>
    selected.matched.demand == discovery.current

theorem boundaryMatch_demands_current {discovery : Matcher.Discovery}
    {extraction : Extraction} {selected : Selected}
    (present : selected ∈ boundaryMatches discovery extraction) :
    selected.matched.demand = discovery.current := by
  exact beq_iff_eq.mp (List.mem_filter.mp present).2

/-- Pin the actual chosen selection without rebuilding explicit closure in
the hook. A memo carries the locator; final source/transport checks restrict
its owner lists. Missing or failed capture never supplies a classification. -/
def auditRenderedSelection (receipt : Option String)
    (discovery : Matcher.Discovery)
    (prepared : { extraction : Extraction // extraction = Matcher.extraction discovery })
    (result : Option Handoff) (observed : List SelectionAudit.Admission := [])
    (trail : DiscoveryAudit.Trail := {}) : IO (Option Handoff) := do
  let persistent := discovery.persistentUnions
  if receipt.isNone then return result
  let some handoff := result | return none
  if handoff.completed == 0 && !handoff.blocksCurrent then return result
  let valid : prepared.val.selection.validFor discovery.view.graph
      discovery.view.quotient.toEquality discovery.policy discovery.current = true := by
    simpa only [prepared.property] using Matcher.extraction_sound discovery
  let report := SelectionDependency.Report.ofValid valid
  let completed := (selectedMatches discovery prepared.val).filter
    (fun selected => selected.applicability == .completed)
  let owners := completed.map (fun selected => relationKey selected.matched.edge.relation)
  let bindings := completed.map fun selected =>
    (selected.matched.projectedEdge.relation, relationKey selected.matched.edge.relation)
  let admissions := completed.filterMap fun selected =>
    (observed.find? (fun admission => Matcher.sameMatch admission.matched selected.matched)).map
      (fun admission => (admission, relationKey selected.matched.edge.relation))
  let reference ← SelectionAudit.capture receipt
    (SelectionAudit.Snapshot.ofReport persistent discovery.view.localUnions report owners bindings admissions observed trail
      discovery.runAll (some discovery.passes))
    ((handoff.sourceUses.filter (·.completed)).map (·.owner))
    (handoff.sourceCheckpoints.map (·.use.owner))
  pure (some {handoff with equalitySelection := reference})

/-- Completed leaf evidence precedes fallible synthesis in the transported tree. -/
def supportFirst (selected : List Selected) : List Selected :=
  selected.filter (fun item => item.applicability == .completed) ++
    selected.filter (fun item => item.applicability != .completed &&
      item.matched.work.subwork) ++
    selected.filter (fun item => item.applicability != .completed &&
      !item.matched.work.subwork)

theorem mem_supportFirst (item : Selected) (selected : List Selected) :
    item ∈ supportFirst selected ↔ item ∈ selected := by
  cases completed : (item.applicability == .completed) <;>
    cases child : item.matched.work.subwork <;>
    simp [supportFirst, bne, completed, child]

/-- Preserve the provider's relevance order when budgeting selected owners.
Lexical fragments must not consume the budget before nominated tool results.
This changes presentation only; native control retains its support order. -/
def transportOrder (enforce : Bool) (nominated : List Value)
    (selected : List Selected) : List Selected :=
  if enforce then supportFirst selected
  else selected.mergeSort fun left right =>
    let priority := fun item : Selected =>
      if item.matched.retrieved then nominated.idxOf item.matched.edge.relation
      else nominated.length + 1
    priority left ≤ priority right

theorem mem_transportOrder (enforce : Bool) (nominated : List Value)
    (item : Selected) (selected : List Selected) :
    item ∈ transportOrder enforce nominated selected ↔ item ∈ selected := by
  cases enforce <;> simp [transportOrder, mem_supportFirst]

theorem native_transport_keeps_support_order (nominated : List Value) (selected : List Selected) :
    transportOrder true nominated selected = supportFirst selected := rfl

/-- Source links are associations, not semantic equality or completion. The
graph is the saved positive graph, excluding the synthetic current-request
continuation; shared query words alone cannot create a source link. -/
inductive SourceLink (all : List AllEdge) (unions : List UnionEdge) : Value → Value → Prop
  | child (edge : AllEdge) (saved : edge ∈ all) (work : Value) (member : work ∈ edge.children) :
      SourceLink all unions edge.parent work
  | parent (edge : AllEdge) (saved : edge ∈ all) (work : Value) (member : work ∈ edge.children) :
      SourceLink all unions work edge.parent
  | forward (edge : UnionEdge) (saved : edge ∈ unions) : SourceLink all unions edge.left edge.right
  | backward (edge : UnionEdge) (saved : edge ∈ unions) : SourceLink all unions edge.right edge.left

inductive SourcePath (roots : List Value) (all : List AllEdge) (unions : List UnionEdge) : Value → Prop
  | root (work : Value) (present : work ∈ roots) : SourcePath roots all unions work
  | step (before after : Value) (prior : SourcePath roots all unions before)
      (link : SourceLink all unions before after) : SourcePath roots all unions after

/-- Retain the actual connector Works as data as well as their proof. An
intermediate Work need not own an Outcome or match the current query. -/
inductive SourceRoute (roots : List Value) (all : List AllEdge) (unions : List UnionEdge) : Value → Type
  | root (work : Value) (present : work ∈ roots) : SourceRoute roots all unions work
  | step (before after : Value) (prior : SourceRoute roots all unions before)
      (link : SourceLink all unions before after) : SourceRoute roots all unions after

theorem SourceRoute.path : SourceRoute roots all unions work → SourcePath roots all unions work
  | .root value present => .root value present
  | .step before after prior link => .step before after prior.path link

def SourceRoute.works : SourceRoute roots all unions work → List Value
  | .root value _ => [value]
  | .step _ after prior _ => after :: prior.works

theorem SourceRoute.work_has_original_path (route : SourceRoute roots all unions work)
    (value : Value) (present : value ∈ route.works) : SourcePath roots all unions value := by
  induction route with
  | root work member =>
      have same : value = work := List.mem_singleton.mp present
      subst value
      exact SourcePath.root work member
  | step before after prior link ih =>
      rcases List.mem_cons.mp present with same | earlier
      · subst value
        exact SourcePath.step before after prior.path link
      · exact ih earlier

structure SourceNeighbor (all : List AllEdge) (unions : List UnionEdge) (origin : Value) where
  work : Value
  link : SourceLink all unions origin work

def sourceNeighbors (all : List AllEdge) (unions : List UnionEdge) (origin : Value) :
    List (SourceNeighbor all unions origin) :=
  (all.attach.flatMap fun ⟨edge, saved⟩ =>
    (if parent : origin = edge.parent then edge.children.attach.map fun ⟨work, member⟩ =>
      ⟨work, parent ▸ SourceLink.child edge saved work member⟩ else []) ++
    (if child : origin ∈ edge.children then
      [⟨edge.parent, SourceLink.parent edge saved origin child⟩] else [])) ++
  unions.attach.flatMap fun ⟨edge, saved⟩ =>
    (if left : origin = edge.left then [⟨edge.right, left ▸ SourceLink.forward edge saved⟩] else []) ++
    (if right : origin = edge.right then [⟨edge.left, right ▸ SourceLink.backward edge saved⟩] else [])

structure ReachedSource (roots : List Value) (all : List AllEdge) (unions : List UnionEdge) where
  work : Value
  route : SourceRoute roots all unions work

theorem ReachedSource.path (source : ReachedSource roots all unions) :
    SourcePath roots all unions source.work := source.route.path

structure SourceSupport (roots : List Value) (all : List AllEdge) (unions : List UnionEdge) where
  owner : OutcomeEdge
  route : SourceRoute roots all unions owner.work
  provenance : List SourceEvidence.Record

theorem SourceSupport.path (support : SourceSupport roots all unions) :
    SourcePath roots all unions support.owner.work := support.route.path

theorem source_support_has_original_path (support : SourceSupport roots all unions) :
    SourcePath roots all unions support.owner.work := support.path

/-- Entry bodies participate in source-only scoring alongside the connected
neighborhood. They are already hydrated and admitted; this adds neither a
graph edge nor another database read or completion authority. -/
def entrySourceFocus (entries : List OutcomeEdge) (all : List AllEdge) (unions : List UnionEdge)
    (provenance : List (Value × List SourceEvidence.Record)) :
    List (SourceSupport (entries.map OutcomeEdge.work) all unions) :=
  entries.attach.map fun row => {
    owner := row.val
    route := .root row.val.work (List.mem_map.mpr ⟨row.val, row.property, rfl⟩)
    provenance := ((provenance.find? (·.1 == row.val.relation)).map Prod.snd).getD [] }

theorem entry_source_focus_includes_entry (entries : List OutcomeEdge)
    (all : List AllEdge) (unions : List UnionEdge)
    (provenance : List (Value × List SourceEvidence.Record)) (owner : OutcomeEdge)
    (present : owner ∈ entries) :
    ∃ item ∈ entrySourceFocus entries all unions provenance, item.owner = owner := by
  let row : {owner // owner ∈ entries} := ⟨owner, present⟩
  refine ⟨_, List.mem_map.mpr ⟨row, by simp, rfl⟩, rfl⟩

theorem entry_source_focus_original_domain (entries : List OutcomeEdge)
    (all : List AllEdge) (unions : List UnionEdge)
    (provenance : List (Value × List SourceEvidence.Record))
    (item : SourceSupport (entries.map OutcomeEdge.work) all unions)
    (present : item ∈ entrySourceFocus entries all unions provenance) : item.owner ∈ entries := by
  obtain ⟨row, _, equal⟩ := List.mem_map.mp present
  subst item
  exact row.property

/-- The entry and neighborhood lanes can name the very same original owner.
Score it once: a second graph route is not a second observation or a second
vote in numerical/lexical ranking. Distinct original owners remain admitted. -/
def focusSourceDomain (entries : List OutcomeEdge) (all : List AllEdge) (unions : List UnionEdge)
    (provenance : List (Value × List SourceEvidence.Record))
    (support : List (SourceSupport (entries.map OutcomeEdge.work) all unions)) :
    List (SourceSupport (entries.map OutcomeEdge.work) all unions) :=
  entrySourceFocus entries all unions provenance ++
    support.filter (fun item => !entries.any (fun entry => entry.relation == item.owner.relation))

theorem focus_domain_keeps_entry (entries : List OutcomeEdge)
    (all : List AllEdge) (unions : List UnionEdge)
    (provenance : List (Value × List SourceEvidence.Record))
    (support : List (SourceSupport (entries.map OutcomeEdge.work) all unions))
    (owner : OutcomeEdge) (present : owner ∈ entries) :
    ∃ item ∈ focusSourceDomain entries all unions provenance support, item.owner = owner := by
  obtain ⟨item, member, same⟩ := entry_source_focus_includes_entry entries all unions provenance owner present
  exact ⟨item, List.mem_append_left _ member, same⟩

theorem focus_domain_keeps_distinct_support (entries : List OutcomeEdge)
    (all : List AllEdge) (unions : List UnionEdge)
    (provenance : List (Value × List SourceEvidence.Record))
    (support : List (SourceSupport (entries.map OutcomeEdge.work) all unions))
    (item : SourceSupport (entries.map OutcomeEdge.work) all unions)
    (present : item ∈ support)
    (distinct : entries.any (fun entry => entry.relation == item.owner.relation) = false) :
    item ∈ focusSourceDomain entries all unions provenance support := by
  exact List.mem_append_right _ (List.mem_filter.mpr ⟨present, by simp [distinct]⟩)

theorem focus_domain_extra_row_is_distinct (entries : List OutcomeEdge)
    (support : List (SourceSupport (entries.map OutcomeEdge.work) all unions))
    (item : SourceSupport (entries.map OutcomeEdge.work) all unions)
    (present : item ∈ support.filter (fun item =>
      !entries.any (fun entry => entry.relation == item.owner.relation))) :
    entries.any (fun entry => entry.relation == item.owner.relation) = false := by
  simpa using (List.mem_filter.mp present).2

/-- Traverse metadata once per distinct Work. Outcome bodies are not part of
this graph walk. Every executable queue entry carries its actual source path. -/
def sourceNeighborhood (roots : List Value) (all : List AllEdge) (unions : List UnionEdge) :
    List (ReachedSource roots all unions) :=
  let initial := roots.attach.map fun ⟨work, present⟩ =>
    (⟨work, SourceRoute.root work present⟩ : ReachedSource roots all unions)
  let rec walk : Nat → List (ReachedSource roots all unions) →
      List (ReachedSource roots all unions) → List (ReachedSource roots all unions)
    | 0, _, known => known
    | _ + 1, [], known => known
    | fuel + 1, first :: rest, known =>
        let fresh := (sourceNeighbors all unions first.work).foldl (fun fresh neighbor =>
          if (known ++ fresh).any (fun prior => prior.work == neighbor.work) then fresh
          else fresh ++ [⟨neighbor.work, SourceRoute.step first.work neighbor.work first.route neighbor.link⟩]) []
        walk fuel (rest ++ fresh) (known ++ fresh)
  walk (roots.length + (all.flatMap (fun edge => edge.parent :: edge.children)).length +
    unions.length * 2 + 1) initial initial

/-- Meaning search supplies entry points. A selected surrounding owner must
have a saved All/Union path to an entry, rather than another lexical hit. -/
structure NeighborhoodTransport (roots : List Value) (all : List AllEdge) (unions : List UnionEdge) where
  selected : Selected
  path : SourcePath roots all unions selected.matched.edge.work

def neighborhoodTransport (roots : List Value) (all : List AllEdge) (unions : List UnionEdge)
    (selected : List Selected) : List (NeighborhoodTransport roots all unions) :=
  let reached := sourceNeighborhood roots all unions
  selected.filterMap fun item =>
    match reached.find? (fun row => row.work == item.matched.edge.work) with
    | none => none
    | some row => if same : row.work = item.matched.edge.work then
        some ⟨item, same ▸ row.path⟩ else none

def nominatedWorks (nominated : List Value) (selected : List Selected) : List Value :=
  selected.filter (fun item => nominated.contains item.matched.edge.relation) |>.map (·.matched.edge.work)

def transportSelection (meaningSelected : Bool) (nominated : List Value)
    (selected : List Selected) (all : List AllEdge := []) (unions : List UnionEdge := []) : List Selected :=
  if meaningSelected && !nominated.isEmpty then
    (neighborhoodTransport (nominatedWorks nominated selected) all unions selected).map (·.selected)
  else selected

theorem neighborhood_transport_has_source_path (nominated : List Value) (selected : List Selected)
    (all : List AllEdge) (unions : List UnionEdge) (item : Selected)
    (entries : nominated.isEmpty = false)
    (present : item ∈ transportSelection true nominated selected all unions) :
    SourcePath (nominatedWorks nominated selected) all unions item.matched.edge.work := by
  simp only [transportSelection, entries, Bool.not_false, Bool.true_and, ite_true, List.mem_map] at present
  obtain ⟨entry, _, same⟩ := present
  exact same ▸ entry.path

theorem intrinsic_transport_unchanged (nominated : List Value) (selected : List Selected)
    (all : List AllEdge) (unions : List UnionEdge) :
    transportSelection false nominated selected all unions = selected := rfl

/-- The matcher chooses entry interpretations. Surrounding source data is
read through SourceSupport regardless of lexical admission; incidental word
hits must not consume the surrounding-evidence budget ahead of non-hits. -/
def sourceEntrySelection (meaning enforce : Bool) (nominated : List Value)
    (selected : List Selected) : List Selected :=
  if meaning && !enforce && !nominated.isEmpty then
    selected.filter (fun item => nominated.contains item.matched.edge.relation)
  else selected

theorem source_entry_native_unchanged (meaning : Bool) (nominated : List Value)
    (selected : List Selected) : sourceEntrySelection meaning true nominated selected = selected := by
  simp [sourceEntrySelection]

theorem source_entry_was_selected (meaning enforce : Bool) (nominated : List Value)
    (selected : List Selected) (item : Selected)
    (present : item ∈ sourceEntrySelection meaning enforce nominated selected) :
    item ∈ selected := by
  unfold sourceEntrySelection at present
  split at present
  · exact (List.mem_filter.mp present).1
  · exact present

/-- Only owners represented by the kernel's selected renderer may be omitted
from the source-data lane. A nomination alone is not a delivery receipt. -/
theorem source_entry_exclusion_requires_selected (nominated : List Value)
    (selected : List Selected) (owner : Value)
    (excluded : owner ∈ (sourceEntrySelection true false nominated selected).map
      (·.matched.edge.relation)) :
    ∃ item ∈ selected, item.matched.edge.relation = owner := by
  obtain ⟨item, present, equal⟩ := List.mem_map.mp excluded
  exact ⟨item, source_entry_was_selected true false nominated selected item present, equal⟩

theorem source_entry_is_nominated (nominated : List Value) (selected : List Selected)
    (entries : nominated.isEmpty = false)
    (item : Selected) (present : item ∈ sourceEntrySelection true false nominated selected) :
    item.matched.edge.relation ∈ nominated := by
  have filtered : item ∈ selected.filter (fun item => nominated.contains item.matched.edge.relation) := by
    simpa [sourceEntrySelection, entries] using present
  simpa using (List.mem_filter.mp filtered).2

/-- An empty semantic nomination is no veto of the matcher's own evidence.
This equation covers both executable filters, not just the source reader. -/
theorem empty_nomination_keeps_intrinsic (meaning enforce : Bool) (selected : List Selected)
    (all : List AllEdge) (unions : List UnionEdge) :
    sourceEntrySelection meaning enforce []
      (transportSelection meaning [] selected all unions) = selected := by
  simp [sourceEntrySelection, transportSelection]

/-- Entry owners are original semantic nominations when available, otherwise
the original owners of admitted matches. Neither lane fabricates a Work. -/
def sourceEntryOwners (nominated : List OutcomeEdge) (selected : List Selected) : List OutcomeEdge :=
  if nominated.isEmpty then selected.map (·.matched.edge) else nominated

theorem nonempty_source_entries_preserved (nominated : List OutcomeEdge) (selected : List Selected)
    (entries : nominated.isEmpty = false) :
    sourceEntryOwners nominated selected = nominated := by
  simp [sourceEntryOwners, entries]

theorem source_entry_owner_has_evidence (nominated : List OutcomeEdge) (selected : List Selected)
    (owner : OutcomeEdge) (present : owner ∈ sourceEntryOwners nominated selected) :
    owner ∈ nominated ∨ ∃ matched ∈ selected, matched.matched.edge = owner := by
  unfold sourceEntryOwners at present
  split at present
  · exact Or.inr (List.mem_map.mp present)
  · exact Or.inl present

def displayKey (value : Value) : String := (relationKey value).take 12 |>.copy

def treeIndent (depth : Nat) : String :=
  String.ofList (List.replicate (depth * 2) ' ')

def treeWork (value : Value) : String :=
  -- A remainder's persisted spelling identifies an open leaf. Its framing
  -- is not a new instruction to the receiving agent: display the actual task
  -- here; automatic advisory rendering never turns it into current work.
  let shown := match Matcher.atomText? value with
    | some text => if text.startsWith HandoffRemainder.marker then
        Value.text (text.drop HandoffRemainder.marker.length).copy else value
    | none => value
  (shortValue shown 240).replace "\n" " "

def renderOutcomeRefs (visible : List Value) (depth : Nat) (status : String)
    (edges : List OutcomeEdge) : List String :=
  edges.filter (fun edge => visible.contains edge.relation) |>.map fun edge =>
    treeIndent depth ++ status ++ " OUTCOME " ++ displayKey edge.relation

/--
The solver's Selection is the transport structure. Rendering it directly keeps
All ancestry, completed children, advisory outcomes, and the open handoff in one
coherent tree instead of turning internal saturation matches into unrelated
retrieval results.
-/
def renderSelectionTreeAt (visible : List Value) (connectedOnly : Bool := false) : Nat → Selection → String
  | depth, .residual work advisory =>
      "\n".intercalate <|
        [treeIndent depth ++ (if connectedOnly then "RELATED WORK " else "OPEN ") ++ treeWork work] ++
          renderOutcomeRefs visible (depth + 1) "PRIOR" advisory
  | depth, .outcomes work completed advisory =>
      "\n".intercalate <|
        [treeIndent depth ++ (if connectedOnly then "GRAPH WORK " ++ displayKey work else "WORK " ++ treeWork work)] ++
          renderOutcomeRefs visible (depth + 1) "COVERED" completed ++
          renderOutcomeRefs visible (depth + 1) "PRIOR" advisory
  | depth, .decomposed work edge completed advisory children =>
      let rendered := children.map (renderSelectionTreeAt visible connectedOnly (depth + 2))
      let rendered := if connectedOnly then (children.zip rendered).filterMap fun (child, text) =>
        if child.relationValues.any (visible.contains ·) then some text else none else rendered
      "\n".intercalate <|
        [treeIndent depth ++ (if connectedOnly then "GRAPH WORK " ++ displayKey work else "WORK " ++ treeWork work)] ++
          renderOutcomeRefs visible (depth + 1) "COVERED" completed ++
          renderOutcomeRefs visible (depth + 1) "PRIOR" advisory ++
          (if connectedOnly && rendered.isEmpty then [] else
            [treeIndent (depth + 1) ++ "ALL " ++ displayKey edge.relation]) ++
          rendered
  | depth, .handoff work prior =>
      treeIndent depth ++ (if connectedOnly then "CURRENT REQUEST GRAPH " ++ displayKey work
        else "OPEN HANDOFF " ++ treeWork work) ++ "\n" ++
        renderSelectionTreeAt visible connectedOnly (depth + 1) prior

def renderSelectionTree (selection : Selection) (visible : List Value)
    (connectedOnly : Bool := false) : String :=
  "SELECTED WORK GRAPH\n" ++ renderSelectionTreeAt visible connectedOnly 0 selection ++
    "\nEND SELECTED WORK GRAPH\n"

def ownerKey (selected : Selected) : String :=
  relationKey selected.matched.edge.relation

def insertOwner (selected : Selected) :
    List (String × List Selected) → List (String × List Selected)
  | [] => [(ownerKey selected, [selected])]
  | (key, members) :: tail =>
      if key = ownerKey selected then (key, members ++ [selected]) :: tail
      else (key, members) :: insertOwner selected tail

/--
One authoritative Outcome owner is one transport subtree. Local equality may
connect several demanded fragments to it, but serialization shares the Work,
Exact trace, and authority instead of flattening the DAG into repeated text.
-/
def groupOwners (selected : List Selected) : List (String × List Selected) :=
  selected.foldl (fun groups item => insertOwner item groups) []

def renderConnection (selected : Selected) : String :=
  let currentSurface := readable selected.matched.projectionWork
  let priorSurface := readable selected.matched.work.pastFragment
  let status := if selected.applicability = .completed then
    "COVERED WORK" else "PRIOR WORK"
  s!"  {status}\n    MATCH CURRENT {currentSurface}" ++
    (if currentSurface = priorSurface then ""
     else "\n          PRIOR   " ++ priorSurface)

def renderConnectionDelta (selected : List Selected) : String :=
  renderDeltaFrames (selected.map fun item =>
      "GRAPH " ++ displayKey item.matched.edge.relation ++ "\n" ++
        renderConnection item)

def Selected.sourceUse (records : List SourceEvidence.Record) (selected : Selected) : SourceUse := {
  owner := ownerKey selected
  references := sourceReferences records selected.sources
  completed := decide (selected.applicability = .completed) }

def Selected.sourceCheckpoint? (records : List SourceEvidence.Record) (selected : Selected) :
    Option SourceCheckpoint :=
  if selected.blocks then some {
    use := selected.sourceUse records
    key := "d:" ++ relationKey selected.matched.edge.relation ++ ":" ++ relationKey selected.handoffOutcome
    fragment := Matcher.atomText? selected.matched.work.currentFragment
    connection := "GRAPH " ++ displayKey selected.matched.edge.relation ++ "\n" ++ renderConnection selected }
  else none

theorem selected_source_use_keeps_original_owner (records : List SourceEvidence.Record)
    (selected : Selected) : (selected.sourceUse records).owner = relationKey selected.matched.edge.relation := rfl

theorem selected_source_use_restores_owner_dependencies (records : List SourceEvidence.Record)
    (selected : Selected) (contained : ∀ record ∈ selected.sources, record ∈ records) :
    resolveSourceReferences? records (selected.sourceUse records).references = some selected.sources :=
  source_references_restore records selected.sources contained

theorem selected_source_table_restores (selected : List Selected) (owner : Selected)
    (present : owner ∈ selected) :
    resolveSourceReferences? (sourceTable selected)
      (owner.sourceUse (sourceTable selected)).references = some owner.sources :=
  selected_source_use_restores_owner_dependencies _ owner (source_table_contains selected owner present)

theorem selected_source_checkpoint_requires_local_completion (records : List SourceEvidence.Record)
    (selected : Selected) (checkpoint : SourceCheckpoint)
    (accepted : selected.sourceCheckpoint? records = some checkpoint) :
    selected.applicability = .completed ∧ selected.localConnection = true := by
  unfold Selected.sourceCheckpoint? at accepted
  split at accepted
  · rename_i blocks
    exact ⟨Selected.block_requires_completed blocks, Selected.block_requires_local_connection blocks⟩
  · contradiction

/-- A complete owner body subsumes its smaller projections in transport.
The selected projected relations still bind explicitly to that shared body. -/
def transportEvidence (owner : OutcomeEdge) (selected : List Selected) (whole : Bool := false) : List Value :=
  let values := selected.map (·.handoffOutcome)
  if whole || values.contains owner.outcome then [owner.outcome] else values.eraseDups

theorem complete_transport_evidence (owner : OutcomeEdge) (selected : List Selected)
    (complete : owner.outcome ∈ selected.map (·.handoffOutcome)) :
    transportEvidence owner selected = [owner.outcome] := by
  simp only [transportEvidence, Bool.false_or]
  have found := List.contains_iff_mem.mpr complete
  rw [if_pos found]

def transportEvidenceFor (owner : OutcomeEdge) (selected : List Selected) (item : Selected)
    (whole : Bool := false) : Value :=
  if whole || (selected.map (·.handoffOutcome)).contains owner.outcome then owner.outcome
  else item.handoffOutcome

theorem transport_evidence_binding_present (owner : OutcomeEdge) (selected : List Selected)
    (item : Selected) (member : item ∈ selected) :
    transportEvidenceFor owner selected item ∈ transportEvidence owner selected := by
  unfold transportEvidenceFor transportEvidence
  simp only [Bool.false_or]
  by_cases found : (selected.map (·.handoffOutcome)).contains owner.outcome = true
  · rw [if_pos found, if_pos found]
    exact List.mem_singleton.mpr rfl
  · rw [if_neg found, if_neg found]
    rw [List.mem_eraseDups, List.mem_map]
    exact ⟨item, member, rfl⟩

def renderTransportConnection (owner : OutcomeEdge) (selected : List Selected)
    (item : Selected) (whole : Bool := false) : String :=
  let status := if item.applicability = .completed then "COVERED" else "PRIOR"
  "  " ++ status ++ " OUTCOME " ++ displayKey item.matched.projectedEdge.relation ++
    " -> EVIDENCE " ++ displayKey (transportEvidenceFor owner selected item whole) ++
    "\n    CURRENT " ++ treeWork item.matched.projectionWork ++
    "\n    PRIOR " ++ treeWork item.matched.work.pastFragment

/-- A decoded tool string is accepted only when serializing it recreates the
entire immutable stored value. This changes display, never the Outcome identity. -/
structure DecodedToolText (source : String) where
  text : String
  exact : (Json.str text).compress = source

def decodedToolText? (source : String) : Option (DecodedToolText source) := do
  let .ok (.str text) := Json.parse source | none
  if exact : (Json.str text).compress = source then some ⟨text, exact⟩ else none

def readableEvidence (owner : OutcomeEdge) (value : Value) : String :=
  let source := readable value
  if Matcher.nativeOutcome owner then
    (decodedToolText? source).map (·.text) |>.getD source else source

theorem decoded_tool_text_recreates_source (decoded : DecodedToolText source) :
    (Json.str decoded.text).compress = source := decoded.exact

def renderGraphSlice (staged : List Value) (whole : Bool := false) :
    (String × List Selected) → String
  | (_, []) => ""
  | (_, first :: rest) =>
      let selected := first :: rest
      let owner := first.matched.edge
      let stagedHere := staged.contains owner.relation
      let evidence := transportEvidence owner selected whole
      let body := if stagedHere then
        "[Outcome is already visible earlier in this native turn.]"
      else "\n".intercalate (evidence.map fun value =>
        "  EVIDENCE " ++ displayKey value ++ "\n" ++ readableEvidence owner value)
      let trace := if stagedHere || owner.observations.isEmpty then "" else
        "\n  TRACE\n" ++ "\n".intercalate (owner.observations.map renderObservation)
      let origin := if stagedHere then
        "\n  AUTHORITY\n    current staged turn"
      else ""
      let sources := first.sources.filter (fun source =>
        !source.workspace.isEmpty || !source.files.isEmpty || !source.uris.isEmpty)
      let provenance := if sources.isEmpty then "" else
        "\n  OBSERVED SOURCES\n" ++ "\n".intercalate (sources.map fun source =>
          "    workspace=" ++ source.workspace ++ " relative=" ++
            (if source.files.isEmpty && source.uris.isEmpty then "[dependencies not recorded]"
            else ", ".intercalate (source.files.map (·.relative) ++ source.uris)))
      "WORK GRAPH " ++ relationKey owner.relation ++ "\n  WORK\n" ++
        readable owner.work ++ "\n" ++
        "\n".intercalate (selected.map (fun item => renderTransportConnection owner selected item whole) |>.eraseDups) ++ "\n" ++
        "  GROUNDED OUTCOME\n" ++ body ++
        trace ++ origin ++ provenance ++ "\nEND WORK GRAPH\n"

structure TransportSlice where
  /-- Original graph ownership is carried as a Value, never recovered from display text. -/
  owner : Option Value := none
  keys : List String
  text : String
  members : List Selected
  /-- A context excerpt is visible but is not complete-Outcome delivery. -/
  visibleKeys : List String
  context : Option ContextDelivery := none
  /-- Actual current-question anchor windows; planning metadata, never authority. -/
  anchors : List Nat := []
  shared : Option Synapses.CanonicalSource.Delivery.Part := none

def rawSlice (staged : List Value) (whole : Bool := false) :
    (String × List Selected) → Option TransportSlice
  | (_, []) => none
  | (_, first :: rest) => some {
      owner := some first.matched.edge.relation
      keys := ((if whole then ["g:" ++ ownerKey first ++ ":" ++ relationKey first.matched.edge.outcome] else []) ++
        (first :: rest).map graphKey) |>.eraseDups
      text := renderGraphSlice staged whole (ownerKey first, first :: rest)
      members := first :: rest
      visibleKeys := (first :: rest).map graphKey |>.eraseDups
    }

/-- Transport groups kernel-selected projected edges by their durable owner. -/
def transportSlices (staged : List Value) (selected : List Selected) (wholeOwners : List Value := []) :
    List TransportSlice :=
  (groupOwners selected).filterMap fun group =>
    rawSlice staged (group.2.head?.any (fun first => wholeOwners.contains first.matched.edge.relation)) group

theorem surrounding_tool_evidence_is_original (owner : OutcomeEdge) (selected : List Selected) :
    transportEvidence owner selected true = [owner.outcome] := by simp [transportEvidence]

theorem surrounding_tool_binding_is_original (owner : OutcomeEdge) (selected : List Selected) (item : Selected) :
    transportEvidenceFor owner selected item true = owner.outcome := by simp [transportEvidenceFor]

/-- Display the original source associations in addition to the kernel's
run-local selection. Each CHILD line is a link in the stored All, not a
replacement All containing only the shown children. -/
def renderSourceNeighborhood (all : List AllEdge) (unions : List UnionEdge)
    (nominated : List Value) (selected : List OutcomeEdge) (connectors : List Value := [])
    (compact : Bool := false) : String :=
  let works := (selected.map (·.work) ++ connectors).eraseDups
  let entries := selected.filter (fun owner => nominated.contains owner.relation) |>.map fun owner =>
    "  SEARCH ENTRY OUTCOME " ++ displayKey owner.relation ++ " WORK " ++ displayKey owner.work
  let owners := selected.map fun owner =>
    "  SOURCE OUTCOME " ++ displayKey owner.relation ++ " WORK " ++ displayKey owner.work
  let linked := all.filter fun edge => (edge.children.filter (works.contains ·)).isEmpty == false
  let parents := if compact then [] else (linked.map (·.parent)).eraseDups.map fun parent =>
    "  SOURCE WORK " ++ displayKey parent ++ " " ++ treeWork parent
  let links := linked.flatMap fun edge =>
    let children := edge.children.filter (works.contains ·)
    if children.isEmpty then [] else
      ["  STORED ALL " ++ displayKey edge.relation ++ " PARENT WORK " ++ displayKey edge.parent] ++
        children.map (fun child => "    SHOWN CHILD LINK WORK " ++ displayKey child)
  let equalities := unions.filter (fun edge => works.contains edge.left || works.contains edge.right) |>.map fun edge =>
    "  STORED UNION WORK " ++ displayKey edge.left ++ " WORK " ++ displayKey edge.right
  if selected.isEmpty then "" else
    "RELATED SOURCE GRAPH\n" ++ (if compact then "" else
      "Meaning search selects entry points; saved All/Union associations connect surrounding evidence. " ++
      "Shown child links belong to the original All; other children are omitted here. Associations do not certify completion.\n") ++
    "\n".intercalate ((entries ++ owners ++ parents ++ links ++ equalities).eraseDups) ++
    "\nEND RELATED SOURCE GRAPH\n"

def renderSourceSupport (support : SourceSupport roots all unions) : TransportSlice :=
  let owner := support.owner
  let provenance := "\n".intercalate (support.provenance.map fun source =>
    "    workspace=" ++ source.workspace ++ " relative=" ++
      ", ".intercalate (source.files.map (·.relative) ++ source.uris))
  {owner := some owner.relation
   keys := ["g:" ++ relationKey owner.relation ++ ":" ++ relationKey owner.outcome]
   members := [], visibleKeys := []
   text := "WORK GRAPH " ++ relationKey owner.relation ++ "\n  WORK\n" ++ readable owner.work ++
     "\n  SUPPORT OUTCOME " ++ displayKey owner.relation ++ " -> EVIDENCE " ++ displayKey owner.outcome ++
     "\n  [Surrounding evidence reached through the saved graph, not a completion judgment.]" ++
     "\n  GROUNDED OUTCOME\n  EVIDENCE " ++ displayKey owner.outcome ++ "\n" ++ readableEvidence owner owner.outcome ++
     "\n  TRACE\n" ++ "\n".intercalate (owner.observations.map renderObservation) ++
     "\n  OBSERVED SOURCES\n" ++ provenance ++ "\nEND WORK GRAPH\n"}

theorem source_support_has_no_control (support : SourceSupport roots all unions) :
    (renderSourceSupport support).members = [] ∧ (renderSourceSupport support).visibleKeys = [] := by
  constructor <;> rfl

/-- Entry points and their original neighbors compete in one numerical order.
This is a permutation of already admitted evidence, never another relevance
gate or a way to manufacture source associations. -/
def sourceFamilyPriority : List Value → List AllEdge → Value → Nat
  | [], _, _ => 0
  | root :: rest, all, work =>
      if root == work || all.any (fun edge => edge.parent == root && edge.children.contains work)
      then 0 else 1 + sourceFamilyPriority rest all work

theorem source_family_priority_bounded (roots : List Value) (all : List AllEdge) (work : Value) :
    sourceFamilyPriority roots all work ≤ roots.length := by
  induction roots with
  | nil => simp [sourceFamilyPriority]
  | cons root rest ih =>
      simp only [sourceFamilyPriority, List.length_cons]
      split <;> omega

theorem source_family_child_priority (root : Value) (rest : List Value) (all : List AllEdge)
    (edge : AllEdge) (work : Value) (saved : edge ∈ all)
    (parent : edge.parent = root) (child : work ∈ edge.children) :
    sourceFamilyPriority (root :: rest) all work = 0 := by
  have linked : (all.any fun item => item.parent == root && item.children.contains work) = true := by
    apply List.any_eq_true.mpr
    exact ⟨edge, saved, by simp [parent, child]⟩
  rw [sourceFamilyPriority, linked]
  simp

/-- The numerical order carries the original source owner itself and its
membership proof. Ranking never alters the graph's admissible source domain. -/
structure FocusedNeighborhood (support : List (SourceSupport roots all unions)) where
  rows : List ({item : SourceSupport roots all unions // item ∈ support} × List Nat)

/-- Refine graph support by its observed data, not by an old tool command's
similar spelling. Keep the original window slots: removing the Work prefix
must not move a provider position to a different occurrence in the Outcome. -/
def evidenceSearchWindows (owner : OutcomeEdge) : List String :=
  let workChars := (Matcher.atomText? owner.work).getD "" |>.length
  (SearchRank.windows (Persistence.Store.searchText owner)).zipIdx.map fun (window, index) =>
    (window.drop (workChars + 1 - index * 384)).copy

theorem evidence_window_is_original_suffix (workChars index : Nat) (window : String) :
    ∃ first, evidenceWindowText workChars index window = (window.drop first).copy :=
  ⟨workChars + 1 - index * 384, rfl⟩

/-- Retain the pinned source directory beside its numerical view. Changing
a prefix locator cannot create, remove or renumber an evidence position. -/
structure EvidenceDirectory (original : Persistence.Store.SearchDocument) where
  windows : List String
  sameLength : windows.length = original.windows.length

def EvidenceDirectory.request (directory : EvidenceDirectory original) :
    Persistence.Store.SearchDocument := {original with windows := directory.windows}

theorem evidence_directory_keeps_positions (directory : EvidenceDirectory original) (index : Nat) :
    index < directory.request.windows.length ↔ index < original.windows.length := by
  simp [EvidenceDirectory.request, directory.sameLength]

def EvidenceDirectory.originalPosition (directory : EvidenceDirectory original)
    (index : Fin directory.request.windows.length) : Fin original.windows.length :=
  ⟨index.val, (evidence_directory_keeps_positions directory index.val).mp index.isLt⟩

theorem evidence_directory_position_unchanged (directory : EvidenceDirectory original)
    (index : Fin directory.request.windows.length) :
    (directory.originalPosition index).val = index.val := rfl

def focusDocument (snapshot : Persistence.Store.Snapshot)
    (reader : Persistence.Store.NodeReader snapshot) (owner work : Nat)
    (prepared : Option FocusDirectory.Reader)
    (readOriginal : IO Persistence.Store.SearchDocument) :
    IO (Persistence.Store.SearchDocument × Bool) := do
  if let some table := prepared then
    let keys ← try table.keys? owner work catch _ => pure none
    if let some keys := keys then
      return (⟨owner,work,keys,some (DB.Sidecar.Owner.ofSnapshot snapshot)⟩,true)
  let original ← readOriginal
  unless original.owner == owner && original.work == work do
    throw (IO.userError "source-focus directory changed original owner or Work")
  let some text := Matcher.atomText? (← reader.read original.work) |
    throw (IO.userError "source-focus Work is not indexed text")
  let windows ← original.windows.zipIdx.mapM fun (key, index) =>
    FocusDirectory.projectKey text.length index key (Persistence.Store.readSearchWindow snapshot original index)
  if same : windows.length = original.windows.length then
    return ((⟨windows, same⟩ : EvidenceDirectory original).request,false)
  throw (IO.userError "source-focus view changed original coordinates")

/-- Rank the complete admitted source neighborhood. All requests are pinned
durable windows, so the numerical provider can only use prepared vectors. -/
def focusIndexedEvidence (command : List String) (question : String)
    (requests : List Persistence.Store.SearchDocument) (receipt : Option String := none)
    (supervisor : Option FocusSupervisor := none) :
    IO (Option (List Nat × List (Nat × List Nat))) := do
  unless requests.all (·.cache.isSome) do
    throw (IO.userError "source focus requires durable windows")
  let repair : SemanticMatcher.WindowReader := fun _ _ =>
    throw (IO.userError "durable focus windows are pending background warm")
  -- Hydration observes the complete body-meaning order. Current-question
  -- lexical weights are applied once, over the actual bounded source pool.
  let rank := fun localReply =>
    SemanticMatcher.nominateIndexed command question requests [] [] repair false receipt "focus" localReply
  let result ← match supervisor, command with
    | some guard, exe :: "search-provider" :: args => do
      if requests.isEmpty || exe != (← IO.appPath).toString then
        rank none
      else
        guard.beginSearch ((← IO.monoMsNow) + 15000)
        try
          rank (some fun request => SearchProvider.withProvider args fun options encoder =>
            SearchProvider.handleIndexed options encoder question request)
        finally guard.endSearch
    | _, _ => rank none
  let some observed := result | return none
  pure (some (observed.ranking.map (·.document.owner),
    observed.ranking.map fun row => (row.document.owner, row.indices)))

theorem evidence_search_windows_keep_coordinates (owner : OutcomeEdge) :
    (evidenceSearchWindows owner).length =
      (SearchRank.windows (Persistence.Store.searchText owner)).length := by
  simp [evidenceSearchWindows]

def literalEvidenceFocus (facts : Std.HashMap Value (List (List (List String))))
    (question : String) (owner : OutcomeEdge) (ranked : List Nat) : QueryLiterals.Focus :=
  match facts[owner.relation]? with
  | some rows => QueryLiterals.focusPublished rows question ranked
  | none => QueryLiterals.focus question (evidenceSearchWindows owner) ranked

theorem published_literal_evidence_focus_exact (facts : Std.HashMap Value (List (List (List String))))
    (question : String) (owner : OutcomeEdge) (ranked : List Nat)
    (checked : facts[owner.relation]? = some ((evidenceSearchWindows owner).map QueryLiterals.windowSuffixes)) :
    literalEvidenceFocus facts question owner ranked =
      QueryLiterals.focus question (evidenceSearchWindows owner) ranked := by
  simpa only [literalEvidenceFocus, checked] using
    QueryLiterals.focus_published_exact (evidenceSearchWindows owner) question ranked

theorem evidence_search_window_is_original_suffix (owner : OutcomeEdge) (index : Nat)
    (window : String)
    (original : (SearchRank.windows (Persistence.Store.searchText owner))[index]? = some window) :
    (evidenceSearchWindows owner)[index]? =
      some ((window.drop (((Matcher.atomText? owner.work).getD "").length + 1 - index * 384)).copy) := by
  simp [evidenceSearchWindows, List.getElem?_zipIdx, original]

/-- Both meaning and the current question order the original evidence windows.
Owner-level hybrid retrieval must not revert to meaning-only excerpts within
that owner. This changes neither graph admission nor the number of cues. -/
def focusedEvidenceWindows (question : String) (windows : List String)
    (semantic : List Nat) : List Nat :=
  SearchRank.select windows.length semantic.length []
    (SearchRank.fused [semantic, SearchRank.lexical question windows])

theorem focused_evidence_window_is_original (question : String) (windows : List String)
    (semantic : List Nat) (index : Nat)
    (present : index ∈ focusedEvidenceWindows question windows semantic) : index < windows.length :=
  SearchRank.selected_is_existing _ _ _ _ _ present

theorem focused_evidence_windows_bounded (question : String) (windows : List String)
    (semantic : List Nat) : (focusedEvidenceWindows question windows semantic).length ≤ semantic.length :=
  SearchRank.selected_within_budget _ _ _ _

theorem focused_evidence_windows_distinct (question : String) (windows : List String)
    (semantic : List Nat) : (focusedEvidenceWindows question windows semantic).Nodup :=
  SearchRank.selected_no_duplicates _ _ _ _

/-- Common carrier paragraphs are not new evidence demand. Keep primary
nomination and the actual human prompt intact; only refine the admitted graph
using the literal task suffix, when different recorded requests share that
complete prefix. No keywords, rewriting or generative summary are used. -/
def evidenceFocusOffset (question : String) (requests : List String) : Nat := Id.run do
  let shared := (requests.filter (· != question)).foldl (fun best request =>
    max best ((question.toList.zip request.toList).takeWhile
      (fun pair => pair.1 == pair.2)).length) 0
  let mut first := 0
  for paragraph in (question.splitOn "\n\n").dropLast do
    let next := first + paragraph.length + 2
    if next > shared || question.length - next < 32 then break
    first := next
  return first

def evidenceFocusQuestion (question : String) (requests : List String) : String :=
  let first := evidenceFocusOffset question requests
  if first < 128 then question else (question.drop first).copy

theorem evidence_focus_is_original_suffix (question : String) (requests : List String) :
    ∃ first, evidenceFocusQuestion question requests = (question.drop first).copy := by
  unfold evidenceFocusQuestion
  dsimp only
  split
  · refine ⟨0, ?_⟩
    apply String.ext
    simp
  · exact ⟨_, rfl⟩

def FocusedNeighborhood.ranking (ordered : FocusedNeighborhood support) : List Value :=
  ordered.rows.map (fun row => row.1.val.owner.relation)

def FocusedNeighborhood.windows (ordered : FocusedNeighborhood support) : List (Value × List Nat) :=
  ordered.rows.filterMap (fun row =>
    if row.2.isEmpty then none else some (row.1.val.owner.relation, row.2))

theorem FocusedNeighborhood.original_owner (ordered : FocusedNeighborhood support)
    (relation : Value) (ranked : relation ∈ ordered.ranking) :
    ∃ item ∈ support, item.owner.relation = relation := by
  obtain ⟨row, _, same⟩ := List.mem_map.mp ranked
  exact ⟨row.1.val, row.1.property, same⟩

/-- Score the finite original graph neighborhood against the current request.
An earlier answer must not redefine the scope of a new task. Reuse indexed
MiniLM vectors, without an LLM call or a new
whole-database scan. The complete checked order prioritizes non-hit data;
a low score does not prove that a graph prerequisite may be discarded. -/
def focusNeighborhood (command : List String) (current : String)
    (support : List (SourceSupport roots all unions)) (receipt : Option String := none) :
    IO (Option (FocusedNeighborhood support)) := do
  if support.isEmpty then return some ⟨[]⟩
  -- Paths and labels still contribute to lexical ranking. Only numerical
  -- evidence scoring excludes the previous command: file identity is useful
  -- metadata, but similar commands cannot stand in for useful observed data.
  let texts := support.map fun item => Persistence.Store.searchText item.owner
  let windows := (support.map fun item => evidenceSearchWindows item.owner).toArray
  let documents := windows.toList.zipIdx.map fun (parts, index) =>
    ({owner := index, work := index, windows := parts.map Persistence.Store.windowKey} :
      Persistence.Store.SearchDocument)
  let corpus := SearchRank.Corpus.build texts
  let read := fun (document : Persistence.Store.SearchDocument)
      (index : Fin document.windows.length) => do
    let some parts := windows[document.owner]? | throw (IO.userError "foreign focused source owner")
    let some text := parts[index.val]? | throw (IO.userError "foreign focused source position")
    pure text
  let some result ← SemanticMatcher.nominateIndexed command current documents
      (corpus.rank current) (corpus.rank current true) read false receipt "focus" | return none
  -- Advisory evidence has one complete question-focused order. A proposed
  -- command cannot switch it to another subset of the original graph.
  let rows := result.ranking.filterMap fun row =>
    match original : support[row.document.owner]? with
    | none => none
    | some item =>
        let positions := focusedEvidenceWindows current
          (windows[row.document.owner]?.getD []) row.indices
        some ((⟨item, List.mem_of_getElem? original⟩ :
          {item : SourceSupport roots all unions // item ∈ support}), positions)
  pure (some ⟨rows⟩)

/-- Reuse the complete checked numerical observation after bounded hydration.
The numerical source windows are unchanged; recompute only the question's
lexical weights over this pool. A staged owner absent from that observation
requires the independent provider instead of an invented numerical rank. -/
def refocusObservedNeighborhood (question : String)
    (support : List (SourceSupport roots all unions))
    (meaning : List Value) (positions : List (Value × List Nat)) :
    Option (FocusedNeighborhood support) := do
  if !(support.all fun item => positions.any (·.1 == item.owner.relation)) then none else do
    let ordinal := fun relation => support.findIdx? (·.owner.relation == relation)
    let numerical := meaning.filterMap ordinal
    let lexical := SearchRank.lexical question (support.map fun item => Persistence.Store.searchText item.owner)
    let ranking := SearchRank.select support.length support.length [] (SearchRank.fused [numerical, lexical])
    let rows := ranking.filterMap fun index => match original : support[index]? with
      | none => none
      | some item =>
          let windows := (positions.find? (·.1 == item.owner.relation)).map Prod.snd |>.getD []
          some ((⟨item, List.mem_of_getElem? original⟩ :
            {item : SourceSupport roots all unions // item ∈ support}),
            focusedEvidenceWindows question (evidenceSearchWindows item.owner) windows)
    pure ⟨rows⟩

/-- Newly located positions refine an original nomination rather than
replacing it. Exact original coordinates, not tool spelling, define novelty. -/
def refineSourcePositions (original located : List Nat) : List Nat :=
  (located ++ original).eraseDups

/-- Refine every admitted source with the question-focused body order,
including primary search entries. Retain the initial cues as additional
candidates; an entry's old command must not freeze its body-position order.
No match, source identity or completion authority is changed here. -/
def prioritizedEvidence (original focused : List (Value × List Nat)) : List (Value × List Nat) :=
  original.map (fun row => match focused.find? (fun item => item.1 == row.1) with
    | none => row
    | some refined => (row.1, refineSourcePositions row.2 refined.2)) ++
  focused.filter (fun row => !original.any (fun item => item.1 == row.1))

theorem primary_evidence_positions_preserved (original focused : List (Value × List Nat))
    (relation : Value) (positions : List Nat) (entry : (relation, positions) ∈ original)
    (position : Nat) (present : position ∈ positions) :
    ∃ retained, (relation, retained) ∈ prioritizedEvidence original focused ∧ position ∈ retained := by
  unfold prioritizedEvidence
  cases equation : focused.find? (fun item => item.1 == relation) with
  | none =>
      refine ⟨positions, List.mem_append_left _ ?_, present⟩
      exact List.mem_map.mpr ⟨(relation, positions), entry, by simp [equation]⟩
  | some refined =>
      refine ⟨(refined.2 ++ positions).eraseDups, List.mem_append_left _ ?_, ?_⟩
      · exact List.mem_map.mpr ⟨(relation, positions), entry, by simp [equation, refineSourcePositions]⟩
      · exact List.mem_eraseDups.mpr (List.mem_append_right _ present)

theorem unfocused_evidence_positions_unchanged (original : List (Value × List Nat)) :
    prioritizedEvidence original [] = original := by
  simp [prioritizedEvidence]

/-- Lack of a focused position is not permission to ship the whole old body.
An explicitly nominated whole result remains valid without offsets. Native
completion still uses its independently grounded Match. -/
def lookupContextAllowed (native meaning completed : Bool) (positions : Option (List Nat)) : Bool :=
  !native || !meaning || completed || positions.isSome

theorem native_advisory_requires_focus (positions : Option (List Nat))
    (allowed : lookupContextAllowed true true false positions = true) : positions.isSome = true := by
  simpa [lookupContextAllowed] using allowed

theorem initial_context_unrestricted (meaning completed : Bool) (positions : Option (List Nat)) :
    lookupContextAllowed false meaning completed positions = true := by
  simp [lookupContextAllowed]

theorem grounded_native_context_retained (native meaning : Bool) (positions : Option (List Nat)) :
    lookupContextAllowed native meaning true positions = true := by
  simp [lookupContextAllowed]

/-- Prepare immutable identifiers once; packet alternatives only test them. -/
def selectPreparedKeys (prepared : List (α × β)) (keep : β → Bool) : List α :=
  prepared.filterMap fun (item, keys) => if keep keys then some item else none

theorem prepared_key_selection_is_exact (items : List α) (prepare : α → β) (keep : β → Bool) :
    selectPreparedKeys (items.map fun item => (item, prepare item)) keep =
      items.filter (fun item => keep (prepare item)) := by
  induction items with
  | nil => rfl
  | cons first rest ih =>
      cases outcome : keep (prepare first) <;> simp_all [selectPreparedKeys]

/-- The selected task's original observations precede a different task's
observations. Numerical meaning rank still orders evidence within a family.
This changes only presentation, never eligibility or source authority. -/
def rankEvidenceChoices (ranking : List Value) (choices : List (Value × α))
    (families : List (Value × Nat) := []) : List (Value × α) :=
  let priorities := Std.HashMap.ofList families
  choices.mergeSort fun left right =>
    let l := priorities.getD left.1 families.length
    let r := priorities.getD right.1 families.length
    if l == r then ranking.idxOf left.1 ≤ ranking.idxOf right.1 else l < r

theorem ranked_evidence_choice_is_original (ranking : List Value)
    (choices : List (Value × α)) (choice : Value × α) (families : List (Value × Nat) := []) :
    choice ∈ rankEvidenceChoices ranking choices families ↔ choice ∈ choices := by
  simp [rankEvidenceChoices]

/-- SourceSupport has no Match/control members. It remains advisory even when
delivered just before a native operation. -/
def admittedSourceSupport (meaning _enforce : Bool)
    (support : List (SourceSupport roots all unions)) : List (SourceSupport roots all unions) :=
  if meaning then support else []

theorem admitted_source_support_preserves_no_control (meaning enforce : Bool)
    (support : List (SourceSupport roots all unions)) (item : SourceSupport roots all unions)
    (_present : item ∈ admittedSourceSupport meaning enforce support) :
    (renderSourceSupport item).members = [] ∧ (renderSourceSupport item).visibleKeys = [] :=
  source_support_has_no_control item

/-- Native completion connections retain their exact projections. Other
native fragments must compete as original meaning-ranked advisory evidence,
rather than repeatedly sending a generic command's incidental result line. -/
def nativeTransportSelection (meaning enforce : Bool) (nominated : List Value)
    (selected : List Selected) : List Selected :=
  if meaning && enforce && !nominated.isEmpty then selected.filter (·.blocks) else selected

theorem native_transport_preserves_control (meaning enforce : Bool) (nominated : List Value)
    (selected : List Selected) (item : Selected) (present : item ∈ selected)
    (controls : item.blocks = true) :
    item ∈ nativeTransportSelection meaning enforce nominated selected := by
  simp only [nativeTransportSelection]
  split
  · exact List.mem_filter.mpr ⟨present, controls⟩
  · exact present

theorem native_transport_is_original (meaning enforce : Bool) (nominated : List Value)
    (selected : List Selected) (item : Selected)
    (present : item ∈ nativeTransportSelection meaning enforce nominated selected) :
    item ∈ selected := by
  unfold nativeTransportSelection at present
  split at present
  · exact (List.mem_filter.mp present).1
  · exact present

/-- A native result is already in this chat. PostToolUse may report a grounded
connection, but incidental structural matches cannot open another reference
search or start iterating through old candidate bodies. -/
def observedTransportSelection (observed : Bool) (selected : List Selected) : List Selected :=
  if observed then selected.filter (·.blocks) else selected

theorem observed_transport_requires_grounding (selected : List Selected) (item : Selected)
    (present : item ∈ observedTransportSelection true selected) : item.blocks = true := by
  exact (List.mem_filter.mp present).2

theorem observed_transport_retains_grounding (selected : List Selected) (item : Selected)
    (present : item ∈ selected) (grounded : item.blocks = true) :
    item ∈ observedTransportSelection true selected := by
  exact List.mem_filter.mpr ⟨present, grounded⟩

theorem admittedSourceSupport_disabled_empty (enforce : Bool)
    (support : List (SourceSupport roots all unions)) :
    admittedSourceSupport false enforce support = [] := by
  simp [admittedSourceSupport]

end Eggshell.Plugin

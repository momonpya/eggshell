module

public import Eggshell.Codex.PluginModel
public import Eggshell.DB.DemandMemo
public import Eggshell.Retrieval.SelectionAudit
public import Eggshell.Retrieval.Source.CanonicalSourceDelivery
public import Eggshell.Retrieval.Source.ReadOrigins

@[expose] public section

namespace Eggshell.Plugin
open Lean

/-- Dependencies are references into one shared source table, never copies of
the source fingerprints for every projected Match. -/
structure SourceUse where
  owner : String
  references : List Nat
  completed : Bool
  deriving ToJson, FromJson

structure SourceCheckpoint where
  use : SourceUse
  key : String
  fragment : Option String
  connection : String
  deriving ToJson, FromJson

def resolveSourceReferences? (records : List SourceEvidence.Record) (references : List Nat) :
    Option (List SourceEvidence.Record) := references.mapM (records[·]?)

def sourceReferences (records sources : List SourceEvidence.Record) : List Nat :=
  sources.map (fun source => records.findIdx (fun record => decide (record = source)))

theorem source_reference_restores_record (records : List SourceEvidence.Record)
    (source : SourceEvidence.Record) (present : source ∈ records) :
    records[records.findIdx (fun record => decide (record = source))]? = some source := by
  let predicate := fun record : SourceEvidence.Record => decide (record = source)
  have existsMatch : ∃ record ∈ records, predicate record = true := ⟨source, present, by simp [predicate]⟩
  have bounded := List.findIdx_lt_length_of_exists existsMatch
  have exactRecord := List.findIdx_getElem (p := predicate) (w := bounded)
  have same : records[records.findIdx predicate]'bounded = source := by
    simpa [predicate] using exactRecord
  simpa only [same] using List.findIdx_getElem?_eq_getElem_of_exists existsMatch

theorem source_references_restore (records sources : List SourceEvidence.Record)
    (contained : ∀ source ∈ sources, source ∈ records) :
    resolveSourceReferences? records (sourceReferences records sources) = some sources := by
  induction sources with
  | nil => simp [resolveSourceReferences?, sourceReferences]
  | cons source rest ih =>
    have head := source_reference_restores_record records source (contained source (by simp))
    have tail := ih (fun item present => contained item (by simp [present]))
    simp only [resolveSourceReferences?, sourceReferences, List.map_cons, List.mapM_cons, head]
    rw [← sourceReferences, ← resolveSourceReferences?, tail]
    rfl

def renderDeltaFrames (connections : List String) : String :=
  if connections.isEmpty then "" else
    "EGGSHELL GRAPH DELTA\n" ++
    "Local Union connected the current native Work to prior graph fragments. " ++
    "COVERED WORK may replace the same completed Work; PRIOR WORK is advisory " ++
    "and does not complete the current operation. The Outcome graph was already " ++
    "delivered in this context.\n" ++
    "\n".intercalate connections ++ "\nEND EGGSHELL GRAPH DELTA"

/-- A bounded original excerpt, retained only for late receipt reconciliation.
No whole source body or reconstructed graph crosses the publication boundary. -/
structure DeliveryFragment where
  first : Nat
  original : String
  decoded : Bool := false
  path : Option (List JsonScalars.Segment) := none
  deriving ToJson, FromJson

structure ContextDelivery where
  owner : String
  outcome : String
  sourceChars : Nat
  planKey : String := ""
  /-- Meaning-selected intervals, independent of the transport allowance. -/
  cues : List (Nat × Nat)
  leading : String
  trailing : String
  /-- Work, trace and provenance are sent once per immutable original result.
      A later excerpt references that accepted envelope instead of repeating it. -/
  envelopeKey : String := ""
  sourceNotice : String := ""
  sourceNoticeKey : String := ""
  fragments : List DeliveryFragment
  /-- A packet may spend redundant caption space on missing meaning context.
      Retain the chosen presentation through receipt reconciliation. -/
  compactCaptions : Bool := false
  /-- Transport presentation chosen with an admitted interior interval. -/
  joinAdjacent : Bool := false
  deriving ToJson, FromJson

structure DeliveryPart where
  keys : List String
  text : String
  context : Option ContextDelivery := none
  shared : Option Synapses.CanonicalSource.Delivery.Part := none
  deriving ToJson, FromJson

structure DeliveryFrame where
  key : String
  text : String
  /-- Empty for request policy; otherwise only live evidence owners admit it. -/
  owners : List String := []
  /-- Selected coordinates only. The larger source inventory is separate. -/
  omitted : Array Synapses.Range := #[]
  /-- Coordinates from canonical source rows already admitted to this packet. -/
  canonicalPositions : Array Synapses.Range := #[]
  deriving ToJson, FromJson

structure DeliveryPacket where
  header : String
  footer : String
  parts : List DeliveryPart
  frames : List DeliveryFrame := []
  joinShared : Bool := false
  /-- Decode the historical receipt field while rendering every source coordinate explicitly. -/
  continueRows : Bool := false
  groupReads : Bool := false
  deriving ToJson, FromJson

/-- Shared records keep explicit line numbers. Only byte-identical file and
    origin headers share a frame; raw excerpts and other parts are barriers. -/
def sharedSections? (part : DeliveryPart) : Option (List (String × String)) := do
  guard (part.shared.isSome && part.context.isNone)
  let wrapper := Synapses.CanonicalSource.Packet.wrapper
  let footer := Synapses.CanonicalSource.Packet.footer
  let inner := ((part.text.drop wrapper.length).dropEnd footer.length).toString
  let sections := (inner.splitOn "END SOURCE\n").dropLast
  let parsed ← sections.mapM fun block => do
    let [head,rows] := block.splitOn "\nCODE\n" | none
    guard (head.startsWith "SOURCE " && head.contains "\nORIGINAL READS " && rows.endsWith "\n")
    return (head ++ "\nCODE\n",rows)
  guard (!parsed.isEmpty && wrapper ++ String.join (parsed.map (fun (h,r) => h++r++"END SOURCE\n")) ++ footer == part.text)
  return parsed

def sharedRunText (blocks : Array (String × String)) (groupReads := false) : String := Id.run do
  let mut keys := #[]
  let mut rows : Std.HashMap String (Array String) := {}
  for (h,data) in blocks do
    unless rows.contains h do keys := keys.push h
    rows := rows.insert h ((rows.getD h #[]).push data)
  return Synapses.CanonicalSource.Packet.wrapper ++ String.join (keys.toList.map fun h => Id.run do
    let data := String.join (rows.getD h #[]).toList
    let h := if groupReads then
        match h.splitOn "\n" with
        | [file,reads,"CODE",""] => file ++ "\n" ++ Synapses.ReadOrigins.compact reads ++ "\nCODE\n"
        | _ => h
      else h
    -- A shared read header is redundant. Each stored source row's location
    -- is used independently for citations and remains explicit.
    return h ++ data ++ "END SOURCE\n") ++ Synapses.CanonicalSource.Packet.footer

def DeliveryPart.hasAddressedEvidence (part : DeliveryPart) : Bool :=
  part.shared.isSome ||
    part.context.any (fun context => context.fragments.any (·.path.isSome))

def joinedSharedText (parts : List DeliveryPart) (groupReads := false) : List (Bool × String) := Id.run do
  let mut result := #[]
  let mut blocks := #[]
  for part in parts do
    if let some sections := sharedSections? part then blocks := blocks ++ sections.toArray
    else
      unless blocks.isEmpty do
        result := result.push (true, sharedRunText blocks groupReads)
        blocks := #[]
      result := result.push (part.hasAddressedEvidence, part.text)
  unless blocks.isEmpty do
    result := result.push (true, sharedRunText blocks groupReads)
  return result.toList

/-- Give addressed original evidence precedence over opaque attached output.
The original graph selection, order within each group, and section bytes are unchanged. -/
def addressedEvidenceFirst (sections : List (Bool × String)) : List (Bool × String) :=
  let (addressed, other) := sections.partition Prod.fst
  addressed ++ other

theorem addressedEvidenceFirst_perm (sections : List (Bool × String)) :
    (addressedEvidenceFirst sections).Perm sections := by
  simpa [addressedEvidenceFirst, Function.comp_def] using
    List.filter_append_perm Prod.fst sections

def DeliveryPacket.render (packet : DeliveryPacket) : String :=
  let sections := if packet.joinShared then joinedSharedText packet.parts packet.groupReads
    else packet.parts.map (fun part => (part.hasAddressedEvidence, part.text))
  packet.header ++ "".intercalate (packet.frames.map (·.text)) ++
    "\n" ++ "\n".intercalate ((addressedEvidenceFirst sections).map Prod.snd) ++ packet.footer

def DeliveryPart.owners (part : DeliveryPart) : List String :=
  (part.context.map (fun context => [context.owner])).getD [] ++
  (part.shared.map (·.owners)).getD [] ++
    part.keys.filterMap fun key => match key.splitOn ":" with
      | "g" :: owner :: _ | "e" :: owner :: _ => some owner
      | _ => none

def DeliveryPacket.remainingFrames (packet : DeliveryPacket) (parts : List DeliveryPart)
    (delivered : List String) : List DeliveryFrame :=
  let owners := parts.flatMap (·.owners)
  packet.frames.filter fun frame => !delivered.contains frame.key &&
    (frame.owners.isEmpty || frame.owners.any owners.contains)

theorem remaining_frame_not_acknowledged (packet : DeliveryPacket) (parts : List DeliveryPart)
    (delivered : List String) (frame : DeliveryFrame)
    (present : frame ∈ packet.remainingFrames parts delivered) :
    delivered.contains frame.key = false := by
  have kept := (List.mem_filter.mp present).2
  simpa using (Bool.and_eq_true_iff.mp kept).1

theorem remaining_frame_has_visible_owner (packet : DeliveryPacket) (parts : List DeliveryPart)
    (delivered : List String) (frame : DeliveryFrame)
    (present : frame ∈ packet.remainingFrames parts delivered)
    (hasOwners : frame.owners.isEmpty = false) :
    ∃ owner ∈ frame.owners, owner ∈ parts.flatMap (·.owners) := by
  have kept := (List.mem_filter.mp present).2
  simpa [hasOwners, List.any_eq_true, List.contains_iff_mem] using (Bool.and_eq_true_iff.mp kept).2

/-- Publication intervals do not require allocating the whole source. -/
structure DeliveryInterval where
  start : Nat
  stop : Nat
  ordered : start < stop

def DeliveryInterval.covers (range : DeliveryInterval) (position : Nat) : Prop :=
  range.start ≤ position ∧ position < range.stop

def DeliveryInterval.subtract (range covered : DeliveryInterval) : List DeliveryInterval :=
  (if ordered : range.start < min range.stop covered.start then
    [⟨range.start, min range.stop covered.start, ordered⟩] else []) ++
  (if ordered : max range.start covered.stop < range.stop then
    [⟨max range.start covered.stop, range.stop, ordered⟩] else [])

theorem DeliveryInterval.subtract_covers (range covered : DeliveryInterval) (position : Nat) :
    (∃ part ∈ range.subtract covered, part.covers position) ↔
      range.covers position ∧ ¬covered.covers position := by
  have := range.ordered
  have := covered.ordered
  unfold subtract
  split <;> split <;> simp_all [covers] <;> omega

def DeliveryInterval.subtractAll (range : DeliveryInterval) : List DeliveryInterval → List DeliveryInterval
  | [] => [range]
  | first :: rest => (range.subtract first).flatMap (·.subtractAll rest)

theorem DeliveryInterval.subtractAll_covers (range : DeliveryInterval)
    (covered : List DeliveryInterval) (position : Nat) :
    (∃ part ∈ range.subtractAll covered, part.covers position) ↔
      range.covers position ∧ ∀ prior ∈ covered, ¬prior.covers position := by
  induction covered generalizing range with
  | nil => simp [subtractAll]
  | cons first rest ih =>
      constructor
      · rintro ⟨part, member, covers⟩
        obtain ⟨middle, member, next⟩ := List.mem_flatMap.mp member
        have tail := (ih middle).mp ⟨part, next, covers⟩
        have head := (subtract_covers range first position).mp ⟨middle, member, tail.1⟩
        exact ⟨head.1, by
          intro prior member
          rcases List.mem_cons.mp member with equal | member
          · simpa [equal] using head.2
          · exact tail.2 prior member⟩
      · rintro ⟨covers, fresh⟩
        obtain ⟨middle, member, covers⟩ := (subtract_covers range first position).mpr
          ⟨covers, fresh first (by simp)⟩
        obtain ⟨part, next, covers⟩ := (ih middle).mpr
          ⟨covers, fun prior member => fresh prior (by simp [member])⟩
        exact ⟨part, List.mem_flatMap.mpr ⟨middle, member, next⟩, covers⟩

def ContextDelivery.previous (context : ContextDelivery) (delivered : List String) : List DeliveryInterval :=
  delivered.filterMap fun key => do
    let ["e", owner, outcome, first, last] := key.splitOn ":" | none
    if owner != context.owner || outcome != context.outcome then none else do
      let start ← first.toNat?
      let stop ← last.toNat?
      if valid : start < stop ∧ stop ≤ context.sourceChars ∧ stop - start ≤ 2048 then
        some ⟨start, stop, valid.1⟩ else none

def ContextDelivery.novelCue (context : ContextDelivery) (delivered : List String) : Bool :=
  context.cues.any fun (start, stop) =>
    if ordered : start < stop then
      !(DeliveryInterval.subtractAll ⟨start, stop, ordered⟩ (context.previous delivered)).isEmpty
    else false

def DeliveryFragment.presentation (fragment : DeliveryFragment) : String × Bool :=
  if fragment.decoded then
      match (Json.parse ("\"" ++ fragment.original ++ "\"")).toOption.bind
          (fun value => value.getStr?.toOption) with
      | some text => (text, true)
      | none => (fragment.original, false)
    else (fragment.original, false)

/-- Coordinates and encoding share one label. Repeating their explanation
for every excerpt consumes space without adding original evidence. -/
def DeliveryFragment.render (fragment : DeliveryFragment) (compact : Bool := false) : String :=
  let body := fragment.presentation
  let label := if compact then
      s!"  CHARS [{fragment.first},{fragment.first + fragment.original.length})" ++
        (if body.2 then " decoded\n" else "\n")
    else s!"  ORIGINAL CHARS [{fragment.first},{fragment.first + fragment.original.length})\n" ++
      (if body.2 then "  DECODED JSON STRING DATA\n" else "")
  let address := fragment.path.map (fun path => "  JSON PATH " ++ (JsonScalars.pathJson path).compress ++ "\n") |>.getD ""
  (address ++ label) ++ body.1

theorem fragment_render_preserves_presented_data (fragment : DeliveryFragment) :
    ∃ label, fragment.render = label ++ fragment.presentation.1 := by
  exact ⟨_, rfl⟩

theorem raw_fragment_presentation_is_original (fragment : DeliveryFragment)
    (raw : fragment.decoded = false) :
    fragment.presentation = (fragment.original, false) := by
  simp [DeliveryFragment.presentation, raw]

def ContextDelivery.keys (context : ContextDelivery) : List String :=
  (if context.planKey.isEmpty then [] else [context.planKey]) ++
  (if context.envelopeKey.isEmpty then [] else [context.envelopeKey]) ++
  (if context.sourceNoticeKey.isEmpty then [] else [context.sourceNoticeKey]) ++
  context.fragments.map fun fragment =>
    "e:" ++ context.owner ++ ":" ++ context.outcome ++
      s!":{fragment.first}:{fragment.first + fragment.original.length}"

/-- Display adjacent original coordinates together. The receipt and its bounded
fragments remain unchanged. A missing coordinate, a path change or a failed
decode starts a new run. -/
structure FragmentRun where
  first : Nat
  limit : Nat
  path : Option (List JsonScalars.Segment)
  decoded : Bool
  joinable : Bool
  chunks : List String

def FragmentRun.prepend (f : DeliveryFragment) (runs : List FragmentRun) : List FragmentRun :=
  let text := f.presentation.1
  let decoded := f.presentation.2
  let valid := decoded || !f.decoded
  let stop := f.first + f.original.length
  match runs with
  | next :: more =>
    if stop == next.first && f.path == next.path && decoded == next.decoded &&
        valid && next.joinable then
      {next with first := f.first, chunks := text :: next.chunks} :: more
    else ⟨f.first,stop,f.path,decoded,valid,[text]⟩ :: runs
  | [] => [⟨f.first,stop,f.path,decoded,valid,[text]⟩]

def FragmentRun.render (r : FragmentRun) : String :=
  let address := r.path.map (fun path => "  JSON PATH " ++ (JsonScalars.pathJson path).compress ++ "\n") |>.getD ""
  address ++ s!"  CHARS [{r.first},{r.limit})" ++ (if r.decoded then " decoded\n" else "\n") ++ String.join r.chunks

theorem fragment_run_preserves_texts (f : DeliveryFragment) (runs : List FragmentRun) :
    ((FragmentRun.prepend f runs).flatMap (·.chunks)) =
      f.presentation.1 :: runs.flatMap (·.chunks) := by
  cases runs with
  | nil => simp [FragmentRun.prepend]
  | cons head tail =>
    simp only [FragmentRun.prepend]
    split <;> simp

def ContextDelivery.render (context : ContextDelivery) : String :=
  let body := if context.joinAdjacent && context.compactCaptions then
      (context.fragments.foldr FragmentRun.prepend []).map FragmentRun.render
    else context.fragments.map (·.render context.compactCaptions)
  context.leading ++ context.sourceNotice ++ "\n".intercalate body ++ context.trailing

inductive OwnerStatusFormat where
  | full | brief | table
  deriving BEq, Lean.ToJson, Lean.FromJson

structure Handoff where
  text : String
  reason : String
  deliveredGraphs : List String
  completed : Nat
  advisory : Nat
  localUnions : Nat
  coveredFragments : List String
  /-- Only completed local Work may erase the proposed native operation. -/
  blocksCurrent : Bool
  sourceRecords : List SourceEvidence.Record := []
  sourceUses : List SourceUse := []
  sourceCheckpoints : List SourceCheckpoint := []
  /-- Advisory data can be reconciled against receipts without rerunning search. -/
  packet : Option DeliveryPacket := none
  /-- Length of the separately framed control suffix, not another body copy. -/
  controlDeltaChars : Nat := 0
  search : Option SearchTrace := none
  equalitySelection : Option SelectionAudit.Reference := none
  synapticComplete : Bool := true
  searchComplete : Bool := true
  ownerStatusFormat : OwnerStatusFormat := .full
  /-- Ephemeral owner and interval decisions for the opt-in research receipt. -/
  sourceSelectionAudit : Option Json := none
  deriving Lean.ToJson, Lean.FromJson

/-- A standby packet carries advisory text without granting reuse authority. -/
def Handoff.validStandby (h : Handoff) : Bool :=
  h.completed == 0 && h.localUnions == 0 && !h.blocksCurrent &&
    !h.text.isEmpty && h.reason != "search-incomplete"

theorem Handoff.standby_is_advisory (h : Handoff) (accepted : h.validStandby = true) :
    h.completed = 0 ∧ h.localUnions = 0 ∧ h.blocksCurrent = false := by
  simp [Handoff.validStandby, Bool.and_eq_true] at accepted
  exact ⟨accepted.1.1.1.1, accepted.1.1.1.2, accepted.1.1.2⟩

/-- A memo decoder may return only the exact canonical captured payload. -/
def checkedMemoResponse? (payload : String) (result : Option Handoff) :
    Option { result : Option Handoff // (toJson result).compress = payload } :=
  if same : (toJson result).compress = payload then some ⟨result, same⟩ else none

theorem changed_memo_payload_rejected (payload : String) (result : Option Handoff)
    (changed : (toJson result).compress ≠ payload) : checkedMemoResponse? payload result = none := by
  simp [checkedMemoResponse?, changed]

theorem replay_keeps_captured_payload (captured : DemandMemo.CapturedRecord request payload nominations)
    (replayed : { result : Option Handoff // (toJson result).compress = captured.observed.record.response }) :
    (toJson replayed.val).compress = payload :=
  replayed.property.trans captured.responseExact

/-- A carried locator is not an independently replayed ancestry proof. Fresh
external files are checked later, by the ordinary delivery source boundary. -/
def memoReplayTrace (request response : String) (result : Option Handoff) : Json :=
  let completed := result.any fun handoff => handoff.completed != 0 || handoff.blocksCurrent
  let reference := result.bind (·.equalitySelection)
  Json.mkObj [
    ("route", toJson "demand-memo"),
    ("requestSha256", toJson (Sha256.hex request.toUTF8)),
    ("responseSha256", toJson (Sha256.hex response.toUTF8)),
    ("result", toJson (if result.isSome then "context" else "no-context")),
    ("currentRequestChecked", toJson true), ("currentNominationsChecked", toJson true),
    ("graphDependenciesChecked", toJson true),
    ("externalSourceCheck", toJson "delivery-stage"),
    ("equalitySelection", toJson reference),
    ("origin", toJson (if !completed then "no-completed-work" else
      if reference.isSome then "locator-carried" else "untracked"))]

/-- A search status carries no authority to certify or suppress work. -/
def pendingSearch : Handoff := {
  text := "EGGSHELL SEARCH INCOMPLETE\n" ++
    "Local memory search is busy or unavailable. This is not a completed search with no matches.\n" ++
    "No prior work is certified as complete by this notice. Continue uncovered work using accessible evidence; " ++
    "if required evidence is unavailable, report that gap instead of repeatedly checking the same source.\n" ++
    "END EGGSHELL SEARCH INCOMPLETE"
  reason := "search-incomplete"
  deliveredGraphs := [], completed := 0, advisory := 0, localUnions := 0
  coveredFragments := [], blocksCurrent := false
}

theorem pending_search_has_no_authority :
    pendingSearch.completed = 0 ∧ pendingSearch.deliveredGraphs = [] ∧
      pendingSearch.coveredFragments = [] ∧ pendingSearch.blocksCurrent = false := by
  decide

def readable (value : Value) : String :=
  match Matcher.atomText? value with
  | some text => text
  | none => Persistence.valueToJson value |>.compress

def shortValue (value : Value) (limit : Nat := 32000) : String :=
  let text := readable value
  if text.length ≤ limit then text
  else (text.take limit).copy ++ "\n…[Outcome continues in .egg]"

def relationKey (value : Value) : String := valueKey value

def renderObservation (value : Value) : String :=
  "    exact=" ++ valueKey value

def fitWholeSlices (allowance : Nat) (render : α → String) : List α → List α
  | [] => []
  | item :: tail =>
      let size := (render item).length
      if size ≤ allowance then item :: fitWholeSlices (allowance - size) render tail
      else fitWholeSlices allowance render tail

def renderedSlicesCost (render : α → String) (slices : List α) : Nat :=
  (slices.map (fun item => (render item).length)).sum

theorem fit_whole_slices_within_allowance (allowance : Nat) (render : α → String)
    (slices : List α) : renderedSlicesCost render (fitWholeSlices allowance render slices) ≤ allowance := by
  induction slices generalizing allowance with
  | nil => simp [fitWholeSlices, renderedSlicesCost]
  | cons first rest ih =>
      simp only [fitWholeSlices]
      split
      · rename_i fits
        have tail := ih (allowance - (render first).length)
        change (render first).length +
          renderedSlicesCost render (fitWholeSlices (allowance - (render first).length) render rest) ≤ allowance
        omega
      · exact ih allowance

/-- Carry the actual fitting certificate into production. It also charges
separators when the renderer includes them in its cost function. -/
def boundedWholeSlices (allowance : Nat) (render : α → String) (slices : List α) :
    {fitted : List α // renderedSlicesCost render fitted ≤ allowance} :=
  ⟨fitWholeSlices allowance render slices, fit_whole_slices_within_allowance allowance render slices⟩

theorem bounded_whole_slices_same_selection (allowance : Nat) (render : α → String)
    (slices : List α) : (boundedWholeSlices allowance render slices).val =
      fitWholeSlices allowance render slices := rfl

/-- Prefer a complete owner; retain its original context if the complete
owner cannot fit. Neither representation is cut midway to satisfy the cap. -/
def fitPreferredSlices (allowance : Nat) (render : α → String) : List (α × α) → List α
  | [] => []
  | (preferred, fallback) :: rest =>
      if (render preferred).length ≤ allowance then
        preferred :: fitPreferredSlices (allowance - (render preferred).length) render rest
      else if (render fallback).length ≤ allowance then
        fallback :: fitPreferredSlices (allowance - (render fallback).length) render rest
      else fitPreferredSlices allowance render rest

theorem fit_preferred_slices_within_allowance (allowance : Nat) (render : α → String)
    (slices : List (α × α)) :
    renderedSlicesCost render (fitPreferredSlices allowance render slices) ≤ allowance := by
  induction slices generalizing allowance with
  | nil => simp [fitPreferredSlices, renderedSlicesCost]
  | cons first rest ih =>
      rcases first with ⟨preferred, fallback⟩
      simp only [fitPreferredSlices]
      split
      · have tail := ih (allowance - (render preferred).length)
        change (render preferred).length +
          renderedSlicesCost render
            (fitPreferredSlices (allowance - (render preferred).length) render rest) ≤ allowance
        omega
      · split
        · have tail := ih (allowance - (render fallback).length)
          change (render fallback).length +
            renderedSlicesCost render
              (fitPreferredSlices (allowance - (render fallback).length) render rest) ≤ allowance
          omega
        · exact ih allowance

def boundedPreferredSlices (allowance : Nat) (render : α → String) (slices : List (α × α)) :
    {fitted : List α // renderedSlicesCost render fitted ≤ allowance} :=
  ⟨fitPreferredSlices allowance render slices,
    fit_preferred_slices_within_allowance allowance render slices⟩

def dualSlicesCost (cost : α → Nat × Nat) : List α → Nat × Nat
  | [] => (0, 0)
  | first :: rest =>
      let tail := dualSlicesCost cost rest
      ((cost first).1 + tail.1, (cost first).2 + tail.2)

/-- Choose intact alternatives under both characters and actual UTF-8 bytes. -/
def fitDualSlices (chars bytes : Nat) (cost : α → Nat × Nat) : List (α × α) → List α
  | [] => []
  | (preferred, fallback) :: rest =>
      if (cost preferred).1 ≤ chars ∧ (cost preferred).2 ≤ bytes then
        preferred :: fitDualSlices (chars - (cost preferred).1) (bytes - (cost preferred).2) cost rest
      else if (cost fallback).1 ≤ chars ∧ (cost fallback).2 ≤ bytes then
        fallback :: fitDualSlices (chars - (cost fallback).1) (bytes - (cost fallback).2) cost rest
      else fitDualSlices chars bytes cost rest

theorem fit_dual_slices_within_allowances (chars bytes : Nat) (cost : α → Nat × Nat)
    (slices : List (α × α)) :
    (dualSlicesCost cost (fitDualSlices chars bytes cost slices)).1 ≤ chars ∧
    (dualSlicesCost cost (fitDualSlices chars bytes cost slices)).2 ≤ bytes := by
  induction slices generalizing chars bytes with
  | nil => simp [fitDualSlices, dualSlicesCost]
  | cons first rest ih =>
      rcases first with ⟨preferred, fallback⟩
      simp only [fitDualSlices]
      split
      · rename_i fits
        have tail := ih (chars - (cost preferred).1) (bytes - (cost preferred).2)
        simp only [dualSlicesCost]
        constructor <;> omega
      · split
        · rename_i fits
          have tail := ih (chars - (cost fallback).1) (bytes - (cost fallback).2)
          simp only [dualSlicesCost]
          constructor <;> omega
        · exact ih chars bytes

def boundedDualSlices (chars bytes : Nat) (cost : α → Nat × Nat) (slices : List (α × α)) :
    {fitted : List α // (dualSlicesCost cost fitted).1 ≤ chars ∧
      (dualSlicesCost cost fitted).2 ≤ bytes} :=
  ⟨fitDualSlices chars bytes cost slices, fit_dual_slices_within_allowances chars bytes cost slices⟩

/-- Fit the actual packet, including the topology shared by its evidence.
Only intact preferred/context alternatives enter the accumulator. Each
accepted prefix carries both bounds; no hypothetical omitted owner consumes
space and no later concatenation is assumed to have zero cost. -/
def fitPacketFrom (chars bytes : Nat) (cost : List α → Nat × Nat)
    (accepted : {items : List α // (cost items).1 ≤ chars ∧ (cost items).2 ≤ bytes}) :
    List (α × α) → {items : List α // (cost items).1 ≤ chars ∧ (cost items).2 ≤ bytes}
  | [] => accepted
  | (preferred, fallback) :: rest =>
      let next := accepted.val ++ [preferred]
      let measured := cost next
      if fits : measured.1 ≤ chars ∧ measured.2 ≤ bytes then
        fitPacketFrom chars bytes cost ⟨next, fits⟩ rest
      else
        let next := accepted.val ++ [fallback]
        let measured := cost next
        if fits : measured.1 ≤ chars ∧ measured.2 ≤ bytes then
          fitPacketFrom chars bytes cost ⟨next, fits⟩ rest
        else fitPacketFrom chars bytes cost accepted rest

def markPacketLevel (items : List (α × Nat)) (index level : Nat) : List (α × Nat) :=
  items.modify index fun item => (item.1, max item.2 level)

theorem packet_level_never_decreases (items : List (α × Nat)) (index level position : Nat) :
    (items[position]?.map Prod.snd).getD 0 ≤
      ((markPacketLevel items index level)[position]?.map Prod.snd).getD 0 := by
  unfold markPacketLevel
  by_cases same : index = position
  · subst position
    rw [List.getElem?_modify_eq]
    cases found : items[index]? with
    | none => simp
    | some item => simp [Nat.le_max_left]
  · rw [List.getElem?_modify_ne _ _ same]
    exact Nat.le_refl _

theorem packet_level_keeps_owners (items : List (α × Nat)) (index level : Nat) :
    (markPacketLevel items index level).map Prod.fst = items.map Prod.fst := by
  induction index generalizing items with
  | zero => cases items <;> simp [markPacketLevel, List.modify, List.modifyHead]
  | succ index ih =>
      cases items with
      | nil => simp [markPacketLevel, List.modify]
      | cons first rest =>
          simpa [markPacketLevel, List.modify] using congrArg (List.cons first.1) (ih rest)

def enrichPacketFrom (chars bytes : Nat) (cost : List (α × Nat) → Nat × Nat)
    (accepted : {items : List (α × Nat) // (cost items).1 ≤ chars ∧ (cost items).2 ≤ bytes}) :
    List (Nat × Nat) → {items : List (α × Nat) // (cost items).1 ≤ chars ∧ (cost items).2 ≤ bytes}
  | [] => accepted
  | (index, level) :: rest =>
      let next := markPacketLevel accepted.val index level
      let measured := cost next
      if fits : measured.1 ≤ chars ∧ measured.2 ≤ bytes then
        enrichPacketFrom chars bytes cost ⟨next, fits⟩ rest
      else enrichPacketFrom chars bytes cost accepted rest

/-- Enlarging an owned context cannot evict another admitted evidence owner. -/
theorem packet_enrichment_preserves_coverage (chars bytes : Nat)
    (cost : List (α × Nat) → Nat × Nat)
    (accepted : {items : List (α × Nat) // (cost items).1 ≤ chars ∧ (cost items).2 ≤ bytes})
    (steps : List (Nat × Nat)) :
    (enrichPacketFrom chars bytes cost accepted steps).val.map Prod.fst =
      accepted.val.map Prod.fst := by
  induction steps generalizing accepted with
  | nil => rfl
  | cons step rest ih =>
      simp only [enrichPacketFrom]
      split
      · exact (ih _).trans (packet_level_keeps_owners accepted.val step.1 step.2)
      · exact ih accepted

/-- Once a context level is admitted, any subsequent fitting/enrichment
schedule retains at least that level, even if a caller proposes a lower one. -/
theorem packet_enrichment_never_decreases (chars bytes : Nat)
    (cost : List (α × Nat) → Nat × Nat)
    (accepted : {items : List (α × Nat) // (cost items).1 ≤ chars ∧ (cost items).2 ≤ bytes})
    (steps : List (Nat × Nat)) (position : Nat) :
    (accepted.val[position]?.map Prod.snd).getD 0 ≤
      ((enrichPacketFrom chars bytes cost accepted steps).val[position]?.map Prod.snd).getD 0 := by
  induction steps generalizing accepted with
  | nil => exact Nat.le_refl _
  | cons step rest ih =>
      simp only [enrichPacketFrom]
      split
      · rename_i fits
        exact Nat.le_trans (packet_level_never_decreases accepted.val step.1 step.2 position)
          (ih ⟨markPacketLevel accepted.val step.1 step.2, fits⟩)
      · exact ih accepted

/-- Requested levels are a demand, not permission to fill unused capacity. -/
def requestedContextLevels (requested current : Nat) : List Nat :=
  (List.range requested).filterMap fun level =>
    if current < level + 1 then some (level + 1) else none

theorem requested_context_level_bounded (requested current level : Nat)
    (offered : level ∈ requestedContextLevels requested current) :
    current < level ∧ level ≤ requested := by
  simp only [requestedContextLevels] at offered
  obtain ⟨index, member, emitted⟩ := List.mem_filterMap.mp offered
  simp only [List.mem_range] at member
  split at emitted
  · simp only [Option.some.injEq] at emitted
    subst level
    omega
  · contradiction

/-- Reserve a source family's original minimum contexts together, then enrich
only to the caller's requested levels before considering the next family.
This preserves non-hit graph prerequisites and avoids turning free capacity
into demand for unrelated lower-ranked text. Every step pays the full frame. -/
def boundedFlexiblePacketSlices (chars bytes : Nat) (cost : List α → Nat × Nat)
    (slices : List (α × List α)) (priority : α → Nat)
    (preferredLevel : α → Nat := fun _ => 0)
    (coherence : α → Nat := fun _ => 0) : Option {items : List α //
      ((cost items).1 ≤ chars ∧ (cost items).2 ≤ bytes) ∧
      ∀ item ∈ items, ∃ plan ∈ slices, item = plan.1 ∨ item ∈ plan.2} :=
  if emptyFits : (cost []).1 ≤ chars ∧ (cost []).2 ≤ bytes then
    let ordered := fun (items : List (({plan : α × List α // plan ∈ slices} × Nat) × Nat)) =>
      items.mergeSort fun left right => left.1.2 ≤ right.1.2
    let materialize := fun (item : ({plan : α × List α // plan ∈ slices} × Nat) × Nat) =>
      if item.2 == 0 then item.1.1.val.1
      else item.1.1.val.2[item.2 - 1]?.getD item.1.1.val.1
    let admission := slices.attach.zipIdx.mergeSort fun left right =>
      priority left.1.val.1 ≤ priority right.1.val.1
    let packetCost := fun items => cost ((ordered items).map materialize)
    let groups := (admission.map fun origin => coherence origin.1.val.1).eraseDups
    let fitted := groups.foldl (fun accepted group =>
      let origins := admission.filter fun origin => coherence origin.1.val.1 == group
      let central := fitPacketFrom chars bytes packetCost accepted
        (origins.map fun origin => ((origin, 0), (origin, 0)))
      let ranked := central.val.zipIdx.filter (fun item =>
          coherence item.1.1.1.val.1 == group) |>.mergeSort fun left right => left.1.1.2 ≤ right.1.1.2
      let desired := fun item => min (preferredLevel item.1.1.val.1) item.1.1.val.2.length
      let levels := ranked.foldl (fun n item => max n (desired item.1)) 0
      let steps := (List.range levels).flatMap fun level =>
        ranked.filterMap fun (item, index) =>
          if (requestedContextLevels (desired item) item.2).contains (level + 1)
          then some (index, level + 1) else none
      enrichPacketFrom chars bytes packetCost central steps)
      ⟨[], by simpa [packetCost, ordered] using emptyFits⟩
    some ⟨(ordered fitted.val).map materialize, fitted.property, by
      intro item member
      rcases List.mem_map.mp member with ⟨origin, _, same⟩
      rw [← same]
      refine ⟨origin.1.1.val, origin.1.1.property, ?_⟩
      simp only [materialize]
      split
      · exact Or.inl rfl
      · cases found : origin.1.1.val.2[origin.2 - 1]? with
        | none => simp
        | some value =>
            simp only [Option.getD_some]
            exact Or.inr (List.mem_of_getElem? found)⟩
  else none

/-- Enrichment replaces only an already admitted owner. It cannot admit a
new owner, remove another owner, or exceed the same complete-packet budget. -/
def refineOwnedPacket [DecidableEq β] (chars bytes : Nat)
    (cost : List α → Nat × Nat) (owner : α → β)
    (accepted : {items : List α // (cost items).1 ≤ chars ∧ (cost items).2 ≤ bytes}) :
    List α → {items : List α // (cost items).1 ≤ chars ∧ (cost items).2 ≤ bytes}
  | [] => accepted
  | offered :: rest =>
      let next := accepted.val.map fun prior =>
        if owner prior = owner offered then offered else prior
      if fits : (cost next).1 ≤ chars ∧ (cost next).2 ≤ bytes then
        refineOwnedPacket chars bytes cost owner ⟨next, fits⟩ rest
      else refineOwnedPacket chars bytes cost owner accepted rest

theorem owned_replacement_preserves_domain [DecidableEq β]
    (owner : α → β) (items : List α) (offered : α) :
    (items.map (fun prior => if owner prior = owner offered then offered else prior)).map owner =
      items.map owner := by
  simp only [List.map_map]
  apply List.map_congr_left
  intro prior member
  dsimp only [Function.comp_def]
  split <;> simp_all

theorem owned_enrichment_preserves_domain [DecidableEq β]
    (chars bytes : Nat) (cost : List α → Nat × Nat) (owner : α → β)
    (accepted : {items : List α // (cost items).1 ≤ chars ∧ (cost items).2 ≤ bytes})
    (offers : List α) :
    (refineOwnedPacket chars bytes cost owner accepted offers).val.map owner =
      accepted.val.map owner := by
  induction offers generalizing accepted with
  | nil => rfl
  | cons offered rest ih =>
      simp only [refineOwnedPacket]
      split
      · exact (ih _).trans (owned_replacement_preserves_domain owner accepted.val offered)
      · exact ih accepted

theorem fitting_owner_is_complete_when_it_fits (allowance : Nat) (render : α → String)
    (preferred fallback : α) (rest : List (α × α))
    (fits : (render preferred).length ≤ allowance) :
    (fitPreferredSlices allowance render ((preferred, fallback) :: rest)).head? = some preferred := by
  simp [fitPreferredSlices, fits]

theorem identical_alternatives_preserve_whole_fitting (allowance : Nat) (render : α → String)
    (slices : List α) :
    fitPreferredSlices allowance render (slices.map fun slice => (slice, slice)) =
      fitWholeSlices allowance render slices := by
  induction slices generalizing allowance with
  | nil => simp [fitPreferredSlices, fitWholeSlices]
  | cons first rest ih =>
      simp only [List.map_cons, fitPreferredSlices, fitWholeSlices]
      by_cases fits : (render first).length ≤ allowance
      · simp [fits, ih]
      · simp [fits, ih]

def assemble (header footer : String) (slices : List String) : String :=
  header ++ "\n" ++ "\n".intercalate slices ++ footer

end Eggshell.Plugin

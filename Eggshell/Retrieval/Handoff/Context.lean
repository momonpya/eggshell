module

public import Eggshell.Retrieval.Handoff.Selection

@[expose] public section

namespace Eggshell.Plugin
open Lean

/-- Certified contiguous original characters around a meaning-ranked window.
This is evidence for an existing graph owner, not a new Outcome or completion. -/
structure EvidenceRange (source : String) where
  start : Nat
  stop : Nat
  ordered : start < stop
  within : stop ≤ source.length
  bounded : stop - start ≤ 2048

theorem EvidenceRange.coordinates_injective (left right : EvidenceRange source)
    (first : left.start = right.start) (last : left.stop = right.stop) : left = right := by
  cases left
  cases right
  cases first
  cases last
  rfl

instance : BEq (EvidenceRange source) where
  beq left right := left.start == right.start && left.stop == right.stop

instance : LawfulBEq (EvidenceRange source) where
  eq_of_beq := by
    intro left right same
    exact EvidenceRange.coordinates_injective left right
      (eq_of_beq (Bool.and_eq_true_iff.mp same).1) (eq_of_beq (Bool.and_eq_true_iff.mp same).2)
  rfl := by intro range; simp [BEq.beq]

instance : Hashable (EvidenceRange source) where
  hash range := hash (range.start, range.stop)

def EvidenceRange.text (range : EvidenceRange source) : String :=
  ((source.drop range.start).take (range.stop - range.start)).copy

theorem EvidenceRange.source_exact (range : EvidenceRange source) :
    range.text.toList = (source.toList.drop range.start).take (range.stop - range.start) := by
  simp [text]

theorem EvidenceRange.text_bounded (range : EvidenceRange source) :
    range.text.length ≤ 2048 := by
  have bounded := range.bounded
  rw [← String.length_toList, range.source_exact]
  simp only [List.length_take, List.length_drop, String.length_toList]
  omega

def EvidenceRange.around? (source : String) (center : Nat) : Option (EvidenceRange source) :=
  let start := min (center - 1024) (source.length - 2048)
  let stop := min source.length (start + 2048)
  if valid : start < stop ∧ stop ≤ source.length ∧ stop - start ≤ 2048 then
    some ⟨start, stop, valid.1, valid.2.1, valid.2.2⟩
  else none

/-- A connected source interval before transport segmentation. Its extent is
not a range-count limit: dense meaning positions share one interval, while
separate positions keep their individual ownership and numerical priority. -/
structure ContextSpan (source : String) where
  start : Nat
  stop : Nat
  ordered : start < stop
  within : stop ≤ source.length

def ContextSpan.covers (span : ContextSpan source) (position : Nat) : Prop :=
  span.start ≤ position ∧ position < span.stop

def EvidenceRange.covers (range : EvidenceRange source) (position : Nat) : Prop :=
  range.start ≤ position ∧ position < range.stop

instance (span : ContextSpan source) (position : Nat) : Decidable (span.covers position) :=
  inferInstanceAs (Decidable (_ ∧ _))

instance (range : EvidenceRange source) (position : Nat) : Decidable (range.covers position) :=
  inferInstanceAs (Decidable (_ ∧ _))

/-- Remove already transported positions without losing any new original data.
Changing the packet allocation must not retransmit a smaller view of old data. -/
def EvidenceRange.subtract (range covered : EvidenceRange source) : List (EvidenceRange source) :=
  let left := if ordered : range.start < min range.stop covered.start then
    [⟨range.start, min range.stop covered.start, ordered,
      by have := range.within; omega, by have := range.bounded; omega⟩]
    else []
  let right := if ordered : max range.start covered.stop < range.stop then
    [⟨max range.start covered.stop, range.stop, ordered,
      range.within, by have := range.bounded; omega⟩]
    else []
  left ++ right

theorem EvidenceRange.subtract_covers (range covered : EvidenceRange source) (position : Nat) :
    (∃ part ∈ range.subtract covered, part.covers position) ↔
      range.covers position ∧ ¬covered.covers position := by
  have := range.ordered
  have := covered.ordered
  unfold subtract
  split <;> split <;>
    simp_all [EvidenceRange.covers] <;> omega

def EvidenceRange.subtractAll (range : EvidenceRange source) :
    List (EvidenceRange source) → List (EvidenceRange source)
  | [] => [range]
  | first :: rest => (range.subtract first).flatMap (·.subtractAll rest)

theorem EvidenceRange.subtractAll_covers (range : EvidenceRange source)
    (covered : List (EvidenceRange source)) (position : Nat) :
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

structure RankedContext (source : String) where
  span : ContextSpan source
  priority : Nat

def RankedContext.connected (left right : RankedContext source) : Prop :=
  left.span.start ≤ right.span.stop ∧ right.span.start ≤ left.span.stop

instance (left right : RankedContext source) : Decidable (left.connected right) :=
  inferInstanceAs (Decidable (_ ∧ _))

def RankedContext.join (left right : RankedContext source)
    (_ : left.connected right) : RankedContext source :=
  {span := ⟨min left.span.start right.span.start, max left.span.stop right.span.stop,
      by have := left.span.ordered; have := right.span.ordered; omega,
      by have := left.span.within; have := right.span.within; omega⟩,
   priority := min left.priority right.priority}

/-- Joining connected source intervals neither loses a nominated character
nor invents a gap between them. This is the join used by the renderer. -/
theorem RankedContext.join_covers (left right : RankedContext source)
    (connected : left.connected right) (position : Nat) :
    (left.join right connected).span.covers position ↔
      left.span.covers position ∨ right.span.covers position := by
  simp only [join, ContextSpan.covers]
  unfold RankedContext.connected at connected
  omega

def coalesceContextFrom (current : RankedContext source) :
    List (RankedContext source) → List (RankedContext source)
  | [] => [current]
  | next :: rest =>
      if connected : current.connected next then
        coalesceContextFrom (current.join next connected) rest
      else current :: coalesceContextFrom next rest

theorem coalesce_context_covers (current : RankedContext source)
    (rest : List (RankedContext source)) (position : Nat) :
    (∃ item ∈ coalesceContextFrom current rest, item.span.covers position) ↔
      current.span.covers position ∨ ∃ item ∈ rest, item.span.covers position := by
  induction rest generalizing current with
  | nil => simp [coalesceContextFrom]
  | cons next rest ih =>
      simp only [coalesceContextFrom]
      split
      · rw [ih, RankedContext.join_covers]
        simp [or_assoc]
      · simp only [List.mem_cons, exists_eq_or_imp]
        rw [ih]

def ContextSpan.ranges (span : ContextSpan source) : List (EvidenceRange source) :=
  if bounded : span.stop - span.start ≤ 2048 then
    [⟨span.start, span.stop, span.ordered, span.within, bounded⟩]
  else
    let first : EvidenceRange source := ⟨span.start, span.start + 2048,
      by omega, by have := span.within; omega, by omega⟩
    let tail : ContextSpan source := ⟨span.start + 2048, span.stop,
      by omega, span.within⟩
    first :: tail.ranges
termination_by span.stop - span.start

/-- Segmentation is exact even for a dense cluster longer than one transport
range. It is not truncation to the first 2048 characters. -/
theorem ContextSpan.ranges_cover (span : ContextSpan source) (position : Nat) :
    (∃ range ∈ span.ranges, range.covers position) ↔ span.covers position := by
  rw [ContextSpan.ranges]
  split
  · simp [EvidenceRange.covers, ContextSpan.covers]
  · simp only [List.mem_cons, exists_eq_or_imp]
    rw [ContextSpan.ranges_cover]
    simp only [EvidenceRange.covers, ContextSpan.covers]
    omega
termination_by span.stop - span.start

/-- Convert the provider's existing 512-character windows to source-owned
intervals. No lexical predicate or new search is involved. -/
def meaningContext? (source : String) (workChars index priority : Nat) :
    Option (RankedContext source) :=
  (SourceWindow.project source.length workChars index).map fun span =>
    ⟨⟨span.first,span.last,span.ordered,span.within⟩,priority⟩

/-- These coordinates describe the real searched source slice, not a
larger presentation neighborhood. Work characters never become source cues. -/
theorem meaning_context_covers_exactly (source : String) (workChars index priority position : Nat) :
    (∃ cue, meaningContext? source workChars index priority = some cue ∧
      cue.span.covers position) ↔
    position < source.length ∧ index*384 ≤ workChars+position ∧
      workChars+position < index*384+512 := by
  rw [← SourceWindow.projected_covers_iff source.length workChars index position]
  unfold meaningContext?
  cases original : SourceWindow.project source.length workChars index with
  | none => simp
  | some span => simp [ContextSpan.covers]

def coalesceRankedContexts (contexts : List (RankedContext source)) : List (RankedContext source) :=
  let ordered := contexts.mergeSort fun left right => left.span.start ≤ right.span.start
  let groups := match ordered with
    | [] => []
    | first :: rest => coalesceContextFrom first rest
  groups.mergeSort fun left right => left.priority ≤ right.priority

theorem coalesce_ranked_contexts_covers (contexts : List (RankedContext source)) (position : Nat) :
    (∃ item ∈ coalesceRankedContexts contexts, item.span.covers position) ↔
      ∃ item ∈ contexts, item.span.covers position := by
  let ordered := contexts.mergeSort fun left right => left.span.start ≤ right.span.start
  have sorted : (∃ item ∈ ordered, item.span.covers position) ↔
      ∃ item ∈ contexts, item.span.covers position := by
    simp only [ordered, List.mem_mergeSort]
  unfold coalesceRankedContexts
  simp only [List.mem_mergeSort]
  change (∃ item ∈ (match ordered with
    | [] => []
    | first :: rest => coalesceContextFrom first rest), item.span.covers position) ↔ _
  cases equation : ordered with
  | nil => simpa [equation] using sorted
  | cons first rest =>
    rw [coalesce_context_covers]
    simpa only [equation, List.mem_cons, exists_eq_or_imp] using sorted

def meaningContextGroups (source : String) (workChars : Nat) (windows : List Nat) :
    List (RankedContext source) :=
  coalesceRankedContexts (windows.zipIdx.filterMap fun (index, priority) =>
    meaningContext? source workChars index priority)

def ContextSpan.widen (span : ContextSpan source) (allowance : Nat) : ContextSpan source :=
  let width := max (span.stop - span.start) (min allowance source.length)
  let center := (span.start + span.stop) / 2
  let start := min (center - width / 2) (source.length - width)
  let stop := min source.length (start + width)
  ⟨start, stop, by have := span.ordered; have := span.within; omega,
    by omega⟩

theorem ContextSpan.widen_covers (span : ContextSpan source) (allowance position : Nat)
    (original : span.covers position) : (span.widen allowance).covers position := by
  simp only [widen, ContextSpan.covers] at *
  have := span.ordered
  have := span.within
  omega

/-- A range budget is measured in source characters, not a fixed number of
ranges. Wide context is useful for a few isolated cues; many independent cues
receive compact context first. Coalesced dense cues are always kept together. -/
def expandedContextRanges (source : String) (workChars : Nat) (windows : List Nat)
    (characterBudget : Nat) : List (EvidenceRange source) :=
  let groups := meaningContextGroups source workChars windows
  let allowance := characterBudget / groups.length
  let planned := groups.map fun group => {group with span := group.span.widen allowance}
  -- Overlapping expansions are one original interval, never a reason to
  -- shrink both clues. Segmentation bounds transport pieces, not context.
  (coalesceRankedContexts planned).flatMap (·.span.ranges)

theorem expanded_context_ranges_cover_expansions (source : String) (workChars : Nat) (windows : List Nat)
    (characterBudget position : Nat) :
    (∃ range ∈ expandedContextRanges source workChars windows characterBudget, range.covers position) ↔
      ∃ group ∈ meaningContextGroups source workChars windows,
        (group.span.widen (characterBudget / (meaningContextGroups source workChars windows).length)).covers position := by
  let groups := meaningContextGroups source workChars windows
  let planned := groups.map fun group =>
    {group with span := group.span.widen (characterBudget / groups.length)}
  change (∃ range ∈ (coalesceRankedContexts planned).flatMap (·.span.ranges),
    range.covers position) ↔ _
  have segments : (∃ range ∈ (coalesceRankedContexts planned).flatMap (·.span.ranges),
      range.covers position) ↔ ∃ group ∈ coalesceRankedContexts planned, group.span.covers position := by
    constructor
    · rintro ⟨range, member, covers⟩
      obtain ⟨group, member, rangeMember⟩ := List.mem_flatMap.mp member
      exact ⟨group, member, (group.span.ranges_cover position).mp ⟨range, rangeMember, covers⟩⟩
    · rintro ⟨group, member, covers⟩
      obtain ⟨range, rangeMember, covers⟩ := (group.span.ranges_cover position).mpr covers
      exact ⟨range, List.mem_flatMap.mpr ⟨group, member, rangeMember⟩, covers⟩
  rw [segments, coalesce_ranked_contexts_covers]
  constructor
  · rintro ⟨item, present, covers⟩
    change item ∈ groups.map (fun group =>
      {group with span := group.span.widen (characterBudget / groups.length)}) at present
    obtain ⟨group, groupMember, equal⟩ := List.mem_map.mp present
    subst item
    exact ⟨group, groupMember, covers⟩
  · rintro ⟨group, member, covers⟩
    exact ⟨_, List.mem_map.mpr ⟨group, member, rfl⟩, covers⟩

def coreContextRanges (source : String) (workChars : Nat) (windows : List Nat) :
    List (EvidenceRange source) :=
  (meaningContextGroups source workChars windows).flatMap (·.span.ranges)

/-- Preserve the provider's order when budgeting a dense cue cluster.
Coalescing remains useful for the complete coverage oracle and expansion,
but splitting a coalesced span from its beginning loses the winning cue. -/
def rankedContextRanges (source : String) (workChars : Nat) (windows : List Nat) :
    List (EvidenceRange source) :=
  (windows.zipIdx.filterMap fun (index, priority) =>
    meaningContext? source workChars index priority).flatMap (·.span.ranges)

theorem core_context_ranges_covers (source : String) (workChars : Nat) (windows : List Nat)
    (position : Nat) :
    (∃ range ∈ coreContextRanges source workChars windows, range.covers position) ↔
      ∃ group ∈ meaningContextGroups source workChars windows, group.span.covers position := by
  constructor
  · rintro ⟨range, member, covers⟩
    obtain ⟨group, groupMember, rangeMember⟩ := List.mem_flatMap.mp member
    exact ⟨group, groupMember, (group.span.ranges_cover position).mp ⟨range, rangeMember, covers⟩⟩
  · rintro ⟨group, member, covers⟩
    obtain ⟨range, rangeMember, covers⟩ := (group.span.ranges_cover position).mpr covers
    exact ⟨range, List.mem_flatMap.mpr ⟨group, member, rangeMember⟩, covers⟩

theorem ranked_context_covers_core (source : String) (workChars : Nat) (windows : List Nat)
    (position : Nat) (covered : ∃ range ∈ coreContextRanges source workChars windows,
      range.covers position) :
    ∃ range ∈ rankedContextRanges source workChars windows, range.covers position := by
  have grouped := (core_context_ranges_covers source workChars windows position).mp covered
  change ∃ group ∈ coalesceRankedContexts (windows.zipIdx.filterMap fun (index, priority) =>
    meaningContext? source workChars index priority), group.span.covers position at grouped
  obtain ⟨cue, member, covers⟩ := (coalesce_ranked_contexts_covers _ position).mp grouped
  obtain ⟨range, rangeMember, covers⟩ := (cue.span.ranges_cover position).mpr covers
  exact ⟨range, List.mem_flatMap.mpr ⟨cue, member, rangeMember⟩, covers⟩

/-- Focus uses existing meaning-selected original data, never a generated
summary. Large results contribute their already selected source positions. -/
def sourceFocus? (owner : OutcomeEdge) (windows : List Nat) : Option String := do
  -- A provider without numerical source positions supplied no focus
  -- observation. Do not issue another potentially interactive query to it.
  if windows.isEmpty then none else do
    let source ← Matcher.atomText? owner.outcome
    if source.length ≤ 4096 then pure source else do
      let work ← Matcher.atomText? owner.work
      let ranges := coreContextRanges source (work.length + 1) windows
      if ranges.isEmpty then none else pure ("\n".intercalate (ranges.map (·.text)))

theorem source_focus_requires_original_positions (owner : OutcomeEdge) :
    sourceFocus? owner [] = none := by simp [sourceFocus?]

/-- Original meaning cues precede their extra context at every allowance.
Enlarging a connected interval cannot move a nominated cue behind peripheral
text. Extra ranges contain only positions not already in the cue intervals. -/
def contextRanges (source : String) (workChars : Nat) (windows : List Nat)
    (characterBudget : Nat) : List (EvidenceRange source) :=
  let core := coreContextRanges source workChars windows
  core ++ (expandedContextRanges source workChars windows characterBudget).flatMap (·.subtractAll core)

theorem context_ranges_keep_core_prefix (source : String) (workChars : Nat)
    (windows : List Nat) (characterBudget : Nat) :
    (coreContextRanges source workChars windows).IsPrefix
      (contextRanges source workChars windows characterBudget) := by
  exact ⟨_, rfl⟩

theorem context_ranges_cover_expansions (source : String) (workChars : Nat) (windows : List Nat)
    (characterBudget position : Nat) :
    (∃ range ∈ contextRanges source workChars windows characterBudget, range.covers position) ↔
      ∃ group ∈ meaningContextGroups source workChars windows,
        (group.span.widen (characterBudget / (meaningContextGroups source workChars windows).length)).covers position := by
  rw [← expanded_context_ranges_cover_expansions]
  let core := coreContextRanges source workChars windows
  let expanded := expandedContextRanges source workChars windows characterBudget
  change (∃ range ∈ core ++ expanded.flatMap (·.subtractAll core), range.covers position) ↔
    ∃ range ∈ expanded, range.covers position
  have coreInside : (∃ range ∈ core, range.covers position) →
      ∃ range ∈ expanded, range.covers position := by
    intro covered
    obtain ⟨group, member, covers⟩ := (core_context_ranges_covers source workChars windows position).mp covered
    exact (expanded_context_ranges_cover_expansions source workChars windows characterBudget position).mpr
      ⟨group, member, group.span.widen_covers _ position covers⟩
  constructor
  · rintro ⟨range, member, covers⟩
    rcases List.mem_append.mp member with central | extra
    · exact coreInside ⟨range, central, covers⟩
    · obtain ⟨parent, parentMember, partMember⟩ := List.mem_flatMap.mp extra
      exact ⟨parent, parentMember, ((parent.subtractAll_covers core position).mp
        ⟨range, partMember, covers⟩).1⟩
  · rintro ⟨parent, member, covers⟩
    by_cases central : ∃ range ∈ core, range.covers position
    · obtain ⟨range, rangeMember, covers⟩ := central
      exact ⟨range, List.mem_append.mpr (Or.inl rangeMember), covers⟩
    · have fresh : ∀ prior ∈ core, ¬prior.covers position := by
        intro prior present covered
        exact central ⟨prior, present, covered⟩
      obtain ⟨range, rangeMember, covers⟩ := (parent.subtractAll_covers core position).mpr ⟨covers, fresh⟩
      exact ⟨range, List.mem_append.mpr (Or.inr (List.mem_flatMap.mpr
        ⟨parent, member, rangeMember⟩)), covers⟩

theorem context_ranges_keep_nominated_position (source : String) (workChars : Nat)
    (windows : List Nat) (characterBudget position : Nat)
    (nominated : ∃ group ∈ meaningContextGroups source workChars windows, group.span.covers position) :
    ∃ range ∈ contextRanges source workChars windows characterBudget, range.covers position := by
  obtain ⟨group, member, covers⟩ := nominated
  exact (context_ranges_cover_expansions source workChars windows characterBudget position).mpr
    ⟨group, member, group.span.widen_covers _ position covers⟩

def encodedTextBody (text : String) : String :=
  (((Json.str text).compress.drop 1).dropEnd 1).copy

theorem encoded_text_body_exact (text : String) :
    encodedTextBody text =
      String.ofList (((Json.str text).compress.toList.drop 1).dropLast) := by
  apply String.ext
  simp [encodedTextBody, List.dropLast_eq_take]

def scalarPrefixHolds (source content : String) (first second : Nat) : Prop :=
  (source.take first).copy = "\"" ++ encodedTextBody ((content.take second).copy)

def scalarCharacterBody (char : Char) : String :=
  encodedTextBody (String.singleton char)

@[noinline] def scalarAsciiBodies : Vector String 128 :=
  Vector.ofFn fun index => scalarCharacterBody (Char.ofNat index.val)

def scalarCharacterBodyCached (char : Char) : String :=
  if h : char.toNat < 128 then scalarAsciiBodies[char.toNat] else scalarCharacterBody char

@[csimp] theorem scalarCharacterBody_compiled : scalarCharacterBody = scalarCharacterBodyCached := by
  funext char
  unfold scalarCharacterBodyCached
  split
  · simp [scalarAsciiBodies]
  · rfl

def encodedScalarCharacters (chars : List Char) : String :=
  String.join (chars.map scalarCharacterBody)

def ScalarEncoding (source content : String) : Prop :=
  source = "\"" ++ encodedScalarCharacters content.toList ++ "\""

inductive ScalarOccurrence (source content : String) (raw index : Nat) : Prop where
  | compare (checked : scalarPrefixHolds source content raw index) :
      ScalarOccurrence source content raw index
  | positions (checked : ScalarEncoding source content)
      (matched : (source.take raw).copy = "\"" ++ encodedScalarCharacters (content.toList.take index)) :
      ScalarOccurrence source content raw index

/-- Both display coordinates and serialized coordinates are owned by the same
stored string. Token-boundary alignment cannot create text or relabel a different
occurrence of identical text as the meaning-selected context. -/
structure DecodedEvidence (source : String) where
  decoded : DecodedToolText source
  content : EvidenceRange decoded.text
  original : EvidenceRange source
  reencoded : encodedTextBody content.text = original.text
  prefixExact : ScalarOccurrence source decoded.text original.start content.start

theorem decoded_evidence_source_exact (evidence : DecodedEvidence source) :
    evidence.content.text.toList = (evidence.decoded.text.toList.drop evidence.content.start).take
      (evidence.content.stop - evidence.content.start) := EvidenceRange.source_exact _

theorem decoded_evidence_reencodes_original (evidence : DecodedEvidence source) :
    encodedTextBody evidence.content.text = evidence.original.text := evidence.reencoded

theorem decoded_evidence_occurrence_bound (evidence : DecodedEvidence source) :
    ScalarOccurrence source evidence.decoded.text evidence.original.start evidence.content.start :=
  evidence.prefixExact

def encodedCharacterWidths (chars : List Char) : List (Nat × Nat) :=
  chars.zipIdx.map fun (char, index) => (index, (encodedTextBody (String.singleton char)).length)

def tableCharacterWidths (chars : List Char) : List (Nat × Nat) :=
  chars.zipIdx.map fun (char,index) => (index, JsonScalars.singletonLength char - 2)

@[csimp] theorem encodedCharacterWidths_compiled : encodedCharacterWidths = tableCharacterWidths := by
  funext chars
  unfold encodedCharacterWidths tableCharacterWidths
  congr 1
  funext entry
  simp [encoded_text_body_exact, JsonScalars.singletonLength, Nat.sub_sub, toJson, String.length_toList]

theorem scalarWidth_prefix_length (chars : List Char) (index : Nat) :
    (((encodedCharacterWidths chars).take index).map Prod.snd).sum =
      (encodedScalarCharacters (chars.take index)).length := by
  rw [List.map_take, encodedCharacterWidths, List.map_map]
  simp only [Function.comp_def]
  change ((List.map (fun entry => (scalarCharacterBody entry.1).length) chars.zipIdx).take index).sum = _
  have mapped : (chars.zipIdx.map (fun p => (scalarCharacterBody p.1).length)) =
      chars.map (fun c => (scalarCharacterBody c).length) := by
    change chars.zipIdx.map ((fun c => (scalarCharacterBody c).length) ∘ Prod.fst) = _
    rw [← List.map_map, List.zipIdx_map_fst]
  rw [mapped, ← List.map_take]
  simp [encodedScalarCharacters, String.length_join, List.map_map, Function.comp_def]

theorem checked_position_prefix (checked : ScalarEncoding source content)
    (coordinate : ScalarWidthIndex.Boundary (encodedCharacterWidths content.toList) raw index) :
    (source.take raw).copy = "\"" ++ encodedScalarCharacters (content.toList.take index) := by
  obtain ⟨width, tail, witness⟩ := coordinate
  obtain ⟨before, same, length⟩ := witness.split
  have found : (encodedCharacterWidths content.toList)[before.length]? = some (index,width) := by
    rw [← same, List.getElem?_append_right (Nat.le_refl _)]
    simp
  have ordinal : before.length = index := by
    have atIndex := congrArg (Option.map Prod.fst) found
    simp [encodedCharacterWidths, List.getElem?_zipIdx, Function.comp_def] at atIndex
    exact atIndex.2
  have beforeExact : (encodedCharacterWidths content.toList).take index = before := by
    rw [← ordinal, ← same, List.take_append_of_le_length (Nat.le_refl _), List.take_length]
  have widthExact : raw = 1 + (encodedScalarCharacters (content.toList.take index)).length := by
    rw [length, ← beforeExact, scalarWidth_prefix_length]
  have pieces : encodedScalarCharacters content.toList =
      encodedScalarCharacters (content.toList.take index) ++
      encodedScalarCharacters (content.toList.drop index) := by
    calc
      _ = encodedScalarCharacters (content.toList.take index ++ content.toList.drop index) :=
        congrArg encodedScalarCharacters (List.take_append_drop index content.toList).symm
      _ = _ := by simp only [encodedScalarCharacters, List.map_append, String.join_append]
  have sourceExact : source = ("\"" ++ encodedScalarCharacters (content.toList.take index)) ++
      (encodedScalarCharacters (content.toList.drop index) ++ "\"") := by
    rw [checked, pieces]
    simp [String.append_assoc]
  have offset : ("\"" ++ encodedScalarCharacters (content.toList.take index)).toList.length = raw := by
    simp [widthExact, String.length_toList, Nat.add_comm]
  apply String.ext
  rw [String.toList_copy_take, sourceExact, String.toList_append]
  exact List.take_left' offset

instance : DecidableRel (scalarPrefixHolds source content) :=
  let original := IndexedCharacters.make source
  let decoded := IndexedCharacters.make content
  fun first second =>
    decidable_of_iff (original.slice 0 first = "\"" ++ encodedTextBody (decoded.slice 0 second))
      (by simp only [IndexedCharacters.prefix_exact,scalarPrefixHolds])

def scalarPrefixDepth (source content : String) : Nat :=
  ((source.length + 1) * (content.length + 1)).log2 + 1

abbrev ScalarPrefixMemo (source content : String) :=
  PairDecisions (scalarPrefixHolds source content) (content.length + 1) (scalarPrefixDepth source content)

def checkScalarEncoding? (source content : String) : Option (PLift (ScalarEncoding source content)) :=
  if checked : source = "\"" ++ encodedScalarCharacters content.toList ++ "\"" then
    some ⟨checked⟩
  else none

/-- Request-local layout of one immutable scalar. The expensive canonical
encoding of each character is prepared once, not for each budget/range. -/
structure DecodedLayout (source : String) where
  decoded : DecodedToolText source
  chars : List Char
  charsExact : chars = decoded.text.toList
  widths : List (Nat × Nat)
  widthsExact : widths = encodedCharacterWidths chars
  pages : Thunk (ScalarWidthIndex.Pages widths)
  pagesExact : pages.get = ScalarWidthIndex.build widths
  original : IndexedCharacters source
  content : IndexedCharacters decoded.text
  encoding : Thunk (Option (PLift (ScalarEncoding source decoded.text)))
  encodingExact : encoding.get = checkScalarEncoding? source decoded.text
  prefixes : ScalarPrefixMemo source decoded.text

def DecodedLayout.make (decoded : DecodedToolText source) : DecodedLayout source :=
  let chars := decoded.text.toList
  let widths := encodedCharacterWidths chars
  ⟨decoded, chars, rfl, widths, rfl, ⟨fun _ => ScalarWidthIndex.build widths⟩, rfl,
    IndexedCharacters.make source, IndexedCharacters.make decoded.text,
    ⟨fun _ => checkScalarEncoding? source decoded.text⟩, rfl,
    PairDecisions.make _ (decoded.text.length + 1) (scalarPrefixDepth source decoded.text)⟩

theorem DecodedLayout.is_canonical (layout : DecodedLayout source) :
    layout = make layout.decoded := by
  cases layout with
  | mk decoded chars charsExact widths widthsExact pages pagesExact original content encoding encodingExact prefixes =>
    subst chars
    subst widths
    have same : pages = ⟨fun _ => ScalarWidthIndex.build (encodedCharacterWidths decoded.text.toList)⟩ :=
      Thunk.ext pagesExact
    subst pages
    have sameEncoding : encoding = ⟨fun _ => checkScalarEncoding? source decoded.text⟩ :=
      Thunk.ext encodingExact
    subst encoding
    rw [IndexedCharacters.is_canonical original, IndexedCharacters.is_canonical content,
      PairDecisions.is_canonical prefixes]
    rfl

def DecodedLayout.occurrence? (layout : DecodedLayout source) (raw index : Nat) :
    Option (PLift (ScalarOccurrence source layout.decoded.text raw index)) := do
  if let some encoding := layout.encoding.get then
    if let some boundary := ScalarWidthIndex.certify? layout.pages.get raw index then
      have same : layout.widths = encodedCharacterWidths layout.decoded.text.toList :=
        layout.widthsExact.trans (congrArg encodedCharacterWidths layout.charsExact)
      let coordinate : ScalarWidthIndex.Boundary (encodedCharacterWidths layout.decoded.text.toList) raw index :=
        same ▸ boundary.down
      return ⟨.positions encoding.down (checked_position_prefix encoding.down coordinate)⟩
  layout.prefixes.branch raw index (fun exact => some ⟨.compare exact⟩) (fun _ => none)

/-- Recorded line boundaries in the original scalar, including JSON escape
widths. These are presentation spans, not file identity or relevance gates. -/
def contextRecordSpans (source : String) (layout : Option (DecodedLayout source)) :
    List (ContextSpan source) := Id.run do
  let units := match layout with
    | some value => value.chars.zip (value.widths.map Prod.snd)
    | none => source.toList.map fun char => (char, 1)
  let mut position := if layout.isSome then 1 else 0
  let mut first := position
  let mut spans := []
  for (char, width) in units do
    position := position + width
    if char == '\n' then
      if valid : first < position ∧ position ≤ source.length then
        spans := (⟨first, position, valid.1, valid.2⟩ : ContextSpan source) :: spans
      first := position
  if valid : first < position ∧ position ≤ source.length then
    spans := (⟨first, position, valid.1, valid.2⟩ : ContextSpan source) :: spans
  return spans.reverse

structure ContextRowLookup (records : List (ContextSpan source)) where
  starts : BoundedRowSearch.Search ContextSpan.start records
  stops : BoundedRowSearch.Search ContextSpan.stop records

def ContextRowLookup.linear (records : List (ContextSpan source)) : ContextRowLookup records :=
  ⟨BoundedRowSearch.linear _ _,BoundedRowSearch.linear _ _⟩

def ContextRowLookup.indexed (records : List (ContextSpan source)) : ContextRowLookup records :=
  ⟨BoundedRowSearch.indexed _ _,BoundedRowSearch.indexed _ _⟩

theorem ContextRowLookup.canonical (lookup : ContextRowLookup records) :
    lookup = linear records := by
  cases lookup with
  | mk starts stops => rw [starts.canonical,stops.canonical]; rfl

abbrev ContextHeadLookup (heads : List (Nat × Option Nat)) :=
  BoundedRowSearch.Search Prod.fst heads

def ContextHeadLookup.linear (heads : List (Nat × Option Nat)) : ContextHeadLookup heads :=
  BoundedRowSearch.linear _ heads

def ContextHeadLookup.indexed (heads : List (Nat × Option Nat)) : ContextHeadLookup heads :=
  BoundedRowSearch.indexed _ heads

/-- Prefer complete adjacent records when they fit one bounded range. A very
long single record retains the explicitly partial original representation. -/
def recordContextRange (records : List (ContextSpan source)) (range : EvidenceRange source)
    (lookup : ContextRowLookup records := .linear records) : EvidenceRange source :=
  let first := lookup.stops.run false (range.start+1) source.length
    (fun record => record.start ≤ range.start && range.start < record.stop) (by
      intro record _ present
      simp only [Bool.and_eq_true,decide_eq_true_eq] at present
      exact ⟨present.2,record.within⟩)
  let last := lookup.stops.run false range.stop source.length
    (fun record => record.start < range.stop && range.stop ≤ record.stop) (by
      intro record _ present
      simp only [Bool.and_eq_true,decide_eq_true_eq] at present
      exact ⟨present.2,record.within⟩)
  let start := (first.map (·.start)).getD range.start
  let stop := (last.map (·.stop)).getD range.stop
  if valid : start ≤ range.start ∧ range.stop ≤ stop ∧ start < stop ∧
      stop ≤ source.length ∧ stop - start ≤ 2048 then
    ⟨start, stop, valid.2.2.1, valid.2.2.2.1, valid.2.2.2.2⟩
  else range

theorem record_context_retains_original (records : List (ContextSpan source))
    (range : EvidenceRange source) (position : Nat) (covered : range.covers position) :
    (recordContextRange records range).covers position := by
  unfold recordContextRange
  dsimp only
  split
  · rename_i bounds
    simp only [EvidenceRange.covers] at *
    exact ⟨Nat.le_trans bounds.1 covered.1, Nat.lt_of_lt_of_le covered.2 bounds.2.1⟩
  · exact covered

def decodedEvidenceUsing? (layout : DecodedLayout source) (requested : EvidenceRange source) :
    Option (DecodedEvidence source) := do
  let decoded := layout.decoded
  let mut position := 1
  let mut first := none
  let mut last := 0
  let mut rawStart := 0
  let mut rawStop := 0
  for (index, width) in layout.widths do
    if position ≥ requested.stop then break
    let next := position + width
    if requested.start ≤ position && next ≤ requested.stop then
      if first.isNone then
        first := some index
        rawStart := position
      last := index + 1
      rawStop := next
    position := next
  let start ← first
  if bounds : start < last ∧ last ≤ decoded.text.length ∧ last - start ≤ 2048 then
    let content : EvidenceRange decoded.text := ⟨start, last, bounds.1, bounds.2.1, bounds.2.2⟩
    -- Accumulated positions nominate coordinates only. Bounded reencoding
    -- and the prefix certificate validate the exact original occurrence.
    if rawBounds : rawStart < rawStop ∧ rawStop ≤ source.length ∧ rawStop - rawStart ≤ 2048 ∧
        requested.start ≤ rawStart ∧ rawStop ≤ requested.stop then
      let original : EvidenceRange source := ⟨rawStart, rawStop, rawBounds.1,
        rawBounds.2.1, rawBounds.2.2.1⟩
      if reencoded : encodedTextBody content.text = original.text then do
        let occurrence ← layout.occurrence? original.start content.start
        some ⟨decoded, content, original, reencoded, occurrence.down⟩
      else none
    else none
  else none

def decodedEvidenceFrom? (layout : DecodedLayout source) (requested : EvidenceRange source)
    (pos : Nat) (widths : List ScalarWidthIndex.Width) :
    Option (DecodedEvidence source) := do
  let decoded := layout.decoded
  let mut position := pos
  let mut first := none
  let mut last := 0
  let mut rawStart := 0
  let mut rawStop := 0
  for (index, width) in widths do
    if position ≥ requested.stop then break
    let next := position + width
    if requested.start ≤ position && next ≤ requested.stop then
      if first.isNone then
        first := some index
        rawStart := position
      last := index + 1
      rawStop := next
    position := next
  let start ← first
  if bounds : start < last ∧ last ≤ decoded.text.length ∧ last - start ≤ 2048 then
    let content : EvidenceRange decoded.text := ⟨start, last, bounds.1, bounds.2.1, bounds.2.2⟩
    -- Accumulated positions nominate coordinates only. Bounded reencoding
    -- and the prefix certificate validate the exact original occurrence.
    if rawBounds : rawStart < rawStop ∧ rawStop ≤ source.length ∧ rawStop - rawStart ≤ 2048 ∧
        requested.start ≤ rawStart ∧ rawStop ≤ requested.stop then
      let original : EvidenceRange source := ⟨rawStart, rawStop, rawBounds.1,
        rawBounds.2.1, rawBounds.2.2.1⟩
      layout.content.branch₂ content.start (content.stop - content.start)
        layout.original original.start (original.stop - original.start)
        (fun left right => encodedTextBody left = right)
        (fun reencoded => do
          let occurrence ← layout.occurrence? original.start content.start
          some ⟨decoded, content, original, reencoded, occurrence.down⟩)
        (fun _ => none)
    else none
  else none

theorem decodedEvidenceFrom_skip (layout : DecodedLayout source) (requested : EvidenceRange source)
    (pos i w : Nat) (rest : List ScalarWidthIndex.Width) (before : pos < requested.start) :
    decodedEvidenceFrom? layout requested pos ((i,w)::rest) =
      decodedEvidenceFrom? layout requested (pos+w) rest := by
  have inside := Nat.lt_trans before requested.ordered
  simp [decodedEvidenceFrom?, List.forIn_cons, Nat.not_le_of_lt inside,
    Nat.not_le_of_lt before]

def decodedEvidenceUsingIndexed? (layout : DecodedLayout source) (requested : EvidenceRange source) :
    Option (DecodedEvidence source) :=
  ScalarWidthIndex.lookup layout.pages.get requested.start (decodedEvidenceFrom? layout requested)

@[csimp] theorem decodedEvidenceUsingIndexed_compiled :
    @decodedEvidenceUsing? = @decodedEvidenceUsingIndexed? := by
  funext source layout requested
  unfold decodedEvidenceUsingIndexed?
  rw [ScalarWidthIndex.lookup_exact _ _ _ (decodedEvidenceFrom_skip layout requested)]
  simp only [decodedEvidenceUsing?, decodedEvidenceFrom?,
    IndexedCharacters.branch₂_exact, EvidenceRange.text]
  rfl

def decodedEvidence? (decoded : DecodedToolText source) (requested : EvidenceRange source) :
    Option (DecodedEvidence source) := decodedEvidenceUsing? (DecodedLayout.make decoded) requested

theorem decoded_layout_preserves_evidence (layout : DecodedLayout source)
    (requested : EvidenceRange source) :
    decodedEvidenceUsing? layout requested = decodedEvidence? layout.decoded requested := by
  unfold decodedEvidence?
  exact congrArg (fun prepared => decodedEvidenceUsing? prepared requested) layout.is_canonical

/-- Original offsets are accumulated while scanning, including canonical
JSON escape widths. Numbered tool-output gaps reset the structural hint, so
an earlier file or disjoint read cannot supply the next section's header. -/
def contextStructureHeads (source : String) (layout : Option (DecodedLayout source))
    (scopeLabels : Bool := false) :
    List (Nat × Option Nat) := Id.run do
  let units := match layout with
    | some value => value.chars.zip (value.widths.map Prod.snd)
    | none => source.toList.map fun char => (char, 1)
  let mut position := if layout.isSome then 1 else 0
  let mut first := position
  let mut line : List Char := []
  let mut rows : List (Nat × String) := []
  for (char, width) in units do
    if char == '\n' then
      rows := (first, String.ofList line.reverse) :: rows
      line := []
      first := position + width
    else line := char :: line
    position := position + width
  if !line.isEmpty then rows := (first, String.ofList line.reverse) :: rows
  let mut previous : Option Nat := none
  let mut previousDelimiter : Option Char := none
  let mut scopes : List (Nat × Nat) := []
  let mut heads : List (Nat × Option Nat) := []
  let ordered := rows.reverse
  let mut paragraph : Bool := ordered.length > 1
  for (offset, text) in ordered do
    let trimmed := text.toList.dropWhile (· == ' ')
    let digits := trimmed.takeWhile Char.isDigit
    let rest := trimmed.drop digits.length
    -- `nl` uses a tab and `rg -n` uses a colon. Both carry original line
    -- numbers; sparse hits and a change of representation break adjacency.
    -- Otherwise a following file's grep result can borrow the preceding
    -- file's function header and consume its whole context allowance.
    let delimiter := rest.head?.filter (fun char => char == '\t' || char == ':')
    let numbered := !digits.isEmpty && delimiter.isSome
    let number := if numbered then (String.ofList digits).toNat? else none
    let body := if numbered then String.ofList (rest.drop 1) else text
    if number.isSome && (number != previous.map (· + 1) || delimiter != previousDelimiter) then
      scopes := []
      heads := (offset, none) :: heads
      paragraph := true
    let blank := (body.toList.dropWhile (fun char => char == ' ' || char == '\t')).isEmpty
    let paragraphStart := paragraph && body.toList.head?.any (fun char => char != ' ' && char != '\t')
    -- Paragraph starts and explicit headings apply to prose, records and
    -- tool text as well as source code. Shape hints never admit a candidate,
    -- infer a relation or certify syntax/meaning. Single unstructured lines
    -- have no paragraph boundary; their ranked nearby context is sufficient.
    -- Indented scope labels belong to the original record too. Their
    -- conditions must precede a selected result, just as prose headings do.
    -- Numbered gaps above still reset this local hint; no relation or
    -- completion authority is inferred from indentation or punctuation.
    let label := String.ofList (body.toList.dropWhile (fun char => char == ' ' || char == '\t'))
    let scopeLabel := scopeLabels && label.endsWith ":" && label.toList.head?.any Char.isAlpha
    let indentation := (body.toList.takeWhile (fun char => char == ' ' || char == '\t')).length
    -- A monotone indentation stack prevents an earlier branch from lending
    -- its label to a following function or sibling record. Retain a still
    -- enclosing label when only an inner scope ends.
    if !blank && !scopeLabel then
      let enclosing := scopes.dropWhile (fun row => indentation <= row.1)
      if enclosing.length != scopes.length then
        heads := (offset, enclosing.head?.map Prod.snd) :: heads
      scopes := enclosing
    if scopeLabel && 0 < indentation then
      scopes := (indentation, offset) :: scopes.dropWhile (fun row => indentation <= row.1)
    if paragraphStart || body.startsWith "# " || body.startsWith "##" || scopeLabel ||
        (body.toList.head?.any Char.isAlpha && (body.contains '(' || body.endsWith ":")) then
      heads := (offset, some offset) :: heads
    paragraph := blank
    previous := number
    previousDelimiter := if numbered then delimiter else none
  return heads.reverse

structure ContextLayout (source : String) where
  decoded : Option (DecodedLayout source)
  records : List (ContextSpan source)
  heads : List (Nat × Option Nat)

def ContextLayout.make (source : String) : ContextLayout source :=
  let decoded := (decodedToolText? source).map DecodedLayout.make
  ⟨decoded, contextRecordSpans source decoded, contextStructureHeads source decoded⟩

/-- Demand and alternative rendering can share one layout of the identical
original. Keep it lazy so whole observations do not trigger an extra scan. -/
abbrev ContextLayoutCache := Option (Σ source : String,
  {layout : Thunk (ContextLayout source) // layout.get = ContextLayout.make source})

def ContextLayoutCache.forOwner (owner : OutcomeEdge) : ContextLayoutCache :=
  (Matcher.atomText? owner.outcome).map fun source => ⟨source, ⟨⟨fun _ => ContextLayout.make source⟩,rfl⟩⟩

def ContextLayoutCache.lookup (cache : ContextLayoutCache) (source : String) : ContextLayout source :=
  match cache with
  | none => ContextLayout.make source
  | some ⟨stored, layout⟩ =>
    if exact : source = stored then exact ▸ layout.val.get else ContextLayout.make source

theorem ContextLayoutCache.lookup_exact (cache : ContextLayoutCache) (source : String) :
    cache.lookup source = ContextLayout.make source := by
  cases cache with
  | none => rfl
  | some entry =>
    obtain ⟨stored,layout⟩ := entry
    by_cases equal : source = stored
    · subst source
      simpa [lookup] using layout.property
    · simp only [lookup, dif_neg equal]

theorem ContextLayoutCache.lookup_fun_exact (cache : ContextLayoutCache) :
    cache.lookup = ContextLayout.make := funext (cache.lookup_exact)

/-- A locator in historical prose is only a hint into an already loaded
observation with the same recorded dependency. It is never followed as a path. -/
def citedLineNumbers (texts : List String) (relative : String) : List Nat :=
  if !SourceEvidence.safeRelative relative then [] else
    (texts.flatMap fun text => [relative ++ ":", relative ++ "#L"].flatMap fun marker =>
      ((text.splitOn marker).drop 1).filterMap fun rest =>
        (String.ofList (rest.toList.takeWhile Char.isDigit)).toNat?).eraseDups

/-- Resolve only hints into the declared dependency of this observation. -/
def citedLineIntervals (text relative : String) : List (Nat × Nat) :=
  if !SourceEvidence.safeRelative relative then [] else
    (Synapses.Extraction.markdownLinks text).filterMap fun link =>
      Synapses.Extraction.linkedInterval? link.label link.destination relative link.adjacent

def observedLineNumber? (text : String) : Option (Nat × Char) := do
  let chars := text.toList.dropWhile (· == ' ')
  let digits := chars.takeWhile Char.isDigit
  if digits.isEmpty then none else do
    let number ← (String.ofList digits).toNat?
    let delimiter ← (chars.drop digits.length).head?
    if delimiter == '\t' || delimiter == ':' then some (number, delimiter) else none

/-- Independent numbered read ranges have explicit discontinuities. Keep a
short complete companion range when the same original observation supports
a citation; this also handles multi-file reads without guessing source syntax.
All offsets remain in the canonical saved scalar, including JSON escapes. -/
def observedNumberedSegments (source : String) (layout : Option (DecodedLayout source)) :
    List (ContextSpan source × List Nat) := Id.run do
  let text := layout.map (·.decoded.text) |>.getD source
  let rows := (contextRecordSpans source layout).zip (text.splitOn "\n")
  let mut groups : List (ContextSpan source × List Nat) := []
  let mut previous : Option (Nat × Char) := none
  for (span, text) in rows do
    match observedLineNumber? text with
    | none => previous := none
    | some (number, delimiter) =>
        if previous == some (number - 1, delimiter) && number > 0 then
          match groups with
          | (first, numbers) :: rest =>
              if valid : first.start < span.stop then
                groups := (⟨first.start, span.stop, valid, span.within⟩, number :: numbers) :: rest
              else groups := (span, [number]) :: groups
          | [] => groups := [(span, [number])]
        else groups := (span, [number]) :: groups
        previous := some (number, delimiter)
  return groups.reverse.map fun (span, numbers) => (span,numbers.reverse)

/-- Existing directory positions covering an original observed scalar span. -/
def observedSpanWindows (workChars : Nat) (span : ContextSpan source) : List Nat :=
  let first := (workChars + span.start) / 384
  let last := (workChars + span.stop - 1) / 384
  (List.range (last + 1 - first)).map (· + first)

/-- Literal native read metadata can locate an unnumbered observation too.
Only a single fixed numeric print range is understood. Existing shell parsing
rejects expansions and operators; unsupported output ends the projected prefix.
This is a data-selection hint, never an equation for external shell behavior. -/
def literalReadRange? (segment : String) : Option (String × Nat × Nat) := do
  let words ← SourceEvidence.literalWords? segment
  match words with
  | ["sed", "-n", program, file] =>
      if !program.endsWith "p" then none else do
        let bounds := (program.dropEnd 1).copy.splitOn ","
        let (first, last) ← match bounds with
          | [first, last] => do pure (← first.toNat?, ← last.toNat?)
          | [line] => do let value ← line.toNat?; pure (value,value)
          | _ => none
        if first > 0 && first ≤ last then some (file,first,last) else none
  | _ => none

def nativeReadPrefix (work : String) : List (String × Nat × Nat) := Id.run do
  let input := Json.parse ("\n".intercalate ((work.splitOn "\n").drop 1)) |>.toOption
  let command := input.bind fun input =>
    (input.getObjValAs? String "command").toOption.orElse
      (fun _ => (input.getObjValAs? String "cmd").toOption)
  let segments := command.bind SourceEvidence.sequenceSegments? |>.getD []
  let mut result := []
  for segment in segments do
    let some range := literalReadRange? segment | return result
    result := result ++ [range]
  return result

/-- Project the recorded read prefix into existing original scalar rows.
No file is opened. Every returned range is an actual bounded observation;
the external command/OS relation remains advisory and freshness is separate. -/
def nativeReadRows (source : String) (layout : Option (DecodedLayout source))
    (work : String) (records : List SourceEvidence.Record) :
    List (ContextSpan source × Nat) := Id.run do
  let rows := (contextRecordSpans source layout).toArray
  let files := (records.flatMap (·.files)).map (·.relative)
  let mut offset := 0
  let mut result := []
  for (file, first, last) in nativeReadPrefix work do
    let count := last + 1 - first
    if count > rows.size - offset then return result.reverse
    if files.any (fun relative => file == relative || file.endsWith ("/" ++ relative)) then
      for i in List.range count do
        if let some span := rows[offset + i]? then
          result := (span,first+i) :: result
    offset := offset + count
  return result.reverse

/-- A long interpretation cannot hide another admitted interpretation's
references behind all of its own. No history timestamp or source language is
needed: visit each original list once per depth. -/
def balancedReferenceNumbers (rows : List (List Nat)) : List Nat :=
  let depths := rows.foldl (fun n row => max n row.length) 0
  ((List.range depths).flatMap fun depth => rows.filterMap (·[depth]?)).eraseDups

/-- Resolve prose citations only against recorded source dependencies and
original numbered rows. Ambiguous multi-file row numbers can offer multiple
original ranges, but cannot assert file identity or completion. -/
def citedObservationCoordinates (texts : List String) (owner : OutcomeEdge)
    (records : List SourceEvidence.Record) : Option (Nat × List Nat) := Id.run do
  let numbers := balancedReferenceNumbers (texts.map fun text =>
    ((records.flatMap (·.files)).flatMap fun file => citedLineNumbers [text] file.relative).eraseDups)
  if numbers.isEmpty then return none
  let some source := Matcher.atomText? owner.outcome | return none
  let some work := Matcher.atomText? owner.work | return none
  let layout := (decodedToolText? source).map DecodedLayout.make
  let text := layout.map (·.decoded.text) |>.getD source
  let rows := (contextRecordSpans source layout).zip (text.splitOn "\n")
  let native := nativeReadRows source layout work records
  let indexed := numbers.zipIdx.filterMap fun (number, priority) =>
    let spans := (rows.filterMap fun (span, row) =>
      if (observedLineNumber? row).any (·.1 == number) then some span else none) ++
      (native.filterMap fun (span, line) => if line == number then some span else none)
    if spans.isEmpty then none else some (priority,spans)
  let some first := indexed.head? | return none
  let cited := indexed.flatMap Prod.snd
  let compact := (observedNumberedSegments source layout).filterMap fun (span, rows) =>
    if rows.length > 1 && span.stop - span.start ≤ 2048 then some span else none
  return some (first.1,((cited ++ compact).flatMap (observedSpanWindows (work.length + 1))).eraseDups)

/-- Preserve the producer's actual nomination rank for each projected
window. Only already admitted, graph-reachable observations are supplied.
Neither a citation nor its rank adds equality or completion authority. -/
def rankedCitedObservationCoordinates (texts : List (Nat × String)) (owner : OutcomeEdge)
    (records : List SourceEvidence.Record) : Option
      (Nat × List Nat × List (Nat × Nat) × List (Nat × List (Nat × Nat))) := Id.run do
  let some source := Matcher.atomText? owner.outcome | return none
  let some work := Matcher.atomText? owner.work | return none
  let layout := (decodedToolText? source).map DecodedLayout.make
  let text := layout.map (·.decoded.text) |>.getD source
  let rows := (contextRecordSpans source layout).zip (text.splitOn "\n")
  let native := nativeReadRows source layout work records
  let mut hints : List (Nat × Nat) := []
  let mut groups : List (Nat × List (Nat × Nat)) := []
  for (priority,parent) in texts do
    let intervals := ((records.flatMap (·.files)).flatMap fun file =>
      citedLineIntervals parent file.relative).eraseDups
    for (first,last) in intervals do
      -- Filter finite saved rows, never enumerate an untrusted interval.
      let numbered := (rows.filterMap fun (span,row) => do
        let (number,_) ← observedLineNumber? row
        if first ≤ number && number ≤ last then some (number,span) else none) ++
        (native.filterMap fun (span,number) =>
          if first ≤ number && number ≤ last then some (number,span) else none)
      let spans := numbered.map Prod.snd
      -- Completeness counts the finite stored row domain; it never expands
      -- citation-controlled line bounds into a new allocation or file read.
      if (numbered.map Prod.fst).eraseDups.length == last-first+1 && !spans.isEmpty then
        let original := (spans.map fun span => (span.start,span.stop)).eraseDups
        if !groups.contains (priority,original) then groups := groups ++ [(priority,original)]
      for position in (spans.flatMap (observedSpanWindows (work.length+1))).eraseDups do
        match hints.find? (·.1 == position) with
        | none => hints := hints ++ [(position,priority)]
        | some (_,old) => if priority < old then
            hints := hints.map fun row => if row.1 == position then (position,priority) else row
  let some first := hints.head? | return none
  return some (first.2,hints.map Prod.fst,hints,groups)

def citedObservationWindows (texts : List String) (owner : OutcomeEdge)
    (records : List SourceEvidence.Record) : List Nat :=
  (citedObservationCoordinates texts owner records).map Prod.snd |>.getD []

def structureContextRanges (source : String) (workChars : Nat) (windows : List Nat)
    (heads : List (Nat × Option Nat)) : List (Nat × EvidenceRange source) :=
  (meaningContextGroups source workChars windows).filterMap fun group => do
    let center := (group.span.start + group.span.stop) / 2
    let head ← (heads.takeWhile (fun row => row.1 ≤ center)).getLast?
    let start ← head.2
    let stop := min source.length (start + 512)
    if valid : start < stop ∧ stop ≤ source.length then
      some (group.priority, ⟨start, stop, valid.1, valid.2, by omega⟩)
    else none

/-- A clipped prefix of a huge single record is not a complete section
header. Only a complete original starting record may reserve prerequisite
space; ordinary surrounding context remains eligible separately. -/
def completeStructureContexts (records : List (ContextSpan source))
    (heads : List (Nat × EvidenceRange source))
    (lookup : ContextRowLookup records := .linear records) : List (Nat × EvidenceRange source) :=
  heads.filter fun head => (lookup.starts.run false head.2.start head.2.start
    (fun record => record.start == head.2.start && record.stop ≤ head.2.stop) (by
      intro record _ found
      simp only [Bool.and_eq_true,beq_iff_eq,decide_eq_true_eq] at found
      simp [found.1])).isSome

theorem complete_structure_was_original (records : List (ContextSpan source))
    (heads : List (Nat × EvidenceRange source)) (head : Nat × EvidenceRange source)
    (present : head ∈ completeStructureContexts records heads) : head ∈ heads :=
  (List.mem_filter.mp present).1

/-- A nearby recorded paragraph/function start is part of the observation,
not optional peripheral data. This keeps a result with its invocation or
precondition, using only bounded original positions from the same section. -/
def prerequisiteContextRange (records : List (ContextSpan source))
    (heads : List (Nat × Option Nat)) (range : EvidenceRange source)
    (lookup : ContextRowLookup records := .linear records)
    (headLookup : ContextHeadLookup heads := .linear heads) : EvidenceRange source :=
  let complete := recordContextRange records range lookup
  let preceding := (heads.takeWhile (fun row => row.1 ≤ complete.start)).reverse
  let first := preceding.head?.bind Prod.snd |>.getD complete.start
  let lower := (headLookup.run true 0 complete.start
    (fun row => row.2.isNone && row.1 ≤ complete.start) (by
      intro row _ found
      simp only [Bool.and_eq_true,decide_eq_true_eq] at found
      exact ⟨Nat.zero_le _,found.2⟩)).map Prod.fst |>.getD 0
  -- Inputs and results may be separated by a blank record. The immediately
  -- preceding bounded paragraph is retained, without crossing a file/read gap.
  let prior := (preceding.dropWhile (fun row => first ≤ row.1)).head?.bind Prod.snd
  let start := match prior with
    | some position => if lower ≤ position && complete.stop - position ≤ 2048 then position else first
    | none => first
  if valid : start ≤ complete.start ∧ start < complete.stop ∧
      complete.stop - start ≤ 2048 then
    ⟨start, complete.stop, valid.2.1, complete.within, valid.2.2⟩
  else complete

theorem prerequisite_context_keeps_cue (records : List (ContextSpan source))
    (heads : List (Nat × Option Nat)) (range : EvidenceRange source) (position : Nat)
    (covered : range.covers position) :
    (prerequisiteContextRange records heads range).covers position := by
  have complete := record_context_retains_original records range position covered
  unfold prerequisiteContextRange
  dsimp only
  split
  · rename_i valid
    change _ ≤ position ∧ position < (recordContextRange records range).stop
    exact ⟨Nat.le_trans valid.1 complete.1, complete.2⟩
  · exact complete

/-- Pair a selected observation with nearby complete records. The existing
2048-character range bound remains. Numbered discontinuities bound the local
neighborhood; adjacent files cannot supply its prerequisites. -/
def coherentRecordContext (records : List (ContextSpan source))
    (heads : List (Nat × Option Nat)) (range : EvidenceRange source)
    (allowance : Nat := 2048) (balanced : Bool := false)
    (lookup : ContextRowLookup records := .linear records)
    (headLookup : ContextHeadLookup heads := .linear heads) : EvidenceRange source :=
  let lower := (headLookup.run true 0 range.start
    (fun row => row.2.isNone && row.1 ≤ range.start) (by
      intro row _ found
      simp only [Bool.and_eq_true,decide_eq_true_eq] at found
      exact ⟨Nat.zero_le _,found.2⟩)).map Prod.fst |>.getD 0
  let upper := ((heads.find? fun row => row.2.isNone && range.stop ≤ row.1).map Prod.fst).getD source.length
  let width := max (range.stop - range.start) (min allowance 2048)
  let spare := width - (range.stop - range.start)
  let initialBefore := min (if balanced then spare / 2 else 2 * spare / 3) (range.start - lower)
  let after := min (spare - initialBefore) (upper - range.stop)
  let before := min (spare - after) (range.start - lower)
  let first := max lower (range.start - before)
  let containing := (lookup.stops.run false (first+1) source.length
    (fun record => lower ≤ record.start && record.start ≤ first &&
      first < record.stop && range.stop - record.start ≤ width) (by
      intro record _ found
      simp only [Bool.and_eq_true,decide_eq_true_eq] at found
      exact ⟨by omega,record.within⟩)).map (·.start)
  -- Align to the complete record containing the requested start. Rounding
  -- forward can silently lose its condition line. Shift the other boundary
  -- within the same allowance instead of increasing the delivery budget.
  let start := containing.getD ((lookup.starts.run false first range.start
    (fun record => first ≤ record.start && record.start ≤ range.start) (by
      intro record _ found
      simpa only [Bool.and_eq_true,decide_eq_true_eq] using found)).map (·.start) |>.getD range.start)
  let last := min upper (start + width)
  let stop := (lookup.stops.run true range.stop last
    (fun record => range.stop ≤ record.stop && record.stop ≤ last) (by
      intro record _ found
      simpa only [Bool.and_eq_true,decide_eq_true_eq] using found)).map (·.stop) |>.getD range.stop
  if valid : start ≤ range.start ∧ range.stop ≤ stop ∧ start < stop ∧
      stop ≤ source.length ∧ stop - start ≤ 2048 then
    ⟨start, stop, valid.2.2.1, valid.2.2.2.1, valid.2.2.2.2⟩
  else recordContextRange records range lookup

theorem coherent_record_context_keeps_cue (records : List (ContextSpan source))
    (heads : List (Nat × Option Nat)) (range : EvidenceRange source) (position : Nat)
    (covered : range.covers position) (allowance : Nat := 2048) (balanced : Bool := false) :
    (coherentRecordContext records heads range allowance balanced).covers position := by
  cases balanced
  all_goals
    unfold coherentRecordContext
    dsimp only
    simp only [Bool.false_eq_true, ↓reduceIte]
    split
    · rename_i bounds
      simp only [EvidenceRange.covers] at *
      exact ⟨Nat.le_trans bounds.1 covered.1, Nat.lt_of_lt_of_le covered.2 bounds.2.1⟩
    · exact record_context_retains_original records range position covered

def coherentContextRanges (source : String) (ranges : List (EvidenceRange source)) :
    List (EvidenceRange source) :=
  let layout := (decodedToolText? source).map DecodedLayout.make
  ranges.map (coherentRecordContext (contextRecordSpans source layout)
    (contextStructureHeads source layout))

/-- Name source scans before the partially applied function. Its default
argument otherwise puts those scans inside every range's map iteration. -/
def coherentContextRangesFast (source : String) (ranges : List (EvidenceRange source)) :
    List (EvidenceRange source) :=
  let layout := (decodedToolText? source).map DecodedLayout.make
  let records := contextRecordSpans source layout
  let heads := contextStructureHeads source layout
  ranges.map (coherentRecordContext records heads)

@[csimp] theorem coherentContextRanges_compiled : @coherentContextRanges = @coherentContextRangesFast := by
  rfl

theorem coherent_context_ranges_keep_cues (source : String)
    (ranges : List (EvidenceRange source)) (position : Nat)
    (covered : ∃ range ∈ ranges, range.covers position) :
    ∃ range ∈ coherentContextRanges source ranges, range.covers position := by
  obtain ⟨range, member, covered⟩ := covered
  refine ⟨_, List.mem_map.mpr ⟨range, member, rfl⟩, ?_⟩
  exact coherent_record_context_keeps_cue _ _ range position covered

def contextRangesWithStructurePrepared (source : String) (workChars : Nat) (windows : List Nat)
    (budget : Nat) (heads : List (Nat × EvidenceRange source))
    (coherent : List (EvidenceRange source)) : List (EvidenceRange source) :=
  -- Keep a ranked observation's local conditions/results together before
  -- taking lower-ranked cues. The exact old core is a fallback, and the
  -- fitter subtracts overlapping original positions before charging them.
  rankedContextRanges source workChars windows ++ coherent ++
    coreContextRanges source workChars windows ++ heads.map Prod.snd ++
    (expandedContextRanges source workChars windows budget).flatMap
      (·.subtractAll (coreContextRanges source workChars windows))

def contextRangesWithStructure (source : String) (workChars : Nat) (windows : List Nat)
    (budget : Nat) (heads : List (Nat × EvidenceRange source)) : List (EvidenceRange source) :=
  contextRangesWithStructurePrepared source workChars windows budget heads
    (coherentContextRanges source (rankedContextRanges source workChars windows))

theorem structured_context_ranked_prefix (source : String) (workChars : Nat)
    (windows : List Nat) (budget : Nat) (heads : List (Nat × EvidenceRange source)) :
    (rankedContextRanges source workChars windows).IsPrefix
      (contextRangesWithStructure source workChars windows budget heads) := by
  exact ⟨coherentContextRanges source (rankedContextRanges source workChars windows) ++
    coreContextRanges source workChars windows ++ heads.map Prod.snd ++
    (expandedContextRanges source workChars windows budget).flatMap
    (·.subtractAll (coreContextRanges source workChars windows)),
    by simp [contextRangesWithStructure, contextRangesWithStructurePrepared, List.append_assoc]⟩

theorem structured_context_keeps_core_ranges (source : String) (workChars : Nat)
    (windows : List Nat) (budget : Nat) (heads : List (Nat × EvidenceRange source))
    (range : EvidenceRange source) (original : range ∈ coreContextRanges source workChars windows) :
    range ∈ contextRangesWithStructure source workChars windows budget heads := by
  simp [contextRangesWithStructure, contextRangesWithStructurePrepared, original]

theorem structured_context_keeps_ranked_ranges (source : String) (workChars : Nat)
    (windows : List Nat) (budget : Nat) (heads : List (Nat × EvidenceRange source))
    (range : EvidenceRange source) (original : range ∈ rankedContextRanges source workChars windows) :
    range ∈ contextRangesWithStructure source workChars windows budget heads := by
  simp [contextRangesWithStructure, contextRangesWithStructurePrepared, original]

theorem structure_context_keeps_planned_positions (source : String) (workChars : Nat)
    (windows : List Nat) (budget position : Nat) (heads : List (Nat × EvidenceRange source))
    (planned : ∃ range ∈ contextRanges source workChars windows budget, range.covers position) :
    ∃ range ∈ contextRangesWithStructure source workChars windows budget heads, range.covers position := by
  obtain ⟨range, member, covers⟩ := planned
  rcases List.mem_append.mp member with core | expanded
  · exact ⟨range, structured_context_keeps_core_ranges _ _ _ _ _ _ core, covers⟩
  · exact ⟨range, List.mem_append_right _ expanded, covers⟩

inductive EvidenceView (source : String) where
  | original (range : EvidenceRange source)
  | decoded (evidence : DecodedEvidence source)

def EvidenceView.range : EvidenceView source → EvidenceRange source
  | .original range => range
  | .decoded evidence => evidence.original

def EvidenceView.render : EvidenceView source → String
  | .original range => range.text
  | .decoded evidence => "  DECODED JSON STRING DATA\n" ++ evidence.content.text

def EvidenceView.fromRange (decoded : Option (DecodedToolText source))
    (range : EvidenceRange source) : EvidenceView source :=
  match decoded.bind (decodedEvidence? · range) with
  | some evidence => .decoded evidence
  | none => .original range

/-- Meaning rank chooses what to send; original source order explains how
those observations fit together. Sort only after selection/acknowledgement
subtraction, without changing data, provenance, positions or allocation. -/
def sourceOrderedEvidence (views : List (EvidenceView source)) : List (EvidenceView source) :=
  views.mergeSort (fun left right => left.range.start ≤ right.range.start)

theorem source_order_keeps_original_views (views : List (EvidenceView source)) :
    (sourceOrderedEvidence views).Perm views :=
  List.mergeSort_perm _ _

theorem source_order_cost_unchanged (views : List (EvidenceView source))
    (cost : EvidenceView source → Nat) :
    ((sourceOrderedEvidence views).map cost).sum = (views.map cost).sum := by
  exact ((source_order_keeps_original_views views).map cost).sum_nat

def evidenceRangeKey (owner : OutcomeEdge) (range : EvidenceRange source) : String :=
  "e:" ++ relationKey owner.relation ++ ":" ++ relationKey owner.outcome ++
    s!":{range.start}:{range.stop}"

/-- Only acknowledged intervals for this exact original owner/result can
remove data. Invalid, foreign and out-of-source receipts have no effect. -/
def deliveredEvidenceRanges (owner : OutcomeEdge) (source : String)
    (delivered : List String) : List (EvidenceRange source) :=
  delivered.filterMap fun key => do
    let ["e", relation, outcome, first, last] := key.splitOn ":" | none
    if relation != relationKey owner.relation || outcome != relationKey owner.outcome then none else do
      let start ← first.toNat?
      let stop ← last.toNat?
      if valid : start < stop ∧ stop ≤ source.length ∧ stop - start ≤ 2048 then
        some ⟨start, stop, valid.1, valid.2.1, valid.2.2⟩
      else none

/-- The actual accepted original ranges carry their aggregate bound. The
number of ranges may vary freely; Unicode/frame bytes are charged separately
by the existing full-packet fitter. -/
structure ContextSelection (source : String) (budget : Nat) where
  views : List (EvidenceView source)
  used : Nat
  exact : used = (views.map fun view => view.range.stop - view.range.start).sum
  bounded : used ≤ budget

def ContextSelection.empty : ContextSelection source budget :=
  ⟨[], 0, rfl, Nat.zero_le _⟩

def ContextSelection.offer (selected : ContextSelection source budget)
    (owner : OutcomeEdge) (delivered : List String) (view : EvidenceView source) :
    ContextSelection source budget :=
  let size := view.range.stop - view.range.start
  if room : selected.used + size ≤ budget then
    if delivered.contains (evidenceRangeKey owner view.range) || selected.views.any (fun prior =>
        decide (view.range.start < prior.range.stop ∧ prior.range.start < view.range.stop)) then
      selected
    else
      ⟨selected.views ++ [view], selected.used + size,
        by simp [List.map_append, List.sum_append, ← selected.exact, size], room⟩
  else selected

theorem ContextSelection.total_bounded (selected : ContextSelection source budget) :
    (selected.views.map fun view => view.range.stop - view.range.start).sum ≤ budget := by
  rw [← selected.exact]
  exact selected.bounded

/-- Validate immutable alternatives once. The coherent context and its smaller
cue remain alternatives until the actual allowance is known: rejecting a large
context must not erase the cue. Only the fitted selection spends the budget. -/
def prepareContextViews (records : List (ContextSpan source))
    (heads : List (Nat × Option Nat))
    (decoded : Option (DecodedLayout source)) (ranges : List (EvidenceRange source)) :
    List (EvidenceView source) :=
  ranges.flatMap fun range =>
    let part := prerequisiteContextRange records heads range
    let coherent := coherentRecordContext records heads part
    let alternatives := if coherent.start == part.start && coherent.stop == part.stop then [part]
      else [coherent, part]
    alternatives.filterMap fun candidate => match decoded with
      | none => some (EvidenceView.original candidate)
      | some value => (decodedEvidenceUsing? value candidate).map EvidenceView.decoded

def prepareContextViewsFast (records : List (ContextSpan source))
    (heads : List (Nat × Option Nat))
    (decoded : Option (DecodedLayout source)) (ranges : List (EvidenceRange source)) :
    List (EvidenceView source) :=
  let candidates := ranges.flatMap fun range =>
    let part := prerequisiteContextRange records heads range
    let coherent := coherentRecordContext records heads part
    let alternatives := if coherent.start == part.start && coherent.stop == part.stop then [part]
      else [coherent, part]
    alternatives
  ExactMemo.filterMap (fun candidate => match decoded with
    | none => some (EvidenceView.original candidate)
    | some value => (decodedEvidenceUsing? value candidate).map EvidenceView.decoded) candidates

@[csimp] theorem prepareContextViews_compiled : @prepareContextViews = @prepareContextViewsFast := by
  funext source records heads decoded ranges
  unfold prepareContextViews prepareContextViewsFast
  rw [ExactMemo.filterMap_exact]
  induction ranges with
  | nil => rfl
  | cons first rest ih => simp only [List.flatMap_cons, List.filterMap_append, ih]

theorem prepared_context_views_bounded
    (records : List (ContextSpan source)) (heads : List (Nat × Option Nat))
    (decoded : Option (DecodedLayout source))
    (ranges : List (EvidenceRange source))
    (view : EvidenceView source) (_present : view ∈ prepareContextViews records heads decoded ranges) :
    view.range.stop - view.range.start ≤ 2048 := view.range.bounded

/-- Reserve a ranked observation and its section's original prerequisites
before optional surrounding text. One expanded observation must not consume
the space needed by its own function entry, paragraph scope or invocation.
This is an order on immutable ranges; it neither admits a new source nor
changes an observation. -/
def prerequisiteCueRanges (source : String) (workChars : Nat) (windows : List Nat)
    (heads : List (Nat × EvidenceRange source)) : List (EvidenceRange source) :=
  let ranked := windows.zipIdx.flatMap fun (index, priority) =>
    ((meaningContext? source workChars index priority).map (·.span.ranges)).getD [] ++
      (heads.filter (·.1 == priority)).map Prod.snd
  ranked ++ heads.map Prod.snd

theorem prerequisite_cues_keep_ranked (source : String) (workChars : Nat)
    (windows : List Nat) (heads : List (Nat × EvidenceRange source))
    (range : EvidenceRange source) (ranked : range ∈ rankedContextRanges source workChars windows) :
    range ∈ prerequisiteCueRanges source workChars windows heads := by
  simp only [rankedContextRanges, List.mem_flatMap, List.mem_filterMap] at ranked
  obtain ⟨cue, ⟨row, member, equation⟩, present⟩ := ranked
  apply List.mem_append_left
  apply List.mem_flatMap.mpr
  refine ⟨row, member, List.mem_append_left _ ?_⟩
  simp only [equation, Option.map_some, Option.getD_some]
  exact present

theorem prerequisite_cues_keep_heads (source : String) (workChars : Nat)
    (windows : List Nat) (heads : List (Nat × EvidenceRange source))
    (range : EvidenceRange source) (present : range ∈ heads.map Prod.snd) :
    range ∈ prerequisiteCueRanges source workChars windows heads :=
  List.mem_append_right _ present

/-- A selected section entry may include its following explanation, but
cannot borrow the preceding section or cross a recorded read discontinuity. -/
def followingRecordContext (records : List (ContextSpan source))
    (heads : List (Nat × Option Nat)) (range : EvidenceRange source)
    (lookup : ContextRowLookup records := .linear records) : EvidenceRange source :=
  let upper := ((heads.find? fun row => row.2.isNone && range.stop ≤ row.1).map Prod.fst).getD source.length
  let last := min upper (range.start + 2048)
  let stop := (lookup.stops.run true range.stop last
    (fun record => range.stop ≤ record.stop && record.stop ≤ last) (by
      intro record _ found
      simpa only [Bool.and_eq_true,decide_eq_true_eq] using found)).map (·.stop) |>.getD range.stop
  if valid : range.stop ≤ stop ∧ range.start < stop ∧ stop ≤ source.length ∧ stop - range.start ≤ 2048 then
    ⟨range.start, stop, valid.2.1, valid.2.2.1, valid.2.2.2⟩
  else range

theorem following_context_keeps_cue (records : List (ContextSpan source))
    (heads : List (Nat × Option Nat)) (range : EvidenceRange source) (position : Nat)
    (covered : range.covers position) : (followingRecordContext records heads range).covers position := by
  unfold followingRecordContext
  dsimp only
  split
  · rename_i valid
    simp only [EvidenceRange.covers] at *
    exact ⟨covered.1, Nat.lt_of_lt_of_le covered.2 valid.1⟩
  · exact covered

/-- The strongest cue has one local observation context. The estimator and
renderer use this same immutable range, including the following consequence
when the cue starts a section. -/
def cueContextWithBalance (balanced : Bool) (records : List (ContextSpan source))
    (heads : List (Nat × Option Nat)) (range : EvidenceRange source)
    (lookup : ContextRowLookup records := .linear records)
    (headLookup : ContextHeadLookup heads := .linear heads) : EvidenceRange source :=
  let isEntry := heads.any fun head => head.2 == some range.start
  let complete := if isEntry then recordContextRange records range lookup
    else prerequisiteContextRange records heads range lookup headLookup
  if isEntry then followingRecordContext records heads complete lookup
  else coherentRecordContext records heads complete 2048 balanced lookup headLookup

def preferredCueContext (records : List (ContextSpan source))
    (heads : List (Nat × Option Nat)) (range : EvidenceRange source)
    (lookup : ContextRowLookup records := .linear records)
    (headLookup : ContextHeadLookup heads := .linear heads) : EvidenceRange source :=
  cueContextWithBalance false records heads range lookup headLookup

def cueContextChoices (records : List (ContextSpan source))
    (heads scopedHeads : List (Nat × Option Nat)) (ranges : List (EvidenceRange source))
    (lookup : ContextRowLookup records := .linear records)
    (headLookup : ContextHeadLookup heads := .linear heads)
    (scopeLookup : ContextHeadLookup scopedHeads := .linear scopedHeads) :
    List (EvidenceRange source × EvidenceRange source × EvidenceRange source) :=
  ranges.map fun range =>
    -- A section entry is itself the scope boundary. It cannot borrow the
    -- preceding section as if it were a prerequisite.
    let isEntry := heads.any fun head => head.2 == some range.start
    let complete := if isEntry then recordContextRange records range lookup
      else prerequisiteContextRange records heads range lookup headLookup
    let coherent := preferredCueContext records heads range lookup headLookup
    -- Every admitted cue retains nearby original conditions and results.
    -- Enlarging only the first cue used to spend the entire owner share on
    -- one declaration, leaving later branch conclusions without conditions.
    let required := if isEntry then complete else coherentRecordContext records heads complete 1024 false lookup headLookup
    -- Scope labels may add a prerequisite to a statement. An entry is
    -- already its own boundary, including when JSON escapes a blank line.
    let scope := if isEntry || heads.isEmpty then complete
      else prerequisiteContextRange records scopedHeads range lookup scopeLookup
    let extended := if bounds : scope.start < required.start ∧ required.stop - scope.start ≤ 2048 then
      (⟨scope.start, required.stop, Nat.lt_trans bounds.1 required.ordered,
        required.within, bounds.2⟩ : EvidenceRange source)
      else required
    if isEntry then (complete, complete, complete)
    else if extended.stop - extended.start > 1024 then (complete, required, extended)
    else (complete, extended, coherent)

def cueRequiredRanges (records : List (ContextSpan source))
    (heads scopedHeads : List (Nat × Option Nat)) (ranges : List (EvidenceRange source))
    (lookup : ContextRowLookup records := .linear records)
    (headLookup : ContextHeadLookup heads := .linear heads)
    (scopeLookup : ContextHeadLookup scopedHeads := .linear scopedHeads) :
    List (EvidenceRange source) :=
  (cueContextChoices records heads scopedHeads ranges lookup headLookup scopeLookup).map fun (_,required,_) => required

def cueViewCandidates (records : List (ContextSpan source))
    (heads scopedHeads : List (Nat × Option Nat)) (ranges : List (EvidenceRange source))
    (lookup : ContextRowLookup records := .linear records)
    (headLookup : ContextHeadLookup heads := .linear heads)
    (scopeLookup : ContextHeadLookup scopedHeads := .linear scopedHeads) :
    List (EvidenceRange source) :=
  let candidates := cueContextChoices records heads scopedHeads ranges lookup headLookup scopeLookup
  -- Cover the ranked statements and their prerequisites before enlarging
  -- any one neighborhood. Optional local consequences use only remaining
  -- space and cannot evict an already admitted original cue.
  let coverage := candidates.map (fun (_, required, _) => required)
  -- A compact neighborhood can still exceed the remaining space. Retain
  -- its smaller original cue/entry as an alternative, rather than dropping
  -- a required scope boundary merely because its optional context cannot fit.
  let fallback := candidates.filterMap fun (complete, required, _) =>
    if required.start == complete.start && required.stop == complete.stop then none else some complete
  let context := candidates.filterMap fun (_, required, coherent) =>
    if coherent.start == required.start && coherent.stop == required.stop then none else some coherent
  coverage ++ fallback ++ context

theorem required_cue_is_legacy_candidate (records : List (ContextSpan source))
    (heads scopedHeads : List (Nat × Option Nat)) (ranges : List (EvidenceRange source))
    (range : EvidenceRange source) (required : range ∈ cueRequiredRanges records heads scopedHeads ranges) :
    range ∈ cueViewCandidates records heads scopedHeads ranges := by
  apply List.mem_append_left
  apply List.mem_append_left
  exact required

def prepareRequiredCueViewsUsing (records : List (ContextSpan source))
    (heads scopedHeads : List (Nat × Option Nat)) (decoded : Option (DecodedLayout source))
    (ranges : List (EvidenceRange source))
    (lookup : ContextRowLookup records := .linear records)
    (headLookup : ContextHeadLookup heads := .linear heads)
    (scopeLookup : ContextHeadLookup scopedHeads := .linear scopedHeads) : Option (List (EvidenceView source)) :=
  (cueRequiredRanges records heads scopedHeads ranges lookup headLookup scopeLookup).mapM fun candidate => match decoded with
    | none => some (.original candidate)
    | some layout => (decodedEvidenceUsing? layout candidate).map EvidenceView.decoded

def prepareCueViewsUsing (records : List (ContextSpan source))
    (heads scopedHeads : List (Nat × Option Nat)) (decoded : Option (DecodedLayout source))
    (ranges : List (EvidenceRange source))
    (lookup : ContextRowLookup records := .linear records)
    (headLookup : ContextHeadLookup heads := .linear heads)
    (scopeLookup : ContextHeadLookup scopedHeads := .linear scopedHeads) : List (EvidenceView source) :=
  (cueViewCandidates records heads scopedHeads ranges lookup headLookup scopeLookup).filterMap fun candidate => match decoded with
    | none => some (.original candidate)
    | some layout => (decodedEvidenceUsing? layout candidate).map EvidenceView.decoded

def prepareCueViewsUsingFast (records : List (ContextSpan source))
    (heads scopedHeads : List (Nat × Option Nat)) (decoded : Option (DecodedLayout source))
    (ranges : List (EvidenceRange source))
    (lookup : ContextRowLookup records := .linear records)
    (headLookup : ContextHeadLookup heads := .linear heads)
    (scopeLookup : ContextHeadLookup scopedHeads := .linear scopedHeads) : List (EvidenceView source) :=
  ExactMemo.filterMap (fun candidate => match decoded with
    | none => some (.original candidate)
    | some layout => (decodedEvidenceUsing? layout candidate).map EvidenceView.decoded)
    (cueViewCandidates records heads scopedHeads ranges lookup headLookup scopeLookup)

@[csimp] theorem prepareCueViewsUsing_compiled : @prepareCueViewsUsing = @prepareCueViewsUsingFast := by
  funext source records heads scopedHeads decoded ranges lookup headLookup scopeLookup
  unfold prepareCueViewsUsing prepareCueViewsUsingFast
  rw [ExactMemo.filterMap_exact]

def prepareCueViews (records : List (ContextSpan source))
    (heads : List (Nat × Option Nat)) (decoded : Option (DecodedLayout source))
    (ranges : List (EvidenceRange source)) : List (EvidenceView source) :=
  prepareCueViewsUsing records heads (contextStructureHeads source decoded true) decoded ranges

def prepareCueViewsFast (records : List (ContextSpan source))
    (heads : List (Nat × Option Nat)) (decoded : Option (DecodedLayout source))
    (ranges : List (EvidenceRange source)) : List (EvidenceView source) :=
  prepareCueViewsUsingFast records heads (contextStructureHeads source decoded true) decoded ranges

@[csimp] theorem prepareCueViews_compiled : @prepareCueViews = @prepareCueViewsFast := by
  funext source records heads decoded ranges
  unfold prepareCueViews prepareCueViewsFast
  rw [prepareCueViewsUsing_compiled]

/-- Overlap removal occurs after budget admission, preserving the smaller
alternative when the complete local context does not fit. Every residual is
checked against the same immutable scalar before it can be delivered. -/
def offerContextView (selected : ContextSelection source budget) (owner : OutcomeEdge)
    (decoded : Option (DecodedLayout source)) (view : EvidenceView source) :
    ContextSelection source budget :=
  if selected.views.all (fun prior =>
      view.range.stop ≤ prior.range.start || prior.range.stop ≤ view.range.start) then
    selected.offer owner [] view
  else
    (view.range.subtractAll (selected.views.map EvidenceView.range)).foldl (fun state part =>
      if state.used + part.stop - part.start > budget then state else
        match decoded with
        | none => state.offer owner [] (.original part)
        | some value => match decodedEvidenceUsing? value part with
          | none => state
          | some evidence => state.offer owner [] (.decoded evidence)) selected

/-- Acknowledgement may remove data from an independently budgeted plan,
but cannot unlock previously unselected source positions. -/
structure RemainingEvidence (planned : ContextSelection source budget) where
  view : EvidenceView source
  original : EvidenceView source
  present : original ∈ planned.views
  inside : original.range.start ≤ view.range.start ∧ view.range.stop ≤ original.range.stop

theorem remaining_evidence_was_planned (remaining : RemainingEvidence planned) (position : Nat)
    (covered : remaining.view.range.covers position) :
    ∃ original ∈ planned.views, original.range.covers position := by
  refine ⟨remaining.original, remaining.present, ?_⟩
  have bounds := remaining.inside
  change remaining.view.range.start ≤ position ∧ position < remaining.view.range.stop at covered
  change remaining.original.range.start ≤ position ∧ position < remaining.original.range.stop
  omega

def remainingEvidence (planned : ContextSelection source budget)
    (decoded : Option (DecodedLayout source)) (previous : List (EvidenceRange source)) :
    List (RemainingEvidence planned) :=
  if previous.isEmpty then
    planned.views.attach.map fun original =>
      ⟨original.val, original.val, original.property, Nat.le_refl _, Nat.le_refl _⟩
  else planned.views.attach.flatMap fun original =>
    (original.val.range.subtractAll previous).filterMap fun part => do
      let view ← match decoded with
        | none => some (EvidenceView.original part)
        | some value => (decodedEvidenceUsing? value part).map EvidenceView.decoded
      if inside : original.val.range.start ≤ view.range.start ∧ view.range.stop ≤ original.val.range.stop then
        some ⟨view, original.val, original.property, inside⟩
      else none

def DeliveryFragment.remaining (fragment : DeliveryFragment) (previous : List DeliveryInterval) :
    List DeliveryFragment :=
  if valid : 0 < fragment.original.length ∧ fragment.original.length ≤ 2048 then
    let original : EvidenceRange fragment.original :=
      ⟨0, fragment.original.length, valid.1, Nat.le_refl _, by omega⟩
    let covered := previous.filterMap fun prior =>
      let start := min fragment.original.length (prior.start - fragment.first)
      let stop := min fragment.original.length (prior.stop - fragment.first)
      if ordered : start < stop then
        some (⟨start, stop, ordered, Nat.min_le_left _ _, by omega⟩ : EvidenceRange fragment.original)
      else none
    (original.subtractAll covered).map fun part =>
      {fragment with first := fragment.first + part.start, original := part.text}
  else []

/-- A claim over a cue cannot authorize its optional surroundings forever.
Reconciliation may only subtract from the original fitted packet. -/
def ContextDelivery.remainingEnvelope (context : ContextDelivery) (delivered : List String) : ContextDelivery :=
  let context := if !context.envelopeKey.isEmpty && delivered.contains context.envelopeKey then
      {context with
        envelopeKey := ""
        leading := "WORK GRAPH " ++ context.owner ++ "\n  EVIDENCE " ++ context.outcome ++
          "\n  [Additional original excerpts; Work, relations and provenance are already in context.]\n"
        trailing := "\nEND WORK GRAPH\n"}
    else context
  if !context.sourceNoticeKey.isEmpty && delivered.contains context.sourceNoticeKey then
    {context with sourceNotice := "", sourceNoticeKey := ""}
  else context

theorem remaining_envelope_preserves_original_fragments (context : ContextDelivery)
    (delivered : List String) :
    (context.remainingEnvelope delivered).fragments = context.fragments := by
  simp only [ContextDelivery.remainingEnvelope]
  split <;> split <;> rfl

def DeliveryPart.remaining (part : DeliveryPart) (delivered : List String) : Option DeliveryPart :=
  match part.context with
  | none => match part.shared with
    | none => if part.keys.any (!delivered.contains ·) then some part else none
    | some shared =>
      if part.keys != shared.keys || part.text != shared.render then none else do
        let remaining ← shared.remaining delivered
        some {keys := remaining.keys,text := remaining.render,shared := some remaining}
  | some context =>
      if part.text != context.render || part.keys != context.keys ||
          !context.fragments.all (fun fragment => 0 < fragment.original.length &&
            fragment.original.length ≤ 2048 && fragment.first + fragment.original.length ≤ context.sourceChars) then none
      else if (!context.planKey.isEmpty && delivered.contains context.planKey) ||
          !context.novelCue delivered then none else
        let fragments := context.fragments.flatMap (·.remaining (context.previous delivered))
        if fragments.isEmpty then none else
          let context := ({context with fragments} : ContextDelivery).remainingEnvelope delivered
          some {keys := context.keys, text := context.render, context := some context}

theorem exhausted_context_cannot_refill (part : DeliveryPart) (context : ContextDelivery)
    (delivered : List String) (same : part.context = some context)
    (exhausted : context.novelCue delivered = false) : part.remaining delivered = none := by
  simp [DeliveryPart.remaining, same, exhausted]

/-- The manager cannot publish a frame that exceeds either hook limit. -/
structure BoundedDelivery (chars bytes : Nat) where
  handoff : Handoff
  charsFit : handoff.text.length ≤ chars
  bytesFit : handoff.text.utf8ByteSize ≤ bytes

theorem reconciled_delivery_fits (delivery : BoundedDelivery chars bytes) :
    delivery.handoff.text.length ≤ chars ∧ delivery.handoff.text.utf8ByteSize ≤ bytes :=
  ⟨delivery.charsFit, delivery.bytesFit⟩

/-- Only acknowledged data and currently valid in-flight offers are removed.
The client receipt remains the persistent publication point. -/
def Handoff.reconcileDelivery (handoff : Handoff) (delivered : List String)
    (chars bytes : Nat) : Option (BoundedDelivery chars bytes) := do
  let controls := handoff.sourceCheckpoints.filter fun checkpoint =>
    !delivered.contains checkpoint.key
  let delta := if handoff.controlDeltaChars == 0 then "" else
    renderDeltaFrames (controls.map (·.connection))
  let packet ← match handoff.packet with
    | none =>
        let body := (handoff.text.take (handoff.text.length - handoff.controlDeltaChars)).copy
        let part : DeliveryPart := {keys := handoff.deliveredGraphs.filter (! ·.startsWith "d:"), text := body}
        pure (part.remaining delivered |>.map fun part => {header := "", footer := "", parts := [part]})
    | some packet =>
        -- Reject inconsistent internal envelopes rather than parse presentation text.
        if packet.render != (handoff.text.take (handoff.text.length - handoff.controlDeltaChars)).copy then none
        else
          let parts := packet.parts.filterMap (·.remaining delivered)
          pure (some {packet with parts, frames := packet.remainingFrames parts delivered})
  let body := packet.filter (! ·.parts.isEmpty) |>.map (·.render) |>.getD ""
  if body.isEmpty && delta.isEmpty then none else do
    let text := if delta.isEmpty then body else if body.isEmpty then delta else body ++ "\n\n" ++ delta
    let frame ← sourceFrame? chars bytes text
    let keys := (packet.map fun packet => packet.parts.flatMap (·.keys) ++ packet.frames.map (·.key)).getD [] ++ controls.map (·.key) ++
      handoff.deliveredGraphs.filter (fun key => key.startsWith "s:" || key.startsWith "a:")
    let visibleOwners := (packet.map fun packet => packet.parts.flatMap (·.owners)).getD [] ++
      controls.map (·.use.owner)
    pure ⟨{handoff with
      text := frame.text, packet := packet.filter (! ·.parts.isEmpty), deliveredGraphs := keys.eraseDups,
      reason := handoff.reason.replace "blocks-current=true" s!"blocks-current={!controls.isEmpty}",
      sourceCheckpoints := controls, coveredFragments := (controls.filterMap (·.fragment)).eraseDups,
      sourceUses := handoff.sourceUses.filter (fun use => visibleOwners.contains use.owner),
      equalitySelection := handoff.equalitySelection.map (fun reference =>
        reference.restrict visibleOwners (controls.map (·.use.owner))),
      blocksCurrent := !controls.isEmpty,
      controlDeltaChars := if delta.isEmpty then 0 else delta.length + (if body.isEmpty then 0 else 2)},
      frame.charsFit, frame.bytesFit⟩

/-- Budget levels follow the actual central span, independent cue extents,
fair packet share, and remaining packet allowance. No fixed owner allocation
or range count decides whether a nominated source is transported. -/
def growContextAllowance (current limit : Nat) : List Nat :=
  if progress : current < limit then
    let next := min limit (max (current + 1) (current * 2))
    next :: growContextAllowance next limit
  else []
termination_by limit - current
decreasing_by omega

/-- Overlapping source windows are one interval union, not interchangeable
copies. Preserve the complete extent of a chosen cluster before adding local
context; otherwise a later overlapping window's condition/result disappears. -/
def anchorCueRanges (ranked : List (RankedContext source)) : List (EvidenceRange source) :=
  ((coalesceRankedContexts ranked).take 2).flatMap (·.span.ranges)

theorem selected_anchor_cluster_retained (ranked : List (RankedContext source))
    (group : RankedContext source) (position : Nat)
    (selected : group ∈ (coalesceRankedContexts ranked).take 2)
    (covered : group.span.covers position) :
    ∃ range ∈ anchorCueRanges ranked, range.covers position := by
  obtain ⟨range, present, contains⟩ := (group.span.ranges_cover position).mpr covered
  exact ⟨range, List.mem_flatMap.mpr ⟨group, selected, present⟩, contains⟩

/-- A selected region carries every overlapping original cue. Segmentation
retains the existing per-fragment limit; it cannot truncate the cluster. -/
def prepareAnchorViews (records : List (ContextSpan source))
    (heads : List (Nat × Option Nat)) (decoded : Option (DecodedLayout source))
    (ranked : List (EvidenceRange source)) : List (EvidenceView source) :=
  let original := ranked.zipIdx.map fun (range, priority) =>
    ({span := ⟨range.start, range.stop, range.ordered, range.within⟩,
      priority} : RankedContext source)
  (anchorCueRanges original).filterMap fun cue =>
    let context := cueContextWithBalance true records heads cue
    match decoded with
    | none => some (.original context)
    | some layout => (decodedEvidenceUsing? layout context).map EvidenceView.decoded

def ownerAnchorMinimum (owner : OutcomeEdge) (anchors : List Nat) : Nat :=
  if anchors.isEmpty then 0 else
    match Matcher.atomText? owner.outcome, Matcher.atomText? owner.work with
    | some text, some work =>
        if text.length ≤ 4096 then 0 else
          let decoded := (decodedToolText? text).map DecodedLayout.make
          let records := contextRecordSpans text decoded
          let heads := contextStructureHeads text decoded
          ((prepareAnchorViews records heads decoded
            (rankedContextRanges text (work.length + 1) anchors)).map
              fun view => view.range.stop - view.range.start).sum
    | _, _ => 0

/-- Reserve the strongest observation and its strongest independent region.
Overlapping windows of one declaration are one demand, not separate facts.
Further positions remain eligible; their count cannot inflate this reserve. -/
def minimumContextCostFor (records : List (ContextSpan source))
    (heads : List (Nat × Option Nat)) (ranked : List (EvidenceRange source)) : Nat :=
  match ranked.head? with
  | none => 0
  | some cue =>
      let context := preferredCueContext records heads cue
      let independent := ranked.find? fun other =>
        other.stop ≤ cue.start || cue.stop ≤ other.start
      let supporting := independent.map (preferredCueContext records heads) |>.map
        (fun range => range.stop - range.start) |>.getD 0
      context.stop - context.start + supporting

theorem minimum_context_cost_for_bounded (records : List (ContextSpan source))
    (heads : List (Nat × Option Nat)) (ranked : List (EvidenceRange source)) :
    minimumContextCostFor records heads ranked ≤ 4096 := by
  unfold minimumContextCostFor
  split
  · exact Nat.zero_le _
  · rename_i cue equation
    have first := (preferredCueContext records heads cue).bounded
    cases found : ranked.find? (fun other => other.stop ≤ cue.start || cue.stop ≤ other.start) with
    | none => simp only [Option.map_none, Option.getD_none]; omega
    | some other =>
        simp only [Option.map_some, Option.getD_some]
        have second := (preferredCueContext records heads other).bounded
        omega

theorem minimum_context_cost_tail_independent (records : List (ContextSpan source))
    (heads : List (Nat × Option Nat)) (first : EvidenceRange source)
    (rest extra : List (EvidenceRange source))
    (supporting : (rest.find? fun other => other.stop ≤ first.start || first.stop ≤ other.start).isSome = true) :
    minimumContextCostFor records heads (first :: (rest ++ extra)) =
      minimumContextCostFor records heads (first :: rest) := by
  have notSelf : (first.stop ≤ first.start || first.stop ≤ first.start) = false := by
    have := first.ordered
    simp only [Bool.or_self, decide_eq_false_iff_not]
    omega
  cases found : rest.find? (fun other => other.stop ≤ first.start || first.stop ≤ other.start) with
  | none => simp [found] at supporting
  | some other => simp [minimumContextCostFor, List.find?_cons, List.find?_append, found]

def minimumContextCost (source : String) (workChars : Nat) (windows : List Nat)
    (cache : ContextLayoutCache := none) : Nat :=
  let layout := cache.lookup source
  minimumContextCostFor layout.records layout.heads (rankedContextRanges source workChars windows)

theorem minimum_context_cost_cache_exact (source : String) (workChars : Nat) (windows : List Nat)
    (cache : ContextLayoutCache) :
    minimumContextCost source workChars windows cache = minimumContextCost source workChars windows := by
  simp only [minimumContextCost, ContextLayoutCache.lookup_exact]

theorem minimum_context_cost_bounded (source : String) (workChars : Nat) (windows : List Nat) :
    minimumContextCost source workChars windows ≤ 4096 :=
  minimum_context_cost_for_bounded _ _ _

theorem empty_context_has_no_demand (source : String) (workChars : Nat) :
    minimumContextCost source workChars [] = 0 := by
  simp [minimumContextCost, minimumContextCostFor, rankedContextRanges]

def ownerContextAllowances (owner : OutcomeEdge) (windows : List Nat)
    (share limit : Nat) (cache : ContextLayoutCache := none) : List Nat :=
  match Matcher.atomText? owner.outcome, Matcher.atomText? owner.work with
  | some source, some work =>
      let groups := meaningContextGroups source (work.length + 1) windows
      let central := minimumContextCost source (work.length + 1) windows cache
      let limit := max central (min source.length limit)
      let coverage := groups.foldl (fun (state : Nat × List Nat) group =>
        let next := state.1 + group.span.stop - group.span.start
        (next, state.2 ++ [next])) (0, [])
      (central :: coverage.2 ++ [max central (min share limit)] ++
        growContextAllowance central limit).filter (fun amount => central ≤ amount && amount ≤ limit)
        |>.eraseDups |>.mergeSort (· ≤ ·)
  | _, _ => [limit]

theorem owner_context_allowance_cache_exact (owner : OutcomeEdge) (windows : List Nat)
    (share limit : Nat) (cache : ContextLayoutCache) :
    ownerContextAllowances owner windows share limit cache = ownerContextAllowances owner windows share limit := by
  unfold ownerContextAllowances
  split
  · rw [minimum_context_cost_cache_exact]
  · rfl

theorem owner_context_allowance_reserves_observation (owner : OutcomeEdge)
    (source work : String) (windows : List Nat) (share limit amount : Nat)
    (outcome : Matcher.atomText? owner.outcome = some source)
    (input : Matcher.atomText? owner.work = some work)
    (present : amount ∈ ownerContextAllowances owner windows share limit) :
    minimumContextCost source (work.length + 1) windows ≤ amount := by
  simp only [ownerContextAllowances, outcome, input, List.mem_mergeSort,
    List.mem_eraseDups, List.mem_filter, Bool.and_eq_true, decide_eq_true_eq] at present
  exact present.2.1

/-- A source-driven target covering the nominated meaning clusters, followed
by a nearby-context allowance equal to the best connected cluster.
The user/harness ceiling and exact frame costs are enforced separately. -/
def ownerContextDemand (owner : OutcomeEdge) (windows : List Nat) (cache : ContextLayoutCache := none) : Nat :=
  match Matcher.atomText? owner.outcome, Matcher.atomText? owner.work with
  | some source, some work =>
      if windows.isEmpty then source.length else
        let core := coherentContextRanges source (rankedContextRanges source (work.length + 1) windows)
        let central := core.head?.map (fun range => range.stop - range.start) |>.getD 0
        let layout := cache.lookup source
        let headers := completeStructureContexts layout.records
          (structureContextRanges source (work.length + 1) windows layout.heads)
        -- Structural prerequisites consume original source positions too.
        -- Count their union with the ranked cues; duplicate/overlapping
        -- headers cannot inflate demand or steal reserved cue coverage.
        let coherent := (core ++ headers.map Prod.snd).foldl (fun kept range =>
          kept ++ range.subtractAll kept) []
        let coverage := (coherent.map fun range => range.stop - range.start).sum
        min source.length (coverage + central)
  | _, _ => 0

theorem owner_context_demand_cache_exact (owner : OutcomeEdge) (windows : List Nat)
    (cache : ContextLayoutCache) :
    ownerContextDemand owner windows cache = ownerContextDemand owner windows := by
  unfold ownerContextDemand
  rw [ContextLayoutCache.lookup_fun_exact cache, ContextLayoutCache.lookup_fun_exact none]

def adaptivePacketBudget (ceiling demand : Nat × Nat) : Nat × Nat :=
  (min ceiling.1 demand.1, min ceiling.2 demand.2)

/-- Reserve context in proportion to the selected entries, with no fixed
minimum packet size. Reachable low-ranked leaves cannot enlarge this demand. -/
def coherentPacketDemand (minimum coherent : Nat × Nat) : Nat × Nat :=
  (max (2 * minimum.1) coherent.1, max (2 * minimum.2) coherent.2)

theorem coherent_packet_demand_has_no_floor :
    coherentPacketDemand (0, 0) (0, 0) = (0, 0) := rfl

theorem coherent_packet_demand_covers_entries (minimum coherent : Nat × Nat) :
    coherent.1 ≤ (coherentPacketDemand minimum coherent).1 ∧
      coherent.2 ≤ (coherentPacketDemand minimum coherent).2 := by
  constructor <;> simp only [coherentPacketDemand] <;> omega

theorem adaptive_packet_budget_bounded (ceiling demand : Nat × Nat) :
    (adaptivePacketBudget ceiling demand).1 ≤ ceiling.1 ∧
      (adaptivePacketBudget ceiling demand).2 ≤ ceiling.2 :=
  ⟨Nat.min_le_left _ _, Nat.min_le_left _ _⟩

theorem adaptive_packet_budget_follows_demand (ceiling demand : Nat × Nat)
    (fits : demand.1 ≤ ceiling.1 ∧ demand.2 ≤ ceiling.2) :
    adaptivePacketBudget ceiling demand = demand := by
  simp [adaptivePacketBudget, Nat.min_eq_right fits.1, Nat.min_eq_right fits.2]

/-- Fund the selected entry contexts and the best original graph support.
Other ranked leaves remain eligible inside this allowance; their count and
size cannot enlarge it. `cost` includes the actual graph and provenance frame. -/
def coherentEntryPacketBudget {α : Type} (ceiling : Nat × Nat)
    (cost : List α → Nat × Nat) (entries support : List α) : Nat × Nat :=
  adaptivePacketBudget ceiling
    (coherentPacketDemand (cost entries) (cost (entries ++ support.take 1)))

theorem coherent_entry_packet_budget_bounded {α : Type} (ceiling : Nat × Nat)
    (cost : List α → Nat × Nat) (entries support : List α) :
    (coherentEntryPacketBudget ceiling cost entries support).1 ≤ ceiling.1 ∧
      (coherentEntryPacketBudget ceiling cost entries support).2 ≤ ceiling.2 :=
  adaptive_packet_budget_bounded _ _

theorem coherent_entry_packet_budget_tail_independent {α : Type}
    (ceiling : Nat × Nat) (cost : List α → Nat × Nat)
    (entries : List α) (first : α) (rest extra : List α) :
    coherentEntryPacketBudget ceiling cost entries (first :: (rest ++ extra)) =
      coherentEntryPacketBudget ceiling cost entries (first :: rest) := by
  rfl

/-- The ceiling does not create demand for more source data. Once the
requested cue neighborhood has been delivered, larger allocation variants
cannot keep draining the remainder of the same tool output. -/
def contextAllowanceLevels (wanted : Nat) (candidates : List Nat) : List Nat :=
  ((wanted :: candidates).filter (· ≤ wanted)).eraseDups.mergeSort (· ≤ ·)

theorem context_allowance_levels_within_demand (wanted : Nat) (candidates : List Nat)
    (amount : Nat) (present : amount ∈ contextAllowanceLevels wanted candidates) :
    amount ≤ wanted := by
  simpa only [contextAllowanceLevels, List.mem_mergeSort, List.mem_eraseDups,
    List.mem_filter, decide_eq_true_eq] using (show amount ≤ wanted from by
      have filtered : amount ∈ (wanted :: candidates).filter (· ≤ wanted) := by
        simpa only [contextAllowanceLevels, List.mem_mergeSort, List.mem_eraseDups] using present
      exact of_decide_eq_true (List.mem_filter.mp filtered).2)

/-- Only actual explicit anchors can increase a source's minimum. Empty
anchor metadata yields exactly the existing ordinary context levels. -/
def ownerContextLevels (owner : OutcomeEdge) (windows anchors : List Nat)
    (share limit : Nat) (cache : ContextLayoutCache := none) : List Nat :=
  let wanted := ownerContextDemand owner windows cache
  let ordinary := ownerContextAllowances owner windows share limit cache
  if anchors.isEmpty then contextAllowanceLevels wanted ordinary else
    let minimum := max (ownerAnchorMinimum owner anchors) (ordinary.head?.getD 0)
    contextAllowanceLevels (max wanted minimum)
      ((minimum :: ordinary).filter (fun amount => minimum ≤ amount))

theorem owner_context_levels_cache_exact (owner : OutcomeEdge) (windows anchors : List Nat)
    (share limit : Nat) (cache : ContextLayoutCache) :
    ownerContextLevels owner windows anchors share limit cache = ownerContextLevels owner windows anchors share limit := by
  unfold ownerContextLevels
  rw [owner_context_demand_cache_exact, owner_context_allowance_cache_exact]

theorem ordinary_context_levels_preserved (owner : OutcomeEdge) (windows : List Nat)
    (share limit : Nat) : ownerContextLevels owner windows [] share limit =
      contextAllowanceLevels (ownerContextDemand owner windows)
        (ownerContextAllowances owner windows share limit) := rfl

def appendContextAlternative (kept : List TransportSlice) (slice : TransportSlice) :
    List TransportSlice :=
  if kept.any (fun old => old.text == slice.text) then kept else kept ++ [slice]

def contextSlicePlan (slices : List TransportSlice) : Option (TransportSlice × List TransportSlice) := do
  let unique := slices.foldl appendContextAlternative []
  let first ← unique.head?
  pure (first, unique.drop 1)

private theorem appendContextAlternative_first (slices kept : List TransportSlice) (head : TransportSlice) :
    (slices.foldl appendContextAlternative (head :: kept)).head? = some head := by
  induction slices generalizing kept with
  | nil => rfl
  | cons next rest ih =>
      simp only [List.foldl_cons, appendContextAlternative]
      split
      · exact ih kept
      · exact ih (kept ++ [next])

theorem contextSlicePlan_first (slices : List TransportSlice) :
    (contextSlicePlan slices).map Prod.fst = slices.head? := by
  cases slices with
  | nil => rfl
  | cons head rest =>
      unfold contextSlicePlan
      simp only [List.foldl_cons]
      change (Option.map Prod.fst (do
        let first ← (rest.foldl appendContextAlternative [head]).head?
        pure (first,(rest.foldl appendContextAlternative [head]).drop 1))) = some head
      rw [appendContextAlternative_first rest [] head]
      rfl

theorem firstContextLevel_exact (levels : List Nat) (render : Nat → Option TransportSlice) :
    (contextSlicePlan (levels.filterMap render)).map Prod.fst = levels.findSome? render := by
  rw [contextSlicePlan_first]
  induction levels with
  | nil => rfl
  | cons level rest ih =>
      cases found : render level <;> simp [List.findSome?, found, ih]

/-- Preference is an existing rendered alternative, never invented data.
The minimum context remains the fallback when the shared packet cannot fit
the preferred coverage. -/
def preferredContextLevel (plan : TransportSlice × List TransportSlice)
    (allowance : Nat × Nat) : Nat :=
  ((List.range (plan.2.length + 1)).reverse.find? fun level =>
    let slice := if level == 0 then plan.1 else plan.2[level - 1]?.getD plan.1
    slice.text.length ≤ allowance.1 && slice.text.utf8ByteSize ≤ allowance.2).getD 0

/-- Compare only overlapping original coordinates. The retained packet is
never rewritten; an alternative may add previously omitted ranges. -/
def DeliveryFragment.sameOriginal (next prior : DeliveryFragment) : Prop :=
  let first := max next.first prior.first
  let last := min (next.first + next.original.length) (prior.first + prior.original.length)
  first < last →
    ((next.original.drop (first - next.first)).take (last - first)).copy =
      ((prior.original.drop (first - prior.first)).take (last - first)).copy

instance (next prior : DeliveryFragment) : Decidable (next.sameOriginal prior) := by
  unfold DeliveryFragment.sameOriginal
  infer_instance

/-- Refining an existing presentation also preserves how its overlaps are displayed. -/
def DeliveryFragment.agrees (next prior : DeliveryFragment) : Prop :=
  next.sameOriginal prior ∧
    (max next.first prior.first < min (next.first + next.original.length) (prior.first + prior.original.length) →
      next.decoded = prior.decoded)

instance (next prior : DeliveryFragment) : Decidable (next.agrees prior) := by
  unfold DeliveryFragment.agrees
  infer_instance

def ContextDelivery.sameEnvelope (next prior : ContextDelivery) : Prop :=
  next.owner = prior.owner ∧ next.outcome = prior.outcome ∧
  next.sourceChars = prior.sourceChars ∧ next.leading = prior.leading ∧
  next.trailing = prior.trailing ∧ next.sourceNotice = prior.sourceNotice ∧
  next.envelopeKey = prior.envelopeKey ∧ next.sourceNoticeKey = prior.sourceNoticeKey

instance (next prior : ContextDelivery) : Decidable (next.sameEnvelope prior) := by
  unfold ContextDelivery.sameEnvelope
  infer_instance

/-- Existing fragments stay intact. Only original prepared ranges absent
from them are added; a different chunk layout cannot prevent enrichment.
Overlapping bytes and source envelopes must agree before any addition. -/
def checkedContextExtension (prior offered : ContextDelivery) : Option
    {result : ContextDelivery // result.sameEnvelope prior ∧
      ∀ fragment ∈ prior.fragments, fragment ∈ result.fragments} :=
  if offered.sameEnvelope prior && prior.fragments.all (fun fragment =>
      offered.fragments.all (fun next => decide (next.agrees fragment))) then
    let covered := prior.fragments.filterMap fun fragment =>
      if ordered : 0 < fragment.original.length then
        some (⟨fragment.first, fragment.first + fragment.original.length, by omega⟩ : DeliveryInterval)
      else none
    let additional := offered.fragments.flatMap (·.remaining covered)
    let result := {prior with
      planKey := offered.planKey
      cues := prior.cues ++ offered.cues
      fragments := (prior.fragments ++ additional).mergeSort (fun a b => a.first ≤ b.first)}
    some ⟨result, by simp [result, ContextDelivery.sameEnvelope], by
      intro fragment present
      simpa only [result, List.mem_mergeSort, List.mem_append] using Or.inl present⟩
  else none

/-- A graph-admitted source without numerical positions still has a
bounded original-data context when an admitted interpretation cites it.
Existing numerical positions retain precedence; this creates no Match. -/
def sourceContextWindows (numerical referenced : List Nat) : List Nat :=
  if numerical.isEmpty then referenced else numerical

theorem numerical_context_is_retained (numerical referenced : List Nat)
    (present : numerical.isEmpty = false) :
    sourceContextWindows numerical referenced = numerical := by
  simp [sourceContextWindows,present]

/-- Citation context can add original data to an existing owner plan.
Every alternative retains its preceding fragments and its control fields;
the original minimum remains the fallback. A pointer never replaces a cue. -/
def referencedContextPlan (plan : TransportSlice × List TransportSlice)
    (references : List TransportSlice) : TransportSlice × List TransportSlice := Id.run do
  let mut current := plan.1
  let mut alternatives := []
  for candidate in references ++ plan.2 do
    if let some before := current.context then
      if let some offered := candidate.context then
        if let some checked := checkedContextExtension before offered then
          current := {current with
            keys := checked.val.keys
            text := checked.val.render
            context := some checked.val}
          alternatives := alternatives ++ [current]
  return (plan.1, alternatives)

theorem referencedContextPlan_first (plan : TransportSlice × List TransportSlice)
    (references : List TransportSlice) :
    (referencedContextPlan plan references).1 = plan.1 := rfl

/-- Unanchored support retains its coupled reference minimum. An explicit
current-question cue is useful independently; its references remain optional. -/
def requireReferenceContext (plan : TransportSlice × List TransportSlice) :
    TransportSlice × List TransportSlice :=
  if !plan.1.anchors.isEmpty then plan else
    match plan.2 with
    | [] => plan
    | first :: rest => (first,rest)

/-- Current-question source context is already independently useful. Historical
reference enrichment cannot raise its admission minimum and exclude that cue. -/
theorem explicit_context_keeps_its_minimum (plan : TransportSlice × List TransportSlice)
    (explicit : plan.1.anchors.isEmpty = false) : requireReferenceContext plan = plan := by
  simp [requireReferenceContext, explicit]

theorem ordinary_reference_minimum_preserved (plan : TransportSlice × List TransportSlice)
    (ordinary : plan.1.anchors.isEmpty = true) :
    requireReferenceContext plan = (match plan.2 with | [] => plan | first :: rest => (first,rest)) := by
  simp [requireReferenceContext, ordinary]

/-- Only callers that consume the first slice may stop at its first successful
render. A coupled reference minimum still needs the ordinary enrichment. -/
def ownerContextPlan (minimumOnly : Bool) (levels : List Nat) (render : Nat → Option TransportSlice)
    (references : Option (Thunk (List TransportSlice))) (couple : Bool) :
    Option (TransportSlice × List TransportSlice) := do
  if minimumOnly && (!couple || references.isNone) then
    return ((← levels.findSome? render),[])
  let plan ← contextSlicePlan (levels.filterMap render)
  let some extra := references | return plan
  let enriched := referencedContextPlan plan extra.get
  return if couple then requireReferenceContext enriched else enriched

theorem ownerContextPlan_first (minimumOnly : Bool) (levels : List Nat)
    (render : Nat → Option TransportSlice)
    (references : Option (Thunk (List TransportSlice))) (couple : Bool) :
    (ownerContextPlan minimumOnly levels render references couple).map Prod.fst =
      (ownerContextPlan false levels render references couple).map Prod.fst := by
  unfold ownerContextPlan
  rw [← firstContextLevel_exact levels render]
  cases fitted : contextSlicePlan (List.filterMap render levels) <;>
    cases minimumOnly <;> cases references <;> cases couple <;>
      simp [referencedContextPlan_first]

/-- Count the union of selected meaning-cue positions. Repeated overlapping
cues add no utility; graph headers and optional neighboring text add none. -/
def ContextDelivery.cueCoverage (context : ContextDelivery) : Nat :=
  let intervals := context.cues.filterMap fun (first, last) =>
    if ordered : first < last then some (⟨first, last, ordered⟩ : DeliveryInterval) else none
  let distinct := intervals.foldl (fun kept interval =>
    kept ++ interval.subtractAll kept) []
  (distinct.map fun interval => interval.stop - interval.start).sum

/-- Formatting cannot add owners, source ranges, relations or completion
authority. This proposal is considered only after original admission. -/
def TransportSlice.compactContext (slice : TransportSlice) : TransportSlice :=
  match slice.context with
  | none => slice
  | some prior =>
      let context := {prior with compactCaptions := true}
      {slice with text := context.render, context := some context}

theorem compact_context_preserves_authority (slice : TransportSlice) :
    slice.compactContext.keys = slice.keys ∧
      slice.compactContext.members = slice.members ∧
      slice.compactContext.visibleKeys = slice.visibleKeys := by
  unfold TransportSlice.compactContext
  split <;> exact ⟨rfl, rfl, rfl⟩

theorem compact_context_preserves_observations (slice : TransportSlice) :
    slice.compactContext.context.map (·.fragments) = slice.context.map (·.fragments) ∧
      slice.compactContext.context.map (·.cues) = slice.context.map (·.cues) ∧
      slice.compactContext.context.map (fun context =>
        (context.owner, context.outcome, context.sourceChars, context.sourceNotice)) =
      slice.context.map (fun context =>
        (context.owner, context.outcome, context.sourceChars, context.sourceNotice)) := by
  cases context : slice.context <;> simp [TransportSlice.compactContext, context]

def packetContextCoverage (owner : String) (items : List TransportSlice) : Nat :=
  ((items.find? (fun item => item.context.any (·.owner == owner))) >>= (·.context)).map
      (·.cueCoverage) |>.getD 0

/-- Refine an explanatory span only when its interior is actually present.
Scattered extra facts do not justify changing the surrounding presentation.
The beginning/end of the whole source need not be included; this checks only
the selected span and never requests a full raw tool result. -/
def ContextDelivery.coherentSpan (context : ContextDelivery) : Bool :=
  let ranges := context.fragments.filterMap fun fragment =>
    if positive : 0 < fragment.original.length then
      some (⟨fragment.first, fragment.first + fragment.original.length, by omega⟩ : DeliveryInterval)
    else none
  match ranges.head? with
  | none => false
  | some first =>
      let start := ranges.foldl (fun n range => min n range.start) first.start
      let stop := ranges.foldl (fun n range => max n range.stop) first.stop
      if ordered : start < stop then
        ((⟨start, stop, ordered⟩ : DeliveryInterval).subtractAll ranges).isEmpty
      else false

def packetContextCoherent (owner : String) (items : List TransportSlice) : Bool :=
  ((items.find? (fun item => item.context.any (·.owner == owner))) >>= (·.context)).any
    (·.coherentSpan)

/-- A formatting-only change is not an improvement. If no new selected
meaning is transported, return the original packet exactly, including its
display. Both branches carry the actual complete-packet budget certificate. -/
def preferContextGain (chars bytes : Nat) (cost : List TransportSlice → Nat × Nat)
    (owner : String)
    (original refined : {items : List TransportSlice //
      (cost items).1 ≤ chars ∧ (cost items).2 ≤ bytes}) :
    {items : List TransportSlice // (cost items).1 ≤ chars ∧ (cost items).2 ≤ bytes} :=
  if packetContextCoverage owner original.val < packetContextCoverage owner refined.val &&
      packetContextCoherent owner refined.val then
    refined else original

theorem no_context_gain_keeps_original (chars bytes : Nat)
    (cost : List TransportSlice → Nat × Nat) (owner : String)
    (original refined : {items : List TransportSlice //
      (cost items).1 ≤ chars ∧ (cost items).2 ≤ bytes})
    (noGain : packetContextCoverage owner refined.val ≤ packetContextCoverage owner original.val) :
    preferContextGain chars bytes cost owner original refined = original := by
  simp [preferContextGain, Nat.not_lt.mpr noGain]

theorem incoherent_context_keeps_original (chars bytes : Nat)
    (cost : List TransportSlice → Nat × Nat) (owner : String)
    (original refined : {items : List TransportSlice //
      (cost items).1 ≤ chars ∧ (cost items).2 ≤ bytes})
    (incomplete : packetContextCoherent owner refined.val = false) :
    preferContextGain chars bytes cost owner original refined = original := by
  simp [preferContextGain, incomplete]

/-- Refine one already admitted explanation within the actual shared packet.
Every other slice stays intact. Only prepared original alternatives are
offered. Extra capacity is used for additional meaning coverage, never for
optional text or a repeated relation label. Equal coverage prefers fewer bytes.
This does not re-admit or enlarge the surrounding neighborhood. -/
def extendPacketContext (chars bytes : Nat) (cost : List TransportSlice → Nat × Nat)
    (accepted : {items : List TransportSlice //
      (cost items).1 ≤ chars ∧ (cost items).2 ≤ bytes})
    (owner : String) (alternatives : List TransportSlice) :
    {items : List TransportSlice // (cost items).1 ≤ chars ∧ (cost items).2 ≤ bytes} :=
  let position := accepted.val.findIdx (fun item => item.context.any (·.owner == owner))
  match accepted.val[position]? with
  | none => accepted
  | some prior => match prior.context with
    | none => accepted
    | some original =>
      let fixed := cost accepted.val
      let shell := (fixed.1 - prior.text.length, fixed.2 - prior.text.utf8ByteSize)
      let best := alternatives.foldl (fun (best : Option
          {result : ContextDelivery // result.sameEnvelope original ∧
            ∀ fragment ∈ original.fragments, fragment ∈ result.fragments}) candidate =>
        match candidate.context with
        | none => best
        | some offered => match checkedContextExtension original offered with
          | none => best
          | some checked =>
            let current := best.map (·.val) |>.getD original
            let coverage := checked.val.cueCoverage
            let oldCoverage := current.cueCoverage
            let text := checked.val.render
            if shell.1 + text.length ≤ chars && shell.2 + text.utf8ByteSize ≤ bytes &&
                (oldCoverage < coverage ||
                  (oldCoverage == coverage && text.utf8ByteSize < current.render.utf8ByteSize)) then
              some checked else best) none
      match best with
      | none => accepted
      | some checked =>
          let replacement : TransportSlice := { prior with
            keys := checked.val.keys
            text := checked.val.render
            context := some checked.val }
          let next := accepted.val.modify position (fun _ => replacement)
          -- The estimate above only chooses a proposal. The exact complete
          -- render, topology and source-status reserve certify admission.
          let measured := cost next
          if fits : measured.1 ≤ chars ∧ measured.2 ≤ bytes then
            ⟨next, fits⟩ else accepted

/-- The result certificate of the production validator binds preserved
observations and provenance to the actual returned context. -/
theorem checked_context_extension_preserves_observations (prior offered : ContextDelivery)
    (checked : {result : ContextDelivery // result.sameEnvelope prior ∧
      ∀ fragment ∈ prior.fragments, fragment ∈ result.fragments})
    (accepted : checkedContextExtension prior offered = some checked) :
    ∃ result, checkedContextExtension prior offered = some result ∧
      result.val.sameEnvelope prior ∧
      ∀ fragment ∈ prior.fragments, fragment ∈ result.val.fragments :=
  ⟨checked, accepted, checked.property⟩

theorem preferred_context_level_is_existing (plan : TransportSlice × List TransportSlice)
    (allowance : Nat × Nat) : preferredContextLevel plan allowance ≤ plan.2.length := by
  let levels := (List.range (plan.2.length + 1)).reverse
  let fits := fun level =>
    let slice := if level == 0 then plan.1 else plan.2[level - 1]?.getD plan.1
    slice.text.length ≤ allowance.1 && slice.text.utf8ByteSize ≤ allowance.2
  change (levels.find? fits).getD 0 ≤ plan.2.length
  cases found : levels.find? fits with
  | none => simp
  | some index =>
      simp only [Option.getD_some]
      have member := List.mem_of_find?_eq_some found
      simpa only [levels, List.mem_reverse, List.mem_range, Nat.lt_succ_iff] using member

/-- Search admission is independent of native completion authority. An
original meaning-nominated owner remains an entry for packet allocation even
when extraction put its data in the advisory source-support lane. -/
def meaningPacketEntry (nominated : List Value) (relation : Value) (slice : TransportSlice) : Bool :=
  nominated.contains relation || !slice.members.isEmpty

theorem nominated_support_remains_packet_entry (nominated : List Value) (relation : Value)
    (slice : TransportSlice) (present : relation ∈ nominated) :
    meaningPacketEntry nominated relation slice = true := by
  simp [meaningPacketEntry, present]

/-- An additional interpretation of the same parent Work adds less coverage
than original child observations. It remains eligible after those sources;
separate observations of a native/sub-Work are never demoted by this rule. -/
def evidenceOwnerPriority (earlier : List OutcomeEdge) (all : List AllEdge)
    (owner : OutcomeEdge) (entry : Bool) : Nat :=
  if all.any (fun edge => edge.children.contains owner.work) then 0
  else if earlier.any (fun previous => previous.work == owner.work) then 2
  else if entry then 1 else 2

theorem repeated_parent_follows_original_sources (earlier : List OutcomeEdge)
    (all : List AllEdge) (owner : OutcomeEdge) (entry : Bool)
    (parent : (all.any fun edge => edge.children.contains owner.work) = false)
    (repeated : (earlier.any fun previous => previous.work == owner.work) = true) :
    evidenceOwnerPriority earlier all owner entry = 2 := by
  unfold evidenceOwnerPriority
  rw [parent, repeated]
  rfl

theorem original_child_priority_retained (earlier : List OutcomeEdge)
    (all : List AllEdge) (owner : OutcomeEdge) (entry : Bool)
    (child : (all.any fun edge => edge.children.contains owner.work) = true) :
    evidenceOwnerPriority earlier all owner entry = 0 := by
  unfold evidenceOwnerPriority
  rw [child]
  rfl

/-- Original source-family rank precedes the distinction between a search
entry and its graph support. A later family's hit cannot consume capacity
ahead of the earlier family's non-hit prerequisite. -/
def evidenceAdmissionPriority (family : Nat) (entry : Bool) : Nat :=
  2 * family + if entry then 0 else 1

theorem same_family_entry_precedes_support (family : Nat) :
    evidenceAdmissionPriority family true < evidenceAdmissionPriority family false := by
  change 2 * family + 0 < 2 * family + 1
  omega

theorem earlier_family_support_precedes_later_entry (earlier later : Nat)
    (ranked : earlier < later) :
    evidenceAdmissionPriority earlier false < evidenceAdmissionPriority later true := by
  change 2 * earlier + 1 < 2 * later + 0
  omega

/-- Render bounded original data for one existing owner, whether it was a
search entry or reached through the original All/Union graph. Control fields
are inherited from the caller; source contexts cannot manufacture Matches. -/
def prepareContextualOwnerPart (delivered : List String) (windows : List Nat)
    (owner : OutcomeEdge) (connections : String) (sources : List SourceEvidence.Record)
    (slice : TransportSlice) (anchors : List Nat := []) : Nat → Option DeliveryPart :=
  if windows.isEmpty then fun _ => some {keys := slice.keys, text := slice.text} else
    match Matcher.atomText? owner.outcome with
    | none => fun _ => none
    | some source =>
      if source.length ≤ 4096 then fun _ => some {keys := slice.keys, text := slice.text} else
        match Matcher.atomText? owner.work with
        | none => fun _ => none
        | some work =>
          let decoded := (decodedToolText? source).map DecodedLayout.make
          let records := contextRecordSpans source decoded
          let heads := contextStructureHeads source decoded
          let structural := completeStructureContexts records
            (structureContextRanges source (work.length + 1) windows heads)
          let coherent := (rankedContextRanges source (work.length + 1) windows).map
            (coherentRecordContext records heads)
          let required := prepareCueViews records heads decoded
            (prerequisiteCueRanges source (work.length + 1) windows structural)
          let anchorViews := prepareAnchorViews records heads decoded
            (rankedContextRanges source (work.length + 1) anchors)
          let fixed := anchorViews ++ required ++ prepareContextViews records heads decoded
            -- Section entries were reserved above. Re-expanding a header
            -- here would cross its own paragraph/function boundary.
            (contextRangesWithStructurePrepared source (work.length + 1) windows 0 [] coherent)
          let previous := deliveredEvidenceRanges owner source delivered
          let cues := ((coreContextRanges source (work.length + 1) windows).map
            (recordContextRange records)).filterMap fun range => match decoded with
              | none => some range
              | some value => (decodedEvidenceUsing? value range).map (·.original)
          let receipt : ContextDelivery := {
            owner := relationKey owner.relation
            outcome := relationKey owner.outcome
            sourceChars := source.length
            cues := cues.map (fun range => (range.start, range.stop))
            leading := "", trailing := "", fragments := []}
          fun contextBudget => do
              if !receipt.novelCue delivered then none else do
                  let offered := ((expandedContextRanges source (work.length + 1) windows
                    contextBudget).flatMap
                      (·.subtractAll (coreContextRanges source (work.length + 1) windows))).map
                    (recordContextRange records)
                  -- Canonical scalar data must contain complete encoded characters.
                  -- A residual JSON quote or half of an escape is not new tool data.
                  let selected := offered.foldl (fun selected range =>
                    let novel := range.subtractAll (selected.views.map EvidenceView.range)
                    let views := novel.filterMap fun part => match decoded with
                      | none => some (EvidenceView.original part)
                      | some value => (decodedEvidenceUsing? value part).map EvidenceView.decoded
                    views.foldl (fun state view => state.offer owner [] view) selected)
                    (fixed.foldl (fun state view => offerContextView state owner decoded view)
                      (ContextSelection.empty : ContextSelection source contextBudget))
                  -- Plan before subtracting acknowledgements: receipt subtraction
                  -- must not repeatedly refill the budget from omitted text.
                  let ranges := sourceOrderedEvidence
                    ((remainingEvidence selected decoded previous).map (·.view))
                  let keys := ranges.map fun view => evidenceRangeKey owner view.range
                  -- A missing cue elsewhere in the owner cannot justify sending
                  -- only optional context from this fitted plan.
                  let selectedCues := cues.flatMap fun cue => ranges.filterMap fun view =>
                    let start := max cue.start view.range.start
                    let stop := min cue.stop view.range.stop
                    if start < stop then some (start, stop) else none
                  if ranges.isEmpty || selectedCues.isEmpty then none else do
                    let sources := sources.filter (fun record =>
                      !record.workspace.isEmpty || !record.files.isEmpty || !record.uris.isEmpty)
                    let provenance := if sources.isEmpty then "" else
                      "\n  OBSERVED SOURCES\n" ++ "\n".intercalate (sources.map fun record =>
                        "    workspace=" ++ record.workspace ++ " relative=" ++
                          ", ".intercalate (record.files.map (·.relative) ++ record.uris))
                    let context := {receipt with
                      envelopeKey := "f:outcome:" ++ receipt.owner ++ ":" ++ receipt.outcome
                      cues := selectedCues
                      leading := "WORK GRAPH " ++ relationKey owner.relation ++ "\n  WORK\n" ++ work ++
                      "\n" ++ connections ++ "\n  GROUNDED OUTCOME\n  EVIDENCE " ++ displayKey owner.outcome ++
                      "\n  [Original result context; omitted ranges remain in memory. This is not the whole Outcome.]\n"
                      trailing := "\n  TRACE\n" ++ "\n".intercalate (owner.observations.map renderObservation) ++
                      provenance ++ "\nEND WORK GRAPH\n"
                      fragments := ranges.map (fun view => {
                        first := view.range.start, original := view.range.text
                        decoded := match view with | .decoded _ => true | .original _ => false})}
                    some {keys, text := context.render, context := some context}

def prepareContextualOwnerData (delivered : List String) (windows : List Nat)
    (owner : OutcomeEdge) (connections : String) (sources : List SourceEvidence.Record)
    (slice : TransportSlice) : Nat → Option (List String × String) :=
  let prepared := prepareContextualOwnerPart delivered windows owner connections sources slice
  fun budget => (prepared budget).map fun part => (part.keys, part.text)

def contextualOwnerData (delivered : List String) (windows : List Nat)
    (owner : OutcomeEdge) (connections : String) (sources : List SourceEvidence.Record)
    (slice : TransportSlice) (contextBudget : Nat) : Option (List String × String) :=
  prepareContextualOwnerData delivered windows owner connections sources slice contextBudget

def prepareContextualOwnerSlice (delivered : List String) (windows : List Nat)
    (owner : OutcomeEdge) (connections : String) (sources : List SourceEvidence.Record)
    (slice : TransportSlice) (anchors : List Nat := []) : Nat → Option TransportSlice :=
  let body := prepareContextualOwnerPart delivered windows owner connections sources slice anchors
  fun contextBudget => (body contextBudget).map fun data =>
    {slice with keys := data.keys, text := data.text, context := data.context}

def contextualOwnerSlice (delivered : List String) (windows : List Nat)
    (owner : OutcomeEdge) (connections : String) (sources : List SourceEvidence.Record)
    (slice : TransportSlice) (contextBudget : Nat) : Option TransportSlice :=
  prepareContextualOwnerSlice delivered windows owner connections sources slice [] contextBudget

theorem contextual_owner_preserves_control (delivered : List String) (windows : List Nat)
    (owner : OutcomeEdge) (connections : String) (sources : List SourceEvidence.Record)
    (slice result : TransportSlice) (contextBudget : Nat)
    (accepted : contextualOwnerSlice delivered windows owner connections sources slice contextBudget = some result) :
    result.members = slice.members ∧ result.visibleKeys = slice.visibleKeys := by
  simp only [contextualOwnerSlice, prepareContextualOwnerSlice, Option.map_eq_some_iff] at accepted
  obtain ⟨data, _, equal⟩ := accepted
  cases equal
  exact ⟨rfl, rfl⟩

/-- A numerical evidence position selects contiguous context, not a single
matching line. An already selected projection without positions is preserved;
it is never enlarged to a whole owner merely because the budget permits it. -/
def prepareContextualSlice (delivered : List String) (windows : List Nat)
    (slice : TransportSlice) (anchors : List Nat := []) : Nat → Option TransportSlice :=
  match slice.members with
  | [] => fun _ => none
  | first :: _ =>
    let selected := slice.members.filter (·.matched.retrieved)
    if windows.isEmpty || selected.isEmpty then fun _ => some slice else
      let owner := first.matched.edge
      let connections := "\n".intercalate ((selected.map fun item =>
        "  PRIOR OUTCOME " ++ displayKey item.matched.projectedEdge.relation ++
          " -> EVIDENCE " ++ displayKey owner.outcome).eraseDups)
      prepareContextualOwnerSlice delivered windows owner connections first.sources
        {slice with members := selected, visibleKeys := (selected.map graphKey).eraseDups} anchors

def contextualSlice (delivered : List String) (windows : List Nat)
    (slice : TransportSlice) (contextBudget : Nat) : Option TransportSlice :=
  prepareContextualSlice delivered windows slice [] contextBudget

def prepareContextualSupportSlice (delivered : List String) (windows : List Nat)
    (support : SourceSupport roots all unions) (anchors : List Nat := []) : Nat → Option TransportSlice :=
  prepareContextualOwnerSlice delivered windows support.owner
    ("  SUPPORT OUTCOME " ++ displayKey support.owner.relation ++
      " -> EVIDENCE " ++ displayKey support.owner.outcome ++
      "\n  [Surrounding evidence reached through the saved graph, not a completion judgment.]")
    support.provenance (renderSourceSupport support) anchors

def contextualSupportSlice (delivered : List String) (windows : List Nat)
    (support : SourceSupport roots all unions) (contextBudget : Nat) : Option TransportSlice :=
  prepareContextualSupportSlice delivered windows support [] contextBudget

@[noinline] def prepareContextualOwnerPlan (delivered : List String) (windows : List Nat)
    (owner : OutcomeEdge) (connections : String) (sources : List SourceEvidence.Record)
    (slice : TransportSlice) (anchors : List Nat := []) (cache : ContextLayoutCache := none) : BudgetPlan DeliveryPart :=
  if windows.isEmpty then .constant (some {keys := slice.keys, text := slice.text}) else
    match Matcher.atomText? owner.outcome with
    | none => .constant none
    | some source =>
      if source.length ≤ 4096 then .constant (some {keys := slice.keys, text := slice.text}) else
        match Matcher.atomText? owner.work with
        | none => .constant none
        | some work =>
          let layout := cache.lookup source
          let decoded := layout.decoded
          let originalChars := match decoded with
            | some layout => layout.original
            | none => IndexedCharacters.make source
          let records := layout.records
          let heads := layout.heads
          let structural := completeStructureContexts records
            (structureContextRanges source (work.length + 1) windows heads)
          let coherent := (rankedContextRanges source (work.length + 1) windows).map
            (coherentRecordContext records heads)
          let required := prepareCueViews records heads decoded
            (prerequisiteCueRanges source (work.length + 1) windows structural)
          let anchorViews := prepareAnchorViews records heads decoded
            (rankedContextRanges source (work.length + 1) anchors)
          let fixed := anchorViews ++ required ++ prepareContextViews records heads decoded
            -- Section entries were reserved above. Re-expanding a header
            -- here would cross its own paragraph/function boundary.
            (contextRangesWithStructurePrepared source (work.length + 1) windows 0 [] coherent)
          let previous := deliveredEvidenceRanges owner source delivered
          let cues := ((coreContextRanges source (work.length + 1) windows).map
            (recordContextRange records)).filterMap fun range => match decoded with
              | none => some range
              | some value => (decodedEvidenceUsing? value range).map (·.original)
          let receipt : ContextDelivery := {
            owner := relationKey owner.relation
            outcome := relationKey owner.outcome
            sourceChars := source.length
            cues := cues.map (fun range => (range.start, range.stop))
            leading := "", trailing := "", fragments := []}
          .sized fun contextBudget => do
              if !receipt.novelCue delivered then none else do
                  let offered := ((expandedContextRanges source (work.length + 1) windows
                    contextBudget).flatMap
                      (·.subtractAll (coreContextRanges source (work.length + 1) windows))).map
                    (recordContextRange records)
                  -- Canonical scalar data must contain complete encoded characters.
                  -- A residual JSON quote or half of an escape is not new tool data.
                  let selected := offered.foldl (fun selected range =>
                    let novel := range.subtractAll (selected.views.map EvidenceView.range)
                    let views := novel.filterMap fun part => match decoded with
                      | none => some (EvidenceView.original part)
                      | some value => (decodedEvidenceUsing? value part).map EvidenceView.decoded
                    views.foldl (fun state view => state.offer owner [] view) selected)
                    (fixed.foldl (fun state view => offerContextView state owner decoded view)
                      (ContextSelection.empty : ContextSelection source contextBudget))
                  -- Plan before subtracting acknowledgements: receipt subtraction
                  -- must not repeatedly refill the budget from omitted text.
                  let ranges := sourceOrderedEvidence
                    ((remainingEvidence selected decoded previous).map (·.view))
                  let keys := ranges.map fun view => evidenceRangeKey owner view.range
                  -- A missing cue elsewhere in the owner cannot justify sending
                  -- only optional context from this fitted plan.
                  let selectedCues := cues.flatMap fun cue => ranges.filterMap fun view =>
                    let start := max cue.start view.range.start
                    let stop := min cue.stop view.range.stop
                    if start < stop then some (start, stop) else none
                  if ranges.isEmpty || selectedCues.isEmpty then none else do
                    let sources := sources.filter (fun record =>
                      !record.workspace.isEmpty || !record.files.isEmpty || !record.uris.isEmpty)
                    let provenance := if sources.isEmpty then "" else
                      "\n  OBSERVED SOURCES\n" ++ "\n".intercalate (sources.map fun record =>
                        "    workspace=" ++ record.workspace ++ " relative=" ++
                          ", ".intercalate (record.files.map (·.relative) ++ record.uris))
                    let context := {receipt with
                      envelopeKey := "f:outcome:" ++ receipt.owner ++ ":" ++ receipt.outcome
                      cues := selectedCues
                      leading := "WORK GRAPH " ++ relationKey owner.relation ++ "\n  WORK\n" ++ work ++
                      "\n" ++ connections ++ "\n  GROUNDED OUTCOME\n  EVIDENCE " ++ displayKey owner.outcome ++
                      "\n  [Original result context; omitted ranges remain in memory. This is not the whole Outcome.]\n"
                      trailing := "\n  TRACE\n" ++ "\n".intercalate (owner.observations.map renderObservation) ++
                      provenance ++ "\nEND WORK GRAPH\n"
                      fragments := ranges.map (fun view => {
                        first := view.range.start, original := originalChars.slice view.range.start (view.range.stop - view.range.start)
                        decoded := match view with | .decoded _ => true | .original _ => false})}
                    some {keys, text := context.render, context := some context}

theorem prepareContextualOwnerPlan_exact (delivered : List String) (windows : List Nat)
    (owner : OutcomeEdge) (connections : String) (sources : List SourceEvidence.Record)
    (slice : TransportSlice) (anchors : List Nat := []) (cache : ContextLayoutCache := none) :
    (prepareContextualOwnerPlan delivered windows owner connections sources slice anchors cache).eval =
      prepareContextualOwnerPart delivered windows owner connections sources slice anchors := by
  unfold prepareContextualOwnerPlan
  rw [ContextLayoutCache.lookup_fun_exact cache]
  funext budget
  cases outcome : Matcher.atomText? owner.outcome <;>
    cases work : Matcher.atomText? owner.work <;>
    simp only [prepareContextualOwnerPart, outcome, work, ContextLayout.make,
      IndexedCharacters.slice_exact, EvidenceRange.text]
  all_goals split <;> try rfl
  all_goals split <;> rfl

@[noinline] def prepareContextualSlicePlan (delivered : List String) (windows : List Nat)
    (slice : TransportSlice) (anchors : List Nat := []) (cache : ContextLayoutCache := none) : BudgetPlan TransportSlice :=
  match slice.members with
  | [] => .constant none
  | first :: _ =>
    let selected := slice.members.filter (·.matched.retrieved)
    if windows.isEmpty || selected.isEmpty then .constant (some slice) else
      let owner := first.matched.edge
      let connections := "\n".intercalate ((selected.map fun item =>
        "  PRIOR OUTCOME " ++ displayKey item.matched.projectedEdge.relation ++
          " -> EVIDENCE " ++ displayKey owner.outcome).eraseDups)
      let original := {slice with members := selected, visibleKeys := (selected.map graphKey).eraseDups}
      (prepareContextualOwnerPlan delivered windows owner connections first.sources original anchors cache).map fun data =>
        {original with keys := data.keys, text := data.text, context := data.context}

theorem prepareContextualSlicePlan_exact (delivered : List String) (windows : List Nat)
    (slice : TransportSlice) (anchors : List Nat := []) (cache : ContextLayoutCache := none) :
    (prepareContextualSlicePlan delivered windows slice anchors cache).eval = prepareContextualSlice delivered windows slice anchors := by
  funext budget
  cases members : slice.members with
  | nil => simp [prepareContextualSlicePlan, prepareContextualSlice, members, BudgetPlan.eval]
  | cons first rest =>
    simp only [prepareContextualSlicePlan, prepareContextualSlice, members]
    split
    · rfl
    · rw [BudgetPlan.eval_map, prepareContextualOwnerPlan_exact (anchors := anchors) (cache := cache)]
      rfl

@[noinline] def prepareContextualSupportPlan (delivered : List String) (windows : List Nat)
    (support : SourceSupport roots all unions) (anchors : List Nat := []) (cache : ContextLayoutCache := none) : BudgetPlan TransportSlice :=
  let original := renderSourceSupport support
  (prepareContextualOwnerPlan delivered windows support.owner
    ("  SUPPORT OUTCOME " ++ displayKey support.owner.relation ++
      " -> EVIDENCE " ++ displayKey support.owner.outcome ++
      "\n  [Surrounding evidence reached through the saved graph, not a completion judgment.]")
    support.provenance original anchors cache).map fun data =>
      {original with keys := data.keys, text := data.text, context := data.context}

theorem prepareContextualSupportPlan_exact (delivered : List String) (windows : List Nat)
    (support : SourceSupport roots all unions) (anchors : List Nat := []) (cache : ContextLayoutCache := none) :
    (prepareContextualSupportPlan delivered windows support anchors cache).eval =
      prepareContextualSupportSlice delivered windows support anchors := by
  funext budget
  unfold prepareContextualSupportPlan prepareContextualSupportSlice prepareContextualOwnerSlice
  rw [BudgetPlan.eval_map, prepareContextualOwnerPlan_exact (anchors := anchors) (cache := cache)]

theorem contextual_support_has_no_control (delivered : List String) (windows : List Nat)
    (support : SourceSupport roots all unions) (contextBudget : Nat) (result : TransportSlice)
    (accepted : contextualSupportSlice delivered windows support contextBudget = some result) :
    result.members = [] ∧ result.visibleKeys = [] := by
  have retained := contextual_owner_preserves_control delivered windows support.owner _
    support.provenance (renderSourceSupport support) result contextBudget accepted
  exact retained

theorem contextualSlice_without_positions (delivered : List String) (slice : TransportSlice)
    (contextBudget : Nat) (nonempty : slice.members ≠ []) :
    contextualSlice delivered [] slice contextBudget = some slice := by
  cases present : slice.members with
  | nil => exact False.elim (nonempty present)
  | cons first rest => simp [contextualSlice, prepareContextualSlice, present]

/-- A partial-range receipt cannot claim that the whole graph Outcome was
transported. Native-history and control receipts have separate namespaces. -/
theorem evidenceRangeKey_ne_graphKey (owner : OutcomeEdge) (range : EvidenceRange source)
    (selected : Selected) : evidenceRangeKey owner range ≠ graphKey selected := by
  intro equal
  have first := congrArg (fun text : String => text.toList.head?) equal
  simp [evidenceRangeKey, graphKey] at first

/-- One newly completed grounded projection may control planning once per turn. -/
def deliveryKey (selected : Selected) : String :=
  /-
  Rewording the current Work is not progress, but newly grounded result bytes
  are.  Use the same owner-plus-projection identity as transport, with a
  separate namespace for the one PreTool checkpoint.
  -/
  "d:" ++ relationKey selected.matched.edge.relation ++ ":" ++
    relationKey selected.handoffOutcome

theorem graphKey_ne_deliveryKey (selected : Selected) :
    graphKey selected ≠ deliveryKey selected := by
  intro equal
  have first := congrArg (fun text : String => text.toList.head?) equal
  simp [graphKey, deliveryKey] at first

def novelGraphRoot (delivered : List String) (selected : Selected) : Bool :=
  !graphVisibleInHistory delivered selected

def novelConnection (delivered : List String) (selected : Selected) : Bool :=
  !delivered.contains (deliveryKey selected)

/-- A checkpoint is new, completed, independently observed Work. -/
def Selected.checkpoints (delivered : List String) (selected : Selected) : Bool :=
  selected.blocks && novelConnection delivered selected

theorem Selected.checkpoint_requires_block
    {delivered : List String} {selected : Selected}
    (checkpoint : selected.checkpoints delivered = true) :
    selected.blocks = true := by
  simp [Selected.checkpoints] at checkpoint
  exact checkpoint.1

theorem Selected.checkpoint_requires_completed
    {delivered : List String} {selected : Selected}
    (checkpoint : selected.checkpoints delivered = true) :
    selected.applicability = .completed :=
  Selected.block_requires_completed (Selected.checkpoint_requires_block checkpoint)

theorem Selected.checkpoint_requires_local_connection
    {delivered : List String} {selected : Selected}
    (checkpoint : selected.checkpoints delivered = true) :
    selected.localConnection = true := by
  exact Selected.block_requires_local_connection
    (Selected.checkpoint_requires_block checkpoint)

theorem Selected.advisory_never_checkpoints
    {delivered : List String} {selected : Selected}
    (advisory : selected.applicability = .advisory) :
    selected.checkpoints delivered = false := by
  simp [Selected.checkpoints, Selected.blocks, advisory]

/-- Native history receives an authoritative Outcome subtree at most once per compaction epoch. -/
theorem delivered_graph_root_is_not_novel {delivered : List String}
    {selected : Selected} (present : graphKey selected ∈ delivered) :
    novelGraphRoot delivered selected = false := by
  simp [novelGraphRoot, graphVisibleInHistory, present]

/-- A turn already visible in native history cannot be echoed through another projection. -/
theorem native_history_owner_is_not_novel {delivered : List String}
    {selected : Selected}
    (present : nativeHistoryKey selected.matched.edge.relation ∈ delivered) :
    novelGraphRoot delivered selected = false := by
  simp [novelGraphRoot, graphVisibleInHistory, present]

/-- The same grounded projection cannot trigger a second judgment in one context epoch. -/
theorem delivered_connection_is_not_novel {delivered : List String}
    {selected : Selected} (present : deliveryKey selected ∈ delivered) :
    novelConnection delivered selected = false := by
  simp [novelConnection, present]

/-- A delivered completed connection cannot interrupt the identical retry. -/
theorem Selected.delivered_connection_never_checkpoints
    {delivered : List String} {selected : Selected}
    (present : deliveryKey selected ∈ delivered) :
    selected.checkpoints delivered = false := by
  simp [Selected.checkpoints, novelConnection, present]

theorem same_owner_projection_has_same_graph_key {left right : Selected}
    (sameOwner : left.matched.edge.relation = right.matched.edge.relation)
    (sameProjection : left.handoffOutcome = right.handoffOutcome) :
    graphKey left = graphKey right := by
  simp [graphKey, sameOwner, sameProjection]

/-- Rewording Work cannot recreate a checkpoint for already delivered evidence. -/
theorem same_owner_projection_has_same_delivery_key {left right : Selected}
    (sameOwner : left.matched.edge.relation = right.matched.edge.relation)
    (sameProjection : left.handoffOutcome = right.handoffOutcome) :
    deliveryKey left = deliveryKey right := by
  simp [deliveryKey, sameOwner, sameProjection]

/-- Delivery guidance only: a gap is neither a successful check nor a reason to
repeat exhausted investigation. This text never participates in matching or
certifies any Work as complete. -/
def evidenceGapGuidance : String :=
  "Prior unresolved work is history, not an instruction to investigate. " ++
  "Memory is optional evidence, not a checklist. Missing memory is not a new requirement. " ++
  "For uncovered requirements, check the " ++
  "smallest accessible local or MCP source; start from recorded paths, " ++
  "narrow the file or range, and bound matches before expanding. An empty search " ++
  "covers only its own scope and conditions. Distinguish unknown external " ++
  "state from established rules. Batch independent checks in one tool call; " ++
  "keep dependent checks sequential. After relevant accessible sources " ++
  "are exhausted, report facts and evidence gaps, mark the conclusion " ++
  "UNRESOLVED, and stop. Do not repeat a lookup just because a conclusion is unresolved. " ++
  "Resume only for new evidence, changed inputs or access, " ++
  "or a concrete new lead, uncovered scope or contradiction. Do not reread " ++
  "evidence for citation formatting; cite the recorded source without line numbers " ++
  "when they are unavailable. Failed or unavailable checks are not passing checks. " ++
  "Preserve the request's distinctions and cite the evidence."

theorem accepted_plan_cannot_resend (part : DeliveryPart) (context : ContextDelivery)
    (delivered : List String) (same : part.context = some context)
    (named : context.planKey.isEmpty = false) (present : delivered.contains context.planKey = true) :
    part.remaining delivered = none := by
  simp only [DeliveryPart.remaining, same]
  rw [named, present]
  simp

/-- Presentation history cannot change the pool from which a meaning-selected
packet is fitted. Publication removes acknowledgements after fitting. -/
def referencePlanningClaims (meaningSelected : Bool) (delivered : List String) : List String :=
  if meaningSelected then [] else delivered

theorem meaning_plan_independent_of_receipts (first second : List String) :
    referencePlanningClaims true first = referencePlanningClaims true second := rfl

/-- A fitted advisory plan belongs to an immutable observation and a human
question. Numerical positions can change when the index population changes;
that is not a new request. A different question, a new observation, or a new
context epoch may deliver data again. Native completion has separate keys. -/
def contextPlanKey (owner outcome question : String) : String :=
  "p:" ++ (Json.arr #[toJson owner, toJson outcome, toJson question]).compress

/-- Advisory context keeps the human scope. A grounded native connection
has its own concrete demand: accepting advice must not hide data required to
serve a different completed operation. This choice grants no authority. -/
def contextPlanQuestion (question operation : String) (native grounded : Bool) : String :=
  if native && grounded then operation else question

theorem advisory_plan_question_ignores_operations (question first second : String) (native : Bool) :
    contextPlanQuestion question first native false =
      contextPlanQuestion question second native false := by
  simp [contextPlanQuestion]

theorem grounded_native_plan_keeps_operation (question operation : String) :
    contextPlanQuestion question operation true true = operation := rfl

/-- Index updates cannot turn unused positions of an accepted original
observation into a new advisory plan for the same human question. -/
theorem accepted_observation_plan_cannot_refill (part : DeliveryPart)
    (context : ContextDelivery) (owner outcome question : String)
    (same : part.context = some {context with planKey := contextPlanKey owner outcome question}) :
    part.remaining [contextPlanKey owner outcome question] = none := by
  apply accepted_plan_cannot_resend part _ _ same
  · simp [contextPlanKey]
  · simp

/-- A proposed tool operation cannot redefine the relevance of surrounding
history. The human question remains the evidence query; native completion is
checked separately against the actual operation. -/
def surroundingEvidenceQuery (current : String) (question : Option String) : String :=
  question.getD current

theorem surrounding_evidence_query_does_not_follow_tools (first second question : String) :
    surroundingEvidenceQuery first (some question) =
      surroundingEvidenceQuery second (some question) := rfl

theorem surrounding_evidence_query_without_question (current : String) :
    surroundingEvidenceQuery current none = current := rfl

/-- Advisory positions belong to the human question, including before tools.
Changing a proposed command is not new evidence demand. Native completion
still uses the command independently in the matcher. -/
def sourcePositionQuery (current : String) (question : Option String) (_native : Bool) : String :=
  surroundingEvidenceQuery current question

theorem native_source_positions_keep_question (current question : String) :
    sourcePositionQuery current (some question) true = question := rfl

theorem source_positions_independent_of_operation (first second question : String)
    (native : Bool) :
    sourcePositionQuery first (some question) native =
      sourcePositionQuery second (some question) native := rfl

theorem initial_source_positions_keep_question (current question : String) :
    sourcePositionQuery current (some question) false = question := rfl

theorem refined_source_positions_keep_original (original located : List Nat) (position : Nat)
    (nominated : position ∈ original) : position ∈ refineSourcePositions original located := by
  simp only [refineSourcePositions, List.mem_eraseDups, List.mem_append]
  exact Or.inr nominated

theorem refined_source_positions_keep_locator (original located : List Nat) (position : Nat)
    (nominated : position ∈ located) : position ∈ refineSourcePositions original located := by
  simp only [refineSourcePositions, List.mem_eraseDups, List.mem_append]
  exact Or.inl nominated

/-- Charge a fixed small policy envelope, independently of wording within it.
The actual output still pays its complete graph, source and UTF-8 framing cost.
This prevents an instruction edit from silently changing the chosen evidence. -/
def policyPacketCost (policy : String) (actual : Nat × Nat) : Nat × Nat :=
  (actual.1 + (2048 - policy.length), actual.2 + (2048 - policy.utf8ByteSize))

theorem policy_packet_cost_covers_actual (policy : String) (actual : Nat × Nat) :
    actual.1 ≤ (policyPacketCost policy actual).1 ∧
      actual.2 ≤ (policyPacketCost policy actual).2 := by
  simp only [policyPacketCost]
  omega

theorem policy_packet_cost_wording_independent (policy : String) (base : Nat × Nat)
    (small : policy.length ≤ 2048 ∧ policy.utf8ByteSize ≤ 2048) :
    policyPacketCost policy (base.1 + policy.length, base.2 + policy.utf8ByteSize) =
      (base.1 + 2048, base.2 + 2048) := by
  apply Prod.ext <;> simp only [policyPacketCost] <;> omega

/-- The primary explanation is an original meaning-nominated owner, not an
explanation merely encountered while walking its neighboring graph. The
certificate travels with the actual choice used by fitting and refinement. -/
def primaryInterpretation (ranked : List OutcomeEdge) (nominated : List Value)
    (all : List AllEdge) : Option {owner : OutcomeEdge //
      owner ∈ ranked ∧ nominated.contains owner.relation = true ∧
      (all.any fun edge => edge.children.contains owner.work) = false} :=
  match found : ranked.attach.find? (fun owner =>
      nominated.contains owner.val.relation &&
        !(all.any fun edge => edge.children.contains owner.val.work)) with
  | none => none
  | some owner =>
      have selected := List.find?_some found
      have eligible : nominated.contains owner.val.relation = true ∧
          (all.any fun edge => edge.children.contains owner.val.work) = false := by
        obtain ⟨root, noChild⟩ := Bool.and_eq_true_iff.mp selected
        refine ⟨root, ?_⟩
        cases children : (all.any fun edge => edge.children.contains owner.val.work) with
        | false => rfl
        | true =>
            rw [children] at noChild
            contradiction
      some ⟨owner.val, owner.property, eligible⟩

theorem primary_interpretation_is_nominated (ranked : List OutcomeEdge)
    (nominated : List Value) (all : List AllEdge)
    (chosen : {owner : OutcomeEdge // owner ∈ ranked ∧
      nominated.contains owner.relation = true ∧
      (all.any fun edge => edge.children.contains owner.work) = false})
    (accepted : primaryInterpretation ranked nominated all = some chosen) :
    ∃ returned, primaryInterpretation ranked nominated all = some returned ∧
      nominated.contains returned.val.relation = true :=
  ⟨chosen, accepted, chosen.property.2.1⟩


/-- Advisory source context is ranked within original graph children with
recorded file data. This does not certify their meaning, current freshness,
operation closure or native completion. Other owners remain eligible. -/
def contextDataCandidates (all : List AllEdge)
    (ranked : List (OutcomeEdge × List SourceEvidence.Record)) :
    List (OutcomeEdge × List SourceEvidence.Record) :=
  ranked.filter fun row =>
    (all.any fun edge => edge.children.contains row.1.work) &&
    row.2.any (fun record => record.valid && record.files.any (·.content.isSome))

theorem context_data_has_original_child (all : List AllEdge)
    (ranked : List (OutcomeEdge × List SourceEvidence.Record))
    (row : OutcomeEdge × List SourceEvidence.Record)
    (present : row ∈ contextDataCandidates all ranked) :
    row ∈ ranked ∧ (all.any fun edge => edge.children.contains row.1.work) = true := by
  have kept := List.mem_filter.mp present
  exact ⟨kept.1, (Bool.and_eq_true_iff.mp kept.2).1⟩

/-- Historical explanations cannot multiply the reserved data-context
slots. Use the existing nomination allowance for original file observations
and retain the best nominated interpretation beside them. No owner is pruned
from the source graph, and these roles never enter native Match selection. -/
def contextEntryOwners (all : List AllEdge)
    (ranked : List (OutcomeEdge × List SourceEvidence.Record))
    (nominated : List Value) (interpretation : Option OutcomeEdge) : List Value :=
  let data := ((contextDataCandidates all ranked).take nominated.length).map (·.1.relation)
  if data.isEmpty then nominated else
    (data ++ interpretation.toList.map (·.relation)).eraseDups

end Eggshell.Plugin

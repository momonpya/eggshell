module

public import Eggshell.LogicalText
public import Eggshell.Quotient
public import Eggshell.ContextIndex
public import Eggshell.SplitFold
public import Eggshell.DeferredIteration
public import Eggshell.ValueHash

@[expose] public section

namespace Eggshell.Matcher

open Eggshell.LogicalText

def atomText? : Value → Option String
  | .atom bytes => String.fromUTF8? bytes
  | .apply _ _ => none

/--
A logical interval remembers both its exact normalized bytes and its unit
ordinals.  Match preparation therefore never rescans an Atom to rediscover the
same byte-to-unit correspondence.
-/
structure IndexedSpan where
  span : ByteSpan
  first : Nat
  last : Nat
  deriving Repr, DecidableEq, BEq, Hashable

namespace IndexedSpan

def units (span : IndexedSpan) : List Nat :=
  (List.range (span.last - span.first)).map (span.first + ·)

end IndexedSpan

def indexedSpan? (logical : LogicalText.T) (span : ByteSpan) : Option IndexedSpan := do
  let ordinals := LogicalText.unitsIn logical span
  let first ← ordinals.head?
  let final ← ordinals.getLast?
  pure { span, first, last := final + 1 }

abbrev SurfaceIndex := Std.HashMap String (List IndexedSpan)

def surfaceIndex (text : LogicalText.T) : SurfaceIndex :=
  LogicalText.grams text |>.foldl (fun index gram =>
    let span : IndexedSpan := { span := gram.span, first := gram.first, last := gram.last }
    index.insert gram.text (span :: index.getD gram.text [])) {}

def surfaceKeys (index : SurfaceIndex) : Std.HashSet String :=
  index.fold (fun keys key _ => keys.insert key) {}

structure Pattern where
  logical : LogicalText.T
  surfaceMemo : Thunk SurfaceIndex
  keysMemo : Thunk (Std.HashSet String)

def Pattern.surface (pattern : Pattern) : SurfaceIndex := pattern.surfaceMemo.get

def Pattern.surfaces (pattern : Pattern) : Std.HashSet String := pattern.keysMemo.get

def makePattern (logical : LogicalText.T) : Pattern :=
  let surface := Thunk.mk (fun _ => surfaceIndex logical)
  {
    logical
    surfaceMemo := surface
    keysMemo := Thunk.mk (fun _ => surfaceKeys surface.get)
  }

/-- Frequency counting needs logical units only. Building an unrelated result's
anchor index is delayed until a match actually requests it, then memoized. -/
theorem makePattern_surface_exact (logical : LogicalText.T) :
    (makePattern logical).surface = surfaceIndex logical := rfl

theorem makePattern_keys_exact (logical : LogicalText.T) :
    (makePattern logical).surfaces = surfaceKeys (surfaceIndex logical) := rfl

def compile (normalize : Normalizer) (text : String) : Pattern :=
  makePattern (LogicalText.build normalize text)

/-!
Native Work remains one persistent Atom and one Outcome owner.  The matcher
uses this private, rebuildable shell view only to prevent evidence from two
independent clauses being combined into a fragment that never occurred.
-/

inductive ShellQuote where
  | plain
  | single
  | double
  deriving Repr, DecidableEq

structure ShellSplit where
  quote : ShellQuote := .plain
  escaped : Bool := false
  parentheses : Nat := 0
  braces : Nat := 0
  current : List Char := []
  clauses : List String := []

namespace ShellSplit

def append (state : ShellSplit) (character : Char) : ShellSplit :=
  { state with current := character :: state.current }

def close (state : ShellSplit) : ShellSplit :=
  let clause := String.ofList state.current.reverse |>.trimAscii.copy
  if clause.isEmpty then { state with current := [] }
  else { state with current := [], clauses := clause :: state.clauses }

def topLevel (state : ShellSplit) : Bool :=
  state.quote = .plain && state.parentheses = 0 && state.braces = 0

end ShellSplit

def shellControlProgram (command : String) : Bool :=
  let text := command.trimAscii
  ["for ", "while ", "until ", "if ", "case ", "select ", "function "].any
      (fun marker => text.startsWith marker) ||
    ["; do", "; then", "; done", "; fi", "; esac"].any fun marker =>
      text.contains marker

/--
Split only unconditional top-level shell sequencing.  Quoted separators,
substitutions, pipelines, conditional `||`, and control programs stay atomic.
-/
def shellClauses (command : String) : List String :=
  if shellControlProgram command then [command.trimAscii.copy]
  else
    let rec scan (characters : List Char) (state : ShellSplit) : ShellSplit :=
      match characters with
      | [] => state.close
      | character :: tail =>
          if state.escaped then
            scan tail { (state.append character) with escaped := false }
          else match state.quote with
          | .single =>
              let state := state.append character
              scan tail (if character = '\'' then { state with quote := .plain } else state)
          | .double =>
              let state := state.append character
              if character = '\\' then scan tail { state with escaped := true }
              else scan tail (if character = '"' then { state with quote := .plain } else state)
          | .plain =>
              if character = '\\' then
                scan tail { (state.append character) with escaped := true }
              else if character = '\'' then
                scan tail { (state.append character) with quote := .single }
              else if character = '"' then
                scan tail { (state.append character) with quote := .double }
              else if character = '(' then
                scan tail { (state.append character) with
                  parentheses := state.parentheses + 1 }
              else if character = ')' then
                scan tail { (state.append character) with
                  parentheses := state.parentheses - 1 }
              else if character = '{' then
                scan tail { (state.append character) with braces := state.braces + 1 }
              else if character = '}' then
                scan tail { (state.append character) with braces := state.braces - 1 }
              else if state.topLevel && (character = ';' || character = '\n') then
                scan tail state.close
              else if state.topLevel && character = '&' then
                scan tail state.close
              else scan tail (state.append character)
      termination_by characters.length
    let clauses := (scan command.toList {}).clauses.reverse
    if clauses.isEmpty then [command.trimAscii.copy] else clauses

theorem shellClauses_ne_nil (command : String) : shellClauses command ≠ [] := by
  simp only [shellClauses]
  split
  · simp
  · split <;> simp_all

def shellTool (name : String) : Bool :=
  let normalized := name.toLower
  normalized = "bash" || normalized = "shell"

/-- Extract the shell program from lossless canonical native input for matching only. -/
def shellCommand? (input : String) : Option String := do
  let json ← (Lean.Json.parse input).toOption
  let command ← (json.getObjVal? "command").toOption
  command.getStr?.toOption

/-- A match-only view of one canonical `tool\ninput` Work Atom. -/
def nativeWorkSurfaces (text : String) : List String :=
  match text.splitOn "\n" with
  | [] => [text]
  | tool :: input =>
      if shellTool tool then
        let encoded := "\n".intercalate input
        let command := (shellCommand? encoded).getD encoded
        (shellClauses command).map (tool ++ "\n" ++ ·)
      else [text]

theorem nativeWorkSurfaces_ne_nil (text : String) : nativeWorkSurfaces text ≠ [] := by
  cases parts : text.splitOn "\n" with
  | nil => simp [nativeWorkSurfaces, parts]
  | cons tool input =>
      simp only [nativeWorkSurfaces, parts]
      split
      · intro empty
        exact shellClauses_ne_nil
          ((shellCommand? ("\n".intercalate input)).getD ("\n".intercalate input))
          (List.map_eq_nil_iff.mp empty)
      · simp

structure WorkPattern where
  pattern : Pattern
  value : Value
  /-- True only when this pattern denotes the complete persistent Work owner. -/
  whole : Bool

def compileWorkPatterns (normalize : Normalizer)
    (text : String) (native : Bool) : List WorkPattern :=
  let owner : WorkPattern := {
    pattern := compile normalize text
    value := .text text
    whole := true
  }
  if !native then [owner]
  else
    match nativeWorkSurfaces text with
    | [surface] => [{
        pattern := compile normalize surface
        value := .text text
        whole := true
      }]
    | fragments => owner :: fragments.map fun fragment => {
        pattern := compile normalize fragment
        value := .text fragment
        whole := false
      }

/-- Every rebuildable match view retains its complete authoritative Work owner. -/
theorem compileWorkPatterns_has_whole (normalize : Normalizer)
    (text : String) (native : Bool) :
    ∃ pattern ∈ compileWorkPatterns normalize text native,
      pattern.value = .text text ∧ pattern.whole = true := by
  simp only [compileWorkPatterns]
  split
  · simp
  · cases surfaces : nativeWorkSurfaces text with
    | nil => simp
    | cons first rest =>
        cases rest with
        | nil => simp
        | cons second rest => simp

/--
Whole native invocations are authoritative owners, not fragment search
domains.  Once an invocation has observable clause boundaries, comparisons
use those clauses only; otherwise an orderless match could combine a path from
one clause with a range or symbol from another and invent Work that never ran.
-/
def comparisonPatterns (patterns : List WorkPattern) : List WorkPattern :=
  let clauses := patterns.filter (!·.whole)
  if clauses.isEmpty then patterns else clauses

theorem comparisonPatterns_clause_only {patterns : List WorkPattern}
    (hasClause : (patterns.filter (!·.whole)).isEmpty = false)
    {pattern : WorkPattern} (member : pattern ∈ comparisonPatterns patterns) :
    pattern.whole = false := by
  simp only [comparisonPatterns, hasClause, Bool.false_eq_true, ↓reduceIte,
    List.mem_filter] at member
  simpa using member.2

structure Evidence where
  query : IndexedSpan
  target : IndexedSpan
  deriving Repr, DecidableEq, BEq, Hashable

/--
Every exact one-to-three-unit anchor remains evidence, but lookup is indexed
instead of comparing every query position with every target position.
-/
def surfaceEvidenceFromQuery (query target : Pattern) : List Evidence :=
  query.surface.fold (fun evidence gram spans =>
    spans.foldl (fun evidence querySpan =>
      (target.surface.getD gram []).foldl
          (fun evidence targetSpan =>
            { query := querySpan, target := targetSpan } :: evidence)
          evidence) evidence) []

def surfaceEvidenceFromTarget (query target : Pattern) : List Evidence :=
  target.surface.fold (fun evidence gram spans =>
    spans.foldl (fun evidence targetSpan =>
      (query.surface.getD gram []).foldl
          (fun evidence querySpan =>
            { query := querySpan, target := targetSpan } :: evidence)
          evidence) evidence) []

/-- The indexed join scans its smaller side; orientation of Evidence never changes. -/
def surfaceEvidence (query target : Pattern) : List Evidence :=
  if query.surface.size ≤ target.surface.size then
    surfaceEvidenceFromQuery query target
  else
    surfaceEvidenceFromTarget query target

def evidenceWeight (weights : Array Nat) (evidence : Evidence) : Nat :=
  evidence.query.units.foldl (fun total ordinal =>
    total + weights.getD ordinal 1) 0

def preferredEvidence (weights : Array Nat)
    (left right : Evidence) : Bool :=
  if evidenceWeight weights left != evidenceWeight weights right then
    evidenceWeight weights left > evidenceWeight weights right
  else if left.query.units.length != right.query.units.length then
    left.query.units.length > right.query.units.length
  else if left.target.units.length != right.target.units.length then
    left.target.units.length < right.target.units.length
  else if left.target.span.start != right.target.span.start then
    left.target.span.start < right.target.span.start
  else left.query.span.start < right.query.span.start

def rankedEvidence (weights : List Nat) (items : List Evidence) : List Evidence :=
  let weights := weights.toArray
  (items.toArray.mergeSort fun left right =>
    !preferredEvidence weights right left).toList

/-- Sorting evidence changes extraction cost only; it cannot invent or drop evidence. -/
theorem mem_rankedEvidence (weights : List Nat) (items : List Evidence)
    (item : Evidence) :
    item ∈ rankedEvidence weights items ↔ item ∈ items := by
  simp [rankedEvidence]

structure Coverage where
  coveredUnits : List Nat
  totalUnits : Nat
  coveredWeight : Nat
  totalWeight : Nat
  distinctiveAnchors : Nat
  querySpans : List ByteSpan
  targetSpans : List ByteSpan
  deriving Repr, DecidableEq

namespace Coverage

def complete (coverage : Coverage) : Bool :=
  coverage.totalUnits != 0 && coverage.coveredUnits.length = coverage.totalUnits

/--
Semantic completion is exact: every logical unit must occur in the current
Demand. Extraction cost never changes this judgment.
-/
theorem complete_iff_units (coverage : Coverage) :
    coverage.complete = true ↔
      coverage.totalUnits != 0 ∧
        coverage.coveredUnits.length = coverage.totalUnits := by
  simp [complete]

/--
Coverage magnitude is an extraction cost, not an admission threshold. A
natural-language overlap may be weak yet useful advisory work; only complete
forward coverage may erase a proposed operation.
-/
def compareScore (left right : Coverage) : Ordering :=
  compare (left.coveredWeight * right.totalWeight)
    (right.coveredWeight * left.totalWeight)

end Coverage

/-
An anchor identifies Work only when it is rare in the current Outcome corpus.
The criterion is relative rather than vocabulary-specific: a unit may occur in
at most one eighth of candidates, with one occurrence admitted in a small
corpus. Common repository roots and transport syntax therefore lose authority,
while symbols and natural-language terms retain it when they distinguish Work.
-/
def rareAnchor (noveltyCeiling weight : Nat) : Bool :=
  let candidateCount := noveltyCeiling - 1
  let documentFrequency := noveltyCeiling - weight
  documentFrequency ≤ Nat.max 1 (candidateCount / 8)

theorem rareAnchor_iff_frequency_bound (noveltyCeiling weight : Nat) :
    rareAnchor noveltyCeiling weight = true ↔
      noveltyCeiling - weight ≤ Nat.max 1 ((noveltyCeiling - 1) / 8) := by
  simp [rareAnchor]

def distinctiveAnchorCount (query : Pattern) (weights : List Nat)
    (noveltyCeiling : Nat) (covered : List Nat) : Nat :=
  (covered.filterMap fun ordinal =>
    if rareAnchor noveltyCeiling (weights.getD ordinal 0) then
      match query.logical.units[ordinal]? with
      | some unit => if unit.text.isEmpty then none else some unit.text
      | none => none
    else none).eraseDups.length

def workCoverage (query : Pattern) (weights : List Nat)
    (noveltyCeiling : Nat) (ranked : List Evidence) : Option Coverage :=
  let selected := ranked.foldl (fun selected candidate =>
    let queryUsed := selected.flatMap (·.query.units)
    let targetUsed := selected.flatMap (·.target.units)
    if candidate.query.units.any queryUsed.contains ||
        candidate.target.units.any targetUsed.contains then selected
    else selected ++ [candidate]) []
  if selected.isEmpty then none else
  let workUnits := List.range query.logical.units.length
  let covered := selected.flatMap (·.query.units) |> hashDistinct
  let coveredWeight := covered.foldl (fun total ordinal =>
    total + weights.getD ordinal 1) 0
  let totalWeight := workUnits.foldl (fun total ordinal =>
    total + weights.getD ordinal 1) 0
  some {
    coveredUnits := covered
    totalUnits := workUnits.length
    coveredWeight
    totalWeight
    distinctiveAnchors := distinctiveAnchorCount query weights noveltyCeiling covered
    querySpans := selected.map (·.query.span) |> hashDistinct
    targetSpans := selected.map (·.target.span) |> hashDistinct
  }

def sameLogicalUnits (left right : Pattern) : Bool :=
  left.logical.units.map (·.text) == right.logical.units.map (·.text)

def completeCoverage (pattern : Pattern) (weights : List Nat)
    (noveltyCeiling : Nat) : Coverage :=
  let covered := List.range pattern.logical.units.length
  {
    coveredUnits := covered
    totalUnits := covered.length
    coveredWeight := weights.foldl (· + ·) 0
    totalWeight := weights.foldl (· + ·) 0
    distinctiveAnchors := distinctiveAnchorCount pattern weights noveltyCeiling covered
    querySpans := pattern.logical.units.map (·.logical)
    targetSpans := pattern.logical.units.map (·.logical)
  }

/-- Every aligned unit of one atomic Work participates; no best-fragment shortcut closes it. -/
def pairedCoverages (query target : Pattern)
    (queryWeights targetWeights : List Nat) (noveltyCeiling : Nat) :
    List (Coverage × Coverage) :=
  if LogicalText.isEmpty query.logical || LogicalText.isEmpty target.logical ||
      queryWeights.length != query.logical.units.length ||
      targetWeights.length != target.logical.units.length then []
  else if sameLogicalUnits query target then
    [(completeCoverage query queryWeights noveltyCeiling,
      completeCoverage target targetWeights noveltyCeiling)]
  else
    let forward := rankedEvidence queryWeights (surfaceEvidence query target)
    let reverse := rankedEvidence targetWeights (surfaceEvidence target query)
    match workCoverage query queryWeights noveltyCeiling forward,
        workCoverage target targetWeights noveltyCeiling reverse with
    | some queryInTarget, some targetInQuery => [(queryInTarget, targetInQuery)]
    | _, _ => []

/--
Outcome text is fallible context, never equality authority.  Its coverage is
therefore the exact orderless multiset intersection of normalized units.  Each
target occurrence is consumed once, avoiding the quadratic Cartesian product
of repeated words in large native results while preserving concrete source
spans for the handoff.
-/
def surfaceContextCover (query target : Pattern)
    (weights : List Nat) (noveltyCeiling : Nat) : Option Coverage :=
  if LogicalText.isEmpty query.logical || LogicalText.isEmpty target.logical ||
      weights.length != query.logical.units.length then none
  else
    let rec consume : List LogicalText.Unit → List Nat → Nat →
        SurfaceIndex → List Nat → Nat → List ByteSpan →
        List ByteSpan → (List Nat × Nat × List ByteSpan × List ByteSpan)
      | [], _, _, _, covered, coveredWeight, querySpans, targetSpans =>
          (covered.reverse, coveredWeight, querySpans.reverse, targetSpans.reverse)
      | _, [], _, _, covered, coveredWeight, querySpans, targetSpans =>
          (covered.reverse, coveredWeight, querySpans.reverse, targetSpans.reverse)
      | unit :: units, weight :: rest, ordinal, remaining, covered,
          coveredWeight, querySpans, targetSpans =>
          let occurrences := (remaining.getD unit.text []).filter fun span =>
            span.last = span.first + 1
          match occurrences with
          | [] => consume units rest (ordinal + 1) remaining covered
              coveredWeight querySpans targetSpans
          | targetSpan :: tail =>
              consume units rest (ordinal + 1) (remaining.insert unit.text tail)
                (ordinal :: covered) (coveredWeight + weight)
                (unit.logical :: querySpans) (targetSpan.span :: targetSpans)
    let (covered, coveredWeight, querySpans, targetSpans) :=
      consume query.logical.units weights 0 target.surface [] 0 [] []
    if covered.isEmpty then none else
      some {
        coveredUnits := covered
        totalUnits := query.logical.units.length
        coveredWeight
        totalWeight := weights.foldl (· + ·) 0
        distinctiveAnchors :=
          distinctiveAnchorCount query weights noveltyCeiling covered
        querySpans
        targetSpans
      }

/-- Reverse visibility needs only existence and positive weight. It must not
retain one coverage entry, source span, or normalized unit per Outcome word. -/
structure ContextSummary where
  remaining : SurfaceIndex
  count : Nat := 0
  weight : Nat := 0

def ContextSummary.step (state : ContextSummary) (unit : LogicalText.Unit)
    (weight : Nat) : ContextSummary :=
  match (state.remaining.getD unit.text []).filter (fun span => span.last = span.first + 1) with
  | [] => state
  | _ :: tail => ⟨state.remaining.insert unit.text tail, state.count + 1, state.weight + weight⟩

def ContextSummary.consume : List LogicalText.Unit → List Nat → ContextSummary → ContextSummary
  | unit :: units, weight :: weights, state => consume units weights (state.step unit weight)
  | _, _, state => state

/-- Projection of the existing coverage consumer, including repeated words and
arbitrary weights. This is an equality with the production reference algorithm,
not merely an equality with another bounded implementation. -/
theorem ContextSummary.consume_exact (units : List LogicalText.Unit) (weights : List Nat)
    (ordinal : Nat) (remaining : SurfaceIndex) (covered : List Nat) (weight : Nat)
    (querySpans targetSpans : List ByteSpan) :
    let result := surfaceContextCover.consume units weights ordinal remaining covered weight querySpans targetSpans
    let summary := ContextSummary.consume units weights ⟨remaining, covered.length, weight⟩
    summary.count = result.1.length ∧ summary.weight = result.2.1 := by
  induction units generalizing weights ordinal remaining covered weight querySpans targetSpans with
  | nil => simp [surfaceContextCover.consume, ContextSummary.consume]
  | cons unit units ih =>
    cases weights with
    | nil => simp [surfaceContextCover.consume, ContextSummary.consume]
    | cons next weights =>
      simp only [surfaceContextCover.consume, ContextSummary.consume, ContextSummary.step]
      split
      · exact ih _ _ _ _ _ _ _
      · simpa only [List.length_cons] using
          ih weights (ordinal + 1) _ (ordinal :: covered) (weight + next)
            (unit.logical :: querySpans) (_ :: targetSpans)

theorem ContextSummary.consume_fold (units : List LogicalText.Unit)
    (weight : LogicalText.Unit → Nat) (state : ContextSummary) :
    ContextSummary.consume units (units.map weight) state =
      units.foldl (fun state unit => state.step unit (weight unit)) state := by
  induction units generalizing state with
  | nil => rfl
  | cons unit units ih => simpa only [List.map_cons, ContextSummary.consume, List.foldl_cons] using ih _

/-- Each step replaces an already present occurrence bucket by a suffix.
The number of buckets and retained occurrences can never grow with Outcome size. -/
theorem ContextSummary.step_bucket_bound (state : ContextSummary)
    (unit : LogicalText.Unit) (weight : Nat) (key : String) :
    ((state.step unit weight).remaining.getD key []).length ≤ (state.remaining.getD key []).length := by
  simp only [ContextSummary.step]
  split
  · exact Nat.le_refl _
  · rename_i first tail found
    by_cases same : unit.text = key
    · subst key
      have shorter := List.length_filter_le
        (fun span : IndexedSpan => decide (span.last = span.first + 1)) (state.remaining.getD unit.text [])
      rw [found] at shorter
      simp only [Std.HashMap.getD_insert, beq_self_eq_true, ↓reduceIte]
      simp only [List.length_cons] at shorter
      omega
    · simp [Std.HashMap.getD_insert, same]

theorem ContextSummary.step_key_count (state : ContextSummary)
    (unit : LogicalText.Unit) (weight : Nat) :
    (state.step unit weight).remaining.size = state.remaining.size := by
  simp only [ContextSummary.step]
  split
  · rfl
  · rename_i first tail found
    have present : state.remaining.contains unit.text = true := by
      cases absent : state.remaining.contains unit.text with
      | true => rfl
      | false =>
        have empty := Std.HashMap.getD_eq_fallback_of_contains_eq_false
          (fallback := []) absent
        simp [empty] at found
    have member := Std.HashMap.contains_iff_mem.mp present
    simp [Std.HashMap.size_insert, member]

theorem ContextSummary.fold_bucket_bound (units : List LogicalText.Unit)
    (weight : LogicalText.Unit → Nat) (state : ContextSummary) (key : String) :
    ((units.foldl (fun state unit => state.step unit (weight unit)) state).remaining.getD key []).length ≤
      (state.remaining.getD key []).length := by
  induction units generalizing state with
  | nil => exact Nat.le_refl _
  | cons unit units ih =>
    exact Nat.le_trans (ih (state.step unit (weight unit))) (state.step_bucket_bound unit (weight unit) key)

theorem ContextSummary.fold_key_count (units : List LogicalText.Unit)
    (weight : LogicalText.Unit → Nat) (state : ContextSummary) :
    (units.foldl (fun state unit => state.step unit (weight unit)) state).remaining.size = state.remaining.size := by
  induction units generalizing state with
  | nil => rfl
  | cons unit units ih =>
    exact (ih (state.step unit (weight unit))).trans (state.step_key_count unit (weight unit))

def fragmentJudgment (priorInDemand demandInPrior : Coverage)
    (sameFragment subwork pastWholeWork groundedFragment : Bool) :
    ApplicabilityJudgment :=
  /-
  Local equality and applicability are separate. A whole historical Work may
  control the current plan only when it is wholly contained in the Demand. A
  smaller run-local fragment may control only that same fragment when actual
  result bytes ground it. The fragment need not equal the larger invocation
  that carried it; the unmatched Demand remains open. Ungrounded overlap stays
  advisory.
  -/
  let reusable := sameFragment && subwork &&
    ((pastWholeWork && priorInDemand.complete) ||
      (groundedFragment &&
        (priorInDemand.complete || demandInPrior.complete)))
  let direction := if reusable then .pastWorkInsideCurrentDemand
    else if priorInDemand.complete then .pastWorkInsideCurrentDemand
    else if demandInPrior.complete then .currentDemandInsidePastWork
    else .overlapping
  { direction, reusableOutcome := reusable }

/-- Completion requires local identity and one complete, observed positive subwork. -/
theorem fragment_completion_requires_local_identity
    (priorInDemand demandInPrior : Coverage)
    (sameFragment subwork pastWholeWork groundedFragment : Bool)
    (completed : (fragmentJudgment priorInDemand demandInPrior
      sameFragment subwork pastWholeWork groundedFragment).delivery = .completed) :
    sameFragment = true ∧ subwork = true ∧
      ((pastWholeWork = true ∧ priorInDemand.complete = true) ∨
        (groundedFragment = true ∧
          (priorInDemand.complete = true ∨ demandInPrior.complete = true))) := by
  have reusable := ApplicabilityJudgment.completed_only_for_forward_reusable completed |>.2
  simp only [fragmentJudgment, Bool.and_eq_true, Bool.or_eq_true] at reusable
  exact ⟨reusable.1.1, reusable.1.2, reusable.2⟩

/-- Equality may reconnect a parent turn, but only an All child may erase Work. -/
theorem parent_turn_never_completes
    (priorInDemand demandInPrior : Coverage)
    (sameFragment pastWholeWork groundedFragment : Bool) :
    (fragmentJudgment priorInDemand demandInPrior sameFragment false
      pastWholeWork groundedFragment).delivery =
      .advisory := by
  simp [fragmentJudgment, ApplicabilityJudgment.delivery]

structure WorkAlignment where
  priorInDemand : Coverage
  demandInPrior : Coverage
  /-- True exactly when the Outcome owner occupies an All-child position. -/
  subwork : Bool
  /-- A match-only clause may reconnect its owner, but cannot complete that owner. -/
  pastWholeWork : Bool
  /-- The whole current and historical Work already share one active equivalence class. -/
  wholeWorkIdentity : Bool
  /-- The selected fragments share one active run-local equivalence class. -/
  fragmentIdentity : Bool
  currentFragment : Value
  pastFragment : Value
  currentSpan : ByteSpan
  pastSpan : ByteSpan
  deriving DecidableEq

/--
Equality and context have different witnesses.  A child Operation is grounded
by the fragment currently being proposed; a parent Turn only nominates a prior
subtree, so its Outcome is grounded against the whole current Demand.
-/
def WorkAlignment.contextDemand (aligned : WorkAlignment) (current : Value) : Value :=
  if aligned.subwork then aligned.currentFragment else current

theorem WorkAlignment.parent_contextDemand {aligned : WorkAlignment} {current : Value}
    (parent : aligned.subwork = false) :
    aligned.contextDemand current = current := by
  simp [WorkAlignment.contextDemand, parent]

theorem WorkAlignment.subwork_contextDemand {aligned : WorkAlignment} {current : Value}
    (subwork : aligned.subwork = true) :
    aligned.contextDemand current = aligned.currentFragment := by
  simp [WorkAlignment.contextDemand, subwork]

/-- Outcome text may satisfy a Demand fragment, but never establishes Work identity. -/
structure ContextAlignment where
  /-- Context coverage is observed only through positive evidence and the exact
  projected source bytes. Keeping an entire Outcome's unused coverage table
  here would make memory usage depend on the size of that Outcome. -/
  hasWeightedEvidence : Bool
  /-- Exact source lines carrying the matched Outcome evidence, never new authority. -/
  outcomeFragment : Option Value := none
  alreadyVisible : Bool := false
  deriving DecidableEq

def ContextAlignment.ofCoverage (coverage : Coverage) (fragment : Option Value := none)
    (visible : Bool := false) : ContextAlignment :=
  ⟨coverage.coveredWeight != 0, fragment, visible⟩

theorem ContextAlignment.ofCoverage_grounding (coverage : Coverage)
    (fragment : Option Value) (visible : Bool) :
    (ContextAlignment.ofCoverage coverage fragment visible).hasWeightedEvidence =
      (coverage.coveredWeight != 0) := rfl

def ContextSummary.alignment (summary : ContextSummary) : Option ContextAlignment :=
  if summary.count = 0 then none else some ⟨summary.weight != 0, none, true⟩

/-- Scan old Outcome units without building an Outcome Pattern, its weight
list, or a coverage/source-span list. The retained index belongs to the current
evidence only, and every step can only shrink its buckets. -/
def reverseContext (normalize : Normalizer) (weight : LogicalText.Unit → Nat)
    (outcome : String) (evidence : Pattern) : Option ContextAlignment :=
  if LogicalText.isEmpty evidence.logical then none else
    (foldUnits normalize outcome (fun state unit => state.step unit (weight unit))
      ({remaining := evidence.surface} : ContextSummary)).alignment

theorem reverseContext_exact (normalize : Normalizer) (weight : LogicalText.Unit → Nat)
    (outcome : String) (evidence : Pattern) (ceiling : Nat) :
    reverseContext normalize weight outcome evidence =
      (surfaceContextCover (compile normalize outcome) evidence
        ((build normalize outcome).units.map weight) ceiling).map
          (fun coverage => ContextAlignment.ofCoverage coverage none true) := by
  let units := (build normalize outcome).units
  have projected := ContextSummary.consume_exact units (units.map weight) 0
    evidence.surface [] 0 [] []
  simp only [List.length_nil] at projected
  unfold reverseContext
  rw [foldUnits_exact, ← ContextSummary.consume_fold]
  change (if LogicalText.isEmpty evidence.logical then none else
    (ContextSummary.consume units (units.map weight) ⟨evidence.surface, 0, 0⟩).alignment) = _
  unfold surfaceContextCover compile
  simp only [makePattern, LogicalText.isEmpty, List.length_map, bne_self_eq_false, Bool.or_false]
  by_cases empty : units = []
  · simp [units] at empty
    simp [units, empty, ContextSummary.consume, ContextSummary.alignment]
  · have nonempty : units.isEmpty = false := List.isEmpty_eq_false_iff.mpr empty
    change (if evidence.logical.units.isEmpty then none else
      (ContextSummary.consume units (units.map weight) ⟨evidence.surface, 0, 0⟩).alignment) =
      (if units.isEmpty || evidence.logical.units.isEmpty then none else _).map _
    rw [nonempty]
    cases evidence.logical.units.isEmpty <;>
      simp only [Bool.false_or, Bool.false_eq_true, ↓reduceIte, Option.map_none]
    · simp only [ContextSummary.alignment, projected.1, projected.2]
      have zero : ∀ xs : List Nat, (xs.length = 0) ↔ xs.isEmpty = true := by
        intro xs; cases xs <;> simp
      simp only [zero]
      split <;> simp_all [ContextAlignment.ofCoverage, units]

/-- One Outcome owner with independent Work-identity and positive-result lanes. -/
structure Match (owner : Type := OutcomeEdge) where
  demand : Value
  edge : owner
  work : WorkAlignment
  context : Option ContextAlignment := none
  /-- External relatedness is deliverable context, never equality authority. -/
  retrieved : Bool := false

namespace Match

/-- Owner representation is separate from Work/evidence decisions. A stored
reference can pass through the same kernel without an invented short Value. -/
def mapOwner (replace : α → β) (matched : Match α) : Match β := {
  demand := matched.demand
  edge := replace matched.edge
  work := matched.work
  context := matched.context
  retrieved := matched.retrieved }

@[simp] theorem mapOwner_id (matched : Match α) : matched.mapOwner id = matched := by
  cases matched; rfl

@[simp] theorem mapOwner_comp (first : α → β) (second : β → γ) (matched : Match α) :
    (matched.mapOwner first).mapOwner second = matched.mapOwner (second ∘ first) := rfl

def groundedContext (matched : Match α) : Bool :=
  matched.context.any fun context =>
    context.hasWeightedEvidence

/-- Historical Outcome bytes may ground advice; bytes from the current result may not. -/
def transportGroundedContext (matched : Match α) : Bool :=
  matched.context.any fun context =>
    !context.alreadyVisible && context.hasWeightedEvidence

theorem transportGroundedContext_is_grounded {matched : Match α}
    (transported : matched.transportGroundedContext = true) :
    matched.groundedContext = true := by
  cases context : matched.context with
  | none => simp [transportGroundedContext, context] at transported
  | some value =>
      simp [transportGroundedContext, groundedContext, context] at transported ⊢
      exact transported.2

/-- A native fragment is grounded only by result bytes projected from its owner. -/
def groundedOutcomeFragment (matched : Match α) : Bool :=
  matched.context.any fun context =>
    context.hasWeightedEvidence &&
      context.outcomeFragment.isSome

def workJudgment (matched : Match α) : ApplicabilityJudgment :=
  fragmentJudgment matched.work.priorInDemand matched.work.demandInPrior
    matched.work.fragmentIdentity matched.work.subwork matched.work.pastWholeWork
    matched.groundedOutcomeFragment

def judgment (matched : Match α) : ApplicabilityJudgment :=
  if matched.retrieved then
    { direction := .overlapping, reusableOutcome := false }
  else matched.workJudgment

def applicability (matched : Match α) : Applicability :=
  if matched.judgment.delivery = .completed then .completed
  else .advisory

def projectionWork (matched : Match α) : Value :=
  /-
  A child Outcome may satisfy one demanded fragment. A parent Turn is advisory
  for the current Demand; making the whole parent an All-child would incorrectly
  demand every unrelated historical sibling. The original owner remains Exact
  provenance on the projected Outcome.
  -/
  if matched.work.subwork then matched.work.currentFragment else matched.demand

theorem parent_projection_keeps_current_demand {matched : Match α}
    (parent : matched.work.subwork = false) :
    matched.projectionWork = matched.demand := by
  simp [projectionWork, parent]

/-- Preserve the distinction between the whole saved owner and a grounded
fragment without forcing the saved Outcome into a resident Value. -/
inductive OutcomeProjection where
  | owner
  | fragment (value : Value)
  deriving DecidableEq

def OutcomeProjection.resolve (whole : α) (fragment : Value → α) : OutcomeProjection → α
  | .owner => whole
  | .fragment value => fragment value

def outcomeProjection (matched : Match α) : OutcomeProjection :=
  /-
  Authority remains the whole durable Outcome. Transport is smaller: a parent
  synthesis and a whole Operation keep the whole result, while a bounded
  native clause carries only the exact result fragment that grounded it. The
  derived Outcome cites its durable owner as Exact provenance.
  -/
  if !matched.work.subwork || matched.work.wholeWorkIdentity ||
      (matched.workJudgment.delivery = .completed &&
        matched.work.pastWholeWork && matched.work.priorInDemand.complete) then
    .owner
  else
    ((matched.context.bind (·.outcomeFragment)).map OutcomeProjection.fragment).getD .owner

def projectionOutcome (matched : Match) : Value :=
  matched.outcomeProjection.resolve matched.edge.outcome id

theorem projectionOutcome_reference (matched : Match) :
    matched.projectionOutcome =
      if !matched.work.subwork || matched.work.wholeWorkIdentity ||
          (matched.workJudgment.delivery = .completed && matched.work.pastWholeWork &&
            matched.work.priorInDemand.complete) then matched.edge.outcome
      else (matched.context.bind (·.outcomeFragment)).getD matched.edge.outcome := by
  unfold projectionOutcome outcomeProjection
  split
  · rfl
  · cases matched.context.bind (·.outcomeFragment) <;> rfl

@[simp] theorem outcomeProjection_mapOwner (replace : α → β) (matched : Match α) :
    (matched.mapOwner replace).outcomeProjection = matched.outcomeProjection := rfl

theorem projected_fragment_is_grounded (matched : Match α) (fragment : Value)
    (selected : matched.outcomeProjection = .fragment fragment) :
    ∃ context, matched.context = some context ∧ context.outcomeFragment = some fragment := by
  unfold outcomeProjection at selected
  split at selected
  · contradiction
  · cases context : matched.context with
    | none => simp [context] at selected
    | some value =>
      cases part : value.outcomeFragment with
      | none => simp [context, part] at selected
      | some found =>
        have same : found = fragment := by simpa [context, part] using selected
        exact ⟨value, rfl, by simpa [same] using part⟩

/-- A transported result is either its authority or exact bytes grounded in it. -/
theorem projectionOutcome_is_owned_or_grounded (matched : Match) :
    matched.projectionOutcome = matched.edge.outcome ∨
      ∃ context fragment,
        matched.context = some context ∧
        context.outcomeFragment = some fragment ∧
        matched.projectionOutcome = fragment := by
  rw [projectionOutcome_reference]
  split
  · exact Or.inl rfl
  · cases matched.context with
    | none =>
        left
        rfl
    | some context =>
        cases projected : context.outcomeFragment with
        | none =>
            left
            simp [projected]
        | some fragment =>
            right
            exact ⟨context, fragment, rfl, projected, by simp [projected]⟩

/-- A projected relation retains its original owner as Exact provenance.
Stored owners need not carry either the Outcome body or the provenance tree. -/
inductive ProjectedOwner (owner : Type) where
  | original (source : owner)
  | derived (work : Value) (outcome : OutcomeProjection) (source : owner)
  deriving DecidableEq

def ProjectedOwner.mapOwner (interpret : α → β) : ProjectedOwner α → ProjectedOwner β
  | .original source => .original (interpret source)
  | .derived work outcome source => .derived work outcome (interpret source)

def ProjectedOwner.resolve (interpret : α → OutcomeEdge) : ProjectedOwner α → OutcomeEdge
  | .original source => interpret source
  | .derived work outcome source =>
    (interpret source).project work (outcome.resolve (interpret source).outcome id)

theorem ProjectedOwner.resolve_map (first : α → β) (interpret : β → OutcomeEdge)
    (projection : ProjectedOwner α) :
    (projection.mapOwner first).resolve interpret = projection.resolve (interpret ∘ first) := by
  cases projection <;> rfl

/-- Comparing a grounded fragment with its complete owner can require IO.
Skip that comparison when Work already differs, or the projection is known
to be the whole owner. An unresolved comparison must remain in the monad. -/
def ProjectedOwner.planM [Monad m] (source : α) (sameWork : Bool)
    (sameOutcome : Value → m Bool) (work : Value) (outcome : OutcomeProjection) :
    m (ProjectedOwner α) := do
  if !sameWork then return .derived work outcome source
  match outcome with
  | .owner => pure (.original source)
  | .fragment value =>
    if ← sameOutcome value then pure (.original source)
    else pure (.derived work outcome source)

/-- This is an effect equality: the comparison action is never executed,
regardless of the saved owner's body size or the action's failure behavior. -/
theorem ProjectedOwner.planM_owner [Monad m] (source : α) (sameWork : Bool)
    (sameOutcome : Value → m Bool) (work : Value) :
    planM source sameWork sameOutcome work .owner =
      pure (if sameWork then .original source else .derived work .owner source) := by
  cases sameWork <;> rfl

theorem ProjectedOwner.planM_differentWork [Monad m] (source : α)
    (sameOutcome : Value → m Bool) (work : Value) (outcome : OutcomeProjection) :
    planM source false sameOutcome work outcome = pure (.derived work outcome source) := rfl

theorem ProjectedOwner.planM_pure [Monad m] [LawfulMonad m] (source : α)
    (sameWork : Bool) (sameOutcome : Value → Bool) (work : Value) (outcome : OutcomeProjection) :
    planM (m := m) source sameWork (fun value => pure (sameOutcome value)) work outcome =
      pure (planM (m := Id) source sameWork (fun value => pure (sameOutcome value)) work outcome) := by
  cases sameWork with
  | false => rfl
  | true =>
    cases outcome with
    | owner => rfl
    | fragment value => cases equal : sameOutcome value <;> simp [planM, equal] <;> rfl

theorem ProjectedOwner.planM_map [Monad m] [LawfulMonad m] (interpret : α → β)
    (source : α) (sameWork : Bool) (sameOutcome : Value → m Bool)
    (work : Value) (outcome : OutcomeProjection) :
    planM (interpret source) sameWork sameOutcome work outcome =
      mapOwner interpret <$> planM source sameWork sameOutcome work outcome := by
  cases sameWork <;> cases outcome <;> simp [planM, mapOwner]
  congr 1
  funext equal
  cases equal <;> simp [mapOwner]

def projectWithM [Monad m] (matched : Match α) (ownerWork : α → Value)
    (sameOutcome : α → Value → m Bool) : m (ProjectedOwner α) :=
  ProjectedOwner.planM matched.edge (matched.projectionWork == ownerWork matched.edge)
    (sameOutcome matched.edge) matched.projectionWork matched.outcomeProjection

theorem projectWithM_mapOwner [Monad m] [LawfulMonad m] (interpret : α → β)
    (matched : Match α) (ownerWork : β → Value) (sameOutcome : β → Value → m Bool) :
    (matched.mapOwner interpret).projectWithM ownerWork sameOutcome =
      ProjectedOwner.mapOwner interpret <$>
        matched.projectWithM (ownerWork ∘ interpret) (fun owner => sameOutcome (interpret owner)) := by
  exact ProjectedOwner.planM_map interpret matched.edge _ _ _ _

/-- The resident path executes the same projection plan as stored references.
The full edge is interpreted only at this representation boundary. -/
def projectedEdge (matched : Match) : OutcomeEdge :=
  (matched.projectWithM (m := Id) (·.work) (fun edge value => pure (value == edge.outcome))).resolve id

theorem projectedEdge_reference (matched : Match) : matched.projectedEdge =
  if matched.projectionWork == matched.edge.work &&
      matched.projectionOutcome == matched.edge.outcome then matched.edge else
    .make matched.projectionWork matched.projectionOutcome [matched.edge.relation]
      (by simp) (by simp [maxOutcomeObservations]) := by
  unfold projectedEdge projectWithM projectionOutcome
  cases shape : matched.outcomeProjection with
  | owner =>
    cases sameWork : matched.projectionWork == matched.edge.work <;>
      simp [ProjectedOwner.planM, ProjectedOwner.resolve, OutcomeEdge.project_eq_make,
        OutcomeProjection.resolve, pure]
  | fragment value =>
    cases sameWork : matched.projectionWork == matched.edge.work <;>
      cases sameOutcome : value == matched.edge.outcome <;>
      simp_all [ProjectedOwner.planM, ProjectedOwner.resolve, OutcomeEdge.project_eq_make,
        OutcomeProjection.resolve, pure, bind]

/-- Cost is of the denoted relation, including its Exact original owner.
A short stored handle must never make a large result artificially cheap. -/
def ProjectedOwner.structuralSize (ownerSize outcomeSize : α → Nat) : ProjectedOwner α → Nat
  | .original source => ownerSize source
  | .derived work outcome source =>
    4 + work.structuralSize +
      (match outcome with | .owner => outcomeSize source | .fragment value => value.structuralSize) +
      ownerSize source

def ProjectedOwner.workWith (ownerWork : α → Value) : ProjectedOwner α → Value
  | .original source => ownerWork source
  | .derived work _ _ => work

/-- Read size receipts only when this projected owner enters extraction. A
grounded local fragment never asks for the saved whole-Outcome measurement. -/
def ProjectedOwner.structuralSizeM [Monad m] (ownerSize outcomeSize : α → m Nat) :
    ProjectedOwner α → m Nat
  | .original source => ownerSize source
  | .derived work outcome source => do
    let resultSize ← match outcome with
      | .owner => outcomeSize source
      | .fragment value => pure value.structuralSize
    let sourceSize ← ownerSize source
    pure (4 + work.structuralSize + resultSize + sourceSize)

theorem ProjectedOwner.structuralSizeM_pure [Monad m] [LawfulMonad m]
    (ownerSize outcomeSize : α → Nat) (owner : ProjectedOwner α) :
    owner.structuralSizeM (m := m) (fun source => pure (ownerSize source))
      (fun source => pure (outcomeSize source)) = pure (owner.structuralSize ownerSize outcomeSize) := by
  cases owner with
  | original => rfl
  | derived work outcome source =>
    cases outcome <;> simp [structuralSizeM, structuralSize]

theorem ProjectedOwner.workWith_exact (interpret : α → OutcomeEdge)
    (ownerWork : α → Value) (exact : ∀ owner, ownerWork owner = (interpret owner).work)
    (owner : ProjectedOwner α) : owner.workWith ownerWork = (owner.resolve interpret).work := by
  cases owner <;> simp [workWith, resolve, OutcomeEdge.project, exact]

theorem ProjectedOwner.structuralSize_exact (interpret : α → OutcomeEdge)
    (ownerSize outcomeSize : α → Nat)
    (owners : ∀ source, ownerSize source = (interpret source).relation.structuralSize)
    (outcomes : ∀ source, outcomeSize source = (interpret source).outcome.structuralSize)
    (projection : ProjectedOwner α) :
    projection.structuralSize ownerSize outcomeSize = (projection.resolve interpret).relation.structuralSize := by
  cases projection with
  | original source => exact owners source
  | derived work outcome source =>
    cases outcome <;>
      simp [structuralSize, resolve, OutcomeEdge.project_eq_make, OutcomeProjection.resolve,
        OutcomeEdge.make, Value.applyList,
        Refs.ofList, Value.structuralSize, Value.refsStructuralSize, Ref.exact, owners, outcomes,
        Nat.add_assoc, Nat.add_comm, Nat.add_left_comm] <;> omega

@[simp]
theorem projectedEdge_outcome (matched : Match) :
    matched.projectedEdge.outcome = matched.projectionOutcome := by
  rw [projectedEdge_reference]
  split
  · rename_i accepted
    simp only [Bool.and_eq_true, beq_iff_eq] at accepted
    exact accepted.2.symm
  · rfl

/-- A fragment projection either is its durable owner or cites that owner exactly. -/
theorem projectedEdge_has_owner_provenance (matched : Match) :
    matched.projectedEdge = matched.edge ∨
      matched.edge.relation ∈ matched.projectedEdge.observations := by
  rw [projectedEdge_reference]
  split
  · exact Or.inl rfl
  · exact Or.inr (by simp [OutcomeEdge.make])

def demandCoverage (matched : Match α) : Option Coverage :=
  some matched.work.demandInPrior

/--
Work identity nominates automatic handoff. Outcome text never creates Union;
it only proves that an already-Unioned Work fragment has an observed owner.
-/
def automaticWith (work : WorkAlignment) (context : Option ContextAlignment)
    (retrieved : Bool) : Bool :=
  let grounded := context.any (·.hasWeightedEvidence)
  let transported := context.any fun value => !value.alreadyVisible && value.hasWeightedEvidence
  let fragment := context.any fun value => value.hasWeightedEvidence && value.outcomeFragment.isSome
  let judgment := fragmentJudgment work.priorInDemand work.demandInPrior
    work.fragmentIdentity work.subwork work.pastWholeWork fragment
  if retrieved then true else
  /-
  Completion and delivery are separate. A complete subwork may control one
  replan; one positive-weight result match may still connect fallible advice.
  Neither case lets zero-weight transport syntax enter Demand.
  -/
  if work.subwork then
    work.fragmentIdentity &&
      (judgment.delivery = .completed || transported ||
        (grounded && (work.priorInDemand.complete || work.demandInPrior.complete ||
          work.priorInDemand.distinctiveAnchors != 0 || work.demandInPrior.distinctiveAnchors != 0)))
  else
    /-
    A parent Turn is never completed by this lane. Intent verbs normally do
    not reappear in an observed result, so requiring complete result coverage
    would discard the shared synthesis that links two different inquiries.
    One corpus-distinctive Work anchor in the result is sufficient for advisory
    projection; it cannot create Union or erase Work.
    -/
    work.wholeWorkIdentity ||
      (work.fragmentIdentity && grounded &&
        (work.priorInDemand.distinctiveAnchors > 1 || work.demandInPrior.distinctiveAnchors > 1))

/-- The delivery gate depends on aligned Work and selected evidence, never
on the owner's complete Outcome body or provenance representation. -/
def automatic (matched : Match α) : Bool :=
  automaticWith matched.work matched.context matched.retrieved

/-- Refinement to the pre-indexed delivery rule; this is definitional and
keeps its existing completion/advisory distinction unchanged. -/
theorem automatic_reference (matched : Match α) :
    matched.automatic =
      if matched.retrieved then true else
      if matched.work.subwork then
        matched.work.fragmentIdentity &&
          (matched.workJudgment.delivery = .completed || matched.transportGroundedContext ||
            (matched.groundedContext &&
              (matched.work.priorInDemand.complete || matched.work.demandInPrior.complete ||
                matched.work.priorInDemand.distinctiveAnchors != 0 ||
                matched.work.demandInPrior.distinctiveAnchors != 0)))
      else matched.work.wholeWorkIdentity ||
        (matched.work.fragmentIdentity && matched.groundedContext &&
          (matched.work.priorInDemand.distinctiveAnchors > 1 ||
            matched.work.demandInPrior.distinctiveAnchors > 1)) := rfl

/-- Grounded parent synthesis is deliverable advice without becoming Work completion. -/
theorem grounded_parent_context_is_automatic (matched : Match α)
    (parent : matched.work.subwork = false)
    (identity : matched.work.fragmentIdentity = true)
    (grounded : matched.groundedContext = true)
    (anchors : matched.work.priorInDemand.distinctiveAnchors > 1 ∨
      matched.work.demandInPrior.distinctiveAnchors > 1) :
    matched.automatic = true := by
  simp [automatic_reference, parent, identity, grounded, anchors]

/-- Partial child identity alone may saturate, but cannot transport an ungrounded result. -/
theorem advisory_subwork_automatic_requires_grounded_context (matched : Match α)
    (intrinsic : matched.retrieved = false)
    (subwork : matched.work.subwork = true)
    (advisory : matched.workJudgment.delivery ≠ .completed)
    (automatic : matched.automatic = true) :
  matched.groundedContext = true := by
  simp [Match.automatic_reference, intrinsic, subwork, advisory] at automatic
  rcases automatic.2 with transported | grounded
  · exact transportGroundedContext_is_grounded transported
  · exact grounded.1

/-- Completion, advisory delivery and demanded Work are independent of an
owner's representation. The source/admission boundary is still the caller's
responsibility; changing a handle does not itself authorize another owner. -/
theorem mapOwner_decisions (replace : α → β) (matched : Match α) :
    (matched.mapOwner replace).judgment = matched.judgment ∧
    (matched.mapOwner replace).applicability = matched.applicability ∧
    (matched.mapOwner replace).automatic = matched.automatic ∧
    (matched.mapOwner replace).projectionWork = matched.projectionWork :=
  ⟨rfl, rfl, rfl, rfl⟩

end Match

def materializeFragment (source : LogicalText.T) (spans : List ByteSpan) :
    Option (Value × ByteSpan) := do
  let sourceSpans ← LogicalText.sourceSpans? source spans
  let fragments ← sourceSpans.mapM (LogicalText.sourceSlice? source)
  let sourceSpan ← LogicalText.envelope? sourceSpans
  /-
  This Atom is semantic identity, not a display excerpt.  Joining selected
  source pieces with whitespace preserves their units without inventing an
  ellipsis token that would make the derived fragment impossible to cover.
  -/
  let fragment := " ".intercalate fragments
  if fragment.trimAscii.isEmpty then none else pure (.text fragment, sourceSpan)

/-- A completed part is retained only when an actual matched span intersects it. -/
def sourcePartStep (sourceSpans : List ByteSpan) (separator : String)
    (state : Nat × List String) (line : String) : Nat × List String :=
  let (offset, selected) := state
  let stop := offset + line.toUTF8.size
  let intersects := sourceSpans.any fun span =>
    span.start < stop && offset < span.stop
  (stop + separator.toUTF8.size,
    if intersects then selected ++ [line] else selected)

/-- Exact source parts, without retaining the list of all unrelated lines. -/
def intersectingSourceParts (sourceSpans : List ByteSpan) (separator source : String) :
    List String :=
  (SplitFold.fold source separator (sourcePartStep sourceSpans separator) (0, [])).2

theorem intersectingSourceParts_exact (sourceSpans : List ByteSpan) (separator source : String) :
    intersectingSourceParts sourceSpans separator source =
      ((source.splitOn separator).foldl (sourcePartStep sourceSpans separator) (0, [])).2 := by
  rw [intersectingSourceParts, SplitFold.fold_exact]

/--
Project only native result records.  A turn Outcome is already one coherent
natural-language synthesis and crosses the graph boundary whole, once.  A
native result can be arbitrarily large, so only its exact intersecting lines
cross while the durable owner remains whole in `.egg`.
-/
def materializeSourceContext (source : String) (sourceSpans : List ByteSpan) : Option Value := do
  /-
  Canonical native JSON retains string newlines as `\n`. Project those logical
  lines without flattening the authoritative object, its keys, or its types.
  -/
  let separator := if source.contains "\\n" then "\\n" else "\n"
  let selected := intersectingSourceParts sourceSpans separator source
  let fragment := "\n".intercalate selected
  if fragment.trimAscii.isEmpty then none else pure (.text fragment)

def materializeContext (source : LogicalText.T) (spans : List ByteSpan)
    (native : Bool) : Option Value := do
  if !native then none
  materializeSourceContext source.original (← LogicalText.sourceSpans? source spans)

/-- Grounding depends only on selected occurrences; the source projector may
read a String or the identical complete source lines from immutable chunks. -/
def contextAlignment (hits : List ContextIndex.Hit) (fragment : Option Value) : Option ContextAlignment := do
  if hits.isEmpty then none
  pure {
    hasWeightedEvidence := hits.foldl (fun sum hit => sum + hit.weight) 0 != 0
    outcomeFragment := fragment
    alreadyVisible := false }

def contextFromHits (hits : List ContextIndex.Hit) (target : String)
    (native : Bool) : Option ContextAlignment :=
  if hits.isEmpty then none else contextAlignment hits (if native then
    materializeSourceContext target (LogicalText.coalesce (hits.map (·.target.source))) else none)

theorem contextAlignment_projector_exact (hits : List ContextIndex.Hit) (target : String)
    (native : Bool) (fragment : Option Value)
    (exact : fragment = (if native then
      materializeSourceContext target (LogicalText.coalesce (hits.map (·.target.source))) else none)) :
    contextAlignment hits fragment = contextFromHits hits target native := by
  rw [exact]
  by_cases empty : hits.isEmpty = true
  · simp [contextFromHits, contextAlignment, empty]
  · simp [contextFromHits, empty]

/-- Scan only the required per-word occurrence windows. The normalized target
document, its unit table and its one-to-three-unit anchor table are not built.
Occurrence selection and source offsets are proved in ContextIndex/UnitStream. -/
def contextFromText (normalize : Normalizer) (query : Pattern) (weights : List Nat)
    (target : String) (native : Bool) : Option ContextAlignment := do
  if query.logical.units.isEmpty || weights.length != query.logical.units.length then none
  contextFromHits (ContextIndex.selectFromText normalize query.logical.units weights target)
    target native

/-- The production path has the same grounding and source projection as
unbounded per-word occurrence selection over the complete normalized target.
The reference expression is a specification, not an execution fallback. -/
theorem contextFromText_exact (normalize : Normalizer) (query : Pattern)
    (weights : List Nat) (target : String) (native : Bool) :
    contextFromText normalize query weights target native =
      (if query.logical.units.isEmpty || weights.length != query.logical.units.length then none
       else contextFromHits
         (ContextIndex.select
           (fun key => (LogicalText.build normalize target).units.reverse.filter
             (fun unit => unit.text == key)) query.logical.units weights {}) target native) := by
  simp only [contextFromText, ContextIndex.matches_exact]
  split <;> rfl

/-- The only searchable Work owners are existing positive Outcome relations. -/
def outcomeCandidates (graph : WorkGraph) : List OutcomeEdge := graph.outcomes

@[simp]
theorem outcomeCandidates_eq (graph : WorkGraph) :
    outcomeCandidates graph = graph.outcomes := rfl

abbrev UnitAccumulator := Std.HashMap String PUnit × List String

def insertUnit (state : UnitAccumulator) (unit : String) : UnitAccumulator :=
  if state.1.contains unit then state else (state.1.insert unit (), unit :: state.2)

def insertPiece (state : UnitAccumulator) (piece : LogicalText.Piece) : UnitAccumulator :=
  match LogicalText.unitText piece with
  | none => state
  | some unit => insertUnit state unit

theorem insertPieces_exact (pieces : List LogicalText.Piece) (initial : UnitAccumulator) :
    pieces.foldl insertPiece initial =
      (pieces.filterMap LogicalText.unitText).foldl insertUnit initial := by
  induction pieces generalizing initial with
  | nil => rfl
  | cons piece rest ih =>
      cases h : LogicalText.unitText piece <;> simp [insertPiece, h, ih]

theorem foldUnitTexts_exact (normalize : Normalizer) (texts : List String)
    (initial : UnitAccumulator) :
    texts.foldl (fun state text => normalize.fold text insertPiece state) initial =
      (texts.flatMap (fun text => (LogicalText.build normalize text).units.map (·.text))).foldl
        insertUnit initial := by
  induction texts generalizing initial with
  | nil => rfl
  | cons text rest ih =>
      simp only [List.foldl_cons, List.flatMap_cons, List.foldl_append]
      simpa only [
        normalize.fold_exact, insertPieces_exact, LogicalText.build_unitTexts]
        using ih (normalize.fold text insertPiece initial)

/-- Count a word once per document as before, without constructing Outcome
unit/offset/anchor tables merely to obtain document frequencies. -/
def termKeys (normalize : Normalizer) (texts : List String) : List String :=
  (texts.foldl (fun state text => normalize.fold text insertPiece state) ({}, [])).2.reverse

theorem termKeys_exact (normalize : Normalizer) (texts : List String) :
    termKeys normalize texts = hashDistinct
      (texts.flatMap (fun text => (LogicalText.build normalize text).units.map (·.text))) := by
  rw [termKeys, foldUnitTexts_exact]
  rfl

structure Candidate where
  edge : OutcomeEdge
  work : Pattern
  /-- Rebuildable structural views of the same persistent Work owner. -/
  workPatterns : List WorkPattern
  outcomeMemo : Thunk (Option Pattern)
  termKeys : List String
  termKeys_exact : termKeys = hashDistinct
    ((work :: outcomeMemo.get.toList).flatMap (fun pattern => pattern.logical.units.map (·.text)))
  /-- Exact occurrence distinguishes native operations from ordinary All children. -/
  native : Bool

def Candidate.outcome (candidate : Candidate) : Option Pattern := candidate.outcomeMemo.get

/-- Work matching has no access to the Outcome or observation bodies. The
same input is used by in-memory candidates and indexed native owners. -/
structure WorkSubject where
  value : Value
  pattern : Pattern
  patterns : List WorkPattern
  native : Bool

def WorkSubject.compile (normalize : Normalizer) (text : String) (native : Bool) : WorkSubject :=
  ⟨.text text, Matcher.compile normalize text, compileWorkPatterns normalize text native, native⟩

def Candidate.subject (candidate : Candidate) : WorkSubject :=
  ⟨candidate.edge.work, candidate.work, candidate.workPatterns, candidate.native⟩

/--
Native and turn occurrences already have opposite semantic orientation. A
native occurrence cites `[observed outcome, invoked Work]`; a turn occurrence
cites `[requested Work, final outcome]`. Relation position therefore recovers
the boundary without an Atom kind or a second persistent operator.
-/
def nativeOccurrenceFor (edge : OutcomeEdge) : Value → Bool
  | .apply .occurrence arguments =>
      match Relation.splitOccurrence arguments.toList with
      | some ([observed, work], _) => observed == edge.outcome && work == edge.work
      | _ => false
  | _ => false

def nativeOutcome (edge : OutcomeEdge) : Bool :=
  edge.observations.any (nativeOccurrenceFor edge)

theorem OutcomeEdge.native_has_oriented_occurrence {edge : OutcomeEdge}
    (native : nativeOutcome edge = true) :
    ∃ occurrence ∈ edge.observations, nativeOccurrenceFor edge occurrence = true := by
  exact List.any_eq_true.mp native

/-- One legal Work-to-Work comparison; clauses never cross this boundary. -/
structure PatternPair where
  past : Pattern
  current : Pattern
  pastValue : Value
  currentValue : Value
  pastWhole : Bool
  retrieved : Bool := false

def WorkSubject.intrinsicPairs (subject : WorkSubject) (same : Value → Value → Bool)
    (current : Value) (currentPattern : Pattern)
    (currentPatterns : List WorkPattern) : List PatternPair :=
  if same current subject.value then [{
    past := subject.pattern
    current := currentPattern
    pastValue := subject.value
    currentValue := current
    pastWhole := true
  }] else
    comparisonPatterns subject.patterns |>.flatMap fun past =>
      comparisonPatterns currentPatterns |>.map fun present => {
        past := past.pattern
        current := present.pattern
        pastValue := past.value
        currentValue := present.value
        pastWhole := past.whole
      }

def WorkSubject.retrievalPair (subject : WorkSubject) (current : Value)
    (currentPattern : Pattern) : PatternPair := {
  past := subject.pattern
  current := currentPattern
  pastValue := subject.value
  currentValue := current
  pastWhole := true
  retrieved := true
}

/--
One immutable compilation of every Outcome owner. Candidate indexes are
rebuildable acceleration only; the authoritative candidate universe remains
exactly `graph.outcomes`.
-/
def countCandidateTerms (frequencies : Std.HashMap String Nat) (candidate : Candidate) :
    Std.HashMap String Nat :=
  candidate.termKeys.foldl (fun frequencies unit =>
    frequencies.insert unit (frequencies.getD unit 0 + 1)) frequencies

def candidateFrequencies (candidates : List Candidate) : Std.HashMap String Nat :=
  candidates.foldl countCandidateTerms {}

structure Corpus where
  candidates : List Candidate
  frequencies : Std.HashMap String Nat
  /-- Counts belong to this exact candidate generation, not a stale ranking. -/
  frequencies_eq : frequencies = candidateFrequencies candidates
  population : Nat
  population_eq : population = candidates.length
  owners : Std.HashSet Value
  owners_eq : ∀ value, owners.contains value =
    (candidates.map (·.edge.relation)).contains value
  subworks : List Value
  parents : List AllEdge := []

namespace Corpus

/-- Compile only Work and its structural clauses. No Outcome lexer or
document-wide term set is built for persistent-index Work matching. -/
def compileSubject (normalize : Normalizer) (edge : OutcomeEdge) : Option WorkSubject := do
  let text ← atomText? edge.work
  let native := nativeOutcome edge
  pure ⟨edge.work, compile normalize text, compileWorkPatterns normalize text native, native⟩

def compileCandidate (normalize : Normalizer) (edge : OutcomeEdge) : Option Candidate := do
    let text ← atomText? edge.work
    let work := compile normalize text
    let native := nativeOutcome edge
    let workPatterns := compileWorkPatterns normalize text native
    /-
    Outcome text is a positive-relation surface lane, not equality authority.
    -/
    let outcomeText := atomText? edge.outcome
    let outcomeMemo := Thunk.mk (fun _ => outcomeText.map fun text =>
      makePattern (LogicalText.build normalize text))
    let keys := termKeys normalize (text :: outcomeText.toList)
    pure {
      edge, work, workPatterns, outcomeMemo, native, termKeys := keys
      termKeys_exact := by
        simp only [keys, termKeys_exact, work, outcomeMemo, compile, makePattern]
        cases outcomeText <;> rfl }

theorem compileSubject_exact (normalize : Normalizer) (edge : OutcomeEdge) :
    (compileCandidate normalize edge).map Candidate.subject = compileSubject normalize edge := by
  unfold compileCandidate compileSubject
  cases atomText? edge.work <;> simp [Candidate.subject]

def fromCandidates (candidates : List Candidate) (subworks : List Value)
    (parents : List AllEdge := []) : Corpus :=
  let subworks := subworks.eraseDups
  { candidates, frequencies := candidateFrequencies candidates, frequencies_eq := rfl,
    population := candidates.length, population_eq := rfl,
    owners := .ofList (candidates.map (·.edge.relation)),
    owners_eq := fun _ => Std.HashSet.contains_ofList, subworks, parents }

/-- Deferring detailed Outcome indexes does not change document frequency,
candidate population, novelty weights, or matching thresholds. -/
theorem frequencies_exact (candidates : List Candidate) (subworks : List Value)
    (parents : List AllEdge) :
    (fromCandidates candidates subworks parents).frequencies =
      candidates.foldl (fun frequencies candidate =>
        (hashDistinct ((candidate.work :: candidate.outcome.toList).flatMap
          (fun pattern => pattern.logical.units.map (·.text)))).foldl
          (fun frequencies unit => frequencies.insert unit (frequencies.getD unit 0 + 1))
          frequencies) ({} : Std.HashMap String Nat) := by
  simp only [fromCandidates, candidateFrequencies]
  unfold countCandidateTerms
  simp only [Candidate.termKeys_exact, Candidate.outcome]

def build (normalize : Normalizer) (graph : WorkGraph) : Corpus :=
  fromCandidates ((outcomeCandidates graph).filterMap
    (compileCandidate normalize)) graph.subworks graph.all

/-- Update only the new documents' terms. The dependent invariants certify
that query-time weights observe the same statistics as a complete rebuild.
The population is stored once, so each weight lookup does not walk all owners. -/
def appendCandidates (corpus : Corpus) (added : List Candidate)
    (subworks : List Value) (parents : List AllEdge) : Corpus where
  candidates := corpus.candidates ++ added
  frequencies := added.foldl countCandidateTerms corpus.frequencies
  frequencies_eq := by
    rw [corpus.frequencies_eq]
    simp [candidateFrequencies, List.foldl_append]
  population := corpus.population + added.length
  population_eq := by simp [corpus.population_eq]
  owners := corpus.owners.insertMany (added.map (·.edge.relation))
  owners_eq := by
    intro value
    simp [corpus.owners_eq]
  subworks := (corpus.subworks ++ subworks).eraseDups
  parents := corpus.parents ++ parents

theorem append_frequencies_exact (corpus : Corpus) (added : List Candidate)
    (subworks : List Value) (parents : List AllEdge) :
    (appendCandidates corpus added subworks parents).frequencies =
      (fromCandidates (corpus.candidates ++ added) (corpus.subworks ++ subworks)
        (corpus.parents ++ parents)).frequencies :=
  (appendCandidates corpus added subworks parents).frequencies_eq

/-- Staged Outcomes extend the immutable corpus with only unseen owners.
Neither their body normalization nor global frequency aggregation is repeated
for the existing candidate prefix. -/
def extend (normalize : Normalizer) (corpus : Corpus)
    (graph : WorkGraph) : Corpus :=
  let unseen := graph.outcomes.filter fun edge => !corpus.owners.contains edge.relation
  appendCandidates corpus (unseen.filterMap (compileCandidate normalize)) graph.subworks graph.all

theorem unseen_exact (corpus : Corpus) (edge : OutcomeEdge) :
    (!corpus.owners.contains edge.relation) =
      (corpus.candidates.all fun candidate => candidate.edge.relation != edge.relation) := by
  rw [corpus.owners_eq]
  apply Bool.eq_iff_iff.mpr
  simp [List.all_eq_true]

/--
Numeric ranges and one- or two-letter transport words carry no independent
Work identity. They still participate in exact surface coverage, but `rg`,
`nl`, and similar scaffolding cannot by themselves nominate a Work fragment.
One non-ASCII scalar remains meaningful because many languages encode a whole
word in one scalar.
-/
def identifyingUnit (unit : String) : Bool :=
  match unit.toList with
  | [] => false
  | first :: rest => first.val ≥ 128 ||
      ((first.isAlpha || first = '_') && rest.length ≥ 2)

/-- Exact, rebuildable document novelty; never persistent semantic authority. -/
def unitWeight (corpus : Corpus) (unit : String) : Nat :=
  if !identifyingUnit unit then 0 else
  corpus.population + 1 - Nat.min corpus.population (corpus.frequencies.getD unit 0)

theorem unitWeight_exact (corpus : Corpus) (unit : String) :
    unitWeight corpus unit = (if !identifyingUnit unit then 0 else
      corpus.candidates.length + 1 -
        Nat.min corpus.candidates.length (corpus.frequencies.getD unit 0)) := by
  simp only [unitWeight, corpus.population_eq]

theorem append_weights_exact (corpus : Corpus) (added : List Candidate)
    (subworks : List Value) (parents : List AllEdge) (unit : String) :
    (appendCandidates corpus added subworks parents).unitWeight unit =
      (fromCandidates (corpus.candidates ++ added) (corpus.subworks ++ subworks)
        (corpus.parents ++ parents)).unitWeight unit := by
  simp only [unitWeight, append_frequencies_exact]
  rw [show (appendCandidates corpus added subworks parents).population =
      (fromCandidates (corpus.candidates ++ added) (corpus.subworks ++ subworks)
        (corpus.parents ++ parents)).population by
    simp [appendCandidates, fromCandidates, corpus.population_eq]]

/--
Native operation framing is positional. The tool constructor, operation verb,
and option names cannot become identity merely because their spelling is rare
in one corpus. The same words remain ordinary natural language elsewhere.
-/
def informationWeightsWith (weightOf : String → Nat) (pattern : Pattern)
    (native : Bool := false) : List Nat :=
  let originalBytes := pattern.logical.original.toUTF8
  let rec visit : List LogicalText.Unit → Nat → List Nat
    | [], _ => []
    | unit :: rest, ordinal =>
        let precededByDash := if unit.source.start = 0 then false else
          originalBytes.get! (unit.source.start - 1) == 45
        let weight := if native && (ordinal < 2 || precededByDash) then 0
          else weightOf unit.text
        weight :: visit rest (ordinal + 1)
  visit pattern.logical.units 0

def informationWeights (corpus : Corpus) (pattern : Pattern)
    (native : Bool := false) : List Nat :=
  informationWeightsWith corpus.unitWeight pattern native

/-- A requested pattern needs only its own term frequencies. Agreement on
all other corpus words is unnecessary; positional native masks stay intact. -/
theorem informationWeights_visit_congr (left right : String → Nat) (native : Bool)
    (bytes : ByteArray) (units : List LogicalText.Unit) (ordinal : Nat)
    (same : ∀ unit ∈ units, left unit.text = right unit.text) :
    informationWeightsWith.visit left native bytes units ordinal =
      informationWeightsWith.visit right native bytes units ordinal := by
  induction units generalizing ordinal with
  | nil => rfl
  | cons unit rest ih =>
    simp only [informationWeightsWith.visit, same unit (by simp),
      ih (ordinal + 1) (fun unit member => same unit (by simp [member]))]

theorem informationWeights_congr (left right : String → Nat) (pattern : Pattern)
    (native : Bool) (same : ∀ unit ∈ pattern.logical.units, left unit.text = right unit.text) :
    informationWeightsWith left pattern native = informationWeightsWith right pattern native :=
  informationWeights_visit_congr left right native _ _ 0 same

theorem informationWeights_visit_nonNative (corpus : Corpus) (bytes : ByteArray)
    (units : List LogicalText.Unit) (ordinal : Nat) :
    informationWeightsWith.visit corpus.unitWeight false bytes units ordinal =
      units.map (fun unit => corpus.unitWeight unit.text) := by
  induction units generalizing ordinal with
  | nil => rfl
  | cons unit units ih => simp [informationWeightsWith.visit, ih]

theorem informationWeights_nonNative (corpus : Corpus) (pattern : Pattern) :
    corpus.informationWeights pattern =
      pattern.logical.units.map (fun unit => corpus.unitWeight unit.text) :=
  informationWeights_visit_nonNative _ _ _ _

end Corpus

theorem reverseContext_corpus_exact (normalize : Normalizer) (corpus : Corpus)
    (outcome : String) (evidence : Pattern) :
    reverseContext normalize (fun unit => corpus.unitWeight unit.text) outcome evidence =
      (surfaceContextCover (compile normalize outcome) evidence
        (corpus.informationWeights (compile normalize outcome)) (corpus.candidates.length + 1)).map
          (fun coverage => ContextAlignment.ofCoverage coverage none true) := by
  rw [Corpus.informationWeights_nonNative]
  exact reverseContext_exact _ _ _ _ _

/--
Exact symmetric intersection.  Scanning the smaller immutable key set changes
only cost: a surface is shared iff either set contains a key from the other.
-/
def sharesSurface (left right : Pattern) : Bool :=
  if left.surfaces.size ≤ right.surfaces.size then
    left.surfaces.any right.surfaces.contains
  else
    right.surfaces.any left.surfaces.contains

def externallyNominated (relations : List Value) (candidate : Candidate) : Bool :=
  relations.contains candidate.edge.relation

structure SemanticNominations where
  related : List Value := []

def SemanticNominations.contains (nominations : SemanticNominations)
    (candidate : Candidate) : Bool :=
  externallyNominated nominations.related candidate

def nominated (query : Pattern)
    (semantic : SemanticNominations) (candidate : Candidate) : Bool :=
  sharesSurface query candidate.work ||
    semantic.contains candidate

/-- Source checks are independent of relevance and corpus-wide frequencies.
The same boundary is carried through every saturation demand. -/
structure SourcePolicy (owner : Type := OutcomeEdge) where
  accepts : owner → Bool := fun _ => true
  certifies : owner → Bool := fun _ => true
  acceptsAll : AllEdge → Bool := fun _ => true

def SourcePolicy.apply (policy : SourcePolicy α) (hits : List (Match α)) : List (Match α) :=
  hits.filterMap fun hit =>
    if policy.accepts hit.edge && (policy.certifies hit.edge || hit.automatic) then
      some { hit with retrieved := hit.retrieved || !policy.certifies hit.edge }
    else none

theorem SourcePolicy.applied_accepts (policy : SourcePolicy α) (hits : List (Match α))
    (hit : Match α) (member : hit ∈ policy.apply hits) :
    policy.accepts hit.edge = true := by
  obtain ⟨old, _, accepted⟩ := List.mem_filterMap.mp member
  split at accepted
  · rename_i allowed
    cases Option.some.inj accepted
    simp only [Bool.and_eq_true] at allowed
    exact allowed.1
  · contradiction

theorem SourcePolicy.uncertified_is_retrieved (policy : SourcePolicy α) (hits : List (Match α))
    (hit : Match α) (member : hit ∈ policy.apply hits)
    (uncertified : policy.certifies hit.edge = false) : hit.retrieved = true := by
  obtain ⟨old, _, accepted⟩ := List.mem_filterMap.mp member
  split at accepted
  · cases Option.some.inj accepted
    simp_all
  · contradiction

def SourcePolicy.Valid (policy : SourcePolicy α) (hits : List (Match α)) : Prop :=
  ∀ hit ∈ hits, policy.accepts hit.edge = true ∧
    (policy.certifies hit.edge = false → hit.retrieved = true)

structure SourcePolicy.Checked (policy : SourcePolicy α) where
  hits : List (Match α)
  valid : policy.Valid hits

def SourcePolicy.check (policy : SourcePolicy α) (hits : List (Match α)) : policy.Checked where
  hits := policy.apply hits
  valid := fun _hit member => ⟨policy.applied_accepts _ _ member,
    policy.uncertified_is_retrieved _ _ member⟩

/-- Both initial reference matching and later saturation apply this same
source gate and retrieval-only transformation. -/
def SourcePolicy.checkPass (policy : SourcePolicy α) (localUnion : Bool)
    (hits : List (Match α)) : policy.Checked :=
  let admitted := policy.apply hits
  policy.check (if localUnion then admitted else
    admitted.map (fun matched => {matched with retrieved := true}))

/-- The resident matcher already applies the source gate. Reapplying it
does not change any valid match, including its advisory/retrieved status. -/
theorem SourcePolicy.apply_valid (policy : SourcePolicy α) (hits : List (Match α))
    (valid : policy.Valid hits) : policy.apply hits = hits := by
  induction hits with
  | nil => rfl
  | cons hit tail ih =>
    obtain ⟨accepted, uncertified⟩ := valid hit (by simp)
    have allowed : (policy.accepts hit.edge && (policy.certifies hit.edge || hit.automatic)) = true := by
      cases certified : policy.certifies hit.edge with
      | false => simp [accepted, Match.automatic, Match.automaticWith, uncertified certified]
      | true => simp [accepted]
    have unchanged : {hit with retrieved := hit.retrieved || !policy.certifies hit.edge} = hit := by
      cases certified : policy.certifies hit.edge with
      | true => simp only [Bool.not_true, Bool.or_false]
      | false =>
        have retrieved := uncertified certified
        simp only [Bool.not_false, Bool.or_true]
        rw [← retrieved]
    have rest := ih (fun matched member => valid matched (by simp [member]))
    simp only [SourcePolicy.apply] at rest ⊢
    simp only [List.filterMap_cons, allowed, ↓reduceIte, unchanged, rest]

theorem SourcePolicy.checkPass_valid (policy : SourcePolicy α) (localUnion : Bool)
    (hits : List (Match α)) (valid : policy.Valid hits) :
    policy.checkPass localUnion hits =
      policy.check (if localUnion then hits else hits.map (fun hit => {hit with retrieved := true})) := by
  rw [checkPass, apply_valid policy hits valid]

/-- Retrieval-only mode cannot resurrect a match rejected by the source
gate. External retrieval nominations were already marked before this gate. -/
theorem SourcePolicy.checkPass_rejected (policy : SourcePolicy α) (localUnion : Bool)
    (hits : List (Match α)) (rejected : policy.apply hits = []) :
    (policy.checkPass localUnion hits).hits = [] := by
  unfold checkPass
  rw [rejected]
  cases localUnion <;> rfl

/-- Interpret an owner without changing the source gate, order, multiplicity,
or advisory status. The interpreter must supply the policy for that owner;
merely replacing its representation supplies no new authority. -/
def SourcePolicy.pullback (policy : SourcePolicy β) (interpret : α → β) : SourcePolicy α where
  accepts := fun owner => policy.accepts (interpret owner)
  certifies := fun owner => policy.certifies (interpret owner)
  acceptsAll := policy.acceptsAll

/-- Runtime source/freshness decisions are reusable only with evidence that
they belong to this exact policy and owner. The witnesses are erased. -/
structure SourcePolicy.Decision (policy : SourcePolicy α) (owner : α) where
  accepts : Bool
  certifies : Bool
  accepts_eq : accepts = policy.accepts owner
  certifies_eq : certifies = policy.certifies owner

/-- A finite source-qualified owner table can supply scalar decisions without
re-reading the owner's Exact provenance on every saturation pass. -/
def SourcePolicy.cached (policy : SourcePolicy β) (interpret : α → β)
    (decisions : (owner : α) → policy.Decision (interpret owner)) :
    {gate : SourcePolicy α // gate = policy.pullback interpret} :=
  ⟨{accepts := fun owner => (decisions owner).accepts,
    certifies := fun owner => (decisions owner).certifies,
    acceptsAll := policy.acceptsAll}, by
    unfold pullback
    congr 1
    · funext owner; exact (decisions owner).accepts_eq
    · funext owner; exact (decisions owner).certifies_eq⟩

theorem SourcePolicy.cached_exact (policy : SourcePolicy β) (interpret : α → β)
    (decisions : (owner : α) → policy.Decision (interpret owner)) :
    (policy.cached interpret decisions).val = policy.pullback interpret :=
  (policy.cached interpret decisions).property

theorem SourcePolicy.cached_accepts (policy : SourcePolicy β) (interpret : α → β)
    (decisions : (owner : α) → policy.Decision (interpret owner)) (owner : α) :
    (policy.cached interpret decisions).val.accepts owner = (decisions owner).accepts := rfl

theorem SourcePolicy.cached_certifies (policy : SourcePolicy β) (interpret : α → β)
    (decisions : (owner : α) → policy.Decision (interpret owner)) (owner : α) :
    (policy.cached interpret decisions).val.certifies owner = (decisions owner).certifies := rfl

theorem SourcePolicy.Decision.rejected {policy : SourcePolicy α} {owner : α}
    (decision : policy.Decision owner)
    (rejected : policy.accepts owner = false) : decision.accepts = false :=
  decision.accepts_eq.trans rejected

theorem SourcePolicy.Decision.uncertified {policy : SourcePolicy α} {owner : α}
    (decision : policy.Decision owner)
    (uncertified : policy.certifies owner = false) : decision.certifies = false :=
  decision.certifies_eq.trans uncertified

theorem SourcePolicy.cached_apply (policy : SourcePolicy β) (interpret : α → β)
    (decisions : (owner : α) → policy.Decision (interpret owner)) (hits : List (Match α)) :
    (policy.cached interpret decisions).val.apply hits = (policy.pullback interpret).apply hits := by
  rw [cached_exact]

theorem SourcePolicy.apply_mapOwner (policy : SourcePolicy β) (interpret : α → β)
    (hits : List (Match α)) :
    policy.apply (hits.map (Match.mapOwner interpret)) =
      ((policy.pullback interpret).apply hits).map (Match.mapOwner interpret) := by
  unfold SourcePolicy.apply
  rw [List.filterMap_map, List.map_filterMap]
  congr 1
  funext hit
  dsimp [Function.comp_def, SourcePolicy.pullback, Match.mapOwner, Match.automatic]
  by_cases allowed : (policy.accepts (interpret hit.edge) &&
      (policy.certifies (interpret hit.edge) || hit.automatic)) = true
  · simp_all [Match.mapOwner, Match.automatic]
  · simp_all [Match.mapOwner, Match.automatic]

/--
Every admitted item remains an existing positive Outcome owner. An optional
semantic process can nominate an owner but cannot manufacture Work, Outcome,
provenance, or a relation outside the authoritative corpus.
-/
def admittedCandidates (query : Pattern)
    (corpus : Corpus) (semantic : SemanticNominations)
    (policy : SourcePolicy := {}) : List Candidate :=
  corpus.candidates.filter fun candidate =>
    policy.accepts candidate.edge && nominated query semantic candidate

theorem admittedCandidate_has_outcome_owner
    {query : Pattern} {corpus : Corpus} {semantic : SemanticNominations}
    {candidate : Candidate} {policy : SourcePolicy}
    (admitted : candidate ∈ admittedCandidates query corpus semantic policy) :
    candidate ∈ corpus.candidates := by
  exact (List.mem_filter.mp admitted).1

/-- Matching needs the full generation's statistics and subwork membership,
but does not need the unselected owners. An indexed caller supplies this same
environment alongside its ordered candidate stream. -/
structure MatchEnvironment where
  noveltyCeiling : Nat
  unitWeight : String → Nat
  isSubwork : Value → Bool

def MatchEnvironment.informationWeights (environment : MatchEnvironment)
    (pattern : Pattern) (native : Bool := false) : List Nat :=
  Corpus.informationWeightsWith environment.unitWeight pattern native

def Corpus.environment (corpus : Corpus) (quotient : Quotient) : MatchEnvironment where
  noveltyCeiling := corpus.population + 1
  unitWeight :=
    let population := corpus.population
    let frequencies := corpus.frequencies
    fun unit => if !Corpus.identifyingUnit unit then 0 else
      population + 1 - Nat.min population (frequencies.getD unit 0)
  isSubwork :=
    let subworks := corpus.subworks
    let equality := quotient.toEquality
    fun work => subworks.any (equality.same work)

/-- Capturing only the statistics, rather than the complete Corpus, keeps
unselected Outcome bodies out of the scoring closure. -/
theorem Corpus.environment_weights_exact (corpus : Corpus) (quotient : Quotient)
    (pattern : Pattern) (native : Bool) :
    (corpus.environment quotient).informationWeights pattern native =
      corpus.informationWeights pattern native := rfl

/-- Surface geometry has no equality authority. Equality may require a
resumable indexed query; it is attached only after these spans are selected. -/
structure WorkGeometry where
  priorInDemand : Coverage
  demandInPrior : Coverage
  currentFragment : Value
  pastFragment : Value
  currentSpan : ByteSpan
  pastSpan : ByteSpan

def WorkGeometry.finish (geometry : WorkGeometry) (subwork pastWhole wholeIdentity fragmentIdentity : Bool) :
    WorkAlignment := {
  priorInDemand := geometry.priorInDemand, demandInPrior := geometry.demandInPrior
  subwork, pastWholeWork := pastWhole, wholeWorkIdentity := wholeIdentity, fragmentIdentity
  currentFragment := geometry.currentFragment, pastFragment := geometry.pastFragment
  currentSpan := geometry.currentSpan, pastSpan := geometry.pastSpan }

def workGeometry (noveltyCeiling : Nat) (pair : PatternPair)
    (pastWeights currentWeights : List Nat) : List WorkGeometry :=
  let alignments := if pair.retrieved then
    [(completeCoverage pair.past pastWeights noveltyCeiling,
      completeCoverage pair.current currentWeights noveltyCeiling)]
    else pairedCoverages pair.past pair.current pastWeights currentWeights noveltyCeiling
  alignments.filterMap fun (priorInDemand, demandInPrior) => do
    let pastComplete := priorInDemand.complete
    let currentComplete := demandInPrior.complete
    let (pastSpans, currentSpans) ←
      if pastComplete then
        some (priorInDemand.querySpans, priorInDemand.targetSpans)
      else if currentComplete then
        some (demandInPrior.targetSpans, demandInPrior.querySpans)
      else if priorInDemand.compareScore demandInPrior != .lt then
        some (priorInDemand.querySpans, priorInDemand.targetSpans)
      else some (demandInPrior.targetSpans, demandInPrior.querySpans)
    let pastSpan ← LogicalText.envelope? pastSpans
    let currentSpan ← LogicalText.envelope? currentSpans
    let pastFragment := if priorInDemand.coveredUnits.length =
        pair.past.logical.units.length then pair.pastValue else
      (materializeFragment pair.past.logical pastSpans).map (·.1) |>.getD pair.pastValue
    let currentFragment := if demandInPrior.coveredUnits.length =
        pair.current.logical.units.length then pair.currentValue else
      (materializeFragment pair.current.logical currentSpans).map (·.1) |>.getD pair.currentValue
    pure {
      priorInDemand, demandInPrior
      currentFragment, pastFragment, currentSpan, pastSpan }

/-- The production pure matcher and the indexed effectful matcher share
exactly the same ordered geometry and equality attachment. -/
def alignWorkPair (same : Value → Value → Bool) (owner current : Value)
    (subwork : Bool) (noveltyCeiling : Nat) (pair : PatternPair)
    (pastWeights currentWeights : List Nat) : List WorkAlignment :=
  (workGeometry noveltyCeiling pair pastWeights currentWeights).map fun geometry =>
    geometry.finish subwork pair.pastWhole (same current owner)
      (same geometry.currentFragment geometry.pastFragment)

structure WorkMatch where
  work : WorkAlignment
  retrieved : Bool
  deriving DecidableEq

/-- Retrieval precedes intrinsic matching, preserving the original identity
and applicability tie-break. No context evidence can nominate Work here. -/
def WorkSubject.pairs (subject : WorkSubject) (same : Value → Value → Bool)
    (current : Value) (currentPattern : Pattern) (currentPatterns : List WorkPattern)
    (related : Bool) : List PatternPair :=
  (if related then [subject.retrievalPair current currentPattern] else []) ++
    subject.intrinsicPairs same current currentPattern currentPatterns

/-- Reference expression retained for the equivalence proof below. -/
def referenceMatchWork (same : Value → Value → Bool) (environment : MatchEnvironment)
    (subject : WorkSubject) (current : Value) (currentPattern : Pattern)
    (currentPatterns : List WorkPattern) (currentNative related : Bool) : List WorkMatch :=
  (subject.pairs same current currentPattern currentPatterns related).flatMap fun pair =>
    (alignWorkPair same subject.value current (environment.isSubwork subject.value)
      environment.noveltyCeiling pair
      (environment.informationWeights pair.past subject.native)
      (environment.informationWeights pair.current currentNative)).map fun work =>
        ⟨work, pair.retrieved⟩

/-- Equality is demanded only for fragments that survived geometric
alignment. An effect can suspend/fail; no missing answer is coerced to false. -/
def finishWorkM [Monad m] (same : Value → Value → m Bool)
    (subwork pastWhole wholeIdentity : Bool) (items : List WorkGeometry) : m (List WorkAlignment) :=
  items.mapM fun geometry => do
    let equal ← same geometry.currentFragment geometry.pastFragment
    pure (geometry.finish subwork pastWhole wholeIdentity equal)

theorem finishWorkM_cons [Monad m] [LawfulMonad m] (same : Value → Value → m Bool)
    (subwork pastWhole wholeIdentity : Bool) (geometry : WorkGeometry) (rest : List WorkGeometry) :
    finishWorkM same subwork pastWhole wholeIdentity (geometry :: rest) = (do
      let equal ← same geometry.currentFragment geometry.pastFragment
      let tail ← finishWorkM same subwork pastWhole wholeIdentity rest
      pure (geometry.finish subwork pastWhole wholeIdentity equal :: tail)) := by
  simp [finishWorkM, List.mapM_cons]

def alignWorkPairsM [Monad m] (same : Value → Value → m Bool) (wholeIdentity : Bool)
    (subwork : Bool) (noveltyCeiling : Nat) (pastNative currentNative : Bool)
    (weights : Pattern → Bool → m (List Nat)) (pairs : List PatternPair) : m (List WorkMatch) := do
  -- List.mapM is tail-recursive. A large clause list must not add one
  -- non-tail call-stack frame per pair or per selected fragment.
  let groups ← pairs.mapM fun pair => do
    let pastWeights ← weights pair.past pastNative
    let currentWeights ← weights pair.current currentNative
    let aligned ← finishWorkM same subwork pair.pastWhole wholeIdentity
      (workGeometry noveltyCeiling pair pastWeights currentWeights)
    pure (aligned.map (fun work => WorkMatch.mk work pair.retrieved))
  pure groups.flatten

theorem alignWorkPairsM_cons [Monad m] [LawfulMonad m]
    (same : Value → Value → m Bool) (wholeIdentity subwork : Bool) (noveltyCeiling : Nat)
    (pastNative currentNative : Bool) (weights : Pattern → Bool → m (List Nat))
    (pair : PatternPair) (rest : List PatternPair) :
    alignWorkPairsM same wholeIdentity subwork noveltyCeiling pastNative currentNative weights (pair :: rest) =
      (do
        let pastWeights ← weights pair.past pastNative
        let currentWeights ← weights pair.current currentNative
        let aligned ← finishWorkM same subwork pair.pastWhole wholeIdentity
          (workGeometry noveltyCeiling pair pastWeights currentWeights)
        let tail ← alignWorkPairsM same wholeIdentity subwork noveltyCeiling pastNative currentNative weights rest
        pure (aligned.map (fun work => WorkMatch.mk work pair.retrieved) ++ tail)) := by
  simp [alignWorkPairsM, List.mapM_cons, bind_assoc]

def matchWorkM [Monad m] (same : Value → Value → m Bool) (noveltyCeiling : Nat)
    (subwork : Bool) (weights : Pattern → Bool → m (List Nat))
    (subject : WorkSubject) (current : Value) (currentPattern : Pattern)
    (currentPatterns : List WorkPattern) (currentNative related : Bool) : m (List WorkMatch) := do
  let wholeIdentity ← same current subject.value
  alignWorkPairsM same wholeIdentity subwork noveltyCeiling subject.native currentNative weights
    (subject.pairs (fun _ _ => wholeIdentity) current currentPattern currentPatterns related)

theorem finishWorkM_lift [Monad m] [LawfulMonad m] (same : Value → Value → Bool)
    (subwork pastWhole wholeIdentity : Bool) (geometry : List WorkGeometry) :
    finishWorkM (m := m) (fun a b => pure (same a b)) subwork pastWhole wholeIdentity geometry =
      pure (geometry.map (fun shape => shape.finish subwork pastWhole wholeIdentity
        (same shape.currentFragment shape.pastFragment))) := by
  simp [finishWorkM]

theorem finishWorkM_pure (same : Value → Value → Bool)
    (subwork pastWhole wholeIdentity : Bool) (geometry : List WorkGeometry) :
    (finishWorkM (m := Id) (fun a b => pure (same a b)) subwork pastWhole wholeIdentity geometry).run =
      geometry.map (fun shape => shape.finish subwork pastWhole wholeIdentity
        (same shape.currentFragment shape.pastFragment)) := by
  exact finishWorkM_lift (m := Id) _ _ _ _ _

theorem alignWorkPairsM_lift [Monad m] [LawfulMonad m]
    (same : Value → Value → Bool) (owner current : Value)
    (subwork : Bool) (noveltyCeiling : Nat) (pastNative currentNative : Bool)
    (weights : Pattern → Bool → List Nat) (pairs : List PatternPair) :
    alignWorkPairsM (m := m) (fun a b => pure (same a b)) (same current owner)
      subwork noveltyCeiling pastNative currentNative (fun p n => pure (weights p n)) pairs =
      pure (pairs.flatMap (fun pair => (alignWorkPair same owner current subwork noveltyCeiling pair
        (weights pair.past pastNative) (weights pair.current currentNative)).map
          (fun work => WorkMatch.mk work pair.retrieved))) := by
  simp [alignWorkPairsM, finishWorkM_lift, alignWorkPair, List.flatMap]

theorem alignWorkPairsM_pure (same : Value → Value → Bool) (owner current : Value)
    (subwork : Bool) (noveltyCeiling : Nat) (pastNative currentNative : Bool)
    (weights : Pattern → Bool → List Nat) (pairs : List PatternPair) :
    (alignWorkPairsM (m := Id) (fun a b => pure (same a b)) (same current owner)
      subwork noveltyCeiling pastNative currentNative
      (fun pattern native => pure (weights pattern native)) pairs).run =
      pairs.flatMap (fun pair => (alignWorkPair same owner current subwork noveltyCeiling pair
        (weights pair.past pastNative) (weights pair.current currentNative)).map
          (fun work => WorkMatch.mk work pair.retrieved)) := by
  exact alignWorkPairsM_lift (m := Id) _ _ _ _ _ _ _ _ _

/-- Resolving equality and weight effects to one fixed authority gives the
reference result in any lawful effect, including typed pending/error effects.
This is an interpretation premise, not a claim that arbitrary IO is pure. -/
theorem matchWorkM_lift [Monad m] [LawfulMonad m]
    (same : Value → Value → Bool) (environment : MatchEnvironment)
    (subject : WorkSubject) (current : Value) (currentPattern : Pattern)
    (currentPatterns : List WorkPattern) (currentNative related : Bool) :
    matchWorkM (m := m) (fun a b => pure (same a b)) environment.noveltyCeiling
      (environment.isSubwork subject.value) (fun p n => pure (environment.informationWeights p n))
      subject current currentPattern currentPatterns currentNative related =
      pure (referenceMatchWork same environment subject current currentPattern currentPatterns currentNative related) := by
  simp only [matchWorkM, pure_bind, alignWorkPairsM_lift, referenceMatchWork]
  have pairs : subject.pairs (fun _ _ => same current subject.value) current currentPattern currentPatterns related =
      subject.pairs same current currentPattern currentPatterns related := by
    simp only [WorkSubject.pairs, WorkSubject.intrinsicPairs]
  rw [pairs]

/-- Indexed and legacy Work matching use the same alignment kernel and
ordered pairs. The remaining IO obligation is the persisted weight reader. -/
theorem matchWorkM_pure (same : Value → Value → Bool) (environment : MatchEnvironment)
    (subject : WorkSubject) (current : Value) (currentPattern : Pattern)
    (currentPatterns : List WorkPattern) (currentNative related : Bool) :
    (matchWorkM (m := Id) (fun a b => pure (same a b)) environment.noveltyCeiling (environment.isSubwork subject.value)
      (fun pattern native => pure (environment.informationWeights pattern native)) subject current
      currentPattern currentPatterns currentNative related).run =
      referenceMatchWork same environment subject current currentPattern currentPatterns currentNative related := by
  exact matchWorkM_lift (m := Id) _ _ _ _ _ _ _ _

/-- Both production in-memory search and indexed readers execute this same
control flow. The pure caller supplies Id effects; storage callers supply
their scoped equality/weight readers, including a typed suspension effect. -/
def matchWork (same : Value → Value → Bool) (environment : MatchEnvironment)
    (subject : WorkSubject) (current : Value) (currentPattern : Pattern)
    (currentPatterns : List WorkPattern) (currentNative related : Bool) : List WorkMatch :=
  (matchWorkM (m := Id) (fun a b => pure (same a b)) environment.noveltyCeiling
    (environment.isSubwork subject.value) (fun pattern native => pure (environment.informationWeights pattern native))
    subject current currentPattern currentPatterns currentNative related).run

theorem matchWork_reference (same : Value → Value → Bool) (environment : MatchEnvironment)
    (subject : WorkSubject) (current : Value) (currentPattern : Pattern)
    (currentPatterns : List WorkPattern) (currentNative related : Bool) :
    matchWork same environment subject current currentPattern currentPatterns currentNative related =
      referenceMatchWork same environment subject current currentPattern currentPatterns currentNative related :=
  matchWorkM_pure _ _ _ _ _ _ _ _

theorem matchWorkM_unknown (same : Value → Value → Except ε Bool) (noveltyCeiling : Nat)
    (subwork : Bool) (weights : Pattern → Bool → Except ε (List Nat))
    (subject : WorkSubject) (current : Value) (currentPattern : Pattern)
    (currentPatterns : List WorkPattern) (currentNative related : Bool) (reason : ε)
    (unknown : same current subject.value = .error reason) :
    matchWorkM same noveltyCeiling subwork weights subject current currentPattern currentPatterns
      currentNative related = .error reason := by
  simp only [matchWorkM, unknown]
  rfl

theorem finishWorkM_unknown (same : Value → Value → Except ε Bool)
    (subwork pastWhole wholeIdentity : Bool) (geometry : WorkGeometry)
    (rest : List WorkGeometry) (reason : ε)
    (unknown : same geometry.currentFragment geometry.pastFragment = .error reason) :
    finishWorkM same subwork pastWhole wholeIdentity (geometry :: rest) = .error reason := by
  simp only [finishWorkM_cons, unknown]
  rfl

theorem finishWorkM_unknown_not_complete (same : Value → Value → Except ε Bool)
    (subwork pastWhole wholeIdentity : Bool) (geometry : WorkGeometry)
    (items : List WorkGeometry) (reason : ε) (member : geometry ∈ items)
    (unknown : same geometry.currentFragment geometry.pastFragment = .error reason)
    (result : List WorkAlignment) :
    finishWorkM same subwork pastWhole wholeIdentity items ≠ .ok result := by
  induction items generalizing result with
  | nil => simp at member
  | cons head rest ih =>
    rcases List.mem_cons.mp member with rfl | later
    · rw [finishWorkM_unknown same subwork pastWhole wholeIdentity geometry rest reason unknown]
      intro impossible
      cases impossible
    · cases compared : same head.currentFragment head.pastFragment with
      | error error =>
        simp only [finishWorkM_cons, compared]
        intro impossible
        cases impossible
      | ok equal =>
        cases following : finishWorkM same subwork pastWhole wholeIdentity rest with
        | error error =>
          simp only [finishWorkM_cons, compared, following]
          intro impossible
          cases impossible
        | ok hits => exact False.elim (ih later hits following)

/-- Legacy body interpretation, after Work alignment. Indexed callers use
occurrence and source-line indexes at this boundary instead. -/
def contextForWork (normalize : Normalizer) (environment : MatchEnvironment)
    (current : Value) (currentText : String) (evidenceText : Option String)
    (currentNative native : Bool) (work : WorkAlignment) (outcome : Value) :
    Option ContextAlignment := do
  let outcomeText ← atomText? outcome
  let contextDemandText := atomText? (work.contextDemand current) |>.getD currentText
  let contextDemandPattern := compile normalize contextDemandText
  let contextDemandWeights := environment.informationWeights contextDemandPattern currentNative
  match contextFromText normalize contextDemandPattern contextDemandWeights outcomeText native with
  | some alignment => pure alignment
  | none =>
    let evidence ← evidenceText
    reverseContext normalize (fun unit => environment.unitWeight unit.text)
      outcomeText (compile normalize evidence)

/-- Match the admitted ordered stream with the complete generation's
statistics. Work matching is shared with the indexed engine; only the legacy
context resolver reads a whole Outcome here. -/
def matchCandidatesIn (normalize : Normalizer) (quotient : Quotient)
    (environment : MatchEnvironment) (candidates : List Candidate)
    (current : Value) (currentText : String)
    (evidenceText : Option String := none)
    (semantic : SemanticNominations := {})
    (currentNative : Bool := false) : List Match :=
  let currentPattern := compile normalize currentText
  let currentPatterns := compileWorkPatterns normalize currentText currentNative
  candidates.flatMap fun candidate =>
    (matchWork quotient.toEquality.same environment candidate.subject current currentPattern
      currentPatterns currentNative (externallyNominated semantic.related candidate)).map fun result => {
        demand := current, edge := candidate.edge, work := result.work, retrieved := result.retrieved
        context := contextForWork normalize environment current currentText evidenceText currentNative
          candidate.native result.work candidate.edge.outcome }

/-- Attach the immutable owner only after Work alignment has finished. Neither
equality/weight resolution nor the Work kernel needs the Outcome body. -/
def resolveOwnerM [Monad m] (edge : α) (current : Value)
    (aligned : List WorkMatch) (resolve : WorkAlignment → m (Option ContextAlignment)) :
    m (List (Match α)) :=
  aligned.mapM fun result => do
      let context ← resolve result.work
      pure {
        demand := current
        edge
        work := result.work
        retrieved := result.retrieved
        context}

/-- The indexed adapter needs only the admitted owner and its Work subject.
It never constructs an Outcome lexer or a document-wide term inventory merely
to invoke the same Work matcher. Context resolution remains effectful. -/
def matchOwnerWithM [Monad m] (normalize : Normalizer) (quotient : Quotient)
    (environment : MatchEnvironment) (edge : α) (subject : WorkSubject)
    (current : Value) (currentText : String) (related currentNative : Bool)
    (resolve : WorkAlignment → m (Option ContextAlignment)) : m (List (Match α)) :=
  let pattern := compile normalize currentText
  let patterns := compileWorkPatterns normalize currentText currentNative
  resolveOwnerM edge current (matchWork quotient.toEquality.same environment subject current pattern patterns
    currentNative related) resolve

/-- Read only the statistics needed by the selected Work comparisons. Source
admission, scoped equality and subwork membership remain caller obligations;
this function shares the production alignment/context construction exactly. -/
def matchOwnerEffectsM [Monad m] (normalize : Normalizer)
    (same : Value → Value → m Bool) (noveltyCeiling : Nat) (subwork : Bool)
    (weights : Pattern → Bool → m (List Nat))
    (edge : α) (subject : WorkSubject) (current : Value) (currentText : String)
    (related currentNative : Bool) (resolve : WorkAlignment → m (Option ContextAlignment)) :
    m (List (Match α)) := do
  let aligned ← matchWorkM same noveltyCeiling subwork weights subject current
    (compile normalize currentText) (compileWorkPatterns normalize currentText currentNative)
    currentNative related
  resolveOwnerM edge current aligned resolve

/-- Rebinding a stored owner after matching preserves order and multiplicity
and does not repeat or reorder any context effects. -/
theorem resolveOwnerM_mapOwner [Monad m] [LawfulMonad m]
    (replace : α → β) (edge : α) (current : Value) (aligned : List WorkMatch)
    (resolve : WorkAlignment → m (Option ContextAlignment)) :
    (List.map (Match.mapOwner replace)) <$> resolveOwnerM edge current aligned resolve =
      resolveOwnerM (replace edge) current aligned resolve := by
  induction aligned with
  | nil => simp [resolveOwnerM]
  | cons first rest ih =>
    simp only [resolveOwnerM] at *
    simp only [List.mapM_cons, bind_assoc, pure_bind, map_bind, map_pure, List.map_cons]
    rw [← ih]
    simp [Match.mapOwner]

/-- The shared effectful Work matcher commutes with owner representation.
This is an equality of computations, not an assumption that two matchers
happen to return equivalent scores on successful examples. -/
theorem matchOwnerEffectsM_mapOwner [Monad m] [LawfulMonad m]
    (replace : α → β) (normalize : Normalizer)
    (same : Value → Value → m Bool) (noveltyCeiling : Nat) (subwork : Bool)
    (weights : Pattern → Bool → m (List Nat)) (edge : α) (subject : WorkSubject)
    (current : Value) (currentText : String) (related currentNative : Bool)
    (resolve : WorkAlignment → m (Option ContextAlignment)) :
    (List.map (Match.mapOwner replace)) <$>
      matchOwnerEffectsM normalize same noveltyCeiling subwork weights edge subject current
        currentText related currentNative resolve =
      matchOwnerEffectsM normalize same noveltyCeiling subwork weights (replace edge) subject current
        currentText related currentNative resolve := by
  simp only [matchOwnerEffectsM, map_bind, resolveOwnerM_mapOwner]

theorem matchOwnerEffectsM_exact [Monad m] [LawfulMonad m]
    (normalize : Normalizer) (quotient : Quotient) (environment : MatchEnvironment)
    (edge : OutcomeEdge) (subject : WorkSubject) (current : Value) (currentText : String)
    (related currentNative : Bool) (resolve : WorkAlignment → m (Option ContextAlignment)) :
    matchOwnerEffectsM normalize (fun a b => pure (quotient.toEquality.same a b))
      environment.noveltyCeiling (environment.isSubwork subject.value)
      (fun pattern native => pure (environment.informationWeights pattern native))
      edge subject current currentText related currentNative resolve =
      matchOwnerWithM normalize quotient environment edge subject current currentText related currentNative resolve := by
  simp only [matchOwnerEffectsM, matchWorkM_lift, pure_bind, matchOwnerWithM, matchWork_reference]

/-- Pending scoped equality cannot become an empty or partially complete
owner result. No later weight/context effects run through this boundary. -/
theorem matchOwnerEffectsM_unknown (normalize : Normalizer)
    (same : Value → Value → Except ε Bool) (noveltyCeiling : Nat) (subwork : Bool)
    (weights : Pattern → Bool → Except ε (List Nat))
    (edge : α) (subject : WorkSubject) (current : Value) (currentText : String)
    (related currentNative : Bool) (resolve : WorkAlignment → Except ε (Option ContextAlignment))
    (reason : ε) (unknown : same current subject.value = .error reason) :
    matchOwnerEffectsM normalize same noveltyCeiling subwork weights edge subject current
      currentText related currentNative resolve = .error reason := by
  simp only [matchOwnerEffectsM, matchWorkM_unknown _ _ _ _ _ _ _ _ _ _ reason unknown]
  rfl

/-- A successful indexed context adapter preserves the complete ordered
matches, not just their scores. The premise is the indexed evidence reader's
refinement obligation; this does not assume or prove arbitrary IO correct. -/
theorem matchOwnerWithM_exact [Monad m] [LawfulMonad m]
    (normalize : Normalizer) (quotient : Quotient) (environment : MatchEnvironment)
    (candidate : Candidate) (current : Value) (currentText : String)
    (evidence : Option String) (semantic : SemanticNominations) (currentNative : Bool)
    (resolve : WorkAlignment → m (Option ContextAlignment))
    (contexts : ∀ work, resolve work = pure (contextForWork normalize environment current
      currentText evidence currentNative candidate.native work candidate.edge.outcome)) :
    matchOwnerWithM normalize quotient environment candidate.edge candidate.subject current currentText
      (externallyNominated semantic.related candidate) currentNative resolve =
      pure (matchCandidatesIn normalize quotient environment [candidate] current currentText
        evidence semantic currentNative) := by
  simp [matchOwnerWithM, resolveOwnerM, contexts, matchCandidatesIn, List.mapM_pure]

/-- Equality to the previous monolithic production expression, including
fragments, context fallback, order and multiplicity. This is the refactoring
contract used when the body resolver is supplied by persistent indexes. -/
theorem matchCandidatesIn_split_exact (normalize : Normalizer) (quotient : Quotient)
    (environment : MatchEnvironment) (candidates : List Candidate)
    (current : Value) (currentText : String) (evidenceText : Option String)
    (semantic : SemanticNominations) (currentNative : Bool) :
    matchCandidatesIn normalize quotient environment candidates current currentText
      evidenceText semantic currentNative = (
  let currentPattern := compile normalize currentText
  let currentPatterns := compileWorkPatterns normalize currentText currentNative
  /-
  Native results can reveal a symbol that reconnects historical context, but
  they are not the current Work. The context lane is surface-only and cannot
  create Local Union.
  -/
  let noveltyCeiling := environment.noveltyCeiling
  /-
  Candidate admission is Work-to-Work only. Outcome text supplies the payload
  and its smallest relevant projection after a Work match; it is not a second
  retrieval engine that can inject unrelated history into Demand.
  -/
  candidates.flatMap
      fun candidate =>
    let edge := candidate.edge
    /-
    Retrieval is an independent advisory lane, not a fallback after surface
    failure. A weak shared token must not hide a stronger semantic retrieval.
    It is placed first so an identical intrinsic alignment is processed later
    and remains the authoritative identity/applicability judgment.
    -/
    let related := if externallyNominated semantic.related candidate then
      [candidate.subject.retrievalPair current currentPattern] else []
    let pairs := related ++ candidate.subject.intrinsicPairs quotient.toEquality.same current
      currentPattern currentPatterns
    pairs.flatMap fun pair =>
      let pastWeights := environment.informationWeights pair.past candidate.native
      let currentWeights := environment.informationWeights pair.current currentNative
      let alignments := if pair.retrieved then
        [(completeCoverage pair.past pastWeights noveltyCeiling,
          completeCoverage pair.current currentWeights noveltyCeiling)]
        else pairedCoverages pair.past pair.current
          pastWeights currentWeights noveltyCeiling
      alignments.filterMap fun (priorInDemand, demandInPrior) => do
        let pastComplete := priorInDemand.complete
        let currentComplete := demandInPrior.complete
        let (pastSpans, currentSpans) ←
          if pastComplete then
            some (priorInDemand.querySpans, priorInDemand.targetSpans)
          else if currentComplete then
            some (demandInPrior.targetSpans, demandInPrior.querySpans)
          else if priorInDemand.compareScore demandInPrior != .lt then
            some (priorInDemand.querySpans, priorInDemand.targetSpans)
          else
            some (demandInPrior.targetSpans, demandInPrior.querySpans)
        let pastSpan ← LogicalText.envelope? pastSpans
        let currentSpan ← LogicalText.envelope? currentSpans
        let pastFragment := if priorInDemand.coveredUnits.length =
            pair.past.logical.units.length then pair.pastValue else
          (materializeFragment pair.past.logical pastSpans).map (·.1) |>.getD pair.pastValue
        let currentFragment := if demandInPrior.coveredUnits.length =
            pair.current.logical.units.length then pair.currentValue else
          (materializeFragment pair.current.logical currentSpans).map (·.1) |>.getD pair.currentValue
        let subwork := environment.isSubwork edge.work
        let wholeWorkIdentity := quotient.toEquality.same current edge.work
        let preliminaryWork : WorkAlignment := {
          priorInDemand
          demandInPrior
          subwork
          pastWholeWork := pair.pastWhole
          wholeWorkIdentity
          fragmentIdentity := quotient.toEquality.same currentFragment pastFragment
          currentFragment
          pastFragment
          currentSpan
          pastSpan
        }
        let context := do
          let outcomeText ← atomText? candidate.edge.outcome
          let contextDemandText := atomText? (preliminaryWork.contextDemand current)
            |>.getD currentText
          let contextDemandPattern := compile normalize contextDemandText
          let contextDemandWeights := environment.informationWeights contextDemandPattern currentNative
          match contextFromText normalize contextDemandPattern contextDemandWeights
              outcomeText candidate.native with
          | some alignment => pure alignment
          | none =>
            let evidence ← evidenceText
            reverseContext normalize (fun unit => environment.unitWeight unit.text)
              outcomeText (compile normalize evidence)
        pure {
          demand := current
          edge := edge
          work := preliminaryWork
          context
          retrieved := pair.retrieved
        }) := by
  simp only [matchCandidatesIn, matchWork_reference, referenceMatchWork,
    WorkSubject.pairs, alignWorkPair, workGeometry,
    Candidate.subject, List.map_flatMap, List.map_filterMap, contextForWork,
    Option.map_map, Option.bind_some,
    Option.pure_def, Option.bind_eq_bind, Function.comp_def]
  congr 2
  funext candidate
  congr 1
  funext pair
  congr 1
  funext alignment
  rcases alignment with ⟨prior, demand⟩
  split <;> (try split) <;> (try split) <;>
    simp [Option.map_bind, Function.comp_def, WorkGeometry.finish]

/-- The authoritative universe and source boundary remain unchanged. Indexed
callers can use the same matching kernel without constructing a query-local
replacement corpus. -/
def findCandidatesIn (normalize : Normalizer) (quotient : Quotient)
    (corpus : Corpus) (current : Value) (currentText : String)
    (evidenceText : Option String := none)
    (semantic : SemanticNominations := {})
    (currentNative : Bool := false)
    (policy : SourcePolicy := {}) : List Match :=
  matchCandidatesIn normalize quotient (corpus.environment quotient)
    (admittedCandidates (compile normalize currentText) corpus semantic policy)
    current currentText evidenceText semantic currentNative

/-- Order and multiplicity are part of the index refinement contract, not
just membership. Global statistics and equality are shared with the reference
run, so this covers context projection and subsequent tie-breaking as well. -/
theorem indexed_candidates_exact (normalize : Normalizer) (quotient : Quotient)
    (corpus : Corpus) (current : Value) (currentText : String)
    (evidenceText : Option String) (semantic : SemanticNominations)
    (currentNative : Bool) (policy : SourcePolicy) (candidates : List Candidate)
    (ordered : candidates = admittedCandidates (compile normalize currentText) corpus semantic policy) :
    matchCandidatesIn normalize quotient (corpus.environment quotient) candidates current
      currentText evidenceText semantic currentNative =
    findCandidatesIn normalize quotient corpus current currentText evidenceText semantic currentNative policy := by
  subst candidates
  rfl

/-- Paging candidate input cannot change the order or multiplicity of
matches, provided every page uses the same snapshot's environment. -/
theorem matchCandidatesIn_append (normalize : Normalizer) (quotient : Quotient)
    (environment : MatchEnvironment) (first rest : List Candidate)
    (current : Value) (currentText : String) (evidenceText : Option String)
    (semantic : SemanticNominations) (currentNative : Bool) :
    matchCandidatesIn normalize quotient environment (first ++ rest) current
      currentText evidenceText semantic currentNative =
    matchCandidatesIn normalize quotient environment first current currentText
      evidenceText semantic currentNative ++
    matchCandidatesIn normalize quotient environment rest current currentText
      evidenceText semantic currentNative := by
  simp only [matchCandidatesIn, List.flatMap_append]

def findIn (normalize : Normalizer) (quotient : Quotient)
    (corpus : Corpus) (current : Value) (currentText : String)
    (evidenceText : Option String := none)
    (semantic : SemanticNominations := {})
    (currentNative : Bool := false)
    (policy : SourcePolicy := {}) : List Match :=
  policy.apply (findCandidatesIn normalize quotient corpus current currentText
    evidenceText semantic currentNative policy)

theorem findIn_accepts_source {normalize quotient corpus current currentText
    evidenceText semantic currentNative policy hit}
    (member : hit ∈ findIn normalize quotient corpus current currentText
      evidenceText semantic currentNative policy) :
    policy.accepts hit.edge = true :=
  policy.applied_accepts _ _ member

def find (normalize : Normalizer) (quotient : Quotient)
    (graph : WorkGraph) (current : Value) (currentText : String) : List Match :=
  findIn normalize quotient (Corpus.build normalize graph)
    current currentText none {}

def localUnion? (quotient : Quotient) (inquiry : Value)
    (matched : Match α) : Option UnionEdge := do
  if matched.retrieved then none
  let aligned := matched.work
  /-
  Surface and configured semantic matching nominate only reversible
  Inquiry-local equality. Applicability separately proves whether the selected
  historical Outcome may erase a complete small Work; otherwise the Union
  remains advisory context.
  -/
  if !aligned.priorInDemand.complete && !aligned.demandInPrior.complete &&
      aligned.priorInDemand.coveredWeight = 0 &&
      aligned.demandInPrior.coveredWeight = 0 then none else
  if quotient.toEquality.same aligned.currentFragment aligned.pastFragment then none
  else if exactSafe : Value.sameExactFootprint
      aligned.currentFragment aligned.pastFragment then
    some {
      left := aligned.currentFragment
      right := aligned.pastFragment
      scope := .run inquiry
      exactAuthority := Value.sameExactFootprint_sound exactSafe
    }
  else none

theorem localUnion_mapOwner (interpret : α → β) (quotient : Quotient) (inquiry : Value)
    (matched : Match α) :
    localUnion? quotient inquiry (matched.mapOwner interpret) = localUnion? quotient inquiry matched := rfl

/-- A matcher nomination can only produce reversible Inquiry-local equality. -/
theorem localUnion_is_run_scoped {quotient : Quotient} {inquiry : Value}
    {matched : Match} {edge : UnionEdge}
    (created : localUnion? quotient inquiry matched = some edge) :
    edge.scope = .run inquiry := by
  simp only [localUnion?] at created
  split at created <;> try contradiction
  split at created <;> try contradiction
  split at created <;> try contradiction
  split at created <;> try contradiction
  next =>
    have equality := Option.some.inj created
    subst edge
    rfl

/-- Broad semantic retrieval can expose an Outcome but cannot assert identity. -/
theorem retrieved_never_unions (quotient : Quotient) (inquiry : Value)
    (matched : Match) (retrieved : matched.retrieved = true) :
    localUnion? quotient inquiry matched = none := by
  simp [localUnion?, retrieved]

/-- Broad semantic retrieval is always advisory, independent of its score. -/
theorem retrieved_is_advisory (matched : Match)
    (retrieved : matched.retrieved = true) :
    matched.judgment.delivery = .advisory := by
  simp [Match.judgment, retrieved, ApplicabilityJudgment.delivery]

/-- Transport-only overlap cannot nominate fragment identity. -/
theorem no_complete_or_informative_fragment_no_local_union {quotient : Quotient}
    {inquiry : Value} {matched : Match} {aligned : WorkAlignment}
    (work : matched.work = aligned)
    (pastIncomplete : aligned.priorInDemand.complete = false)
    (currentIncomplete : aligned.demandInPrior.complete = false)
    (past : aligned.priorInDemand.coveredWeight = 0)
    (current : aligned.demandInPrior.coveredWeight = 0) :
    localUnion? quotient inquiry matched = none := by
  simp [localUnion?, work, pastIncomplete, currentIncomplete, past, current]

/-- Advisory result evidence cannot create or change a Local Union. -/
theorem localUnion_ignores_context (quotient : Quotient) (inquiry : Value)
    (matched : Match) :
    localUnion? quotient inquiry { matched with context := none } =
      localUnion? quotient inquiry matched := by
  rfl

def distinctLocalUnions (edges : List UnionEdge) : List UnionEdge :=
  edges.foldl (fun accepted edge =>
    if UnionEdge.newPair accepted edge.left edge.right then accepted ++ [edge]
    else accepted) []

/-- Continue the exact Local Union fold from an already accepted prefix.
This is the streaming form of `newLocalUnions`; it keeps only distinct pairs,
in their original first-occurrence order. -/
def extendLocalUnions (view : RunView) (inquiry : Value)
    (accepted : List UnionEdge) (hits : List (Match α)) : List UnionEdge :=
  (hits.filterMap (localUnion? view.quotient inquiry)).foldl (fun accepted edge =>
    if UnionEdge.newPair accepted edge.left edge.right then accepted ++ [edge]
    else accepted) accepted

theorem extendLocalUnions_append (view : RunView) (inquiry : Value)
    (accepted : List UnionEdge) (before after : List (Match α)) :
    extendLocalUnions view inquiry accepted (before ++ after) =
      extendLocalUnions view inquiry (extendLocalUnions view inquiry accepted before) after := by
  simp [extendLocalUnions, List.foldl_append]

def Match.continuationWork (matched : Match α) : Value :=
  matched.projectionWork

/--
A parent match reconnects its existing positive subtree; a child match keeps
the locally identified fragment.  In both cases the current Work stays open.
-/
def continuation? (current : Value) (currentText : String)
    (hits : List (Match α)) : Option AllEdge :=
  let work := hits.filterMap fun matched =>
    if matched.applicability != .irrelevant && matched.work.subwork then
      some matched.continuationWork
    else none
  let work := work |> hashDistinct |>.filter (current != ·)
  if work.isEmpty then none else
    let children := work ++ [HandoffRemainder.value currentText]
    if nonempty : children ≠ [] then
      if excludes : current ∉ children then some (.make current children nonempty excludes)
      else none
    else none

theorem continuation_mapOwner (interpret : α → β) (current : Value) (currentText : String)
    (hits : List (Match α)) :
    continuation? current currentText (hits.map (Match.mapOwner interpret)) =
      continuation? current currentText hits := by
  simp only [continuation?, List.filterMap_map]
  rfl

/-- Every synthesized continuation is open by construction. -/
theorem continuation_has_open_remainder {current : Value} {currentText : String}
    {hits : List Match} {edge : AllEdge}
    (created : continuation? current currentText hits = some edge) :
    HandoffRemainder.value currentText ∈ edge.children := by
  simp only [continuation?] at created
  split at created <;> try contradiction
  split at created <;> try contradiction
  split at created <;> try contradiction
  next nonempty excludes =>
    have equal := Option.some.inj created
    subst edge
    simp

theorem continuation_parent {current : Value} {currentText : String}
    {hits : List Match} {edge : AllEdge}
    (created : continuation? current currentText hits = some edge) :
    edge.parent = current := by
  simp only [continuation?] at created
  split at created <;> try contradiction
  split at created <;> try contradiction
  split at created <;> try contradiction
  next nonempty excludes =>
    have equal := Option.some.inj created
    subst edge
    rfl

structure Discovery where
  view : RunView
  hits : List Match
  current : Value
  passes : Nat
  sourcePolicy : SourcePolicy
  sources : sourcePolicy.Valid hits

def Match.admission? (matched : Match) : Option OutcomeAdmission :=
  if matched.automatic then some {
    demand := matched.projectionWork
    relation := matched.projectedEdge.relation
    judgment := matched.judgment
  } else none

/-- Extract policy is a projection of selected Matches, never a second authority. -/
def admissions (hits : List Match) : List OutcomeAdmission :=
  hits.filterMap Match.admission?

def Discovery.policy (discovery : Discovery) : OutcomePolicy :=
  .admitted (admissions discovery.hits)

theorem admission_has_automatic_match {hits : List Match} {admission : OutcomeAdmission}
    (present : admission ∈ admissions hits) :
    ∃ matched ∈ hits, matched.automatic = true ∧
      admission.demand = matched.projectionWork ∧
      admission.relation = matched.projectedEdge.relation ∧
      admission.judgment = matched.judgment := by
  simp only [admissions, List.mem_filterMap] at present
  obtain ⟨matched, member, created⟩ := present
  unfold Match.admission? at created
  split at created
  · rename_i automatic
    simp only [Option.some.injEq] at created
    subst admission
    exact ⟨matched, member, automatic, rfl, rfl, rfl⟩
  · contradiction

def sameMatch (left right : Match) : Bool :=
  left.demand == right.demand && left.edge.relation == right.edge.relation &&
    left.work.currentFragment == right.work.currentFragment &&
    left.work.pastFragment == right.work.pastFragment

/-- Hash the complete equality key used by `sameMatchWithM`. The saved owner
hash chooses a bucket only; exact owner comparison still decides identity. -/
def Match.dedupHash (ownerHash : UInt64) (matched : Match α) : UInt64 :=
  ValueHash.arrayHash [ValueHash.tag "match", ValueHash.value matched.demand,
    ownerHash, ValueHash.value matched.work.currentFragment,
    ValueHash.value matched.work.pastFragment]

theorem Match.dedupHash_congr (left right : Match α)
    (demand : left.demand = right.demand)
    (owner : leftOwnerHash = rightOwnerHash)
    (current : left.work.currentFragment = right.work.currentFragment)
    (past : left.work.pastFragment = right.work.pastFragment) :
    left.dedupHash leftOwnerHash = right.dedupHash rightOwnerHash := by
  simp [Match.dedupHash, demand, owner, current, past]

/-- The resident reference equality always selects the same hash bucket.
No injectivity assumption is made in the other direction. -/
theorem Match.dedupHash_same (left right : Match)
    (same : sameMatch left right = true) :
    left.dedupHash (ValueHash.value left.edge.relation) =
      right.dedupHash (ValueHash.value right.edge.relation) := by
  simp only [sameMatch, Bool.and_eq_true, beq_iff_eq] at same
  exact Match.dedupHash_congr left right same.1.1.1
    (congrArg ValueHash.value same.1.1.2) same.1.2 same.2

def sameMatchWithM [Monad m] (sameOwner : α → α → m Bool)
    (left right : Match α) : m Bool :=
  if left.demand == right.demand &&
      left.work.currentFragment == right.work.currentFragment &&
      left.work.pastFragment == right.work.pastFragment then
    sameOwner left.edge right.edge
  else pure false

theorem sameMatchWithM_resident [Monad m] (left right : Match) :
    sameMatchWithM (m := m) (fun a b => pure (a.relation == b.relation)) left right =
      pure (sameMatch left right) := by
  simp only [sameMatchWithM, sameMatch]
  cases left.demand == right.demand <;>
    cases left.work.currentFragment == right.work.currentFragment <;>
    cases left.work.pastFragment == right.work.pastFragment <;> simp

theorem sameMatchWithM_mapOwner [Monad m] (interpret : α → β)
    (sameOwner : β → β → m Bool) (left right : Match α) :
    sameMatchWithM sameOwner (left.mapOwner interpret) (right.mapOwner interpret) =
      sameMatchWithM (fun a b => sameOwner (interpret a) (interpret b)) left right := rfl

namespace MatchRetention

/-- The predicate can perform paged IO. Regardless of its result, filtering
cannot introduce an unadmitted owner or change a retained match's judgment.
The library filterMapM uses a tail-recursive accumulator. -/
def keepM [Monad m] (keep : α → m Bool) (input : List α) : m {output : List α // output ⊆ input} := do
  let selected ← input.attach.filterMapM fun item => do
    if ← keep item.val then pure (some item) else pure none
  pure ⟨selected.map Subtype.val, by
    intro item member
    obtain ⟨original, _, rfl⟩ := List.mem_map.mp member
    exact original.property⟩

theorem map_filterMapM [Monad m] [LawfulMonad m] (f : α → m (Option β))
    (g : β → γ) (input : List α) :
    List.map g <$> input.filterMapM f =
      input.filterMapM (fun item => Option.map g <$> f item) := by
  induction input with
  | nil => simp
  | cons head tail ih =>
    simp only [List.filterMapM_cons, map_bind, bind_map_left]
    congr 1
    funext result
    cases result with
    | none => simpa using ih
    | some value =>
      simp only [Option.map_some]
      rw [← ih]
      simp [Functor.map_map]

theorem filterMapM_mapInput [Monad m] [LawfulMonad m] (interpret : α → β)
    (f : β → m (Option γ)) (input : List α) :
    (input.map interpret).filterMapM f = input.filterMapM (fun item => f (interpret item)) := by
  induction input with
  | nil => simp
  | cons head tail ih =>
    simp only [List.map_cons, List.filterMapM_cons]
    congr 1
    funext result
    cases result <;> simp [ih]

theorem keepM_values [Monad m] [LawfulMonad m] (keep : α → m Bool) (input : List α) :
    Subtype.val <$> keepM keep input =
      input.filterMapM (fun item => do if ← keep item then pure (some item) else pure none) := by
  unfold keepM
  simp only [bind_pure_comp, Functor.map_map]
  rw [map_filterMapM]
  have same (x : α) (h : x ∈ input) :
      (Option.map Subtype.val <$> (do
        if ← keep x then pure (some (⟨x, h⟩ : {item // item ∈ input})) else pure none)) =
        (do if ← keep x then pure (some x) else pure none) := by
    simp only [map_bind]
    congr 1
    funext kept
    cases kept <;> simp
  simpa using List.filterMapM_subtype (l := input.attach)
    (fun x h => by simpa only [map_bind] using same x h)

theorem keepM_pure [Monad m] [LawfulMonad m] (keep : α → Bool) (input : List α) :
    Subtype.val <$> keepM (m := m) (fun item => pure (keep item)) input = pure (input.filter keep) := by
  rw [keepM_values]
  simp only [pure_bind]
  induction input with
  | nil => simp
  | cons head tail ih =>
    cases kept : keep head <;> simp [List.filterMapM_cons, kept, ih]

theorem keepM_map [Monad m] [LawfulMonad m] (interpret : α → β) (keep : β → m Bool)
    (input : List α) :
    Subtype.val <$> keepM keep (input.map interpret) =
      (fun selected => selected.val.map interpret) <$> keepM (fun item => keep (interpret item)) input := by
  change Subtype.val <$> keepM keep (input.map interpret) =
    (fun selected => List.map interpret selected.val) <$> keepM (fun item => keep (interpret item)) input
  have mapped := Functor.map_map (f := m)
    (fun selected : {output : List α // output ⊆ input} => selected.val)
    (List.map interpret) (keepM (fun item => keep (interpret item)) input)
  rw [← mapped]
  rw [keepM_values, keepM_values, map_filterMapM, filterMapM_mapInput]
  congr 1
  funext item
  simp only [map_bind]
  congr 1
  funext kept
  cases kept <;> simp

theorem foldlM_mapState [Monad m] [LawfulMonad m] (project : σ → τ)
    (first : σ → α → m σ) (second : τ → α → m τ)
    (exact : ∀ state item, project <$> first state item = second (project state) item)
    (input : List α) (initial : σ) :
    project <$> input.foldlM first initial = input.foldlM second (project initial) := by
  induction input generalizing initial with
  | nil => simp
  | cons head tail ih =>
    simp only [List.foldlM_cons, map_bind]
    simp only [ih]
    have mapped := congrArg (fun action : m τ => action >>= fun state => tail.foldlM second state)
      (exact initial head)
    simpa only [bind_map_left] using mapped

theorem foldlM_pure [Monad m] [LawfulMonad m] (step : σ → α → σ)
    (input : List α) (initial : σ) :
    input.foldlM (m := m) (fun state item => pure (step state item)) initial =
      pure (input.foldl step initial) := by
  induction input generalizing initial <;> simp [*]

end MatchRetention

/-- New results replace equal earlier matches. The returned provenance proof
is independent of the comparison implementation, including IO failures. -/
def upsertMatchWithM [Monad m] (sameOwner : α → α → m Bool)
    (previous : List (Match α)) (matched : Match α) :
    m {hits : List (Match α) // ∀ hit ∈ hits, hit = matched ∨ hit ∈ previous} := do
  let retained ← MatchRetention.keepM (fun existing => not <$> sameMatchWithM sameOwner matched existing) previous
  pure ⟨matched :: retained.val, by
    intro hit member
    rcases List.mem_cons.mp member with same | old
    · exact Or.inl same
    · exact Or.inr (retained.property old)⟩

def upsertMatch (previous : List Match) (matched : Match) : List Match :=
  (upsertMatchWithM (m := Id) (fun a b => pure (a.relation == b.relation)) previous matched).val

theorem upsertMatch_reference (previous : List Match) (matched : Match) :
    upsertMatch previous matched = matched :: previous.filter (fun existing => !sameMatch matched existing) := by
  unfold upsertMatch upsertMatchWithM
  simp only [sameMatchWithM_resident, map_pure]
  have retained := MatchRetention.keepM_pure (m := Id) (fun existing => !sameMatch matched existing) previous
  exact congrArg (matched :: ·) retained

theorem upsertMatchWithM_resident [Monad m] [LawfulMonad m]
    (previous : List Match) (matched : Match) :
    Subtype.val <$> upsertMatchWithM (m := m) (fun a b => pure (a.relation == b.relation))
      previous matched = pure (upsertMatch previous matched) := by
  unfold upsertMatchWithM
  simp only [sameMatchWithM_resident, map_pure, bind_pure_comp, Functor.map_map]
  have retained := congrArg (fun action : m (List Match) => List.cons matched <$> action)
    (MatchRetention.keepM_pure (m := m) (fun existing => !sameMatch matched existing) previous)
  simpa only [Functor.map_map, map_pure, upsertMatch_reference] using retained

theorem upsertMatchWithM_mapOwner [Monad m] [LawfulMonad m] (interpret : α → β)
    (sameOwner : β → β → m Bool) (previous : List (Match α)) (matched : Match α) :
    Subtype.val <$> upsertMatchWithM sameOwner (previous.map (Match.mapOwner interpret))
      (matched.mapOwner interpret) =
    (fun result => result.val.map (Match.mapOwner interpret)) <$>
      upsertMatchWithM (fun a b => sameOwner (interpret a) (interpret b)) previous matched := by
  unfold upsertMatchWithM
  simp only [bind_pure_comp, Functor.map_map, List.map_cons]
  have retained := congrArg
    (fun action : m (List (Match β)) => List.cons (matched.mapOwner interpret) <$> action)
    (MatchRetention.keepM_map (m := m) (Match.mapOwner interpret)
      (fun existing => not <$> sameMatchWithM sameOwner (matched.mapOwner interpret) existing) previous)
  simpa only [Functor.map_map, sameMatchWithM_mapOwner] using retained

def addMatchesWithM [Monad m] (sameOwner : α → α → m Bool)
    (previous newMatches : List (Match α)) : m (List (Match α)) :=
  newMatches.foldlM (fun hits matched => Subtype.val <$> upsertMatchWithM sameOwner hits matched) previous

theorem addMatchesWithM_mapOwner [Monad m] [LawfulMonad m] (interpret : α → β)
    (sameOwner : β → β → m Bool) (previous newMatches : List (Match α)) :
    addMatchesWithM sameOwner (previous.map (Match.mapOwner interpret))
      (newMatches.map (Match.mapOwner interpret)) =
      List.map (Match.mapOwner interpret) <$>
        addMatchesWithM (fun a b => sameOwner (interpret a) (interpret b)) previous newMatches := by
  unfold addMatchesWithM
  rw [List.foldlM_map]
  symm
  apply MatchRetention.foldlM_mapState
  intro state item
  simpa only [Functor.map_map] using (upsertMatchWithM_mapOwner interpret sameOwner state item).symm

def addMatches (previous newMatches : List Match) : List Match :=
  newMatches.foldl upsertMatch previous

theorem SourcePolicy.valid_upsert (policy : SourcePolicy) (previous : List Match)
    (matched : Match) (valid : policy.Valid previous)
    (accepted : policy.accepts matched.edge = true)
    (certified : policy.certifies matched.edge = false → matched.retrieved = true) :
    policy.Valid (upsertMatch previous matched) := by
  intro hit member
  rw [upsertMatch_reference] at member
  simp only [List.mem_cons, List.mem_filter] at member
  rcases member with rfl | ⟨member, _⟩
  · exact ⟨accepted, certified⟩
  · exact valid hit member

theorem SourcePolicy.valid_add (policy : SourcePolicy) (previous newMatches : List Match)
    (before : policy.Valid previous) (after : policy.Valid newMatches) :
    policy.Valid (addMatches previous newMatches) := by
  induction newMatches generalizing previous with
  | nil => exact before
  | cons head tail ih =>
    have headValid := after head (by simp)
    apply ih (upsertMatch previous head)
    · exact policy.valid_upsert previous head before headValid.1 headValid.2
    · exact fun hit member => after hit (by simp [member])

def SourcePolicy.Checked.merge {policy : SourcePolicy}
    (before after : policy.Checked) : policy.Checked where
  hits := addMatches before.hits after.hits
  valid := policy.valid_add _ _ before.valid after.valid

def SourcePolicy.Checked.upsertWithM [Monad m] {policy : SourcePolicy α}
    (sameOwner : α → α → m Bool) (before : policy.Checked)
    (matched : Match α) (admitted : policy.accepts matched.edge = true ∧
      (policy.certifies matched.edge = false → matched.retrieved = true)) : m policy.Checked := do
  let updated ← upsertMatchWithM sameOwner before.hits matched
  pure ⟨updated.val, by
    intro hit member
    rcases updated.property hit member with rfl | old
    · exact admitted
    · exact before.valid hit old⟩

def SourcePolicy.Checked.mergeWithM [Monad m] {policy : SourcePolicy α}
    (sameOwner : α → α → m Bool) (before after : policy.Checked) : m policy.Checked :=
  after.hits.attach.foldlM (fun accumulated hit =>
    accumulated.upsertWithM sameOwner hit.val (after.valid hit.val hit.property)) before

theorem SourcePolicy.Checked.mergeWithM_values [Monad m] [LawfulMonad m] {policy : SourcePolicy α}
    (sameOwner : α → α → m Bool) (before after : policy.Checked) :
    SourcePolicy.Checked.hits <$> before.mergeWithM sameOwner after =
      addMatchesWithM sameOwner before.hits after.hits := by
  unfold mergeWithM addMatchesWithM
  rw [MatchRetention.foldlM_mapState SourcePolicy.Checked.hits _
    (fun hits matched => Subtype.val <$> upsertMatchWithM sameOwner hits matched.val)
    (fun state item => by simp [upsertWithM, bind_pure_comp, Functor.map_map])]
  rw [List.foldlM_subtype (l := after.hits.attach)
    (g := fun hits matched => Subtype.val <$> upsertMatchWithM sameOwner hits matched)
    (fun _ _ _ => rfl)]
  simp

theorem SourcePolicy.Checked.mergeWithM_resident [Monad m] [LawfulMonad m] {policy : SourcePolicy}
    (before after : policy.Checked) :
    SourcePolicy.Checked.hits <$> before.mergeWithM (m := m) (fun a b => pure (a.relation == b.relation)) after =
      pure (addMatches before.hits after.hits) := by
  rw [mergeWithM_values]
  unfold addMatchesWithM
  simp only [upsertMatchWithM_resident]
  exact MatchRetention.foldlM_pure upsertMatch after.hits before.hits

theorem SourcePolicy.valid_mapOwner (policy : SourcePolicy β) (interpret : α → β)
    (hits : List (Match α)) (valid : (policy.pullback interpret).Valid hits) :
    policy.Valid (hits.map (Match.mapOwner interpret)) := by
  intro hit member
  obtain ⟨old, present, rfl⟩ := List.mem_map.mp member
  exact valid old present

def projectMatches (base : WorkGraph) (hits : List Match) : WorkGraph :=
  let outcomes := hits.foldl (fun current matched =>
    if !matched.automatic then current
    else
      let edge := matched.projectedEdge
      if current.any (fun existing => existing.relation == edge.relation) then current
      else current ++ [edge]) base.outcomes
  { base with outcomes }

/-- One projected edge supplies both the graph and its delivery admission.
The stored owner may be a reference; interpretation happens after planning. -/
structure ProjectedMatch (owner : Type := OutcomeEdge) where
  demand : Value
  edge : owner
  judgment : ApplicabilityJudgment

def ProjectedMatch.mapOwner (interpret : α → β) (projected : ProjectedMatch α) : ProjectedMatch β :=
  ⟨projected.demand, interpret projected.edge, projected.judgment⟩

theorem ProjectedMatch.mapOwner_comp (first : α → β) (second : β → γ)
    (projected : ProjectedMatch α) :
    (projected.mapOwner first).mapOwner second = projected.mapOwner (second ∘ first) := rfl

def ProjectedMatch.admission (projected : ProjectedMatch) : OutcomeAdmission :=
  ⟨projected.demand, projected.edge.relation, projected.judgment⟩

def projectedPlansWithM [Monad m] (ownerWork : α → Value)
    (sameOutcome : α → Value → m Bool) (hits : List (Match α)) :
    m (List (ProjectedMatch (Match.ProjectedOwner α))) :=
  hits.filterMapM fun matched => do
    if !matched.automatic then return none
    let planned ← matched.projectWithM ownerWork sameOutcome
    pure (some ⟨matched.projectionWork, planned, matched.judgment⟩)

def projectedMatchesWithM [Monad m] (interpret : α → OutcomeEdge)
    (ownerWork : α → Value) (sameOutcome : α → Value → m Bool) (hits : List (Match α)) :
    m (List ProjectedMatch) :=
  hits.filterMapM fun matched => do
    if !matched.automatic then return none
    let planned ← matched.projectWithM ownerWork sameOutcome
    pure (some ⟨matched.projectionWork, planned.resolve interpret, matched.judgment⟩)

def projectedMatches (hits : List Match) : List ProjectedMatch :=
  hits.filterMap fun matched =>
    if !matched.automatic then none
    else some ⟨matched.projectionWork, matched.projectedEdge, matched.judgment⟩

/-- Projection plans retain precisely the rows and judgments of the existing
consumer. Interpreting owners can be postponed past graph deduplication. -/
theorem projectedPlansWithM_resolve [Monad m] [LawfulMonad m]
    (interpret : α → OutcomeEdge) (ownerWork : α → Value)
    (sameOutcome : α → Value → m Bool) (hits : List (Match α)) :
    List.map (ProjectedMatch.mapOwner (Match.ProjectedOwner.resolve interpret)) <$>
      projectedPlansWithM ownerWork sameOutcome hits =
    projectedMatchesWithM interpret ownerWork sameOutcome hits := by
  unfold projectedPlansWithM projectedMatchesWithM
  rw [MatchRetention.map_filterMapM]
  congr 1
  funext matched
  cases matched.automatic <;>
    simp [ProjectedMatch.mapOwner, Functor.map_map]

theorem projectedMatchesWithM_skip [Monad m] [LawfulMonad m]
    (interpret : α → OutcomeEdge) (ownerWork : α → Value)
    (sameOutcome : α → Value → m Bool) (matched : Match α) (hits : List (Match α))
    (excluded : matched.automatic = false) :
    projectedMatchesWithM interpret ownerWork sameOutcome (matched :: hits) =
      projectedMatchesWithM interpret ownerWork sameOutcome hits := by
  simp [projectedMatchesWithM, List.filterMapM_cons, excluded]

def graphFromProjections (base : WorkGraph) (projected : List ProjectedMatch) : WorkGraph :=
  {base with outcomes := projected.foldl (fun current row =>
    if current.any (fun existing => existing.relation == row.edge.relation) then current
    else current ++ [row.edge]) base.outcomes}

theorem projectedMatchesWithM_resident [Monad m] [LawfulMonad m] (hits : List Match) :
    projectedMatchesWithM (m := m) id
      (·.work) (fun edge value => pure (value == edge.outcome)) hits =
      pure (projectedMatches hits) := by
  induction hits with
  | nil => simp [projectedMatchesWithM, projectedMatches]
  | cons head tail ih =>
    simp only [projectedMatchesWithM, projectedMatches, Match.projectedEdge] at ih ⊢
    simp only [Match.projectWithM, Match.ProjectedOwner.planM_pure (m := m)] at ih ⊢
    simp at ih
    cases automatic : head.automatic <;>
      simp [List.filterMapM_cons, automatic, ih]

/-- Replacing owner handles does not change any comparison effect, projection,
delivery judgment or ordering in the actual graph-construction pass. -/
theorem projectedMatchesWithM_mapOwner [Monad m] [LawfulMonad m]
    (replace : α → β) (interpret : β → OutcomeEdge) (ownerWork : β → Value)
    (sameOutcome : β → Value → m Bool) (hits : List (Match α)) :
    projectedMatchesWithM interpret ownerWork sameOutcome (hits.map (Match.mapOwner replace)) =
      projectedMatchesWithM (interpret ∘ replace) (ownerWork ∘ replace)
        (fun owner value => sameOutcome (replace owner) value) hits := by
  unfold projectedMatchesWithM
  rw [MatchRetention.filterMapM_mapInput]
  congr 1
  funext matched
  simp only [Match.projectWithM_mapOwner, bind_map_left, Match.ProjectedOwner.resolve_map]
  rfl

theorem projectedMatchesWithM_reference [Monad m] [LawfulMonad m]
    (interpret : α → OutcomeEdge) (hits : List (Match α)) :
    projectedMatchesWithM (m := m) interpret (fun owner => (interpret owner).work)
      (fun owner value => pure (value == (interpret owner).outcome)) hits =
      pure (projectedMatches (hits.map (Match.mapOwner interpret))) := by
  have mapped := projectedMatchesWithM_mapOwner (m := m) interpret id (·.work)
    (fun edge value => pure (value == edge.outcome)) hits
  exact mapped.symm.trans (projectedMatchesWithM_resident _)

theorem graphFromProjections_reference (base : WorkGraph) (hits : List Match) :
    graphFromProjections base (projectedMatches hits) = projectMatches base hits := by
  have rows (initial : List OutcomeEdge) :
      (projectedMatches hits).foldl (fun current row =>
        if current.any (fun existing => existing.relation == row.edge.relation) then current
        else current ++ [row.edge]) initial =
      hits.foldl (fun current matched =>
        if !matched.automatic then current else
          let edge := matched.projectedEdge
          if current.any (fun existing => existing.relation == edge.relation) then current
          else current ++ [edge]) initial := by
    induction hits generalizing initial with
    | nil => rfl
    | cons head tail ih =>
      simp only [projectedMatches] at ih ⊢
      simp at ih
      cases automatic : head.automatic <;>
        simp [automatic, ih]
  exact congrArg (fun outcomes => {base with outcomes}) (rows base.outcomes)

theorem projectedMatches_admissions (hits : List Match) :
    (projectedMatches hits).map ProjectedMatch.admission = admissions hits := by
  induction hits with
  | nil => rfl
  | cons head tail ih =>
    simp only [projectedMatches, admissions] at ih ⊢
    simp at ih
    cases automatic : head.automatic <;>
      simp [Match.admission?, ProjectedMatch.admission, automatic, ih]

def demandedMatches (normalize : Normalizer)
    (corpus : Corpus) (view : RunView) (current : Value)
    (evidenceText : Option String) (semantic : SemanticNominations)
    (currentNative : Bool) (tasks : List Value)
    (policy : SourcePolicy := {}) : List Match :=
  tasks.flatMap fun task =>
    match atomText? task with
    | some text => findIn normalize view.quotient corpus task text
        (if task == current then evidenceText else none)
        (if task == current then semantic else {})
        (task == current && currentNative) policy
    | none => []

/--
A run-local continuation child is the result of a Match already accumulated in
this saturation. Re-matching that synthetic child would let advisory overlap
re-enter as a smaller Demand and incorrectly promote itself to completed Work.
Only the root or Demand newly exposed by the authoritative graph is matchable.
-/
def freshDemand (current : Value) (runAll : List AllEdge) (task : Value) : Bool :=
  task == current || runAll.all fun edge => !edge.children.contains task

theorem continuation_child_is_not_fresh {current child : Value}
    {runAll : List AllEdge} {edge : AllEdge}
    (edgeMember : edge ∈ runAll) (childMember : child ∈ edge.children)
    (different : child ≠ current) :
    freshDemand current runAll child = false := by
  unfold freshDemand
  rw [show (child == current) = false by simpa using different]
  simp only [Bool.false_or]
  apply List.all_eq_false.mpr
  exact ⟨edge, edgeMember, by simp [childMember]⟩

def newLocalUnions (view : RunView) (inquiry : Value)
    (hits : List (Match α)) : List UnionEdge :=
  extendLocalUnions view inquiry [] hits

theorem newLocalUnions_reference (view : RunView) (inquiry : Value)
    (hits : List (Match α)) :
    newLocalUnions view inquiry hits =
      distinctLocalUnions (hits.filterMap (localUnion? view.quotient inquiry)) := rfl

theorem newLocalUnions_incremental (view : RunView) (inquiry : Value)
    (before after : List (Match α)) :
    newLocalUnions view inquiry (before ++ after) =
      extendLocalUnions view inquiry (newLocalUnions view inquiry before) after := by
  exact extendLocalUnions_append view inquiry [] before after

theorem newLocalUnions_mapOwner (interpret : α → β) (view : RunView) (inquiry : Value)
    (hits : List (Match α)) :
    newLocalUnions view inquiry (hits.map (Match.mapOwner interpret)) = newLocalUnions view inquiry hits := by
  simp only [newLocalUnions, extendLocalUnions, List.filterMap_map]
  have same : localUnion? view.quotient inquiry ∘ Match.mapOwner interpret =
      localUnion? view.quotient inquiry := by
    funext matched
    exact localUnion_mapOwner interpret view.quotient inquiry matched
  rw [same]

def rootContinuation? (graph : WorkGraph) (equality : Equality)
    (current : Value) (currentText : String) (hits : List (Match α)) : Option AllEdge := do
  if !(graph.decompositionsFor equality current).isEmpty then none else
  continuation? current currentText (hits.filter fun matched =>
    matched.demand == current && matched.automatic)

theorem rootContinuation_mapOwner (interpret : α → β) (graph : WorkGraph) (equality : Equality)
    (current : Value) (currentText : String) (hits : List (Match α)) :
    rootContinuation? graph equality current currentText (hits.map (Match.mapOwner interpret)) =
      rootContinuation? graph equality current currentText hits := by
  simp only [rootContinuation?, List.filter_map, continuation_mapOwner]
  rfl

/-- Match fragments refine one external continuation; they cannot create independent plans. -/
theorem rootContinuation_parent {graph : WorkGraph} {equality : Equality}
    {current : Value} {currentText : String} {hits : List Match} {edge : AllEdge}
    (created : rootContinuation? graph equality current currentText hits = some edge) :
    edge.parent = current := by
  simp only [rootContinuation?] at created
  split at created <;> try contradiction
  next => exact continuation_parent created

def addContinuations (previous proposed : List AllEdge) : List AllEdge :=
  proposed.foldl (fun accepted edge =>
    if accepted.any (fun existing => existing.relation == edge.relation) then accepted
    else accepted ++ [edge]) previous

/-- With no admitted matches or base decomposition, the first discovery
request is the current root, unless it is already a synthetic remainder. -/
def initialTasks (currentText : String) : List Value :=
  [Value.text currentText].filter (fun task => !HandoffRemainder.isValue task)

/-- The checked matches remain bound to one gate throughout saturation. -/
structure DiscoveryState (gate : SourcePolicy α) where
  passes : Nat := 0
  localUnions : List UnionEdge := []
  runAll : List AllEdge := []
  accumulated : gate.Checked

/-- Graph, admissions and optional indexed selection belong to one assembled
pass. Each callback captures the owners and rows of that frame. -/
structure DiscoveryGraph (m : Type → Type) where
  graph : WorkGraph
  projected : List ProjectedMatch
  frontier : Option (RunView → Value → m (List Value)) := none
  extract : Option (RunView → Value → m Extraction) := none

/-- Projection and graph assembly are one effectful boundary. Reference
adapters can compare saved owners before resolving the retained graph. -/
def assembleProjectionsM [Monad m]
    (project : List (Match α) → m (List ProjectedMatch))
    (base : WorkGraph) (hits : List (Match α)) :
    m (DiscoveryGraph m) := do
  let rows ← project hits
  pure {graph := graphFromProjections base rows, projected := rows}

/-- One production saturation step. The continuation owns the iteration
budget; a stable positive result does not need to enumerate the corpus merely
to calculate a bound for iterations that will never execute. -/
def discoveryStepCoreM [Monad m]
    (sameOwner : α → α → m Bool) (inquiry : Value)
    (currentText : String) (enableLocalUnion : Bool) (gate : SourcePolicy α)
    (assemble : List AllEdge → List (Match α) → m frame)
    (makeView : frame → List UnionEdge → List AllEdge → Option RunView)
    (graphOf : frame → WorkGraph)
    (demand : frame → RunView → Value → m (List Value))
    (findMatches : RunView → List Value → m (List (Match α)))
    (finish : frame → RunView → Value → Nat → gate.Checked → m β)
    (resume : DiscoveryState gate → m (Option β))
    (state : DiscoveryState gate) :
    m (Option β) :=
  let current := Value.text currentText
  let ⟨passes, localUnions, runAll, accumulated⟩ := state
  do
    let frame ← assemble runAll accumulated.hits
    let graph := graphOf frame
    let some view := makeView frame localUnions runAll |
      pure none
    let demanded ← demand frame view current
    let matchable := demanded.filter fun task =>
      !HandoffRemainder.isValue task && freshDemand current runAll task
    let passHits ← findMatches view matchable
    /-
    Retrieval-only mode keeps the identical candidate and graph projection
    lanes, but grants neither equality nor work erasure. Marking every hit
    retrieved makes that causal boundary explicit in the existing judgment.
    -/
    let checked := gate.checkPass enableLocalUnion passHits
    let accumulated ← accumulated.mergeWithM sameOwner checked
    let proposed := if enableLocalUnion then
      newLocalUnions view inquiry checked.hits else []
    if !proposed.isEmpty then
      resume ⟨passes + 1, localUnions ++ proposed, runAll, accumulated⟩
    else
      let proposedAll := (rootContinuation? graph view.quotient.toEquality
          current currentText accumulated.hits).toList
      /-
      Only an All that connects another Work subtree can expose new Demand.
      The remainder-only frame is installed in the final view without
      feeding its synthetic open leaf back into the same matcher run.
      -/
      let bridges := proposedAll.filter (fun edge => edge.children.length > 1)
      let nextRunAll := addContinuations runAll bridges
      let newAll := nextRunAll.length != runAll.length
      if newAll then
        resume ⟨passes + 1, localUnions, nextRunAll, accumulated⟩
      else
        let finalRunAll := addContinuations runAll proposedAll
        let finalFrame ← assemble finalRunAll accumulated.hits
        let some finalView := makeView finalFrame localUnions finalRunAll | pure none
        some <$> finish finalFrame finalView current passes accumulated

/-- The resident adapter interprets owners only at its result boundary. The
same saturation kernel can keep checked source handles through discovery. -/
def discoveryStepResultWithM [Monad m] (interpret : α → OutcomeEdge)
    (sameOwner : α → α → m Bool) (inquiry : Value)
    (storedValues : List Value) (persistent : List UnionEdge)
    (base : WorkGraph) (currentText : String)
    (enableLocalUnion : Bool) (sourcePolicy : SourcePolicy)
    (findMatches : RunView → List Value → m (List (Match α)))
    (sameOutcome : α → Value → m Bool)
    (admissionPolicy : {gate : SourcePolicy α // gate = sourcePolicy.pullback interpret})
    (finish : DiscoveryGraph m → Discovery → m β)
    (resume : DiscoveryState admissionPolicy.val → m (Option β))
    (state : DiscoveryState admissionPolicy.val)
    (project : List (Match α) → m (List ProjectedMatch) :=
      projectedMatchesWithM interpret (fun owner => (interpret owner).work) sameOutcome)
    (frontier : RunView → OutcomePolicy → Value → List Value := RunView.demandWith)
    (makeView : WorkGraph → List Value → List UnionEdge → List UnionEdge → Option RunView := RunView.make?)
    (assemble : WorkGraph → List (Match α) → m (DiscoveryGraph m) :=
      assembleProjectionsM project) : m (Option β) :=
  let roots (localUnions : List UnionEdge) (runAll : List AllEdge) :=
    Value.text currentText :: storedValues ++ localUnions.flatMap (fun edge =>
      [edge.left, edge.right]) ++ runAll.map (·.relation)
  discoveryStepCoreM sameOwner inquiry currentText enableLocalUnion admissionPolicy.val
    (fun runAll hits => assemble {base with all := runAll ++ base.all} hits)
    (fun frame unions all => makeView frame.graph (roots unions all) persistent unions)
    (·.graph)
    (fun frame view current => match frame.frontier with
      | some demand => demand view current
      | none => pure (frontier view
          (OutcomePolicy.admitted (frame.projected.map ProjectedMatch.admission)) current))
    findMatches
    (fun frame view current passes accumulated => finish frame {
      view, current, passes, sourcePolicy
      hits := accumulated.hits.map (Match.mapOwner interpret)
      sources := sourcePolicy.valid_mapOwner interpret accumulated.hits (by
        exact Eq.mp (congrArg (fun gate : SourcePolicy α => gate.Valid accumulated.hits)
          admissionPolicy.property) accumulated.valid) }) resume state

/-- Resident callers use the same saturation step and return its discovery.
Indexed callers can consume the final frame before it leaves scope. -/
def discoveryStepWithM [Monad m] (interpret : α → OutcomeEdge)
    (sameOwner : α → α → m Bool) (inquiry : Value)
    (storedValues : List Value) (persistent : List UnionEdge)
    (base : WorkGraph) (currentText : String)
    (enableLocalUnion : Bool) (sourcePolicy : SourcePolicy)
    (findMatches : RunView → List Value → m (List (Match α)))
    (sameOutcome : α → Value → m Bool)
    (admissionPolicy : {gate : SourcePolicy α // gate = sourcePolicy.pullback interpret})
    (resume : DiscoveryState admissionPolicy.val → m (Option Discovery))
    (state : DiscoveryState admissionPolicy.val)
    (project : List (Match α) → m (List ProjectedMatch) :=
      projectedMatchesWithM interpret (fun owner => (interpret owner).work) sameOutcome)
    (frontier : RunView → OutcomePolicy → Value → List Value := RunView.demandWith)
    (makeView : WorkGraph → List Value → List UnionEdge → List UnionEdge → Option RunView := RunView.make?)
    (assemble : WorkGraph → List (Match α) → m (DiscoveryGraph m) :=
      assembleProjectionsM project) : m (Option Discovery) :=
  discoveryStepResultWithM interpret sameOwner inquiry storedValues persistent base currentText
    enableLocalUnion sourcePolicy findMatches sameOutcome admissionPolicy
    (fun _ discovery => pure discovery) resume state project frontier makeView assemble

/-- The original exact bound, excluding the first step. Its computation is
deferred, not approximated, capped, or changed to a different stopping rule. -/
def discoveryRemainingFuel (storedValues : List Value) (outcomeCount : Nat)
    (currentText : String) : Nat :=
  let semanticBound := (Value.text currentText :: storedValues).flatMap Value.semanticNodes
    |> hashDistinct |>.length
  (semanticBound + 1) * (outcomeCount + 1)

/-- Candidate discovery, source checks, projection and Extract execute the
same step for resident and indexed owners. The full semantic-node walk for
the remaining fuel occurs only after an actual continuation request. -/
def discoverOwnersWithM [Monad m] (interpret : α → OutcomeEdge)
    (sameOwner : α → α → m Bool) (inquiry : Value)
    (storedValues : List Value) (persistent : List UnionEdge)
    (base : WorkGraph) (currentText : String)
    (enableLocalUnion : Bool) (sourcePolicy : SourcePolicy)
    (findMatches : RunView → List Value → m (List (Match α)))
    (sameOutcome : α → Value → m Bool :=
      fun owner value => pure (value == (interpret owner).outcome))
    (admissionPolicy : {gate : SourcePolicy α // gate = sourcePolicy.pullback interpret} :=
      ⟨sourcePolicy.pullback interpret, rfl⟩)
    (project : List (Match α) → m (List ProjectedMatch) :=
      projectedMatchesWithM interpret (fun owner => (interpret owner).work) sameOutcome)
    (makeView : WorkGraph → List Value → List UnionEdge → List UnionEdge → Option RunView := RunView.make?)
    (assemble : WorkGraph → List (Match α) → m (DiscoveryGraph m) :=
      assembleProjectionsM project) :
    m (Option Discovery) :=
  let admitted := { base with all := base.all.filter sourcePolicy.acceptsAll }
  DeferredIteration.start none
    (fun resume state => discoveryStepWithM interpret sameOwner inquiry storedValues persistent admitted currentText
      enableLocalUnion sourcePolicy findMatches sameOutcome admissionPolicy resume state project
        (makeView := makeView) (assemble := assemble))
    (fun _ => pure (discoveryRemainingFuel storedValues base.outcomes.length currentText))
    {accumulated := admissionPolicy.val.check []}

/-- The final consumer runs once, after saturation reaches its fixed point,
and receives that exact frame. Failure is propagated without a second solver. -/
def discoverResultOwnersWithM [Monad m] (interpret : α → OutcomeEdge)
    (sameOwner : α → α → m Bool) (inquiry : Value)
    (storedValues : List Value) (persistent : List UnionEdge)
    (base : WorkGraph) (currentText : String)
    (enableLocalUnion : Bool) (sourcePolicy : SourcePolicy)
    (findMatches : RunView → List Value → m (List (Match α)))
    (finish : DiscoveryGraph m → Discovery → m β)
    (sameOutcome : α → Value → m Bool :=
      fun owner value => pure (value == (interpret owner).outcome))
    (admissionPolicy : {gate : SourcePolicy α // gate = sourcePolicy.pullback interpret} :=
      ⟨sourcePolicy.pullback interpret, rfl⟩)
    (project : List (Match α) → m (List ProjectedMatch) :=
      projectedMatchesWithM interpret (fun owner => (interpret owner).work) sameOutcome)
    (makeView : WorkGraph → List Value → List UnionEdge → List UnionEdge → Option RunView := RunView.make?)
    (assemble : WorkGraph → List (Match α) → m (DiscoveryGraph m) :=
      assembleProjectionsM project)
    (remainingFuel : _root_.Unit → m Nat :=
      fun _ => pure (discoveryRemainingFuel storedValues base.outcomes.length currentText)) : m (Option β) :=
  let admitted := { base with all := base.all.filter sourcePolicy.acceptsAll }
  DeferredIteration.start none
    (fun resume state => discoveryStepResultWithM interpret sameOwner inquiry storedValues persistent
      admitted currentText enableLocalUnion sourcePolicy findMatches sameOutcome admissionPolicy
        finish resume state project (makeView := makeView) (assemble := assemble))
    (fun _ => remainingFuel ())
    {accumulated := admissionPolicy.val.check []}

/-- Replacing the deferred bound reader by an exact reference computation
changes neither saturation nor its final consumer, for arbitrary effects. -/
theorem discoverResultOwnersWithM_fuel [Monad m] (interpret : α → OutcomeEdge)
    (sameOwner : α → α → m Bool) (inquiry : Value)
    (storedValues : List Value) (persistent : List UnionEdge)
    (base : WorkGraph) (currentText : String) (enableLocalUnion : Bool)
    (sourcePolicy : SourcePolicy) (findMatches : RunView → List Value → m (List (Match α)))
    (finish : DiscoveryGraph m → Discovery → m β) (sameOutcome : α → Value → m Bool)
    (admissionPolicy : {gate : SourcePolicy α // gate = sourcePolicy.pullback interpret})
    (project : List (Match α) → m (List ProjectedMatch))
    (makeView : WorkGraph → List Value → List UnionEdge → List UnionEdge → Option RunView)
    (assemble : WorkGraph → List (Match α) → m (DiscoveryGraph m))
    (remainingFuel : _root_.Unit → m Nat)
    (exact : ∀ request, remainingFuel request =
      pure (discoveryRemainingFuel storedValues base.outcomes.length currentText)) :
    discoverResultOwnersWithM interpret sameOwner inquiry storedValues persistent base currentText
      enableLocalUnion sourcePolicy findMatches finish sameOutcome admissionPolicy project makeView assemble remainingFuel =
    discoverResultOwnersWithM interpret sameOwner inquiry storedValues persistent base currentText
      enableLocalUnion sourcePolicy findMatches finish sameOutcome admissionPolicy project makeView assemble := by
  have same : remainingFuel = fun _ =>
      pure (discoveryRemainingFuel storedValues base.outcomes.length currentText) := funext exact
  rw [same]

theorem discoverResultOwnersWithM_identity [Monad m] (interpret : α → OutcomeEdge)
    (sameOwner : α → α → m Bool) (inquiry : Value)
    (storedValues : List Value) (persistent : List UnionEdge)
    (base : WorkGraph) (currentText : String) (enableLocalUnion : Bool)
    (sourcePolicy : SourcePolicy) (findMatches : RunView → List Value → m (List (Match α)))
    (sameOutcome : α → Value → m Bool)
    (admissionPolicy : {gate : SourcePolicy α // gate = sourcePolicy.pullback interpret})
    (project : List (Match α) → m (List ProjectedMatch))
    (makeView : WorkGraph → List Value → List UnionEdge → List UnionEdge → Option RunView)
    (assemble : WorkGraph → List (Match α) → m (DiscoveryGraph m)) :
    discoverResultOwnersWithM interpret sameOwner inquiry storedValues persistent base currentText
      enableLocalUnion sourcePolicy findMatches (fun _ discovery => pure discovery)
      sameOutcome admissionPolicy project makeView assemble =
    discoverOwnersWithM interpret sameOwner inquiry storedValues persistent base currentText
      enableLocalUnion sourcePolicy findMatches sameOutcome admissionPolicy project makeView assemble := rfl

/-- A projection adapter changes no saturation, selection or source-policy
decision when its per-pass rows agree. The memo adapter establishes that row
refinement from complete input keys and its maintained cache invariant. -/
theorem discoverOwnersWithM_projector [Monad m]
    (interpret : α → OutcomeEdge) (sameOwner : α → α → m Bool) (inquiry : Value)
    (storedValues : List Value) (persistent : List UnionEdge) (base : WorkGraph)
    (currentText : String) (enableLocalUnion : Bool) (sourcePolicy : SourcePolicy)
    (findMatches : RunView → List Value → m (List (Match α)))
    (sameOutcome : α → Value → m Bool)
    (admissionPolicy : {gate : SourcePolicy α // gate = sourcePolicy.pullback interpret})
    (project : List (Match α) → m (List ProjectedMatch))
    (exact : ∀ hits, project hits = projectedMatchesWithM interpret
      (fun owner => (interpret owner).work) sameOutcome hits) :
    discoverOwnersWithM interpret sameOwner inquiry storedValues persistent base currentText
      enableLocalUnion sourcePolicy findMatches sameOutcome admissionPolicy project =
    discoverOwnersWithM interpret sameOwner inquiry storedValues persistent base currentText
      enableLocalUnion sourcePolicy findMatches sameOutcome admissionPolicy := by
  have same := funext exact
  rw [same]

/-- The complete ordered monadic computation equals eager bounded saturation,
for every matcher, source gate, persistent Union set and starting corpus. -/
theorem discoverOwnersWithM_eager [Monad m] [LawfulMonad m]
    (interpret : α → OutcomeEdge) (sameOwner : α → α → m Bool) (inquiry : Value)
    (storedValues : List Value) (persistent : List UnionEdge) (base : WorkGraph)
    (currentText : String) (enableLocalUnion : Bool) (sourcePolicy : SourcePolicy)
    (findMatches : RunView → List Value → m (List (Match α)))
    (sameOutcome : α → Value → m Bool)
    (admissionPolicy : {gate : SourcePolicy α // gate = sourcePolicy.pullback interpret}) :
    discoverOwnersWithM interpret sameOwner inquiry storedValues persistent base currentText
      enableLocalUnion sourcePolicy findMatches sameOutcome admissionPolicy =
      DeferredIteration.run none
        (discoveryStepWithM interpret sameOwner inquiry storedValues persistent
          {base with all := base.all.filter sourcePolicy.acceptsAll} currentText
          enableLocalUnion sourcePolicy findMatches sameOutcome admissionPolicy)
        (discoveryRemainingFuel storedValues base.outcomes.length currentText + 1)
        {accumulated := admissionPolicy.val.check []} := by
  unfold discoverOwnersWithM
  exact DeferredIteration.start_reference ..

/-- The cached gate changes the cost of source checks, not discovery's result
or monadic effects. Its equality witness is obtained from per-owner decisions,
not from an assumption that the completed discoveries happen to agree. -/
theorem discoverOwnersWithM_admissionPolicy [Monad m] (interpret : α → OutcomeEdge)
    (sameOwner : α → α → m Bool) (inquiry : Value)
    (storedValues : List Value) (persistent : List UnionEdge)
    (base : WorkGraph) (currentText : String) (enableLocalUnion : Bool)
    (sourcePolicy : SourcePolicy) (findMatches : RunView → List Value → m (List (Match α)))
    (sameOutcome : α → Value → m Bool)
    (admissionPolicy : {gate : SourcePolicy α // gate = sourcePolicy.pullback interpret}) :
    discoverOwnersWithM interpret sameOwner inquiry storedValues persistent base currentText
      enableLocalUnion sourcePolicy findMatches sameOutcome admissionPolicy =
    discoverOwnersWithM interpret sameOwner inquiry storedValues persistent base currentText
      enableLocalUnion sourcePolicy findMatches sameOutcome := by
  have same : admissionPolicy = ⟨sourcePolicy.pullback interpret, rfl⟩ :=
    Subtype.ext admissionPolicy.property
  rw [same]

/-- The resident adapter executes the same saturation and accumulation as
reference owners. Its comparison needs no IO or alternate completion rule. -/
def discoverWithM [Monad m] (inquiry : Value)
    (storedValues : List Value) (persistent : List UnionEdge)
    (base : WorkGraph) (currentText : String)
    (enableLocalUnion : Bool) (sourcePolicy : SourcePolicy)
    (findMatches : RunView → List Value → m (List Match)) : m (Option Discovery) :=
  discoverOwnersWithM id (fun a b => pure (a.relation == b.relation)) inquiry
    storedValues persistent base currentText enableLocalUnion sourcePolicy findMatches

def discoverIn? (normalize : Normalizer) (inquiry : Value)
    (storedValues : List Value) (persistent : List UnionEdge)
    (base : WorkGraph) (corpus : Corpus) (currentText : String)
    (evidenceText : Option String := none)
    (semantic : SemanticNominations := {})
    (enableLocalUnion : Bool := true)
    (currentNative : Bool := false)
    (sourcePolicy : SourcePolicy := {}) : Option Discovery :=
  (discoverWithM (m := Id) inquiry storedValues persistent base currentText
    enableLocalUnion sourcePolicy fun view tasks => pure
      (demandedMatches normalize corpus view (.text currentText)
        evidenceText semantic currentNative tasks sourcePolicy)).run

/-- Adapter substitution cannot change a discovery when it returns the
same ordered matches for every requested view and demand. Indexed adapter
tests establish this against the resident matcher using the saved corpus
statistics, including candidates that are not nominated by this request. -/
theorem discoverWithM_adapter [Monad m] (inquiry : Value)
    (storedValues : List Value) (persistent : List UnionEdge)
    (base : WorkGraph) (currentText : String) (localUnion : Bool) (policy : SourcePolicy)
    (first second : RunView → List Value → m (List Match))
    (exact : ∀ view tasks, first view tasks = second view tasks) :
    discoverWithM inquiry storedValues persistent base currentText localUnion policy first =
      discoverWithM inquiry storedValues persistent base currentText localUnion policy second := by
  have same : first = second := by funext view tasks; exact exact view tasks
  rw [same]

/-- Convenience boundary for callers without a reusable daemon-side corpus. -/
def discover? (normalize : Normalizer) (inquiry : Value)
    (storedValues : List Value) (persistent : List UnionEdge)
    (currentText : String) : Option Discovery :=
  let base := WorkGraph.fromValues storedValues
  discoverIn? normalize inquiry storedValues persistent base
    (Corpus.build normalize base) currentText none {}

def extraction (discovery : Discovery) : Extraction :=
  discovery.view.extractWith discovery.policy discovery.current

theorem completed_match_is_forward_and_reusable {matched : Match}
    (completed : matched.judgment.delivery = .completed) :
    matched.judgment.direction = .pastWorkInsideCurrentDemand ∧
      matched.judgment.reusableOutcome = true :=
  ApplicabilityJudgment.completed_only_for_forward_reusable completed

theorem completed_match_has_local_subwork {matched : Match}
    (completed : matched.judgment.delivery = .completed) :
    matched.work.fragmentIdentity = true ∧ matched.work.subwork = true ∧
      ((matched.work.pastWholeWork = true ∧
          matched.work.priorInDemand.complete = true) ∨
        (matched.groundedOutcomeFragment = true ∧
          (matched.work.priorInDemand.complete = true ∨
            matched.work.demandInPrior.complete = true))) ∧
      (matched.projectedEdge = matched.edge ∨
        matched.edge.relation ∈ matched.projectedEdge.observations) := by
  unfold Match.judgment at completed
  split at completed
  · simp [ApplicabilityJudgment.delivery] at completed
  · unfold Match.workJudgment at completed
    have reusable := fragment_completion_requires_local_identity _ _ _ _ _ _ completed
    exact ⟨reusable.1, reusable.2.1, reusable.2.2,
      Match.projectedEdge_has_owner_provenance matched⟩

/--
End-to-end connection theorem: every Work erased by Matcher→Extract comes from
an automatic Match over an existing Outcome owner and passed the forward,
reusable applicability gate. Candidate similarity alone is insufficient.
-/
theorem extraction_completed_has_match {discovery : Discovery} {demand : Value}
    {edge : OutcomeEdge}
    (used : (demand, edge) ∈
      (extraction discovery).selection.completedUses) :
    ∃ matched ∈ discovery.hits,
      matched.automatic = true ∧ matched.projectionWork = demand ∧
      matched.projectedEdge.relation = edge.relation ∧
      matched.judgment.direction = .pastWorkInsideCurrentDemand ∧
      matched.judgment.reusableOutcome = true ∧
      matched.work.fragmentIdentity = true ∧
      matched.work.subwork = true ∧
      ((matched.work.pastWholeWork = true ∧
          matched.work.priorInDemand.complete = true) ∨
        (matched.groundedOutcomeFragment = true ∧
          (matched.work.priorInDemand.complete = true ∨
            matched.work.demandInPrior.complete = true))) ∧
      (matched.projectedEdge = matched.edge ∨
        matched.edge.relation ∈ matched.projectedEdge.observations) ∧
      edge.outcome ∈ (extraction discovery).priorOutcomes := by
  have valid := Extract.runCertified_sound discovery.view.graph
    discovery.view.quotient.toEquality discovery.policy discovery.current
  have sound := Selection.completedUse_sound valid used
  obtain ⟨admission, member, demandEq, relationEq, delivered⟩ :=
    OutcomePolicy.admitted_delivery_witness sound.2.2 (by decide)
  obtain ⟨matched, hit, automatic, matchDemand, matchRelation, matchJudgment⟩ :=
    admission_has_automatic_match member
  have completed : matched.judgment.delivery = .completed := by
    rw [← matchJudgment, delivered]
  have applicable := completed_match_is_forward_and_reusable completed
  have grounded := completed_match_has_local_subwork completed
  exact ⟨matched, hit, automatic, matchDemand.symm.trans demandEq,
    matchRelation.symm.trans relationEq, applicable.1, applicable.2,
    grounded.1, grounded.2.1, grounded.2.2.1, grounded.2.2.2,
    (extraction discovery).prior_visible _
      (Selection.completedUse_outcome_is_prior used)⟩

/-- Completion in the final saturated graph retains the source check of its
durable owner. A path check on only the first retrieval pass is insufficient. -/
theorem extraction_completed_has_certified_source {discovery : Discovery} {demand : Value}
    {edge : OutcomeEdge}
    (used : (demand, edge) ∈ (extraction discovery).selection.completedUses) :
    ∃ matched ∈ discovery.hits,
      matched.projectedEdge.relation = edge.relation ∧
      discovery.sourcePolicy.accepts matched.edge = true ∧
      discovery.sourcePolicy.certifies matched.edge = true := by
  obtain ⟨matched, member, _, _, relation, _, reusable, _⟩ :=
    extraction_completed_has_match used
  have valid := discovery.sources matched member
  refine ⟨matched, member, relation, valid.1, ?_⟩
  cases certified : discovery.sourcePolicy.certifies matched.edge with
  | true => rfl
  | false =>
      have retrieved := valid.2 certified
      simp [Match.judgment, retrieved] at reusable

/-- Advisory delivery is likewise selected Match data, never free-floating retrieval. -/
theorem extraction_advisory_has_match {discovery : Discovery} {demand : Value}
    {edge : OutcomeEdge}
    (used : (demand, edge) ∈
      (extraction discovery).selection.advisoryUses) :
    ∃ matched ∈ discovery.hits,
      matched.automatic = true ∧ matched.projectionWork = demand ∧
      matched.projectedEdge.relation = edge.relation ∧
      matched.judgment.delivery = .advisory := by
  have valid := Extract.runCertified_sound discovery.view.graph
    discovery.view.quotient.toEquality discovery.policy discovery.current
  have sound := Selection.advisoryUse_sound valid used
  obtain ⟨admission, member, demandEq, relationEq, delivered⟩ :=
    OutcomePolicy.admitted_delivery_witness sound.2.2 (by decide)
  obtain ⟨matched, hit, automatic, matchDemand, matchRelation, matchJudgment⟩ :=
    admission_has_automatic_match member
  exact ⟨matched, hit, automatic, matchDemand.symm.trans demandEq,
    matchRelation.symm.trans relationEq, matchJudgment ▸ delivered⟩

end Eggshell.Matcher

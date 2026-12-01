module
public import Eggshell.Matcher
public import Eggshell.WorkQuotient
@[expose] public section
namespace Eggshell.Matcher.WorkOnly
open QuotientBuilder.AtomQuotient
open LogicalText

theorem compiled_atoms (normalize : Normalizer) (text : String) (native : Bool)
    (pattern : WorkPattern) (member : pattern ∈ compileWorkPatterns normalize text native) :
    isAtom pattern.value = true := by
  simp only [compileWorkPatterns] at member
  split at member
  · have same := List.mem_singleton.mp member
    subst pattern
    rfl
  · split at member
    · have same := List.mem_singleton.mp member
      subst pattern
      rfl
    · rcases List.mem_cons.mp member with same | remaining
      · subst pattern; rfl
      · obtain ⟨text, _, rfl⟩ := List.mem_map.mp remaining
        rfl

theorem comparison_atoms (patterns : List WorkPattern)
    (atoms : ∀ pattern ∈ patterns, isAtom pattern.value = true)
    (pattern : WorkPattern) (member : pattern ∈ comparisonPatterns patterns) :
    isAtom pattern.value = true := by
  dsimp only [comparisonPatterns] at member
  split at member
  · exact atoms pattern member
  · exact atoms pattern (List.mem_filter.mp member).1

theorem pairs_atoms (subject : WorkSubject) (same : Value → Value → Bool)
    (current : Value) (currentAtom : isAtom current = true) (pattern : Pattern)
    (patterns : List WorkPattern) (atoms : ∀ item ∈ patterns, isAtom item.value = true)
    (related : Bool) (pair : PatternPair)
    (member : pair ∈ subject.pairs same current pattern patterns related) :
    isAtom pair.currentValue = true := by
  simp only [WorkSubject.pairs, List.mem_append] at member
  rcases member with retrieved | intrinsic
  · cases related <;> simp only [Bool.false_eq_true, ↓reduceIte, List.not_mem_nil, List.mem_singleton] at retrieved
    subst pair
    exact currentAtom
  · unfold WorkSubject.intrinsicPairs at intrinsic
    split at intrinsic
    · have equal := List.mem_singleton.mp intrinsic
      subst pair
      exact currentAtom
    · obtain ⟨past, _, present⟩ := List.mem_flatMap.mp intrinsic
      obtain ⟨selected, member, rfl⟩ := List.mem_map.mp present
      exact comparison_atoms patterns atoms selected member

theorem materialized_atom (source : LogicalText.T) (spans : List ByteSpan)
    (value : Value × ByteSpan) (found : materializeFragment source spans = some value) :
    isAtom value.1 = true := by
  simp only [materializeFragment, Option.bind_eq_bind, Option.bind_eq_some_iff] at found
  obtain ⟨sourceSpans, _, fragments, _, span, _, found⟩ := found
  split at found
  · contradiction
  · cases Option.some.inj found
    rfl

theorem fragment_atom (source : LogicalText.T) (spans : List ByteSpan) (fallback : Value)
    (atom : isAtom fallback = true) :
    isAtom (((materializeFragment source spans).map (·.1)).getD fallback) = true := by
  cases found : materializeFragment source spans with
  | none => exact atom
  | some value => exact materialized_atom source spans value found

theorem geometry_atoms (ceiling : Nat) (pair : PatternPair) (atom : isAtom pair.currentValue = true)
    (pastWeights currentWeights : List Nat) (geometry : WorkGeometry)
    (member : geometry ∈ workGeometry ceiling pair pastWeights currentWeights) :
    isAtom geometry.currentFragment = true := by
  unfold workGeometry at member
  obtain ⟨⟨prior, demand⟩, _, found⟩ := List.mem_filterMap.mp member
  dsimp only at found
  have assemble (pastSpans currentSpans : List ByteSpan)
      (result : (do
        let pastSpan ← envelope? pastSpans
        let currentSpan ← envelope? currentSpans
        pure ({
          priorInDemand := prior
          demandInPrior := demand
          currentFragment := if demand.coveredUnits.length = pair.current.logical.units.length then pair.currentValue
            else ((materializeFragment pair.current.logical currentSpans).map (·.1)).getD pair.currentValue
          pastFragment := if prior.coveredUnits.length = pair.past.logical.units.length then pair.pastValue
            else ((materializeFragment pair.past.logical pastSpans).map (·.1)).getD pair.pastValue
          currentSpan
          pastSpan} : WorkGeometry)) = some geometry) :
      isAtom geometry.currentFragment = true := by
    simp only [Option.bind_eq_bind, Option.bind_eq_some_iff] at result
    obtain ⟨pastSpan, _, currentSpan, _, same⟩ := result
    cases Option.some.inj same
    dsimp only
    split
    · exact atom
    · exact fragment_atom _ _ _ atom
  by_cases past : prior.complete = true
  · simp only [past, ↓reduceIte, Option.bind_eq_bind, Option.bind_some] at found
    exact assemble _ _ found
  · by_cases current : demand.complete = true
    · simp only [past, current, ↓reduceIte, Option.bind_eq_bind, Option.bind_some] at found
      exact assemble _ _ found
    · by_cases order : (prior.compareScore demand != .lt) = true
      all_goals
        simp only [past, current, order, ↓reduceIte, Option.bind_eq_bind, Option.bind_some] at found
        exact assemble _ _ found

def Agree [Monad m] (first second : Value → Value → m Bool) : Prop :=
  ∀ left, isAtom left = true → ∀ right, first left right = second left right

theorem finish_equal [Monad m] [LawfulMonad m] (first second : Value → Value → m Bool)
    (agree : Agree first second) (subwork pastWhole whole : Bool) (items : List WorkGeometry)
    (atoms : ∀ item ∈ items, isAtom item.currentFragment = true) :
    finishWorkM first subwork pastWhole whole items = finishWorkM second subwork pastWhole whole items := by
  induction items with
  | nil => rfl
  | cons head tail ih =>
    simp only [finishWorkM_cons, agree head.currentFragment (atoms head (by simp)) head.pastFragment,
      ih (fun item member => atoms item (by simp [member]))]

theorem pairs_equal [Monad m] [LawfulMonad m] (first second : Value → Value → m Bool)
    (agree : Agree first second) (whole subwork : Bool) (ceiling : Nat) (pastNative currentNative : Bool)
    (weights : Pattern → Bool → m (List Nat)) (pairs : List PatternPair)
    (atoms : ∀ pair ∈ pairs, isAtom pair.currentValue = true) :
    alignWorkPairsM first whole subwork ceiling pastNative currentNative weights pairs =
      alignWorkPairsM second whole subwork ceiling pastNative currentNative weights pairs := by
  induction pairs with
  | nil => rfl
  | cons head tail ih =>
    simp only [alignWorkPairsM_cons, ih (fun pair member => atoms pair (by simp [member]))]
    congr 1
    funext pastWeights
    congr 1
    funext currentWeights
    rw [finish_equal first second agree subwork head.pastWhole whole _
      (geometry_atoms ceiling head (atoms head (by simp)) pastWeights currentWeights)]

/-- The production effectful matcher asks equality only about the Atom root
and Atom fragments generated from the compiled current Work. All weight and
context effects retain their order; no final-answer agreement is assumed. -/
theorem match_equal [Monad m] [LawfulMonad m] (first second : Value → Value → m Bool)
    (agree : Agree first second) (ceiling : Nat) (subwork : Bool)
    (weights : Pattern → Bool → m (List Nat)) (subject : WorkSubject)
    (current : Value) (currentAtom : isAtom current = true) (pattern : Pattern)
    (patterns : List WorkPattern) (atoms : ∀ item ∈ patterns, isAtom item.value = true)
    (native related : Bool) :
    matchWorkM first ceiling subwork weights subject current pattern patterns native related =
      matchWorkM second ceiling subwork weights subject current pattern patterns native related := by
  simp only [matchWorkM, agree current currentAtom subject.value]
  congr 1
  funext whole
  exact pairs_equal first second agree whole subwork ceiling subject.native native weights _
    (pairs_atoms subject _ current currentAtom pattern patterns atoms related)

theorem owner_equal [Monad m] [LawfulMonad m] (normalize : Normalizer)
    (first second : Value → Value → m Bool) (agree : Agree first second)
    (ceiling : Nat) (subwork : Bool) (weights : Pattern → Bool → m (List Nat))
    (edge : α) (subject : WorkSubject) (current : Value) (atom : isAtom current = true)
    (text : String) (related native : Bool) (resolve : WorkAlignment → m (Option ContextAlignment)) :
    matchOwnerEffectsM normalize first ceiling subwork weights edge subject current text related native resolve =
      matchOwnerEffectsM normalize second ceiling subwork weights edge subject current text related native resolve := by
  simp only [matchOwnerEffectsM, match_equal first second agree ceiling subwork weights subject current atom
    (compile normalize text) (compileWorkPatterns normalize text native) (compiled_atoms normalize text native)]

end Eggshell.Matcher.WorkOnly

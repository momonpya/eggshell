module

public import Eggshell.DB.MemoryIndex
public import Eggshell.DB.IndexedEvidence
public import Eggshell.Matcher

@[expose] public section
namespace Eggshell.DB.IndexedWork
open Storage MemoryIndex Matcher

/-- The same corpus-wide novelty as Matcher.Corpus. Only the requested
term's persisted document frequency is needed; occurrence counts do not vote. -/
def unitWeight (population frequency : Nat) (term : String) : Nat :=
  if !Corpus.identifyingUnit term then 0 else population + 1 - Nat.min population frequency

theorem unitWeight_exact (corpus : Corpus) (term : String) :
    unitWeight corpus.population (corpus.frequencies.getD term 0) term =
      corpus.unitWeight term := rfl

/-- Reverse context observes only zero versus positive. Corpus novelty is
strictly positive for every identifying term, independent of its frequency. -/
def groundingWeight (term : String) : Nat := if Corpus.identifyingUnit term then 1 else 0

theorem groundingWeight_same_sign (corpus : Corpus) (term : String) :
    (groundingWeight term != 0) = (corpus.unitWeight term != 0) := by
  by_cases identifying : Corpus.identifyingUnit term = true
  · have bound := Nat.min_le_left corpus.population (corpus.frequencies.getD term 0)
    have positive : corpus.population + 1 - Nat.min corpus.population (corpus.frequencies.getD term 0) ≠ 0 := by
      exact Nat.ne_of_gt (Nat.sub_pos_of_lt (Nat.lt_succ_of_le bound))
    simp [groundingWeight, Corpus.unitWeight, identifying, positive]
  · simp [groundingWeight, Corpus.unitWeight, Bool.eq_false_iff.mpr identifying]

theorem grounding_reverse_exact (corpus : Corpus) (source : String) (evidence : Pattern)
    (occurs : String → Bool)
    (exact : ReverseContext.PresenceExact (LogicalText.build LogicalText.logicalNormalizer source).units
      evidence.surface occurs) :
    ReverseContext.fromPresence evidence occurs groundingWeight =
      reverseContext LogicalText.logicalNormalizer (fun unit => corpus.unitWeight unit.text) source evidence := by
  rw [ReverseContext.fromPresence_weight_sign evidence occurs groundingWeight corpus.unitWeight
    (fun term _ => groundingWeight_same_sign corpus term)]
  exact ReverseContext.fromPresence_exact _ _ _ _ _ exact

theorem weights_exact (corpus : Corpus) (pattern : Pattern) (native : Bool)
    (population : Nat) (frequencies : Std.HashMap String Nat)
    (populationExact : population = corpus.population)
    (frequencyExact : ∀ unit ∈ pattern.logical.units, Corpus.identifyingUnit unit.text = true →
      frequencies.getD unit.text 0 = corpus.frequencies.getD unit.text 0) :
    Corpus.informationWeightsWith
      (fun term => unitWeight population (frequencies.getD term 0) term) pattern native =
      corpus.informationWeights pattern native := by
  apply Corpus.informationWeights_congr
  intro unit member
  by_cases identifying : Corpus.identifyingUnit unit.text = true
  · rw [populationExact, frequencyExact unit member identifying]
    rfl
  · simp [unitWeight, Corpus.unitWeight, Bool.eq_false_iff.mpr identifying]

/-- Both present and absent frequency cells are dependencies. Population
is a dependency even if newly added documents contain none of these terms. -/
def populationPlan : Query.Plan String ObjectRef (Option ObjectRef) :=
  .read populationKey .done

def frequencyPlan (term : ObjectRef) : Query.Plan String ObjectRef (Option ObjectRef) :=
  .read (frequencyKey term) .done

theorem population_dependency (database : String → Option ObjectRef) :
    (Query.run database populationPlan).reads = [⟨populationKey, database populationKey⟩] := rfl

theorem frequency_dependency (database : String → Option ObjectRef) (term : ObjectRef) :
    (Query.run database (frequencyPlan term)).reads =
      [⟨frequencyKey term, database (frequencyKey term)⟩] := rfl

structure State where
  frequencies : Std.HashMap String Nat := {}
  reads : List (Query.Read String ObjectRef) := []

/-- Requested Work/context scoring retains negative frequency dependencies.
Reverse visibility uses the proved zero/positive rule instead. -/
def readWeight (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (population : Nat) (state : IO.Ref State) (term : String) : IO Nat := do
  if !Corpus.identifyingUnit term then return 0
  let cached ← state.get
  if let some frequency := cached.frequencies[term]? then
    return unitWeight population frequency term
  let ref ← IO.ofExcept (bytesReference store.blockBytes term.toUTF8)
  let result ← Query.runM (m := IO) getKey (frequencyPlan ref)
  if result.value.isSome then
    let _ ← store.verifyBytes term.toUTF8
    pure ()
  let frequency ← counter store result.value
  unless frequency ≤ population do
    throw (IO.userError "document frequency exceeds indexed population")
  state.modify fun value => {
    frequencies := value.frequencies.insert term frequency
    reads := result.reads.reverse ++ value.reads }
  pure (unitWeight population frequency term)

/-- Scoped to one immutable snapshot and one requested match. A repeated
term is decoded once across all clauses; dormant requests have no reader.
Non-identifying transport terms need no frequency IO, as their weight is zero. -/
def weights (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (population : Nat) (state : IO.Ref State) (pattern : Pattern) (native : Bool) : IO (List Nat) := do
  for unit in pattern.logical.units do
    let _ ← readWeight store getKey population state unit.text
  let frequencies := (← state.get).frequencies
  pure (Corpus.informationWeightsWith
    (fun term => unitWeight population (frequencies.getD term 0) term) pattern native)

structure Evaluation where
  hits : List WorkMatch
  /-- Corpus statistics only. The scoped equality reader owns its separate
  source/program dependencies; these may not be omitted from result reuse. -/
  reads : List (Query.Read String ObjectRef)

/-- Body-free Work matching through the production kernel. The caller
provides the established equality, subwork membership and native orientation;
this stage never guesses those authorities from a search hit. `getKey` must
read one immutable snapshot. The public Snapshot entry point ensures that.
Returned dependencies cover statistics, not admission or source validation.
Equality must stay bound to one admitted scope during the evaluation.
`m` may carry a typed pending state: an unresolved comparison aborts this
attempt without converting unknown equality to false or returning partial hits. -/
def evaluateWith [Monad m] [MonadLiftT IO m]
    (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (same : Value → Value → m Bool) (subwork : Bool) (subject : WorkSubject)
    (current : Value) (currentPattern : Pattern) (currentPatterns : List WorkPattern)
    (currentNative related : Bool) : m Evaluation := do
  let result ← Query.runM (m := IO) getKey populationPlan
  let population ← counter store result.value
  let state ← (show IO (IO.Ref State) from do IO.mkRef {reads := result.reads.reverse})
  let hits ← matchWorkM same (population + 1) subwork (fun pattern native =>
    liftM (weights store getKey population state pattern native))
    subject current currentPattern currentPatterns currentNative related
  pure ⟨hits, (← (show IO State from do state.get)).reads.reverse⟩

def evaluate [Monad m] [MonadLiftT IO m]
    (snapshot : Snapshot) (same : Value → Value → m Bool) (subwork : Bool)
    (subject : WorkSubject) (current : Value) (currentPattern : Pattern)
    (currentPatterns : List WorkPattern) (currentNative related : Bool) : m Evaluation :=
  evaluateWith snapshot.db.objects.store snapshot.get same subwork subject current currentPattern
    currentPatterns currentNative related

structure ResolvedMatch where
  aligned : WorkMatch
  context : IndexedEvidence.Result

structure ResolvedEvaluation where
  hits : List ResolvedMatch
  /-- These are statistics dependencies only. Candidate/provenance/equality
  admission is a separate authority and must also be validated for reuse. -/
  statisticReads : List (Query.Read String ObjectRef)

/-- One already admitted owner's Work and forward context share a snapshot's
weight reader; reverse context uses its proved sign-only specialization. The caller must supply that owner's compiled
Work and established equality/subwork/native/source authority. This boundary
does not invent those facts or convert unresolved projections into completed
matches. The Outcome remains an indexed reference throughout. -/
def evaluateResolvedWith [Monad m] [MonadLiftT IO m]
    (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (owner : ObjectRef) (same : Value → Value → m Bool) (subwork : Bool) (subject : WorkSubject)
    (current : Value) (currentText : String) (evidenceText : Option String)
    (currentNative related : Bool) (budget : Nat) : m ResolvedEvaluation := do
  let populationRead ← Query.runM (m := IO) getKey populationPlan
  let population ← counter store populationRead.value
  let state ← (show IO (IO.Ref State) from do IO.mkRef {reads := populationRead.reads.reverse})
  let currentPattern := compile LogicalText.logicalNormalizer currentText
  let currentPatterns := compileWorkPatterns LogicalText.logicalNormalizer currentText currentNative
  let aligned ← matchWorkM same (population + 1) subwork (fun pattern native =>
    liftM (weights store getKey population state pattern native))
    subject current currentPattern currentPatterns currentNative related
  let evidence := evidenceText.map (compile LogicalText.logicalNormalizer)
  let hits ← aligned.mapM fun hit => do
    let demand := (atomText? (hit.work.contextDemand current)).getD currentText
    let pattern := compile LogicalText.logicalNormalizer demand
    let contextWeights ← weights store getKey population state pattern currentNative
    let context ← IndexedEvidence.resolveWith store getKey owner pattern contextWeights subject.native
      budget evidence (fun term => pure (groundingWeight term))
    pure ({aligned := hit, context} : ResolvedMatch)
  pure ⟨hits, (← (show IO State from do state.get)).reads.reverse⟩

def evaluateResolved [Monad m] [MonadLiftT IO m]
    (snapshot : Snapshot) (owner : ObjectRef) (same : Value → Value → m Bool)
    (subwork : Bool) (subject : WorkSubject) (current : Value) (currentText : String)
    (evidenceText : Option String) (currentNative related : Bool) (budget : Nat) : m ResolvedEvaluation :=
  evaluateResolvedWith snapshot.db.objects.store snapshot.get owner same subwork subject current currentText
    evidenceText currentNative related budget

end Eggshell.DB.IndexedWork

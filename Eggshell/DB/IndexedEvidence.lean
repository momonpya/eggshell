module

public import Eggshell.DB.IndexedContext
public import Eggshell.DB.LineIndex
public import Eggshell.ReverseContext

@[expose] public section
namespace Eggshell.DB.IndexedEvidence
open Storage MemoryIndex LogicalText

inductive Result where
  | complete (alignment : Option Matcher.ContextAlignment)
  | overBudget

def fragment (text : String) : Option Value :=
  if text.trimAscii.isEmpty then none else some (.text text)

/-- Reuse exactly the main matcher's grounding rule after indexed occurrence
selection and source projection. The budget is transport capacity, never a
limit on retained source data. Oversized content stays explicitly unresolved. -/
def readWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (owner : ObjectRef) (query : Matcher.Pattern) (weights : List Nat)
    (native : Bool) (budget : Nat) : IO Result := do
  if query.logical.units.isEmpty || weights.length != query.logical.units.length then
    return .complete none
  let members ← tableRootWith getKey "owners"
  unless (← TableRoot.get store members (bits owner.id.toUTF8)) == some owner do
    throw (IO.userError "context owner is absent or retracted")
  let terms ← IndexedContext.prepare store query.logical.units
  let selected ← Query.runM (m := IO) getKey (IndexedContext.roots owner .body terms)
  let index ← IndexedContext.materialize store selected.value
  let hits := ContextIndex.select (fun key => index.getD key []) query.logical.units weights {}
  if !native || hits.isEmpty then return .complete (Matcher.contextAlignment hits none)
  let view ← LineIndex.openViewWith store getKey owner .body
  let document ← readDocumentFrame store owner
  unless view.manifest.source == document.body do
    throw (IO.userError "source line index belongs to a different body")
  let spans := coalesce (hits.map (·.target.source))
  match ← LineIndex.project store view spans budget with
  | .overBudget => pure .overBudget
  | .fits bytes _ =>
    let some text := String.fromUTF8? bytes | throw (IO.userError "source projection is not UTF-8")
    pure (.complete (Matcher.contextAlignment hits (fragment text)))

def read (snapshot : Snapshot) (owner : ObjectRef) (query : Matcher.Pattern)
    (weights : List Nat) (native : Bool) (budget : Nat) : IO Result :=
  readWith snapshot.db.objects.store snapshot.get owner query weights native budget

/-- Reverse visibility requires only one occurrence of each eligible key.
Every lookup still checks the unit/anchor agreement and a completed layout.
Neither source-tree metadata nor source bytes are traversed. -/
def reverseWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (owner : ObjectRef) (evidence : Matcher.Pattern) (weight : String → IO Nat) :
    IO (Option Matcher.ContextAlignment) := do
  if LogicalText.isEmpty evidence.logical then return none
  let members ← tableRootWith getKey "owners"
  unless (← TableRoot.get store members (bits owner.id.toUTF8)) == some owner do
    throw (IO.userError "reverse context owner is absent or retracted")
  let view ← LineIndex.openViewWith store getKey owner .body
  let document ← readDocumentFrame store owner
  unless view.manifest.source == document.body do
    throw (IO.userError "reverse context source index belongs to a different body")
  let keys := ReverseContext.keys evidence.surface
  let terms ← keys.mapM fun key => do
    pure ({text := key, ref := ← IO.ofExcept (bytesReference store.blockBytes key.toUTF8), limit := 1} : IndexedContext.Term)
  let selected ← Query.runM (m := IO) getKey (IndexedContext.roots owner .body terms)
  let index ← IndexedContext.materialize store selected.value
  let mut weights : Std.HashMap String Nat := {}
  for key in keys do weights := weights.insert key (← weight key)
  pure (ReverseContext.fromPresence evidence (fun key => !(index.getD key []).isEmpty)
    (fun key => weights.getD key 0))

/-- Do not evaluate reverse fallback after positive forward grounding or
after an unresolved over-budget projection. Failure is never demoted to a
successful empty/visible answer. -/
def withReverseM [Monad m] (forward : Result)
    (reverse : _root_.Unit → m (Option Matcher.ContextAlignment)) : m Result :=
  match forward with
  | .complete none => Result.complete <$> reverse ()
  | other => pure other

theorem withReverseM_keeps_positive [Monad m] (alignment : Matcher.ContextAlignment)
    (reverse : _root_.Unit → m (Option Matcher.ContextAlignment)) :
    withReverseM (.complete (some alignment)) reverse = pure (.complete (some alignment)) := rfl

theorem withReverseM_keeps_unresolved [Monad m]
    (reverse : _root_.Unit → m (Option Matcher.ContextAlignment)) :
    withReverseM .overBudget reverse = pure .overBudget := rfl

theorem withReverseM_pure (forward reverse : Option Matcher.ContextAlignment) :
    (withReverseM (m := Id) (.complete forward) (fun _ => pure reverse)).run =
      .complete (match forward with | some alignment => some alignment | none => reverse) := by
  cases forward <;> rfl

/-- The two indexed judgments reconnect at exactly the legacy fallback
boundary. The theorem does not silently treat an over-budget source as none. -/
theorem resolved_context_exact (normalize : Normalizer) (environment : Matcher.MatchEnvironment)
    (current : Value) (currentText : String) (evidence : Option String)
    (currentNative native : Bool) (work : Matcher.WorkAlignment) (source : String)
    (forward reverse : Option Matcher.ContextAlignment)
    (forwardExact : forward = Matcher.contextFromText normalize
      (Matcher.compile normalize ((Matcher.atomText? (work.contextDemand current)).getD currentText))
      (environment.informationWeights
        (Matcher.compile normalize ((Matcher.atomText? (work.contextDemand current)).getD currentText))
        currentNative) source native)
    (reverseExact : reverse = evidence.bind (fun text => Matcher.reverseContext normalize
      (fun unit => environment.unitWeight unit.text) source (Matcher.compile normalize text))) :
    (withReverseM (m := Id) (.complete forward) (fun _ => pure reverse)).run =
      .complete (Matcher.contextForWork normalize environment current currentText evidence
        currentNative native work (.text source)) := by
  rw [withReverseM_pure, forwardExact, reverseExact]
  have decode : String.fromUTF8? source.toUTF8 = some source := by
    simp [String.fromUTF8?, String.toUTF8_eq_toByteArray, source.isValidUTF8, String.fromUTF8]
  simp only [Matcher.contextForWork, Matcher.atomText?, Value.text, decode]
  rfl

abbrev Deferred := _root_.Unit → IO (Option Matcher.Pattern)

def withDeferredM [Monad m] (forward : Result) (evidence : _root_.Unit → m (Option α))
    (reverse : α → m (Option Matcher.ContextAlignment)) : m Result :=
  withReverseM forward fun _ => do
    match ← evidence () with
    | none => pure none
    | some pattern => reverse pattern

theorem deferred_positive [Monad m] (alignment : Matcher.ContextAlignment)
    (evidence : _root_.Unit → m (Option α)) (reverse : α → m (Option Matcher.ContextAlignment)) :
    withDeferredM (.complete (some alignment)) evidence reverse =
      pure (.complete (some alignment)) := rfl

theorem deferred_unresolved [Monad m] (evidence : _root_.Unit → m (Option α))
    (reverse : α → m (Option Matcher.ContextAlignment)) :
    withDeferredM .overBudget evidence reverse = pure .overBudget := rfl

theorem deferred_constant [Monad m] [LawfulMonad m] (forward : Result) (evidence : Option α)
    (reverse : α → m (Option Matcher.ContextAlignment)) :
    withDeferredM forward (fun _ => pure evidence) reverse =
      withReverseM forward (fun _ => match evidence with | none => pure none | some pattern => reverse pattern) := by
  simp [withDeferredM]

theorem deferred_error (evidence : _root_.Unit → Except String (Option α))
    (reverse : α → Except String (Option Matcher.ContextAlignment)) (message : String)
    (failed : evidence () = .error message) :
    withDeferredM (.complete none) evidence reverse = .error message := by
  simp only [withDeferredM, withReverseM, failed]
  rfl

/-- Reverse evidence may be a captured receipt. Open it only after Work
alignment and a completed, empty forward result actually demand it. -/
def resolveDeferredWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (owner : ObjectRef) (query : Matcher.Pattern) (weights : List Nat)
    (native : Bool) (budget : Nat) (evidence : Deferred)
    (weight : String → IO Nat) : IO Result := do
  let forward ← readWith store getKey owner query weights native budget
  withDeferredM forward evidence (fun pattern => reverseWith store getKey owner pattern weight)

def resolveWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (owner : ObjectRef) (query : Matcher.Pattern) (weights : List Nat)
    (native : Bool) (budget : Nat) (evidence : Option Matcher.Pattern)
    (weight : String → IO Nat) : IO Result :=
  resolveDeferredWith store getKey owner query weights native budget (fun _ => pure evidence) weight

def resolve (snapshot : Snapshot) (owner : ObjectRef) (query : Matcher.Pattern)
    (weights : List Nat) (native : Bool) (budget : Nat) (evidence : Option Matcher.Pattern)
    (weight : String → IO Nat) : IO Result :=
  resolveWith snapshot.db.objects.store snapshot.get owner query weights native budget evidence weight

/-- End-to-end context judgment is identical once the indexed occurrence and
line interpretations match their source. Neither proof assumes a new scoring
rule or substitutes a query-local corpus. Physical IO/index interpretation
remains a separate obligation, tested against the existing matcher. -/
theorem context_exact (hits : List ContextIndex.Hit) (query : Matcher.Pattern)
    (weights : List Nat) (source : String) (projected : String)
    (nonempty : query.logical.units.isEmpty = false)
    (lengths : weights.length = query.logical.units.length)
    (occurrences : hits = ContextIndex.selectFromText logicalNormalizer query.logical.units weights source)
    (projection : fragment projected = Matcher.materializeSourceContext source
      (coalesce (hits.map (·.target.source)))) :
    Matcher.contextAlignment hits (fragment projected) =
      Matcher.contextFromText logicalNormalizer query weights source true := by
  rw [Matcher.contextFromText]
  simp only [nonempty, lengths, bne_self_eq_false, Bool.or_self, Bool.false_eq_true, ↓reduceIte]
  rw [← occurrences]
  exact Matcher.contextAlignment_projector_exact hits source true _ projection

end Eggshell.DB.IndexedEvidence

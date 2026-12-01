module

public import Eggshell.DB.NativeOrientation
public import Eggshell.DB.MemoryIndex
public import Eggshell.PluginModel
public import Eggshell.SourceBoundary

@[expose] public section
namespace Eggshell.DB.NativeSource
open Storage GraphCodec StoredMeaning Plugin

/-- The current source schema recognizes two Semantic arguments followed
by three, four or five Exact metadata fields. This is a schema arity, not a
limit on persisted data. A wider record cannot satisfy this source schema. -/
def metadataArity : Nat := 7

structure Prefix (limit : Nat) where
  items : Option (List (Authority × ObjectRef))
  bounded : ∀ refs, items = some refs → refs.length ≤ limit
  reads : Nat
  readsBound : reads ≤ limit + 1

/-- A bounded metadata probe, including the final nil/overflow witness.
The actual reader opens at most limit+1 reference cells and no Value body. -/
def prefixM [Monad m] (read : (owner : ObjectRef) → m (NativeStream.Step owner)) :
    (limit : Nat) → ObjectRef → m (Prefix limit)
  | 0, owner => do
    match ← read owner with
    | .nil => pure ⟨some [], by intro refs same; cases same; simp, 1, by omega⟩
    | .cons .. => pure ⟨none, by simp, 1, by omega⟩
  | limit + 1, owner => do
    match ← read owner with
    | .nil => pure ⟨some [], by intro refs same; cases same; simp, 1, by omega⟩
    | .cons authority value tail _ =>
      let result ← prefixM read limit tail
      pure ⟨result.items.map ((authority, value) :: ·), by
        intro refs same
        cases rest : result.items with
        | none => simp [rest] at same
        | some entries =>
          have eq : (authority, value) :: entries = refs := by simpa [rest] using same
          subst refs
          exact Nat.succ_le_succ (result.bounded entries rest),
        result.reads + 1, by have := result.readsBound; omega⟩

theorem prefix_reads_bounded (result : Prefix limit) : result.reads ≤ limit + 1 := result.readsBound

theorem prefix_exact (read : (owner : ObjectRef) → NativeStream.Step owner)
    (chain : NativeStream.Chain read owner refs) (limit : Nat) :
    (prefixM (m := Id) (fun ref => pure (read ref)) limit owner).run.items =
      if refs.length ≤ limit then some refs else none := by
  induction limit generalizing owner refs with
  | zero =>
    cases chain with
    | nil empty => simp [prefixM, empty]
    | cons cell _ => simp [prefixM, cell]
  | succ limit ih =>
    cases chain with
    | nil empty => simp [prefixM, empty]
    | cons cell rest =>
      simp only [prefixM, Id.run_bind, Id.run_pure, cell]
      rw [ih rest]
      split <;> simp_all

structure Metadata (α : Type) where
  first : α
  second : α
  /-- Legacy three-field native occurrences have no recorded directory. -/
  cwd : Option α
  certificate : Option α

def decode : List (Authority × α) → Option (Metadata α)
  | [(.semantic, a), (.semantic, b), (.exact, _), (.exact, _), (.exact, _)] =>
      some ⟨a, b, none, none⟩
  | [(.semantic, a), (.semantic, b), (.exact, _), (.exact, _), (.exact, _), (.exact, cwd)] =>
      some ⟨a, b, some cwd, none⟩
  | [(.semantic, a), (.semantic, b), (.exact, _), (.exact, _), (.exact, _), (.exact, cwd), (.exact, cert)] =>
      some ⟨a, b, some cwd, some cert⟩
  | _ => none

theorem decode_bounded (refs : List (Authority × α)) (metadata : Metadata α)
    (found : decode refs = some metadata) : refs.length ≤ metadataArity := by
  unfold decode at found
  split at found <;> simp_all [metadataArity]

theorem oversized_unsupported (refs : List (Authority × α)) (large : metadataArity < refs.length) :
    decode refs = none := by
  cases decoded : decode refs with
  | none => rfl
  | some metadata => have := decode_bounded refs metadata decoded; omega

/-- The bounded physical probe has the same schema result as all cells,
including arbitrarily long imported provenance lists. -/
theorem prefix_decode_exact (read : (owner : ObjectRef) → NativeStream.Step owner)
    (chain : NativeStream.Chain read owner refs) :
    ((prefixM (m := Id) (fun ref => pure (read ref)) metadataArity owner).run.items.bind decode) =
      decode refs := by
  rw [prefix_exact read chain]
  split
  · rfl
  · rename_i large
    symm
    exact oversized_unsupported refs (by omega)

def nativeOccurrence (work outcome : Value) (exact : List Value) : Value :=
  .applyList .occurrence ([.semantic outcome, .semantic work] ++ exact.map Ref.exact)

private theorem split_native (work outcome : Value) (exact : List Value) :
    Relation.splitOccurrence ([.semantic outcome, .semantic work] ++ exact.map Ref.exact) =
      some ([outcome, work], exact) := by
  have tail : Relation.exactValues (exact.map Ref.exact) = some exact := by
    induction exact with
    | nil => rfl
    | cons value rest ih => simp [Ref.exact, Relation.exactValues, ih]
  have take : (exact.map Ref.exact).takeWhile (fun ref => ref.1 == .semantic) = [] := by
    cases exact <;> rfl
  simp [Relation.splitOccurrence, Ref.semantic, Relation.semanticValues, take, tail,
    show (Authority.semantic == .semantic) = true from rfl]

theorem split_occurrence_pair (first second : Value) (exact : List Value) :
    Relation.splitOccurrence ([.semantic first, .semantic second] ++ exact.map Ref.exact) =
      some ([first, second], exact) := split_native second first exact

def cwdFrom (atomText : α → Option String) (metadata : Metadata α) : Option String :=
  match metadata.cwd with | none => some "" | some ref => atomText ref

def certificateFrom (atomText : α → Option String) (work : String) (metadata : Metadata α) :
    Option Freshness.Certificate := do
  let cwd ← cwdFrom atomText metadata
  let ref ← metadata.certificate
  let encoded ← atomText ref
  SourceBoundary.recordedCertificate cwd work encoded

theorem native_cwd_exact (edge : OutcomeEdge) (exact : List Value) :
    (decode ([.semantic edge.outcome, .semantic edge.work] ++ exact.map Ref.exact)).bind
      (cwdFrom Matcher.atomText?) =
      SourceBoundary.nativeCwd edge (nativeOccurrence edge.work edge.outcome exact) := by
  simp only [SourceBoundary.nativeCwd, nativeOccurrence, Value.applyList, Matcher.nativeOccurrenceFor,
    Refs.toList_ofList, split_native]
  simp only [beq_self_eq_true, Bool.and_self, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
  cases exact with
  | nil => rfl
  | cons a rest =>
    cases rest with
    | nil => rfl
    | cons b rest =>
      cases rest with
      | nil => rfl
      | cons c rest =>
        cases rest with
        | nil => rfl
        | cons d rest =>
          cases rest with
          | nil => rfl
          | cons e rest => cases rest <;> rfl

theorem native_certificate_exact (edge : OutcomeEdge) (work : String) (exact : List Value)
    (workText : Matcher.atomText? edge.work = some work) :
    (decode ([.semantic edge.outcome, .semantic edge.work] ++ exact.map Ref.exact)).bind
      (certificateFrom Matcher.atomText? work) =
      SourceBoundary.recordedFreshness edge (nativeOccurrence edge.work edge.outcome exact) := by
  unfold SourceBoundary.recordedFreshness
  rw [← native_cwd_exact edge exact]
  simp only [workText,
    nativeOccurrence, Value.applyList, Refs.toList_ofList, split_native]
  cases exact with
  | nil => rfl
  | cons a rest =>
    cases rest with
    | nil => rfl
    | cons b rest =>
      cases rest with
      | nil => rfl
      | cons c rest =>
        cases rest with
        | nil => simp [decode, Ref.semantic, Ref.exact, certificateFrom, cwdFrom]
        | cons d rest =>
          cases rest with
          | nil =>
            simp [decode, Ref.semantic, Ref.exact, certificateFrom, cwdFrom]
          | cons e rest =>
            cases rest with
            | nil =>
              simp only [List.map_cons, List.map_nil, List.cons_append,
                List.nil_append, Ref.semantic, Ref.exact, decode, Option.bind_some,
                certificateFrom, cwdFrom, SourceBoundary.recordedCertificate]
              cases cwdText : Matcher.atomText? d with
              | none => rfl
              | some cwd =>
                change (Matcher.atomText? e).bind (fun encoded =>
                  (SourceBoundary.expectedFile cwd work).bind (fun expected =>
                    SourceBoundary.decodeCertificate expected.1 expected.2 encoded)) =
                  (SourceBoundary.expectedFile cwd work).bind (fun expected =>
                    (Matcher.atomText? e).bind (fun encoded =>
                      SourceBoundary.decodeCertificate expected.1 expected.2 encoded))
                cases Matcher.atomText? e <;> cases SourceBoundary.expectedFile cwd work <;> rfl
            | cons _ _ => rfl

inductive TextResult where
  | value (text : Option String)
  | overBudget (payload : ObjectRef)

/-- Only caller-selected metadata is materialized. Oversized metadata is
explicitly unresolved; a partial path or digest can never certify freshness. -/
def readText (store : ObjectStore) (ref : ObjectRef) (budget : Nat) : IO TextResult := do
  let some payload ← NativeFrame.loadAtom store ref | return .value none
  if payload.bytes > budget then return .overBudget payload
  pure (.value (String.fromUTF8? (← readRange store payload 0 payload.bytes)))

structure Evidence where
  cwd : Option String
  certificate : Option Freshness.Certificate
  deriving BEq, DecidableEq

inductive Need where
  | needsEquality (observed work : ObjectRef)
  | overBudget (payload : ObjectRef)

abbrev Result := Except Need Evidence

def facts (cwd current savedWork : String) (checked : Option Freshness.Certificate)
    (evidence : Evidence) : Bool × Bool :=
  (SourceBoundary.same (SourceBoundary.binding cwd current)
    (evidence.cwd.bind (fun base => SourceBoundary.binding base savedWork)),
    Freshness.agrees evidence.certificate checked)

structure Summary where
  seen : Bool := false
  sameSource : Bool := true
  fresh : Bool := true
  deriving BEq, DecidableEq, Lean.ToJson, Lean.FromJson

def Summary.push (summary : Summary) (fact : Bool × Bool) : Summary :=
  ⟨true, summary.sameSource && fact.1, summary.fresh && fact.2⟩

theorem Summary.fold_exact (summary : Summary) (rows : List (Bool × Bool)) :
    rows.foldl Summary.push summary =
      ⟨summary.seen || !rows.isEmpty, summary.sameSource && rows.all Prod.fst,
        summary.fresh && rows.all Prod.snd⟩ := by
  induction rows generalizing summary with
  | nil => simp
  | cons row rest ih =>
    rw [List.foldl_cons, ih]
    simp [Summary.push, Bool.and_assoc]

structure Assessment where
  accepts : Bool
  certifies : Bool
  deriving BEq, DecidableEq

/-- Only a completed negative assessment may avoid opening the owner body.
Unknown metadata leaves the ordinary source-policy check responsible. -/
def afterAssessment [Monad m] (assessment : Option Assessment) (load : m (Option α)) : m (Option α) :=
  if assessment.any (fun result => !result.accepts) then pure none else load

theorem unknown_loads [Monad m] (load : m (Option α)) :
    afterAssessment none load = load := rfl

theorem rejected_skips_body [Monad m] (assessment : Assessment) (load : m (Option α))
    (rejected : assessment.accepts = false) :
    afterAssessment (some assessment) load = pure none := by
  simp [afterAssessment, rejected]

theorem admitted_loads [Monad m] (assessment : Assessment) (load : m (Option α))
    (accepted : assessment.accepts = true) :
    afterAssessment (some assessment) load = load := by
  simp [afterAssessment, accepted]

def Summary.assess (summary : Summary) : Assessment :=
  ⟨(summary.seen && summary.sameSource) || (summary.seen && summary.fresh),
    summary.seen && summary.fresh⟩

/-- Aggregation is the same native-hook source policy as the main matcher:
all observations must agree, and empty/missing evidence never certifies. -/
theorem native_policy_exact (cwd current savedWork : String) (checked : Option Freshness.Certificate)
    (edge : OutcomeEdge) (workText : Matcher.atomText? edge.work = some savedWork) :
    ((edge.observations.map (fun observation => facts cwd current savedWork checked
      ⟨SourceBoundary.nativeCwd edge observation, SourceBoundary.recordedFreshness edge observation⟩)).foldl
        Summary.push {}).assess =
      ⟨(SourceBoundary.policy cwd current true checked).accepts edge,
        (SourceBoundary.policy cwd current true checked).certifies edge⟩ := by
  simp [Summary.fold_exact, Summary.assess, SourceBoundary.policy, SourceBoundary.sameSource,
    SourceBoundary.nativeBindings, SourceBoundary.freshFor, facts, workText, Function.comp_def]

/-- Applying the completed metadata assessment before materialization drops
exactly an owner the existing native source policy rejects. Metadata decoding
and frame interpretation remain explicit obligations of the paged reader. -/
theorem native_rejection_skips_body [Monad m] (cwd current savedWork : String)
    (checked : Option Freshness.Certificate) (edge : OutcomeEdge)
    (workText : Matcher.atomText? edge.work = some savedWork)
    (rejected : (SourceBoundary.policy cwd current true checked).accepts edge = false)
    (load : m (Option α)) :
    afterAssessment (some ((edge.observations.map (fun observation =>
      facts cwd current savedWork checked
        ⟨SourceBoundary.nativeCwd edge observation, SourceBoundary.recordedFreshness edge observation⟩)).foldl
          Summary.push {}).assess) load = pure none := by
  rw [native_policy_exact cwd current savedWork checked edge workText]
  exact rejected_skips_body _ load rejected

theorem unknown_cannot_certify (cwd current savedWork : String) (evidence : List Evidence) :
    ((evidence.map (facts cwd current savedWork none)).foldl Summary.push {}).assess.certifies = false := by
  cases evidence <;> simp [Summary.fold_exact, Summary.push, Summary.assess, facts,
    Freshness.unknown_never_current]

/-- The source decision program is independent of payload representation.
Its only effects check the two Semantic references and read explicitly named
Exact metadata. A deferred equality or metadata read remains unresolved.
This is the program used by readWith, not a second reference implementation. -/
def readEvidenceM [Monad m] (metadata : Option (Metadata α)) (workText : String)
    (orient : Metadata α → m (Except ε Bool))
    (readText : α → m (Except ε (Option String)))
    (includeCertificate : Bool := true) : m (Except ε Evidence) := do
  let some metadata := metadata | return .ok ⟨none, none⟩
  match ← orient metadata with
  | .error need => return .error need
  | .ok false => return .ok ⟨none, none⟩
  | .ok true => pure ()
  let cwd ← match metadata.cwd with
    | none => pure (.ok (some ""))
    | some ref => readText ref
  match cwd with
  | .error need => return .error need
  | .ok none => return .ok ⟨none, none⟩
  | .ok (some cwd) =>
    if !includeCertificate then return .ok ⟨some cwd, none⟩
    let some ref := metadata.certificate | return .ok ⟨some cwd, none⟩
    let some (name, relative) := SourceBoundary.expectedFile cwd workText |
      return .ok ⟨some cwd, none⟩
    match ← readText ref with
    | .error need => pure (.error need)
    | .ok none => pure (.ok ⟨some cwd, none⟩)
    | .ok (some encoded) =>
      pure (.ok ⟨some cwd, SourceBoundary.decodeCertificate name relative encoded⟩)

theorem readEvidenceM_absent [Monad m] (work : String)
    (orient : Metadata α → m (Except ε Bool))
    (text : α → m (Except ε (Option String))) (certificate : Bool) :
    readEvidenceM none work orient text certificate = pure (.ok ⟨none, none⟩) := rfl

theorem readEvidenceM_unresolved [Monad m] [LawfulMonad m]
    (metadata : Metadata α) (work : String) (need : ε)
    (text : α → m (Except ε (Option String))) (certificate : Bool) :
    readEvidenceM (some metadata) work (fun _ => pure (.error need)) text certificate =
      pure (.error need) := by simp [readEvidenceM]

theorem readEvidenceM_rejected [Monad m] [LawfulMonad m]
    (metadata : Metadata α) (work : String)
    (text : α → m (Except ε (Option String))) (certificate : Bool) :
    readEvidenceM (some metadata) work (fun _ => pure (.ok false)) text certificate =
      pure (.ok ⟨none, none⟩) := by simp [readEvidenceM]

/-- One native observation's source facts from metadata only. Expected
Work/Outcome refs must come from the admitted owner's checked native prefix;
the caller supplies that owner's actual Work text. This API never substitutes
the current operation for the saved Work, or a source-table path for its cwd. -/
def readWith (store : ObjectStore) (outcome work : ObjectRef) (workText : String)
    (observation : ObjectRef) (budget : Nat)
    (compare : ObjectRef → ObjectRef → IO (Option Bool) := fun _ _ => pure none)
    (includeCertificate : Bool := true) : IO Result := do
  let .apply .occurrence args ← IO.ofExcept (ValueFrame.decode (← store.get observation)) |
    return .ok ⟨none, none⟩
  let projection ← prefixM (NativeStream.load store) metadataArity args
  readEvidenceM (projection.items.bind decode) workText
    (fun metadata => do
      match ← NativeOrientation.resolveWith compare outcome work (some (metadata.first, metadata.second)) with
      | .known result => pure (.ok result)
      | .needsEquality a b => pure (.error (.needsEquality a b)))
    (fun ref => do
      match ← readText store ref budget with
      | .overBudget payload => pure (.error (.overBudget payload))
      | .value text => pure (.ok text)) includeCertificate

structure Owner where
  snapshot : Head
  document : ObjectRef
  envelope : NativeFrame.Outcome
  work : ObjectRef

/-- Admission is checked before any source fact can certify a candidate.
The index's Work/Outcome fields must be the actual native Atom payload refs. -/
def openOwnerWith (head : Head) (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (owner : ObjectRef) : IO Owner := do
  unless (← tableLookupWith store getKey "owners" (bits owner.id.toUTF8)) == some owner do
    throw (IO.userError "source owner is absent or retracted")
  let document ← MemoryIndex.readDocumentFrame store owner
  let some envelope ← NativeFrame.load store document.relation |
    throw (IO.userError "source owner is not a native Outcome")
  let some work ← NativeFrame.loadAtom store envelope.work |
    throw (IO.userError "source Work is not an Atom")
  let some body ← NativeFrame.loadAtom store envelope.outcome |
    throw (IO.userError "source Outcome is not an Atom")
  unless work == document.work && body == document.body do
    throw (IO.userError "source document fields differ from the native owner")
  pure ⟨head, owner, envelope, work⟩

def openOwner (snapshot : Snapshot) (owner : ObjectRef) : IO Owner :=
  openOwnerWith snapshot.head snapshot.db.objects.store snapshot.get owner

structure Request where
  savedWork : String
  cwd : String
  current : String
  checked : Option Freshness.Certificate
  deriving Lean.ToJson, Lean.FromJson, DecidableEq

structure Cursor where
  snapshot : Head
  document : ObjectRef
  request : Request
  remaining : ObjectRef
  summary : Summary := {}
  deriving Lean.ToJson, Lean.FromJson

def Owner.start (owner : Owner) (request : Request) : Cursor :=
  ⟨owner.snapshot, owner.document, request, owner.envelope.observations, {}⟩

/-- Re-admit the immutable owner at the current head, but keep source-fact
progress through unrelated commits. The document reference binds all of its
Work, Outcome and observation references. This does not validate a candidate
enumeration or ranking cache: those retain their own negative/statistic reads.
An old Owner capability alone cannot authorize reading a newer snapshot. -/
def Cursor.valid (cursor : Cursor) (head : Head) (owner : Owner) (request : Request) : Bool :=
  decide (head = owner.snapshot ∧ cursor.snapshot.identity = head.identity ∧
    cursor.document = owner.document ∧ cursor.request = request)

theorem cursor_preserves_request (cursor : Cursor) (head : Head) (owner : Owner) (request : Request)
    (accepted : cursor.valid head owner request = true) :
    head = owner.snapshot ∧ cursor.snapshot.identity = head.identity ∧
      cursor.document = owner.document ∧ cursor.request = request := of_decide_eq_true accepted

theorem unchanged_owner_resumes (cursor : Cursor) (before after : Owner) (request : Request)
    (accepted : cursor.valid before.snapshot before request = true)
    (database : before.snapshot.identity = after.snapshot.identity)
    (unchanged : before.document = after.document) :
    cursor.valid after.snapshot after request = true := by
  obtain ⟨_, identity, document, requested⟩ := cursor_preserves_request _ _ _ _ accepted
  apply decide_eq_true
  exact ⟨rfl, identity.trans database, document.trans unchanged, requested⟩

theorem foreign_database_rejected (cursor : Cursor) (head : Head) (owner : Owner) (request : Request)
    (different : cursor.snapshot.identity ≠ head.identity) : cursor.valid head owner request = false := by
  simp [Cursor.valid, different]

theorem different_owner_rejected (cursor : Cursor) (head : Head) (owner : Owner) (request : Request)
    (different : cursor.document ≠ owner.document) : cursor.valid head owner request = false := by
  simp [Cursor.valid, different]

theorem changed_verification_rejected (cursor : Cursor) (head : Head) (owner : Owner) (request : Request)
    (changed : cursor.request.checked ≠ request.checked) : cursor.valid head owner request = false := by
  simp only [Cursor.valid, decide_eq_false_iff_not]
  intro accepted
  exact changed (congrArg Request.checked accepted.2.2.2)

inductive Page where
  | pending (cursor : Cursor)
  | complete (assessment : Assessment)
  | blocked (cursor : Cursor) (need : Need)

def Cursor.consume (cursor : Cursor) (tail : ObjectRef) (evidence : Evidence) : Cursor :=
  {cursor with
    remaining := tail
    summary := cursor.summary.push (facts cursor.request.cwd cursor.request.current
      cursor.request.savedWork cursor.request.checked evidence)}

theorem consume_preserves_binding (cursor : Cursor) (tail : ObjectRef) (evidence : Evidence)
    (head : Head) (owner : Owner) (request : Request) :
    (cursor.consume tail evidence).valid head owner request = cursor.valid head owner request := rfl

/-- Source checks stream the owner's observations. A blocked observation
retains its own cursor and earlier summary; retry cannot skip that evidence.
This limit is work per page, not a cap on observations, files or clients. -/
def sourcePageM [Monad m] (read : (owner : ObjectRef) → m (NativeStream.Step owner))
    (inspect : ObjectRef → m Result) : (steps : Nat) → Cursor → m (Except String Page)
  | 0, cursor => pure (.ok (.pending cursor))
  | steps + 1, cursor => do
      match ← read cursor.remaining with
      | .nil => pure (.ok (.complete cursor.summary.assess))
      | .cons authority observation tail _ =>
        if authority != .exact then return .error "source observation is not Exact"
        match ← inspect observation with
        | .error need => pure (.ok (.blocked cursor need))
        | .ok evidence => sourcePageM read inspect steps (cursor.consume tail evidence)

theorem sourcePage_zero [Monad m] (read : (owner : ObjectRef) → m (NativeStream.Step owner))
    (inspect : ObjectRef → m Result) (cursor : Cursor) :
    sourcePageM read inspect 0 cursor = pure (.ok (.pending cursor)) := rfl

theorem sourcePage_blocked (read : (owner : ObjectRef) → NativeStream.Step owner)
    (inspect : ObjectRef → Result) (cursor : Cursor) (observation tail : ObjectRef)
    (lower : tail.height < cursor.remaining.height) (need : Need) (steps : Nat)
    (cell : read cursor.remaining = .cons .exact observation tail lower)
    (unresolved : inspect observation = .error need) :
    (sourcePageM (m := Id) (fun ref => pure (read ref)) (fun ref => pure (inspect ref))
      (steps + 1) cursor).run = .ok (.blocked cursor need) := by
  simp only [sourcePageM, Id.run_bind, Id.run_pure, cell, unresolved]
  rfl

def resume (read : (owner : ObjectRef) → NativeStream.Step owner)
    (inspect : ObjectRef → Result) (steps : Nat) : Except String Page → Except String Page
  | .ok (.pending cursor) =>
    (sourcePageM (m := Id) (fun ref => pure (read ref)) (fun ref => pure (inspect ref)) steps cursor).run
  | result => result

/-- Any division into pages is exactly one uninterrupted fold with the
same combined work budget. Errors and unresolved evidence stay terminal
for that attempt instead of being skipped by a page boundary. -/
theorem sourcePage_add (read : (owner : ObjectRef) → NativeStream.Step owner)
    (inspect : ObjectRef → Result) (first second : Nat) (cursor : Cursor) :
    (sourcePageM (m := Id) (fun ref => pure (read ref)) (fun ref => pure (inspect ref))
      (first + second) cursor).run =
      resume read inspect second
        (sourcePageM (m := Id) (fun ref => pure (read ref)) (fun ref => pure (inspect ref))
          first cursor).run := by
  induction first generalizing cursor with
  | zero => simp [sourcePageM, resume]
  | succ first ih =>
    cases cell : read cursor.remaining with
    | nil => simp [sourcePageM, Nat.succ_add, cell, resume]
    | cons authority observation tail lower =>
      cases authority with
      | semantic =>
        simp [sourcePageM, Nat.succ_add, cell,
          show (Authority.semantic != .exact) = true from rfl, resume]
      | exact =>
        cases inspected : inspect observation with
        | error need =>
          simp [sourcePageM, Nat.succ_add, cell, inspected,
            show (Authority.exact != .exact) = false from rfl, resume]
        | ok evidence =>
          simpa only [sourcePageM, Nat.succ_add, Id.run_bind, Id.run_pure,
            cell, inspected, show (Authority.exact != .exact) = false from rfl,
            Bool.false_eq_true, ↓reduceIte] using ih (cursor.consume tail evidence)

def Cursor.completeFor (cursor : Cursor) (evidence : ObjectRef → Evidence)
    (refs : List (Authority × ObjectRef)) : Assessment :=
  ((refs.map (fun ref => facts cursor.request.cwd cursor.request.current
    cursor.request.savedWork cursor.request.checked (evidence ref.2))).foldl Summary.push cursor.summary).assess

/-- The executable paged fold, when completed, aggregates exactly the full
ordered observation list. Its metadata IO interpretation is separate from
the source-policy refinement of that aggregate above. -/
theorem sourcePage_complete (read : (owner : ObjectRef) → NativeStream.Step owner)
    (evidence : ObjectRef → Evidence) (steps : Nat) (cursor : Cursor)
    (refs : List (Authority × ObjectRef)) (chain : NativeStream.Chain read cursor.remaining refs)
    (allExact : refs.all (fun ref => ref.1 == .exact) = true) (enough : refs.length < steps) :
    (sourcePageM (m := Id) (fun ref => pure (read ref)) (fun ref => pure (.ok (evidence ref)))
      steps cursor).run = .ok (.complete (cursor.completeFor evidence refs)) := by
  induction steps generalizing cursor refs with
  | zero => omega
  | succ steps ih =>
    cases chain with
    | nil empty => simp [sourcePageM, empty, Cursor.completeFor]
    | @cons _ authority observation tail lower rest cell tailChain =>
      have exactParts : (authority == .exact) = true ∧
          rest.all (fun ref => ref.1 == .exact) = true := by
        simpa only [List.all_cons, Bool.and_eq_true] using allExact
      have valid : authority = .exact := by
        cases authority with
        | exact => rfl
        | semantic => exact False.elim (Bool.noConfusion exactParts.1)
      subst authority
      have exactTail : rest.all (fun ref => ref.1 == .exact) = true := exactParts.2
      have small : rest.length < steps := by simp only [List.length_cons] at enough; omega
      simp only [sourcePageM, Id.run_bind, Id.run_pure, cell]
      change (sourcePageM (m := Id) (fun ref => pure (read ref)) (fun ref => pure (.ok (evidence ref)))
        steps (cursor.consume tail (evidence observation))).run = _
      simpa only [Cursor.completeFor, Cursor.consume, List.map_cons, List.foldl_cons] using
        ih (cursor.consume tail (evidence observation)) rest tailChain exactTail small

def sourcePageWith (head : Head) (store : ObjectStore) (owner : Owner) (request : Request)
    (byteBudget steps : Nat) (cursor : Cursor)
    (compare : ObjectRef → ObjectRef → IO (Option Bool) := fun _ _ => pure none) : IO Page := do
  unless cursor.valid head owner request do
    throw (IO.userError "source cursor belongs to another snapshot, owner or request")
  IO.ofExcept (← sourcePageM (NativeStream.load store)
    (fun observation => readWith store owner.envelope.outcome owner.envelope.work
      request.savedWork observation byteBudget compare) steps cursor)

def sourcePage (snapshot : Snapshot) (owner : Owner) (request : Request)
    (byteBudget steps : Nat) (cursor : Cursor)
    (compare : ObjectRef → ObjectRef → IO (Option Bool) := fun _ _ => pure none) : IO Page :=
  sourcePageWith snapshot.head snapshot.db.objects.store owner request byteBudget steps cursor compare

end Eggshell.DB.NativeSource

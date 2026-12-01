module

public import Eggshell.DB.NativeChildren
public import Eggshell.DB.NativeEquality

@[expose] public section
namespace Eggshell.DB.NativeAll
open Lean Storage GraphCodec StoredMeaning
open NativeEquality (Result Resolved)

/-- Specification only. The runtime retains references, not these Values.
All exclusion is literal structural equality, not semantic Union equality. -/
def admissible (parent : Value) (seen : Bool) (refs : Refs) : Bool :=
  (seen || !refs.toList.isEmpty) && refs.toList.all (fun ref =>
    ref.1 == .semantic && ref.2 != parent)

theorem admissible_nil (parent : Value) (seen : Bool) : admissible parent seen .nil = seen := by
  simp [admissible, Refs.toList]

theorem admissible_exact (parent value : Value) (seen : Bool) (rest : Refs) :
    admissible parent seen (.exact value rest) = false := by
  simp [admissible, Refs.toList, show (Authority.exact == Authority.semantic) = false from rfl]

theorem admissible_semantic (parent value : Value) (seen : Bool) (rest : Refs) :
    admissible parent seen (.semantic value rest) =
      ((value != parent) && admissible parent true rest) := by
  simp [admissible, Refs.toList, show (Authority.semantic == Authority.semantic) = true from rfl]

theorem admissible_arguments (parent : Value) (refs : Refs) :
    admissible parent false refs =
      Relation.validArguments .all ((.semantic, parent) :: refs.toList) := by
  simp [admissible, Relation.validArguments]

theorem semantic_test (parent : Value) (refs : List Ref) :
    refs.all (fun ref => ref.1 == .semantic && ref.2 != parent) =
      (Relation.semanticValues refs).any (fun values => !values.contains parent) := by
  induction refs with
  | nil => rfl
  | cons head tail ih =>
    rcases head with ⟨authority, value⟩
    cases authority with
    | exact => rfl
    | semantic =>
      cases decoded : Relation.semanticValues tail with
      | none => simp [Relation.semanticValues, decoded, List.all_cons, ih,
          show (Authority.semantic == Authority.semantic) = true from rfl]
      | some values =>
        by_cases same : value = parent
        · subst value
          simp [Relation.semanticValues, decoded, List.all_cons]
        · simp [Relation.semanticValues, decoded, List.all_cons, ih, same, Ne.symm same,
            show (Authority.semantic == Authority.semantic) = true from rfl]

/-- Exactly the production All parser, including nonempty, Semantic-only
children and exclusion by literal Value equality. -/
theorem parser_exact (parent : Value) (refs : Refs) :
    (AllEdge.fromValue? (.apply .all (.semantic parent refs))).isSome = admissible parent false refs := by
  simp only [AllEdge.fromValue?, Refs.toList]
  unfold admissible
  rw [semantic_test]
  split
  · rename_i values decoded
    have shape := Relation.semanticValues_sound decoded
    simp only [decoded, Option.any]
    by_cases empty : values = []
    · subst values
      simp [shape]
    · by_cases contains : parent ∈ values <;>
        simp [empty, contains, shape, List.isEmpty_eq_false_iff.mpr empty]
  · rename_i decoded
    simp [decoded]

structure Comparison (σ : Type) where
  child : ObjectRef
  tail : ObjectRef
  state : σ
  deriving ToJson, FromJson

structure State (σ : Type) where
  next : ObjectRef
  seen : Bool := false
  comparing : Option (Comparison σ) := none
  deriving ToJson, FromJson

/-- One step reads a reference cell OR advances one comparison step. The
equality engine itself uses at most two source reads. A pending comparison
keeps its child/tail and cannot be mistaken for an unequal child. -/
def tickM [Monad m]
    (read : (ref : ObjectRef) → m (NativeStream.Step ref))
    (startEqual : ObjectRef → m σ)
    (compare : ObjectRef → σ → m (Result σ)) (state : State σ) : m (Result (State σ)) := do
  match state.comparing with
  | none =>
    match ← read state.next with
    | .nil => pure (.complete state.seen)
    | .cons .exact _ _ _ => pure (.complete false)
    | .cons .semantic child tail _ =>
      pure (.pending {state with comparing := some ⟨child, tail, ← startEqual child⟩})
  | some comparison =>
    match ← compare comparison.child comparison.state with
    | .pending next =>
      pure (.pending {state with comparing := some {comparison with state := next}})
    | .complete equal =>
      if equal then pure (.complete false)
      else pure (.pending ⟨comparison.tail, true, none⟩)

def State.answer (meaning : Equality.Meaning) (parent : ObjectRef) (state : State σ) : Bool :=
  match state.comparing with
  | none => admissible (meaning.value parent) state.seen (meaning.refs state.next)
  | some comparison =>
    decide (meaning.value comparison.child ≠ meaning.value parent) &&
      admissible (meaning.value parent) true (meaning.refs comparison.tail)

def State.Valid (valid : ObjectRef → σ → Prop) (state : State σ) : Prop :=
  ∀ comparison, state.comparing = some comparison → valid comparison.child comparison.state

/-- The abstract comparison validity is supplied by NativeEquality's proved
reducer at its object-interpretation boundary. It must cover pending states as
well as completed decisions. It is not an arbitrary equality oracle. -/
def CompareExact (meaning : Equality.Meaning) (parent : ObjectRef)
    (valid : ObjectRef → σ → Prop) (compare : ObjectRef → σ → Result σ) : Prop :=
  ∀ child state, valid child state →
    (match compare child state with
     | .complete equal => equal = decide (meaning.value child = meaning.value parent)
     | .pending next => valid child next)

def stepMeaning (meaning : Equality.Meaning) : NativeStream.Step ref → Refs
  | .nil => .nil
  | .cons .semantic child tail _ => .semantic (meaning.value child) (meaning.refs tail)
  | .cons .exact child tail _ => .exact (meaning.value child) (meaning.refs tail)

theorem tick_exact (meaning : Equality.Meaning) (parent : ObjectRef)
    (read : (ref : ObjectRef) → NativeStream.Step ref)
    (readExact : ∀ ref, meaning.refs ref = stepMeaning meaning (read ref))
    (valid : ObjectRef → σ → Prop) (begin : ObjectRef → σ)
    (begun : ∀ child, valid child (begin child)) (compare : ObjectRef → σ → Result σ)
    (compareExact : CompareExact meaning parent valid compare)
    (state : State σ) (admitted : state.Valid valid) :
    Resolved (fun state => state.answer meaning parent = true) state
      (tickM (m := Id) (fun ref => pure (read ref)) (fun child => pure (begin child))
        (fun child work => pure (compare child work)) state).run ∧
    ∀ next, (tickM (m := Id) (fun ref => pure (read ref)) (fun child => pure (begin child))
      (fun child work => pure (compare child work)) state).run = .pending next → next.Valid valid := by
  rcases state with ⟨next, seen, comparing⟩
  cases comparing with
  | none =>
    have decoded := readExact next
    cases found : read next with
    | nil =>
      simp only [found, stepMeaning] at decoded
      simp [tickM, found, Resolved, State.answer, decoded, admissible_nil]
    | cons authority child tail lower =>
      cases authority with
      | exact =>
        simp only [found, stepMeaning] at decoded
        simp [tickM, found, Resolved, State.answer, decoded, admissible_exact]
      | semantic =>
        simp only [found, stepMeaning] at decoded
        simp [tickM, found, Resolved, State.answer, decoded, admissible_semantic,
          State.Valid, begun]
  | some comparison =>
    have accepted := admitted comparison rfl
    have exactStep := compareExact comparison.child comparison.state accepted
    cases step : compare comparison.child comparison.state with
    | pending equalState =>
      simp only [step] at exactStep
      simp [tickM, step, Resolved, State.answer, State.Valid, exactStep]
    | complete equal =>
      simp only [step] at exactStep
      cases equal <;>
        simp_all [tickM, Resolved, State.answer, State.Valid]

/-- Any finite page either decides the original predicate exactly or leaves
a continuation with that predicate. Pending never means a valid All edge. -/
theorem advance_exact (meaning : Equality.Meaning) (parent : ObjectRef)
    (read : (ref : ObjectRef) → NativeStream.Step ref)
    (readExact : ∀ ref, meaning.refs ref = stepMeaning meaning (read ref))
    (valid : ObjectRef → σ → Prop) (begin : ObjectRef → σ)
    (begun : ∀ child, valid child (begin child)) (compare : ObjectRef → σ → Result σ)
    (compareExact : CompareExact meaning parent valid compare)
    (budget : Nat) (state : State σ) (admitted : state.Valid valid) :
    Resolved (fun state => state.answer meaning parent = true) state
      (NativeEquality.advanceM (m := Id)
        (tickM (fun ref => pure (read ref)) (fun child => pure (begin child))
          (fun child work => pure (compare child work))) budget state).run := by
  exact NativeEquality.advance_exact _ _ _
    (fun current validState => tick_exact meaning parent read readExact valid begin begun
      compare compareExact current validState) budget state admitted

structure Cursor where
  source : String
  header : NativeChildren.Header
  state : State NativeEquality.Cursor
  deriving ToJson, FromJson

def Cursor.dependencies (cursor : Cursor) : List ObjectRef :=
  match cursor.state.comparing with
  | none => []
  | some comparison => comparison.state.state.todo.toList ++ comparison.state.state.memo.toList

theorem cursor_fanout (cursor : Cursor) : cursor.dependencies.length ≤ 2 := by
  cases found : cursor.state.comparing with
  | none => simp [Cursor.dependencies, found]
  | some comparison =>
    simp only [Cursor.dependencies, found, List.length_append]
    cases comparison.state.state.todo <;> cases comparison.state.state.memo <;> simp

/-- Native source references are foreign metadata in scratch. The admitted
source snapshot must remain available/reacquired before resuming. Only the
comparison worklist/memo are scratch dependencies. No source write is needed. -/
def Cursor.encode (cursor : Cursor) : Object :=
  .record (toJson ("eggshell.native.all.cursor.v1", cursor)).compress cursor.dependencies

def Cursor.decode (object : Object) : Except String Cursor := do
  let .record metadata dependencies := object | throw "invalid All validation cursor"
  let (format, cursor) : String × Cursor ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.native.all.cursor.v1" && dependencies == cursor.dependencies do
    throw "invalid All validation cursor binding"
  pure cursor

def start (source : String) (header : NativeChildren.Header) : Cursor :=
  ⟨source, header, ⟨header.children, false, none⟩⟩

/-- Connect the decoded native prefix to the actual production parser.
The interpretation premises concern only valid objects in this immutable
image; they do not assume an injective digest or reconstruct Values at runtime. -/
theorem start_parser_exact (image : Image) (meaning : Equality.Meaning)
    (values : ∀ ref value, ValueAt image ref value → meaning.value ref = value)
    (references : ∀ ref refs, RefsAt image ref refs → meaning.refs ref = refs)
    (source : String) (header : NativeChildren.Header) (value : Value)
    (validPrefix : NativeChildren.Prefix image header) (native : ValueAt image header.owner value) :
    (start source header).state.answer meaning header.parent =
      (AllEdge.fromValue? value).isSome := by
  obtain ⟨parent, refs, parentAt, refsAt, shape⟩ :=
    NativeChildren.prefix_meaning image header validPrefix native
  simp only [start, State.answer, values _ _ parentAt, references _ _ refsAt, shape]
  exact (parser_exact parent refs).symm

/-- A completed page sequence agrees with the production All parser, from
the stored prefix through the same reducer used by `advance`. Object decoding
and comparison interpretation are explicit premises, not unproved axioms. -/
theorem completed_parser_exact (image : Image) (meaning : Equality.Meaning)
    (values : ∀ ref value, ValueAt image ref value → meaning.value ref = value)
    (references : ∀ ref refs, RefsAt image ref refs → meaning.refs ref = refs)
    (source : String) (header : NativeChildren.Header) (value : Value)
    (validPrefix : NativeChildren.Prefix image header) (native : ValueAt image header.owner value)
    (read : (ref : ObjectRef) → NativeStream.Step ref)
    (readExact : ∀ ref, meaning.refs ref = stepMeaning meaning (read ref))
    (valid : ObjectRef → NativeEquality.Cursor → Prop)
    (begin : ObjectRef → NativeEquality.Cursor) (begun : ∀ child, valid child (begin child))
    (compare : ObjectRef → NativeEquality.Cursor → Result NativeEquality.Cursor)
    (compareExact : CompareExact meaning header.parent valid compare)
    (budget : Nat) (accepted : Bool)
    (finished : (NativeEquality.advanceM (m := Id)
      (tickM (fun ref => pure (read ref)) (fun child => pure (begin child))
        (fun child work => pure (compare child work))) budget (start source header).state).run =
      .complete accepted) :
    accepted = (AllEdge.fromValue? value).isSome := by
  have resolved := advance_exact meaning header.parent read readExact valid begin begun compare
    compareExact budget (start source header).state (by simp [start, State.Valid])
  rw [finished] at resolved
  have initial := start_parser_exact image meaning values references source header value validPrefix native
  change (accepted = true ↔ (start source header).state.answer meaning header.parent = true) at resolved
  rw [initial] at resolved
  exact Bool.eq_iff_iff.mpr resolved

def advance (sourceStore scratch : ObjectStore) (source : String)
    (header : NativeChildren.Header) (cursor : Cursor) (budget : Nat) : IO (Result Cursor) := do
  unless decide (cursor.source = source ∧ cursor.header = header) do
    throw (IO.userError "All validation cursor belongs to another source or root")
  let startEqual := fun child => NativeEquality.start scratch source (.value child header.parent)
  let compare := fun child comparison =>
    NativeEquality.advance sourceStore scratch source (.value child header.parent) comparison 1
  match ← NativeEquality.advanceM
      (tickM (NativeStream.load sourceStore) startEqual compare) budget cursor.state with
  | .complete result => pure (.complete result)
  | .pending state => pure (.pending {cursor with state})

def advanceIn (sourceStore : ObjectStore) (scratch : Packed.Session) (source : String)
    (header : NativeChildren.Header) (cursor : Cursor) (budget : Nat) : IO (Result Cursor) :=
  if budget == 0 then advance sourceStore scratch.store source header cursor 0
  else scratch.stage fun session => advance sourceStore session.store source header cursor budget

def resultKey (owner : ObjectRef) : String :=
  (toJson ("native-all-admission.v1", owner.id)).compress

structure Decision where
  source : String
  owner : ObjectRef
  accepted : Bool
  deriving ToJson, FromJson

def Decision.encode (decision : Decision) : Object :=
  .record (toJson ("eggshell.native.all.decision.v1", decision)).compress [decision.owner]

def Decision.decode (source : String) (owner : ObjectRef) (object : Object) : Except String Bool := do
  let .record metadata [bound] := object | throw "invalid All decision object"
  let (format, decision) : String × Decision ← Json.parse metadata >>= fromJson?
  unless format == "eggshell.native.all.decision.v1" && decision.source == source &&
      decision.owner == owner && bound == owner do throw "All decision source/root differs"
  pure decision.accepted

def decisionPlan (owner : ObjectRef) : Query.Plan String ObjectRef (Option ObjectRef) :=
  .read (resultKey owner) .done

structure Assessment where
  accepted : Option Bool
  reads : List (Query.Read String ObjectRef)

/-- Missing validation is unresolved, not a false All. Callers also check
root membership in their current snapshot; content validity is independent of
whether that root is still part of the current graph. -/
def assessWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (source : String) (owner : ObjectRef) : IO Assessment := do
  let result ← Query.runM (m := IO) getKey (decisionPlan owner)
  let accepted ← result.value.mapM fun reference => do
    IO.ofExcept (Decision.decode source owner (← store.get reference))
  pure ⟨accepted, result.reads⟩

theorem decision_dependency (database : String → Option ObjectRef) (owner : ObjectRef) :
    (Query.run database (decisionPlan owner)).reads = [⟨resultKey owner, database (resultKey owner)⟩] := rfl

def progressKey (source : String) (owner : ObjectRef) : String :=
  Blake3.hex (Blake3.digest "eggshell.native.all.progress.v1".toUTF8
    [source.toUTF8, (toJson owner).compress.toUTF8])

/-- Save-time structural validation uses durable scratch cells in the saving
chat's own object container. Queries only read the final decision. A pending
cursor roots both its native owner and its comparison state. -/
def prepare (initial : Transaction) (owner : ObjectRef)
    (observe : Cursor → IO Unit := fun _ => pure ()) : IO Transaction := do
  let tx ← NativeChildren.prepare initial owner
  let db := tx.base.db
  let store := db.objects.store
  let source := tx.base.head.identity
  let existing ← assessWith store tx.get source owner
  if existing.accepted.isSome then return tx
  let header ← NativeChildren.loadHeader store owner
  let key := progressKey source owner
  let mut cursor := start source header
  if let some reference ← db.progress key then
    let object ← store.get reference
    match object with
    | .record "eggshell.native.all.progress.v1" [bound, state] =>
      unless bound == owner do throw (IO.userError "All progress root differs")
      cursor ← IO.ofExcept (Cursor.decode (← store.get state))
      unless cursor.source == source && cursor.header == header do
        throw (IO.userError "All progress source/header differs")
    | _ =>
      let _ ← IO.ofExcept (Decision.decode source owner object)
      return ← tx.set (resultKey owner) (some reference)
  let checkpoint := fun cursor => do
    let state ← store.put cursor.encode
    let progress ← store.put (.record "eggshell.native.all.progress.v1" [owner, state])
    db.checkpoint key progress
    observe cursor
  checkpoint cursor
  repeat
    match ← advanceIn store db.session source header cursor 32 with
    | .pending next => cursor := next; checkpoint cursor
    | .complete accepted =>
      let result ← store.put (Decision.encode ⟨source, owner, accepted⟩)
      db.checkpoint key result
      return ← tx.set (resultKey owner) (some result)

def retire (db : Database) (owner : ObjectRef) : IO Unit := do
  let snapshot ← db.snapshot
  unless (← assessWith db.objects.store snapshot.get snapshot.head.identity owner).accepted.isSome do
    throw (IO.userError "cannot retire unpublished All validation")
  NativeChildren.retire db owner
  db.retireProgress (progressKey snapshot.head.identity owner)

end Eggshell.DB.NativeAll

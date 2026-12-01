module

public import Eggshell.DB.NativeStream
public import Eggshell.DB.NativeWrite
public import Eggshell.Matcher

@[expose] public section
namespace Eggshell.DB.NativeOrientation
open Storage GraphCodec StoredMeaning

private theorem semantic_semantic : (Authority.semantic == .semantic) = true := rfl
private theorem semantic_exact : (Authority.semantic == .exact) = false := rfl
private theorem exact_semantic : (Authority.exact == .semantic) = false := rfl
private theorem exact_exact : (Authority.exact == .exact) = true := rfl
attribute [local simp] semantic_semantic semantic_exact exact_semantic exact_exact

/-- Exactly two Semantic positions followed only by Exact provenance. No
payload is needed to recover the orientation of an Occurrence. -/
inductive State (α : Type) where
  | first
  | second (first : α)
  | suffix (first second : α)
  | rejected
  deriving BEq, DecidableEq, Lean.ToJson, Lean.FromJson

def State.step : State α → Authority × α → State α
  | .first, (.semantic, value) => .second value
  | .second a, (.semantic, value) => .suffix a value
  | .suffix a b, (.exact, _) => .suffix a b
  | _, _ => .rejected

def State.result : State α → Option (α × α)
  | .suffix a b => some (a, b)
  | _ => none

def State.failed : State α → Bool
  | .rejected => true
  | _ => false

def parse (refs : List (Authority × α)) : Option (α × α) :=
  (refs.foldl State.step .first).result

theorem rejected_fold (refs : List (Authority × α)) :
    refs.foldl State.step .rejected = .rejected := by
  induction refs with
  | nil => rfl
  | cons head tail ih => cases head with | mk authority value => cases authority <;> exact ih

theorem suffix_fold (refs : List (Authority × α)) (first second : α) :
    (refs.foldl State.step (.suffix first second)).result =
      if refs.all (fun ref => ref.1 == .exact) then some (first, second) else none := by
  induction refs with
  | nil => rfl
  | cons head tail ih =>
    rcases head with ⟨authority, value⟩
    cases authority with
    | semantic => simp [State.step, rejected_fold, State.result]
    | exact => simpa only [List.foldl_cons, State.step, List.all_cons, exact_exact, Bool.true_and] using ih

theorem parse_shape (refs : List (Authority × α)) :
    parse refs = match refs with
      | (.semantic, first) :: (.semantic, second) :: rest =>
          if rest.all (fun ref => ref.1 == .exact) then some (first, second) else none
      | _ => none := by
  cases refs with
  | nil => rfl
  | cons head tail =>
    rcases head with ⟨authority, first⟩
    cases authority with
    | exact => simp [parse, State.step, rejected_fold, State.result]
    | semantic =>
      cases tail with
      | nil => rfl
      | cons head rest =>
        rcases head with ⟨authority, second⟩
        cases authority with
        | exact => simp [parse, State.step, rejected_fold, State.result]
        | semantic => exact suffix_fold rest first second

theorem exact_values_present (refs : List Ref) :
    (Relation.exactValues refs).isSome = refs.all (fun ref => ref.1 == .exact) := by
  induction refs with
  | nil => rfl
  | cons head tail ih =>
    rcases head with ⟨authority, value⟩
    cases authority <;> simp [Relation.exactValues, ih]

private theorem prefix_drop (p : α → Bool) (items : List α) :
    items.takeWhile p ++ items.drop (items.takeWhile p).length = items := by
  induction items with
  | nil => rfl
  | cons head tail ih => cases test : p head <;> simp [test, ih]

theorem split_sound (refs : List Ref) (meanings occurrences : List Value)
    (found : Relation.splitOccurrence refs = some (meanings, occurrences)) :
    refs = meanings.map Ref.semantic ++ occurrences.map Ref.exact := by
  cases refs with
  | nil => simp [Relation.splitOccurrence] at found
  | cons head tail =>
    let refs := head :: tail
    let semantic := refs.takeWhile (fun ref => ref.1 == .semantic)
    let exact := refs.drop semantic.length
    change (match Relation.semanticValues semantic, Relation.exactValues exact with
      | some [], _ => none
      | some meanings, some occurrences => some (meanings, occurrences)
      | _, _ => none) = some (meanings, occurrences) at found
    cases sem : Relation.semanticValues semantic with
    | none => simp [sem] at found
    | some values =>
      cases values with
      | nil => simp [sem] at found
      | cons first rest =>
        cases ex : Relation.exactValues exact with
        | none => simp [sem, ex] at found
        | some values =>
          have eq : (first :: rest, values) = (meanings, occurrences) := by
            simpa [sem, ex] using found
          cases eq
          rw [← Relation.semanticValues_sound sem, ← Relation.exactValues_sound ex]
          exact (prefix_drop (fun ref : Ref => ref.1 == .semantic) refs).symm

theorem split_prefix (first second : Value) (rest : List Ref)
    (valid : rest.all (fun ref => ref.1 == .exact) = true) :
    ∃ occurrences, Relation.splitOccurrence
      ((.semantic, first) :: (.semantic, second) :: rest) = some ([first, second], occurrences) := by
  have present : (Relation.exactValues rest).isSome = true := by
    rw [exact_values_present]; exact valid
  obtain ⟨occurrences, found⟩ := Option.isSome_iff_exists.mp present
  have shape := Relation.exactValues_sound found
  subst rest
  have take : (occurrences.map Ref.exact).takeWhile (fun ref => ref.1 == .semantic) = [] := by
    cases occurrences <;> rfl
  exact ⟨occurrences, by
    simp [Relation.splitOccurrence, List.takeWhile_cons, take, Relation.semanticValues, found]⟩

/-- Refinement of the current native Matcher's occurrence parser, including
rejection of additional Semantic positions and interleaved provenance. -/
theorem parse_split (refs : List Ref) :
    parse refs = (Relation.splitOccurrence refs).bind (fun (meanings, _) =>
      match meanings with | [first, second] => some (first, second) | _ => none) := by
  cases split : Relation.splitOccurrence refs with
  | none =>
    simp only [Option.bind_none]
    rw [parse_shape]
    split
    · rename_i original first second rest
      split
      · rename_i valid
        obtain ⟨occurrences, found⟩ := split_prefix first second rest valid
        simp [split] at found
      · rfl
    · rfl
  | some pair =>
    rcases pair with ⟨meanings, occurrences⟩
    have shape := split_sound refs meanings occurrences split
    rw [shape, parse_shape]
    simp only [Option.bind_some]
    cases meanings with
    | nil => cases occurrences <;> rfl
    | cons first rest =>
      cases rest with
      | nil => cases occurrences <;> rfl
      | cons second rest =>
        cases rest with
        | nil => simp [Ref.semantic, Ref.exact]
        | cons third rest => simp [Ref.semantic]

def orientedFor (first second : Value) (occurrence : Value) : Bool :=
  match occurrence with
  | .apply .occurrence args => (parse args.toList).any fun pair => pair.1 == first && pair.2 == second
  | _ => false

theorem matches_exact (edge : OutcomeEdge) (occurrence : Value) :
    orientedFor edge.outcome edge.work occurrence = Matcher.nativeOccurrenceFor edge occurrence := by
  cases occurrence with
  | atom => rfl
  | apply operator args =>
    cases operator <;> try rfl
    simp only [orientedFor, Matcher.nativeOccurrenceFor, parse_split]
    cases Relation.splitOccurrence args.toList with
    | none => rfl
    | some pair =>
      rcases pair with ⟨meanings, occurrences⟩
      cases meanings with
      | nil => rfl
      | cons first rest =>
        cases rest with
        | nil => rfl
        | cons second rest => cases rest <;> rfl

inductive StateMeaning (image : Image) : State ObjectRef → State Value → Prop where
  | first : StateMeaning image .first .first
  | second (first : ValueAt image ref value) : StateMeaning image (.second ref) (.second value)
  | suffix (firstAt : ValueAt image a first) (secondAt : ValueAt image b second) :
      StateMeaning image (.suffix a b) (.suffix first second)
  | rejected : StateMeaning image .rejected .rejected

inductive PairMeaning (image : Image) : Option (ObjectRef × ObjectRef) → Option (Value × Value) → Prop where
  | none : PairMeaning image none none
  | some (firstAt : ValueAt image a first) (secondAt : ValueAt image b second) :
      PairMeaning image (some (a, b)) (some (first, second))

theorem step_meaning (image : Image) (state : StateMeaning image stored native)
    (authority : Authority) (value : ValueAt image ref body) :
    StateMeaning image (stored.step (authority, ref)) (native.step (authority, body)) := by
  cases state <;> cases authority <;> constructor <;> assumption

theorem fold_meaning (image : Image) (refs : List (Authority × ObjectRef)) (values : List Ref)
    (inputs : NativeWrite.ReferencesAt image refs values)
    (state : StateMeaning image stored native) :
    StateMeaning image (refs.foldl State.step stored) (values.foldl State.step native) := by
  induction inputs generalizing stored native with
  | nil => exact state
  | cons authority reference body refs values meaning tail ih =>
    exact ih (step_meaning image state authority meaning)

theorem result_meaning (image : Image) (meaning : StateMeaning image stored native) :
    PairMeaning image stored.result native.result := by
  cases meaning <;> constructor <;> assumption

theorem parse_meaning (image : Image) (refs : List (Authority × ObjectRef)) (values : List Ref)
    (inputs : NativeWrite.ReferencesAt image refs values) :
    PairMeaning image (parse refs) (parse values) := by
  exact result_meaning image (fold_meaning image refs values inputs .first)

/-- Frame soundness is required only at cells actually visited. Requiring a
successful Ref decoder at every object in the database would be impossible:
Atom/Value records are also legitimate members of that same image. -/
inductive CheckedChain (image : Image) (read : (owner : ObjectRef) → NativeStream.Step owner) :
    ObjectRef → List (Authority × ObjectRef) → Prop where
  | nil (empty : read owner = .nil) (stored : At image owner RefFrame.nil.encode) :
      CheckedChain image read owner []
  | cons (cell : read owner = .cons authority value tail lower)
      (stored : At image owner (RefFrame.cons authority value tail).encode)
      (rest : CheckedChain image read tail refs) :
      CheckedChain image read owner ((authority, value) :: refs)

theorem CheckedChain.chain {image : Image} {read : (owner : ObjectRef) → NativeStream.Step owner}
    {owner : ObjectRef} {refs : List (Authority × ObjectRef)}
    (checked : CheckedChain image read owner refs) :
    NativeStream.Chain read owner refs := by
  induction checked with
  | nil empty _ => exact .nil empty
  | cons cell _ _ ih => exact .cons cell ih

/-- The physical metadata stream preserves the exact ordered native list.
Atom bodies appear only in the interpretation, never in the read interface. -/
theorem chain_meaning (image : Image) (read : (owner : ObjectRef) → NativeStream.Step owner)
    (chain : CheckedChain image read owner refs) (native : RefsAt image owner values) :
    NativeWrite.ReferencesAt image refs values.toList := by
  induction chain generalizing values with
  | nil _ stored =>
    cases native with
    | nil => exact .nil
    | cons other _ _ => cases refs_frame_unique stored other
  | @cons owner authority value tail lower refs _ stored _ ih =>
    obtain ⟨body, suffix, valueAt, tailAt, eq⟩ :=
      NativeStream.cons_meaning image owner authority value tail stored native
    have tailMeaning := ih tailAt
    rw [eq]
    cases authority <;> exact .cons _ _ _ _ _ valueAt tailMeaning

/-- A pause retains two references at most, and the exact unvisited suffix.
Reaching a page boundary never means that orientation was rejected. -/
structure Cursor where
  refs : ObjectRef
  state : State ObjectRef := .first
  deriving Lean.ToJson, Lean.FromJson

inductive Progress where
  | pending (cursor : Cursor)
  | complete (pair : Option (ObjectRef × ObjectRef))
  deriving Lean.ToJson, Lean.FromJson

structure Page (budget : Nat) where
  next : Progress
  reads : Nat
  bounded : reads ≤ budget

def advanceM [Monad m] (read : (owner : ObjectRef) → m (NativeStream.Step owner)) :
    (budget : Nat) → Cursor → m (Page budget)
  | 0, cursor => pure ⟨.pending cursor, 0, Nat.le_refl 0⟩
  | budget + 1, cursor => do
    match ← read cursor.refs with
    | .nil => pure ⟨.complete cursor.state.result, 1, by omega⟩
    | .cons authority value tail _ =>
      let state := cursor.state.step (authority, value)
      if state.failed then pure ⟨.complete none, 1, by omega⟩ else
        let page ← advanceM read budget ⟨tail, state⟩
        pure ⟨page.next, page.reads + 1, Nat.succ_le_succ page.bounded⟩

def startPlan (owner : ObjectRef) : Query.Plan ObjectRef Object (Except String Progress) :=
  .read owner fun stored => .done do
    let some object := stored | throw "missing occurrence Value frame"
    match ← ValueFrame.decode object with
    | .apply .occurrence args => pure (.pending ⟨args, .first⟩)
    | _ => pure (.complete none)

def start (store : ObjectStore) (owner : ObjectRef) : IO Progress := do
  let result ← Query.runM (m := IO) (fun ref => some <$> store.get ref) (startPlan owner)
  IO.ofExcept result.value

theorem start_reads (database : ObjectRef → Option Object) (owner : ObjectRef) :
    (Query.run database (startPlan owner)).reads = [⟨owner, database owner⟩] := rfl

theorem start_occurrence (image : Image) (owner : ObjectRef) (args : Refs)
    (native : ValueAt image owner (.apply .occurrence args)) :
    ∃ storedArgs, RefsAt image storedArgs args ∧
      (Query.run (fun ref => image ref.id) (startPlan owner)).value =
        .ok (.pending ⟨storedArgs, .first⟩) := by
  cases native with
  | apply stored refs =>
    refine ⟨_, refs, ?_⟩
    simp only [At] at stored
    simp only [startPlan, Query.run, stored, value_frame_roundtrip]
    rfl

def advance (store : ObjectStore) (cursor : Cursor) (budget : Nat := 32) : IO (Page budget) :=
  advanceM (NativeStream.load store) budget cursor

def Resolves (read : (owner : ObjectRef) → NativeStream.Step owner)
    (expected : Option (ObjectRef × ObjectRef)) : Progress → Prop
  | .complete result => result = expected
  | .pending cursor => ∃ refs, NativeStream.Chain read cursor.refs refs ∧
      (refs.foldl State.step cursor.state).result = expected

/-- Every budget, including zero, either returns the exact complete answer
or a continuation with that same answer. No timeout becomes a false negative. -/
theorem advance_preserves (read : (owner : ObjectRef) → NativeStream.Step owner)
    (budget : Nat) (cursor : Cursor) (refs : List (Authority × ObjectRef))
    (chain : NativeStream.Chain read cursor.refs refs) :
    Resolves read (refs.foldl State.step cursor.state).result
      (advanceM (m := Id) (fun ref => pure (read ref)) budget cursor).run.next := by
  induction budget generalizing cursor refs with
  | zero => exact ⟨refs, chain, rfl⟩
  | succ budget ih =>
    cases chain with
    | nil empty => simp [advanceM, empty, Resolves]
    | @cons _ authority value tail lower rest cell tailChain =>
      simp only [advanceM, Id.run_bind, Id.run_pure, cell]
      split
      · rename_i failed
        have reject : cursor.state.step (authority, value) = .rejected := by
          cases state : cursor.state.step (authority, value) <;> simp_all [State.failed]
        simp [Resolves, List.foldl_cons, reject, rejected_fold, State.result]
      · exact ih ⟨tail, cursor.state.step (authority, value)⟩ rest tailChain

/-- A completed page is interpreted through the original native parser.
This joins physical frame soundness, ordered traversal and the Matcher
refinement without assuming that a finite content digest is injective. -/
theorem completed_meaning (image : Image) (read : (owner : ObjectRef) → NativeStream.Step owner)
    (chain : CheckedChain image read owner refs) (native : RefsAt image owner values)
    (budget : Nat) (pair : Option (ObjectRef × ObjectRef))
    (finished : (advanceM (m := Id) (fun ref => pure (read ref)) budget ⟨owner, .first⟩).run.next =
      .complete pair) :
    PairMeaning image pair (parse values.toList) := by
  have resolves := advance_preserves read budget ⟨owner, .first⟩ refs chain.chain
  rw [finished] at resolves
  change pair = parse refs at resolves
  rw [resolves]
  exact parse_meaning image refs values.toList (chain_meaning image read chain native)

/-- Reference identity is sufficient for a positive native orientation.
Unequal references are deliberately not a negative equality judgment: imported
byte trees may encode equal Values differently and need their equality layer. -/
theorem same_references_sound (image : Image) (a b : ObjectRef) (first second : Value)
    (expectedFirst : ValueAt image a first) (expectedSecond : ValueAt image b second)
    (meaning : PairMeaning image (some (a, b)) pair) :
    pair = some (first, second) := by
  cases meaning with
  | some actualFirst actualSecond =>
    rw [expectedFirst.unique actualFirst, expectedSecond.unique actualSecond]

inductive Decision where
  | known (native : Bool)
  | needsEquality (first second : ObjectRef)
  deriving BEq, DecidableEq

def classify (outcome work : ObjectRef) : Option (ObjectRef × ObjectRef) → Decision
  | none => .known false
  | some pair => if pair = (outcome, work) then .known true
    else .needsEquality pair.1 pair.2

/-- A missing comparison is unresolved. Either proved mismatch suffices to
reject a pair, but a positive orientation requires both exact equalities. -/
def combine (first second : Option Bool) : Option Bool :=
  match first, second with
  | some false, _ | _, some false => some false
  | some true, some true => some true
  | _, _ => none

theorem combine_exact (first second : Option Bool) (a b result : Bool)
    (firstExact : ∀ value, first = some value → value = a)
    (secondExact : ∀ value, second = some value → value = b)
    (completed : combine first second = some result) : result = (a && b) := by
  cases first with
  | none =>
    cases second with
    | none => cases completed
    | some value =>
      have bound := secondExact value rfl
      subst b
      cases value <;> cases completed
      cases a <;> rfl
  | some value =>
    have bound := firstExact value rfl
    subst a
    cases second with
    | none => cases value <;> cases completed; rfl
    | some other =>
      have bound := secondExact other rfl
      subst b
      cases value <;> cases other <;> cases completed <;> rfl

/-- The caller's comparison resolver uses the bounded native equality job.
It returns none while that job is pending; this reader never blocks until
an entire body has been compared. Shared refs need no comparison job. -/
def resolveWith (compare : ObjectRef → ObjectRef → IO (Option Bool))
    (outcome work : ObjectRef) (pair : Option (ObjectRef × ObjectRef)) : IO Decision := do
  match classify outcome work pair with
  | .known result => pure (.known result)
  | .needsEquality a b =>
    let first ← if outcome = a then pure (some true) else compare outcome a
    if first == some false then return .known false
    let second ← if work = b then pure (some true) else compare work b
    pure <| match combine first second with
      | some result => .known result
      | none => .needsEquality a b

/-- Every decided result is sound. A different representation of equal
bytes cannot be classified as non-native merely because its refs differ. -/
theorem classified_exact (image : Image) (outcome work : ObjectRef) (first second : Value)
    (expectedFirst : ValueAt image outcome first) (expectedSecond : ValueAt image work second)
    (meaning : PairMeaning image pair values) (result : Bool)
    (decided : classify outcome work pair = .known result) :
    result = values.any (fun pair => pair.1 == first && pair.2 == second) := by
  cases pair with
  | none =>
    cases meaning
    simp [classify] at decided
    cases decided
    rfl
  | some pair =>
    simp only [classify] at decided
    split at decided
    · rename_i same
      subst pair
      have eq := same_references_sound image outcome work first second expectedFirst expectedSecond meaning
      rw [eq]
      cases decided
      simp
    · cases decided

/-- End-to-end semantic statement for every decided metadata page: its
answer is precisely the old Matcher's judgment for the native Occurrence.
The checked chain mentions only visited cells; no body read or globally
successful decoder is assumed. Equality still needing work is not decided. -/
theorem completed_matches (image : Image) (read : (owner : ObjectRef) → NativeStream.Step owner)
    (chain : CheckedChain image read owner refs) (native : RefsAt image owner values)
    (edge : OutcomeEdge) (outcome work : ObjectRef)
    (outcomeAt : ValueAt image outcome edge.outcome) (workAt : ValueAt image work edge.work)
    (budget : Nat) (pair : Option (ObjectRef × ObjectRef)) (result : Bool)
    (finished : (advanceM (m := Id) (fun ref => pure (read ref)) budget ⟨owner, .first⟩).run.next =
      .complete pair)
    (decided : classify outcome work pair = .known result) :
    Matcher.nativeOccurrenceFor edge (.apply .occurrence values) = result := by
  have meaning := completed_meaning image read chain native budget pair finished
  have compared := classified_exact image outcome work edge.outcome edge.work
    outcomeAt workAt meaning result decided
  rw [← matches_exact]
  exact compared.symm

end Eggshell.DB.NativeOrientation

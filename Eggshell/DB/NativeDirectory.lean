module

public import Eggshell.DB.NativeSource

@[expose] public section
namespace Eggshell.DB.NativeDirectory
open Storage NativeSource Plugin

/-- Unknown evidence cannot authorize either Boolean answer. A known negative
conjunct still rejects a conjunction containing other unknown evidence. -/
def meet : Option Bool → Option Bool → Option Bool
  | some false, _ | _, some false => some false
  | some true, some true => some true
  | _, _ => none

def Sound (observed : Option Bool) (answer : Bool) : Prop :=
  observed = none ∨ observed = some answer

theorem meet_sound (left : Sound a x) (right : Sound b y) : Sound (meet a b) (x && y) := by
  rcases left with rfl | rfl <;> rcases right with rfl | rfl <;>
    cases x <;> cases y <;> simp [Sound, meet]

theorem known_native_directory (native parent : Option String) (cwd : String) :
    Sound (native.map (· == cwd)) ((native <|> parent) == some cwd) := by
  cases native with
  | none => exact Or.inl rfl
  | some path => exact Or.inr (by simp)

structure State where
  seen : Bool := false
  result : Option Bool := some true
  deriving BEq, DecidableEq

def State.push (cwd : String) (state : State) (directory : Option String) : State :=
  ⟨true, meet state.result (directory.map (· == cwd))⟩

def State.finish (cwd : String) (state : State) : Option Assessment :=
  (if (System.FilePath.mk cwd).isAbsolute && state.seen then state.result else some false).map
    (fun accepts => ⟨accepts, false⟩)

theorem State.fold_seen (cwd : String) (state : State) (directories : List (Option String)) :
    (directories.foldl (State.push cwd) state).seen = (state.seen || !directories.isEmpty) := by
  induction directories generalizing state with
  | nil => simp
  | cons head tail ih =>
    rw [List.foldl_cons, ih]
    simp [State.push]

theorem State.fold_refines (cwd : String) (items : List α)
    (observed : α → Option String) (authoritative : α → Bool)
    (evidence : ∀ item ∈ items, Sound ((observed item).map (· == cwd)) (authoritative item))
    (state : State) (answer : Bool)
    (sound : Sound state.result answer) :
    Sound ((items.map observed).foldl (State.push cwd) state).result
      (answer && items.all authoritative) := by
  induction items generalizing state answer with
  | nil => simpa using sound
  | cons item rest ih =>
    have next := meet_sound sound (evidence item (by simp))
    simpa only [List.map_cons, List.foldl_cons, List.all_cons, Bool.and_assoc] using
      ih (fun item member => evidence item (by simp [member]))
        (state.push cwd (observed item)) _ next

theorem State.fold_sound (cwd : String) (items : List α)
    (native parent : α → Option String) (state : State) (answer : Bool)
    (sound : Sound state.result answer) :
    Sound ((items.map native).foldl (State.push cwd) state).result
      (answer && items.all (fun item => (native item <|> parent item) == some cwd)) :=
  fold_refines cwd items native (fun item => (native item <|> parent item) == some cwd)
    (fun item _ => known_native_directory (native item) (parent item) cwd) state answer sound

/-- A completed directory decision agrees with the existing free-text source
policy, including native-first metadata precedence and unknown parent schemas.
This is not a new classifier, and this mode never certifies completed Work. -/
theorem source_policy_exact (cwd current : String) (edge : OutcomeEdge)
    (observed : Value → Option String)
    (evidence : ∀ item ∈ edge.observations, Sound ((observed item).map (· == cwd))
      ((SourceBoundary.nativeCwd edge item <|> SourceBoundary.parentCwd edge item) == some cwd))
    (assessment : Assessment)
    (complete : ((edge.observations.map observed).foldl
      (State.push cwd) {}).finish cwd = some assessment) :
    assessment = ⟨(SourceBoundary.policy cwd current false).accepts edge, false⟩ := by
  have sound := State.fold_refines cwd edge.observations observed
    (fun item => (SourceBoundary.nativeCwd edge item <|> SourceBoundary.parentCwd edge item) == some cwd)
    evidence {} true (Or.inr rfl)
  simp only [Bool.true_and] at sound
  have seen := State.fold_seen cwd ({} : State)
    (edge.observations.map observed)
  simp only [Bool.false_or, List.isEmpty_map] at seen
  unfold State.finish at complete
  rw [seen] at complete
  by_cases admitted : ((System.FilePath.mk cwd).isAbsolute && !edge.observations.isEmpty) = true
  · simp only [admitted, ↓reduceIte] at complete
    rcases sound with unknown | known
    · simp [unknown] at complete
    · rw [known] at complete
      have same := Option.some.inj complete
      subst assessment
      congr 1
      simp [SourceBoundary.policy, SourceBoundary.sameDirectory, admitted]
  · have rejected : ((System.FilePath.mk cwd).isAbsolute && !edge.observations.isEmpty) = false := by
      simpa using admitted
    simp only [rejected, Bool.false_eq_true, ↓reduceIte, Option.map_some] at complete
    have same := Option.some.inj complete
    subst assessment
    simp [SourceBoundary.policy, SourceBoundary.sameDirectory, rejected]

theorem native_policy_exact (cwd current : String) (edge : OutcomeEdge) (assessment : Assessment)
    (complete : ((edge.observations.map (SourceBoundary.nativeCwd edge)).foldl
      (State.push cwd) {}).finish cwd = some assessment) :
    assessment = ⟨(SourceBoundary.policy cwd current false).accepts edge, false⟩ :=
  source_policy_exact cwd current edge (SourceBoundary.nativeCwd edge)
    (fun item _ => known_native_directory (SourceBoundary.nativeCwd edge item)
      (SourceBoundary.parentCwd edge item) cwd) assessment complete

theorem never_certifies (cwd : String) (state : State) (assessment : Assessment)
    (complete : state.finish cwd = some assessment) : assessment.certifies = false := by
  unfold State.finish at complete
  cases decision : (if (System.FilePath.mk cwd).isAbsolute && state.seen then state.result else some false) with
  | none => rw [decision] at complete; contradiction
  | some value =>
    simp only [decision, Option.map_some, Option.some.injEq] at complete
    rw [← complete]

/-- Parent turns record [requested Work, final Outcome], followed by exactly
three Exact fields. The directory is the third, not a guessed path from Work. -/
structure Parent (α : Type) where
  work : α
  outcome : α
  cwd : α

def decodeParent : List (Authority × α) → Option (Parent α)
  | [(.semantic, work), (.semantic, outcome), (.exact, _), (.exact, _), (.exact, cwd)] =>
    some ⟨work, outcome, cwd⟩
  | _ => none

theorem parent_decode_bounded (refs : List (Authority × α)) (parent : Parent α)
    (found : decodeParent refs = some parent) : refs.length = 5 := by
  unfold decodeParent at found
  split at found <;> simp_all

theorem parent_prefix_exact (read : (owner : ObjectRef) → NativeStream.Step owner)
    (chain : NativeStream.Chain read owner refs) :
    ((prefixM (m := Id) (fun ref => pure (read ref)) 5 owner).run.items.bind decodeParent) =
      decodeParent refs := by
  rw [prefix_exact read chain]
  split
  · rfl
  · rename_i large
    cases decoded : decodeParent refs with
    | none => rfl
    | some parent => have := parent_decode_bounded refs parent decoded; omega

theorem parent_cwd_exact (edge : OutcomeEdge) (exact : List Value) :
    (decodeParent ([.semantic edge.work, .semantic edge.outcome] ++ exact.map Ref.exact)).bind
      (fun parent => Matcher.atomText? parent.cwd) =
      SourceBoundary.parentCwd edge (NativeSource.nativeOccurrence edge.outcome edge.work exact) := by
  simp only [SourceBoundary.parentCwd, NativeSource.nativeOccurrence, Value.applyList,
    Refs.toList_ofList, split_occurrence_pair]
  simp only [bind, Option.bind, bne_self_eq_false, Bool.false_eq_true, ↓reduceIte]
  cases exact with
  | nil => rfl
  | cons a rest =>
    cases rest with
    | nil => rfl
    | cons b rest =>
      cases rest with
      | nil => rfl
      | cons c rest => cases rest <;> rfl

/-- This preference is the source policy's own precedence. Equal Work/Outcome
can make both orientations true; the native schema must still win. -/
def preferDirectory (native parent : Option String) : Option String := native <|> parent

theorem directory_precedence (native parent : Option String) (cwd : String) :
    Sound ((preferDirectory native parent).map (· == cwd))
      ((native <|> parent) == some cwd) := by
  cases native <;> cases parent <;> simp [preferDirectory, Sound]

theorem native_directory_wins (native : String) (parent : Option String) :
    preferDirectory (some native) parent = some native := rfl

theorem directory_policy_exact (cwd current : String) (edge : OutcomeEdge)
    (assessment : Assessment)
    (complete : ((edge.observations.map (fun observation => preferDirectory
      (SourceBoundary.nativeCwd edge observation) (SourceBoundary.parentCwd edge observation))).foldl
      (State.push cwd) {}).finish cwd = some assessment) :
    assessment = ⟨(SourceBoundary.policy cwd current false).accepts edge, false⟩ :=
  source_policy_exact cwd current edge _
    (fun observation _ => directory_precedence (SourceBoundary.nativeCwd edge observation)
      (SourceBoundary.parentCwd edge observation) cwd) assessment complete

def readParentWith (store : ObjectStore) (owner : Owner) (observation : ObjectRef)
    (byteBudget : Nat) (compare : ObjectRef → ObjectRef → IO (Option Bool)) :
    IO (Except Need (Option String)) := do
  let .apply .occurrence args ← IO.ofExcept (GraphCodec.ValueFrame.decode (← store.get observation)) |
    return .ok none
  let projection ← prefixM (NativeStream.load store) 5 args
  let some parent := projection.items.bind decodeParent | return .ok none
  match ← NativeOrientation.resolveWith compare owner.envelope.work owner.envelope.outcome
      (some (parent.work, parent.outcome)) with
  | .known false => return .ok none
  | .needsEquality a b => return .error (.needsEquality a b)
  | .known true => pure ()
  match ← readText store parent.cwd byteBudget with
  | .overBudget ref => pure (.error (.overBudget ref))
  | .value text => pure (.ok text)

/-- Native metadata has precedence; only a completed native miss tries the
parent schema. Oversized or unresolved native metadata cannot be bypassed by
a parent match. Comparison pages retain their durable checkpointing. -/
def inspect (store : ObjectStore) (owner : Owner) (observation : ObjectRef)
    (byteBudget : Nat)
    (comparison : Option (ObjectRef → ObjectRef → IO (Option Bool)) := none) :
    IO (Option String) := do
  repeat
    match ← NativeSource.readWith store owner.envelope.outcome owner.envelope.work ""
        observation byteBudget (comparison.getD (fun _ _ => pure none)) false with
    | .ok evidence =>
      if evidence.cwd.isSome then return evidence.cwd
      match ← readParentWith store owner observation byteBudget
          (comparison.getD (fun _ _ => pure none)) with
      | .ok parent => return preferDirectory evidence.cwd parent
      | .error (.overBudget _) => return none
      | .error (.needsEquality ..) => if comparison.isNone then return none
    | .error (.overBudget _) => return none
    | .error (.needsEquality ..) => if comparison.isNone then return none

/-- Constant-size aggregation over the native Exact reference stream. The
store supplies page/deadline checks; no Outcome body or observation list is
materialized. The returned unknown leaves full source checking responsible. -/
def assess (head : Head) (store : ObjectStore) (owner : Owner) (cwd : String)
    (byteBudget : Nat)
    (comparison : Option (ObjectRef → ObjectRef → IO (Option Bool)) := none) :
    IO (Option Assessment) := do
  unless head == owner.snapshot do throw (IO.userError "directory owner belongs to another snapshot")
  let state ← (NativeStream.source store owner.envelope.observations).foldAll ({} : State)
    fun state item => do
      unless item.1 == .exact do throw (IO.userError "directory observation is not Exact")
      pure (state.push cwd (← inspect store owner item.2 byteBudget comparison))
  pure (state.finish cwd)

end Eggshell.DB.NativeDirectory

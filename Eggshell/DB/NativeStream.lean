module

public import Eggshell.DB.NativeFrame
public import Eggshell.DemandSolver

@[expose] public section
namespace Eggshell.DB.NativeStream
open Storage GraphCodec StoredMeaning DemandSolver

/-- A decoded native reference cell carries the structural decrease needed
to traverse without a guessed iteration limit or a resident reference list. -/
inductive Step (owner : ObjectRef) where
  | nil
  | cons (authority : Authority) (value tail : ObjectRef) (lower : tail.height < owner.height)

def Step.frame : Step owner → RefFrame
  | .nil => .nil
  | .cons authority value tail _ => .cons authority value tail

def inspect (owner : ObjectRef) : Query.Plan ObjectRef Object (Except String (Step owner)) :=
  .read owner fun stored => .done <| match stored with
    | none => .error "missing native reference cell"
    | some object => match RefFrame.decode object with
      | .error error => .error error
      | .ok .nil => .ok .nil
      | .ok (.cons authority value tail) =>
        if lower : tail.height < owner.height then .ok (.cons authority value tail lower)
        else .error "native reference cell does not decrease in height"

def load (store : ObjectStore) (owner : ObjectRef) : IO (Step owner) := do
  let result ← Query.runM (m := IO) (fun ref => some <$> store.get ref) (inspect owner)
  IO.ofExcept result.value

/-- Each recursive call consumes one native reference frame. Neither its
Value payload nor any following cell is read before the consumer asks for it.
The accepted metadata height proves termination even for malformed imports. -/
def fold [Monad m] (read : (owner : ObjectRef) → m (Step owner))
    (owner : ObjectRef) (state : σ) (consume : σ → Authority × ObjectRef → m (ForInStep σ)) : m σ := do
  match ← read owner with
  | .nil => pure state
  | .cons authority value tail _lower =>
    match ← consume state (authority, value) with
    | .done result => pure result
    | .yield result => fold read tail result consume
termination_by owner.height

def source (store : ObjectStore) (owner : ObjectRef) : Stream IO (Authority × ObjectRef) where
  fold initial consume := fold (load store) owner initial consume

/-- The finite ordered reference chain is a specification only. Runtime
traversal retains one cell and the consumer's state. -/
inductive Chain (read : (owner : ObjectRef) → Step owner) : ObjectRef → List (Authority × ObjectRef) → Prop where
  | nil (empty : read owner = .nil) : Chain read owner []
  | cons (cell : read owner = .cons authority value tail lower) (rest : Chain read tail refs) :
      Chain read owner ((authority, value) :: refs)

/-- Exact ordered fold, including early termination. This is the same total
fold used by `source`, interpreted with pure reads; the IO loader executes
`inspect`, whose accepted cells are proved sound below. -/
theorem fold_chain (read : (owner : ObjectRef) → Step owner)
    (chain : Chain read owner refs) (state : σ)
    (consume : σ → Authority × ObjectRef → ForInStep σ) :
    (fold (m := Id) (fun ref => pure (read ref)) owner state
      (fun current item => pure (consume current item))).run =
      (forIn refs state (fun item current => (pure (consume current item) : Id (ForInStep σ)))).run := by
  induction chain generalizing state with
  | nil empty =>
    rw [fold]
    simp [empty]
  | @cons owner authority value tail lower refs cell rest ih =>
    rw [fold]
    simp only [Id.run_bind, Id.run_pure, cell, List.forIn_cons]
    cases consume state (authority, value) with
    | done result => simp
    | yield result => exact ih result

theorem inspect_reads (database : ObjectRef → Option Object) (owner : ObjectRef) :
    (Query.run database (inspect owner)).reads = [⟨owner, database owner⟩] := rfl

/-- An accepted cell is exactly the decoded authority-tagged native frame,
not a body-dependent reconstruction or a digest-equality assumption. -/
theorem inspect_sound (image : Image) (owner : ObjectRef) (step : Step owner)
    (found : (Query.run (fun ref => image ref.id) (inspect owner)).value = .ok step) :
    At image owner step.frame.encode := by
  cases present : image owner.id with
  | none => simp [inspect, Query.run, present] at found
  | some object =>
    cases decoded : RefFrame.decode object with
    | error error => simp [inspect, Query.run, present, decoded] at found
    | ok frame =>
      have stored : At image owner frame.encode := by
        change image owner.id = _
        rw [reference_frame_decode_sound object frame decoded]
        exact present
      cases frame with
      | nil =>
        have same : Step.nil = step := by simpa [inspect, Query.run, present, decoded] using found
        cases same
        exact stored
      | cons authority value tail =>
        by_cases lower : tail.height < owner.height
        · have same : Step.cons authority value tail lower = step := by
            simpa [inspect, Query.run, present, decoded, lower] using found
          cases same
          exact stored
        · simp [inspect, Query.run, present, decoded, lower] at found

theorem step_decreases (step : Step owner) (authority : Authority) (value tail : ObjectRef)
    (nonempty : step.frame = .cons authority value tail) : tail.height < owner.height := by
  cases step with
  | nil => cases nonempty
  | cons _ _ _ lower =>
    cases nonempty
    exact lower

/-- A well-formed native interpretation is preserved one cell at a time,
including the Semantic/Exact position and the untouched suffix. -/
theorem cons_meaning (image : Image) (owner : ObjectRef) (authority : Authority) (value tail : ObjectRef)
    (stored : At image owner (RefFrame.cons authority value tail).encode)
    (native : RefsAt image owner refs) :
    ∃ body rest, ValueAt image value body ∧ RefsAt image tail rest ∧
      refs = (match authority with | .semantic => .semantic body rest | .exact => .exact body rest) := by
  cases native with
  | nil other => cases refs_frame_unique stored other
  | cons other head rest =>
    have same := RefFrame.cons.inj (refs_frame_unique stored other)
    rcases same with ⟨rfl, rfl, rfl⟩
    exact ⟨_, _, head, rest, rfl⟩

end Eggshell.DB.NativeStream

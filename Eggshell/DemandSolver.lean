module

public import Eggshell.Applicability

@[expose] public section
namespace Eggshell.DemandSolver

/-- A source supplies rows to a consumer without requiring a resident list.
`done` stops reading immediately, including inside a persisted child sequence. -/
structure Stream (m : Type → Type) (α : Type) where
  fold {σ : Type} : σ → (σ → α → m (ForInStep σ)) → m σ

def Stream.ofList [Monad m] (items : List α) : Stream m α :=
  ⟨fun initial step => forIn items initial (fun item state => step state item)⟩

def Stream.foldAll [Monad m] (source : Stream m α) (initial : σ)
    (step : σ → α → m σ) : m σ :=
  source.fold initial (fun state item => ForInStep.yield <$> step state item)

/-- Filter at the consumer boundary.  Rejected rows are not copied into an
intermediate list, and `.done` from the downstream consumer still stops the
underlying source immediately. -/
def Stream.filter [Monad m] (source : Stream m α) (keep : α → Bool) : Stream m α where
  fold initial step := source.fold initial fun state item =>
    if keep item then step state item else pure (.yield state)

/-- Decode only the row demanded by the consumer. In particular, stopping
the consumer does not decode or read a later row. -/
def Stream.mapM [Monad m] (source : Stream m α) (transform : α → m β) : Stream m β where
  fold initial step := source.fold initial (fun state item => do step state (← transform item))

theorem Stream.filter_foldAll [Monad m] [LawfulMonad m] (source : Stream m α)
    (keep : α → Bool) (initial : σ) (step : σ → α → m σ) :
    (source.filter keep).foldAll initial step =
      source.foldAll initial (fun state item =>
        if keep item then step state item else pure state) := by
  simp only [foldAll, filter]
  congr 1
  funext state item
  split <;> simp

/-- The lazy filter is observationally and structurally equal to filtering a
list first.  This closes proofs against the resident reference semantics while
the executable path avoids allocating that filtered list. -/
theorem Stream.filter_ofList [Monad m] [LawfulMonad m]
    (items : List α) (keep : α → Bool) :
    (Stream.ofList (m := m) items).filter keep =
      Stream.ofList (items.filter keep) := by
  unfold Stream.filter Stream.ofList
  congr 1
  funext σ initial step
  induction items generalizing initial with
  | nil => rfl
  | cons item rest ih =>
    change forIn (item :: rest) initial
      (fun item state => if keep item then step state item else pure (.yield state)) =
      forIn ((item :: rest).filter keep) initial
        (fun item state => step state item)
    rw [List.forIn_cons]
    cases kept : keep item with
    | false => simpa [kept, List.filter_cons] using ih initial
    | true =>
      simp only [kept, ↓reduceIte, List.filter_cons]
      rw [List.forIn_cons]
      apply bind_congr
      intro result
      cases result with
      | done final => rfl
      | yield next => exact ih next


theorem Stream.ofList_foldAll [Monad m] [LawfulMonad m] (items : List α)
    (initial : σ) (step : σ → α → m σ) :
    (Stream.ofList (m := m) items).foldAll initial step = items.foldlM step initial := by
  simp [foldAll, ofList]

/-- All graph access is keyed by the currently visited Work. An indexed
provider can return immutable cursors; neither bodies nor the global graph
occur in this interface. Classification remains a separate policy. -/
structure Provider (m : Type → Type) (work outcome decomposition : Type) where
  outcomes : work → Stream m outcome
  decompositions : work → Stream m decomposition
  children : decomposition → Stream m work
  /-- Stored admission may compare opaque relation references. Its pending
  reads/errors stay in the caller's effect instead of forcing eager bodies
  into a pure classifier or converting an unresolved comparison to false. -/
  classify : work → outcome → m Applicability

/-- The builder may retain sequence roots and precomputed costs instead of
resident edge/child lists. Native list adapters and stored-reference adapters
execute the same solver, including its choice ordering and cycle handling. -/
structure Builder (m : Type → Type) (work outcome decomposition solution outcomes children : Type) where
  emptyOutcomes : m outcomes
  pushOutcome : outcomes → outcome → m outcomes
  emptyChildren : m children
  pushChild : children → solution → m children
  residual : work → outcomes → m solution
  observed : work → outcomes → outcomes → m solution
  decomposed : work → decomposition → outcomes → outcomes → children → m solution
  better : solution → solution → m solution

structure Collected (outcomes : Type) where
  completed : outcomes
  advisory : outcomes
  hasCompleted : Bool := false

def collectStep [Monad m]
    (builder : Builder m work outcome decomposition solution outcomes children)
    (classify : outcome → m Applicability) (state : Collected outcomes) (edge : outcome) :
    m (Collected outcomes) := do
  match ← classify edge with
  | .completed => return {state with completed := ← builder.pushOutcome state.completed edge, hasCompleted := true}
  | .advisory => return {state with advisory := ← builder.pushOutcome state.advisory edge}
  | .irrelevant => pure state

def collect [Monad m]
    (builder : Builder m work outcome decomposition solution outcomes children)
    (classify : outcome → m Applicability) (source : Stream m outcome) : m (Collected outcomes) := do
  let initial := Collected.mk (← builder.emptyOutcomes) (← builder.emptyOutcomes) false
  source.foldAll initial (collectStep builder classify)

/-- A pending/failed admission cannot become retained evidence. -/
theorem collectStep_error
    (builder : Builder (Except ε) work outcome decomposition solution outcomes children)
    (classify : outcome → Except ε Applicability) (state : Collected outcomes)
    (edge : outcome) (error : ε) (failed : classify edge = .error error) :
    collectStep builder classify state edge = .error error := by
  simp only [collectStep, failed]
  rfl

def childrenStep [Monad m]
    (builder : Builder m work outcome decomposition solution outcomes children)
    (visit : work → m (Option solution)) (state : Option children) (child : work) :
    m (ForInStep (Option children)) := do
  let some state := state | return .done none
  let some result ← visit child | return .done none
  return .yield (some (← builder.pushChild state result))

def collectChildren [Monad m]
    (builder : Builder m work outcome decomposition solution outcomes children)
    (visit : work → m (Option solution)) (source : Stream m work) : m (Option children) := do
  source.fold (some (← builder.emptyChildren)) (childrenStep builder visit)

def addChoice [Monad m]
    (builder : Builder m work outcome decomposition solution outcomes children)
    (best : Option solution) (candidate : solution) : m (Option solution) := do
  match best with
  | none => pure (some candidate)
  | some previous => some <$> builder.better previous candidate

def alternative [Monad m]
    (provider : Provider m work outcome decomposition)
    (builder : Builder m work outcome decomposition solution outcomes children)
    (visit : work → m (Option solution)) (current : work) (observed : Collected outcomes)
    (best : Option solution) (edge : decomposition) : m (Option solution) := do
  let descendants ← collectChildren builder visit (provider.children edge)
  match descendants with
  | none => pure best
  | some descendants =>
    addChoice builder best (← builder.decomposed current edge observed.completed observed.advisory descendants)

/-- The traversal retains only the best alternative, not a list of every
candidate solution. Metadata lookups are demanded during traversal, and a
cycle stops before any lookup for that repeated Work. -/
def solve [Monad m] [BEq work]
    (provider : Provider m work outcome decomposition)
    (builder : Builder m work outcome decomposition solution outcomes children) :
    Nat → List work → work → m (Option solution)
  | 0, _, current => do
    some <$> builder.residual current (← builder.emptyOutcomes)
  | fuel + 1, active, current => do
    if active.contains current then return none
    let observed ← collect builder (provider.classify current) (provider.outcomes current)
    let best ← (provider.decompositions current).foldAll none
      (alternative provider builder (solve provider builder fuel (current :: active)) current observed)
    match best with
    | some best => pure (some best)
    | none =>
      if observed.hasCompleted then some <$> builder.observed current observed.completed observed.advisory
      else some <$> builder.residual current observed.advisory

end Eggshell.DemandSolver

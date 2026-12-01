module

public import Eggshell.DemandSolver

@[expose] public section
namespace Eggshell.DemandSolver

/-- Representation change for the executed solver, including accumulator
states and the stable choice operation. No result-equality premise. -/
structure BuilderMap (source : Builder Id w o d s a c)
    (target : Builder Id w o d t b e) where
  solution : s → t
  owners : a → b
  children : c → e
  emptyOwners : owners source.emptyOutcomes = target.emptyOutcomes
  pushOwner : ∀ state edge, owners (source.pushOutcome state edge) = target.pushOutcome (owners state) edge
  emptyChildren : children source.emptyChildren = target.emptyChildren
  pushChild : ∀ state child, children (source.pushChild state child) = target.pushChild (children state) (solution child)
  residual : ∀ work advice, solution (source.residual work advice) = target.residual work (owners advice)
  observed : ∀ work completed advice, solution (source.observed work completed advice) =
    target.observed work (owners completed) (owners advice)
  decomposed : ∀ work edge completed advice descendants,
    solution (source.decomposed work edge completed advice descendants) =
      target.decomposed work edge (owners completed) (owners advice) (children descendants)
  better : ∀ left right, solution (source.better left right) = target.better (solution left) (solution right)

def listProvider (outcomes : w → List o) (decompositions : w → List d)
    (children : d → List w) (classify : w → o → Applicability) : Provider Id w o d :=
  ⟨fun work => .ofList (outcomes work), fun work => .ofList (decompositions work),
    fun edge => .ofList (children edge), classify⟩

namespace BuilderMap

private theorem id_bind (value : Id α) (f : α → Id β) : value >>= f = f value := rfl
private theorem id_pure (value : α) : (pure value : Id α) = value := rfl
private theorem id_map (f : α → β) (value : Id α) : f <$> value = f value := rfl
private theorem id_fold (items : List α) (f : σ → α → Id σ) (state : σ) :
    items.foldlM f state = items.foldl f state := List.idRun_foldlM

variable {source : Builder Id w o d s a c} {target : Builder Id w o d t b e}

def collected (map : BuilderMap source target) (state : Collected a) : Collected b :=
  ⟨map.owners state.completed, map.owners state.advisory, state.hasCompleted⟩

theorem collectStep_map (map : BuilderMap source target) (classify : o → Applicability)
    (state : Collected a) (edge : o) :
    map.collected (collectStep source classify state edge) =
      collectStep target classify (map.collected state) edge := by
  cases kind : classify edge <;> simp [collectStep, kind, collected, id_bind, id_pure, map.pushOwner]

theorem foldl_map (f : σ → τ) (first : σ → ι → σ) (second : τ → ι → τ)
    (step : ∀ state item, f (first state item) = second (f state) item)
    (items : List ι) (state : σ) :
    f (items.foldl first state) = items.foldl second (f state) := by
  induction items generalizing state with
  | nil => rfl
  | cons head tail ih => simp only [List.foldl_cons, ih, step]

theorem collect_map (map : BuilderMap source target) (classify : o → Applicability)
    (items : List o) :
    map.collected (collect source classify (.ofList items)) =
      collect target classify (.ofList items) := by
  simp only [collect, id_bind, Stream.ofList_foldAll, id_fold]
  rw [foldl_map map.collected _ _ (map.collectStep_map classify)]
  simp only [collected, map.emptyOwners]

theorem children_fold_map (map : BuilderMap source target) (visit : w → Option s)
    (items : List w) (state : Option c) :
    (Stream.ofList (m := Id) items |>.fold state (childrenStep source visit)).map map.children =
      (Stream.ofList (m := Id) items).fold (state.map map.children)
        (childrenStep target (fun work => (visit work).map map.solution)) := by
  induction items generalizing state with
  | nil => rfl
  | cons head tail ih =>
    cases state with
    | none => simp [Stream.ofList, List.forIn_cons, childrenStep, id_bind, id_pure]
    | some state =>
      cases found : visit head with
      | none => simp [Stream.ofList, List.forIn_cons, childrenStep, found, id_bind, id_pure]
      | some child =>
        simpa only [Stream.ofList, List.forIn_cons, childrenStep, found, Option.map_some,
          id_bind, id_map, id_pure, map.pushChild] using ih (some (source.pushChild state child))

theorem children_map (map : BuilderMap source target) (visit : w → Option s) (items : List w) :
    (collectChildren source visit (.ofList items)).map map.children =
      collectChildren target (fun work => (visit work).map map.solution) (.ofList items) := by
  simpa only [collectChildren, id_bind, Option.map_some, map.emptyChildren] using
    map.children_fold_map visit items (some source.emptyChildren)

theorem addChoice_map (map : BuilderMap source target) (best : Option s) (candidate : s) :
    (addChoice source best candidate).map map.solution =
      addChoice target (best.map map.solution) (map.solution candidate) := by
  cases best <;> simp [addChoice, id_pure, id_map, map.better]

theorem alternative_map (map : BuilderMap source target)
    (outcomes : w → List o) (decompositions : w → List d) (children : d → List w)
    (classify : w → o → Applicability) (visit : w → Option s) (work : w)
    (observed : Collected a) (best : Option s) (edge : d) :
    (alternative (listProvider outcomes decompositions children classify) source visit work observed best edge).map
        map.solution =
      alternative (listProvider outcomes decompositions children classify) target
        (fun work => (visit work).map map.solution) work (map.collected observed) (best.map map.solution) edge := by
  simp only [alternative, listProvider, id_bind]
  rw [← map.children_map]
  cases found : collectChildren source visit (.ofList (children edge)) with
  | none => rfl
  | some descendants =>
      simp only [Option.map_some, collected, ← map.decomposed]
      exact map.addChoice_map best _

/-- For every list-backed source used by the resident adapter, changing the
builder preserves the exact projected result at every fuel and cycle state.
The solver itself remains the streaming production implementation. -/
theorem solve_map [BEq w] (map : BuilderMap source target)
    (outcomes : w → List o) (decompositions : w → List d) (children : d → List w)
    (classify : w → o → Applicability) (fuel : Nat) (active : List w) (work : w) :
    (solve (listProvider outcomes decompositions children classify) source fuel active work).map map.solution =
      solve (listProvider outcomes decompositions children classify) target fuel active work := by
  induction fuel generalizing active work with
  | zero => simp only [solve, id_bind, id_map, Option.map_some, map.residual, map.emptyOwners]
  | succ fuel ih =>
    simp only [solve]
    by_cases cycle : active.contains work
    · simp [cycle, id_pure]
    · simp only [cycle, Bool.false_eq_true, ↓reduceIte, id_bind, id_pure, id_map]
      have visits : (fun child =>
          (solve (listProvider outcomes decompositions children classify) source fuel (work :: active) child).map
            map.solution) =
          solve (listProvider outcomes decompositions children classify) target fuel (work :: active) :=
        funext (ih (work :: active))
      have choices := foldl_map (Option.map map.solution)
        (alternative (listProvider outcomes decompositions children classify) source
          (solve (listProvider outcomes decompositions children classify) source fuel (work :: active)) work
          (collect source (classify work) (.ofList (outcomes work))))
        (alternative (listProvider outcomes decompositions children classify) target
          (fun child => (solve (listProvider outcomes decompositions children classify) source fuel (work :: active) child).map map.solution) work
          (map.collected (collect source (classify work) (.ofList (outcomes work)))))
        (fun best edge => map.alternative_map outcomes decompositions children classify _ work _ best edge)
        (decompositions work) none
      simp only [visits, Option.map_none] at choices
      dsimp only [listProvider] at *
      simp only [Stream.ofList_foldAll, id_fold, ← map.collect_map]
      rw [← choices]
      cases best : (decompositions work).foldl
        (alternative (listProvider outcomes decompositions children classify) source
          (solve (listProvider outcomes decompositions children classify) source fuel (work :: active)) work
          (collect source (classify work) (.ofList (outcomes work)))) none with
      | some selected =>
        dsimp only [listProvider] at best
        simp only [best, Option.map_some]
      | none =>
        dsimp only [listProvider] at best
        simp only [best, Option.map_none, collected]
        by_cases completed : (collect source (classify work) (.ofList (outcomes work))).hasCompleted = true
        · simp only [completed, ↓reduceIte, Option.map_some, map.observed]
        · simp only [completed, Bool.false_eq_true, ↓reduceIte, Option.map_some, map.residual]

end BuilderMap
end Eggshell.DemandSolver

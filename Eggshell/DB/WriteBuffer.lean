module

public import Eggshell.DB.Radix

@[expose] public section
namespace Eggshell.DB.WriteBuffer

/-- Count resident nodes and stem cells, not immutable on-disk descendants.
The budget bounds a working buffer; it never limits the stored database. -/
def units : Radix.Tree α ρ → Nat
  | .empty | .link _ => 0
  | .node stem _ zero one => 1 + stem.length + units zero + units one

/-- Runtime size and its certificate travel with the immutable overlay.
The certificate erases; keeping an edited overlay does not rescan its stems. -/
structure Sized (α ρ : Type) where
  tree : Radix.Tree α ρ
  weight : Nat
  exact : weight = units tree

def Sized.measure (tree : Radix.Tree α ρ) : Sized α ρ := ⟨tree, units tree, rfl⟩

structure Growth (before : Radix.Tree α ρ) where
  tree : Radix.Tree α ρ
  added : Nat
  exact : units tree = units before + added

def Sized.grow (before : Sized α ρ) (growth : Growth before.tree) : Sized α ρ :=
  ⟨growth.tree, before.weight + growth.added, by rw [before.exact, growth.exact]⟩

structure Pruned (before : Radix.Tree α ρ) where
  tree : Radix.Tree α ρ
  removed : Nat
  exact : units before = units tree + removed
  same : tree = Radix.prune before

/-- Deletion counts only cells actually removed. Stems of surviving branches
are never traversed just to recompute the buffer's total size. -/
def pruneCounted : (tree : Radix.Tree α ρ) → Pruned tree
  | .empty => ⟨.empty, 0, rfl, rfl⟩
  | .link ref => ⟨.link ref, 0, rfl, rfl⟩
  | .node stem value zero one =>
    let a := pruneCounted zero
    let b := pruneCounted one
    let cleared := match value, a.tree, b.tree with
      | none, .empty, .empty => true
      | _, _, _ => false
    let tree := if cleared then .empty else Radix.Tree.node stem value a.tree b.tree
    let removed := a.removed + b.removed + if cleared then 1 + stem.length else 0
    ⟨tree, removed, by
      have az := a.exact
      have bz := b.exact
      cases zs : a.tree <;> cases os : b.tree <;> cases value <;>
        simp [tree, removed, cleared, zs, os, units] at * <;> omega,
      by
        simp only [Radix.prune, ← a.same, ← b.same]
        cases zs : a.tree <;> cases os : b.tree <;> cases value <;>
          simp [tree, cleared, zs, os]⟩

def Sized.pruned (before : Sized α ρ) : Sized α ρ :=
  let result := pruneCounted before.tree
  ⟨result.tree, before.weight - result.removed, by
    rw [before.exact, result.exact]; omega⟩

theorem Sized.pruned_exact (before : Sized α ρ) :
    before.pruned.tree = Radix.prune before.tree := (pruneCounted before.tree).same

/-- Only the edited key path contributes new resident routing cells. Splitting
a stem exchanges one stem cell for one node; existing siblings are unchanged. -/
def added (tree : Radix.Tree α ρ) (key : Radix.Key) : Nat :=
  match tree with
  | .empty => 1 + key.length
  | .link _ => 0
  | .node stem old zero one => match key, stem with
    | [], _ => 0
    | bit :: rest, [] => added (if bit then one else zero) rest
    | bit :: rest, expected :: tail =>
      if bit = expected then added (.node tail old zero one) rest else 1 + rest.length
termination_by key.length

theorem update_units (tree : Radix.Tree α ρ) (key : Radix.Key) (value : Option α)
    (next : Radix.Node α ρ) (accepted : Radix.update tree key value = .ok next) :
    units next.tree = units tree + added tree key := by
  induction key generalizing tree next with
  | nil =>
    cases tree with
    | empty => simp only [Radix.update] at accepted; cases accepted; simp [Radix.Node.tree, units, added]
    | link => simp [Radix.update] at accepted
    | node stem old zero one =>
      cases stem with
      | nil => simp only [Radix.update] at accepted; cases accepted; simp [Radix.Node.tree, units, added]
      | cons bit tail =>
        simp only [Radix.update] at accepted
        cases accepted
        cases bit <;> simp [Radix.Node.tree, units, added] <;> omega
  | cons bit rest ih =>
    cases tree with
    | empty => simp only [Radix.update] at accepted; cases accepted; simp [Radix.Node.tree, units, added]
    | link => simp [Radix.update] at accepted
    | node stem old zero one =>
      cases stem with
      | nil =>
        simp only [Radix.update] at accepted
        cases changed : Radix.update (if bit then one else zero) rest value with
        | error ref => simp only [changed] at accepted; cases accepted
        | ok child =>
          simp only [changed] at accepted
          cases accepted
          have count := ih _ _ changed
          cases bit <;> simp [Radix.Node.tree, units, added] at * <;> omega
      | cons expected tail =>
        by_cases same : bit = expected
        · simp only [Radix.update, if_pos same] at accepted
          cases changed : Radix.update (.node tail old zero one) rest value with
          | error ref => simp only [changed] at accepted; cases accepted
          | ok child =>
            simp only [changed] at accepted
            cases accepted
            have count := ih _ _ changed
            simp [Radix.Node.tree, units, added, same] at *
            omega
        · simp only [Radix.update, if_neg same, Except.ok.injEq] at accepted
          subst next
          cases bit <;> simp [Radix.Node.tree, units, added, same] <;> omega

def Sized.updated (before : Sized α ρ) (key : Radix.Key) (value : Option α)
    (next : Radix.Node α ρ) (accepted : Radix.update before.tree key value = .ok next) : Sized α ρ :=
  ⟨next.tree, before.weight + added before.tree key, by rw [before.exact, update_units _ _ _ _ accepted]⟩

structure Resident (α ρ : Type) (budget : Nat) where
  tree : Radix.Tree α ρ
  bounded : units tree ≤ budget
  weight : Nat
  exact : weight = units tree

def Resident.sized (resident : Resident α ρ budget) : Sized α ρ :=
  ⟨resident.tree, resident.weight, resident.exact⟩

def keepSized (budget : Nat) (tree : Sized α ρ) : Option (Resident α ρ budget) :=
  if fits : tree.weight ≤ budget then some ⟨tree.tree, by rw [← tree.exact]; exact fits,
    tree.weight, tree.exact⟩ else none

def keep (budget : Nat) (tree : Radix.Tree α ρ) : Option (Resident α ρ budget) :=
  if fits : units tree ≤ budget then some ⟨tree, fits, units tree, rfl⟩ else none

theorem keepSized_exact (budget : Nat) (tree : Sized α ρ) :
    keepSized budget tree = keep budget tree.tree := by
  cases tree with
  | mk tree weight exact => subst weight; rfl

theorem kept_bounded (resident : Resident α ρ budget) :
    units resident.tree ≤ budget := resident.bounded

theorem kept_exact {tree : Radix.Tree α ρ} {resident : Resident α ρ budget}
    (accepted : keep budget tree = some resident)
    (resolve : ρ → Radix.Key → Option α) (query : Radix.Key) :
    Radix.lookup resolve resident.tree query = Radix.lookup resolve tree query := by
  unfold keep at accepted
  split at accepted
  · cases Option.some.inj accepted
    rfl
  · contradiction

/-- Replacing an overlay by its immutable address changes no positive or
negative lookup, provided persistence realizes that same tree. The premise is
the storage refinement obligation, not an assumption about disk reliability. -/
theorem spilled_exact (resolve : ρ → Radix.Key → Option α)
    (tree : Radix.Tree α ρ) (ref : ρ)
    (stored : ∀ query, resolve ref query = Radix.lookup resolve tree query)
    (query : Radix.Key) :
    Radix.lookup resolve (.link ref) query = Radix.lookup resolve tree query := stored query

/-- Keep the upper routing paths resident when a batch exceeds its working
budget. Only selected subtrees are persisted; flushing the entire overlay on
every spill repeatedly rewrites the same shared ancestors. -/
inductive Plan (α ρ : Type) where
  | keep (tree : Radix.Tree α ρ)
  | spill (tree : Radix.Tree α ρ)
  | node (stem : Radix.Key) (value : Option α) (zero one : Plan α ρ)

def Plan.source : Plan α ρ → Radix.Tree α ρ
  | .keep tree | .spill tree => tree
  | .node stem value zero one => .node stem value zero.source one.source

def Plan.units : Plan α ρ → Nat
  | .keep tree => WriteBuffer.units tree
  | .spill _ => 0
  | .node stem _ zero one => 1 + stem.length + zero.units + one.units

/-- Share remaining space between siblings, donating unused right-hand space
back to the left. The budget is a memory allowance, not a database limit. -/
def plan (budget : Nat) : Radix.Tree α ρ → Plan α ρ
  | tree@(.empty) | tree@(.link _) => .keep tree
  | tree@(.node stem value zero one) =>
    if units tree ≤ budget then .keep tree
    else if 1 + stem.length ≤ budget then
      let remaining := budget - (1 + stem.length)
      let left := min (units zero) (remaining / 2)
      let right := min (units one) (remaining - left)
      .node stem value (plan (remaining - right) zero) (plan right one)
    else .spill tree

theorem plan_source (budget : Nat) (tree : Radix.Tree α ρ) :
    (plan budget tree).source = tree := by
  induction tree generalizing budget with
  | empty => rfl
  | link => rfl
  | node stem value zero one iz io =>
    simp only [plan]
    split
    · rfl
    · split
      · simp only [Plan.source, iz, io]
      · rfl

theorem plan_bounded (budget : Nat) (tree : Radix.Tree α ρ) :
    (plan budget tree).units ≤ budget := by
  induction tree generalizing budget with
  | empty => simp [plan, Plan.units, units]
  | link => simp [plan, Plan.units, units]
  | node stem value zero one iz io =>
    simp only [plan]
    split
    · assumption
    · split
      · rename_i fits
        simp only [Plan.units]
        have left := iz (budget - (1 + stem.length) -
          min (units one) (budget - (1 + stem.length) - min (units zero) ((budget - (1 + stem.length)) / 2)))
        have right := io (min (units one)
          (budget - (1 + stem.length) - min (units zero) ((budget - (1 + stem.length)) / 2)))
        have allowance := Nat.min_le_right (units one)
          (budget - (1 + stem.length) - min (units zero) ((budget - (1 + stem.length)) / 2))
        omega
      · exact Nat.zero_le budget

/-- One bottom-up accounting pass for a spill decision. Each resident stem
is measured once; recursive planning reads cached subtree totals. -/
inductive Counts : Radix.Tree α ρ → Type where
  | empty : Counts .empty
  | link (ref : ρ) : Counts (.link ref)
  | node {stem : Radix.Key} {value : Option α} {zero one : Radix.Tree α ρ}
      (left : Counts zero) (right : Counts one) (weight : Nat)
      (exact : weight = units (.node stem value zero one)) : Counts (.node stem value zero one)

def Counts.weight : Counts tree → Nat
  | .empty | .link _ => 0
  | .node _ _ weight _ => weight

theorem Counts.exact (counts : Counts tree) : counts.weight = units tree := by
  cases counts with
  | empty => rfl
  | link => rfl
  | node _ _ _ exact => exact exact

def measure : (tree : Radix.Tree α ρ) → Counts tree
  | .empty => .empty
  | .link ref => .link ref
  | .node stem _ zero one =>
    let left := measure zero
    let right := measure one
    .node left right (1 + stem.length + left.weight + right.weight)
      (by rw [left.exact, right.exact]; rfl)

def planMeasured (budget : Nat) : {tree : Radix.Tree α ρ} → Counts tree → Plan α ρ
  | _, .empty => .keep .empty
  | _, .link ref => .keep (.link ref)
  | _, @Counts.node _ _ stem value zero one left right weight _ =>
    if weight ≤ budget then .keep (.node stem value zero one)
    else if 1 + stem.length ≤ budget then
      let remaining := budget - (1 + stem.length)
      let a := min left.weight (remaining / 2)
      let b := min right.weight (remaining - a)
      .node stem value (planMeasured (remaining - b) left) (planMeasured b right)
    else .spill (.node stem value zero one)

theorem planMeasured_exact (budget : Nat) (counts : Counts tree) :
    planMeasured budget counts = plan budget tree := by
  induction counts generalizing budget with
  | empty => rfl
  | link => rfl
  | node left right weight exact il ir =>
    simp only [planMeasured, exact, plan, left.exact, right.exact, il, ir]

def link (ref : Option ρ) : Radix.Tree α ρ := ref.map Radix.Tree.link |>.getD .empty

@[simp] theorem link_units (ref : Option ρ) : units (link (α := α) ref) = 0 := by
  cases ref <;> rfl

/-- Anchors are physical routing positions. A spilled child receives its
original full prefix so physical compaction can still find that page. -/
def Plan.realize (freeze : Radix.Tree α ρ → Radix.Key → Option ρ) :
    Plan α ρ → Radix.Key → Radix.Tree α ρ
  | .keep tree, _ => tree
  | .spill tree, anchor => link (freeze tree anchor)
  | .node stem value zero one, anchor => .node stem value
      (zero.realize freeze (anchor ++ stem ++ [false]))
      (one.realize freeze (anchor ++ stem ++ [true]))

theorem Plan.realize_units (freeze : Radix.Tree α ρ → Radix.Key → Option ρ)
    (plan : Plan α ρ) (anchor : Radix.Key) :
    WriteBuffer.units (plan.realize freeze anchor) = plan.units := by
  induction plan generalizing anchor with
  | keep => rfl
  | spill => simp [realize, units]
  | node stem value zero one iz io => simp [realize, units, WriteBuffer.units, iz, io]

/-- The only external premise is the immutable persister's interpretation of
its own returned address. All retained paths, positive and absent lookups are
then preserved by the actual partial-spill plan. -/
theorem Plan.realize_exact (resolve : ρ → Radix.Key → Option α)
    (freeze : Radix.Tree α ρ → Radix.Key → Option ρ)
    (stored : ∀ tree anchor query,
      Radix.lookup resolve (link (freeze tree anchor)) query = Radix.lookup resolve tree query)
    (plan : Plan α ρ) (anchor query : Radix.Key) :
    Radix.lookup resolve (plan.realize freeze anchor) query =
      Radix.lookup resolve plan.source query := by
  induction plan generalizing anchor query with
  | keep => rfl
  | spill tree => exact stored tree anchor query
  | node stem value zero one iz io =>
    simp only [realize, source, Radix.lookup]
    congr 1
    funext rest
    cases rest with
    | nil => rfl
    | cons bit tail => cases bit <;> simp [iz, io]

/-- The executable interpreter returns its exact resident-unit certificate.
It allocates no objects for kept paths; only spill nodes call the persister. -/
def Plan.realizeM [Monad m] (freeze : Radix.Tree α ρ → Radix.Key → m (Option ρ)) :
    (plan : Plan α ρ) → (anchor : Radix.Key) →
      m { tree : Sized α ρ // tree.weight = plan.units }
  | .keep tree, _ => pure ⟨Sized.measure tree, rfl⟩
  | .spill tree, anchor => do
    let ref ← freeze tree anchor
    pure ⟨⟨link ref, 0, (link_units ref).symm⟩, rfl⟩
  | .node stem value zero one, anchor => do
    let a ← zero.realizeM freeze (anchor ++ stem ++ [false])
    let b ← one.realizeM freeze (anchor ++ stem ++ [true])
    pure ⟨⟨.node stem value a.val.tree b.val.tree,
      1 + stem.length + a.val.weight + b.val.weight,
      by rw [a.val.exact, b.val.exact]; rfl⟩,
      by simp only [a.property, b.property, units]⟩

theorem Plan.realizeM_pure [Monad m] [LawfulMonad m]
    (freeze : Radix.Tree α ρ → Radix.Key → Option ρ) (plan : Plan α ρ) (anchor : Radix.Key) :
    plan.realizeM (m := m) (fun tree key => pure (freeze tree key)) anchor =
      pure ⟨⟨plan.realize freeze anchor, plan.units, (plan.realize_units freeze anchor).symm⟩, rfl⟩ := by
  induction plan generalizing anchor with
  | keep => rfl
  | spill => simp [realizeM, realize, units]
  | node stem value zero one iz io => simp [realizeM, iz, io, realize, units]

/-- Package a realized plan with its proven allowance. The result type is
independent of the plan, so refinement preserves the whole monadic action. -/
def Plan.fitM [Monad m] (budget : Nat)
    (freeze : Radix.Tree α ρ → Radix.Key → m (Option ρ)) (selected : Plan α ρ)
    (bounded : selected.units ≤ budget) : m (Resident α ρ budget) := do
  let next ← selected.realizeM freeze []
  pure ⟨next.val.tree, by
    rw [← next.val.exact, next.property]
    exact bounded,
    next.val.weight, next.val.exact⟩

def rebalanceM [Monad m] (budget : Nat)
    (freeze : Radix.Tree α ρ → Radix.Key → m (Option ρ)) (tree : Radix.Tree α ρ) :
    m (Resident α ρ budget) :=
  (planMeasured budget (measure tree)).fitM budget freeze (by
    rw [planMeasured_exact]; exact plan_bounded budget tree)

theorem rebalance_exact (budget : Nat) (resolve : ρ → Radix.Key → Option α)
    (freeze : Radix.Tree α ρ → Radix.Key → Option ρ)
    (stored : ∀ tree anchor query,
      Radix.lookup resolve (link (freeze tree anchor)) query = Radix.lookup resolve tree query)
    (tree : Radix.Tree α ρ) (query : Radix.Key) :
    Radix.lookup resolve ((rebalanceM (m := Id) budget freeze tree).run.tree) query =
      Radix.lookup resolve tree query := by
  simp only [rebalanceM, Plan.fitM, Id.run_bind, Id.run_pure]
  have realized : (planMeasured budget (measure tree)).realizeM (m := Id) freeze [] =
      ⟨⟨(planMeasured budget (measure tree)).realize freeze [],
        (planMeasured budget (measure tree)).units,
        ((planMeasured budget (measure tree)).realize_units freeze []).symm⟩, rfl⟩ :=
    Plan.realizeM_pure (m := Id) freeze (planMeasured budget (measure tree)) []
  rw [realized]
  change Radix.lookup resolve ((planMeasured budget (measure tree)).realize freeze []) query = _
  rw [Plan.realize_exact resolve freeze stored, planMeasured_exact, plan_source]

/-- A certified cost check avoids planning altogether while an edited tree
fits. Overflow uses the same bounded partial-spill implementation. -/
def rebalanceSizedM [Monad m] (budget : Nat)
    (freeze : Radix.Tree α ρ → Radix.Key → m (Option ρ)) (tree : Sized α ρ) :
    m (Resident α ρ budget) :=
  match keepSized budget tree with
  | some kept => pure kept
  | none => rebalanceM budget freeze tree.tree

theorem rebalanceSizedM_reference [Monad m] [LawfulMonad m] (budget : Nat)
    (freeze : Radix.Tree α ρ → Radix.Key → m (Option ρ)) (tree : Sized α ρ) :
    rebalanceSizedM budget freeze tree = rebalanceM budget freeze tree.tree := by
  rcases tree with ⟨tree, weight, exact⟩
  subst weight
  by_cases fits : units tree ≤ budget
  · simp only [rebalanceSizedM, keepSized, dif_pos fits, rebalanceM, planMeasured_exact]
    cases tree with
    | empty | link => simp [plan, Plan.fitM, Plan.realizeM, Sized.measure]
    | node stem value zero one =>
      have chosen : plan budget (.node stem value zero one) = .keep (.node stem value zero one) := by
        simp only [plan, if_pos fits]
      simp only [chosen]
      simp [Plan.fitM, Plan.realizeM, Sized.measure]
  · simp [rebalanceSizedM, keepSized, fits]

end Eggshell.DB.WriteBuffer

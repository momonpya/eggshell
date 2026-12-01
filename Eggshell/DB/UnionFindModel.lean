module

public import Lean.Data.Json
public import Std

@[expose] public section
namespace Eggshell.DB.UnionFindModel

variable {α : Type} [DecidableEq α]

/-- A rank is an acyclicity witness, not an identifier or a client limit.
The finite ceiling grows with admitted operations. Missing DB rows are not
implicit members; the storage adapter checks membership separately. -/
structure Forest (α : Type) where
  parent : α → α
  rank : α → Nat
  ceiling : Nat
  bounded : ∀ node, rank node ≤ ceiling
  rising : ∀ node, parent node ≠ node → rank node < rank (parent node)

def Forest.root (forest : Forest α) (node : α) : α :=
  if forest.parent node = node then node else forest.root (forest.parent node)
termination_by forest.ceiling - forest.rank node
decreasing_by have := forest.bounded (forest.parent node); have := forest.rising node (by assumption); omega

theorem Forest.root_fixed (forest : Forest α) (node : α)
    (fixed : forest.parent node = node) : forest.root node = node := by
  rw [root, if_pos fixed]

theorem Forest.root_parent (forest : Forest α) (node : α) :
    forest.root (forest.parent node) = forest.root node := by
  by_cases fixed : forest.parent node = node
  · rw [fixed]
  · conv => rhs; rw [root, if_neg fixed]

theorem Forest.root_terminal (forest : Forest α) (node : α) :
    forest.parent (forest.root node) = forest.root node := by
  rw [root]
  split
  · assumption
  · exact forest.root_terminal (forest.parent node)
termination_by forest.ceiling - forest.rank node
decreasing_by have := forest.bounded (forest.parent node); have := forest.rising node (by assumption); omega

theorem Forest.root_idempotent (forest : Forest α) (node : α) :
    forest.root (forest.root node) = forest.root node :=
  forest.root_fixed _ (forest.root_terminal node)

/-- The executable mutation below uses these two functions. Only the losing
root and, for a rank tie, the winning root's rank are changed. -/
def linkParent (parent : α → α) (loser winner node : α) : α :=
  if node = loser then winner else parent node

def linkRank (rank : α → Nat) (loser winner node : α) : Nat :=
  if node = winner ∧ rank loser = rank winner then rank node + 1 else rank node

theorem linkRank_le (rank : α → Nat) (loser winner node : α) :
    rank node ≤ linkRank rank loser winner node := by unfold linkRank; split <;> omega

theorem linkRank_upper (rank : α → Nat) (loser winner node : α) :
    linkRank rank loser winner node ≤ rank node + 1 := by unfold linkRank; split <;> omega

def Forest.link (forest : Forest α) (loser winner : α)
    (_loserRoot : forest.parent loser = loser) (winnerRoot : forest.parent winner = winner)
    (different : loser ≠ winner) (ordered : forest.rank loser ≤ forest.rank winner) : Forest α where
  parent := linkParent forest.parent loser winner
  rank := linkRank forest.rank loser winner
  ceiling := forest.ceiling + 1
  bounded := fun node => by have := forest.bounded node; have := linkRank_upper forest.rank loser winner node; omega
  rising := by
    intro node changed
    by_cases losing : node = loser
    · subst node
      simp only [linkParent, ↓reduceIte]
      have notWinner : ¬ loser = winner := different
      by_cases tie : forest.rank loser = forest.rank winner
      · simp [linkRank, notWinner, tie]
      · simp [linkRank, notWinner, tie]; omega
    · have notWinner : node ≠ winner := by
        intro same
        subst node
        exact changed (by simp [linkParent, different.symm, winnerRoot])
      have oldChanged : forest.parent node ≠ node := by simpa [linkParent, losing] using changed
      have old := forest.rising node oldChanged
      have larger := linkRank_le forest.rank loser winner (forest.parent node)
      simpa only [linkParent, if_neg losing, linkRank, notWinner, false_and, ↓reduceIte] using
        (show forest.rank node < linkRank forest.rank loser winner (forest.parent node) by omega)

/-- Exact representative semantics of a sparse union. This replaces scanning
and relabelling every member of either class. -/
theorem Forest.link_root (forest : Forest α) (loser winner : α)
    (loserRoot : forest.parent loser = loser) (winnerRoot : forest.parent winner = winner)
    (different : loser ≠ winner) (ordered : forest.rank loser ≤ forest.rank winner) (node : α) :
    (forest.link loser winner loserRoot winnerRoot different ordered).root node =
      if forest.root node = loser then winner else forest.root node := by
  let next := forest.link loser winner loserRoot winnerRoot different ordered
  by_cases fixed : forest.parent node = node
  · rw [forest.root_fixed node fixed]
    by_cases losing : node = loser
    · subst node
      rw [if_pos rfl]
      have parent : next.parent loser = winner := by simp [next, link, linkParent]
      have terminal : next.parent winner = winner := by simp [next, link, linkParent, different.symm, winnerRoot]
      exact (parent ▸ next.root_parent loser).symm.trans (next.root_fixed winner terminal)
    · rw [if_neg losing]
      exact next.root_fixed node (by simp [next, link, linkParent, losing, fixed])
  · have losing : node ≠ loser := by intro same; subst node; contradiction
    have parent : next.parent node = forest.parent node := by simp [next, link, linkParent, losing]
    rw [← next.root_parent node, parent, forest.link_root loser winner loserRoot winnerRoot different ordered
      (forest.parent node), forest.root_parent node]
termination_by forest.ceiling - forest.rank node
decreasing_by have := forest.bounded (forest.parent node); have := forest.rising node fixed; omega

theorem redirected_same (loser winner left right : α) :
    (if left = loser then winner else left) = (if right = loser then winner else right) ↔
      left = right ∨ (left = loser ∧ right = winner) ∨ (left = winner ∧ right = loser) := by
  by_cases l : left = loser <;> by_cases r : right = loser <;> simp_all [eq_comm]

/-- Both directions matter: a link preserves all old equalities, introduces
exactly the requested class union, and does not join an unrelated class. -/
theorem Forest.link_same_exact (forest : Forest α) (loser winner : α)
    (loserRoot : forest.parent loser = loser) (winnerRoot : forest.parent winner = winner)
    (different : loser ≠ winner) (ordered : forest.rank loser ≤ forest.rank winner) (left right : α) :
    let next := forest.link loser winner loserRoot winnerRoot different ordered
    next.root left = next.root right ↔
      forest.root left = forest.root right ∨
      (forest.root left = loser ∧ forest.root right = winner) ∨
      (forest.root left = winner ∧ forest.root right = loser) := by
  dsimp only
  rw [forest.link_root, forest.link_root]
  exact redirected_same loser winner _ _

theorem Forest.link_preserves_meaning (forest : Forest α) (loser winner : α)
    (loserRoot : forest.parent loser = loser) (winnerRoot : forest.parent winner = winner)
    (different : loser ≠ winner) (ordered : forest.rank loser ≤ forest.rank winner)
    (meaning : α → α → Prop) (transitive : ∀ {a b c}, meaning a b → meaning b c → meaning a c)
    (valid : ∀ node, meaning node (forest.root node)) (admitted : meaning loser winner) (node : α) :
    meaning node (forest.link loser winner loserRoot winnerRoot different ordered |>.root node) := by
  rw [forest.link_root]
  split
  · rename_i same
    exact transitive (same ▸ valid node) admitted
  · exact valid node

/-- Class-member trees concatenate only the two joined classes. They retain
physical aliases without enumerating or rewriting their members at merge. -/
def linkClasses (classes : α → List α) (loser winner key : α) : List α :=
  if key = loser then [] else if key = winner then classes loser ++ classes winner else classes key

theorem Forest.link_classes_exact (forest : Forest α) (loser winner : α)
    (loserRoot : forest.parent loser = loser) (winnerRoot : forest.parent winner = winner)
    (different : loser ≠ winner) (ordered : forest.rank loser ≤ forest.rank winner)
    (members : α → Prop) (classes : α → List α)
    (complete : ∀ key node, node ∈ classes key ↔ members node ∧ forest.root node = key)
    (key node : α) :
    node ∈ linkClasses classes loser winner key ↔ members node ∧
      (forest.link loser winner loserRoot winnerRoot different ordered).root node = key := by
  rw [forest.link_root]
  by_cases losing : key = loser
  · subst key
    by_cases root : forest.root node = loser <;>
      simp [linkClasses, root, different.symm]
  · by_cases winning : key = winner
    · subst key
      by_cases root : forest.root node = loser <;>
        simp [linkClasses, losing, complete, root] <;> (intro member _; exact member)
    · by_cases root : forest.root node = loser <;>
        simp [linkClasses, losing, winning, complete, root, Ne.symm losing, Ne.symm winning]

theorem classes_disjoint (forest : Forest α) (members : α → Prop) (classes : α → List α)
    (complete : ∀ key node, node ∈ classes key ↔ members node ∧ forest.root node = key)
    (left right : α) (different : left ≠ right) :
    ∀ node ∈ classes left, node ∉ classes right := by
  intro node first second
  exact different ((complete left node).mp first |>.2.symm.trans ((complete right node).mp second).2)

structure Cursor (α : Type) where
  origin : α
  current : α
  previousRank : Option Nat := none
  visited : Nat := 0
  deriving Repr, DecidableEq, Lean.ToJson, Lean.FromJson

def Cursor.Valid (forest : Forest α) (cursor : Cursor α) : Prop :=
  forest.root cursor.current = forest.root cursor.origin ∧
  ∀ rank ∈ cursor.previousRank, rank < forest.rank cursor.current

def Cursor.begin (node : α) : Cursor α := ⟨node, node, none, 0⟩

theorem Cursor.begin_valid (forest : Forest α) (node : α) :
    (Cursor.begin node).Valid forest := by simp [begin, Valid]

def Cursor.follow (cursor : Cursor α) (parent : α) (rank : Nat) : Cursor α :=
  {cursor with current := parent, previousRank := some rank, visited := cursor.visited + 1}

theorem Cursor.follow_valid (forest : Forest α) (cursor : Cursor α)
    (valid : cursor.Valid forest) (changed : forest.parent cursor.current ≠ cursor.current) :
    (cursor.follow (forest.parent cursor.current) (forest.rank cursor.current)).Valid forest := by
  constructor
  · simpa [follow, forest.root_parent] using valid.1
  · intro rank present
    simp only [follow, Option.mem_def, Option.some.injEq] at present
    subst rank
    exact forest.rising cursor.current changed

theorem Cursor.finished_exact (forest : Forest α) (cursor : Cursor α)
    (valid : cursor.Valid forest) (terminal : forest.parent cursor.current = cursor.current) :
    cursor.current = forest.root cursor.origin := by
  simpa [forest.root_fixed cursor.current terminal] using valid.1

omit [DecidableEq α] in
/-- An accepted edge strictly decreases a natural potential. Even a corrupt
cycle cannot repeatedly pass the rank/ceiling checks in the storage walker. -/
theorem Cursor.progress (forest : Forest α) (cursor : Cursor α)
    (changed : forest.parent cursor.current ≠ cursor.current) :
    forest.ceiling - forest.rank (forest.parent cursor.current) <
      forest.ceiling - forest.rank cursor.current := by
  have := forest.rising cursor.current changed
  have := forest.bounded (forest.parent cursor.current)
  omega

structure Row (α : Type) where
  node : α
  parent : α
  rank : Nat
  deriving Repr, DecidableEq, Lean.ToJson, Lean.FromJson

inductive Step (α : Type) where
  | root (row : Row α)
  | pending (cursor : Cursor α)
  deriving Repr, DecidableEq, Lean.ToJson, Lean.FromJson

/-- This is the storage walker's actual transition. Every row must belong to
the requested key, and ranks increase through resumed slices as well. -/
def inspect (ceiling : Nat) (cursor : Cursor α) (row : Row α) : Except String (Step α) := do
  unless row.node = cursor.current do throw "union-find row belongs to another node"
  unless row.rank ≤ ceiling do throw "union-find rank exceeds its scope ceiling"
  unless cursor.previousRank.all (· < row.rank) do throw "union-find rank did not increase"
  if row.parent = row.node then pure (.root row)
  else pure (.pending (cursor.follow row.parent row.rank))

def Step.Valid (forest : Forest α) (origin : α) : Step α → Prop
  | .root row => row.node = forest.root origin ∧ row.parent = row.node ∧ row.rank = forest.rank row.node
  | .pending cursor => cursor.origin = origin ∧ cursor.Valid forest

theorem inspect_exact (forest : Forest α) (cursor : Cursor α) (valid : cursor.Valid forest) :
    ∃ result, inspect forest.ceiling cursor ⟨cursor.current, forest.parent cursor.current,
        forest.rank cursor.current⟩ = .ok result ∧ result.Valid forest cursor.origin := by
  have increasing : cursor.previousRank.all (· < forest.rank cursor.current) = true := by
    cases previous : cursor.previousRank with
    | none => rfl
    | some rank => simpa [previous] using valid.2 rank (by simp [previous])
  by_cases terminal : forest.parent cursor.current = cursor.current
  · refine ⟨.root ⟨cursor.current, forest.parent cursor.current, forest.rank cursor.current⟩, ?_, ?_⟩
    · simp [inspect, forest.bounded, increasing, terminal, pure, Except.pure]
    · exact ⟨cursor.finished_exact forest valid terminal, terminal, rfl⟩
  · refine ⟨.pending (cursor.follow (forest.parent cursor.current) (forest.rank cursor.current)), ?_, ?_⟩
    · simp [inspect, forest.bounded, increasing, terminal, pure, Except.pure]
    · exact ⟨rfl, cursor.follow_valid forest valid terminal⟩

structure Slice (α : Type) (budget : Nat) where
  result : Step α
  reads : Nat
  bounded : reads ≤ budget

def advanceM [Monad m] (step : Cursor α → m (Step α)) :
    (budget : Nat) → Cursor α → m (Slice α budget)
  | 0, cursor => pure ⟨.pending cursor, 0, Nat.le_refl _⟩
  | budget + 1, cursor => do
    match ← step cursor with
    | .root row => pure ⟨.root row, 1, by omega⟩
    | .pending next =>
      let rest ← advanceM step budget next
      pure ⟨rest.result, rest.reads + 1, by have := rest.bounded; omega⟩

omit [DecidableEq α] in
theorem advanceM_zero [Monad m] (step : Cursor α → m (Step α)) (cursor : Cursor α) :
    advanceM step 0 cursor = pure ⟨.pending cursor, 0, Nat.le_refl _⟩ := rfl

/-- A faithful effectful page walk has the same representative as the
complete forest. A page boundary has only a continuation, never a negative
equality result. This is also the driver executed by the IO adapter. -/
theorem advanceM_exact [Monad m] [LawfulMonad m] (forest : Forest α)
    (step : Cursor α → m (Step α))
    (faithful : ∀ cursor, cursor.Valid forest → ∃ result,
      step cursor = pure result ∧ result.Valid forest cursor.origin)
    (budget : Nat) (cursor : Cursor α) (valid : cursor.Valid forest) :
    ∃ result, advanceM step budget cursor = pure result ∧ result.result.Valid forest cursor.origin := by
  induction budget generalizing cursor with
  | zero => exact ⟨_, rfl, rfl, valid⟩
  | succ budget ih =>
    obtain ⟨result, stepped, correct⟩ := faithful cursor valid
    cases result with
    | root row => exact ⟨⟨.root row, 1, by omega⟩, by simp [advanceM, stepped], correct⟩
    | pending next =>
      obtain ⟨rest, ran, restValid⟩ := ih next correct.2
      refine ⟨⟨rest.result, rest.reads + 1, by have := rest.bounded; omega⟩, ?_, ?_⟩
      · simp only [advanceM, stepped, pure_bind, ran]
      · exact correct.1 ▸ restValid

end Eggshell.DB.UnionFindModel

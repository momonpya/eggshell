module

public import Eggshell.DB.NativeTerms

@[expose] public section
namespace Eggshell.DB.NativeTermsModel
open UnionFind (Node)
open NativeTerms (Command)

/-- Proof-only reachability of the same semantic frame dependencies used by
the IO traversal. Literal bodies/Exact heads are deliberately not edges. -/
inductive Reach (children : Node → List Node) : Node → Node → Prop where
  | refl (node) : Reach children node node
  | via (edge : child ∈ children root) (rest : Reach children child node) : Reach children root node

def Closed (children : Node → List Node) (known : Node → Prop) : Prop :=
  ∀ node, known node → ∀ child ∈ children node, known child

theorem reach_known (closed : Closed children known) (member : known root)
    (path : Reach children root node) : known node := by
  induction path with
  | refl => exact member
  | via edge _ ih => exact ih (closed _ member _ edge)

def Command.covers (children : Node → List Node) : Command → Node → Prop
  | .visit root, node => Reach children root node
  | .finish root, node => root = node

def Covered (children : Node → List Node) (known : Node → Prop)
    (todo : List Command) (node : Node) : Prop :=
  known node ∨ ∃ command ∈ todo, Command.covers children command node

def remember (known : Node → Prop) (added : Node) : Node → Prop :=
  fun node => known node ∨ added = node

theorem expand_exact (children : Node → List Node) (known : Node → Prop)
    (root node : Node) (tail : List Command) :
    Covered children known (.visit root :: tail) node ↔
      Covered children known (NativeTerms.expand root (children root) ++ tail) node := by
  simp only [Covered, NativeTerms.expand, List.mem_cons, List.mem_append,
    List.not_mem_nil, or_false, List.mem_map]
  constructor
  · rintro (old | ⟨command, rfl | member, covered⟩)
    · exact Or.inl old
    · cases covered with
      | refl => exact Or.inr ⟨.finish root, Or.inl (Or.inr rfl), rfl⟩
      | via edge rest =>
        exact Or.inr ⟨.visit _, Or.inl (Or.inl ⟨_, edge, rfl⟩), rest⟩
    · exact Or.inr ⟨command, Or.inr member, covered⟩
  · rintro (old | ⟨command, (⟨child, member, rfl⟩ | rfl) | member, covered⟩)
    · exact Or.inl old
    · exact Or.inr ⟨.visit root, Or.inl rfl, Reach.via member covered⟩
    · exact Or.inr ⟨.visit root, Or.inl rfl, covered ▸ Reach.refl root⟩
    · exact Or.inr ⟨command, Or.inr member, covered⟩

/-- Dropping an already completed visit is safe for every descendant, not
just the previously queried positive evidence. -/
theorem skip_exact (children : Node → List Node) (known : Node → Prop)
    (closed : Closed children known) (command : Command) (member : known command.node)
    (tail : List Command) (node : Node) :
    Covered children known (command :: tail) node ↔ Covered children known tail node := by
  constructor
  · rintro (old | ⟨task, present, covered⟩)
    · exact Or.inl old
    · rcases List.mem_cons.mp present with same | later
      · subst task
        cases command with
        | visit root => exact Or.inl (reach_known closed member covered)
        | finish root => exact Or.inl (covered ▸ member)
      · exact Or.inr ⟨task, later, covered⟩
  · rintro (old | ⟨task, present, covered⟩)
    · exact Or.inl old
    · exact Or.inr ⟨task, List.mem_cons_of_mem _ present, covered⟩

theorem finish_exact (children : Node → List Node) (known : Node → Prop)
    (root node : Node) (tail : List Command) :
    Covered children known (.finish root :: tail) node ↔
      Covered children (remember known root) tail node := by
  simp only [Covered, remember, List.mem_cons]
  constructor
  · rintro (old | ⟨task, rfl | present, covered⟩)
    · exact Or.inl (Or.inl old)
    · exact Or.inl (Or.inr covered)
    · exact Or.inr ⟨task, present, covered⟩
  · rintro ((old | same) | ⟨task, present, covered⟩)
    · exact Or.inl old
    · exact Or.inr ⟨.finish root, Or.inl rfl, same⟩
    · exact Or.inr ⟨task, Or.inr present, covered⟩

theorem finish_closed (children : Node → List Node) (known : Node → Prop)
    (closed : Closed children known) (root : Node)
    (complete : ∀ child ∈ children root, known child) : Closed children (remember known root) := by
  intro node present child member
  rcases present with old | rfl
  · exact Or.inl (closed node old child member)
  · exact Or.inl (complete child member)

inductive Step (children : Node → List Node) :
    (Node → Prop) → List Command → (Node → Prop) → List Command → Prop where
  | skip (member : known command.node) : Step children known (command :: tail) known tail
  | expand : Step children known (.visit root :: tail) known
      (NativeTerms.expand root (children root) ++ tail)
  | finish (complete : ∀ child ∈ children root, known child) :
      Step children known (.finish root :: tail) (remember known root) tail

theorem step_closed (closed : Closed children known) (step : Step children known todo next rest) :
    Closed children next := by
  cases step with
  | skip | expand => exact closed
  | finish complete => exact finish_closed _ _ closed _ complete

theorem step_exact (closed : Closed children known) (step : Step children known todo next rest)
    (node : Node) : Covered children known todo node ↔ Covered children next rest node := by
  cases step with
  | skip member => exact skip_exact _ _ closed _ member _ _
  | expand => exact expand_exact _ _ _ _ _
  | finish => exact finish_exact _ _ _ _ _

inductive Steps (children : Node → List Node) :
    (Node → Prop) → List Command → (Node → Prop) → List Command → Prop where
  | refl : Steps children known todo known todo
  | next (step : Step children known todo intermediate pending)
      (rest : Steps children intermediate pending final remaining) :
      Steps children known todo final remaining

theorem steps_exact (closed : Closed children known) (steps : Steps children known todo final rest)
    (node : Node) : Covered children known todo node ↔ Covered children final rest node := by
  induction steps with
  | refl => exact Iff.rfl
  | next step _ ih => exact (step_exact closed step node).trans (ih (step_closed closed step))

/-- Completion admits exactly the old completed set plus every semantic
descendant of the newly requested root. In particular, no newly reachable
term can be omitted by relying only on old positive dependencies. -/
theorem completed_exact (closed : Closed children known)
    (steps : Steps children known [.visit root] final []) (node : Node) :
    final node ↔ known node ∨ Reach children root node := by
  have exact := steps_exact closed steps node
  simpa [Covered, Command.covers] using exact.symm

def Command.weight : Command → Nat
  | .visit node => 4 ^ (node.reference.height + 1)
  | .finish _ => 1

/-- Each metadata expansion has strictly smaller potential, with at most
two lower-height children. The bound does not limit graph size or clients;
root-lookup fairness and IO time are separate obligations. -/
theorem expansion_decreases (node : Node) (children : List Node)
    (bounded : children.length ≤ 2)
    (lower : ∀ child ∈ children, child.reference.height < node.reference.height) :
    ((NativeTerms.expand node children).map Command.weight).sum < Command.weight (.visit node) := by
  have positive : 0 < 4 ^ node.reference.height := Nat.pow_pos (by decide)
  have bound : ∀ child ∈ children, Command.weight (.visit child) ≤ 4 ^ node.reference.height := by
    intro child member
    exact Nat.pow_le_pow_right (by decide) (by have := lower child member; omega)
  cases children with
  | nil => simp [NativeTerms.expand, Command.weight, Nat.pow_succ]; omega
  | cons first rest =>
    have a := bound first (by simp)
    cases rest with
    | nil =>
      simp only [NativeTerms.expand, List.map_cons, List.map_nil, List.cons_append,
        List.nil_append, List.sum_cons, List.sum_nil, Nat.add_zero, Command.weight, Nat.pow_succ]
      change 4 ^ (first.reference.height + 1) ≤ 4 ^ node.reference.height at a
      omega
    | cons second rest =>
      have empty : rest = [] := by
        have : rest.length = 0 := by simp only [List.length_cons] at bounded; omega
        exact List.length_eq_zero_iff.mp this
      subst rest
      have b := bound second (by simp)
      simp only [NativeTerms.expand, List.map_cons, List.map_nil, List.cons_append,
        List.nil_append, List.sum_cons, List.sum_nil, Nat.add_zero, Command.weight, Nat.pow_succ]
      change 4 ^ (first.reference.height + 1) ≤ 4 ^ node.reference.height at a
      change 4 ^ (second.reference.height + 1) ≤ 4 ^ node.reference.height at b
      omega

end Eggshell.DB.NativeTermsModel

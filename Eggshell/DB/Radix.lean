module

public import Std

@[expose] public section
namespace Eggshell.DB.Radix

abbrev Key := List Bool

/-- Links are immutable pages. An edit expands only its own search path;
unvisited branches retain their original links. -/
inductive Tree (α ρ : Type) where
  | empty
  | link (ref : ρ)
  | node (stem : Key) (value : Option α) (zero one : Tree α ρ)

def along (stem : Key) (next : Key → Option α) : Key → Option α
  | [] => if stem.isEmpty then next [] else none
  | bit :: rest => match stem with
    | [] => next (bit :: rest)
    | expected :: tail => if bit = expected then along tail next rest else none

def lookup (resolve : ρ → Key → Option α) : Tree α ρ → Key → Option α
  | .empty, _ => none
  | .link ref, key => resolve ref key
  | .node stem value zero one, key => along stem (fun rest => match rest with
    | [] => value
    | bit :: tail => if bit then lookup resolve one tail else lookup resolve zero tail) key

/-- Remove exhausted branches on the expanded update path. Immutable links
remain unopened; deleting the last key can remove the entire root. -/
def prune : Tree α ρ → Tree α ρ
  | .empty => .empty
  | .link ref => .link ref
  | .node stem value zero one =>
    match value, prune zero, prune one with
    | none, .empty, .empty => .empty
    | value, zero, one => .node stem value zero one

structure Node (α ρ : Type) where
  stem : Key
  value : Option α
  zero : Tree α ρ
  one : Tree α ρ

def Node.tree (node : Node α ρ) : Tree α ρ :=
  .node node.stem node.value node.zero node.one

/-- The pure editor must never invent the contents of an unread page. -/
def update (tree : Tree α ρ) (key : Key) (value : Option α) : Except ρ (Node α ρ) :=
  match tree with
  | .link ref => .error ref
  | .empty => .ok ⟨key, value, .empty, .empty⟩
  | .node stem old zero one =>
    match key, stem with
    | [], [] => .ok ⟨[], value, zero, one⟩
    | [], bit :: tail =>
      let previous := Tree.node tail old zero one
      .ok ⟨[], value, (if bit then .empty else previous), (if bit then previous else .empty)⟩
    | bit :: rest, [] => do
      let child ← update (if bit then one else zero) rest value
      .ok ⟨[], old, (if bit then zero else child.tree), (if bit then child.tree else one)⟩
    | bit :: rest, expected :: tail =>
      let previous := Tree.node tail old zero one
      if bit = expected then do
        let changed ← update previous rest value
        .ok { changed with stem := bit :: changed.stem }
      else
        let added := Tree.node rest value .empty .empty
        .ok ⟨[], none, (if bit then previous else added), (if bit then added else previous)⟩
termination_by key.length

@[simp] theorem along_nil (next : Key → Option α) (key : Key) :
    along [] next key = next key := by cases key <;> rfl

@[simp] theorem along_cons_nil (bit : Bool) (stem : Key) (next : Key → Option α) :
    along (bit :: stem) next [] = none := rfl

@[simp] theorem along_cons (bit expected : Bool) (stem key : Key) (next : Key → Option α) :
    along (expected :: stem) next (bit :: key) =
      if bit = expected then along stem next key else none := rfl

theorem along_empty (stem key : Key) : along stem (fun _ => (none : Option α)) key = none := by
  induction stem generalizing key with
  | nil => simp
  | cons bit rest ih =>
    cases key with
    | nil => rfl
    | cons head tail => simp [ih]

/-- Deletion compaction preserves every positive and negative lookup. -/
theorem prune_lookup (resolve : ρ → Key → Option α) (tree : Tree α ρ) (key : Key) :
    lookup resolve (prune tree) key = lookup resolve tree key := by
  induction tree generalizing key with
  | empty => rfl
  | link => rfl
  | node stem value zero one iz io =>
    have children : lookup resolve (.node stem value (prune zero) (prune one)) key =
        lookup resolve (.node stem value zero one) key := by
      simp only [lookup]
      congr 1
      funext remaining
      cases remaining with
      | nil => rfl
      | cons bit tail => cases bit <;> simp [iz, io]
    rw [← children]
    simp only [prune]
    cases value <;> cases prune zero <;> cases prune one <;> try rfl
    simp only [lookup]
    have empty : (fun rest : Key => match rest with
        | [] => (none : Option α)
        | bit :: tail => if bit then lookup resolve .empty tail else lookup resolve .empty tail) =
        (fun _ => none) := by
      funext rest
      cases rest with
      | nil => rfl
      | cons bit tail => cases bit <;> rfl
    simp only [lookup] at empty
    rw [empty, along_empty]

theorem along_terminal (stem key : Key) (value : Option α) :
    along stem (fun rest => if rest = [] then value else none) key =
      if key = stem then value else none := by
  induction stem generalizing key with
  | nil => simp
  | cons bit stem ih =>
    cases key with
    | nil => simp
    | cons expected rest =>
      by_cases same : expected = bit <;> simp [same, ih]

theorem along_append (left right key : Key) (next : Key → Option α) :
    along (left ++ right) next key = along left (along right next) key := by
  induction left generalizing key with
  | nil => simp
  | cons bit left ih =>
    cases key with
    | nil => simp
    | cons head rest => simp [ih]

/-- Splitting a long on-disk stem can retain its unread suffix by reference.
The intermediate branch denotes exactly the same key/value mapping. -/
theorem split_stem (resolve : ρ → Key → Option α) (head tail query : Key)
    (bit : Bool) (value : Option α) (zero one : Tree α ρ) :
    lookup resolve (.node (head ++ bit :: tail) value zero one) query =
      lookup resolve (.node head none
        (if bit then .empty else .node tail value zero one)
        (if bit then .node tail value zero one else .empty)) query := by
  simp only [lookup, along_append]
  apply congrArg (fun next => along head next query)
  funext rest
  cases rest with
  | nil => simp
  | cons b rest => cases bit <;> cases b <;> simp [lookup]

theorem singleton_lookup (resolve : ρ → Key → Option α) (stem key : Key) (value : Option α) :
    lookup resolve (.node stem value .empty .empty) key =
      if key = stem then value else none := by
  have next : (fun rest : Key => match rest with
      | [] => value
      | bit :: tail => if bit then lookup resolve .empty tail else lookup resolve .empty tail) =
      (fun rest => if rest = [] then value else none) := by
    funext rest
    cases rest with
    | nil => rfl
    | cons bit rest => cases bit <;> rfl
  unfold lookup
  rw [next]
  exact along_terminal _ _ _

/-- A successful edit changes precisely one complete key. This also covers
deletion, absent-key reads, keys that are prefixes of other keys and all
unexpanded branches, without assuming injectivity of any digest. -/
theorem update_lookup (resolve : ρ → Key → Option α) (tree : Tree α ρ)
    (key : Key) (value : Option α) (next : Node α ρ)
    (accepted : update tree key value = .ok next) (query : Key) :
    lookup resolve next.tree query =
      if query = key then value else lookup resolve tree query := by
  induction key generalizing tree next query with
  | nil =>
    cases tree with
    | link ref => simp [update] at accepted
    | empty =>
      simp only [update, Except.ok.injEq] at accepted
      subst next
      simpa [Node.tree, lookup] using singleton_lookup resolve [] query value
    | node stem old zero one =>
      cases stem with
      | nil =>
        simp only [update, Except.ok.injEq] at accepted
        subst next
        cases query <;> simp [Node.tree, lookup]
      | cons bit rest =>
        simp only [update, Except.ok.injEq] at accepted
        subst next
        cases query with
        | nil => simp [Node.tree, lookup]
        | cons b tail => cases bit <;> cases b <;> simp [Node.tree, lookup]
  | cons bit rest ih =>
    cases tree with
    | link ref => simp [update] at accepted
    | empty =>
      simp only [update, Except.ok.injEq] at accepted
      subst next
      simpa [Node.tree, lookup] using singleton_lookup resolve (bit :: rest) query value
    | node stem old zero one =>
      cases stem with
      | nil =>
        cases edited : update (if bit then one else zero) rest value with
        | error error => simp only [update, edited] at accepted; cases accepted
        | ok child =>
          simp only [update, edited] at accepted
          cases accepted
          cases query with
          | nil => simp [Node.tree, lookup]
          | cons b tail =>
            have same := ih _ _ edited tail
            cases bit <;> cases b <;> simp_all [Node.tree, lookup]
      | cons expected tail =>
        by_cases same : bit = expected
        · subst expected
          cases edited : update (.node tail old zero one) rest value with
          | error error => simp only [update, edited] at accepted; cases accepted
          | ok child =>
            simp only [update, edited] at accepted
            cases accepted
            cases query with
            | nil => simp [Node.tree, lookup]
            | cons b remaining =>
              have changed := ih _ _ edited remaining
              cases bit <;> cases b <;> simp_all [Node.tree, lookup]
        · simp only [update, if_neg same, Except.ok.injEq] at accepted
          subst next
          cases query with
          | nil => simp [Node.tree, lookup]
          | cons b remaining =>
            have single := singleton_lookup resolve rest remaining value
            cases bit <;> cases expected <;> cases b <;> simp_all [Node.tree, lookup]

end Eggshell.DB.Radix

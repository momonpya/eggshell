module
public import Eggshell.Storage.Objects
@[expose] public section

namespace Eggshell.Storage.Sequence

inductive Tree (α : Type u) where
  | leaf (value : α)
  | join (left right : Tree α)

def Tree.values : Tree α → List α
  | .leaf value => [value]
  | .join left right => left.values ++ right.values

inductive Balanced : Nat → Tree α → Prop
  | leaf (value : α) : Balanced 0 (.leaf value)
  | join : Balanced level left → Balanced level right → Balanced (level + 1) (.join left right)

theorem balanced_size {tree : Tree α} (balanced : Balanced level tree) :
    tree.values.length = 2 ^ level := by
  induction balanced with
  | leaf => simp [Tree.values]
  | join _ _ left right => simp [Tree.values, left, right, Nat.pow_succ, Nat.mul_two]

inductive BalancedFrontier : Nat → List (Option (Tree α)) → Prop
  | nil : BalancedFrontier level []
  | vacant : BalancedFrontier (level + 1) rest → BalancedFrontier level (none :: rest)
  | occupied : Balanced level tree → BalancedFrontier (level + 1) rest →
      BalancedFrontier level (some tree :: rest)

def values : List (Option (Tree α)) → List α
  | [] => []
  | none :: rest => values rest
  | some tree :: rest => values rest ++ tree.values

def carry (tree : Tree α) : List (Option (Tree α)) → List (Option (Tree α))
  | [] => [some tree]
  | none :: rest => some tree :: rest
  | some previous :: rest => none :: carry (.join previous tree) rest

theorem carry_preserves_order (tree : Tree α) (frontier : List (Option (Tree α))) :
    values (carry tree frontier) = values frontier ++ tree.values := by
  induction frontier generalizing tree with
  | nil => simp [carry, values]
  | cons slot rest induction =>
    cases slot with
    | none => simp [carry, values]
    | some previous => simp [carry, values, induction, Tree.values, List.append_assoc]

theorem carry_preserves_balance {tree : Tree α}
    (balanced : Balanced level tree) (frontier : BalancedFrontier level slots) :
    BalancedFrontier level (carry tree slots) := by
  induction frontier generalizing tree with
  | nil => exact .occupied balanced .nil
  | vacant tail _ => exact .occupied balanced tail
  | occupied previous _ ih =>
    exact .vacant (ih (.join previous balanced))

def appendTrees (frontier : List (Option (Tree α))) (items : List α) :
    List (Option (Tree α)) :=
  items.foldl (fun current item => carry (.leaf item) current) frontier

theorem append_preserves_order (frontier : List (Option (Tree α))) (items : List α) :
    values (appendTrees frontier items) = values frontier ++ items := by
  induction items generalizing frontier with
  | nil => simp [appendTrees]
  | cons item rest ih =>
    simp only [appendTrees, List.foldl_cons]
    rw [← appendTrees, ih, carry_preserves_order]
    simp [Tree.values, List.append_assoc]

/-- Carry inspects at most one slot per level, independently of stored leaves. -/
def carryVisits : List (Option (Tree α)) → Nat
  | [] => 1
  | none :: _ => 1
  | some _ :: rest => 1 + carryVisits rest

theorem carry_visits_bound (frontier : List (Option (Tree α))) :
    carryVisits frontier ≤ frontier.length + 1 := by
  induction frontier with
  | nil => simp [carryVisits]
  | cons slot rest ih => cases slot <;> simp_all [carryVisits] <;> omega

def carryStored (store : ObjectStore) (tree : ObjectRef) : List (Option ObjectRef) → IO (List (Option ObjectRef))
  | [] => pure [some tree]
  | none :: rest => pure (some tree :: rest)
  | some previous :: rest => do
    let parent ← store.put (.record "sequence.join" [previous, tree])
    pure (none :: (← carryStored store parent rest))

/-- Persist binary carry slots as bounded records. No node has unbounded fanout. -/
def writeFrontier (store : ObjectStore) : List (Option ObjectRef) → IO ObjectRef
  | [] => store.put (.record "sequence.frontier.end" [])
  | none :: rest => do
    store.put (.record "sequence.frontier.none" [← writeFrontier store rest])
  | some tree :: rest => do
    store.put (.record "sequence.frontier.some" [tree, ← writeFrontier store rest])

def readFrontier (store : ObjectStore) : Nat → ObjectRef → IO (List (Option ObjectRef))
  | 0, _ => throw (IO.userError "invalid sequence frontier depth")
  | fuel + 1, root => do
    match ← store.get root with
    | .record "sequence.frontier.end" [] => pure []
    | .record "sequence.frontier.none" [rest] => pure (none :: (← readFrontier store fuel rest))
    | .record "sequence.frontier.some" [tree, rest] => pure (some tree :: (← readFrontier store fuel rest))
    | _ => throw (IO.userError "invalid sequence frontier")

def write (store : ObjectStore) (items : List ObjectRef) : IO ObjectRef := do
  let mut frontier : List (Option ObjectRef) := []
  for item in items do
    frontier ← carryStored store (← store.put (.record "sequence.leaf" [item])) frontier
  let mut result : Option ObjectRef := none
  for tree in frontier.reverse.filterMap id do
    result := some (← match result with
      | none => pure tree
      | some earlier => store.put (.record "sequence.join" [earlier, tree]))
  match result with
  | none => store.put (.record "sequence.empty" [])
  | some tree => pure tree

structure Page (budget : Nat) where
  items : Array ObjectRef
  bound : items.size ≤ budget
  next : List ObjectRef

/-- A decoded page instruction. Fanout is at most two; even the persisted
frontier is traversed as records rather than expanded into a resident list. -/
inductive Instruction where
  | empty
  | item (ref : ObjectRef)
  | one (ref : ObjectRef)
  | two (first second : ObjectRef)

def instruction : Object → Except String Instruction
  | .record "sequence.empty" [] | .record "sequence.frontier.end" [] => .ok .empty
  | .record "sequence.leaf" [item] => .ok (.item item)
  | .record "sequence.join" [left, right] => .ok (.two left right)
  | .record "sequence.frontier.none" [tail] => .ok (.one tail)
  | .record "sequence.frontier.some" [tree, tail] => .ok (.two tail tree)
  | _ => .error "invalid sequence record"

def Instruction.items : Instruction → List ObjectRef
  | .item ref => [ref]
  | _ => []

def Instruction.pending : Instruction → List ObjectRef
  | .empty | .item _ => []
  | .one ref => [ref]
  | .two first second => [first, second]

def advance (page : Page budget) (room : page.items.size < budget)
    (rest : List ObjectRef) (step : Instruction) : Page budget :=
  match step with
  | .empty => {page with next := rest}
  | .item ref => ⟨page.items.push ref, by simp only [Array.size_push]; omega, rest⟩
  | .one ref => {page with next := ref :: rest}
  | .two first second => {page with next := first :: second :: rest}

/-- The actual reader transition preserves the ordered pending suffix. Its
interpretation premise is the meaning of the one decoded immutable record. -/
theorem advance_preserves_order (page : Page budget) (room : page.items.size < budget)
    (rest : List ObjectRef) (step : Instruction) (contents : ObjectRef → List ObjectRef)
    (current : ObjectRef) (cursor : page.next = current :: rest)
    (decoded : contents current = step.items ++ step.pending.flatMap contents) :
    (advance page room rest step).items.toList ++
        (advance page room rest step).next.flatMap contents =
      page.items.toList ++ page.next.flatMap contents := by
  cases step <;> simp_all [advance, Instruction.items, Instruction.pending, List.append_assoc]

theorem advance_pending_bound (page : Page budget) (room : page.items.size < budget)
    (rest : List ObjectRef) (step : Instruction) :
    (advance page room rest step).next.length ≤ rest.length + 2 := by
  cases step <;> simp [advance] <;> omega

/-- A resumable metadata page contains only candidate references, never fabricated
Values. Binary-tree traversal preserves reference order and bounds allocation. -/
def readPage (store : ObjectStore) (todo : List ObjectRef) (budget : Nat := 64)
    (visits : Nat := 256) : IO (Page budget) := do
  unless budget > 0 && budget ≤ 256 && visits > 0 && visits ≤ 65536 do
    throw (IO.userError "invalid sequence page budget")
  let mut result : Page budget := ⟨#[], by simp, todo⟩
  for _ in [0:visits] do
    let current :: rest := result.next | break
    if room : result.items.size < budget then
      result := advance result room rest (← IO.ofExcept (instruction (← store.get current)))
    else break
  pure result

theorem page_is_bounded (page : Page budget) : page.items.size ≤ budget := page.bound

/-- A traversal stack lives in immutable records. A deep imported tree therefore
does not become a deep resident list. Only its current head is loaded. -/
def emptyCursor (store : ObjectStore) : IO ObjectRef :=
  store.put (.record "sequence.cursor.end" [])

def pushCursor (store : ObjectStore) (ref tail : ObjectRef) : IO ObjectRef :=
  store.put (.record "sequence.cursor.cons" [ref, tail])

structure StoredPage (budget : Nat) where
  items : Array ObjectRef
  bound : items.size ≤ budget
  cursor : ObjectRef
  complete : Bool

/-- Both the result and traversal state are bounded in RAM, independently of
the input tree's depth. Newly written cursor records must be pinned until the
caller atomically checkpoints this cursor with the page's applied effects. -/
def readStoredPage (store : ObjectStore) (cursor : ObjectRef)
    (budget : Nat := 64) (visits : Nat := 256) : IO (StoredPage budget) := do
  unless budget > 0 && budget ≤ 256 && visits > 0 && visits ≤ 65536 do
    throw (IO.userError "invalid sequence page budget")
  let mut result : StoredPage budget := ⟨#[], by simp, cursor, false⟩
  for _ in [0:visits] do
    if room : result.items.size < budget then
      match ← store.get result.cursor with
      | .record "sequence.cursor.end" [] =>
        result := {result with complete := true}
        break
      | .record "sequence.cursor.cons" [current, rest] =>
        let step ← IO.ofExcept (instruction (← store.get current))
        let page := advance ⟨result.items, result.bound, [current]⟩ room [] step
        let mut cursor := rest
        -- `advance_pending_bound` limits this list to two references. All
        -- previously pending nodes remain behind the persisted tail reference.
        for ref in page.next.reverse do cursor ← pushCursor store ref cursor
        result := ⟨page.items, page.bound, cursor, false⟩
      | _ => throw (IO.userError "invalid stored sequence cursor")
    else break
  pure result

theorem stored_page_is_bounded (page : StoredPage budget) : page.items.size ≤ budget := page.bound

/-- This path accepts a persisted carry frontier. Importing an older tree is
handled by the writer's metadata-only index rebuild, outside the hook process. -/
def append (store : ObjectStore) (root : ObjectRef) (items : List ObjectRef) : IO ObjectRef := do
  let mut frontier ← readFrontier store (root.height + 1) root
  for item in items do
    frontier ← carryStored store (← store.put (.record "sequence.leaf" [item])) frontier
  writeFrontier store frontier

end Eggshell.Storage.Sequence

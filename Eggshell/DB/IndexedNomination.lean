module

public import Eggshell.DB.MemoryIndex

@[expose] public section
namespace Eggshell.DB.IndexedNomination
open Storage MemoryIndex

/-- Query surfaces nominate Work only. Every missing posting root is still
a dependency; a later new match cannot hide behind the old result's owners. -/
def roots (source : ObjectRef) : List ObjectRef → Query.Plan String ObjectRef (List ShardedOrdered.Root)
  | [] => .done []
  | surface :: rest =>
    ShardedOrdered.readThen (surfacePostingTable source .work surface) fun head =>
      (roots source rest).map (head :: ·)

structure Entry where
  ordinal : Nat
  owner : ObjectRef
  deriving BEq, DecidableEq, Lean.ToJson, Lean.FromJson

def earlier (left right : Entry) : Entry :=
  if left.ordinal ≤ right.ordinal then left else right

def least : List Entry → Option Entry
  | [] => none
  | entry :: rest => some ((least rest).map (earlier entry) |>.getD entry)

theorem earlier_member (left right : Entry) : earlier left right = left ∨ earlier left right = right := by
  unfold earlier
  split <;> simp

theorem earlier_le_left (left right : Entry) : (earlier left right).ordinal ≤ left.ordinal := by
  unfold earlier
  split <;> simp_all <;> omega

theorem earlier_le_right (left right : Entry) : (earlier left right).ordinal ≤ right.ordinal := by
  unfold earlier
  split <;> simp_all

theorem least_member (entries : List Entry) (selected : Entry) (found : least entries = some selected) :
    selected ∈ entries := by
  induction entries generalizing selected with
  | nil => simp [least] at found
  | cons head tail ih =>
    cases rest : least tail with
    | none => simp [least, rest] at found; subst selected; simp
    | some best =>
      simp only [least, rest, Option.map_some, Option.getD_some, Option.some.injEq] at found
      cases found
      rcases earlier_member head best with eq | eq
      · simp [eq]
      · simp [eq, ih best rest]

theorem least_le (entries : List Entry) (selected : Entry) (found : least entries = some selected)
    (entry : Entry) (member : entry ∈ entries) : selected.ordinal ≤ entry.ordinal := by
  induction entries generalizing selected with
  | nil => simp at member
  | cons head tail ih =>
    cases rest : least tail with
    | none =>
      have empty : tail = [] := by
        cases tail with
        | nil => rfl
        | cons first more => simp [least] at rest
      subst tail
      simp [least] at found
      simp only [List.mem_singleton] at member
      subst selected; subst entry; omega
    | some best =>
      simp only [least, rest, Option.map_some, Option.getD_some, Option.some.injEq] at found
      cases found
      rcases List.mem_cons.mp member with rfl | inTail
      · exact earlier_le_left entry best
      · exact Nat.le_trans (earlier_le_right head best) (ih best rest inTail)

def Ordered (entries : List Entry) : Prop :=
  entries.Pairwise (fun left right => left.ordinal < right.ordinal)

/-- Selecting the least lookahead is selecting the least remaining candidate
over all postings, including every unread suffix of each ordered stream. -/
theorem least_is_global_minimum (postings : List (List Entry)) (selected : Entry)
    (ordered : ∀ lane ∈ postings, Ordered lane)
    (found : least (postings.filterMap List.head?) = some selected) :
    selected ∈ postings.flatten ∧
      ∀ entry ∈ postings.flatten, selected.ordinal ≤ entry.ordinal := by
  constructor
  · obtain ⟨lane, present, head⟩ := List.mem_filterMap.mp (least_member _ _ found)
    exact List.mem_flatten.mpr ⟨lane, present, List.mem_of_head? head⟩
  · intro entry member
    obtain ⟨lane, present, member⟩ := List.mem_flatten.mp member
    cases lane with
    | nil => simp at member
    | cons head tail =>
      have minimum := least_le _ _ found head
        (List.mem_filterMap.mpr ⟨head :: tail, present, rfl⟩)
      rcases List.mem_cons.mp member with rfl | inTail
      · exact minimum
      · have sorted := (List.pairwise_cons.mp (ordered _ present)).1 entry inTail
        omega

def retainHead (selected : Entry) (head : Option Entry) : Option Entry :=
  head.filter (fun entry => entry.ordinal != selected.ordinal)

def dropSelected (selected : Entry) (entries : List Entry) : List Entry :=
  match entries with
  | [] => []
  | head :: tail => (retainHead selected (some head)).toList ++ tail

/-- One merge step removes precisely the selected ordinal. It preserves all
other pending entries and their order; no old posting list is scanned to do it. -/
theorem dropSelected_exact (selected : Entry) (entries : List Entry)
    (ordered : Ordered entries)
    (minimum : ∀ entry ∈ entries, selected.ordinal ≤ entry.ordinal) :
    dropSelected selected entries = entries.filter (fun entry => entry.ordinal != selected.ordinal) := by
  cases entries with
  | nil => rfl
  | cons head tail =>
    have tailUnchanged : tail.filter (fun entry => entry.ordinal != selected.ordinal) = tail := by
      apply List.filter_eq_self.mpr
      intro entry member
      have gt := (List.pairwise_cons.mp ordered).1 entry member
      have le := minimum head (by simp)
      simp only [bne_iff_ne]
      omega
    simp only [dropSelected, retainHead, Option.filter_some, List.filter_cons, tailUnchanged]
    split <;> simp

structure Lane where
  /-- Present until the one logical posting root has been resolved from its
  fixed shard. Resolution is a bounded point lookup, never a shard scan. -/
  unresolved : Option ShardedOrdered.Root
  cursor : Cursor := ⟨[]⟩
  head : Option Entry := none
  previous : Option Nat := none
  deriving Lean.ToJson, Lean.FromJson

def Lane.ready (lane : Lane) : Bool :=
  lane.head.isSome || (lane.unresolved.isNone && lane.cursor.todo.isEmpty)

/-- A cursor belongs to one immutable snapshot. Concurrent publication never
splices new postings into the middle of an already started ordered answer. -/
structure Stream where
  snapshot : Head
  lanes : List Lane
  previous : Option Nat := none
  deriving Lean.ToJson, Lean.FromJson

def startWith (head : Head) (postings : List ShardedOrdered.Root) : Stream :=
  ⟨head, postings.eraseDups.map (fun root => ⟨some root, ⟨[]⟩, none, none⟩), none⟩

def start (snapshot : Snapshot) (postings : List ShardedOrdered.Root) : Stream :=
  startWith snapshot.head postings

def Stream.complete (stream : Stream) : Bool :=
  stream.lanes.all (fun lane =>
    lane.unresolved.isNone && lane.head.isNone && lane.cursor.todo.isEmpty)

/-- One priming step reads at most one owner. Empty traversal pages retain
their cursor; they are never confused with the absence of a matching owner. -/
def prime (store : ObjectStore) (getKey : String → IO (Option ObjectRef)) (lane : Lane) : IO Lane := do
  if lane.ready then return lane
  let lane ← match lane.unresolved with
    | none => pure lane
    | some root => pure {lane with
        unresolved := none
        cursor := Cursor.begin (← root.resolve store)}
  if lane.ready then return lane
  let page ← rows store lane.cursor 1 32
  let some owner := page.values[0]? | return {lane with cursor := page.next}
  let some ref ← getKey (ordinalKey owner) |
    throw (IO.userError "posting has no stable owner ordinal")
  let ordinal ← counter store (some ref)
  if let some previous := lane.previous then
    unless previous < ordinal do throw (IO.userError "posting order is inconsistent")
  pure {lane with cursor := page.next, head := some ⟨ordinal, owner⟩}

/-- Keep only one lookahead per posting stream. Preparation is itself paged,
so a long query does not require finishing all streams in a single step. -/
def primeOne (store : ObjectStore) (getKey : String → IO (Option ObjectRef)) : List Lane → IO (List Lane)
  | [] => pure []
  | lane :: rest =>
    if lane.ready then (lane :: ·) <$> primeOne store getKey rest
    else (· :: rest) <$> prime store getKey lane

def consume (selected : Entry) (lanes : List Lane) : IO (List Lane) :=
  lanes.mapM fun lane => do
    let some head := lane.head | return lane
    if head.ordinal != selected.ordinal then return lane
    unless head.owner == selected.owner do throw (IO.userError "one ordinal names two different owners")
    pure {lane with head := retainHead selected lane.head, previous := some selected.ordinal}

structure Page (budget : Nat) where
  entries : Array Entry
  bounded : entries.size ≤ budget
  next : Stream

/-- Union of ordered Work postings, without loading unrelated owners or any
Work/Outcome body. The continuation is explicit and bound to its snapshot.
The budget limits one page, not the number of candidates or client terminals. -/
def readPageWith (head : Head) (getKey : String → IO (Option ObjectRef)) (store : ObjectStore)
    (stream : Stream) (budget : Nat := 32)
    (steps : Nat := 128) : IO (Page budget) := do
  unless head == stream.snapshot do throw (IO.userError "nomination cursor belongs to another snapshot")
  unless budget > 0 && budget ≤ 256 && steps > 0 && steps ≤ 1024 do
    throw (IO.userError "invalid nomination page budget")
  let mut result : Page budget := ⟨#[], by simp, stream⟩
  for _ in [:steps] do
    if room : result.entries.size < budget then
      if result.next.complete then break
      if !(result.next.lanes.all Lane.ready) then
        result := {result with next := {result.next with lanes := ← primeOne store getKey result.next.lanes}}
      else
        let some selected := least (result.next.lanes.filterMap (·.head)) |
          throw (IO.userError "nonempty nomination cursor has no head")
        if let some previous := result.next.previous then
          unless previous < selected.ordinal do throw (IO.userError "nomination order is inconsistent")
        let lanes ← consume selected result.next.lanes
        result := ⟨result.entries.push selected, by simp only [Array.size_push]; omega,
          {result.next with lanes, previous := some selected.ordinal}⟩
    else break
  pure result

def readPage (snapshot : Snapshot) (stream : Stream) (budget : Nat := 32)
    (steps : Nat := 128) : IO (Page budget) :=
  readPageWith snapshot.head snapshot.get snapshot.db.objects.store stream budget steps

theorem page_bounded (page : Page budget) : page.entries.size ≤ budget := page.bounded

end Eggshell.DB.IndexedNomination

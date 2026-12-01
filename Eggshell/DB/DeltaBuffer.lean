module

public import Eggshell.DB.Radix
public import Std.Data.TreeMap.Lemmas

@[expose] public section
namespace Eggshell.DB.DeltaBuffer

open Std
abbrev Key := Radix.Key

/-- A missing map entry means unchanged; an entry containing `none` means
deleted. Conflating these states resurrects deleted rows during a flush. -/
abbrev Map (α : Type) := TreeMap Key (Option α)

def overlay (changes : Map α) (base : Key → Option α) (key : Key) : Option α :=
  match changes[key]? with
  | none => base key
  | some value => value

theorem overlay_insert (changes : Map α) (base : Key → Option α)
    (key query : Key) (value : Option α) :
    overlay (changes.insert key value) base query =
      if query = key then value else overlay changes base query := by
  simp only [overlay, TreeMap.getElem?_insert, compare_eq_iff_eq]
  by_cases same : query = key
  · subst query; simp
  · have reverse : key ≠ query := Ne.symm same
    simp [same, reverse]

def sequential (base : Key → Option α) : List (Key × Option α) → Key → Option α
  | [] => base
  | (key, value) :: rest => sequential (fun query => if query = key then value else base query) rest

theorem coalesce_exact (changes : Map α) (base : Key → Option α)
    (updates : List (Key × Option α)) :
    overlay (updates.foldl (fun acc row => acc.insert row.1 row.2) changes) base =
      sequential (overlay changes base) updates := by
  induction updates generalizing changes with
  | nil => rfl
  | cons row rest ih =>
    rw [List.foldl_cons, ih]
    simp only [sequential]
    congr 1
    funext query
    exact overlay_insert changes base row.1 query row.2

/-- The finite replay list has exactly one final edit per key and is sorted.
This is a storage-independent bound on the work submitted to persistence. -/
theorem rows_unique (changes : Map α) :
    changes.toList.Pairwise (fun a b => a.1 ≠ b.1) := by
  simpa only [compare_eq_iff_eq] using changes.distinct_keys_toList

theorem rows_ordered (changes : Map α) :
    changes.toList.Pairwise (fun a b => compare a.1 b.1 = .lt) :=
  changes.ordered_keys_toList

theorem rows_count (changes : Map α) : changes.toList.length = changes.size :=
  changes.length_toList

private theorem sequential_absent (base : Key → Option α)
    (rows : List (Key × Option α)) (query : Key)
    (absent : ∀ row ∈ rows, row.1 ≠ query) : sequential base rows query = base query := by
  induction rows generalizing base with
  | nil => rfl
  | cons row rest ih =>
    rw [sequential, ih]
    · simp [Ne.symm (absent row (by simp))]
    · intro item member; exact absent item (by simp [member])

private theorem sequential_member (base : Key → Option α)
    (rows : List (Key × Option α)) (unique : rows.Pairwise (fun a b => a.1 ≠ b.1))
    (query : Key) (value : Option α) (member : (query, value) ∈ rows) :
    sequential base rows query = value := by
  induction rows generalizing base with
  | nil => simp at member
  | cons row rest ih =>
    obtain ⟨separate, unique⟩ := List.pairwise_cons.mp unique
    rcases List.mem_cons.mp member with same | member
    · subst row
      rw [sequential, sequential_absent]
      · simp
      · intro item belongs; exact Ne.symm (separate item belongs)
    · exact ih _ unique member

/-- Replaying the sorted unique edits has exactly the same result as the
read-through overlay, for every key, including deletions and negative reads. -/
theorem replay_exact (changes : Map α) (base : Key → Option α) :
    sequential base changes.toList = overlay changes base := by
  funext query
  cases found : changes[query]? with
  | none =>
    rw [sequential_absent]
    · simp [overlay, found]
    · intro row member same
      have value := TreeMap.mem_toList_iff_getElem?_eq_some.mp member
      rw [same, found] at value
      contradiction
  | some value =>
    rw [sequential_member base _ (rows_unique changes) query value
      (TreeMap.mem_toList_iff_getElem?_eq_some.mpr found)]
    simp [overlay, found]

def weight (cost : Key → Option α → Nat) (changes : Map α) : Nat :=
  (changes.toList.map fun row => cost row.1 row.2 + 1).sum

theorem weight_rows (cost : Key → Option α → Nat) (changes : Map α) :
    changes.size ≤ weight cost changes := by
  rw [← rows_count]
  unfold weight
  induction changes.toList with
  | nil => simp
  | cons row rest ih => simp only [List.length_cons, List.map_cons, List.sum_cons]; omega

private theorem remove_weight (cost : Key → Option α → Nat)
    (rows : List (Key × Option α)) (unique : rows.Pairwise (fun a b => a.1 ≠ b.1))
    (key : Key) (value : Option (Option α))
    (exact : ∀ v, (key, v) ∈ rows ↔ value = some v) :
    (rows.map fun row => cost row.1 row.2 + 1).sum =
      (value.map (fun v => cost key v + 1)).getD 0 +
        ((rows.filter (fun row => !(key == row.1))).map fun row => cost row.1 row.2 + 1).sum := by
  induction rows with
  | nil =>
    cases value with
    | none => simp
    | some v => have := (exact v).mpr rfl; simp at this
  | cons row rest ih =>
    obtain ⟨separate, unique⟩ := List.pairwise_cons.mp unique
    by_cases same : key = row.1
    · have found := (exact row.2).mp (by simp [same])
      have absent : rest.filter (fun item => !(key == item.1)) = rest := by
        apply List.filter_eq_self.mpr
        intro item member
        have := separate item member
        simpa [same] using this
      simp only [found, List.map_cons, List.sum_cons, Option.map_some, Option.getD_some]
      rw [List.filter_cons_of_neg (by simp [same]), absent]
      simp [same]
    · have tail : ∀ v, (key, v) ∈ rest ↔ value = some v := by
        intro v
        have different : (key, v) ≠ row := by
          intro equal; exact same (congrArg Prod.fst equal)
        simpa only [List.mem_cons, different, false_or] using exact v
      have total := ih unique tail
      simp only [List.map_cons, List.sum_cons]
      simp only [show (key == row.1) = false from beq_eq_false_iff_ne.mpr same,
        Bool.not_false, List.filter_cons_of_pos, List.map_cons, List.sum_cons]
      omega

theorem weight_insert (cost : Key → Option α → Nat) (changes : Map α)
    (key : Key) (value : Option α) :
    weight cost (changes.insert key value) = weight cost changes -
      ((changes[key]?).map (fun v => cost key v + 1)).getD 0 + cost key value + 1 := by
  have removed := remove_weight cost changes.toList (rows_unique changes) key changes[key]?
    (fun _ => TreeMap.mem_toList_iff_getElem?_eq_some)
  have perm := (TreeMap.toList_insert_perm (t := changes) (k := key) (v := value)).map
    (fun row => cost row.1 row.2 + 1)
  have total := perm.sum_nat
  have predicates : (fun x : Key × Option α => decide (¬ (key == x.1) = true)) =
      (fun x => !(key == x.1)) := by
    funext x; cases (key == x.1) <;> rfl
  rw [predicates] at total
  simp only [List.map_cons, List.sum_cons] at total
  unfold weight
  omega

/-- Cached exact resident charge. A replacement refunds the old entry, so
repeated updates to one key do not consume additional buffer allowance. -/
structure Buffer (α : Type) (cost : Key → Option α → Nat) where
  changes : Map α
  charged : Nat
  exact : charged = weight cost changes

def empty : Buffer α cost := ⟨∅, 0, rfl⟩

def Buffer.set (buffer : Buffer α cost) (key : Key) (value : Option α) : Buffer α cost :=
  ⟨buffer.changes.insert key value,
    buffer.charged - ((buffer.changes[key]?).map (fun v => cost key v + 1)).getD 0 + cost key value + 1,
    by rw [weight_insert, buffer.exact]⟩

theorem set_exact (buffer : Buffer α cost) (key : Key) (value : Option α)
    (base : Key → Option α) (query : Key) :
    overlay (buffer.set key value).changes base query =
      if query = key then value else overlay buffer.changes base query :=
  overlay_insert _ _ _ _ _

theorem resident_bounded (buffer : Buffer α cost) (budget : Nat)
    (accepted : buffer.charged ≤ budget) : weight cost buffer.changes ≤ budget := by
  rw [← buffer.exact]; exact accepted

theorem replay_coalesced (changes : Map α) (base : Key → Option α)
    (updates : List (Key × Option α)) :
    sequential base (updates.foldl (fun acc row => acc.insert row.1 row.2) changes).toList =
      sequential (overlay changes base) updates := by
  rw [replay_exact, coalesce_exact]

end Eggshell.DB.DeltaBuffer

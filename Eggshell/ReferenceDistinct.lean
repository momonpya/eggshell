module

public import Eggshell.HashDistinct

@[expose] public section
namespace Eggshell.ReferenceDistinct

/-- Buckets contain source handles, never the represented bodies. A hash
only routes comparisons; every collision still uses exact source equality. -/
structure State (α : Type) where
  buckets : Std.HashMap UInt64 (List α) := {}
  count : Nat := 0

def containsM [Monad m] (same : α → α → m Bool) (item : α) : List α → m Bool
  | [] => pure false
  | head :: tail => do
      if ← same item head then return true
      containsM same item tail

def insertM [Monad m] (key : α → m UInt64) (same : α → α → m Bool)
    (state : State α) (item : α) : m (State α) := do
  let hash ← key item
  let bucket := state.buckets[hash]?.getD []
  if ← containsM same item bucket then return state
  pure ⟨state.buckets.insert hash (item :: bucket), state.count + 1⟩

def countM [Monad m] (key : α → m UInt64) (same : α → α → m Bool)
    (items : List α) : m Nat := do
  let state ← items.foldlM (insertM key same) {}
  pure state.count

def Valid [BEq β] (interpret : α → β) (key : β → UInt64)
    (state : State α) (seen : List β) : Prop :=
  state.count = seen.length ∧ ∀ hash,
    (state.buckets[hash]?.getD []).map interpret = seen.filter (fun item => key item == hash)

theorem empty_valid [BEq β] (interpret : α → β) (key : β → UInt64) :
    Valid interpret key ({} : State α) [] := by
  constructor
  · rfl
  · intro hash; simp

theorem contains_reference [BEq β] (interpret : α → β) (item : α) (bucket : List α) :
    (containsM (m := Id) (fun a b => pure (interpret a == interpret b)) item bucket).run =
      (bucket.map interpret).any (fun other => interpret item == other) := by
  induction bucket with
  | nil => rfl
  | cons head tail ih =>
    simp only [containsM, Id.run_bind, Id.run_pure, List.map_cons, List.any_cons]
    cases interpret item == interpret head <;> simp [ih]

theorem filtered_contains [BEq β] [LawfulBEq β] (key : β → UInt64)
    (seen : List β) (item : β) :
    (seen.filter (fun other => key other == key item)).any (fun other => item == other) =
      seen.contains item := by
  apply Bool.eq_iff_iff.mpr
  simp only [List.any_eq_true, List.mem_filter, beq_iff_eq, List.contains_iff_mem]
  constructor
  · rintro ⟨other, ⟨member, _⟩, equal⟩; simpa [equal] using member
  · intro member; exact ⟨item, ⟨member, rfl⟩, rfl⟩

theorem push_valid [BEq β] (interpret : α → β) (key : β → UInt64)
    (state : State α) (seen : List β) (valid : Valid interpret key state seen) (item : α) :
    Valid interpret key
      ⟨state.buckets.insert (key (interpret item))
        (item :: state.buckets[key (interpret item)]?.getD []), state.count + 1⟩
      (interpret item :: seen) := by
  constructor
  · simpa using valid.1
  · intro hash
    simp only [Std.HashMap.getElem?_insert, List.filter_cons]
    by_cases equal : key (interpret item) = hash
    · subst hash; simp [valid.2]
    · simp [equal, valid.2]

/-- One indexed insertion preserves the exact newest-first distinct reference
list. Hash equality only selects a bucket; exact equality still decides
whether the item was already present. -/
theorem insertM_valid [BEq β] [LawfulBEq β]
    (interpret : α → β) (key : β → UInt64)
    (state : State α) (seen : List β) (valid : Valid interpret key state seen)
    (item : α) :
    Valid interpret key
      ((insertM (m := Id) (fun item => pure (key (interpret item)))
        (fun a b => pure (interpret a == interpret b)) state item).run)
      (if seen.contains (interpret item) then seen else interpret item :: seen) := by
  unfold insertM
  simp only [Id.run_bind, Id.run_pure]
  rw [contains_reference interpret item, valid.2, filtered_contains]
  cases present : seen.contains (interpret item)
  · simpa [present] using push_valid interpret key state seen valid item
  · simpa [present] using valid

private theorem id_bind (item : Id α) (next : α → Id β) : item >>= next = next item := rfl
private theorem id_pure (item : α) : (pure item : Id α) = item := rfl

/-- The count is exactly the reference deduplication count, even when every
hash collides. The proof does not assume hashes are injective. -/
theorem fold_reference [BEq β] [LawfulBEq β]
    (interpret : α → β) (key : β → UInt64) (items : List α)
    (state : State α) (seen : List β) (valid : Valid interpret key state seen) :
    ((items.foldlM (insertM (m := Id) (fun item => pure (key (interpret item)))
        (fun a b => pure (interpret a == interpret b))) state).run).count =
      (List.eraseDupsBy.loop (· == ·) (items.map interpret) seen).length := by
  induction items generalizing state seen with
  | nil => simpa [List.eraseDupsBy.loop] using valid.1
  | cons head tail ih =>
    have found := contains_reference interpret head (state.buckets[key (interpret head)]?.getD [])
    rw [valid.2, filtered_contains] at found
    simp only [id_pure, Id.run] at found
    simp only [List.foldlM_cons, insertM, id_bind, id_pure,
      List.map_cons, List.eraseDupsBy.loop, ← List.contains_eq_any_beq]
    rw [found]
    cases present : seen.contains (interpret head) with
    | true => simp only [↓reduceIte]; exact ih state seen valid
    | false => simp only [Bool.false_eq_true, ↓reduceIte]; exact ih _ _ (push_valid interpret key state seen valid head)

theorem count_reference [BEq β] [LawfulBEq β]
    (interpret : α → β) (key : β → UInt64) (items : List α) :
    (countM (m := Id) (fun item => pure (key (interpret item)))
      (fun a b => pure (interpret a == interpret b)) items).run =
      (items.map interpret).eraseDups.length := by
  exact fold_reference interpret key items {} [] (empty_valid interpret key)

end Eggshell.ReferenceDistinct

module

public import Std

@[expose] public section
namespace Eggshell.TransportBudget

variable {α : Type u} {β : Type v}

/-- A renderer returns a complete item or no item, never a truncated success. -/
structure Item (size : α → Nat) (allowance : Nat) where
  value : α
  bound : size value ≤ allowance

@[ext] theorem Item.ext {size : α → Nat} {allowance : Nat}
    {left right : Item size allowance} (same : left.value = right.value) : left = right := by
  cases left
  cases right
  cases same
  rfl

def checked (size : α → Nat) (allowance : Nat) (value : α) : Option (Item size allowance) :=
  if fits : size value ≤ allowance then some ⟨value, fits⟩ else none

structure Batch (size : α → Nat) (allowance : Nat) where
  values : List α
  bound : (values.map size).sum ≤ allowance

/-- Render in selection order against the remaining allowance. Oversized items
leave room for later items, and retained output is bounded by transport size. -/
def fitM [Monad m] (size : β → Nat)
    (render : (allowance : Nat) → α → m (Option (Item size allowance))) :
    (allowance : Nat) → List α → m (Batch size allowance)
  | allowance, [] => pure ⟨[], by simp⟩
  | allowance, item :: rest => do
      match ← render allowance item with
      | none => fitM size render allowance rest
      | some fitted =>
        let tail ← fitM size render (allowance - size fitted.value) rest
        pure ⟨fitted.value :: tail.values, by
          have left := fitted.bound
          have right := tail.bound
          simp only [List.map_cons, List.sum_cons]
          omega⟩

def fit (size : α → Nat) : Nat → List α → List α
  | _, [] => []
  | allowance, item :: rest =>
      if size item ≤ allowance then item :: fit size (allowance - size item) rest
      else fit size allowance rest

/-- Every part of one item must fit. Unlike fitM, no missing part can be
silently omitted from a successfully rendered item. -/
def joinM [Monad m]
    (render : (allowance : Nat) → α → m (Option (Item String.length allowance))) :
    (allowance : Nat) → List α → m (Option (Item String.length allowance))
  | _, [] => pure (some ⟨"", by simp⟩)
  | allowance, item :: rest => do
      let some first ← render allowance item | return none
      let some tail ← joinM render (allowance - first.value.length) rest | return none
      pure (some ⟨first.value ++ tail.value, by
        have left := first.bound
        have right := tail.bound
        simp only [String.length_append]
        omega⟩)

theorem joinM_exact [Monad m] [LawfulMonad m]
    (render : (allowance : Nat) → α → m (Option (Item String.length allowance)))
    (reference : α → String)
    (exact : ∀ allowance item, render allowance item =
      pure (checked String.length allowance (reference item)))
    (allowance : Nat) (items : List α) :
    joinM render allowance items =
      pure (checked String.length allowance (String.join (items.map reference))) := by
  induction items generalizing allowance with
  | nil => simp [joinM, checked]
  | cons item rest ih =>
      simp only [joinM, exact, List.map_cons, String.join_cons]
      by_cases first : (reference item).length ≤ allowance
      · simp only [checked, dif_pos first, pure_bind]
        rw [ih]
        by_cases tail : (String.join (rest.map reference)).length ≤ allowance - (reference item).length
        · have total : (reference item ++ String.join (rest.map reference)).length ≤ allowance := by
            simp only [String.length_append]; omega
          simp only [checked, dif_pos tail, dif_pos total, pure_bind]
        · have total : ¬(reference item ++ String.join (rest.map reference)).length ≤ allowance := by
            simp only [String.length_append]; omega
          simp only [checked, dif_neg tail, dif_neg total, pure_bind]
      · have total : ¬(reference item ++ String.join (rest.map reference)).length ≤ allowance := by
          simp only [String.length_append]; omega
        simp only [checked, dif_neg first, dif_neg total, pure_bind]

/-- Exact correspondence to eager filtering, including order and skipped items.
The premise is an explicit renderer refinement, not an assumption about IO. -/
theorem fitM_exact [Monad m] [LawfulMonad m] (size : β → Nat)
    (render : (allowance : Nat) → α → m (Option (Item size allowance)))
    (reference : α → Option β)
    (exact : ∀ allowance item, render allowance item =
      pure ((reference item).bind (checked size allowance)))
    (allowance : Nat) (items : List α) :
    (·.values) <$> fitM size render allowance items =
      pure (fit size allowance (items.filterMap reference)) := by
  induction items generalizing allowance with
  | nil => simp [fitM, fit]
  | cons item rest ih =>
      simp only [fitM, exact, List.filterMap_cons]
      cases result : reference item with
      | none => simpa [result] using ih allowance
      | some value =>
          by_cases fits : size value ≤ allowance
          · simpa [checked, fits, fit, Function.comp_def] using
              congrArg (fun action => (value :: ·) <$> action)
                (ih (allowance - size value))
          · simpa [checked, result, fits, fit] using ih allowance

end Eggshell.TransportBudget

module

public import Eggshell.DB.OrderedTable
public import Eggshell.DB.KeyCodec
public import Eggshell.DB.Query

@[expose] public section
namespace Eggshell.DB.Dependency
open Lean Storage

/-- Track the logical value actually used by a computation. A row lookup
depends on that row, not the storage path/root used to reach it. A posting
enumeration deliberately uses `scalar (tableKey table)` so new matches are
still observed. These cases cannot alias through a string naming convention. -/
inductive Key where
  | scalar (key : String)
  | row (table key : String)
  | ordinal (table : String) (ordinal : Nat)
  deriving BEq, DecidableEq, ToJson, FromJson

def readM [Monad m] (top : String → m (Option α))
    (lookup : Option α → Radix.Key → m (Option α)) : Key → m (Option α)
  | .scalar key => top key
  | .row table key => do lookup (← top (tableKey table)) (bits key.toUTF8)
  | .ordinal table ordinal => do lookup (← top (tableKey table)) (OrderedKey.encode ordinal)

def readWith (store : ObjectStore) (top : String → IO (Option ObjectRef)) : Key → IO (Option ObjectRef)
  | .scalar key => top key
  | .row table key => tableLookupWith store top table (bits key.toUTF8)
  | .ordinal table ordinal => tableLookupWith store top table (OrderedKey.encode ordinal)

/-- Moving the executed dependency reader across the typed table boundary
preserves every actual scalar, row and ordinal lookup, including absence. -/
theorem readWith_refinement (store : ObjectStore) (top : String → IO (Option ObjectRef)) (key : Key) :
    readWith store top key = readM top (fun root key => DB.get store root key) key := by
  cases key <;> simp only [readWith, readM, tableLookupWith_refinement]

def read (top : String → Option α) (lookup : Option α → Radix.Key → Option α) : Key → Option α
  | .scalar key => top key
  | .row table key => lookup (top (tableKey table)) (bits key.toUTF8)
  | .ordinal table ordinal => lookup (top (tableKey table)) (OrderedKey.encode ordinal)

theorem readM_identity (top : String → Option α)
    (lookup : Option α → Radix.Key → Option α) (key : Key) :
    (readM (m := Id) top lookup key).run = read top lookup key := by
  cases key <;> rfl

/-- An unrelated row edit may change the table root, but not the dependency
value. This follows from the same radix editor used by persistent writes. -/
theorem row_edit_unrelated (resolve : ρ → Radix.Key → Option α) (tree : Radix.Tree α ρ)
    (key query : String) (value : Option α) (next : Radix.Node α ρ)
    (different : query.toUTF8 ≠ key.toUTF8)
    (accepted : Radix.update tree (bits key.toUTF8) value = .ok next) :
    Radix.lookup resolve (Radix.prune next.tree) (bits query.toUTF8) =
      Radix.lookup resolve tree (bits query.toUTF8) := by
  rw [Radix.prune_lookup, Radix.update_lookup _ _ _ _ _ accepted]
  exact if_neg (fun same => different (bits_injective same))

def validateM [Monad m] [BEq α] (lookup : Key → m (Option α)) :
    List (Query.Read Key α) → m Bool
  | [] => pure true
  | entry :: rest => do
    if (← lookup entry.key) != entry.value then return false
    validateM lookup rest

theorem validateM_identity [BEq α] (lookup : Key → Option α) (reads : List (Query.Read Key α)) :
    (validateM (m := Id) lookup reads).run = Query.validate lookup reads := by
  induction reads with
  | nil => rfl
  | cons entry rest ih =>
    change (if lookup entry.key != entry.value then false else
      (validateM (m := Id) lookup rest).run) =
      ((lookup entry.key == entry.value) && Query.validate lookup rest)
    rw [ih]
    cases same : lookup entry.key == entry.value <;> simp [bne_eq, same]

/-- This proves reuse against fresh evaluation of the same demand, including
absent rows. It does not require unchanged intermediate table roots. The
caller additionally binds the trace to the admitted database identity. -/
theorem reuse_exact [BEq α] [LawfulBEq α]
    (before after : Key → Option α) (plan : Query.Plan Key α β)
    (valid : (validateM (m := Id) after (Query.run before plan).reads).run = true) :
    Query.run after plan = Query.run before plan := by
  rw [validateM_identity] at valid
  exact Query.reuse_exact before after plan (Query.validate_sound after _ valid)

def validateWith (store : ObjectStore) (getKey : String → IO (Option ObjectRef))
    (reads : List (Query.Read Key ObjectRef)) : IO Bool :=
  validateM (readWith store getKey) reads

def lift (entry : Query.Read String α) : Query.Read Key α :=
  ⟨.scalar entry.key, entry.value⟩

end Eggshell.DB.Dependency

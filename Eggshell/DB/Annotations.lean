module

public import Lean.Data.Json

@[expose] public section
namespace Eggshell.DB.Annotations
open Lean

/-- Small derived metadata shares an immutable object's lifetime. Namespaces
allow independent algorithms to cache scalars without replacing each other's
results. This page budget is not a limit on stored graph data. -/
abbrev Fields := List (String × String)

def lookup (fields : Fields) (name : String) : Option String :=
  (fields.find? (fun item => item.1 == name)).map Prod.snd

def bytes (fields : Fields) : Nat := (toJson fields).compress.utf8ByteSize

def checked (fields : Fields) : Except String Fields :=
  if bytes fields ≤ 4096 then .ok fields else .error "object annotations exceed their page budget"

def put (fields : Fields) (name value : String) : Except String Fields :=
  if name.isEmpty then .error "empty object annotation namespace"
  else match lookup fields name with
    | none => checked ((name, value) :: fields)
    | some old => if old = value then checked fields else .error "immutable object annotation changed"

theorem checked_exact (fields next : Fields) (written : checked fields = .ok next) :
    fields = next ∧ bytes next ≤ 4096 := by
  unfold checked at written
  split at written <;> try contradiction
  cases written
  exact ⟨rfl, by assumption⟩

theorem accepted (fields next : Fields) (name value : String)
    (written : put fields name value = .ok next) :
    lookup next name = some value ∧ bytes next ≤ 4096 := by
  unfold put at written
  split at written <;> try contradiction
  cases known : lookup fields name with
  | none =>
    simp only [known] at written
    obtain ⟨rfl, bounded⟩ := checked_exact _ _ written
    exact ⟨by simp [lookup], bounded⟩
  | some old =>
    simp only [known] at written
    split at written <;> try contradiction
    next same =>
      subst old
      obtain ⟨rfl, bounded⟩ := checked_exact _ _ written
      exact ⟨known, bounded⟩

theorem other_unchanged (fields next : Fields) (name other value : String)
    (different : other ≠ name) (written : put fields name value = .ok next) :
    lookup next other = lookup fields other := by
  unfold put at written
  split at written <;> try contradiction
  cases known : lookup fields name with
  | none =>
    simp only [known] at written
    obtain ⟨rfl, _⟩ := checked_exact _ _ written
    simp [lookup, Ne.symm different]
  | some old =>
    simp only [known] at written
    split at written <;> try contradiction
    obtain ⟨rfl, _⟩ := checked_exact _ _ written
    rfl

theorem immutable (fields next : Fields) (name previous value : String)
    (known : lookup fields name = some previous) (written : put fields name value = .ok next) :
    previous = value := by
  unfold put at written
  split at written <;> try contradiction
  simp only [known] at written
  split at written
  · assumption
  · contradiction

theorem preserves_known (fields next : Fields) (name other value previous : String)
    (known : lookup fields other = some previous) (written : put fields name value = .ok next) :
    lookup next other = some previous := by
  by_cases same : other = name
  · subst other
    have equal := immutable fields next name previous value known written
    rw [equal]
    exact (accepted fields next name value written).1
  · rw [other_unchanged fields next name other value same written]
    exact known

/-- Shared transfer loop: archive IO instantiates `write` with the physical
annotation operation, whose pure transition is `put`. -/
def transferM [Monad m] (write : σ → String → String → m σ) (state : σ) : Fields → m σ
  | [] => pure state
  | (name, value) :: tail => do transferM write (← write state name value) tail

theorem transfer_preserves (items fields next : Fields) (name value : String)
    (known : lookup fields name = some value)
    (written : transferM (m := Except String) put fields items = .ok next) :
    lookup next name = some value := by
  induction items generalizing fields next with
  | nil => cases written; exact known
  | cons head tail ih =>
    rcases head with ⟨key, data⟩
    cases changed : put fields key data with
    | error error =>
      simp only [transferM, changed] at written
      cases written
    | ok middle =>
      simp only [transferM, changed] at written
      exact ih middle next (preserves_known fields middle key name data value known changed) written

theorem transfer_copies (items fields next : Fields)
    (written : transferM (m := Except String) put fields items = .ok next) :
    ∀ name value, (name, value) ∈ items → lookup next name = some value := by
  induction items generalizing fields next with
  | nil => simp
  | cons head tail ih =>
    rcases head with ⟨key, data⟩
    cases changed : put fields key data with
    | error error =>
      simp only [transferM, changed] at written
      cases written
    | ok middle =>
      simp only [transferM, changed] at written
      intro name value member
      rcases List.mem_cons.mp member with same | remaining
      · cases same
        exact transfer_preserves tail middle next key data
          (accepted fields middle key data changed).1 written
      · exact ih middle next written name value remaining

end Eggshell.DB.Annotations

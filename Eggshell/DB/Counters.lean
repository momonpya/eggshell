module

public import Std

@[expose] public section
namespace Eggshell.DB.Counters

/-- Membership, not the number of term occurrences, controls a count update.
Both the posting writer and the owner writer use this transition. -/
def insertCount (alreadyPresent : Bool) (count : Nat) : Nat :=
  if alreadyPresent then count else count + 1

def addMember [BEq α] (members : List α) (value : α) : List α :=
  if members.contains value then members else value :: members

theorem insertCount_exact [BEq α] [LawfulBEq α] (members : List α) (value : α) :
    insertCount (members.contains value) members.length = (addMember members value).length := by
  simp only [addMember, insertCount]
  split <;> simp_all

/-- Full document-frequency recalculation after adding one owner agrees with
the incremental membership update, including a replay of an existing owner. -/
theorem frequency_exact [BEq α] [LawfulBEq α] (members : List α) (value : α)
    (hasTerm : α → Bool) :
    (addMember members value).countP hasTerm = members.countP hasTerm +
      if members.contains value || !hasTerm value then 0 else 1 := by
  unfold addMember
  split <;> simp_all [List.countP_cons]
  cases hasTerm value <;> simp

def observe [BEq α] (seen : List α) (counts : α → Nat) (term : α) : List α × (α → Nat) :=
  (addMember seen term, fun query =>
    if query == term then insertCount (seen.contains term) (counts query) else counts query)

/-- This invariant is valid in the middle of indexing a document. Repeated
terms have only one vote in frequency, across Work and Outcome fields. -/
def Accurate [BEq α] (base : α → Nat) (seen : List α) (counts : α → Nat) : Prop :=
  ∀ term, counts term = base term + if seen.contains term then 1 else 0

theorem observe_exact [BEq α] [LawfulBEq α] (base : α → Nat) (seen : List α)
    (counts : α → Nat) (accurate : Accurate base seen counts) (term : α) :
    Accurate base (observe seen counts term).1 (observe seen counts term).2 := by
  intro query
  have old := accurate query
  by_cases equal : query = term
  · subst query
    simp only [observe, beq_self_eq_true, ↓reduceIte, insertCount, addMember]
    split <;> simp_all
  · by_cases present : term ∈ seen <;> simp [observe, addMember, equal, present, old]

theorem insertion_replay (count : Nat) : insertCount true count = count := rfl

end Eggshell.DB.Counters

module

public import Eggshell.Storage.Objects

@[expose] public section
namespace Eggshell.DB.DeferredCandidates
open Storage

def capacity : Nat := 64

/-- New objects are protected by the current writer operation. Delay their
zero-reference index entry until their nearby parents have been written. -/
structure Pending where
  entries : List ObjectRef
  bounded : entries.length ≤ capacity
  unique : entries.Nodup

def empty : Pending := ⟨[], by simp, by simp⟩

def Pending.contains (pending : Pending) (ref : ObjectRef) : Bool :=
  pending.entries.any (fun item => decide (item = ref))

theorem contains_exact (pending : Pending) (ref : ObjectRef) :
    pending.contains ref = true ↔ ref ∈ pending.entries := by
  simp [Pending.contains]

def offered (pending : Pending) (ref : ObjectRef) : List ObjectRef :=
  ref :: pending.entries.filter (fun old => decide (old ≠ ref))

theorem offered_unique (pending : Pending) (ref : ObjectRef) : (offered pending ref).Nodup := by
  simp only [offered, List.nodup_cons]
  constructor
  · simp
  · exact pending.unique.filter _

structure Offer where
  pending : Pending
  flush : List ObjectRef

def offer (pending : Pending) (ref : ObjectRef) : Offer :=
  let next := offered pending ref
  ⟨⟨next.take capacity, by simp; exact Nat.min_le_left _ _,
    (offered_unique pending ref).take⟩, next.drop capacity⟩

theorem offer_partition (pending : Pending) (ref : ObjectRef) :
    (offer pending ref).pending.entries ++ (offer pending ref).flush = offered pending ref := by
  simp only [offer, List.take_append_drop]

theorem offer_covers (pending : Pending) (ref query : ObjectRef)
    (known : query = ref ∨ query ∈ pending.entries) :
    query ∈ (offer pending ref).pending.entries ∨ query ∈ (offer pending ref).flush := by
  rw [← List.mem_append, offer_partition]
  simp only [offered, List.mem_cons, List.mem_filter, decide_eq_true_eq]
  rcases known with same | old
  · exact Or.inl same
  · by_cases same : query = ref
    · exact Or.inl same
    · exact Or.inr ⟨old, same⟩

theorem flushed_not_pending (pending : Pending) (ref query : ObjectRef)
    (flushed : query ∈ (offer pending ref).flush) :
    query ∉ (offer pending ref).pending.entries := by
  have unique : ((offer pending ref).pending.entries ++ (offer pending ref).flush).Nodup := by
    rw [offer_partition]
    exact offered_unique pending ref
  have disjoint := (List.nodup_append.mp unique).2.2
  intro retained
  exact disjoint query retained query flushed rfl

theorem flush_count (pending : Pending) (ref : ObjectRef) : (offer pending ref).flush.length ≤ 1 := by
  have filtered := List.length_filter_le (fun old => decide (old ≠ ref)) pending.entries
  have bound := pending.bounded
  simp only [offer, offered, List.length_drop, List.length_cons]
  omega

/-- Executed by reference-count changes. Deferred objects intentionally have
no candidate row; all other zero-reference objects do. -/
def needs (deferred : Bool) (incoming : Nat) : Bool := !deferred && incoming == 0

theorem deferred_has_no_candidate (incoming : Nat) : needs true incoming = false := by simp [needs]

theorem flushed_exact (incoming : Nat) : needs false incoming = (incoming == 0) := by simp [needs]

theorem eligible_has_candidate (deferred : Bool) (incoming holder owner : Nat)
    (held : deferred = true → holder = owner) (eligible : incoming = 0 ∧ holder < owner) :
    needs deferred incoming = true := by
  cases deferred with
  | false => simp [needs, eligible.1]
  | true => have same := held rfl; omega

/-- Resolving every pending entry restores the complete candidate predicate
before publication. Only the pending objects' rows need to be touched. -/
theorem resolved_complete (pending : Pending) (incoming : ObjectRef → Nat)
    (indexed : ObjectRef → Bool)
    (accurate : ∀ ref, indexed ref = needs (pending.contains ref) (incoming ref)) (ref : ObjectRef) :
    (if pending.contains ref then incoming ref == 0 else indexed ref) = (incoming ref == 0) := by
  rw [accurate]
  cases pending.contains ref <;> simp [needs]

/-- Production flush loop; IO supplies the checked candidate-row edit, while
the model below states its observable index effect for every reference. -/
def flushM [Monad m] (write : σ → ObjectRef → m σ) (state : σ) : List ObjectRef → m σ
  | [] => pure state
  | ref :: rest => do
    let next ← write state ref
    flushM write next rest

theorem flushM_exact (view : σ → ObjectRef → Bool) (incoming : ObjectRef → Nat)
    (write : σ → ObjectRef → σ)
    (written : ∀ state ref query, view (write state ref) query =
      if query = ref then incoming query == 0 else view state query)
    (state : σ) (refs : List ObjectRef) (query : ObjectRef) :
    view ((flushM (m := Id) (fun state ref => pure (write state ref)) state refs).run) query =
      if refs.any (fun ref => decide (ref = query)) then incoming query == 0 else view state query := by
  induction refs generalizing state with
  | nil => rfl
  | cons ref rest ih =>
    simp only [flushM, Id.run_bind, Id.run_pure]
    rw [ih, written]
    by_cases same : query = ref
    · subst ref
      cases rest.any (fun ref => decide (ref = query)) <;> simp [List.any_cons]
    · have other : ref ≠ query := fun equal => same equal.symm
      have different : decide (ref = query) = false := by simpa using other
      simp only [List.any_cons, different, Bool.false_or, if_neg same]

theorem flushM_complete (view : σ → ObjectRef → Bool) (incoming : ObjectRef → Nat)
    (write : σ → ObjectRef → σ)
    (written : ∀ state ref query, view (write state ref) query =
      if query = ref then incoming query == 0 else view state query)
    (state : σ) (pending : Pending)
    (accurate : ∀ ref, view state ref = needs (pending.contains ref) (incoming ref))
    (ref : ObjectRef) :
    view ((flushM (m := Id) (fun state ref => pure (write state ref)) state pending.entries).run) ref =
      (incoming ref == 0) := by
  rw [flushM_exact view incoming write written]
  exact resolved_complete pending incoming (view state) accurate ref

end Eggshell.DB.DeferredCandidates

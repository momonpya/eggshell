module

public import Eggshell.Storage.Objects

@[expose] public section
namespace Eggshell.DB.ImmutableCache
open Lean Storage

/-- Account for the key and the encoded value, including empty objects.
This is a retained-encoding budget, not an exact allocator/RSS bound. -/
def charge (ref : ObjectRef) (object : Object) : Nat :=
  1 + (toJson ref).compress.utf8ByteSize + object.encode.size

structure Entry where
  ref : ObjectRef
  object : Object
  bytes : Nat
  exact : bytes = charge ref object

def entry (ref : ObjectRef) (object : Object) : Entry :=
  ⟨ref, object, charge ref object, rfl⟩

def bytes (entries : List Entry) : Nat := (entries.map (·.bytes)).sum

/-- Keep the most recent prefix that fits. Every discarded value remains in
the immutable store; eviction never changes roots or reference ownership. -/
def trim (budget : Nat) : List Entry → {kept : List Entry // bytes kept ≤ budget}
  | [] => ⟨[], by simp [bytes]⟩
  | head :: rest =>
    if fits : head.bytes ≤ budget then
      let tail := trim (budget - head.bytes) rest
      ⟨head :: tail.val, by
        have bound := tail.property
        simp only [bytes, List.map_cons, List.sum_cons] at *
        omega⟩
    else ⟨[], by simp [bytes]⟩

theorem trim_subset (budget : Nat) (entries : List Entry) (item : Entry)
    (present : item ∈ (trim budget entries).val) : item ∈ entries := by
  induction entries generalizing budget with
  | nil => simp [trim] at present
  | cons head rest ih =>
    simp only [trim] at present
    split at present
    · simp only [List.mem_cons] at present ⊢
      rcases present with same | tail
      · exact Or.inl same
      · exact Or.inr (ih _ tail)
    · simp at present

def budget : Nat := 65536

structure Cache where
  entries : List Entry := []
  bounded : bytes entries ≤ budget := by simp [Eggshell.DB.ImmutableCache.bytes]

def empty : Cache := ⟨[], by simp [bytes]⟩

def rememberEntry (cache : Cache) (item : Entry) : Cache :=
  if item.bytes ≤ budget then
    let next := trim budget (item :: cache.entries.filter (fun old => decide (old.ref ≠ item.ref)))
    ⟨next.val, next.property⟩
  else cache

def remember (cache : Cache) (ref : ObjectRef) (object : Object) : Cache :=
  rememberEntry cache (entry ref object)

def lookup (cache : Cache) (ref : ObjectRef) : Option Entry :=
  cache.entries.find? (fun item => decide (item.ref = ref))

def Sound (image : ObjectRef → Option Object) (cache : Cache) : Prop :=
  ∀ item ∈ cache.entries, image item.ref = some item.object

theorem lookup_exact (cache : Cache) (ref : ObjectRef) (item : Entry)
    (found : lookup cache ref = some item) : item ∈ cache.entries ∧ item.ref = ref := by
  constructor
  · exact List.mem_of_find?_eq_some found
  · have accepted := List.find?_some found
    simpa using accepted

theorem lookup_sound (image : ObjectRef → Option Object) (cache : Cache)
    (sound : Sound image cache) (ref : ObjectRef) (item : Entry)
    (found : lookup cache ref = some item) : image ref = some item.object := by
  obtain ⟨present, rfl⟩ := lookup_exact cache ref item found
  exact sound item present

theorem rememberEntry_sound (image : ObjectRef → Option Object) (cache : Cache) (item : Entry)
    (sound : Sound image cache) (checked : image item.ref = some item.object) :
    Sound image (rememberEntry cache item) := by
  intro next present
  unfold rememberEntry at present
  split at present
  · have member := trim_subset _ _ next present
    simp only [List.mem_cons, List.mem_filter] at member
    rcases member with same | ⟨old, _⟩
    · subst next; exact checked
    · exact sound next old
  · exact sound next present

theorem remember_sound (image : ObjectRef → Option Object) (cache : Cache)
    (ref : ObjectRef) (object : Object) (sound : Sound image cache)
    (checked : image ref = some object) : Sound image (remember cache ref object) :=
  rememberEntry_sound image cache (entry ref object) sound checked

theorem retained_bytes (cache : Cache) :
    (cache.entries.map fun item => charge item.ref item.object).sum ≤ budget := by
  have same : cache.entries.map (fun item => charge item.ref item.object) = cache.entries.map (·.bytes) := by
    apply List.map_congr_left
    intro item _
    exact item.exact.symm
  rw [same]
  exact cache.bounded

theorem entry_count (entries : List Entry) : entries.length ≤ bytes entries := by
  induction entries with
  | nil => simp [bytes]
  | cons head rest ih =>
    have positive : 0 < head.bytes := by rw [head.exact]; unfold charge; omega
    simp only [List.length_cons, bytes, List.map_cons, List.sum_cons] at *
    omega

/-- New roots are not aliases for previously checked objects: a lookup can
hit only an exactly equal complete ObjectRef, not its name or a hash prefix. -/
theorem unseen_misses (cache : Cache) (ref : ObjectRef)
    (absent : ∀ item ∈ cache.entries, item.ref ≠ ref) : lookup cache ref = none := by
  cases found : lookup cache ref with
  | none => rfl
  | some item =>
    obtain ⟨present, same⟩ := lookup_exact cache ref item found
    exact False.elim (absent item present same)

theorem empty_sound (image : ObjectRef → Option Object) : Sound image {} := by
  intro item present; simp at present

/-- The cache survives only while its immutable objects remain valid. The
session's root/holder protection establishes that preservation; rollback and
scope exit explicitly clear the cache instead of assuming preservation. -/
theorem sound_preserved (before after : ObjectRef → Option Object) (cache : Cache)
    (sound : Sound before cache)
    (preserved : ∀ item ∈ cache.entries, after item.ref = before item.ref) : Sound after cache := by
  intro item present
  rw [preserved item present]
  exact sound item present

/-- Production read transition. Cached hits never call the store callback;
failed misses cannot publish a new cache because no result is returned. -/
def readM [Monad m] (fetch : ObjectRef → m Object) (cache : Cache) (ref : ObjectRef) :
    m (Object × Cache) := do
  match lookup cache ref with
  | some item => pure (item.object, rememberEntry cache item)
  | none =>
    let object ← fetch ref
    pure (object, remember cache ref object)

theorem hit_no_fetch [Monad m] (fetch : ObjectRef → m Object) (cache : Cache)
    (ref : ObjectRef) (item : Entry) (hit : lookup cache ref = some item) :
    readM fetch cache ref = pure (item.object, rememberEntry cache item) := by
  simp only [readM, hit]

theorem readM_sound (image : ObjectRef → Option Object) (fetch : ObjectRef → Object)
    (cache : Cache) (ref : ObjectRef) (sound : Sound image cache)
    (verified : image ref = some (fetch ref)) :
    let result := (readM (m := Id) (fun ref => pure (fetch ref)) cache ref).run
    image ref = some result.1 ∧ Sound image result.2 := by
  cases found : lookup cache ref with
  | none =>
    simp only [readM, found, Id.run_bind, Id.run_pure]
    exact ⟨verified, remember_sound image cache ref (fetch ref) sound verified⟩
  | some item =>
    simp only [readM, found, Id.run_pure]
    have checked := lookup_sound image cache sound ref item found
    have member := (lookup_exact cache ref item found).1
    exact ⟨checked, rememberEntry_sound image cache item sound (sound item member)⟩

end Eggshell.DB.ImmutableCache

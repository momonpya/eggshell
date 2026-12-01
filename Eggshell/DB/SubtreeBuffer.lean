module

public import Eggshell.DB.Pages
public import Eggshell.DB.WriteBuffer

@[expose] public section
namespace Eggshell.DB.SubtreeBuffer
open Storage

/-- Oldest first. A newer entry overrides an older entry with the same name.
The implementation coalesces such writes, but spill correctness does not
depend on uniqueness or on an unproved map invariant. -/
def select (entries : List (String × α)) (key : String) (fallback : α) : α :=
  entries.foldl (fun prior entry => if key = entry.1 then entry.2 else prior) fallback

def erase (entries : List (String × α)) (key : String) : List (String × α) :=
  entries.filter (fun entry => entry.1 != key)

def put (entries : List (String × α)) (key : String) (value : α) : List (String × α) :=
  erase entries key ++ [(key, value)]

theorem select_append (before after : List (String × α)) (key : String) (fallback : α) :
    select (before ++ after) key fallback = select after key (select before key fallback) := by
  simp only [select, List.foldl_append]

theorem erase_other (entries : List (String × α)) (key query : String) (fallback : α)
    (different : query ≠ key) :
    select (erase entries key) query fallback = select entries query fallback := by
  induction entries generalizing fallback with
  | nil => rfl
  | cons entry rest ih =>
    by_cases same : entry.1 = key
    · simp [erase, select, same, different] at *
      exact ih fallback
    · simp [erase, select, same] at *
      exact ih _

theorem put_exact (entries : List (String × α)) (key query : String) (value fallback : α) :
    select (put entries key value) query fallback =
      if query = key then value else select entries query fallback := by
  rw [put, select_append]
  simp only [select, List.foldl_cons, List.foldl_nil]
  split
  · rfl
  · exact erase_other entries key query fallback ‹_›

theorem erase_same (entries : List (String × α)) (key : String) (fallback : α) :
    select (erase entries key) key fallback = fallback := by
  induction entries generalizing fallback with
  | nil => rfl
  | cons entry rest ih =>
    by_cases same : entry.1 = key
    · simpa [erase, same] using ih fallback
    · have different : key ≠ entry.1 := Ne.symm same
      simpa [erase, select, same, different] using ih fallback

theorem select_congr (meaning : α → β) (entries : List (String × α)) (key : String)
    (left right : α) (same : meaning left = meaning right) :
    meaning (select entries key left) = meaning (select entries key right) := by
  induction entries generalizing left right with
  | nil => exact same
  | cons entry rest ih =>
    simp only [select, List.foldl_cons] at *
    apply ih
    split <;> simp_all

theorem select_map (transform : α → β) (entries : List (String × α)) (key : String) (fallback : α) :
    select (entries.map fun entry => (entry.1, transform entry.2)) key (transform fallback) =
      transform (select entries key fallback) := by
  induction entries generalizing fallback with
  | nil => rfl
  | cons entry rest ih =>
    simp only [List.map_cons, select, List.foldl_cons] at *
    split <;> apply ih

def find (entries : List (String × α)) (key : String) : Option α :=
  select (entries.map fun entry => (entry.1, some entry.2)) key none

theorem find_select (entries : List (String × α)) (key : String) (fallback : α) :
    (find entries key).getD fallback = select entries key fallback := by
  have mapped := select_map (fun value : Option α => value.getD fallback)
    (entries.map fun entry => (entry.1, some entry.2)) key none
  simpa [find, List.map_map, Function.comp_def] using mapped.symm

/-- Moving the oldest pending subtree into the catalog preserves every
nested lookup, including missing keys. The only persistence premise is the
meaning of that one stored subtree. Newer entries still override it. -/
theorem spill_exact (resolve : ObjectRef → Radix.Key → Option ObjectRef)
    (name query : String) (tree : Tree) (rest : List (String × Tree))
    (base : String → Tree) (reference : Option ObjectRef)
    (stored : ∀ key, Radix.lookup resolve (DB.linked reference) key = Radix.lookup resolve tree key)
    (key : Radix.Key) :
    Radix.lookup resolve
      (select rest query (if query = name then DB.linked reference else base query)) key =
    Radix.lookup resolve (select ((name, tree) :: rest) query (base query)) key := by
  simp only [select, List.foldl_cons]
  apply select_congr (fun tree => Radix.lookup resolve tree key) rest query
  split
  · exact stored key
  · rfl

def units (entries : List (String × Tree)) : Nat :=
  (entries.map fun entry => 1 + entry.1.utf8ByteSize + WriteBuffer.units entry.2).sum

/-- One aggregate allowance includes entry names and routing cells. It is
not a per-table allowance and puts no limit on the persisted table count. -/
def budget : Nat := 8192

structure Resident where
  entries : List (String × Tree)
  bounded : units entries ≤ budget

def empty : Resident := ⟨[], by simp [units]⟩

theorem resident_bounded (resident : Resident) : units resident.entries ≤ budget := resident.bounded

theorem entry_count (entries : List (String × Tree)) : entries.length ≤ units entries := by
  induction entries with
  | nil => simp [units]
  | cons entry rest ih => simp only [List.length_cons, units, List.map_cons, List.sum_cons] at *; omega

/-- Reference spill loop. The measured implementation below is proved to
perform the same persistence and catalog operations in the same order. -/
def drainM [Monad m] (persist : Tree → m (Option ObjectRef))
    (write : σ → String → Option ObjectRef → m σ) (catalog : σ)
    (entries : List (String × Tree)) : m (σ × Resident) := do
  if fits : units entries ≤ budget then return (catalog, ⟨entries, fits⟩)
  match entries with
  | [] => return (catalog, empty)
  | (name, tree) :: rest =>
    let ref ← persist tree
    let next ← write catalog name ref
    drainM persist write next rest

def meaning (resolve : ObjectRef → Radix.Key → Option ObjectRef)
    (view : σ → String → Tree) (catalog : σ) (entries : List (String × Tree))
    (name : String) (key : Radix.Key) : Option ObjectRef :=
  Radix.lookup resolve (select entries name (view catalog name)) key

/-- The exact executed spill loop preserves the nested index at all names
and keys, assuming only the meanings of each immutable write and catalog
edit. This is not an assumption that the finished queries already agree. -/
theorem drainM_exact (resolve : ObjectRef → Radix.Key → Option ObjectRef)
    (view : σ → String → Tree) (persist : Tree → Option ObjectRef)
    (write : σ → String → Option ObjectRef → σ)
    (stored : ∀ tree key, Radix.lookup resolve (DB.linked (persist tree)) key = Radix.lookup resolve tree key)
    (written : ∀ catalog name reference query key,
      Radix.lookup resolve (view (write catalog name reference) query) key =
        Radix.lookup resolve (if query = name then DB.linked reference else view catalog query) key)
    (catalog : σ) (entries : List (String × Tree)) (query : String) (key : Radix.Key) :
    let result := (drainM (m := Id) (fun tree => pure (persist tree))
      (fun catalog name ref => pure (write catalog name ref)) catalog entries).run
    meaning resolve view result.1 result.2.entries query key =
      meaning resolve view catalog entries query key := by
  induction entries generalizing catalog with
  | nil => simp [drainM, units, meaning]
  | cons entry rest ih =>
    simp only [drainM]
    split
    · rfl
    · simp only [Id.run_bind, Id.run_pure]
      rw [ih]
      unfold meaning
      rw [select_congr (fun tree => Radix.lookup resolve tree key) rest query _ _
        (written catalog entry.1 (persist entry.2) query key)]
      exact spill_exact resolve entry.1 query entry.2 rest (view catalog) (persist entry.2)
        (stored entry.2) key

def flushM [Monad m] (persist : Tree → m (Option ObjectRef))
    (write : σ → String → Option ObjectRef → m σ) (catalog : σ) :
    List (String × Tree) → m σ
  | [] => pure catalog
  | (name, tree) :: rest => do
    let ref ← persist tree
    let next ← write catalog name ref
    flushM persist write next rest

abbrev SizedTree := WriteBuffer.Sized ObjectRef ObjectRef

/-- Unbounded persisted tables share one bounded working allowance. Counts
travel with each resident tree; inspecting this list never opens a subtree. -/
structure Batch where
  items : List (String × SizedTree)
  weight : Nat
  exact : weight = units (items.map fun entry => (entry.1, entry.2.tree))

def Batch.entries (batch : Batch) : List (String × Tree) :=
  batch.items.map fun entry => (entry.1, entry.2.tree)

def Batch.empty : Batch := ⟨[], 0, rfl⟩

def Batch.cons (name : String) (tree : SizedTree) (rest : Batch) : Batch :=
  ⟨(name, tree) :: rest.items, 1 + name.utf8ByteSize + tree.weight + rest.weight, by
    rw [tree.exact, rest.exact]
    simp [units]⟩

/-- One name-list traversal with cached tree weights. No retained tree is
walked, including when a direct table replacement discards pending edits. -/
def eraseItems (items : List (String × SizedTree)) (key : String) : Batch :=
  match items with
  | [] => .empty
  | (name, tree) :: rest =>
    let after := eraseItems rest key
    if name == key then after else after.cons name tree

def Batch.erase (batch : Batch) (key : String) : Batch := eraseItems batch.items key

theorem eraseItems_entries (items : List (String × SizedTree)) (key : String) :
    (eraseItems items key).entries = erase (items.map fun entry => (entry.1, entry.2.tree)) key := by
  induction items with
  | nil => rfl
  | cons entry rest ih =>
    rcases entry with ⟨name, tree⟩
    by_cases same : name = key
    · simpa [eraseItems, same, erase] using ih
    · simpa [eraseItems, same, Batch.cons, Batch.entries, erase] using congrArg (List.cons (name, tree.tree)) ih

theorem Batch.erase_entries (batch : Batch) (key : String) :
    (batch.erase key).entries = SubtreeBuffer.erase batch.entries key := eraseItems_entries _ _

def Batch.put (batch : Batch) (key : String) (tree : SizedTree) : Batch :=
  let before := batch.erase key
  ⟨before.items ++ [(key, tree)], before.weight + (1 + key.utf8ByteSize + tree.weight), by
    rw [before.exact, tree.exact]
    simp [units]⟩

theorem Batch.put_entries (batch : Batch) (key : String) (tree : SizedTree) :
    (batch.put key tree).entries = SubtreeBuffer.put batch.entries key tree.tree := by
  simp only [Batch.put, Batch.entries, List.map_append, List.map_cons, List.map_nil, SubtreeBuffer.put]
  rw [← Batch.entries, Batch.erase_entries]
  rfl

def Batch.find (batch : Batch) (key : String) : Option SizedTree := SubtreeBuffer.find batch.items key

theorem Batch.find_entries (batch : Batch) (key : String) :
    (batch.find key).map (·.tree) = SubtreeBuffer.find batch.entries key := by
  have same := select_map (fun value : Option SizedTree => value.map (·.tree))
    (batch.items.map fun entry => (entry.1, some entry.2)) key none
  simpa [Batch.find, SubtreeBuffer.find, Batch.entries, List.map_map, Function.comp_def] using same.symm

structure SizedResident where
  batch : Batch
  bounded : batch.weight ≤ budget

def SizedResident.entries (resident : SizedResident) : List (String × Tree) := resident.batch.entries

def SizedResident.reference (resident : SizedResident) : Resident :=
  ⟨resident.entries, by
    exact resident.batch.exact ▸ resident.bounded⟩

def emptySized : SizedResident := ⟨Batch.empty, by decide⟩

/-- Drop one already-counted oldest entry in constant accounting work. -/
def Batch.tail (batch : Batch) (name : String) (tree : SizedTree)
    (rest : List (String × SizedTree)) (shape : batch.items = (name, tree) :: rest) : Batch :=
  ⟨rest, batch.weight - (1 + name.utf8ByteSize + tree.weight), by
    have counted := batch.exact
    rw [shape] at counted
    simp only [List.map_cons, units, List.sum_cons, tree.exact] at counted ⊢
    omega⟩

/-- The production spill loop subtracts cached head weights. It neither
recounts the remaining trees nor changes the reference oldest-first order. -/
def drainSizedM [Monad m] (persist : Tree → m (Option ObjectRef))
    (write : σ → String → Option ObjectRef → m σ) (catalog : σ)
    (batch : Batch) : m (σ × SizedResident) := do
  if fits : batch.weight ≤ budget then return (catalog, ⟨batch, fits⟩)
  match shape : batch.items with
  | [] => return (catalog, emptySized)
  | (name, tree) :: rest =>
    let ref ← persist tree.tree
    let next ← write catalog name ref
    drainSizedM persist write next (batch.tail name tree rest shape)
termination_by batch.items.length
decreasing_by simp [Batch.tail, shape]

theorem drainSizedM_reference [Monad m] [LawfulMonad m]
    (persist : Tree → m (Option ObjectRef))
    (write : σ → String → Option ObjectRef → m σ) (catalog : σ) (batch : Batch) :
    (fun result => (result.1, result.2.reference)) <$> drainSizedM persist write catalog batch =
      drainM persist write catalog batch.entries := by
  rcases batch with ⟨items, weight, counted⟩
  induction items generalizing weight catalog with
  | nil =>
    have zero : weight = 0 := by simpa [units] using counted
    simp [drainSizedM, drainM, zero, Batch.entries, units,
      SizedResident.reference, SizedResident.entries]
  | cons entry rest ih =>
    rcases entry with ⟨name, tree⟩
    rw [drainSizedM, drainM.eq_def]
    by_cases fits : weight ≤ budget
    · have fits' : units (((name, tree) :: rest).map fun entry => (entry.1, entry.2.tree)) ≤ budget := counted ▸ fits
      simp only [List.map_cons] at fits'
      simp [Batch.entries, fits, fits', SizedResident.reference, SizedResident.entries]
    · have fits' : ¬units (((name, tree) :: rest).map fun entry => (entry.1, entry.2.tree)) ≤ budget := by
        simpa only [← counted] using fits
      simp only [Batch.entries, dif_neg fits, dif_neg fits', List.map_cons, map_bind]
      congr 1
      funext ref
      congr 1
      funext next
      exact ih next _ _

theorem flushM_exact (resolve : ObjectRef → Radix.Key → Option ObjectRef)
    (view : σ → String → Tree) (persist : Tree → Option ObjectRef)
    (write : σ → String → Option ObjectRef → σ)
    (stored : ∀ tree key, Radix.lookup resolve (DB.linked (persist tree)) key = Radix.lookup resolve tree key)
    (written : ∀ catalog name reference query key,
      Radix.lookup resolve (view (write catalog name reference) query) key =
        Radix.lookup resolve (if query = name then DB.linked reference else view catalog query) key)
    (catalog : σ) (entries : List (String × Tree)) (query : String) (key : Radix.Key) :
    let result := (flushM (m := Id) (fun tree => pure (persist tree))
      (fun catalog name ref => pure (write catalog name ref)) catalog entries).run
    Radix.lookup resolve (view result query) key =
      meaning resolve view catalog entries query key := by
  induction entries generalizing catalog with
  | nil => rfl
  | cons entry rest ih =>
    simp only [flushM, Id.run_bind, Id.run_pure]
    rw [ih]
    unfold meaning
    rw [select_congr (fun tree => Radix.lookup resolve tree key) rest query _ _
      (written catalog entry.1 (persist entry.2) query key)]
    exact spill_exact resolve entry.1 query entry.2 rest (view catalog) (persist entry.2)
      (stored entry.2) key

end Eggshell.DB.SubtreeBuffer

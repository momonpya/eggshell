module

public import Eggshell.UnitStream
public import Eggshell.OccurrenceWindow
public import Std.Data.HashMap.Lemmas

@[expose] public section
namespace Eggshell.ContextIndex
open LogicalText

abbrev Quotas := Std.HashMap String Nat
abbrev Occurrences := Std.HashMap String (List LogicalText.Unit)

def addQuota (quotas : Quotas) (unit : LogicalText.Unit) : Quotas :=
  quotas.insert unit.text (quotas.getD unit.text 0 + 1)

def quotas (units : List LogicalText.Unit) : Quotas := units.foldl addQuota {}

theorem quota_fold_lookup (units : List LogicalText.Unit) (initial : Quotas) (key : String) :
    (units.foldl addQuota initial).getD key 0 =
      initial.getD key 0 + units.countP (fun unit => unit.text == key) := by
  induction units generalizing initial with
  | nil => simp
  | cons unit rest ih =>
    rw [List.foldl_cons, ih]
    simp only [addQuota, Std.HashMap.getD_insert, List.countP_cons]
    by_cases same : unit.text = key <;> simp [same] <;> omega

theorem quotas_exact (units : List LogicalText.Unit) (key : String) :
    (quotas units).getD key 0 = units.countP (fun unit => unit.text == key) := by
  simp [quotas, quota_fold_lookup]

def retain (limit : Nat) (items : List α) (item : α) : List α :=
  (item :: items).take limit

theorem retain_bounded (limit : Nat) (items : List α) (item : α) :
    (retain limit items item).length ≤ limit := by
  simpa only [retain, List.length_take] using Nat.min_le_left limit (item :: items).length

theorem retain_take (limit : Nat) (items : List α) (item : α) :
    retain limit (items.take limit) item = (item :: items).take limit := by
  cases limit with
  | zero => rfl
  | succ n => simp [retain, List.take_take, Nat.min_eq_left (Nat.le_succ _)]

/-- Keep only as many occurrences as this query can consume. Last occurrences
come first, matching the existing surface index's reversed insertion order. -/
def observe (quotas : Quotas) (index : Occurrences) (unit : LogicalText.Unit) : Occurrences :=
  let limit := quotas.getD unit.text 0
  if limit = 0 then index
  else index.insert unit.text (retain limit (index.getD unit.text []) unit)

def scan (normalizer : Normalizer) (query : List LogicalText.Unit) (text : String) : Occurrences :=
  foldUnits normalizer text (observe (quotas query)) {}

def Bounded (quotas : Quotas) (index : Occurrences) : Prop :=
  ∀ key, (index.getD key []).length ≤ quotas.getD key 0

/-- The map must not accumulate empty entries for unrelated target words. -/
def QueryKeysOnly (quotas : Quotas) (index : Occurrences) : Prop :=
  ∀ key, index.contains key = true → 0 < quotas.getD key 0

theorem observe_query_keys (quotas : Quotas) (index : Occurrences)
    (supported : QueryKeysOnly quotas index) (unit : LogicalText.Unit) :
    QueryKeysOnly quotas (observe quotas index unit) := by
  intro key present
  dsimp only [observe] at present
  split at present
  · exact supported key present
  · rename_i nonzero
    by_cases same : unit.text = key
    · subst key; omega
    · have old : index.contains key = true := by simpa [same] using present
      exact supported key old

theorem fold_query_keys (quotas : Quotas) (units : List LogicalText.Unit)
    (index : Occurrences) (supported : QueryKeysOnly quotas index) :
    QueryKeysOnly quotas (units.foldl (observe quotas) index) := by
  induction units generalizing index with
  | nil => exact supported
  | cons unit rest ih => exact ih _ (observe_query_keys _ _ supported _)

theorem scan_query_keys (normalizer : Normalizer) (query : List LogicalText.Unit)
    (text : String) : QueryKeysOnly (quotas query) (scan normalizer query text) := by
  rw [scan, foldUnits_exact]
  apply fold_query_keys
  intro key absent
  simp at absent

theorem observe_bounded (quotas : Quotas) (index : Occurrences)
    (bounded : Bounded quotas index) (unit : LogicalText.Unit) :
    Bounded quotas (observe quotas index unit) := by
  intro key
  dsimp only [observe]
  split
  · exact bounded key
  · rw [Std.HashMap.getD_insert]
    split
    · rename_i same
      have same : unit.text = key := by simpa using same
      subst key
      exact retain_bounded _ _ _
    · exact bounded key

theorem fold_bounded (quotas : Quotas) (units : List LogicalText.Unit)
    (index : Occurrences) (bounded : Bounded quotas index) :
    Bounded quotas (units.foldl (observe quotas) index) := by
  induction units generalizing index with
  | nil => exact bounded
  | cons unit rest ih => exact ih _ (observe_bounded _ _ bounded _)

theorem scan_bounded (normalizer : Normalizer) (query : List LogicalText.Unit) (text : String) :
    Bounded (quotas query) (scan normalizer query text) := by
  rw [scan, foldUnits_exact]
  apply fold_bounded
  intro key
  simp

theorem sum_counts_cons (keys : List String) (unit : LogicalText.Unit)
    (units : List LogicalText.Unit) :
    (keys.map (fun key => (unit :: units).countP (fun item => item.text == key))).sum =
      keys.count unit.text + (keys.map (fun key => units.countP (fun item => item.text == key))).sum := by
  induction keys with
  | nil => simp
  | cons key keys ih =>
    simp only [List.map_cons, List.sum_cons]
    rw [ih]
    simp only [List.countP_cons, List.count_cons]
    by_cases same : unit.text = key
    · simp [same]; omega
    · simp [same, Ne.symm same]; omega

/-- Distinct buckets partition occurrences; the total quota cannot exceed the
number of query units even when the target vocabulary grows arbitrarily. -/
theorem sum_counts_le (keys : List String) (distinct : keys.Nodup)
    (units : List LogicalText.Unit) :
    (keys.map (fun key => units.countP (fun item => item.text == key))).sum ≤ units.length := by
  induction units with
  | nil => induction keys <;> simp_all
  | cons unit units ih =>
    rw [sum_counts_cons]
    have := List.nodup_iff_count.mp distinct unit.text
    simp only [List.length_cons]
    omega

theorem sum_map_mono (keys : List String) (left right : String → Nat)
    (bounded : ∀ key ∈ keys, left key ≤ right key) :
    (keys.map left).sum ≤ (keys.map right).sum := by
  induction keys with
  | nil => simp
  | cons key keys ih =>
    simp only [List.map_cons, List.sum_cons]
    exact Nat.add_le_add (bounded key (by simp))
      (ih (fun key present => bounded key (by simp [present])))

def retainedOccurrences (index : Occurrences) : Nat :=
  (index.keys.map (fun key => (index.getD key []).length)).sum

theorem scan_retained_occurrences (normalizer : Normalizer) (query : List LogicalText.Unit)
    (text : String) : retainedOccurrences (scan normalizer query text) ≤ query.length := by
  let index := scan normalizer query text
  calc
    retainedOccurrences index ≤ (index.keys.map (fun key => (quotas query).getD key 0)).sum :=
      sum_map_mono _ _ _ (fun key _ => scan_bounded normalizer query text key)
    _ = (index.keys.map (fun key => query.countP (fun unit => unit.text == key))).sum := by
      simp only [quotas_exact]
    _ ≤ query.length := sum_counts_le _ index.nodup_keys _

theorem scan_key_count (normalizer : Normalizer) (query : List LogicalText.Unit)
    (text : String) : (scan normalizer query text).size ≤ query.length := by
  let index := scan normalizer query text
  have each : ∀ key ∈ index.keys, 1 ≤ (quotas query).getD key 0 := by
    intro key present
    exact scan_query_keys normalizer query text key
      (by simpa using Std.HashMap.mem_keys.mp present)
  have bound := sum_map_mono index.keys (fun _ => 1) (fun key => (quotas query).getD key 0) each
  have count := sum_counts_le index.keys index.nodup_keys query
  simp only [quotas_exact] at bound
  have ones : (index.keys.map (fun _ => 1)).sum = index.keys.length := by
    generalize index.keys = keys
    induction keys <;> simp_all <;> omega
  rw [ones, Std.HashMap.length_keys] at bound
  exact Nat.le_trans bound count

theorem observe_lookup (quotas : Quotas) (index : Occurrences)
    (bounded : Bounded quotas index) (unit : LogicalText.Unit) (key : String) :
    (observe quotas index unit).getD key [] =
      (if unit.text == key then unit :: index.getD key [] else index.getD key []).take
        (quotas.getD key 0) := by
  by_cases same : unit.text = key
  · subst key
    simp only [observe]
    split
    · rename_i zero
      have empty : index.getD unit.text [] = [] := by simpa [zero] using bounded unit.text
      simp [empty, zero]
    · simp [retain]
  · by_cases zero : quotas.getD unit.text 0 = 0
    · simp [observe, zero, same, List.take_of_length_le (bounded key)]
    · simp [observe, zero, same, List.take_of_length_le (bounded key), Std.HashMap.getD_insert]

/-- A bounded bucket equals the exact prefix of all matching occurrences. No
sample, similarity score, or target-length cutoff participates in selection. -/
theorem fold_lookup (quotas : Quotas) (units : List LogicalText.Unit)
    (index : Occurrences) (bounded : Bounded quotas index) (key : String) :
    (units.foldl (observe quotas) index).getD key [] =
      (units.reverse.filter (fun unit => unit.text == key) ++ index.getD key []).take
        (quotas.getD key 0) := by
  induction units generalizing index with
  | nil => simpa using (List.take_of_length_le (bounded key)).symm
  | cons unit rest ih =>
    rw [List.foldl_cons, ih _ (observe_bounded _ _ bounded _), observe_lookup _ _ bounded]
    simp only [List.reverse_cons, List.filter_append, List.filter_cons, List.filter_nil]
    by_cases same : unit.text == key
    · simp [same, List.append_assoc, List.take_append, List.take_take,
        Nat.min_eq_left (Nat.sub_le _ _)]
    · simp [same, List.take_append, List.take_take, Nat.min_eq_left (Nat.sub_le _ _)]

theorem scan_lookup (normalizer : Normalizer) (query : List LogicalText.Unit)
    (text key : String) :
    (scan normalizer query text).getD key [] =
      ((build normalizer text).units.reverse.filter (fun unit => unit.text == key)).take
        ((quotas query).getD key 0) := by
  rw [scan, foldUnits_exact, fold_lookup]
  · simp
  · intro key; simp

structure Hit where
  query : LogicalText.Unit
  target : LogicalText.Unit
  weight : Nat
  deriving Repr, DecidableEq

/-- The ordinal for a word counts only that word's earlier query occurrences.
This makes the number of required target occurrences a property of the query. -/
def select (lookup : String → List LogicalText.Unit) :
    List LogicalText.Unit → List Nat → Quotas → List Hit
  | unit :: units, weight :: weights, used =>
    let rank := used.getD unit.text 0
    let rest := select lookup units weights (addQuota used unit)
    match (lookup unit.text)[rank]? with
    | none => rest
    | some target => ⟨unit, target, weight⟩ :: rest
  | _, _, _ => []

theorem select_bounded (lookup : String → List LogicalText.Unit)
    (query : List LogicalText.Unit) (weights : List Nat) (used : Quotas) :
    (select lookup query weights used).length ≤ query.length := by
  induction query generalizing weights used with
  | nil => simp [select]
  | cons unit rest ih =>
    cases weights with
    | nil => simp [select]
    | cons weight tail =>
      simp only [select]
      split <;> simp only [List.length_cons] <;> have := ih tail (addQuota used unit) <;> omega

theorem select_take (lookup : String → List LogicalText.Unit) (limits : Quotas)
    (query : List LogicalText.Unit) (weights : List Nat) (used : Quotas)
    (enough : ∀ key, used.getD key 0 + query.countP (fun unit => unit.text == key) ≤ limits.getD key 0) :
    select (fun key => (lookup key).take (limits.getD key 0)) query weights used =
      select lookup query weights used := by
  induction query generalizing weights used with
  | nil => rfl
  | cons unit rest ih =>
    cases weights with
    | nil => rfl
    | cons weight tail =>
      have room : used.getD unit.text 0 < limits.getD unit.text 0 := by
        have bound := enough unit.text
        simp only [List.countP_cons, beq_self_eq_true, ↓reduceIte] at bound
        omega
      have next : ∀ key, (addQuota used unit).getD key 0 +
          rest.countP (fun unit => unit.text == key) ≤ limits.getD key 0 := by
        intro key
        have bound := enough key
        simp only [addQuota, Std.HashMap.getD_insert, List.countP_cons] at *
        by_cases same : unit.text = key <;> simp_all <;> omega
      simp only [select, List.getElem?_take_of_lt room, ih tail _ next]

abbrev Windows (limits : Quotas) :=
  Std.DHashMap String (fun key => OccurrenceWindow.T LogicalText.Unit (limits.getD key 0))

def windowItems (index : Windows limits) (key : String) : List LogicalText.Unit :=
  (index.getD key {}).items

def observeWindow (limits : Quotas) (index : Windows limits) (unit : LogicalText.Unit) : Windows limits :=
  if limits.getD unit.text 0 = 0 then index
  else index.insert unit.text ((index.getD unit.text {}).push unit)

theorem window_bounded (index : Windows limits) (key : String) :
    (windowItems index key).length ≤ limits.getD key 0 := by
  rw [windowItems, OccurrenceWindow.T.items_length]
  exact (index.getD key {}).bounded

theorem observeWindow_lookup (limits : Quotas) (index : Windows limits)
    (unit : LogicalText.Unit) (key : String) :
    windowItems (observeWindow limits index unit) key =
      (if unit.text == key then unit :: windowItems index key else windowItems index key).take
        (limits.getD key 0) := by
  by_cases same : unit.text = key
  · subst key
    simp only [observeWindow]
    split
    · rename_i zero
      have empty : windowItems index unit.text = [] := by
        have := window_bounded index unit.text
        simpa [zero] using this
      simp [empty, zero]
    · simp [windowItems, OccurrenceWindow.T.push_exact]
  · by_cases zero : limits.getD unit.text 0 = 0
    · simp [observeWindow, zero, same, List.take_of_length_le (window_bounded index key)]
    · simp only [observeWindow, zero, ↓reduceIte, windowItems, Std.DHashMap.getD_insert]
      simp only [same, beq_iff_eq, ↓reduceDIte, ↓reduceIte]
      exact (List.take_of_length_le (window_bounded index key)).symm

theorem foldWindow_lookup (limits : Quotas) (units : List LogicalText.Unit)
    (index : Windows limits) (key : String) :
    windowItems (units.foldl (observeWindow limits) index) key =
      (units.reverse.filter (fun unit => unit.text == key) ++ windowItems index key).take
        (limits.getD key 0) := by
  induction units generalizing index with
  | nil => simpa using (List.take_of_length_le (window_bounded index key)).symm
  | cons unit rest ih =>
    rw [List.foldl_cons, ih, observeWindow_lookup]
    simp only [List.reverse_cons, List.filter_append, List.filter_cons, List.filter_nil]
    by_cases same : unit.text == key
    · simp [same, List.append_assoc, List.take_append, List.take_take,
        Nat.min_eq_left (Nat.sub_le _ _)]
    · simp [same, List.take_append, List.take_take, Nat.min_eq_left (Nat.sub_le _ _)]

def scanWindows (normalizer : Normalizer) (query : List LogicalText.Unit)
    (text : String) : Windows (quotas query) :=
  foldUnits normalizer text (observeWindow (quotas query)) {}

theorem observeWindow_query_keys (limits : Quotas) (index : Windows limits)
    (supported : ∀ key, index.contains key = true → 0 < limits.getD key 0)
    (unit : LogicalText.Unit) :
    ∀ key, (observeWindow limits index unit).contains key = true → 0 < limits.getD key 0 := by
  intro key present
  simp only [observeWindow] at present
  split at present
  · exact supported key present
  · rename_i nonzero
    by_cases same : unit.text = key
    · subst key; omega
    · exact supported key (by simpa [Std.DHashMap.contains_insert, same] using present)

theorem foldWindow_query_keys (limits : Quotas) (units : List LogicalText.Unit) (index : Windows limits)
    (supported : ∀ key, index.contains key = true → 0 < limits.getD key 0) :
    ∀ key, (units.foldl (observeWindow limits) index).contains key = true → 0 < limits.getD key 0 := by
  induction units generalizing index with
  | nil => exact supported
  | cons unit rest ih => exact ih _ (observeWindow_query_keys _ _ supported _)

theorem scanWindows_query_keys (normalizer : Normalizer) (query : List LogicalText.Unit) (text : String) :
    ∀ key, (scanWindows normalizer query text).contains key = true → 0 < (quotas query).getD key 0 := by
  rw [scanWindows, foldUnits_exact]
  apply foldWindow_query_keys
  intro key absent; simp at absent

theorem scanWindows_lookup (normalizer : Normalizer) (query : List LogicalText.Unit)
    (text key : String) :
    windowItems (scanWindows normalizer query text) key =
      ((build normalizer text).units.reverse.filter (fun unit => unit.text == key)).take
        ((quotas query).getD key 0) := by
  rw [scanWindows, foldUnits_exact, foldWindow_lookup]
  simp [windowItems, OccurrenceWindow.T.items]

/-- Materialize the query-bounded occurrence lists once, after ingestion. -/
def freezeWindows (index : Windows limits) : Occurrences :=
  ⟨index.map (fun _ window => window.items)⟩

theorem freezeWindows_lookup (index : Windows limits) (key : String) :
    (freezeWindows index).getD key [] = windowItems index key := by
  change Std.DHashMap.Const.getD (index.map (fun _ window => window.items)) key [] = windowItems index key
  rw [Std.DHashMap.Const.getD_eq_getD, Std.DHashMap.getD_map]
  unfold windowItems
  rw [Std.DHashMap.getD_eq_getD_get?]
  cases index.get? key <;> simp [OccurrenceWindow.T.items]

theorem freezeWindows_contains (index : Windows limits) (key : String) :
    (freezeWindows index).contains key = index.contains key := by
  change (index.map (fun _ window => window.items)).contains key = index.contains key
  exact Std.DHashMap.contains_map

theorem scanWindows_retained_occurrences (normalizer : Normalizer) (query : List LogicalText.Unit)
    (text : String) : retainedOccurrences (freezeWindows (scanWindows normalizer query text)) ≤ query.length := by
  let index := freezeWindows (scanWindows normalizer query text)
  calc
    retainedOccurrences index ≤ (index.keys.map (fun key => (quotas query).getD key 0)).sum := by
      apply sum_map_mono
      intro key _
      rw [freezeWindows_lookup]
      exact window_bounded _ _
    _ = (index.keys.map (fun key => query.countP (fun unit => unit.text == key))).sum := by
      simp only [quotas_exact]
    _ ≤ query.length := sum_counts_le _ index.nodup_keys _

theorem scanWindows_key_count (normalizer : Normalizer) (query : List LogicalText.Unit)
    (text : String) : (freezeWindows (scanWindows normalizer query text)).size ≤ query.length := by
  let index := freezeWindows (scanWindows normalizer query text)
  have each : ∀ key ∈ index.keys, 1 ≤ (quotas query).getD key 0 := by
    intro key present
    apply scanWindows_query_keys normalizer query text key
    rw [← freezeWindows_contains]
    simpa using Std.HashMap.mem_keys.mp present
  have bound := sum_map_mono index.keys (fun _ => 1) (fun key => (quotas query).getD key 0) each
  have count := sum_counts_le index.keys index.nodup_keys query
  simp only [quotas_exact] at bound
  have ones : (index.keys.map (fun _ => 1)).sum = index.keys.length := by
    generalize index.keys = keys
    induction keys <;> simp_all <;> omega
  rw [ones, Std.HashMap.length_keys] at bound
  exact Nat.le_trans bound count

def selectFromText (normalizer : Normalizer) (query : List LogicalText.Unit)
    (weights : List Nat) (text : String) : List Hit :=
  let index := freezeWindows (scanWindows normalizer query text)
  select (fun key => index.getD key []) query weights {}

/-- This is exactly the unbounded per-word occurrence selection, in the same
query order, while retaining only the query's occurrence quotas. -/
theorem matches_exact (normalizer : Normalizer) (query : List LogicalText.Unit)
    (weights : List Nat) (text : String) :
    selectFromText normalizer query weights text =
      select (fun key => (build normalizer text).units.reverse.filter (fun unit => unit.text == key))
        query weights {} := by
  simp only [selectFromText, freezeWindows_lookup, scanWindows_lookup]
  apply select_take
  intro key
  simp [quotas_exact]

theorem matches_bounded (normalizer : Normalizer) (query : List LogicalText.Unit)
    (weights : List Nat) (text : String) :
    (selectFromText normalizer query weights text).length ≤ query.length :=
  select_bounded _ _ _ _

end Eggshell.ContextIndex

module

public import Eggshell.Matcher

@[expose] public section
namespace Eggshell.ReverseContext
open LogicalText Matcher

def present (index : SurfaceIndex) (key : String) : Bool :=
  !((index.getD key []).filter (fun span => span.last = span.first + 1)).isEmpty

def keys (index : SurfaceIndex) : List String := index.keys.filter (present index)

theorem present_mem_keys (index : SurfaceIndex) (key : String)
    (found : present index key = true) : key ∈ index.keys := by
  cases available : index.contains key with
  | true => simpa using available
  | false =>
    have empty := Std.HashMap.getD_eq_fallback_of_contains_eq_false
      (fallback := []) available
    simp [present, empty] at found

theorem mem_keys (index : SurfaceIndex) (key : String) :
    key ∈ keys index ↔ present index key = true := by
  constructor
  · intro found; exact (List.mem_filter.mp found).2
  · intro found; exact List.mem_filter.mpr ⟨present_mem_keys index key found, found⟩

theorem step_count_mono (state : ContextSummary) (unit : LogicalText.Unit) (weight : Nat) :
    state.count ≤ (state.step unit weight).count := by
  unfold ContextSummary.step
  split <;> simp

theorem step_weight_mono (state : ContextSummary) (unit : LogicalText.Unit) (weight : Nat) :
    state.weight ≤ (state.step unit weight).weight := by
  unfold ContextSummary.step
  split <;> simp

theorem fold_count_mono (units : List LogicalText.Unit) (weight : String → Nat) (state : ContextSummary) :
    state.count ≤ (units.foldl (fun (state : ContextSummary) unit => state.step unit (weight unit.text)) state).count := by
  induction units generalizing state with
  | nil => exact Nat.le_refl _
  | cons unit rest ih => exact Nat.le_trans (step_count_mono _ _ _) (ih _)

theorem fold_weight_mono (units : List LogicalText.Unit) (weight : String → Nat) (state : ContextSummary) :
    state.weight ≤ (units.foldl (fun (state : ContextSummary) unit => state.step unit (weight unit.text)) state).weight := by
  induction units generalizing state with
  | nil => exact Nat.le_refl _
  | cons unit rest ih => exact Nat.le_trans (step_weight_mono _ _ _) (ih _)

/-- Quotas can change the number of matches but not whether a first match
exists. This is proved against the actual production ContextSummary step. -/
theorem fold_count_zero (units : List LogicalText.Unit) (weight : String → Nat) (state : ContextSummary) :
    (units.foldl (fun (state : ContextSummary) unit => state.step unit (weight unit.text)) state).count = 0 ↔
      state.count = 0 ∧ ∀ unit ∈ units, present state.remaining unit.text = false := by
  induction units generalizing state with
  | nil => simp
  | cons unit rest ih =>
    cases bucket : (state.remaining.getD unit.text []).filter
        (fun span => span.last = span.first + 1) with
    | nil =>
      have absent : present state.remaining unit.text = false := by simp [present, bucket]
      have unchanged : state.step unit (weight unit.text) = state := by
        simp [ContextSummary.step, bucket]
      rw [List.foldl_cons, unchanged, ih]
      simp [absent]
    | cons first tail =>
      have found : present state.remaining unit.text = true := by simp [present, bucket]
      have positive := fold_count_mono rest weight (state.step unit (weight unit.text))
      simp only [ContextSummary.step, bucket] at positive
      simp only [List.foldl_cons, ContextSummary.step, bucket]
      constructor
      · intro zero; omega
      · intro impossible
        have := impossible.2 unit (by simp)
        simp [found] at this

/-- Removing an occurrence whose term weight is zero cannot remove any
positive-weight witness, including repeated occurrences of that same term. -/
theorem zero_weight_preserves_witness (state : ContextSummary) (unit : LogicalText.Unit)
    (weight : String → Nat) (zero : weight unit.text = 0) (key : String) :
    (present (state.step unit (weight unit.text)).remaining key = true → weight key = 0) ↔
      (present state.remaining key = true → weight key = 0) := by
  by_cases same : unit.text = key
  · subst key; simp [zero]
  · unfold ContextSummary.step
    split
    · rfl
    · simp [present, Std.HashMap.getD_insert, same]

/-- Only positive term weights matter to grounding. Positional or
occurrence-dependent weights would not satisfy this contract; production
reverseContext uses the corpus's term-only unitWeight. -/
theorem fold_weight_zero (units : List LogicalText.Unit) (weight : String → Nat) (state : ContextSummary) :
    (units.foldl (fun (state : ContextSummary) unit => state.step unit (weight unit.text)) state).weight = 0 ↔
      state.weight = 0 ∧ ∀ unit ∈ units, present state.remaining unit.text = true → weight unit.text = 0 := by
  induction units generalizing state with
  | nil => simp
  | cons unit rest ih =>
    cases bucket : (state.remaining.getD unit.text []).filter
        (fun span => span.last = span.first + 1) with
    | nil =>
      have absent : present state.remaining unit.text = false := by simp [present, bucket]
      have unchanged : state.step unit (weight unit.text) = state := by
        simp [ContextSummary.step, bucket]
      rw [List.foldl_cons, unchanged, ih]
      simp [absent]
    | cons first tail =>
      have found : present state.remaining unit.text = true := by simp [present, bucket]
      by_cases zero : weight unit.text = 0
      · rw [List.foldl_cons, ih]
        have weightSame : (state.step unit (weight unit.text)).weight = state.weight := by
          simp [ContextSummary.step, bucket, zero]
        rw [weightSame]
        simp only [List.mem_cons, forall_eq_or_imp]
        simp only [zero, implies_true, true_and]
        apply and_congr_right; intro _
        apply forall_congr'; intro next
        apply forall_congr'; intro _
        simpa only [zero] using zero_weight_preserves_witness state unit weight zero next.text
      · have positive := fold_weight_mono rest weight (state.step unit (weight unit.text))
        simp only [ContextSummary.step, bucket] at positive
        simp only [List.foldl_cons, ContextSummary.step, bucket]
        constructor
        · intro impossible; omega
        · intro impossible
          exact False.elim (zero (impossible.2 unit (by simp) found))

/-- One occurrence per relevant key is sufficient for the two observable
reverse-context flags. No old Outcome unit list, frequency sum or source-body
projection is needed at runtime. -/
def alignment (keys : List String) (occurs : String → Bool) (weight : String → Nat) :
    Option ContextAlignment :=
  if keys.any occurs then
    some ⟨keys.any (fun key => occurs key && weight key != 0), none, true⟩
  else none

def fromPresence (evidence : Pattern) (occurs : String → Bool) (weight : String → Nat) :
    Option ContextAlignment :=
  if LogicalText.isEmpty evidence.logical then none else alignment (keys evidence.surface) occurs weight

theorem fromPresence_weight_sign (evidence : Pattern) (occurs : String → Bool)
    (left right : String → Nat)
    (same : ∀ key ∈ keys evidence.surface, (left key != 0) = (right key != 0)) :
    fromPresence evidence occurs left = fromPresence evidence occurs right := by
  have flags : (keys evidence.surface).any (fun key => occurs key && left key != 0) =
      (keys evidence.surface).any (fun key => occurs key && right key != 0) := by
    apply Bool.eq_iff_iff.mpr
    simp only [List.any_eq_true]
    constructor
    · rintro ⟨key, member, found⟩
      exact ⟨key, member, by simpa only [same key member] using found⟩
    · rintro ⟨key, member, found⟩
      exact ⟨key, member, by simpa only [← same key member] using found⟩
  simp only [fromPresence, alignment, flags]

/-- Correctness is needed only for the requested single-unit keys. No
complete target vocabulary or whole-Outcome reconstruction is assumed. -/
def PresenceExact (units : List LogicalText.Unit) (index : SurfaceIndex) (occurs : String → Bool) : Prop :=
  ∀ key ∈ keys index, occurs key = true ↔ ∃ unit ∈ units, unit.text = key

theorem count_zero_iff_absent (units : List LogicalText.Unit) (index : SurfaceIndex)
    (weight : String → Nat) (occurs : String → Bool) (exact : PresenceExact units index occurs) :
    (units.foldl (fun (state : ContextSummary) unit => state.step unit (weight unit.text)) ⟨index, 0, 0⟩).count = 0 ↔
      (keys index).any occurs = false := by
  rw [fold_count_zero]
  constructor
  · intro ⟨_, absent⟩
    apply Bool.eq_false_iff.mpr
    intro found
    obtain ⟨key, member, available⟩ := List.any_eq_true.mp found
    obtain ⟨unit, inUnits, same⟩ := (exact key member).mp available
    have yes := (mem_keys index key).mp member
    have no := absent unit inUnits
    simp only [same] at no
    simp [yes] at no
  · intro absent
    refine ⟨rfl, ?_⟩
    intro unit member
    apply Bool.eq_false_iff.mpr
    intro available
    have inKeys := (mem_keys index unit.text).mpr available
    have found := (exact unit.text inKeys).mpr ⟨unit, member, rfl⟩
    have yes : (keys index).any occurs = true := List.any_eq_true.mpr ⟨unit.text, inKeys, found⟩
    simp [absent] at yes

theorem weight_zero_iff_absent (units : List LogicalText.Unit) (index : SurfaceIndex)
    (weight : String → Nat) (occurs : String → Bool) (exact : PresenceExact units index occurs) :
    (units.foldl (fun (state : ContextSummary) unit => state.step unit (weight unit.text)) ⟨index, 0, 0⟩).weight = 0 ↔
      (keys index).any (fun key => occurs key && weight key != 0) = false := by
  rw [fold_weight_zero]
  constructor
  · intro ⟨_, absent⟩
    apply Bool.eq_false_iff.mpr
    intro found
    obtain ⟨key, member, available⟩ := List.any_eq_true.mp found
    have ⟨seen, positive⟩ : occurs key = true ∧ (weight key != 0) = true := by
      simpa only [Bool.and_eq_true] using available
    obtain ⟨unit, inUnits, same⟩ := (exact key member).mp seen
    have yes : present index unit.text = true := by
      rw [same]; exact (mem_keys index key).mp member
    have zero := absent unit inUnits yes
    simp only [same] at zero
    simp [zero] at positive
  · intro absent
    refine ⟨rfl, ?_⟩
    intro unit member available
    by_cases zero : weight unit.text = 0
    · exact zero
    have nonzero := zero
    apply False.elim
    have inKeys := (mem_keys index unit.text).mpr available
    have found := (exact unit.text inKeys).mpr ⟨unit, member, rfl⟩
    have yes : (keys index).any (fun key => occurs key && weight key != 0) = true :=
      List.any_eq_true.mpr ⟨unit.text, inKeys, by simp [found, nonzero]⟩
    simp [absent] at yes

/-- Exact equality to the production summary, not an approximate overlap
test. Arbitrary quotas and duplicate/reordered target units are covered. -/
theorem alignment_exact (units : List LogicalText.Unit) (index : SurfaceIndex)
    (weight : String → Nat) (occurs : String → Bool) (exact : PresenceExact units index occurs) :
    alignment (keys index) occurs weight =
      (units.foldl (fun (state : ContextSummary) unit => state.step unit (weight unit.text)) ⟨index, 0, 0⟩).alignment := by
  let summary := units.foldl (fun (state : ContextSummary) unit => state.step unit (weight unit.text)) ⟨index, 0, 0⟩
  have countZero : summary.count = 0 ↔ (keys index).any occurs = false :=
    count_zero_iff_absent units index weight occurs exact
  have weightZero : summary.weight = 0 ↔
      (keys index).any (fun key => occurs key && weight key != 0) = false :=
    weight_zero_iff_absent units index weight occurs exact
  have flag : (summary.weight != 0) =
      (keys index).any (fun key => occurs key && weight key != 0) := by
    cases found : (keys index).any (fun key => occurs key && weight key != 0) with
    | false => simp [weightZero.mpr found]
    | true =>
      have nonzero : summary.weight ≠ 0 := by
        intro zero
        have absent := weightZero.mp zero
        simp [found] at absent
      simp [nonzero]
  change alignment (keys index) occurs weight = summary.alignment
  by_cases absent : (keys index).any occurs = false
  · simp [alignment, ContextSummary.alignment, absent, countZero.mpr absent]
  · have found : (keys index).any occurs = true := by
      cases value : (keys index).any occurs with
      | false => exact False.elim (absent value)
      | true => rfl
    have nonzero : summary.count ≠ 0 := fun zero => absent (countZero.mp zero)
    simp [alignment, ContextSummary.alignment, found, nonzero, flag]

theorem fromPresence_exact (normalize : Normalizer) (weight : String → Nat)
    (outcome : String) (evidence : Pattern) (occurs : String → Bool)
    (exact : PresenceExact (build normalize outcome).units evidence.surface occurs) :
    fromPresence evidence occurs weight =
      reverseContext normalize (fun unit => weight unit.text) outcome evidence := by
  unfold fromPresence reverseContext
  split
  · rfl
  · rw [foldUnits_exact]
    exact alignment_exact _ _ _ _ exact

end Eggshell.ReverseContext
